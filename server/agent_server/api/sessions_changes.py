from __future__ import annotations

import json
import logging
import os
import re
from typing import Any

from fastapi import APIRouter, Depends, HTTPException, Query

from agent_server.api.connector_common import raise_connector_service_error
from agent_server.core.models import RpcResponsePayload
from agent_server.deps import current_user_id, get_rpc, get_store
from agent_server.infra.connector_rpc import ConnectorRpcManager
from agent_server.infra.repositories.facade import Store
from agent_server.services.connector_rpc import (
    ConnectorServiceError,
    ConnectorUpstreamError,
)
from agent_server.services.workspace import (
    WorkspaceServiceError,
    WorkspaceSessionNotFoundError,
    local_rpc_session,
    request_connector,
)

router = APIRouter(prefix="/sessions", tags=["session-changes"])

#: One mobile page. The connector enforces the same ceilings; the server names
#: them so a future client cannot ask for an unbounded patch.
MAX_CHANGES_BYTES = 2 * 1024 * 1024
MAX_CHANGES_FILES = 500
#: Hard ceiling for the serialized RPC result. `maxBytes` bounds the raw diff;
#: JSON escaping (control characters) can expand it up to ~6x, and the
#: connector WebSocket frame limit is 16 MiB. Keep a margin below that.
MAX_CHANGES_RESPONSE_BYTES = 14 * 1024 * 1024
CHANGES_TIMEOUT_SECONDS = 60.0

SUPPORTED_SCOPES = frozenset({"branch", "commit"})
#: The scope menu's data. Small (≤50 refs + ≤50 commits) and cheap to compute,
#: but it runs several git commands, so it gets its own short budget.
SCOPES_TIMEOUT_SECONDS = 20.0
MAX_SCOPES_RESPONSE_BYTES = 512 * 1024
#: The connector validates every revision too; the server rejects garbage
#: before it costs a round trip and names the parameter in the 422.
_REVISION_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_./~^@{}-]{0,199}$")
#: A commit picked from the scope menu is a full SHA (SHA-1 or SHA-256),
#: never a ref expression or an abbreviation a hex-named branch could shadow:
#: `commit^` must name exactly that commit's first parent.
_COMMIT_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")
#: An old connector rejects a method it does not know with this message
#: (`ConnectorRequestSession.dispatch`). The scopes endpoint then reports
#: `supported: false` so the client hides the menu instead of failing.
_UNSUPPORTED_METHOD_MARKER = "unsupported connector method"
MAX_CHANGE_PATHS = 50
#: The non-git fallback renders the turn's own `file_change` entries; keep the
#: same file ceiling as a git page so a mobile response stays bounded.
MAX_TURN_FILES = 500
#: One file can have hundreds of edits; this is a row budget, not a file
#: budget. When it is exceeded the oldest rows are missing, so cumulative
#: reconstruction is disabled (a suffix can replay cleanly but starts from an
#: intermediate body) and the payload is marked truncated.
MAX_FILE_CHANGE_ROWS = MAX_TURN_FILES + 1
#: One file's reconstructed patch shares the git page's per-file ceiling.
MAX_TURN_PATCH_CHARS = 256_000
MAX_EDIT_STEPS = 200
#: The connector's websocket client defaults to a 1 MiB inbound frame before
#: today's explicit 32 MiB cap; JSON escaping of old/new snippets can expand
#: CJK text to 6 bytes per character, so the chain budget stays far below the
#: frame limit.
MAX_EDIT_CHARS = 2 * 1024 * 1024
CUMULATIVE_TIMEOUT_SECONDS = 20.0
#: Kill switch for the non-git cumulative reconstruction. Set to 0/off to
#: return the per-edit concatenation without touching the connector.
CUMULATIVE_FLAG_ENV = "AGENT_SERVER_CHANGES_CUMULATIVE"

logger = logging.getLogger(__name__)


def _change_paths(items: list[Any]) -> list[str]:
    """The file positions of the session's file-change tool calls, deduped.

    `content.path` is the single-file shape; multi-file calls carry
    `content.changes[].path`. Only a bounded, order-preserving sample is
    sent to the connector; it uses them solely to locate a repository.
    """

    paths: list[str] = []
    seen: set[str] = set()
    for item in items:
        content = getattr(item, "content", None)
        if not isinstance(content, dict) or content.get("kind") != "file_change":
            continue
        raw_paths: list[Any] = [content.get("path")]
        changes = content.get("changes")
        if isinstance(changes, list):
            raw_paths.extend(
                change.get("path") for change in changes if isinstance(change, dict)
            )
        for raw in raw_paths:
            if not isinstance(raw, str):
                continue
            path = raw.strip()
            if not path or path in seen:
                continue
            seen.add(path)
            paths.append(path)
            if len(paths) >= MAX_CHANGE_PATHS:
                return paths
    return paths


def _write_kind(content: dict[str, Any]) -> str:
    """Whether a Write was a create, an overwrite, or unknown.

    The connector's `changes[].action` says "add" for every Write, so it
    cannot distinguish the two. The settled lineStat is authoritative when
    present: counted is a create, skipped is the official Write-update verdict.
    Rows written before lineStat existed fall back to the result text, which
    the connector itself uses for the same classification.
    """

    stat = content.get("lineStat")
    if isinstance(stat, dict):
        if stat.get("skipped") is True:
            return "update"
        if isinstance(stat.get("addedLineCount"), int):
            return "create"
    output = (
        content.get("outputText")
        or content.get("output")
        or content.get("result")
        or ""
    )
    lower = output.lower() if isinstance(output, str) else ""
    if "has been updated" in lower or "file updated" in lower:
        return "update"
    if "created successfully" in lower or "file created" in lower:
        return "create"
    return "unknown"


def _added_file_patch(path: str, raw: str) -> tuple[str, int]:
    """Render a Write-create body as a standard added-file unified diff."""

    text = raw.replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    count = len(lines)
    body = "\n".join(f"+{line}" for line in lines)
    patch = (
        f"diff --git a/{path} b/{path}\n"
        "new file mode 100644\n"
        "--- /dev/null\n"
        f"+++ b/{path}\n"
        f"@@ -0,0 +1,{count} @@\n"
    )
    if body:
        patch += body + "\n"
    if raw and not raw.endswith("\n"):
        patch += "\\ No newline at end of file\n"
    return patch, count


def _diff_counts(patch: str) -> tuple[int, int]:
    """Count hunk body lines; a content line may itself start `---`/`+++`.

    A removed SQL comment renders as `--- comment` and an added `++i;` as
    `+++i;`. Prefix checks are only safe outside a hunk, so the file headers
    are skipped by position, not by spelling.
    """

    added = 0
    removed = 0
    in_hunk = False
    for line in patch.splitlines():
        if line.startswith("diff --git"):
            in_hunk = False
            continue
        if line.startswith("@@"):
            in_hunk = True
            continue
        if not in_hunk:
            continue
        if line.startswith("+"):
            added += 1
        elif line.startswith("-"):
            removed += 1
    return added, removed


def _canonical_path(root: str, path: str) -> str:
    """Group the same file written as a relative or absolute path.

    The server cannot resolve `~` for the connector's user, so `~` is left
    alone; relative paths are joined to the session root lexically (the
    connector still resolves and bounds the final path).
    """

    text = path.strip()
    if text.startswith("~"):
        return text
    # The server is POSIX; a Windows connector's absolute path must not be
    # joined to the session root lexically.
    if (len(text) >= 3 and text[1] == ":" and text[2] in "\\/") or text.startswith(
        "\\\\"
    ):
        return text
    normalized = os.path.normpath(text)
    if os.path.isabs(normalized):
        return normalized
    return os.path.normpath(os.path.join(root, normalized))


def _new_turn_entry(path: str) -> dict[str, Any]:
    return {
        "path": path,
        "oldPath": None,
        "status": "modified",
        "added": 0,
        "removed": 0,
        "binary": False,
        "patches": [],
        "truncated": False,
        "created": False,
        "deleted": False,
    }


def _turn_changes(
    items: list[Any], root: str, *, truncated_rows: bool = False
) -> dict[str, Any] | None:
    """The turn's own file-change entries as a Changes payload.

    Non-git files (a memory note, a scratch file outside any repository) have
    no branch diff, but the connector's `file_change` rows already carry the
    unified diff. Each edit is concatenated with a `diff --git` separator so a
    file edited three times keeps all three hunks and the header counts sum
    every edit. This is the fallback when cumulative reconstruction cannot run;
    `source` marks the synthesized payload.
    """

    entries: dict[str, dict[str, Any]] = {}
    for item in items:
        content = getattr(item, "content", None)
        if not isinstance(content, dict) or content.get("kind") != "file_change":
            continue
        if content.get("isError") is True:
            # A failed call did not change the file; its attempted diff must
            # not appear as a workspace change.
            continue
        if content.get("synthetic") is True or content.get("missingResult") is True:
            # The result was lost; the call may or may not have landed, so it
            # is not evidence for either the chain or a rendered patch.
            continue
        if getattr(item, "status", None) in (
            "running",
            "pending",
            "waiting_approval",
            "unknown",
        ):
            # A live call's lineStat is provisional (a Write may not have
            # settled); only terminal rows are evidence.
            continue
        changes = content.get("changes")
        if not isinstance(changes, list):
            continue
        for change in changes:
            if not isinstance(change, dict):
                continue
            path = change.get("path")
            if not isinstance(path, str) or not path.strip():
                continue
            path = _canonical_path(root, path)
            patch = change.get("diff")
            if not isinstance(patch, str):
                patch = ""
            action = _change_action(change)
            tool = (
                change.get("toolName")
                or content.get("toolName")
                or content.get("tool")
            )
            if _tool_key(tool) == "write":
                # `changes[].diff` for a Write is the raw file body, not a
                # unified diff, and `action` is always "add". Only a counted
                # lineStat proves this was a create; an update (skipped) or
                # an unknown result has no reconstructible pre-image, so it
                # must not be rendered as a whole-file addition.
                if _write_kind(content) != "create":
                    continue
                entry = entries.get(path)
                if entry is None:
                    entry = _new_turn_entry(path)
                    entries[path] = entry
                entry["created"] = True
                patch, added = _added_file_patch(path, patch)
                entry["added"] += added
                entry["patches"].append(patch)
                continue
            entry = entries.get(path)
            if entry is None:
                entry = _new_turn_entry(path)
                entries[path] = entry
            if action in ("create", "add"):
                entry["created"] = True
            elif action in ("delete", "remove"):
                entry["deleted"] = True
            added, removed = _diff_counts(patch)
            entry["added"] += added
            entry["removed"] += removed
            if patch:
                if not patch.startswith("diff --git "):
                    # The client's cleaner resets its hunk state on this
                    # header; without it, a later `---`/`+++` is body text.
                    patch = f"diff --git a/{path} b/{path}\n" + patch
                entry["patches"].append(patch)
    if not entries:
        return None
    files: list[dict[str, Any]] = []
    truncated = truncated_rows
    total_chars = 0
    for entry in entries.values():
        patch = "".join(
            part if part.endswith("\n") else part + "\n"
            for part in entry["patches"]
        )
        if len(patch) > MAX_TURN_PATCH_CHARS:
            patch = patch[:MAX_TURN_PATCH_CHARS]
            entry["truncated"] = True
        if total_chars + len(patch) > MAX_CHANGES_BYTES:
            truncated = True
            break
        total_chars += len(patch)
        files.append(
            {
                "path": entry["path"],
                "oldPath": None,
                "status": "deleted"
                if entry["deleted"]
                else "added"
                if entry["created"]
                else "modified",
                "added": entry["added"],
                "removed": entry["removed"],
                "binary": False,
                "patch": patch,
                "truncated": entry["truncated"],
            }
        )
    if len(files) > MAX_TURN_FILES:
        files = files[:MAX_TURN_FILES]
        truncated = True
    return {
        "isGit": True,
        "root": root,
        "base": "turn",
        "head": None,
        "files": files,
        "fileCount": len(files),
        "truncated": truncated,
        "source": "turn",
    }


def _action(value: Any) -> str:
    if isinstance(value, dict):
        value = value.get("type")
    return value if isinstance(value, str) else ""


def _change_action(change: dict[str, Any]) -> str:
    """The change's action across runtimes.

    Claude puts it in `action`; DSH puts "add"/"update" in `kind`; Codex's
    native change carries a `kind` object. An empty `action` falls through to
    `kind` instead of masking it.
    """

    raw = change.get("action")
    if raw is None or raw == "":
        raw = change.get("kind")
    return _action(raw)


def _tool_key(value: Any) -> str:
    return value.casefold() if isinstance(value, str) else ""


def _edit_chains(items: list[Any], root: str) -> list[dict[str, Any]]:
    """The per-file edit chains the connector can undo in reverse.

    Only Edit's literal old/new snippets (and a first Write/create) are
    reconstructible. A file with any other step is left to the per-edit
    fallback rather than guessing.
    """

    chains: dict[str, list[dict[str, Any]]] = {}
    budget = 0
    for item in items:
        content = getattr(item, "content", None)
        if not isinstance(content, dict) or content.get("kind") != "file_change":
            continue
        if content.get("isError") is True:
            continue
        if content.get("synthetic") is True or content.get("missingResult") is True:
            continue
        if getattr(item, "status", None) in (
            "running",
            "pending",
            "waiting_approval",
            "unknown",
        ):
            continue
        changes = content.get("changes")
        if not isinstance(changes, list):
            continue
        source = content.get("input")
        source = source if isinstance(source, dict) else {}
        item_tool = content.get("toolName")
        for change in changes:
            if not isinstance(change, dict):
                continue
            path = change.get("path")
            if not isinstance(path, str) or not path.strip():
                continue
            path = _canonical_path(root, path)
            steps = chains.setdefault(path, [])
            if len(steps) >= MAX_EDIT_STEPS:
                # Do not silently reconstruct from a prefix: a partial chain
                # starts at an intermediate body and would understate the
                # session. The per-edit fallback keeps every hunk.
                steps.append({"action": "unsupported"})
                continue
            action = _change_action(change)
            tool = (
                change.get("toolName")
                or item_tool
                or content.get("tool")
            )
            tool_key = _tool_key(tool)
            if action in ("create", "add"):
                if tool_key == "write" and _write_kind(content) != "create":
                    steps.append({"action": "unsupported"})
                else:
                    steps.append({"action": "create"})
                continue
            if action in ("delete", "remove"):
                steps.append({"action": "delete"})
                continue
            if action not in ("update", "modify"):
                steps.append({"action": "unsupported"})
                continue
            if tool_key == "edit":
                old = source.get("old_string")
                new = source.get("new_string")
                if isinstance(old, str) and isinstance(new, str):
                    budget += len(old) + len(new)
                    if budget > MAX_EDIT_CHARS:
                        steps.append({"action": "unsupported"})
                        continue
                    steps.append(
                        {
                            "action": "edit",
                            "old": old,
                            "new": new,
                            "replaceAll": bool(source.get("replace_all")),
                        }
                    )
                else:
                    steps.append({"action": "unsupported"})
                continue
            if tool_key == "multiedit":
                edits = source.get("edits")
                if not isinstance(edits, list):
                    steps.append({"action": "unsupported"})
                    continue
                for edit in edits:
                    if not isinstance(edit, dict):
                        continue
                    old = edit.get("old_string")
                    new = edit.get("new_string")
                    if not isinstance(old, str) or not isinstance(new, str):
                        steps.append({"action": "unsupported"})
                        break
                    budget += len(old) + len(new)
                    if budget > MAX_EDIT_CHARS:
                        steps.append({"action": "unsupported"})
                        break
                    steps.append(
                        {
                            "action": "edit",
                            "old": old,
                            "new": new,
                            "replaceAll": bool(edit.get("replace_all")),
                        }
                    )
                continue
            # Write-update overwrote a file whose previous body is unknown;
            # patch-style runtimes carry no old/new snippets either.
            steps.append(
                {"action": "overwrite" if tool_key == "write" else "unsupported"}
            )
    result: list[dict[str, Any]] = []
    for path, steps in chains.items():
        if not steps:
            continue
        if steps[0]["action"] == "create":
            # The pre-session baseline is the empty file; later edits do not
            # change where the cumulative diff starts.
            steps = steps[:1]
        if any(step["action"] not in ("create", "edit") for step in steps):
            continue
        result.append({"path": path, "steps": steps[:MAX_EDIT_STEPS]})
    return result


def _cumulative_enabled() -> bool:
    return os.environ.get(CUMULATIVE_FLAG_ENV, "1").strip().lower() not in {
        "0",
        "false",
        "no",
        "off",
    }


async def _cumulative_changes(
    manager: ConnectorRpcManager,
    session: Any,
    chains: list[dict[str, Any]],
) -> dict[str, Any] | None:
    if not chains or not _cumulative_enabled():
        return None
    try:
        result = await request_connector(
            manager,
            session.connectorId,
            "fs.cumulativeDiff",
            {
                "root": session.cwd,
                "files": chains,
                "maxBytes": MAX_CHANGES_BYTES,
                "maxFiles": MAX_TURN_FILES,
            },
            timeout=CUMULATIVE_TIMEOUT_SECONDS,
        )
    except Exception:
        logger.warning(
            "cumulative diff unavailable; using per-edit patches", exc_info=True
        )
        return None
    if not isinstance(result, dict) or not isinstance(result.get("files"), list):
        return None
    return result


def _merge_changes(
    cumulative: dict[str, Any] | None,
    fallback: dict[str, Any] | None,
    root: str,
    *,
    truncated_rows: bool = False,
) -> dict[str, Any] | None:
    cumulative_files = (
        cumulative.get("files") if isinstance(cumulative, dict) else None
    )
    if not isinstance(cumulative_files, list) or not cumulative_files:
        return fallback
    merged: dict[str, dict[str, Any]] = {}
    if isinstance(fallback, dict) and isinstance(fallback.get("files"), list):
        for file in fallback["files"]:
            if isinstance(file, dict) and isinstance(file.get("path"), str):
                merged[file["path"]] = file
    used = 0
    for file in cumulative_files:
        if not isinstance(file, dict) or not isinstance(file.get("path"), str):
            continue
        merged[file["path"]] = file
        used += 1
    if used == 0:
        return fallback
    files: list[dict[str, Any]] = []
    total_chars = 0
    truncated = (
        truncated_rows
        or bool(cumulative.get("truncated"))
        or bool(isinstance(fallback, dict) and fallback.get("truncated"))
    )
    for file in merged.values():
        patch = file.get("patch")
        if not isinstance(patch, str):
            patch = ""
        if total_chars + len(patch) > MAX_CHANGES_BYTES:
            truncated = True
            break
        total_chars += len(patch)
        files.append(file)
    if len(files) > MAX_TURN_FILES:
        files = files[:MAX_TURN_FILES]
        truncated = True
    return {
        "isGit": True,
        "root": root,
        "base": "turn",
        "head": None,
        "files": files,
        "fileCount": len(files),
        "truncated": truncated,
        "source": "cumulative",
    }


def _checked_revision(value: str | None, name: str) -> str | None:
    if value is None or value == "":
        return None
    if not _REVISION_RE.fullmatch(value):
        raise HTTPException(status_code=422, detail=f"{name} is not a valid revision")
    return value


async def _changes_session(
    session_id: str, user_id: str, store: Store, manager: ConnectorRpcManager
) -> Any:
    try:
        return await local_rpc_session(session_id, user_id, store, manager)
    except WorkspaceSessionNotFoundError:
        raise HTTPException(status_code=404, detail="session not found") from None
    except WorkspaceServiceError as exc:
        raise HTTPException(status_code=422, detail=exc.detail) from None
    except ConnectorServiceError as exc:
        raise_connector_service_error(exc)
        raise  # unreachable; the helper always raises


async def _session_change_rows(
    store: Store, session_id: str
) -> tuple[list[Any], bool, list[str]]:
    """The turn's file-change rows, whether they were capped, and their paths.

    A session can run from a parent directory while editing a git worktree
    below it (`cwd=/home/ubuntu`, edits in `/home/ubuntu/<worktree>`). The
    repository is then invisible to `git rev-parse <cwd>`, so the connector
    also receives the recent file positions as a bounded fallback. The diff
    and the scope menu must resolve the same repository, so both use this.
    """

    try:
        items, truncated = await store.list_timeline_file_changes(
            session_id=session_id, limit=MAX_FILE_CHANGE_ROWS
        )
        return items, truncated, _change_paths(items)
    except Exception:
        logger.warning(
            "timeline file-change read failed while resolving change paths",
            exc_info=True,
        )
        return [], False, []


@router.get("/{session_id}/changes/scopes", response_model=RpcResponsePayload)
async def get_session_change_scopes(
    session_id: str,
    user_id: str = Depends(current_user_id),
    store: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
) -> RpcResponsePayload:
    """What the Changes sheet's scope menu can offer.

    Proxies the connector's read-only `git.scopes`: ready-made `base`/`head`
    pairs for All / Own edits / Pushed commits, plus the branch's commits
    for `scope=commit`. A connector that predates `git.scopes` answers
    `supported: false`; the client then keeps the fixed branch view.
    """

    session = await _changes_session(session_id, user_id, store, manager)
    _, _, change_paths = await _session_change_rows(store, session_id)
    try:
        result: Any = await request_connector(
            manager,
            session.connectorId,
            "git.scopes",
            {"sessionId": session_id, "root": session.cwd, "paths": change_paths},
            timeout=SCOPES_TIMEOUT_SECONDS,
        )
    except ConnectorUpstreamError as exc:
        if _UNSUPPORTED_METHOD_MARKER in (exc.detail or ""):
            return RpcResponsePayload(ok=True, result={"supported": False})
        raise_connector_service_error(exc)
        raise  # unreachable
    except ConnectorServiceError as exc:
        raise_connector_service_error(exc)
        raise  # unreachable
    if not isinstance(result, dict) or not isinstance(result.get("options", []), list):
        raise HTTPException(status_code=502, detail="invalid git scopes response")
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_SCOPES_RESPONSE_BYTES:
        raise HTTPException(status_code=502, detail="git scopes response exceeds the size limit")
    return RpcResponsePayload(ok=True, result={**result, "supported": True})


@router.get("/{session_id}/changes", response_model=RpcResponsePayload)
async def get_session_changes(
    session_id: str,
    scope: str = Query(default="branch"),
    base: str | None = Query(default=None, max_length=200),
    head: str | None = Query(default=None, max_length=200),
    commit: str | None = Query(default=None, max_length=64),
    user_id: str = Depends(current_user_id),
    store: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
) -> RpcResponsePayload:
    """The session workspace's read-only git diff.

    `scope=branch`: the connector resolves the repository from the session
    cwd and diffs the worktree (or `head`, when given) against `base`. With
    no `base`, the connector uses the fork point from the integration line
    (`origin/core|main|master`), else the upstream's, else `HEAD`.

    `scope=commit`: one commit's own diff, `<commit>^..<commit>` (first
    parent). `commit` is a SHA from the scope menu; `base`/`head` must not be
    sent with it. A root commit has no parent and is never listed by the
    menu (its list is `<fork point>..HEAD`).
    """

    if scope not in SUPPORTED_SCOPES:
        raise HTTPException(status_code=422, detail="unsupported changes scope")
    base = _checked_revision(base, "base")
    head = _checked_revision(head, "head")
    if scope == "commit":
        if base is not None or head is not None:
            raise HTTPException(
                status_code=422, detail="scope=commit does not take base or head"
            )
        if not commit or not _COMMIT_RE.fullmatch(commit):
            raise HTTPException(status_code=422, detail="scope=commit needs a commit sha")
        base, head = f"{commit}^", commit
    elif commit:
        raise HTTPException(status_code=422, detail="commit is only valid with scope=commit")
    session = await _changes_session(session_id, user_id, store, manager)
    change_items, change_rows_truncated, change_paths = await _session_change_rows(
        store, session_id
    )

    try:
        result: Any = await request_connector(
            manager,
            session.connectorId,
            "git.diff",
            {
                "sessionId": session_id,
                "root": session.cwd,
                "base": base,
                "head": head,
                "maxBytes": MAX_CHANGES_BYTES,
                "maxFiles": MAX_CHANGES_FILES,
                "paths": change_paths,
            },
            timeout=CHANGES_TIMEOUT_SECONDS,
        )
    except ConnectorServiceError as exc:
        raise_connector_service_error(exc)
        raise  # unreachable

    if not isinstance(result, dict):
        raise HTTPException(status_code=502, detail="invalid git diff response")
    # A file outside every repository (a memory note, a scratch file) has no
    # branch diff. Its own turn row still carries the patch, so show that
    # instead of the "not a git repository" empty state. A commit scope has
    # no turn equivalent: it stays the connector's answer.
    if not result.get("isGit") and scope == "branch":
        # A row-truncated window can start a chain in the middle; replaying
        # that suffix is not the session's cumulative diff. Keep the per-edit
        # patches and say the payload is truncated instead.
        chains = (
            []
            if change_rows_truncated
            else _edit_chains(change_items, session.cwd)
        )
        cumulative = await _cumulative_changes(manager, session, chains)
        fallback = _turn_changes(
            change_items, session.cwd, truncated_rows=change_rows_truncated
        )
        merged = _merge_changes(
            cumulative,
            fallback,
            session.cwd,
            truncated_rows=change_rows_truncated,
        )
        if merged is not None:
            result = merged
    files = result.get("files")
    if isinstance(files, list) and len(files) > MAX_CHANGES_FILES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the file limit")
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_CHANGES_RESPONSE_BYTES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the size limit")
    if scope == "commit":
        result = {**result, "scope": "commit", "commit": commit}
    return RpcResponsePayload(ok=True, result=result)

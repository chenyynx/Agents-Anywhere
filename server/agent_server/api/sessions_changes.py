from __future__ import annotations

import json
import logging
import os
from typing import Any

from fastapi import APIRouter, Depends, HTTPException, Query

from agent_server.api.connector_common import raise_connector_service_error
from agent_server.core.models import RpcResponsePayload
from agent_server.deps import current_user_id, get_rpc, get_store
from agent_server.infra.connector_rpc import ConnectorRpcManager
from agent_server.infra.repositories.facade import Store
from agent_server.services.connector_rpc import ConnectorServiceError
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

SUPPORTED_SCOPES = frozenset({"branch"})
MAX_CHANGE_PATHS = 50
#: The non-git fallback renders the turn's own `file_change` entries; keep the
#: same file ceiling as a git page so a mobile response stays bounded.
MAX_TURN_FILES = 500
#: One file's reconstructed patch shares the git page's per-file ceiling.
MAX_TURN_PATCH_CHARS = 256_000
MAX_EDIT_STEPS = 200
#: The RPC frame is capped at 16 MiB; JSON escaping of old/new snippets can
#: expand them, so the chain budget stays well below the frame limit.
MAX_EDIT_CHARS = 4 * 1024 * 1024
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


def _line_stat_state(content: dict[str, Any]) -> str:
    """How the item's own lineStat classifies a Write.

    The connector's `changes[].action` says "add" for every Write, so it
    cannot distinguish a create from an overwrite. The settled lineStat can:
    a counted Write is a create; `skipped` is the official Write-update
    verdict; anything else is not evidence of a create.
    """

    stat = content.get("lineStat")
    if not isinstance(stat, dict):
        return "missing"
    if stat.get("skipped") is True:
        return "skipped"
    if stat.get("uncounted") is True:
        return "uncounted"
    if isinstance(stat.get("addedLineCount"), int):
        return "counted"
    return "missing"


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
    return patch, count


def _diff_counts(patch: str) -> tuple[int, int]:
    """Count added/removed lines, skipping the `---`/`+++` file headers."""

    added = 0
    removed = 0
    for line in patch.splitlines():
        if line.startswith(("+++", "---")):
            continue
        if line.startswith("+"):
            added += 1
        elif line.startswith("-"):
            removed += 1
    return added, removed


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


def _turn_changes(items: list[Any], root: str) -> dict[str, Any] | None:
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
        changes = content.get("changes")
        if not isinstance(changes, list):
            continue
        for change in changes:
            if not isinstance(change, dict):
                continue
            path = change.get("path")
            if not isinstance(path, str) or not path.strip():
                continue
            patch = change.get("diff")
            if not isinstance(patch, str):
                patch = ""
            action = _action(change.get("action"))
            tool = change.get("toolName") or content.get("toolName")
            if tool == "Write":
                # `changes[].diff` for a Write is the raw file body, not a
                # unified diff, and `action` is always "add". Only a counted
                # lineStat proves this was a create; an update (skipped) or
                # an unknown result has no reconstructible pre-image, so it
                # must not be rendered as a whole-file addition.
                if _line_stat_state(content) != "counted":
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
    truncated = False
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


def _edit_chains(items: list[Any]) -> list[dict[str, Any]]:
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
            steps = chains.setdefault(path, [])
            if len(steps) >= MAX_EDIT_STEPS:
                # Do not silently reconstruct from a prefix: a partial chain
                # starts at an intermediate body and would understate the
                # session. The per-edit fallback keeps every hunk.
                steps.append({"action": "unsupported"})
                continue
            action = _action(change.get("action"))
            tool = change.get("toolName") or item_tool
            if action in ("create", "add"):
                if tool == "Write" and _line_stat_state(content) != "counted":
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
            if tool == "Edit":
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
            if tool == "MultiEdit":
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
            steps.append({"action": "overwrite" if tool == "Write" else "unsupported"})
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
    truncated = bool(cumulative.get("truncated")) or bool(
        isinstance(fallback, dict) and fallback.get("truncated")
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


@router.get("/{session_id}/changes", response_model=RpcResponsePayload)
async def get_session_changes(
    session_id: str,
    scope: str = Query(default="branch"),
    base: str | None = Query(default=None, max_length=200),
    head: str | None = Query(default=None, max_length=200),
    user_id: str = Depends(current_user_id),
    store: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
) -> RpcResponsePayload:
    """The session workspace's read-only git diff.

    v1 supports only `scope=branch`: the connector resolves the repository
    from the session cwd and diffs the worktree (or `head`, when given)
    against `base`. With no `base`, the connector uses the merge-base with the
    branch's upstream when one exists, otherwise `HEAD` (uncommitted work).
    """

    if scope not in SUPPORTED_SCOPES:
        raise HTTPException(status_code=422, detail="unsupported changes scope")
    try:
        session = await local_rpc_session(session_id, user_id, store, manager)
    except WorkspaceSessionNotFoundError:
        raise HTTPException(status_code=404, detail="session not found") from None
    except WorkspaceServiceError as exc:
        raise HTTPException(status_code=422, detail=exc.detail) from None
    except ConnectorServiceError as exc:
        raise_connector_service_error(exc)
        raise  # unreachable; the helper always raises

    # A session can run from a parent directory while editing a git worktree
    # below it (`cwd=/home/ubuntu`, edits in `/home/ubuntu/<worktree>`). The
    # repository is then invisible to `git rev-parse <cwd>`, so the connector
    # also receives the recent file positions as a bounded fallback.
    change_items: list[Any] = []
    try:
        change_items, _ = await store.list_timeline_file_changes(
            session_id=session_id, limit=MAX_TURN_FILES + 1
        )
        change_paths = _change_paths(change_items)
    except Exception:
        logger.warning(
            "timeline file-change read failed while resolving change paths",
            exc_info=True,
        )
        change_paths = []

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
    # instead of the "not a git repository" empty state.
    if not result.get("isGit"):
        chains = _edit_chains(change_items)
        cumulative = await _cumulative_changes(manager, session, chains)
        fallback = _turn_changes(change_items, session.cwd)
        merged = _merge_changes(cumulative, fallback, session.cwd)
        if merged is not None:
            result = merged
    files = result.get("files")
    if isinstance(files, list) and len(files) > MAX_CHANGES_FILES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the file limit")
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_CHANGES_RESPONSE_BYTES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the size limit")
    return RpcResponsePayload(ok=True, result=result)

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import sys
import time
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

SUPPORTED_SCOPES = frozenset({"branch", "commit", "turn"})
#: `scope=turn` (M4b part 2): the turns the scope menu lists, newest first.
#: Each entry is small (an id of at most `MAX_TURN_ID_CHARS` plus counts), so
#: the list stays far below `MAX_SCOPES_RESPONSE_BYTES`.
MAX_SCOPE_TURNS = 20
#: The connector's own ceiling for a turn id (`MAX_TURN_ID_LENGTH` in
#: `connector_notifications`); a longer `turn` cannot name a stored turn.
MAX_TURN_ID_CHARS = 256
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
#: Kill switch for merging the session's files outside the repository into a
#: repository page (M4b). Set to 0/off for the repository-only page.
OUTSIDE_REPO_FLAG_ENV = "AGENT_SERVER_CHANGES_OUTSIDE_REPO"
#: The iOS client's `URLSessionConfiguration.timeoutIntervalForRequest` is
#: 30 s (`APIClient.swift`), and this endpoint sends no byte before the page
#: is complete. Optional work after `git.diff` (the cumulative
#: reconstruction) only runs inside this budget, measured from the start of
#: the request; past it the page falls back to the per-edit patches instead
#: of risking a client-side timeout.
CHANGES_REQUEST_BUDGET_SECONDS = 25.0
#: Below this much remaining budget a cumulative round trip is not worth
#: starting; the per-edit patches are already in hand.
MIN_CUMULATIVE_SECONDS = 1.0
#: Every path sent to the connector is a real file name: PATH_MAX is 4096 on
#: Linux. Longer strings are model output that cannot name a file.
MAX_PATH_CHARS = 4096
#: An older connector reads at most a 1 MiB inbound frame. `paths` and
#: `classifyPaths` each stay below this many encoded bytes, so one
#: `git.diff` request never approaches that frame whatever the timeline says.
MAX_PATH_LIST_BYTES = 256 * 1024
#: Of the request budget, what the connector's classification must leave for
#: the merge after it (the cumulative round trip needs at least
#: `MIN_CUMULATIVE_SECONDS`). The connector takes at most its own 5 s of the
#: rest, measured from when it receives `git.diff`.
CLASSIFY_RESERVE_SECONDS = 1.0
#: Keys the connector adds to a `git.diff` answer for the server only.
_OUTSIDE_REPLY_KEYS = (
    "outsidePaths",
    "outsideAliases",
    "outsideIgnored",
    "classifyIncomplete",
)

logger = logging.getLogger(__name__)
#: The request-budget clock (a seam for tests; never the event loop's).
_monotonic = time.monotonic


def _change_paths(items: list[Any]) -> list[str]:
    """The file positions of the session's file-change tool calls, deduped.

    `content.path` is the single-file shape; multi-file calls carry
    `content.changes[].path`. Only a bounded, order-preserving sample is
    sent to the connector; it uses them solely to locate a repository.

    With the outside-repository merge on, each path is also bounded (at most
    `MAX_PATH_CHARS`, `MAX_PATH_LIST_BYTES` in total) so `paths` plus
    `classifyPaths` stay far below an older connector's 1 MiB frame; with it
    off the list is exactly what it was before M4b.
    """

    paths: list[str] = []
    seen: set[str] = set()
    total = 0
    bounded = _outside_repo_enabled()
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
            if bounded:
                if len(path) > MAX_PATH_CHARS:
                    continue
                size = _encoded_size(path) + 1
                if total + size > MAX_PATH_LIST_BYTES:
                    return paths
                total += size
            seen.add(path)
            paths.append(path)
            if len(paths) >= MAX_CHANGE_PATHS:
                return paths
    return paths


def _row_changes(
    content: dict[str, Any], *, path_shape: bool | None = None
) -> list[Any] | None:
    """A file-change row's per-file changes, in either producer shape.

    Multi-file calls carry `changes[]`. Codex's native `fileChange` item can
    arrive with only `content.path` (+ `patch`/`diff`, `action`) and no
    `changes`; the turn pill's `collectFiles` counts that file, so the page
    reads it too, as a one-entry list. A non-empty `changes[]` always wins, so
    one edit is never read twice (the pill takes the union of `content.path`
    and `changes[].path`; a row whose two disagree is counted once more there,
    see the API doc).

    The path-only reading ships with the outside-repository merge and is off
    with it (`AGENT_SERVER_CHANGES_OUTSIDE_REPO=0`): the non-Git page is then
    exactly what it was before M4b. ``path_shape`` overrides the flag: the
    turn scope (M4b part 2) is new and always reads both shapes.
    """

    changes = content.get("changes")
    if isinstance(changes, list) and changes:
        return changes
    if not (_outside_repo_enabled() if path_shape is None else path_shape):
        return changes if isinstance(changes, list) else None
    path = content.get("path")
    if isinstance(path, str) and path.strip():
        patch = content.get("patch")
        if not isinstance(patch, str):
            patch = content.get("diff")
        return [
            {
                "path": path,
                "diff": patch if isinstance(patch, str) else "",
                "action": content.get("action"),
            }
        ]
    return changes if isinstance(changes, list) else None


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
    items: list[Any],
    root: str,
    *,
    truncated_rows: bool = False,
    only: frozenset[str] | None = None,
    alias: dict[str, str] | None = None,
    max_chars: int | None = None,
    path_shape: bool | None = None,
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
        changes = _row_changes(content, path_shape=path_shape)
        if changes is None:
            continue
        for change in changes:
            if not isinstance(change, dict):
                continue
            path = change.get("path")
            if not isinstance(path, str) or not path.strip():
                continue
            path = _canonical_path(root, path)
            if alias:
                path = alias.get(path, path)
            if only is not None and path not in only:
                continue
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
    budget = MAX_CHANGES_BYTES if max_chars is None else max_chars
    for entry in entries.values():
        patch = "".join(
            part if part.endswith("\n") else part + "\n"
            for part in entry["patches"]
        )
        if len(patch) > MAX_TURN_PATCH_CHARS:
            patch = patch[:MAX_TURN_PATCH_CHARS]
            entry["truncated"] = True
        if total_chars + len(patch) > budget:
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


def _edit_chains(
    items: list[Any],
    root: str,
    *,
    only: frozenset[str] | None = None,
    alias: dict[str, str] | None = None,
) -> list[dict[str, Any]]:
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
        changes = _row_changes(content)
        if changes is None:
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
            if alias:
                path = alias.get(path, path)
            if only is not None and path not in only:
                continue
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
    *,
    deadline: float | None = None,
) -> dict[str, Any] | None:
    """The connector's cumulative reconstruction, or None to concatenate.

    ``deadline`` is a `time.monotonic()` instant: the round trip gets what is
    left of the request budget (at most `CUMULATIVE_TIMEOUT_SECONDS`) and is
    skipped when too little is left, so the page stays inside the client's
    request timeout.
    """

    if not chains or not _cumulative_enabled():
        return None
    timeout = CUMULATIVE_TIMEOUT_SECONDS
    if deadline is not None:
        timeout = min(timeout, deadline - _monotonic())
        if timeout < MIN_CUMULATIVE_SECONDS:
            logger.info("cumulative diff skipped: request budget spent")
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
            timeout=timeout,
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


def _outside_repo_enabled() -> bool:
    return os.environ.get(OUTSIDE_REPO_FLAG_ENV, "1").strip().lower() not in {
        "0",
        "false",
        "no",
        "off",
    }


def _edited_paths(items: list[Any], root: str) -> tuple[list[str], bool]:
    """Every file the session's settled file-change rows name, canonical.

    The same row filter as `_turn_changes`: a failed, synthetic, or live row
    is not evidence that a file changed. Deduped, bounded by the page's file
    ceiling and by `MAX_PATH_LIST_BYTES` (an older connector's 1 MiB inbound
    frame). A path longer than `MAX_PATH_CHARS` cannot name a file and is
    skipped; so is anything inside a `.git` directory (git's own internals
    are never merged into a page). These are the candidates the connector
    sorts into "this repository" and "elsewhere". The flag says a bound cut
    candidates off, so the page's outside-repository part may be incomplete.

    The rows are walked newest first, so a bound drops the files edited
    longest ago rather than the ones the user just saw change; the kept
    paths are returned oldest first (ordered by each file's latest edit).
    """

    blocks: list[list[str]] = []
    seen: set[str] = set()
    count = 0
    total = 0
    cut = False
    for item in reversed(items):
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
        changes = _row_changes(content)
        if changes is None:
            continue
        block: list[str] = []
        for change in changes:
            if not isinstance(change, dict):
                continue
            raw = change.get("path")
            if not isinstance(raw, str) or not raw.strip():
                continue
            if len(raw) > MAX_PATH_CHARS:
                continue
            path = _canonical_path(root, raw)
            if path in seen:
                continue
            if ".git" in re.split(r"[\\/]", path):
                continue
            size = _encoded_size(path) + 1
            if count >= MAX_TURN_FILES or total + size > MAX_PATH_LIST_BYTES:
                cut = True
                break
            count += 1
            total += size
            seen.add(path)
            block.append(path)
        blocks.append(block)
        if cut:
            break
    paths = [path for block in reversed(blocks) for path in block]
    return paths, cut


def _encoded_size(value: Any) -> int:
    return len(json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8"))


def _literally_under(root: str | None, path: str) -> bool:
    """Whether ``path`` is spelled inside ``root`` (no filesystem access).

    `fs.cumulativeDiff` reads only files inside the session cwd; a chain for
    anything else (`~/...`, another tree) can only come back empty, so it is
    not sent. A symlinked spelling misjudged here only falls back to the
    per-edit patches, never to a wrong patch.
    """

    if not root or not path.startswith("/") or not root.startswith("/"):
        return False
    base = os.path.normpath(root)
    try:
        return os.path.commonpath([base, path]) == base
    except ValueError:
        return False


def _with_outside_flag(
    result: dict[str, Any], incomplete: bool, windowed: bool = False
) -> dict[str, Any]:
    """``result`` with the outside part's flags that apply and fit.

    `outsideIncomplete: true`: the outside part may be incomplete (a file
    did not fit, the candidates were capped, or classification stopped
    early). `outsideWindowed: true`: the session has more file-change
    rows than the window read, so files edited only before it are unknown.
    The flags are extras too: a page that fits only without them is returned
    without them rather than refused with a 502 (`outsideIncomplete` first).
    """

    flagged = result
    for key, on in (("outsideIncomplete", incomplete), ("outsideWindowed", windowed)):
        if not on:
            continue
        candidate = {**flagged, key: True}
        if _encoded_size(candidate) <= MAX_CHANGES_RESPONSE_BYTES:
            flagged = candidate
    return flagged


async def _with_outside_repo_files(
    manager: ConnectorRpcManager,
    session: Any,
    result: dict[str, Any],
    reply: dict[str, Any],
    *,
    candidates: list[str],
    candidates_incomplete: bool,
    items: list[Any],
    rows_truncated: bool,
    deadline: float | None,
) -> dict[str, Any]:
    """Merge the session's edits outside the repository into its page.

    The turn pill sums every `file_change` row; a repository page showed only
    the repository, so edits to memory notes or scratch files elsewhere made
    the pill and the page disagree. The connector names which of the
    session's files the repository's diff cannot show (`outsidePaths`, by
    filesystem identity and git's own listing, so symlinks, worktrees, and
    nested repositories are sorted on its side). Those files go through the
    non-git path (cumulative reconstruction, per-edit fallback) and are
    appended after the git files, each marked `outsideRepo: true` with its
    own `source`.

    The repository part is never touched, and neither is `truncated`: it
    stays the git page's own verdict ("too many changes"). When the outside
    part may be incomplete it sets the separate `outsideIncomplete: true`
    instead: a file the server knows of did not fit (the shared budget, a
    page that is itself truncated), or not every candidate could be sorted
    (the candidate bound, the connector's bounds or time budget), so a file
    may or may not be missing. When the budget is short the most recently
    edited files are kept. A row
    window that is itself cut (older rows unread) sets `outsideWindowed: true`.
    Files inside the repository's tree that `.gitignore` hides
    (`outsideIgnored`) are marked `ignored: true` as well. A connector
    without `outsidePaths` (older build) leaves the page exactly as before.
    """

    outside = reply.get("outsidePaths")
    if not isinstance(outside, list):
        return result
    git_files = result.get("files")
    if not isinstance(git_files, list):
        return result
    incomplete = candidates_incomplete or reply.get("classifyIncomplete") is True
    windowed = rows_truncated
    cwd = session.cwd
    # Only paths the server itself sent are trusted back.
    allowed = set(candidates)
    primaries = [
        path for path in dict.fromkeys(outside) if isinstance(path, str) and path in allowed
    ]
    # One file spelled two ways (`~/n.md` and `/home/u/n.md`) is one entry.
    # The connector names the extra spellings; each group is shown under a
    # spelling inside the cwd when it has one, so its chain can be replayed.
    groups: dict[str, list[str]] = {path: [path] for path in primaries}
    raw_aliases = reply.get("outsideAliases")
    if isinstance(raw_aliases, dict):
        for spelling, primary in raw_aliases.items():
            if (
                isinstance(spelling, str)
                and isinstance(primary, str)
                and spelling in allowed
                and primary in groups
                and spelling not in groups
            ):
                groups[primary].append(spelling)
    # Git already lists a file it owns; an outside entry for the same
    # absolute file (`root` + relative path) would show it twice.
    repo_root = result.get("root")
    taken: set[str] = set()
    for file in git_files:
        if not isinstance(file, dict):
            continue
        for key in ("path", "oldPath"):
            value = file.get(key)
            if not isinstance(value, str) or not value:
                continue
            taken.add(value)
            if isinstance(repo_root, str) and repo_root.startswith("/"):
                taken.add(os.path.normpath(os.path.join(repo_root, value)))
    raw_ignored = reply.get("outsideIgnored")
    ignored_primaries = (
        {path for path in raw_ignored if isinstance(path, str) and path in groups}
        if isinstance(raw_ignored, list)
        else set()
    )
    alias: dict[str, str] = {}
    ignored: set[str] = set()
    for primary, members in groups.items():
        if any(member in taken for member in members):
            continue
        shown = next((m for m in members if _literally_under(cwd, m)), members[0])
        for member in members:
            alias[member] = shown
        if primary in ignored_primaries:
            ignored.add(shown)
    only = frozenset(alias.values())
    if not only:
        return _with_outside_flag(result, incomplete, windowed)
    if result.get("truncated"):
        # The git page is already cut at its ceiling; files appended after it
        # would sit under its "only the first files" footer. They are left
        # out and flagged instead.
        return _with_outside_flag(result, True, windowed)

    chain_only = frozenset(path for path in only if _literally_under(cwd, path))
    chains = (
        []
        if rows_truncated or not chain_only
        else _edit_chains(items, cwd, only=chain_only, alias=alias)
    )
    cumulative = await _cumulative_changes(manager, session, chains, deadline=deadline)
    # Unbounded here: the shared page budget below is the only cut, so a
    # file is never lost to a second, private budget.
    fallback = _turn_changes(
        items,
        cwd,
        truncated_rows=rows_truncated,
        only=only,
        alias=alias,
        max_chars=sys.maxsize,
    )
    ordered: dict[str, tuple[dict[str, Any], str]] = {}
    for file in (fallback or {}).get("files", []):
        if isinstance(file, dict) and isinstance(file.get("path"), str):
            ordered[file["path"]] = (file, "turn")
    cumulative_files = cumulative.get("files") if isinstance(cumulative, dict) else None
    for file in cumulative_files if isinstance(cumulative_files, list) else []:
        # A cumulative result for a path the server did not ask about (or a
        # truncated reconstruction that skipped one) never hides a file: the
        # per-edit entry stays. `truncated` on the reconstruction itself does
        # not matter once every file has an entry.
        if (
            isinstance(file, dict)
            and isinstance(file.get("path"), str)
            and file["path"] in chain_only
        ):
            ordered[file["path"]] = (file, "cumulative")
    if not ordered:
        return _with_outside_flag(result, incomplete, windowed)

    remaining_files = MAX_CHANGES_FILES - len(git_files)
    # Raw patch budget in UTF-8 bytes, the unit the connector's `maxBytes`
    # (and so the git page) uses.
    remaining_bytes = MAX_CHANGES_BYTES - sum(
        len(file["patch"].encode("utf-8"))
        for file in git_files
        if isinstance(file, dict) and isinstance(file.get("patch"), str)
    )
    # The budget is spent on the most recently edited files first, so a page
    # that cannot hold them all drops the files edited longest ago, never the
    # ones the user just saw change. `candidates` is ordered by each file's
    # latest edit (oldest first); a group ranks by its newest spelling. The
    # kept files go back to the display order afterwards.
    recency: dict[str, int] = {}
    for index, path in enumerate(candidates):
        shown = alias.get(path)
        if shown is not None:
            recency[shown] = max(recency.get(shown, -1), index)
    display = {path: index for index, path in enumerate(ordered)}
    newest_first = sorted(
        ordered.items(), key=lambda pair: recency.get(pair[0], -1), reverse=True
    )
    added: list[dict[str, Any]] = []
    for path, (file, source) in newest_first:
        if path in taken:
            continue
        patch = file.get("patch") if isinstance(file.get("patch"), str) else ""
        size = len(patch.encode("utf-8"))
        if remaining_files <= 0 or size > remaining_bytes:
            # A smaller file later in the list may still fit.
            incomplete = True
            continue
        remaining_files -= 1
        remaining_bytes -= size
        taken.add(path)
        entry = {**file, "source": source, "outsideRepo": True}
        if path in ignored:
            entry["ignored"] = True
        added.append(entry)
    # JSON escaping can grow a patch several-fold; the extras must never be
    # the reason a page that fit on its own is refused with a 502. The base
    # is measured with the flag set and a margin for `fileCount`'s digits;
    # each file adds its own encoding plus a separator comma. A base that
    # does not fit takes no extras at all.
    base_size = (
        _encoded_size({**result, "outsideIncomplete": True, "outsideWindowed": True}) + 8
    )
    if base_size > MAX_CHANGES_RESPONSE_BYTES:
        if added:
            incomplete = True
        added = []
    else:
        sizes = [_encoded_size(file) + 1 for file in added]
        total = base_size + sum(sizes)
        while added and total > MAX_CHANGES_RESPONSE_BYTES:
            added.pop()
            total -= sizes.pop()
            incomplete = True
    if not added:
        return _with_outside_flag(result, incomplete, windowed)
    added.sort(key=lambda file: display[file["path"]])
    merged = {
        **result,
        "files": [*git_files, *added],
        "fileCount": len(git_files) + len(added),
    }
    return _with_outside_flag(merged, incomplete, windowed)


# --- M4b part 2: one turn's own edits (`scope=turn`) -----------------------


def _row_turn_id(item: Any) -> str | None:
    """The Runtime turn a timeline row belongs to (`source.turnId`).

    The connector declares it on every row it writes, and the end-of-turn
    pill groups `file_change` rows by exactly this id, so the turn scope
    and the pill agree on what "this turn" is. Rows written by connectors
    that predate the field have none and belong to no turn.
    """

    source = getattr(item, "source", None)
    if isinstance(source, dict):
        turn_id = source.get("turnId")
    else:
        turn_id = getattr(source, "turnId", None)
    if not isinstance(turn_id, str) or not turn_id or len(turn_id) > MAX_TURN_ID_CHARS:
        return None
    return turn_id


def _settled_change_content(item: Any) -> dict[str, Any] | None:
    """A file-change row's content when it is evidence that a file changed.

    The same filter as `_turn_changes`: failed, synthetic, and live rows are
    not.
    """

    content = getattr(item, "content", None)
    if not isinstance(content, dict) or content.get("kind") != "file_change":
        return None
    if content.get("isError") is True:
        return None
    if content.get("synthetic") is True or content.get("missingResult") is True:
        return None
    if getattr(item, "status", None) in (
        "running",
        "pending",
        "waiting_approval",
        "unknown",
    ):
        return None
    return content


def _is_child_row(item: Any) -> bool:
    """A sub-agent child row (`content.parentItemId`), the same test the
    timeline repository uses. The iOS first page and older pages exclude
    these rows (live-pushed child rows do reach the iOS window), so they never
    decide the server's turn order; the pill passes its own turn id."""

    content = getattr(item, "content", None)
    return isinstance(content, dict) and bool(content.get("parentItemId"))


def _turns_whole_in_window(items: list[Any]) -> set[str]:
    """The turns whose every row is provably inside the row window.

    Rows are in creation order, and a session runs one main turn at a time,
    so main (non-child) rows of different turns never interleave: a main row
    of another turn before a turn's first main row means that turn started
    after it, inside the window. Child rows of a background agent can land
    on the turn that dispatched it long after later turns ran, so they prove
    nothing, and a turn with only child rows in the window is never proven.
    """

    whole: set[str] = set()
    seen_main: set[str] = set()
    for item in items:
        if _is_child_row(item):
            continue
        turn_id = _row_turn_id(item)
        if turn_id is None or turn_id in seen_main:
            continue
        if seen_main:
            whole.add(turn_id)
        seen_main.add(turn_id)
    return whole


def _turn_summaries(
    items: list[Any], root: str, *, rows_truncated: bool
) -> tuple[list[dict[str, Any]], bool]:
    """The turns the file-change window holds, newest first, and whether the
    list may be missing turns.

    A turn is listed when at least one of its settled rows names a file;
    `fileCount` is how many distinct files those rows name (the page can show
    fewer: a Write overwrite has no diff to show). Newest is by each turn's
    latest settled main row, as the iOS first page holds them: a background
    agent's child rows keep landing on the turn that dispatched it after
    later turns ran, and must not lift that older turn above the one the pill
    shows. A turn with no settled main row in the window sorts after every
    turn that has one, by its latest row. `partial` marks a turn whose older
    rows may lie beyond a cut window (see `_turns_whole_in_window`). The list
    is cut at `MAX_SCOPE_TURNS`, and a cut window may hide older turns;
    either sets the flag.
    """

    turns: dict[str, dict[str, Any]] = {}
    for index, item in enumerate(items):
        turn_id = _row_turn_id(item)
        if turn_id is None:
            continue
        entry = turns.get(turn_id)
        if entry is None:
            entry = {
                "paths": set(),
                "last": index,
                "lastMain": None,
                "startedAt": getattr(item, "createdAt", None),
                "endedAt": None,
            }
            turns[turn_id] = entry
        entry["last"] = index
        updated = getattr(item, "updatedAt", None) or getattr(item, "createdAt", None)
        if isinstance(updated, str):
            entry["endedAt"] = updated
        content = _settled_change_content(item)
        if content is None:
            continue
        if not _is_child_row(item):
            entry["lastMain"] = index
        for change in _row_changes(content, path_shape=True) or []:
            if not isinstance(change, dict):
                continue
            path = change.get("path")
            if isinstance(path, str) and path.strip() and len(path) <= MAX_PATH_CHARS:
                entry["paths"].add(_canonical_path(root, path))
    listed = sorted(
        ((turn_id, entry) for turn_id, entry in turns.items() if entry["paths"]),
        key=lambda pair: (
            pair[1]["lastMain"] is not None,
            pair[1]["lastMain"] if pair[1]["lastMain"] is not None else -1,
            pair[1]["last"],
        ),
        reverse=True,
    )
    cut = len(listed) > MAX_SCOPE_TURNS or rows_truncated
    whole = _turns_whole_in_window(items) if rows_truncated else set()
    result = [
        {
            "id": turn_id,
            "fileCount": len(entry["paths"]),
            "startedAt": entry["startedAt"]
            if isinstance(entry["startedAt"], str)
            else None,
            "endedAt": entry["endedAt"],
            "partial": rows_truncated and turn_id not in whole,
        }
        for turn_id, entry in listed[:MAX_SCOPE_TURNS]
    ]
    return result, cut


def _turn_scope_fields(
    items: list[Any], root: str, *, rows_truncated: bool
) -> dict[str, Any]:
    """The scope menu's turn data: a capability flag plus the turns.

    Computed from the server's own timeline, so it is there for every
    connector version, including one without `git.scopes`.
    """

    turns, cut = _turn_summaries(items, root, rows_truncated=rows_truncated)
    return {"turnScope": True, "turns": turns, "turnsTruncated": cut}


def _display_path(root: str, path: str) -> str:
    """A turn file's path relative to the session cwd when it is spelled
    inside it, else as stored. Relative to the cwd, not to a repository: this
    scope never asks git, so when the cwd is above the repository the same
    file reads `repo/src/a.ts` here and `src/a.ts` on the git page."""

    if path != root and _literally_under(root, path):
        return os.path.relpath(path, os.path.normpath(root))
    return path


def _turn_scope_page(
    items: list[Any],
    root: str,
    turn_id: str | None,
    *,
    rows_truncated: bool,
) -> dict[str, Any]:
    """One turn's own edits: the concatenation of its `file_change` patches.

    Only the turn's rows count, so later turns and the user's own edits
    never show through. The payload carries no payload-level `source` (the
    sheet keeps its scope menu); each file carries `source: "turn"`.
    `truncated` is the page's own "not everything is here": a cut patch
    budget or file ceiling, or a turn whose older rows may lie beyond a cut
    row window (`_turns_whole_in_window`).
    """

    selected = [item for item in items if _row_turn_id(item) == turn_id] if turn_id else []
    partial = bool(
        rows_truncated
        and turn_id is not None
        and turn_id not in _turns_whole_in_window(items)
    )
    page = (
        _turn_changes(selected, root, truncated_rows=partial, path_shape=True)
        if selected
        else None
    )
    files: list[dict[str, Any]] = []
    truncated = partial
    if page is not None:
        truncated = bool(page.get("truncated"))
        for file in page.get("files", []):
            files.append(
                {**file, "path": _display_path(root, file["path"]), "source": "turn"}
            )
    result: dict[str, Any] = {
        "isGit": True,
        "root": root,
        "base": "turn",
        "head": None,
        "files": files,
        "fileCount": len(files),
        "truncated": truncated,
        "scope": "turn",
        "turn": turn_id,
    }
    # JSON escaping can grow a patch several-fold. A turn page is never
    # refused with a 502 for its size: the last files are dropped instead.
    sizes = [_encoded_size(file) + 1 for file in files]
    total = _encoded_size({**result, "files": [], "truncated": True}) + 8 + sum(sizes)
    while files and total > MAX_CHANGES_RESPONSE_BYTES:
        files.pop()
        total -= sizes.pop()
        truncated = True
    if truncated != result["truncated"] or len(files) != result["fileCount"]:
        result = {**result, "files": files, "fileCount": len(files), "truncated": truncated}
    return result


async def _turn_scope_rows(
    store: Store, session_id: str, deadline: float
) -> tuple[list[Any], bool]:
    """The file-change window for `scope=turn`.

    Unlike the git pages (where the timeline only helps locate the
    repository), this read *is* the page: a failure is an error, never an
    empty turn, and the read gets what is left of the request budget.
    """

    remaining = deadline - _monotonic()
    if remaining <= 0:
        raise HTTPException(status_code=504, detail="turn changes read timed out")
    try:
        return await asyncio.wait_for(
            store.list_timeline_file_changes(
                session_id=session_id, limit=MAX_FILE_CHANGE_ROWS
            ),
            timeout=remaining,
        )
    except TimeoutError:
        raise HTTPException(
            status_code=504, detail="turn changes read timed out"
        ) from None
    except Exception:
        logger.warning("timeline file-change read failed for scope=turn", exc_info=True)
        raise HTTPException(
            status_code=503, detail="session timeline is unavailable"
        ) from None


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

    Every answer also carries the turn scope's data (`turnScope`, `turns`,
    `turnsTruncated`): it is the server's own timeline, so it is there
    whatever the connector supports.
    """

    session = await _changes_session(session_id, user_id, store, manager)
    change_items, change_rows_truncated, change_paths = await _session_change_rows(
        store, session_id
    )
    turn_fields = _turn_scope_fields(
        change_items, session.cwd, rows_truncated=change_rows_truncated
    )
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
            return RpcResponsePayload(ok=True, result={"supported": False, **turn_fields})
        raise_connector_service_error(exc)
        raise  # unreachable
    except ConnectorServiceError as exc:
        raise_connector_service_error(exc)
        raise  # unreachable
    if not isinstance(result, dict) or not isinstance(result.get("options", []), list):
        raise HTTPException(status_code=502, detail="invalid git scopes response")
    result = {**result, "supported": True, **turn_fields}
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_SCOPES_RESPONSE_BYTES:
        raise HTTPException(status_code=502, detail="git scopes response exceeds the size limit")
    return RpcResponsePayload(ok=True, result=result)


@router.get("/{session_id}/changes", response_model=RpcResponsePayload)
async def get_session_changes(
    session_id: str,
    scope: str = Query(default="branch"),
    base: str | None = Query(default=None, max_length=200),
    head: str | None = Query(default=None, max_length=200),
    commit: str | None = Query(default=None, max_length=64),
    turn: str | None = Query(default=None, max_length=MAX_TURN_ID_CHARS),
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

    `scope=turn`: one turn's own edits, the concatenation of the
    `file_change` rows whose `source.turnId` is `turn` (default: the newest
    turn with file changes). Read from the server's timeline alone: no
    connector call, no git, unaffected by later turns or the user's own
    edits. `base`/`head`/`commit` must not be sent with it.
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
    if scope == "turn":
        if base is not None or head is not None:
            raise HTTPException(
                status_code=422, detail="scope=turn does not take base or head"
            )
    elif turn:
        raise HTTPException(status_code=422, detail="turn is only valid with scope=turn")
    deadline = _monotonic() + CHANGES_REQUEST_BUDGET_SECONDS
    session = await _changes_session(session_id, user_id, store, manager)
    if scope == "turn":
        items, rows_truncated = await _turn_scope_rows(store, session_id, deadline)
        turn_id = turn or None
        if turn_id is None:
            turns, _ = _turn_summaries(items, session.cwd, rows_truncated=rows_truncated)
            turn_id = turns[0]["id"] if turns else None
        elif not any(_row_turn_id(item) == turn_id for item in items):
            raise HTTPException(status_code=404, detail="turn not found")
        page = _turn_scope_page(
            items, session.cwd, turn_id, rows_truncated=rows_truncated
        )
        return RpcResponsePayload(ok=True, result=page)
    change_items, change_rows_truncated, change_paths = await _session_change_rows(
        store, session_id
    )

    # A worktree comparison (All / Own edits: no `head`) also shows the
    # session's edits outside the repository. A commit view (`scope=commit`,
    # Pushed commits: `head` set) is a statement about commits and never
    # carries them.
    candidates, candidates_incomplete = (
        _edited_paths(change_items, session.cwd)
        if scope == "branch" and head is None and _outside_repo_enabled()
        else ([], False)
    )
    diff_params: dict[str, Any] = {
        "sessionId": session_id,
        "root": session.cwd,
        "base": base,
        "head": head,
        "maxBytes": MAX_CHANGES_BYTES,
        "maxFiles": MAX_CHANGES_FILES,
        "paths": change_paths,
    }
    if candidates:
        diff_params["classifyPaths"] = candidates
        # Classification runs inside the connector's `git.diff`, after the
        # diff itself: it gets what is left of this request's budget (the
        # connector takes at most 5 s of it). An older connector ignores the
        # key and keeps its own 5 s.
        diff_params["classifyBudgetSeconds"] = round(
            max(0.0, deadline - _monotonic() - CLASSIFY_RESERVE_SECONDS), 3
        )
    try:
        result: Any = await request_connector(
            manager,
            session.connectorId,
            "git.diff",
            diff_params,
            timeout=CHANGES_TIMEOUT_SECONDS,
        )
    except ConnectorServiceError as exc:
        raise_connector_service_error(exc)
        raise  # unreachable

    if not isinstance(result, dict):
        raise HTTPException(status_code=502, detail="invalid git diff response")
    # The classification reply is for the server alone: it leaves the payload
    # here, before any branch, so no path (non-git, commit view, old client)
    # ever forwards it.
    outside_reply = {
        key: result.pop(key) for key in _OUTSIDE_REPLY_KEYS if key in result
    }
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
        # The request budget ships with the outside-repository merge; with it
        # off the non-Git reconstruction keeps its own 20 s as before M4b.
        cumulative = await _cumulative_changes(
            manager,
            session,
            chains,
            deadline=deadline if _outside_repo_enabled() else None,
        )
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
    elif result.get("isGit") and candidates:
        try:
            result = await _with_outside_repo_files(
                manager,
                session,
                result,
                outside_reply,
                candidates=candidates,
                candidates_incomplete=candidates_incomplete,
                items=change_items,
                rows_truncated=change_rows_truncated,
                deadline=deadline,
            )
        except Exception:
            # The merge is an extra on a page that worked without it: any
            # failure keeps the repository-only page.
            logger.warning(
                "merging files outside the repository failed; repository only",
                exc_info=True,
            )
    files = result.get("files")
    if isinstance(files, list) and len(files) > MAX_CHANGES_FILES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the file limit")
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_CHANGES_RESPONSE_BYTES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the size limit")
    if scope == "commit":
        result = {**result, "scope": "commit", "commit": commit}
    return RpcResponsePayload(ok=True, result=result)

from __future__ import annotations

import json
import logging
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
#: How far back the repo-resolution fallback looks for edited paths. The
#: page is session-scoped, but the files that prove which repository the
#: session is working in are the ones the recent turns touched.
RECENT_TIMELINE_LIMIT = 200
MAX_CHANGE_PATHS = 50
#: The non-git fallback renders the turn's own `file_change` entries; keep the
#: same file ceiling as a git page so a mobile response stays bounded.
MAX_TURN_FILES = 500

logger = logging.getLogger(__name__)


def _recent_change_paths(items: list[Any]) -> list[str]:
    """The file positions of the latest file-change tool calls, deduped.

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


def _turn_changes(items: list[Any], root: str) -> dict[str, Any] | None:
    """The turn's own file-change entries as a Changes payload.

    Non-git files (a memory note, a scratch file outside any repository) have
    no branch diff, but the connector's `file_change` rows already carry the
    unified diff. This keeps the sheet useful for them. `source` marks the
    synthesized payload; `isGit` stays true for clients that only look at it
    before `files`, so older builds still render the list.
    """

    by_path: dict[str, dict[str, Any]] = {}
    for item in items:
        content = getattr(item, "content", None)
        if not isinstance(content, dict) or content.get("kind") != "file_change":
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
            action = change.get("action")
            if isinstance(action, dict):
                action = action.get("type")
            status = {
                "create": "added",
                "add": "added",
                "delete": "deleted",
                "remove": "deleted",
            }.get(action, "modified")
            added, removed = _diff_counts(patch)
            by_path[path] = {
                "path": path,
                "oldPath": None,
                "status": status,
                "added": added,
                "removed": removed,
                "binary": False,
                "patch": patch,
                "truncated": False,
            }
    if not by_path:
        return None
    files = list(by_path.values())
    truncated = len(files) > MAX_TURN_FILES
    if truncated:
        files = files[:MAX_TURN_FILES]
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
    recent_items: list[Any] = []
    try:
        recent_items, _ = await store.list_timeline_latest(
            session_id=session_id, limit=RECENT_TIMELINE_LIMIT, main_only=True
        )
        change_paths = _recent_change_paths(recent_items)
    except Exception:
        logger.warning(
            "recent timeline read failed while resolving change paths",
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
        synthesized = _turn_changes(recent_items, session.cwd)
        if synthesized is not None:
            result = synthesized
    files = result.get("files")
    if isinstance(files, list) and len(files) > MAX_CHANGES_FILES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the file limit")
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_CHANGES_RESPONSE_BYTES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the size limit")
    return RpcResponsePayload(ok=True, result=result)

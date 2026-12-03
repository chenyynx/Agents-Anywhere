from __future__ import annotations

import json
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
            },
            timeout=CHANGES_TIMEOUT_SECONDS,
        )
    except ConnectorServiceError as exc:
        raise_connector_service_error(exc)
        raise  # unreachable

    if not isinstance(result, dict):
        raise HTTPException(status_code=502, detail="invalid git diff response")
    files = result.get("files")
    if isinstance(files, list) and len(files) > MAX_CHANGES_FILES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the file limit")
    encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > MAX_CHANGES_RESPONSE_BYTES:
        raise HTTPException(status_code=502, detail="git diff response exceeds the size limit")
    return RpcResponsePayload(ok=True, result=result)

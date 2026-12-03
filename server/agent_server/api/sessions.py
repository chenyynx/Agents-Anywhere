from __future__ import annotations

import asyncio
import json
import os
import time
from collections import deque
from collections.abc import Mapping
from contextlib import AsyncExitStack
from dataclasses import replace
from typing import Any

from fastapi import (
    APIRouter,
    BackgroundTasks,
    Body,
    Depends,
    HTTPException,
    Query,
    WebSocket,
)
from loguru import logger
from starlette.requests import HTTPConnection

from agent_server.api.connector_runtimes import (
    parse_runtime_context_usage_response,
    parse_runtime_model_catalog_response,
    parse_runtime_permission_catalog_response,
)
from agent_server.api.server_push_websocket import (
    run_server_push_until_disconnect,
)
from agent_server.core.capabilities import (
    SESSION_COMMANDS,
    SESSION_INTERACTION_APPROVAL,
    capability_is_usable,
)
from agent_server.core.events import (
    EventCursorError,
    event_cursor,
    protocol_event,
)
from agent_server.core.models import (
    BulkArchiveResponse,
    InteractionRespondRequest,
    MessageCreateRequest,
    NoticeIn,
    RpcError,
    RpcResponsePayload,
    RuntimeNoticeListResponse,
    SessionCommandListResponse,
    SessionCommandRequest,
    SessionCommandResponse,
    SessionCreateAndStartRequest,
    SessionCreateRequest,
    SessionInterruptRequest,
    SessionPatchRequest,
    SessionResponse,
    SessionRuntimeState,
    SessionRuntimeStateResponse,
    SessionSelectionPatchRequest,
    SessionSelectionPatchResponse,
    SessionSteerRequest,
    SessionSubagentStopRequest,
    SessionView,
    TakeoverResponse,
    TimelineItem,
)
from agent_server.core.protocol import (
    ProtocolCapabilitiesResponse,
    ProtocolCapabilitySet,
    ProtocolContextUsageResponse,
    ProtocolEventRecoveryResponse,
    ProtocolModelCatalogResponse,
    ProtocolPermissionCatalogResponse,
    ProtocolSessionSnapshotResponse,
    ProtocolTimelineResponse,
    ProtocolTimelineSnapshot,
)
from agent_server.core.runtime_identity import (
    SessionRuntimeBindingError,
    resolve_session_runtime_binding,
)
from agent_server.core.utc import utc_now
from agent_server.deps import (
    current_user_id,
    get_catalog_service,
    get_device_runtime_service,
    get_event_recovery_service,
    get_rpc,
    get_session_run_service,
    get_session_runtime_state_cache,
    get_store,
    get_timeline_broker,
    get_timeline_write_buffer,
    get_usage_recorder,
)
from agent_server.infra.connector_rpc import (
    ConnectorOfflineError,
    ConnectorRpcError,
    ConnectorRpcManager,
)
from agent_server.infra.event_preparation import EventPreparationCapacityError
from agent_server.infra.repositories.facade import Store
from agent_server.infra.timeline_broker import TimelineBroker
from agent_server.infra.timeline_store import (
    ACTIVE_TIMELINE_STATUSES,
    DEFERRED_TAIL_FULL_BYTES,
    TurnPage,
    build_reasoning_stub_content,
    build_stub_content,
    is_deferred_display_item,
    is_deferred_reasoning_item,
)
from agent_server.infra.ws_tickets import ClientWsTicketManager
from agent_server.services.catalogs import CatalogService
from agent_server.services.connector_presence import (
    with_effective_session_connector_status,
    with_effective_session_connector_statuses,
)
from agent_server.services.dashboard_events import publish_dashboard_changed
from agent_server.services.device_runtimes import (
    DeviceRuntimeError,
    DeviceRuntimeService,
)
from agent_server.services.effective_capabilities import (
    derive_session_effective_capabilities,
    read_session_capability_facts,
)
from agent_server.services.event_recovery import EventRecoveryService
from agent_server.services.session_meta_projection import (
    project_session_meta_for_dashboard,
)
from agent_server.services.session_run import SessionRunError, SessionRunService
from agent_server.services.session_runtime_state_cache import SessionRuntimeStateCache
from agent_server.services.timeline_payload import (
    SlimStats,
    log_slim_stats,
    normalize_timeline_item,
    normalize_timeline_items,
)
from agent_server.services.timeline_write_buffer import TimelineWriteBuffer
from agent_server.services.usage_events import UsageRecorder

router = APIRouter(prefix="/sessions", tags=["sessions"])

_SESSION_WS_EVENT_DEDUP_LIMIT = 1_024
#: ``pageBy=turn``: whole turns per timeline page by default, and the most a
#: client may ask for.
DEFAULT_TIMELINE_PAGE_TURNS = 20
MAX_TIMELINE_PAGE_TURNS = 100
_SESSION_WS_LIVE_PROJECTION_EVENT_TYPES = {
    "runtime.catalog.updated",
    "runtime.state.updated",
    "session.meta.updated",
}


def validate_session_id_array(payload: list[str]) -> list[str]:
    if len(payload) < 1:
        raise HTTPException(
            status_code=422,
            detail="ids must contain at least one session id",
        )
    if len(payload) > 200:
        raise HTTPException(
            status_code=422,
            detail="ids must contain at most 200 session ids",
        )

    return payload


def _get_ws_tickets(conn: HTTPConnection) -> ClientWsTicketManager:
    return conn.app.state.ws_tickets


def _raise_session_run_error(exc: SessionRunError) -> None:
    raise HTTPException(status_code=exc.status_code, detail=exc.detail) from exc


async def _publish_session_protocol_update(
    db: Store,
    broker: TimelineBroker,
    manager: ConnectorRpcManager,
    runtime_state_cache: SessionRuntimeStateCache,
    session_id: str,
) -> None:
    # DSH state reads synchronously ingest source observations back into AA.
    # Keep runtime RPC outside the revision fence so that callback can acquire it.
    session = await db.get_session(session_id)
    runtime_state = await read_runtime_state_live(
        db,
        manager,
        runtime_state_cache,
        session,
        None,
    )
    runtime_capabilities = await read_session_capabilities_with_fallback(
        db,
        manager,
        session,
        None,
    )
    async with db.session_revision_fence(session_id):
        next_seq = await db.get_session_seq(session_id)
        session = await db.get_session(session_id)
        # An event may have arrived while the RPC was in flight. Publish the
        # latest cached state together with the current session revision.
        runtime_state = await runtime_state_cache.get(session_id) or runtime_state
        session = session_with_runtime_state(session, runtime_state)
        session = await with_effective_session_connector_status(manager, session)
        effective_capabilities = derive_session_effective_capabilities(
            session=session,
            runtime_capabilities=runtime_capabilities,
        )
        envelope: dict[str, Any] = {
            "sessionId": session_id,
            "nextSeq": next_seq,
            "session": session.model_dump(mode="json"),
            "runtimeState": runtime_state.model_dump(mode="json"),
            "capabilitySet": effective_capabilities.model_dump(mode="json"),
        }
        await broker.publish(session_id, envelope)


# The failure path runs on a connector that may be the very thing that just
# timed out; the live read below can wait out two 10 s RPC timeouts of its own.
# Bound it so the definite answer (a 4xx) reaches the client inside its request
# window instead of being overtaken by the client's own timeout.
_FAILURE_PUBLISH_TIMEOUT_SECONDS = 2.0


async def _best_effort_publish_session_protocol_update(
    db: Store,
    broker: TimelineBroker,
    manager: ConnectorRpcManager,
    runtime_state_cache: SessionRuntimeStateCache,
    session_id: str,
    *,
    user_id: str | None,
) -> None:
    try:
        async with asyncio.timeout(_FAILURE_PUBLISH_TIMEOUT_SECONDS):
            await db.get_session(session_id, user_id=user_id)
            await _publish_session_protocol_update(
                db,
                broker,
                manager,
                runtime_state_cache,
                session_id,
            )
    except Exception:
        return


def runtime_state_semantically_equal(
    left: SessionRuntimeState | None,
    right: SessionRuntimeState | None,
) -> bool:
    """Compare the runtime-owned facts a client can observe.

    Volatile bookkeeping (revision, timestamps, observation metadata) must not
    make a refresh publish-worthy on its own.
    """

    if left is None or right is None:
        return left is right
    return (
        left.status == right.status
        and left.selections == right.selections
        and left.externalSessionId == right.externalSessionId
        and left.statusReason == right.statusReason
        and left.error == right.error
        # Background work changing while the status stays idle must still
        # publish: the dashboard's notification decision depends on it.
        and left.metadata.get("backgroundTasks")
        == right.metadata.get("backgroundTasks")
    )


async def _publish_session_runtime_state_update(
    db: Store,
    broker: TimelineBroker,
    manager: ConnectorRpcManager,
    runtime_state_cache: SessionRuntimeStateCache,
    session_id: str,
    runtime_state: SessionRuntimeState,
) -> None:
    """Publish one already-read runtime state to session subscribers."""

    async with db.session_revision_fence(session_id):
        next_seq = await db.get_session_seq(session_id)
        session = await db.get_session(session_id)
        # A live event may have arrived while the RPC was in flight. Publish the
        # newest cached state together with the current session revision.
        latest_state = await runtime_state_cache.get(session_id) or runtime_state
        session = session_with_runtime_state(session, latest_state)
        session = await with_effective_session_connector_status(manager, session)
        await broker.publish(
            session_id,
            {
                "sessionId": session_id,
                "nextSeq": next_seq,
                "session": session.model_dump(mode="json"),
                "runtimeState": latest_state.model_dump(mode="json"),
            },
        )


async def read_runtime_state_snapshot(
    db: Store,
    runtime_state_cache: SessionRuntimeStateCache,
    session: SessionView,
    user_id: str | None,
) -> SessionRuntimeState:
    """Read the runtime state a snapshot can serve without connector RPC.

    A live read is runtime-owned work that can take seconds on a large history
    (for example a DSH session log replay). Snapshot hydration therefore returns
    the newest cached or persisted fact and refreshes the live state in the
    background, where a real change is pushed to subscribers.
    """

    cached_state = await runtime_state_cache.get(session.id)
    if cached_state is not None:
        return cached_state
    return await db.get_session_runtime_state(session.id, user_id=user_id)


async def refresh_runtime_state_in_background(
    *,
    db: Store,
    broker: TimelineBroker,
    manager: ConnectorRpcManager,
    runtime_state_cache: SessionRuntimeStateCache,
    session_id: str,
    previous_state: SessionRuntimeState,
) -> None:
    """Read the live runtime state and publish it only when it changed.

    Side effects:
    - may perform connector RPC to the owning runtime;
    - persists the runtime-owned status and updates the shared runtime cache;
    - publishes a protocol update to session subscribers on a real change.
    """

    try:
        async with runtime_state_cache.refresh_guard(session_id) as acquired:
            if not acquired:
                return
            session = await db.get_session(session_id)
            if not await manager.is_online(session.connectorId):
                return
            state = await read_runtime_state_from_connector(manager, session)
            if state is None:
                return
            persisted_session = await db.set_session_status(session.id, state.status)
            state = state.model_copy(update={"updatedSeq": persisted_session.updatedSeq})
            await runtime_state_cache.put(state)
            if runtime_state_semantically_equal(previous_state, state):
                return
            await _publish_session_runtime_state_update(
                db,
                broker,
                manager,
                runtime_state_cache,
                session_id,
                state,
            )
    except Exception:
        logger.opt(exception=True).debug(
            "background runtime state refresh failed session_id={}", session_id
        )


def _session_rpc_timeout_seconds() -> float:
    """Live session reads are best effort; tests shorten the wait for an absent runtime."""
    try:
        return float(os.environ.get("AGENT_SERVER_SESSION_RPC_TIMEOUT_SECONDS", "10"))
    except ValueError:
        return 10.0


@router.post("")
async def create_session(
    payload: SessionCreateRequest,
    user_id: str = Depends(current_user_id),
    run_service: SessionRunService = Depends(get_session_run_service),
    manager: ConnectorRpcManager = Depends(get_rpc),
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
) -> dict[str, Any]:
    try:
        result = await run_service.create_session(payload, user_id=user_id)
    except SessionRunError as exc:
        _raise_session_run_error(exc)
    session = result.get("session")
    if session is not None:
        result = {
            **result,
            "session": await with_effective_session_connector_status(manager, session),
        }
        await publish_dashboard_changed(
            db,
            broker,
            user_id=user_id,
            connector_id=session.connectorId,
            session_id=session.id,
            reason="session.created",
        )
    return result


@router.post("/create-and-start")
async def create_and_start_session(
    payload: SessionCreateAndStartRequest,
    user_id: str = Depends(current_user_id),
    run_service: SessionRunService = Depends(get_session_run_service),
    manager: ConnectorRpcManager = Depends(get_rpc),
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> dict[str, Any]:
    try:
        result = await run_service.create_and_start_session(payload, user_id=user_id)
    except SessionRunError as exc:
        _raise_session_run_error(exc)
    session = result.get("session")
    if session is not None:
        result = {
            **result,
            "session": await with_effective_session_connector_status(manager, session),
        }
        await publish_dashboard_changed(
            db,
            broker,
            user_id=user_id,
            connector_id=session.connectorId,
            session_id=session.id,
            reason="session.create-and-start",
        )
        await _publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session.id,
        )
    return result


@router.get("")
async def list_sessions(
    archived: bool = Query(default=False),
    limit: int = Query(default=100, ge=1, le=100),
    cursor: str | None = Query(default=None, min_length=1),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
) -> dict[str, Any]:
    dirty_session_ids = await timeline_write_buffer.dirty_session_ids()
    owned_dirty_ids = await db.list_owned_session_ids(
        dirty_session_ids,
        user_id=user_id,
    )
    for session_id in owned_dirty_ids:
        await timeline_write_buffer.flush_through(session_id)
    try:
        sessions, has_more, next_cursor = await db.list_sessions_page(
            archived=archived,
            limit=limit,
            cursor=cursor,
            user_id=user_id,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return {
        "sessions": await project_session_meta_for_dashboard(
            manager,
            runtime_state_cache,
            sessions,
        ),
        "hasMore": has_more,
        "nextCursor": next_cursor,
        "serverTime": utc_now(),
    }


@router.get("/list")
async def list_session_inventory(
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(get_session_runtime_state_cache),
    timeline_write_buffer: TimelineWriteBuffer = Depends(get_timeline_write_buffer),
) -> dict[str, Any]:
    dirty_ids = await timeline_write_buffer.dirty_session_ids()
    for session_id in await db.list_owned_session_ids(dirty_ids, user_id=user_id):
        await timeline_write_buffer.flush_through(session_id)
    sessions = await db.list_session_inventory(user_id=user_id)
    return {
        "sessions": await project_session_meta_for_dashboard(manager, runtime_state_cache, sessions),
        "serverTime": utc_now(),
    }


@router.get("/{session_id}/meta", response_model=SessionResponse)
async def get_session_meta(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
) -> SessionResponse:
    try:
        await db.get_session(session_id, user_id=user_id)
        async with timeline_write_buffer.session_fence(session_id):
            session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    return SessionResponse(
        session=await with_effective_session_connector_status(manager, session),
        serverTime=utc_now(),
    )


@router.patch("/{session_id}/meta", response_model=SessionResponse)
async def patch_session_meta(
    session_id: str,
    payload: SessionPatchRequest,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
) -> SessionResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None

    async with timeline_write_buffer.session_fence(session_id):
        if payload.title is not None:
            try:
                session = await db.rename_session(
                    session_id,
                    payload.title,
                    user_id=user_id,
                )
            except ValueError as exc:
                raise HTTPException(status_code=422, detail=str(exc)) from exc
        if payload.pinned is not None:
            session = await db.set_session_pinned(
                session_id,
                payload.pinned,
                user_id=user_id,
            )
        if payload.archived is not None:
            session = await db.set_session_archived(
                session_id,
                payload.archived,
                user_id=user_id,
            )

    await publish_dashboard_changed(
        db,
        broker,
        user_id=user_id,
        connector_id=session.connectorId,
        session_id=session.id,
        reason="session.updated",
    )
    return SessionResponse(
        session=await with_effective_session_connector_status(manager, session),
        serverTime=utc_now(),
    )


# Removed migration route:
# - old: POST /sessions/bulk-archive with `{ "ids": [...], "archived": true|false }`
# - new: POST /sessions/archive with a direct session id array
# - new: POST /sessions/unarchive with a direct session id array


async def set_sessions_archived(
    session_ids: list[str],
    archived: bool,
    user_id: str,
    db: Store,
    manager: ConnectorRpcManager,
    broker: TimelineBroker,
) -> BulkArchiveResponse:
    """Persist archive metadata and publish dashboard invalidations."""
    sessions, not_found = await db.bulk_set_session_archived(
        session_ids,
        archived,
        user_id=user_id,
    )
    reason = "sessions.archived" if archived else "sessions.unarchived"
    for session in sessions:
        await publish_dashboard_changed(
            db,
            broker,
            user_id=user_id,
            connector_id=session.connectorId,
            session_id=session.id,
            reason=reason,
        )
    return BulkArchiveResponse(
        sessions=await with_effective_session_connector_statuses(manager, sessions),
        notFound=not_found,
        serverTime=utc_now(),
    )


# Removed migration route:
# - old: POST /sessions/bulk-read with `{ "ids": [...] }`
# - new: POST /sessions/read with a direct session id array


@router.post("/archive", response_model=BulkArchiveResponse)
async def archive_sessions(
    payload: list[str] = Body(...),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
) -> BulkArchiveResponse:
    return await set_sessions_archived(
        validate_session_id_array(payload),
        True,
        user_id,
        db,
        manager,
        broker,
    )


@router.post("/unarchive", response_model=BulkArchiveResponse)
async def unarchive_sessions(
    payload: list[str] = Body(...),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
) -> BulkArchiveResponse:
    return await set_sessions_archived(
        validate_session_id_array(payload),
        False,
        user_id,
        db,
        manager,
        broker,
    )


@router.post("/read", response_model=BulkArchiveResponse)
async def mark_sessions_read(
    session_ids: list[str] = Body(..., min_length=1, max_length=200),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
    timeline_write_buffer: TimelineWriteBuffer = Depends(get_timeline_write_buffer),
) -> BulkArchiveResponse:
    normalized_ids = validate_session_id_array(session_ids)
    owned_ids = await db.list_owned_session_ids(normalized_ids, user_id=user_id)
    async with AsyncExitStack() as stack:
        for session_id in sorted(owned_ids):
            await stack.enter_async_context(
                timeline_write_buffer.session_fence(session_id)
            )
        sessions, not_found = await db.bulk_mark_sessions_read(
            normalized_ids,
            user_id=user_id,
        )
    for session in sessions:
        await publish_dashboard_changed(
            db,
            broker,
            user_id=user_id,
            connector_id=session.connectorId,
            session_id=session.id,
            reason="sessions.read",
        )
    return BulkArchiveResponse(
        sessions=await with_effective_session_connector_statuses(manager, sessions),
        notFound=not_found,
        serverTime=utc_now(),
    )


# Removed migration route:
# - old: POST /sessions/{session_id}/read
# - new: POST /sessions/read with a direct session id array


@router.get("/{session_id}/runtime/state", response_model=SessionRuntimeStateResponse)
async def session_runtime_state(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> SessionRuntimeStateResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
        state = await read_runtime_state_live(
            db,
            manager,
            runtime_state_cache,
            session,
            user_id,
        )
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    return SessionRuntimeStateResponse(state=state, serverTime=utc_now())


@router.get("/{session_id}/runtime/capabilities", response_model=ProtocolCapabilitiesResponse)
async def session_runtime_capabilities(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
) -> ProtocolCapabilitiesResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    session = await with_effective_session_connector_status(manager, session)
    runtime_capabilities = await read_session_capabilities_from_connector(
        manager,
        session,
    )
    capability_set = derive_session_effective_capabilities(
        session=session,
        runtime_capabilities=runtime_capabilities,
    )
    return ProtocolCapabilitiesResponse(
        connectorId=session.connectorId,
        capabilitySet=capability_set,
        serverTime=utc_now(),
    )


@router.get(
    "/{session_id}/runtime/catalogs/model",
    response_model=ProtocolModelCatalogResponse,
)
async def session_runtime_model_catalog(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    device_runtimes: DeviceRuntimeService = Depends(get_device_runtime_service),
) -> ProtocolModelCatalogResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
        await device_runtimes.ensure_active_running(
            session.connectorId,
            _session_runtime_id(session),
            user_id=user_id,
        )
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    except DeviceRuntimeError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.detail) from exc
    result = await request_session_runtime_catalog(
        manager,
        session,
        method="runtime.modelCatalog",
        limit=200,
    )
    return ProtocolModelCatalogResponse(
        catalog=parse_runtime_model_catalog_response(result),
        serverTime=utc_now(),
    )


@router.get(
    "/{session_id}/runtime/catalogs/permission",
    response_model=ProtocolPermissionCatalogResponse,
)
async def session_runtime_permission_catalog(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    device_runtimes: DeviceRuntimeService = Depends(get_device_runtime_service),
) -> ProtocolPermissionCatalogResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
        await device_runtimes.ensure_active_running(
            session.connectorId,
            _session_runtime_id(session),
            user_id=user_id,
        )
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    except DeviceRuntimeError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.detail) from exc
    result = await request_session_runtime_catalog(
        manager,
        session,
        method="runtime.permissionCatalog",
        limit=200,
    )
    return ProtocolPermissionCatalogResponse(
        catalog=parse_runtime_permission_catalog_response(result),
        serverTime=utc_now(),
    )


@router.get(
    "/{session_id}/runtime/context-usage",
    response_model=ProtocolContextUsageResponse,
)
async def session_runtime_context_usage(
    session_id: str,
    detail: str = Query(default="summary", pattern="^(summary|full)$"),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    device_runtimes: DeviceRuntimeService = Depends(get_device_runtime_service),
) -> ProtocolContextUsageResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
        await device_runtimes.ensure_active_running(
            session.connectorId,
            _session_runtime_id(session),
            user_id=user_id,
        )
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    except DeviceRuntimeError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.detail) from exc
    result = await request_session_context_usage(manager, session, detail=detail)
    return ProtocolContextUsageResponse(
        usage=parse_runtime_context_usage_response(result),
        serverTime=utc_now(),
    )


@router.patch("/{session_id}/runtime/selections", response_model=SessionSelectionPatchResponse)
async def patch_session_selections(
    session_id: str,
    payload: SessionSelectionPatchRequest,
    user_id: str = Depends(current_user_id),
    run_service: SessionRunService = Depends(get_session_run_service),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> SessionSelectionPatchResponse:
    try:
        state, connector_result = await run_service.update_session_selections(
            session_id,
            payload,
            user_id=user_id,
        )
    except SessionRunError as exc:
        _raise_session_run_error(exc)
    await _best_effort_publish_session_protocol_update(
        db,
        broker,
        manager,
        runtime_state_cache,
        session_id,
        user_id=user_id,
    )
    return SessionSelectionPatchResponse(
        ok=True,
        state=state,
        connectorResult=connector_result,
        serverTime=utc_now(),
    )


@router.get("/{session_id}/timeline", response_model=ProtocolTimelineResponse)
async def session_timeline(
    session_id: str,
    after_seq: int = Query(0, alias="afterSeq", ge=0),
    before_order_seq: int | None = Query(None, alias="beforeOrderSeq", ge=1),
    mode: str = Query("latest", pattern="^(latest|changes|history|children)$"),
    # Opt-in main-timeline window: drop subagent child rows
    # (``content.parentItemId`` set) in SQL, before the LIMIT. Default false
    # keeps web / android / desktop / older clients on the exact pre-existing
    # behavior.
    exclude_agent_children: bool = Query(False, alias="excludeAgentChildren"),
    # Opt-in activity-aware window: anchor on display rows and serve large tool
    # activity rows from their stored summary. Only honored together with
    # ``excludeAgentChildren`` on ``latest``/``history``; every other mode (and
    # the default false) keeps its exact pre-existing behavior.
    defer_activity: bool = Query(False, alias="deferActivity"),
    parent_item_id: str | None = Query(None, alias="parentItemId", min_length=1),
    limit: int = Query(100, ge=1, le=500),
    # Opt-in turn-aligned paging: ``turn`` cuts pages only at turn starts and
    # returns ``turns`` whole turns (``limit`` is then unused). Honored only on
    # ``latest``/``history`` together with ``excludeAgentChildren`` and
    # ``deferActivity``; otherwise the rows reader runs and the response
    # echoes ``pageBy=rows``. Not sent: the response is byte-for-byte the
    # pre-existing one (no turn-paging fields at all).
    page_by: str | None = Query(None, alias="pageBy", pattern="^(rows|turn)$"),
    turns: int = Query(DEFAULT_TIMELINE_PAGE_TURNS, ge=1, le=MAX_TIMELINE_PAGE_TURNS),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
) -> ProtocolTimelineResponse:
    deferred_applied = False
    deferred_requested = (
        mode in ("latest", "history")
        and defer_activity
        and exclude_agent_children
    )
    turn_applied = page_by == "turn" and deferred_requested
    turn_page: TurnPage | None = None
    try:
        await db.get_session(session_id, user_id=user_id)
        async with timeline_write_buffer.session_fence(session_id):
            if turn_applied:
                if mode == "history" and before_order_seq is None:
                    raise HTTPException(
                        status_code=422,
                        detail="beforeOrderSeq is required for history mode",
                    )
                turn_page = await db.list_timeline_turn_page(
                    session_id=session_id,
                    turns=turns,
                    before_order_seq=(
                        before_order_seq if mode == "history" else None
                    ),
                )
                slim_items, slim_stats = normalize_timeline_items(
                    turn_page.items
                )
                log_slim_stats(
                    surface="timeline.turn",
                    session_id=session_id,
                    stats=slim_stats,
                )
                turn_page = _fit_turn_page_to_budget(
                    session_id,
                    replace(turn_page, items=slim_items),
                    budget=_snapshot_timeline_byte_budget(),
                )
                items = turn_page.items
                has_more = turn_page.has_more
                # Rows come from the deferred payload choice (stubs), so the
                # client must treat them exactly like a deferred window.
                deferred_applied = True
            elif deferred_requested:
                if mode == "history" and before_order_seq is None:
                    raise HTTPException(
                        status_code=422,
                        detail="beforeOrderSeq is required for history mode",
                    )
                items, has_more, deferred_applied = (
                    await db.list_timeline_deferred_window(
                        session_id=session_id,
                        limit=limit,
                        # The legacy latest reader ignores a cursor; keep that
                        # contract exactly. Only history is a backward page.
                        before_order_seq=(
                            before_order_seq if mode == "history" else None
                        ),
                    )
                )
                if deferred_applied:
                    # Slim before the budget walk so the window is measured in
                    # the bytes it will actually send.
                    items, slim_stats = normalize_timeline_items(items)
                    log_slim_stats(
                        surface="timeline.deferred",
                        session_id=session_id,
                        stats=slim_stats,
                    )
                    items, trimmed = _trim_deferred_window_items(
                        session_id,
                        items,
                        budget=_snapshot_timeline_byte_budget(),
                    )
                    has_more = has_more or trimmed
            if not deferred_applied:
                if mode == "latest":
                    items, has_more = await db.list_timeline_latest(
                        session_id=session_id,
                        limit=limit,
                        main_only=exclude_agent_children,
                    )
                elif mode == "history":
                    if before_order_seq is None:
                        raise HTTPException(
                            status_code=422,
                            detail="beforeOrderSeq is required for history mode",
                        )
                    items, has_more = await db.list_timeline_before_order_seq(
                        session_id=session_id,
                        before_order_seq=before_order_seq,
                        limit=limit,
                        main_only=exclude_agent_children,
                    )
                elif mode == "children":
                    if parent_item_id is None:
                        raise HTTPException(
                            status_code=422,
                            detail="parentItemId is required for children mode",
                        )
                    items, has_more = await db.list_agent_children(
                        session_id=session_id,
                        parent_item_id=parent_item_id,
                        before_order_seq=before_order_seq,
                        limit=limit,
                    )
                else:
                    # ``changes`` is the export/recovery feed: the window flags
                    # (``excludeAgentChildren`` / ``deferActivity``) do not
                    # apply to it. Egress normalization still does.
                    items, has_more = await db.list_timeline_since(
                        session_id=session_id,
                        after_seq=after_seq,
                        limit=limit,
                    )
            if not deferred_applied:
                items, slim_stats = normalize_timeline_items(items)
                log_slim_stats(
                    surface=f"timeline.{mode}",
                    session_id=session_id,
                    stats=slim_stats,
                )
                if mode == "children":
                    # A card's child rows can be as large as any timeline row,
                    # so the same 2MB serialized-byte ceiling that guards the
                    # snapshot applies here: keep the newest rows and tell the
                    # client more remain via hasMore. Normalize first so the
                    # ceiling measures the bytes actually sent.
                    items, budget_has_more = _apply_snapshot_timeline_byte_budget(
                        session_id,
                        items,
                    )
                    has_more = has_more or budget_has_more
            if deferred_requested and not deferred_applied:
                # The client asked for a bounded window; a declined deferred
                # read (no display row to anchor on) must still respect the
                # same ceiling as the deferred branch. The default readers
                # (no flags) keep their exact pre-existing bytes.
                items, budget_has_more = _apply_snapshot_timeline_byte_budget(
                    session_id,
                    items,
                )
                has_more = has_more or budget_has_more
            next_seq = await db.get_session_seq(session_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    return ProtocolTimelineResponse(
        sessionId=session_id,
        items=items,
        nextSeq=next_seq,
        hasMore=has_more,
        # Echo only when the flag actually shaped the rows: ``changes`` and
        # ``children`` do not honor it, so they must not claim they did.
        excludesAgentChildren=(
            exclude_agent_children and mode in ("latest", "history")
        ),
        deferredActivity=deferred_applied,
        serverTime=utc_now(),
        **_turn_paging_fields(page_by=page_by, turn_page=turn_page),
    )


def _turn_paging_fields(
    *,
    page_by: str | None,
    turn_page: TurnPage | None,
) -> dict[str, Any]:
    """The optional turn-paging response fields, empty when not requested.

    A request without ``pageBy`` gets none of them, so its bytes are exactly
    the pre-existing response's.
    """

    if page_by is None:
        return {}
    if turn_page is None:
        return {"pageBy": "rows"}
    fields: dict[str, Any] = {
        "pageBy": "turn",
        "turnPartial": turn_page.turn_partial,
    }
    if turn_page.turn_starts:
        if turn_page.turn_partial:
            fields["turnStartSeq"] = turn_page.turn_starts[0]
        else:
            fields["firstTurnStartSeq"] = turn_page.turn_starts[0]
    return fields


@router.get(
    "/{session_id}/timeline/items/{item_id}",
    response_model=TimelineItem,
)
async def session_timeline_item(
    session_id: str,
    item_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
) -> TimelineItem:
    """One timeline row with its complete payload.

    The expanded view behind a deferred summary: a window may carry
    ``content.deferred`` rows, and the client replaces one in place with this
    read. The row is never replaced by a stored summary; only the egress
    duplicate aliases (``text`` / ``outputText``) and, for image results, the
    serialized ``output`` copy are slimmed — ``result`` stays complete. The
    session lookup is what enforces ownership (another user's session answers
    404, the same as an unknown row).
    """

    try:
        await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    async with timeline_write_buffer.session_fence(session_id):
        item = await db.read_timeline_item(
            session_id=session_id,
            item_id=item_id,
        )
    if item is None:
        raise HTTPException(status_code=404, detail="timeline item not found")
    item, saved_bytes = normalize_timeline_item(item)
    log_slim_stats(
        surface="timeline.item",
        session_id=session_id,
        stats=SlimStats().add(saved_bytes),
    )
    return item


# Removed migration route:
# - old: GET /sessions/{session_id}/state
# - new: GET /sessions/{session_id}/snapshot for initial aggregate hydration
# - new: GET /sessions/{session_id}/timeline for durable timeline reads
# - new: GET /sessions/{session_id}/runtime/state for live runtime state

# Slow-network ceiling for the initial snapshot payload (raw bytes, before nginx
# gzip). A snapshot must stay under the mobile client's resource timeout, so the
# timeline keeps the newest items and drops the oldest past this budget. The
# dropped range is reachable through the timeline endpoint's history paging
# (indicated by hasMore), so nothing is lost, only deferred. Tunable via the
# AGENT_SERVER_SNAPSHOT_TIMELINE_BYTE_BUDGET environment variable.
SNAPSHOT_TIMELINE_BYTE_BUDGET = 2 * 1024 * 1024
SNAPSHOT_TIMELINE_BYTE_BUDGET_ENV = "AGENT_SERVER_SNAPSHOT_TIMELINE_BYTE_BUDGET"


def _snapshot_timeline_byte_budget() -> int:
    """Resolve the snapshot timeline byte budget, honouring the env override."""

    return int(
        os.environ.get(
            SNAPSHOT_TIMELINE_BYTE_BUDGET_ENV,
            str(SNAPSHOT_TIMELINE_BYTE_BUDGET),
        )
    )


def _snapshot_timeline_item_bytes(item: TimelineItem) -> int:
    """Byte size of one timeline item as the snapshot serializes it.

    The response is written as UTF-8 JSON with compact separators, so the byte
    budget measures that same encoding and cannot drift from the wire size.
    Mirrors ``event_recovery._serialized_payload_bytes``.
    """

    return len(
        json.dumps(
            {"item": item.model_dump(mode="json")},
            ensure_ascii=False,
            separators=(",", ":"),
            default=str,
        ).encode("utf-8")
    )


def _apply_snapshot_timeline_byte_budget(
    session_id: str,
    items: list[TimelineItem],
    *,
    budget: int | None = None,
) -> tuple[list[TimelineItem], bool]:
    """Trim the timeline to a serialized byte budget, newest items first.

    ``items`` arrive oldest-first. Walk from the newest end, accumulate the
    compact-JSON byte size of each item and stop before the running total
    exceeds ``budget``; the oldest items past the budget are dropped. At least
    one item is always kept (an oversized single item is never split), and the
    return flag reports truncation so the caller can raise ``hasMore``.
    """

    if budget is None:
        budget = _snapshot_timeline_byte_budget()
    if not items:
        return list(items), False

    kept_reversed: list[TimelineItem] = []
    accumulated_bytes = 0
    truncated = False
    for item in reversed(items):
        item_bytes = _snapshot_timeline_item_bytes(item)
        if kept_reversed and accumulated_bytes + item_bytes > budget:
            truncated = True
            break
        accumulated_bytes += item_bytes
        kept_reversed.append(item)

    if not truncated:
        return list(items), False

    kept = list(reversed(kept_reversed))
    logger.info(
        "timeline byte budget exceeded session_id={} items={} "
        "kept={} bytes={} budget={}",
        session_id,
        len(items),
        len(kept),
        accumulated_bytes,
        budget,
    )
    return kept, True


def _deferred_content_is_stub(content: Any) -> bool:
    """Whether a row already carries the writer's deferred summary."""

    return isinstance(content, Mapping) and content.get("deferred") is True


def _summarize_deferred_window_items(
    items: list[TimelineItem],
    *,
    budget: int,
) -> tuple[list[TimelineItem], list[int]]:
    """Steps 1–2 of :func:`_trim_deferred_window_items`: summarise, never drop.

    Returns the (possibly summarised) rows, oldest first, with each row's
    serialized byte size. Every row stays in the window.
    """

    items = list(items)
    sizes = [_snapshot_timeline_item_bytes(item) for item in items]
    total_bytes = sum(sizes)

    last_display_index: int | None = None
    for index, item in enumerate(items):
        if is_deferred_display_item(item):
            last_display_index = index
    if last_display_index is not None and last_display_index + 1 < len(items):
        tail_start = last_display_index + 1
        tail_bytes = sum(sizes[tail_start:])
        if tail_bytes > DEFERRED_TAIL_FULL_BYTES:
            for index in range(tail_start, len(items)):
                if tail_bytes <= DEFERRED_TAIL_FULL_BYTES:
                    break
                item = items[index]
                if item.type != "tool":
                    continue
                if item.status in ACTIVE_TIMELINE_STATUSES:
                    continue
                if _deferred_content_is_stub(item.content):
                    continue
                item_bytes = sizes[index]
                stub = build_stub_content(item.content, payload_bytes=item_bytes)
                if stub is None:
                    continue
                items[index] = item.model_copy(update={"content": stub})
                replacement_bytes = _snapshot_timeline_item_bytes(items[index])
                tail_bytes += replacement_bytes - item_bytes
                total_bytes += replacement_bytes - item_bytes
                sizes[index] = replacement_bytes

    if total_bytes > budget:
        # Remaining reasoning rows (the tail included): a text-head summary
        # keeps the row visible and lets the single-item read complete it.
        # Without this a window with one display row and a long thinking tail
        # could not be brought under the budget at all.
        for index, item in enumerate(items):
            if total_bytes <= budget:
                break
            if item.status in ACTIVE_TIMELINE_STATUSES:
                continue
            if _deferred_content_is_stub(item.content):
                continue
            if not is_deferred_reasoning_item(item):
                continue
            item_bytes = sizes[index]
            stub = build_reasoning_stub_content(
                item.content, payload_bytes=item_bytes
            )
            if stub is None:
                continue
            items[index] = item.model_copy(update={"content": stub})
            replacement_bytes = _snapshot_timeline_item_bytes(items[index])
            total_bytes += replacement_bytes - item_bytes
            sizes[index] = replacement_bytes

    return items, sizes


def _trim_deferred_window_items(
    session_id: str,
    items: list[TimelineItem],
    *,
    budget: int | None = None,
) -> tuple[list[TimelineItem], bool]:
    """Fit one deferred-activity window into the snapshot byte budget.

    ``items`` arrive oldest-first. Summarising a row keeps it in the window
    (it still renders as its collapsed line), so trimming walks two levels
    before it gives up a row:

    1. **Newest activity segment.** The store already serves tail tool rows
       over the stub threshold as summaries. If the rows after the last
       display row still hold more than ``DEFERRED_TAIL_FULL_BYTES`` of
       complete payload, summarise its oldest tool rows too. Active rows
       (``pending`` / ``running`` / ``waiting_approval``) are never
       summarised: they are the live tail. Reasoning rows are left complete
       here; the total-budget step below summarises them only when the
       response would otherwise exceed the budget, keeping the instant-thinking
       path intact for normal windows.
    2. **Remaining reasoning rows.** Still over budget: give every remaining
       reasoning row the same text-head summary, oldest first. This is the
       last-resort degrade that keeps a one-display-row window bounded without
       hiding the thinking or dropping the conversation anchor.
    3. **Drop the oldest display rows.** Still over budget: drop the oldest
       display row and every row before it, so the window starts at the next
       display row still present. ``trimmed=True`` then raises ``hasMore`` —
       the dropped range is reachable through history paging.
    4. The newest display row is never dropped: at least one row always comes
       back, even if it alone exceeds the budget.

    A window with no display row at all (the reader usually returns
    ``applied=False`` for that shape) falls back to the plain newest-first
    budget, so a response can never be unbounded.

    Only the deferred branch calls this; the default readers keep their exact
    pre-existing byte semantics. Returns ``(items, trimmed)``.
    """

    if budget is None:
        budget = _snapshot_timeline_byte_budget()
    if not items:
        return [], False

    items = list(items)
    if not any(is_deferred_display_item(item) for item in items):
        logger.info(
            "deferred window has no display row; using the plain byte budget "
            "session_id={} items={}",
            session_id,
            len(items),
        )
        return _apply_snapshot_timeline_byte_budget(
            session_id, items, budget=budget
        )

    items, sizes = _summarize_deferred_window_items(items, budget=budget)
    total_bytes = sum(sizes)
    trimmed = False

    while total_bytes > budget:
        display_indexes = [
            index
            for index, item in enumerate(items)
            if is_deferred_display_item(item)
        ]
        if len(display_indexes) < 2:
            break
        cut = display_indexes[1]
        total_bytes -= sum(sizes[:cut])
        items = items[cut:]
        sizes = sizes[cut:]
        trimmed = True
    if trimmed:
        logger.info(
            "deferred window trimmed to the byte budget session_id={} kept={} "
            "bytes={} budget={}",
            session_id,
            len(items),
            total_bytes,
            budget,
        )
    return items, trimmed


def _fit_turn_page_to_budget(
    session_id: str,
    page: TurnPage,
    *,
    budget: int,
) -> TurnPage:
    """Fit a turn page into the byte budget without cutting between turns.

    First the same summarising as a deferred window (tail tool rows, then
    reasoning rows), which keeps every row. Still over budget: drop whole
    turns, oldest first, while more than one remains (``has_more`` then
    holds). If the single remaining turn still does not fit, keep its newest
    rows within the budget and mark the page ``turn_partial`` — the only case
    in which a page starts inside a turn.
    """

    if not page.items:
        return page

    items, sizes = _summarize_deferred_window_items(page.items, budget=budget)
    total_bytes = sum(sizes)
    turn_starts = list(page.turn_starts)
    has_more = page.has_more
    turn_partial = page.turn_partial
    while total_bytes > budget and len(turn_starts) > 1:
        next_start = turn_starts[1]
        cut = len(items)
        for index, item in enumerate(items):
            if item.orderSeq >= next_start:
                cut = index
                break
        total_bytes -= sum(sizes[:cut])
        items = items[cut:]
        sizes = sizes[cut:]
        turn_starts = turn_starts[1:]
        has_more = True
    if total_bytes > budget:
        items, truncated = _apply_snapshot_timeline_byte_budget(
            session_id, items, budget=budget
        )
        if truncated:
            turn_partial = True
            has_more = True
    if len(turn_starts) != len(page.turn_starts) or turn_partial:
        logger.info(
            "turn page fitted to the byte budget session_id={} turns={} "
            "kept_turns={} items={} partial={} budget={}",
            session_id,
            len(page.turn_starts),
            len(turn_starts),
            len(items),
            turn_partial,
            budget,
        )
    return TurnPage(
        items=items,
        turn_starts=tuple(turn_starts),
        has_more=has_more,
        turn_partial=turn_partial,
    )


@router.get("/{session_id}/snapshot", response_model=ProtocolSessionSnapshotResponse)
async def session_snapshot(
    session_id: str,
    background_tasks: BackgroundTasks,
    limit: int = Query(100, ge=1, le=500),
    # Opt-in main-timeline window (see the timeline route): drop subagent child
    # rows in SQL before the LIMIT. Default false keeps every existing client
    # on the pre-existing snapshot bytes.
    exclude_agent_children: bool = Query(False, alias="excludeAgentChildren"),
    # Opt-in activity-aware window (see the timeline route); only honored
    # together with ``excludeAgentChildren``.
    defer_activity: bool = Query(False, alias="deferActivity"),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
    catalogs: CatalogService = Depends(get_catalog_service),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
    usage_recorder: UsageRecorder = Depends(get_usage_recorder),
) -> ProtocolSessionSnapshotResponse:
    snapshot_started_at = time.monotonic()

    def log_snapshot_stage(stage: str, stage_started_at: float) -> None:
        logger.info(
            "session snapshot stage completed session_id={} stage={} "
            "stage_elapsed_ms={:.1f} total_elapsed_ms={:.1f}",
            session_id,
            stage,
            (time.monotonic() - stage_started_at) * 1000,
            (time.monotonic() - snapshot_started_at) * 1000,
        )

    deferred_applied = False
    try:
        stage_started_at = time.monotonic()
        session = await db.get_session(session_id, user_id=user_id)
        log_snapshot_stage("authorization", stage_started_at)
        # Opening a session is platform usage; the recorder folds quick repeats.
        await usage_recorder.touch_session_view(session, user_id=user_id)

        stage_started_at = time.monotonic()
        notices = await read_session_notices_for_snapshot(manager, session)
        log_snapshot_stage("notices", stage_started_at)

        stage_started_at = time.monotonic()
        # First paint must not wait on a runtime-owned history read.
        runtime_state = await read_runtime_state_snapshot(
            db,
            runtime_state_cache,
            session,
            user_id,
        )
        log_snapshot_stage("runtime_state", stage_started_at)
        session = session_with_runtime_state(session, runtime_state)

        stage_started_at = time.monotonic()
        session = await with_effective_session_connector_status(manager, session)
        log_snapshot_stage("connector_status", stage_started_at)

        stage_started_at = time.monotonic()
        runtime_capabilities = await read_session_capabilities_with_fallback(
            db,
            manager,
            session,
            user_id,
        )
        log_snapshot_stage("capabilities", stage_started_at)

        stage_started_at = time.monotonic()
        model_catalog = await catalogs.model_catalog(
            session.connectorId,
            runtime_id=_session_runtime_id(session),
            user_id=user_id,
        )
        permission_catalog = await catalogs.permission_catalog(
            session.connectorId,
            runtime_id=_session_runtime_id(session),
            user_id=user_id,
        )
        log_snapshot_stage("catalogs", stage_started_at)

        stage_started_at = time.monotonic()
        async with timeline_write_buffer.session_fence(session_id):
            session = await db.get_session(session_id, user_id=user_id)
            if defer_activity and exclude_agent_children:
                items, has_more, deferred_applied = (
                    await db.list_timeline_deferred_window(
                        session_id=session_id,
                        limit=limit,
                    )
                )
                if deferred_applied:
                    items, slim_stats = normalize_timeline_items(items)
                    log_slim_stats(
                        surface="snapshot.deferred",
                        session_id=session_id,
                        stats=slim_stats,
                    )
                    items, trimmed = _trim_deferred_window_items(
                        session_id,
                        items,
                        budget=_snapshot_timeline_byte_budget(),
                    )
                    has_more = has_more or trimmed
            if not deferred_applied:
                items, has_more = await db.list_timeline_latest(
                    session_id=session_id,
                    limit=limit,
                    main_only=exclude_agent_children,
                )
                items, slim_stats = normalize_timeline_items(items)
                log_slim_stats(
                    surface="snapshot",
                    session_id=session_id,
                    stats=slim_stats,
                )
            # P1: in-flight Agent cards ride beside the timeline page, outside
            # its (100-item / byte-budget) window and outside the 2MB timeline
            # budget itself. Read under the same fence as `items` so the two
            # surfaces cannot disagree about a card's state.
            active_agents = await db.list_active_agent_cards(session_id=session_id)
            active_agents, active_agent_stats = normalize_timeline_items(active_agents)
            log_slim_stats(
                surface="snapshot.active_agents",
                session_id=session_id,
                stats=active_agent_stats,
            )
            next_seq = await db.get_session_seq(session_id)
        session = session_with_runtime_state(session, runtime_state)
        session = await with_effective_session_connector_status(manager, session)
        effective_capabilities = derive_session_effective_capabilities(
            session=session,
            runtime_capabilities=runtime_capabilities,
        )
        log_snapshot_stage("database", stage_started_at)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    # Refresh the live runtime state after the response so a slow runtime read
    # never delays first paint. A real change is pushed to the session stream.
    background_tasks.add_task(
        refresh_runtime_state_in_background,
        db=db,
        broker=broker,
        manager=manager,
        runtime_state_cache=runtime_state_cache,
        session_id=session_id,
        previous_state=runtime_state,
    )
    if deferred_applied:
        # The deferred reader already trimmed its window with the same budget
        # (``_trim_deferred_window_items``): summarising rows first and only
        # then dropping display rows. Re-applying the plain newest-first trim
        # here would drop the anchored display rows the window just paid for.
        budget_has_more = False
    else:
        items, budget_has_more = _apply_snapshot_timeline_byte_budget(
            session_id,
            items,
        )
    return ProtocolSessionSnapshotResponse(
        session=session.model_dump(mode="json"),
        state=(
            runtime_state.model_dump(mode="json")
            if runtime_state is not None
            else None
        ),
        timeline=ProtocolTimelineSnapshot(
            items=items,
            nextSeq=next_seq,
            hasMore=has_more or budget_has_more,
        ),
        activeAgents=active_agents,
        approvals=[],
        notices=notices,
        effectiveCapabilities=effective_capabilities,
        runtimeCapabilities=runtime_capabilities,
        catalogs={
            key: catalog.model_dump(mode="json")
            for key, catalog in (
                ("model", model_catalog),
                ("permission", permission_catalog),
            )
            if catalog is not None
        },
        eventCursor=event_cursor(next_seq),
        excludesAgentChildren=exclude_agent_children,
        deferredActivity=deferred_applied,
        serverTime=utc_now(),
    )


# Removed migration route:
# - old: GET /sessions/events/dashboard
# - new: WS /dashboard/ws


@router.get("/{session_id}/events")
async def session_events(
    session_id: str,
    after: str = Query("seq:0"),
    user_id: str = Depends(current_user_id),
    recovery: EventRecoveryService = Depends(get_event_recovery_service),
) -> ProtocolEventRecoveryResponse:
    try:
        return await recovery.recover(
            session_id,
            after=after,
            user_id=user_id,
        )
    except EventCursorError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None


@router.websocket("/{session_id}/ws")
async def session_ws(
    websocket: WebSocket,
    session_id: str,
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
    tickets: ClientWsTicketManager = Depends(_get_ws_tickets),
) -> None:
    ticket_value = websocket.query_params.get("ticket")
    if not isinstance(ticket_value, str) or not ticket_value:
        await websocket.close(code=1008, reason="missing ticket")
        return
    ticket = await tickets.consume(ticket_value, session_id=session_id)
    if ticket is None:
        await websocket.close(code=1008, reason="invalid ticket")
        return
    try:
        await db.get_session(session_id, user_id=ticket.user_id)
    except KeyError:
        await websocket.close(code=1008, reason="session not found")
        return

    await websocket.accept()
    queue = await broker.register(session_id)
    recovery_signal = broker.recovery_signal

    async def send_session_updates() -> None:
        # Durable-writer and aggregate invalidations can overlap. Their
        # deterministic event IDs make duplicate delivery unnecessary on one
        # live socket; keep the cache bounded for long-running sessions.
        sent_event_ids: set[str] = set()
        sent_event_order: deque[str] = deque()
        last_live_projection_event_ids: dict[str, str] = {}
        last_capability_fingerprint: str | None = None
        async with timeline_write_buffer.session_fence(session_id):
            next_seq = await db.get_session_seq(session_id)
        await websocket.send_json(
            protocol_event(
                session_id,
                sequence=next_seq,
                event_type="session.subscribed",
                payload={
                    "clientId": ticket.client_id,
                    "eventCursor": event_cursor(next_seq),
                },
            ).model_dump(mode="json")
        )
        while True:
            try:
                message = await asyncio.wait_for(queue.get(), timeout=15.0)
            except asyncio.TimeoutError:
                await websocket.send_json(
                    {"type": "keepalive", "serverTime": utc_now()}
                )
                continue
            try:
                prepared_events = await message.prepared_events()
            except EventPreparationCapacityError:
                await websocket.close(code=1013, reason="server busy; reconnect to recover")
                return
            for event in prepared_events:
                capability_fingerprint = event.capability_fingerprint
                if capability_fingerprint is not None:
                    if capability_fingerprint == last_capability_fingerprint:
                        continue
                    await websocket.send_text(event.encoded_json)
                    # Only mark the projection after it was delivered.  Keep
                    # capability events outside the event-id cache so an actual
                    # A -> B -> A transition remains observable even if all
                    # three projections share one durable session sequence.
                    last_capability_fingerprint = capability_fingerprint
                    continue
                if event.event_type in _SESSION_WS_LIVE_PROJECTION_EVENT_TYPES:
                    projection_key = event.event_type
                    if event.event_type == "runtime.catalog.updated":
                        projection_key = (
                            f"{event.event_type}:{event.catalog_type}"
                        )
                    if (
                        last_live_projection_event_ids.get(projection_key)
                        == event.event_id
                    ):
                        continue
                    await websocket.send_text(event.encoded_json)
                    # These are current-state projections rather than durable
                    # changes.  Adjacent duplicates are redundant, while an
                    # A -> B -> A transition at one session sequence is real.
                    last_live_projection_event_ids[projection_key] = event.event_id
                    continue
                if event.event_id in sent_event_ids:
                    continue
                await websocket.send_text(event.encoded_json)
                sent_event_ids.add(event.event_id)
                sent_event_order.append(event.event_id)
                if len(sent_event_order) > _SESSION_WS_EVENT_DEDUP_LIMIT:
                    sent_event_ids.discard(sent_event_order.popleft())

    try:
        await run_server_push_until_disconnect(
            websocket,
            send_session_updates(),
            recovery_signal=recovery_signal,
        )
    finally:
        await broker.unregister(session_id, queue)


@router.post("/{session_id}/takeover", response_model=TakeoverResponse)
async def enable_takeover(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
) -> TakeoverResponse:
    try:
        await db.get_session(session_id, user_id=user_id)
        async with timeline_write_buffer.session_fence(session_id):
            session = await db.set_takeover(session_id, True)
        await _publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
        )
        return TakeoverResponse(
            session=await with_effective_session_connector_status(manager, session)
        )
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None


@router.delete("/{session_id}/takeover", response_model=TakeoverResponse)
async def disable_takeover(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    broker: TimelineBroker = Depends(get_timeline_broker),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
    timeline_write_buffer: TimelineWriteBuffer = Depends(
        get_timeline_write_buffer
    ),
) -> TakeoverResponse:
    try:
        await db.get_session(session_id, user_id=user_id)
        async with timeline_write_buffer.session_fence(session_id):
            session = await db.set_takeover(session_id, False)
        await _publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
        )
        return TakeoverResponse(
            session=await with_effective_session_connector_status(manager, session)
        )
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None


# Removed migration route:
# - old: GET /sessions/{session_id}/commands with optional query matching
# - new: GET /sessions/{session_id}/runtime/commands
# Frontend performs fuzzy matching locally after reading the full runtime list.


async def _require_session_action_capability(
    db: Store,
    manager: ConnectorRpcManager,
    session: SessionView,
    capability_id: str,
    *,
    user_id: str,
) -> None:
    effective_session = await with_effective_session_connector_status(manager, session)
    runtime_capabilities = await read_session_capabilities_from_connector(manager, session)
    effective = derive_session_effective_capabilities(
        session=effective_session,
        runtime_capabilities=runtime_capabilities,
    )
    if not capability_is_usable(effective, capability_id):
        raise HTTPException(
            status_code=409,
            detail=f"session capability is unavailable: {capability_id}",
        )


@router.get("/{session_id}/runtime/commands", response_model=SessionCommandListResponse)
async def list_session_runtime_commands(
    session_id: str,
    query: str | None = Query(default=None, max_length=4096),
    limit: int = Query(default=100, ge=1, le=1000),
    include_skills: bool = Query(default=False, alias="includeSkills"),
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
) -> SessionCommandListResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    await _require_session_action_capability(
        db,
        manager,
        session,
        SESSION_COMMANDS,
        user_id=user_id,
    )
    params: dict[str, Any] = {
        "sessionId": session.id,
        "runtime": session.runtime,
        "runtimeId": _session_runtime_id(session),
        "limit": limit,
    }
    if query is not None:
        params["query"] = query
    if include_skills:
        params["includeSkills"] = True
    if session.externalSessionId:
        params["externalSessionId"] = session.externalSessionId
    try:
        result = await manager.request(
            session.connectorId,
            "session.commands",
            params,
            timeout=30,
        )
    except ConnectorOfflineError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    except ConnectorRpcError as exc:
        raise HTTPException(
            status_code=502,
            detail={"code": exc.code, "message": exc.message or exc.code},
        ) from exc
    commands = result.get("commands") if isinstance(result, dict) else None
    if not isinstance(commands, list):
        raise HTTPException(
            status_code=502,
            detail={
                "code": "invalid_command_catalog",
                "message": "connector did not return a command list",
            },
        )
    return SessionCommandListResponse(commands=commands, serverTime=utc_now())


@router.post("/{session_id}/runtime/commands", response_model=SessionCommandResponse)
async def execute_session_command(
    session_id: str,
    payload: SessionCommandRequest,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
) -> SessionCommandResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    await _require_session_action_capability(
        db,
        manager,
        session,
        SESSION_COMMANDS,
        user_id=user_id,
    )
    params: dict[str, Any] = {
        "sessionId": session.id,
        "runtime": session.runtime,
        "runtimeId": _session_runtime_id(session),
        "command": payload.command,
        "args": payload.args,
    }
    if session.externalSessionId:
        params["externalSessionId"] = session.externalSessionId
    if payload.raw is not None:
        params["raw"] = payload.raw
    try:
        result = await manager.request(
            session.connectorId,
            "session.command.execute",
            params,
            timeout=30,
        )
    except (ConnectorOfflineError, TimeoutError):
        return _unknown_command_result(payload.command)
    except ConnectorRpcError as exc:
        raise HTTPException(
            status_code=502,
            detail={"code": exc.code, "message": exc.message or exc.code},
        ) from exc
    if (
        not isinstance(result, dict)
        or result.get("command") != payload.command
        or type(result.get("ok")) is not bool
        or not isinstance(result.get("result"), dict)
        or (result.get("code") is not None and not isinstance(result["code"], str))
        or (result.get("message") is not None and not isinstance(result["message"], str))
    ):
        return _unknown_command_result(payload.command)
    execution = result["result"].get("executionState")
    retryable = result["result"].get("retryable")
    if (
        (execution is not None and execution not in ("accepted", "completed", "unknown"))
        or (retryable is not None and type(retryable) is not bool)
        or (result.get("code") == "command_outcome_unknown" and execution != "unknown")
        or (execution == "unknown" and (result["ok"] or retryable is not False))
    ):
        return _unknown_command_result(payload.command)
    return SessionCommandResponse(
        command=result["command"],
        ok=result["ok"],
        code=result.get("code"),
        message=result.get("message"),
        result=result["result"],
        serverTime=utc_now(),
    )


def _unknown_command_result(command: str) -> SessionCommandResponse:
    return SessionCommandResponse(
        command=command,
        ok=False,
        code="command_outcome_unknown",
        message="Command outcome is unknown. Refresh session state before taking further action.",
        result={"executionState": "unknown", "retryable": False},
        serverTime=utc_now(),
    )


@router.post("/{session_id}/runtime/messages", response_model=RpcResponsePayload)
async def send_message(
    session_id: str,
    payload: MessageCreateRequest,
    user_id: str = Depends(current_user_id),
    run_service: SessionRunService = Depends(get_session_run_service),
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> RpcResponsePayload:
    try:
        result = await run_service.send_message(session_id, payload, user_id=user_id)
        await _publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
        )
        return result
    except SessionRunError as exc:
        await _best_effort_publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
            user_id=user_id,
        )
        _raise_session_run_error(exc)


@router.post("/{session_id}/runtime/interrupt", response_model=RpcResponsePayload)
async def interrupt_session(
    session_id: str,
    payload: SessionInterruptRequest | None = None,
    user_id: str = Depends(current_user_id),
    run_service: SessionRunService = Depends(get_session_run_service),
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> RpcResponsePayload:
    try:
        result = await run_service.interrupt_session(
            session_id,
            user_id=user_id,
            preserve_background=payload.preserveBackground if payload is not None else False,
        )
        await _publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
        )
        return result
    except SessionRunError as exc:
        await _best_effort_publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
            user_id=user_id,
        )
        _raise_session_run_error(exc)


@router.post(
    "/{session_id}/runtime/subagent/stop", response_model=RpcResponsePayload
)
async def stop_subagent(
    session_id: str,
    payload: SessionSubagentStopRequest,
    user_id: str = Depends(current_user_id),
    run_service: SessionRunService = Depends(get_session_run_service),
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> RpcResponsePayload:
    try:
        result = await run_service.stop_subagent(
            session_id,
            user_id=user_id,
            task_id=payload.taskId,
        )
        await _publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
        )
        return result
    except SessionRunError as exc:
        await _best_effort_publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
            user_id=user_id,
        )
        _raise_session_run_error(exc)


@router.post("/{session_id}/runtime/steer", response_model=RpcResponsePayload)
async def steer_session(
    session_id: str,
    payload: SessionSteerRequest,
    user_id: str = Depends(current_user_id),
    run_service: SessionRunService = Depends(get_session_run_service),
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> RpcResponsePayload:
    try:
        result = await run_service.steer_session(
            session_id,
            payload,
            user_id=user_id,
        )
        await _publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
        )
        return result
    except SessionRunError as exc:
        await _best_effort_publish_session_protocol_update(
            db,
            broker,
            manager,
            runtime_state_cache,
            session_id,
            user_id=user_id,
        )
        _raise_session_run_error(exc)


@router.get("/{session_id}/runtime/notices", response_model=RuntimeNoticeListResponse)
async def list_session_runtime_notices(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
) -> RuntimeNoticeListResponse:
    try:
        session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    notices = await read_session_notices_from_connector(manager, session)
    return RuntimeNoticeListResponse(
        notices=notices,
        serverTime=utc_now(),
    )


@router.post("/{session_id}/runtime/notices/{notice_id}/respond", response_model=RpcResponsePayload)
async def respond_interaction(
    session_id: str,
    notice_id: str,
    payload: InteractionRespondRequest,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    broker: TimelineBroker = Depends(get_timeline_broker),
    manager: ConnectorRpcManager = Depends(get_rpc),
    runtime_state_cache: SessionRuntimeStateCache = Depends(
        get_session_runtime_state_cache
    ),
) -> RpcResponsePayload:
    try:
        session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    await _require_session_action_capability(
        db,
        manager,
        session,
        SESSION_INTERACTION_APPROVAL,
        user_id=user_id,
    )
    input_data = await interaction_input_with_runtime_notice_context(
        manager=manager,
        session=session,
        notice_id=notice_id,
        user_input=payload.input or {},
    )
    params: dict[str, Any] = {
        "sessionId": session.id,
        "runtime": session.runtime,
        "runtimeId": _session_runtime_id(session),
        "noticeId": notice_id,
        "actionId": payload.actionId,
        "inputData": input_data,
    }
    if session.externalSessionId:
        params["externalSessionId"] = session.externalSessionId
    try:
        result = await manager.request(
            session.connectorId,
            "interaction.respond",
            params,
            timeout=30,
        )
    except ConnectorOfflineError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    except ConnectorRpcError as exc:
        if exc.code in {
            "not_found",
            "notice_not_found",
            "interaction_not_found",
            "request_not_found",
            "approval_not_found",
        }:
            return RpcResponsePayload(
                ok=False,
                error=RpcError(code=exc.code, message=exc.message or exc.code),
            )
        if exc.code == "conflict":
            raise HTTPException(
                status_code=409,
                detail={"code": exc.code, "message": exc.message or exc.code},
            ) from exc
        raise HTTPException(
            status_code=502,
            detail={"code": exc.code, "message": exc.message or exc.code},
        ) from exc
    await _best_effort_publish_session_protocol_update(
        db,
        broker,
        manager,
        runtime_state_cache,
        session_id,
        user_id=user_id,
    )
    return RpcResponsePayload(ok=True, result=result)


@router.post("/{session_id}/sync", response_model=RpcResponsePayload)
async def sync_session(
    session_id: str,
    user_id: str = Depends(current_user_id),
    db: Store = Depends(get_store),
    manager: ConnectorRpcManager = Depends(get_rpc),
    device_runtimes: DeviceRuntimeService = Depends(get_device_runtime_service),
) -> RpcResponsePayload:
    try:
        session = await db.get_session(session_id, user_id=user_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="session not found") from None
    if not await manager.is_online(session.connectorId):
        raise HTTPException(status_code=409, detail="connector is offline")
    if not session.externalSessionId:
        raise HTTPException(status_code=409, detail="session has no external runtime id")
    try:
        await device_runtimes.ensure_active_running(
            session.connectorId,
            _session_runtime_id(session),
            user_id=user_id,
        )
    except DeviceRuntimeError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.detail) from exc
    try:
        result = await manager.request(
            session.connectorId,
            "session.sync",
            {
                "sessionId": session.id,
                "runtime": session.runtime,
                "runtimeId": _session_runtime_id(session),
                "externalSessionId": session.externalSessionId,
            },
            timeout=60,
        )
    except ConnectorOfflineError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    except ConnectorRpcError as exc:
        raise HTTPException(status_code=502, detail=exc.message or exc.code) from exc
    return RpcResponsePayload(ok=True, result=result)


async def read_runtime_state_live(
    db: Store,
    manager: ConnectorRpcManager,
    runtime_state_cache: SessionRuntimeStateCache,
    session: SessionView,
    user_id: str | None,
) -> SessionRuntimeState:
    """Read the latest runtime-owned session state.

    Side effects:
    - may perform connector RPC to the owning runtime;
    - does not rely on DB status as the source of runtime truth.
    """

    if await manager.is_online(session.connectorId):
        state = await read_runtime_state_from_connector(manager, session)
        if state is not None:
            persisted_session = await db.set_session_status(session.id, state.status)
            state = state.model_copy(update={"updatedSeq": persisted_session.updatedSeq})
            await runtime_state_cache.put(state)
            return state
    cached_state = await runtime_state_cache.get(session.id)
    if cached_state is not None:
        return cached_state
    return await db.get_session_runtime_state(session.id, user_id=user_id)


async def read_session_capabilities_with_fallback(
    db: Store,
    manager: ConnectorRpcManager,
    session: SessionView,
    user_id: str | None,
) -> ProtocolCapabilitySet:
    """Read the latest session capability facts when possible.

    Side effects:
    - may perform connector RPC to the owning runtime;
    - falls back to persisted capability notifications for best-effort
      snapshot and WebSocket publish paths.
    """

    if await manager.is_online(session.connectorId):
        try:
            return await read_session_capabilities_from_connector(manager, session)
        except HTTPException:
            pass
    return ProtocolCapabilitySet.model_validate(
        await db.get_protocol_capabilities(session.connectorId, user_id=user_id)
    )


async def read_runtime_state_from_connector(
    manager: ConnectorRpcManager,
    session: SessionView,
) -> SessionRuntimeState | None:
    params: dict[str, Any] = {
        "sessionId": session.id,
        "runtime": session.runtime,
        "runtimeId": _session_runtime_id(session),
    }
    if session.externalSessionId:
        params["externalSessionId"] = session.externalSessionId
    try:
        result = await manager.request(
            session.connectorId,
            "session.state",
            params,
            timeout=_session_rpc_timeout_seconds(),
        )
    except (ConnectorOfflineError, ConnectorRpcError, TimeoutError):
        return None
    if not isinstance(result, dict):
        return None
    raw_state = result.get("state")
    if not isinstance(raw_state, dict):
        return None
    try:
        return runtime_state_from_rpc_payload(raw_state, session)
    except SessionRuntimeBindingError as exc:
        raise HTTPException(status_code=502, detail=str(exc)) from exc


async def read_session_capabilities_from_connector(
    manager: ConnectorRpcManager,
    session: SessionView,
) -> ProtocolCapabilitySet:
    try:
        return await read_session_capability_facts(
            manager, session, runtime_id=_session_runtime_id(session),
        )
    except ConnectorOfflineError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    except TimeoutError as exc:
        raise HTTPException(
            status_code=504,
            detail={
                "code": "runtime_capabilities_timeout",
                "message": "connector session capabilities request timed out",
            },
        ) from exc
    except ConnectorRpcError as exc:
        raise HTTPException(
            status_code=502,
            detail={"code": exc.code, "message": exc.message or exc.code},
        ) from exc
    except ValueError as exc:
        raise HTTPException(
            status_code=502,
            detail={
                "code": "invalid_capability_set",
                "message": str(exc),
            },
        ) from exc


async def request_session_runtime_catalog(
    manager: ConnectorRpcManager,
    session: SessionView,
    method: str,
    limit: int,
) -> Any:
    """Request a runtime-level catalog for an existing session.

    Side effects:
    - sends a connector RPC request to the session's owning runtime.
    """

    try:
        return await manager.request(
            session.connectorId,
            method,
            {
                "runtime": session.runtime,
                "runtimeId": _session_runtime_id(session),
                "limit": limit,
            },
            timeout=30,
        )
    except ConnectorOfflineError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    except ConnectorRpcError as exc:
        raise HTTPException(
            status_code=502,
            detail={"code": exc.code, "message": exc.message or exc.code},
        ) from exc


async def request_session_context_usage(
    manager: ConnectorRpcManager,
    session: SessionView,
    *,
    detail: str,
) -> Any:
    """Ask the session's runtime for its context-window usage.

    Side effects:
    - sends a connector RPC request to the session's owning runtime.
    """

    try:
        return await manager.request(
            session.connectorId,
            "session.contextUsage",
            {
                "sessionId": session.id,
                "runtime": session.runtime,
                "runtimeId": _session_runtime_id(session),
                "detail": detail,
            },
            timeout=30,
        )
    except ConnectorOfflineError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    except ConnectorRpcError as exc:
        raise HTTPException(
            status_code=502,
            detail={"code": exc.code, "message": exc.message or exc.code},
        ) from exc


async def read_session_notices_from_connector(
    manager: ConnectorRpcManager,
    session: SessionView,
) -> list[NoticeIn]:
    params: dict[str, Any] = {
        "sessionId": session.id,
        "runtime": session.runtime,
        "runtimeId": _session_runtime_id(session),
    }
    if session.externalSessionId:
        params["externalSessionId"] = session.externalSessionId
    try:
        result = await manager.request(
            session.connectorId,
            "session.notices",
            params,
            timeout=_session_rpc_timeout_seconds(),
        )
    except ConnectorOfflineError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    except TimeoutError as exc:
        raise HTTPException(
            status_code=504,
            detail={
                "code": "runtime_notices_timeout",
                "message": "connector session notices request timed out",
            },
        ) from exc
    except ConnectorRpcError as exc:
        raise HTTPException(
            status_code=502,
            detail={"code": exc.code, "message": exc.message or exc.code},
        ) from exc
    raw_notices = result.get("notices") if isinstance(result, dict) else None
    if not isinstance(raw_notices, list):
        raise HTTPException(
            status_code=502,
            detail={
                "code": "invalid_runtime_notices",
                "message": "connector did not return runtime notices",
            },
        )
    try:
        return [NoticeIn.model_validate(notice) for notice in raw_notices]
    except ValueError as exc:
        raise HTTPException(
            status_code=502,
            detail={"code": "invalid_runtime_notices", "message": str(exc)},
        ) from exc


async def interaction_input_with_runtime_notice_context(
    manager: ConnectorRpcManager,
    session: SessionView,
    notice_id: str,
    user_input: Mapping[str, Any],
) -> dict[str, Any]:
    notice_context = await best_effort_runtime_notice_context(
        manager,
        session,
        notice_id,
    )
    return merge_interaction_input(
        notice_context=notice_context,
        user_input=user_input,
    )


async def best_effort_runtime_notice_context(
    manager: ConnectorRpcManager,
    session: SessionView,
    notice_id: str,
) -> dict[str, Any]:
    params: dict[str, Any] = {
        "sessionId": session.id,
        "runtime": session.runtime,
        "runtimeId": _session_runtime_id(session),
    }
    if session.externalSessionId:
        params["externalSessionId"] = session.externalSessionId
    try:
        result = await manager.request(
            session.connectorId,
            "session.notices",
            params,
            timeout=_session_rpc_timeout_seconds(),
        )
    except (ConnectorOfflineError, ConnectorRpcError):
        return {}
    raw_notices = result.get("notices") if isinstance(result, dict) else None
    if not isinstance(raw_notices, list):
        return {}
    for raw_notice in raw_notices:
        try:
            notice = NoticeIn.model_validate(raw_notice)
        except ValueError:
            continue
        if notice.noticeId == notice_id:
            return dict(notice.context)
    return {}


def merge_interaction_input(
    notice_context: Mapping[str, Any],
    user_input: Mapping[str, Any],
) -> dict[str, Any]:
    merged = {**notice_context, **user_input}
    notice_approval_source = notice_context.get("approvalSource")
    input_approval_source = user_input.get("approvalSource")
    if isinstance(notice_approval_source, Mapping) and isinstance(
        input_approval_source,
        Mapping,
    ):
        merged["approvalSource"] = {
            **notice_approval_source,
            **input_approval_source,
        }
    return merged


async def read_session_notices_for_snapshot(
    manager: ConnectorRpcManager,
    session: SessionView,
) -> list[NoticeIn]:
    try:
        return await read_session_notices_from_connector(manager, session)
    except HTTPException:
        return []


def _session_runtime_id(session: SessionView) -> str:
    return session.runtimeId or session.runtime


def runtime_state_from_rpc_payload(
    raw_state: dict[str, Any],
    session: SessionView,
) -> SessionRuntimeState:
    now = utc_now()
    session_id, runtime, runtime_id = resolve_session_runtime_binding(
        raw_state,
        session_id=session.id,
        runtime_type=session.runtime,
        runtime_id=_session_runtime_id(session),
    )
    return SessionRuntimeState.model_validate(
        {
            "sessionId": session_id,
            "runtime": runtime,
            "runtimeId": runtime_id,
            "externalSessionId": raw_state.get("externalSessionId")
            or session.externalSessionId,
            "status": raw_state.get("status") or "idle",
            "selections": raw_state.get("selections")
            if isinstance(raw_state.get("selections"), dict)
            else {},
            "statusReason": raw_state.get("statusReason"),
            "error": raw_state.get("error")
            if isinstance(raw_state.get("error"), dict)
            else None,
            "metadata": raw_state.get("metadata")
            if isinstance(raw_state.get("metadata"), dict)
            else {},
            "updatedSeq": session.updatedSeq,
            "createdAt": now,
            "updatedAt": now,
        }
    )


def session_with_runtime_state(
    session: SessionView,
    state: SessionRuntimeState,
) -> SessionView:
    return session.model_copy(
        update={
            "externalSessionId": state.externalSessionId or session.externalSessionId,
            "status": state.status,
        }
    )

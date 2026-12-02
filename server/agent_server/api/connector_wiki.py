from __future__ import annotations

import asyncio
from typing import Annotated

from fastapi import APIRouter, Depends, WebSocket
from starlette.requests import HTTPConnection

from agent_server.core.utc import utc_now
from agent_server.deps import get_store
from agent_server.infra.repositories.facade import Store
from agent_server.infra.wiki_watch_broker import (
    WikiWatchBroker,
    wiki_root_is_absolute,
    wiki_ws_scope,
)
from agent_server.infra.ws_tickets import ClientWsTicketManager
from agent_server.services.workspace import (
    WorkspaceServiceError,
    resolve_workspace_path,
)

router = APIRouter(prefix="/connectors", tags=["connector-wiki"])

WIKI_KEEPALIVE_SECONDS = 15.0


def _get_ws_tickets(conn: HTTPConnection) -> ClientWsTicketManager:
    return conn.app.state.ws_tickets


def _get_wiki_broker(conn: HTTPConnection) -> WikiWatchBroker:
    return conn.app.state.wiki_watch_broker


@router.websocket("/{connector_id}/wiki/ws")
async def wiki_watch_ws(
    websocket: WebSocket,
    connector_id: str,
    db: Annotated[Store, Depends(get_store)],
    tickets: Annotated[ClientWsTicketManager, Depends(_get_ws_tickets)],
    broker: Annotated[WikiWatchBroker, Depends(_get_wiki_broker)],
) -> None:
    """One vault's change hints.

    Frames are `{"type":"wiki.changed","kind":"changes"|"resync",...}` and a
    keepalive every 15 s. A hint is not data: the client always re-scans the
    vault, so a dropped frame only delays freshness until the next event or
    the client's periodic scan.
    """
    root = websocket.query_params.get("root")
    ticket_value = websocket.query_params.get("ticket")
    if not root or not ticket_value:
        await websocket.close(code=1008, reason="missing ticket or root")
        return
    if not wiki_root_is_absolute(root):
        await websocket.close(code=1008, reason="root must be an absolute path")
        return
    ticket = await tickets.consume_scope(
        ticket_value, scope=wiki_ws_scope(connector_id, root)
    )
    if ticket is None:
        await websocket.close(code=1008, reason="invalid ticket")
        return
    try:
        connector = await db.get_connector(connector_id)
    except KeyError:
        await websocket.close(code=4404)
        return
    if connector.userId != ticket.user_id:
        await websocket.close(code=4404)
        return
    try:
        path = resolve_workspace_path(root, ".")
    except WorkspaceServiceError:
        await websocket.close(code=1008, reason="invalid root")
        return

    # Opening the Wiki tab is also how a vault becomes known to the server.
    # MCP clients cannot choose a vault that the user has never opened, and a
    # re-open only refreshes `last_seen_at`.
    try:
        display_name = root.rstrip("/\\").rsplit("/", 1)[-1].rsplit("\\", 1)[-1] or "Wiki"
        await db.upsert_wiki_vault(
            user_id=ticket.user_id,
            connector_id=connector_id,
            root=root,
            name=display_name,
        )
    except Exception:  # noqa: BLE001 - a registry write must not break the feed
        pass

    await websocket.accept()
    await websocket.app.state.usage_recorder.touch_user(ticket.user_id)
    key, queue = await broker.attach(
        connector_id=connector_id,
        root=root,
        path=path,
    )
    try:
        # A positive "the socket works" signal: the client uses the first
        # frame to reset its reconnect backoff. Keepalives are filtered before
        # the typed stream, so they cannot serve that purpose.
        await websocket.send_json(
            {"type": "wiki.subscribed", "serverTime": utc_now()}
        )
        while True:
            try:
                payload = await asyncio.wait_for(
                    queue.get(), timeout=WIKI_KEEPALIVE_SECONDS
                )
            except TimeoutError:
                # Sending also detects a socket that went away while idle.
                await websocket.send_json(
                    {"type": "keepalive", "serverTime": utc_now()}
                )
                continue
            await websocket.send_json(payload)
    finally:
        await broker.detach(key, queue)

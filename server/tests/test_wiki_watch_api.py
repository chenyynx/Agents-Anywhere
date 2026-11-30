from __future__ import annotations

import asyncio
from types import SimpleNamespace

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from pydantic import ValidationError
from starlette.websockets import WebSocketDisconnect

from agent_server.api import client_ws, connector_wiki
from agent_server.core.protocol import ProtocolWsTicketScope
from agent_server.deps import current_user_id, get_store
from agent_server.infra.ws_tickets import ClientWsTicketManager


class FakeStore:
    async def get_connector(self, connector_id: str):
        if connector_id != "c1":
            raise KeyError(connector_id)
        return SimpleNamespace(id="c1", userId="u1")


class FakeTickets:
    async def consume_scope(self, token: str, *, scope: str):
        if token == "wiki-ticket" and scope == "wiki:c1:/srv/vault":
            return SimpleNamespace(user_id="u1")
        return None


class FakeUsageRecorder:
    async def touch_user(self, user_id: str) -> None:
        return None


class FakeBroker:
    def __init__(self) -> None:
        self.attached: list[dict] = []
        self.detached: list[tuple] = []

    async def attach(self, *, connector_id: str, root: str, path: str):
        self.attached.append(
            {"connector_id": connector_id, "root": root, "path": path}
        )
        queue: asyncio.Queue[dict] = asyncio.Queue()
        queue.put_nowait(
            {
                "type": "wiki.changed",
                "kind": "changes",
                "paths": ["A.md"],
                "count": 1,
            }
        )
        return ("key", queue)

    async def detach(self, key, queue) -> None:
        self.detached.append((key, queue))


def test_wiki_ticket_scope_requires_connector_and_root() -> None:
    with pytest.raises(ValidationError):
        ProtocolWsTicketScope(wiki=True)
    with pytest.raises(ValidationError):
        ProtocolWsTicketScope(wiki=True, connectorId="c1", root="")
    with pytest.raises(ValidationError):
        ProtocolWsTicketScope(wiki=True, dashboard=True, connectorId="c1", root="/v")
    scope = ProtocolWsTicketScope(wiki=True, connectorId="c1", root="/srv/vault")
    assert (scope.connectorId, scope.root) == ("c1", "/srv/vault")


def ticket_app() -> FastAPI:
    app = FastAPI()
    app.include_router(client_ws.router, prefix="/api/v2")
    app.state.ws_tickets = ClientWsTicketManager()
    app.state.store = FakeStore()
    app.dependency_overrides[get_store] = lambda: app.state.store
    app.dependency_overrides[current_user_id] = lambda: "u1"
    return app


def test_ws_ticket_issues_a_wiki_scope_for_an_owned_connector() -> None:
    app = ticket_app()
    with TestClient(app) as client:
        response = client.post(
            "/api/v2/ws-ticket",
            json={
                "clientId": "ios-wiki",
                "scope": {
                    "wiki": True,
                    "connectorId": "c1",
                    "root": "/srv/vault",
                },
            },
        )
    assert response.status_code == 200, response.text
    assert response.json()["ticket"].startswith("wst_")


def test_ws_ticket_rejects_unknown_connector_and_relative_root() -> None:
    app = ticket_app()
    with TestClient(app) as client:
        unknown = client.post(
            "/api/v2/ws-ticket",
            json={
                "clientId": "ios-wiki",
                "scope": {
                    "wiki": True,
                    "connectorId": "c2",
                    "root": "/srv/vault",
                },
            },
        )
        assert unknown.status_code == 404
        relative = client.post(
            "/api/v2/ws-ticket",
            json={
                "clientId": "ios-wiki",
                "scope": {"wiki": True, "connectorId": "c1", "root": "vault"},
            },
        )
        assert relative.status_code == 422
        # `~` roots are resolved by the Connector, so they stay accepted.
        home = client.post(
            "/api/v2/ws-ticket",
            json={
                "clientId": "ios-wiki",
                "scope": {
                    "wiki": True,
                    "connectorId": "c1",
                    "root": "~/AgentsAnywhere/wiki",
                },
            },
        )
        assert home.status_code == 200, home.text


def build_app() -> FastAPI:
    app = FastAPI()
    app.include_router(connector_wiki.router, prefix="/api/v2")
    app.state.ws_tickets = FakeTickets()
    app.state.wiki_watch_broker = FakeBroker()
    app.state.store = FakeStore()
    app.state.usage_recorder = FakeUsageRecorder()
    app.dependency_overrides[get_store] = lambda: app.state.store
    return app


def test_wiki_socket_delivers_a_change_and_detaches() -> None:
    app = build_app()
    broker: FakeBroker = app.state.wiki_watch_broker
    with TestClient(app) as client:
        with client.websocket_connect(
            "/api/v2/connectors/c1/wiki/ws?root=/srv/vault&ticket=wiki-ticket"
        ) as ws:
            subscribed = ws.receive_json()
            assert subscribed["type"] == "wiki.subscribed"
            assert isinstance(subscribed["serverTime"], str)
            assert ws.receive_json() == {
                "type": "wiki.changed",
                "kind": "changes",
                "paths": ["A.md"],
                "count": 1,
            }
        assert broker.attached == [
            {"connector_id": "c1", "root": "/srv/vault", "path": "/srv/vault"}
        ]
        assert len(broker.detached) == 1


def test_wiki_socket_rejects_a_missing_or_mismatched_ticket() -> None:
    app = build_app()
    with TestClient(app) as client:
        with pytest.raises(WebSocketDisconnect) as missing:
            with client.websocket_connect(
                "/api/v2/connectors/c1/wiki/ws?ticket=wiki-ticket"
            ):
                pass
        assert missing.value.code == 1008
        with pytest.raises(WebSocketDisconnect) as wrong:
            with client.websocket_connect(
                "/api/v2/connectors/c1/wiki/ws?root=/other&ticket=wiki-ticket"
            ):
                pass
        assert wrong.value.code == 1008
        with pytest.raises(WebSocketDisconnect) as relative:
            with client.websocket_connect(
                "/api/v2/connectors/c1/wiki/ws?root=vault&ticket=wiki-ticket"
            ):
                pass
        assert relative.value.code == 1008
    assert app.state.wiki_watch_broker.attached == []


def test_wiki_socket_checks_connector_ownership() -> None:
    app = build_app()

    class OtherUserStore:
        async def get_connector(self, connector_id: str):
            return SimpleNamespace(id=connector_id, userId="someone-else")

    app.state.store = OtherUserStore()
    app.dependency_overrides[get_store] = lambda: app.state.store
    with TestClient(app) as client:
        with pytest.raises(WebSocketDisconnect) as denied:
            with client.websocket_connect(
                "/api/v2/connectors/c1/wiki/ws?root=/srv/vault&ticket=wiki-ticket"
            ):
                pass
        assert denied.value.code == 4404
    assert app.state.wiki_watch_broker.attached == []

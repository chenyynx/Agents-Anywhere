from __future__ import annotations

from typing import Any

from fastapi import FastAPI
from fastapi.testclient import TestClient

from agent_server.api import sessions_changes
from agent_server.core.models import SessionView
from agent_server.deps import current_user_id, get_rpc, get_store
from agent_server.infra.connector_rpc import ConnectorOfflineError, ConnectorRpcError


class FakeStore:
    def __init__(self, cwd: str | None = "/work/repo") -> None:
        self.cwd = cwd
        self.user_ids: list[str | None] = []

    async def get_session(self, session_id: str, user_id: str | None = None) -> SessionView:
        self.user_ids.append(user_id)
        if session_id != "sess_1":
            raise KeyError(session_id)
        return SessionView(
            id="sess_1",
            connectorId="conn_1",
            connectorStatus="online",
            runtime="claude",
            cwd=self.cwd,
            status="idle",
            takeover=False,
            updatedSeq=0,
        )


class FakeRpc:
    def __init__(self, *, online: bool = True) -> None:
        self.online = online
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.response: Any = {"isGit": True, "files": [], "fileCount": 0, "truncated": False}
        self.error: Exception | None = None

    async def is_online(self, connector_id: str) -> bool:
        return self.online and connector_id == "conn_1"

    async def request(
        self, connector_id: str, method: str, params: dict[str, Any], *, timeout: float
    ) -> Any:
        self.calls.append((method, params, timeout))
        if self.error is not None:
            raise self.error
        return self.response


def _client(store: FakeStore, rpc: FakeRpc) -> TestClient:
    app = FastAPI()
    app.include_router(sessions_changes.router)
    app.dependency_overrides[current_user_id] = lambda: "user_1"
    app.dependency_overrides[get_store] = lambda: store
    app.dependency_overrides[get_rpc] = lambda: rpc
    return TestClient(app)


def test_changes_proxies_git_diff_with_the_session_workspace() -> None:
    rpc = FakeRpc()
    store = FakeStore()
    client = _client(store, rpc)

    response = client.get(
        "/sessions/sess_1/changes",
        params={"base": "HEAD~1", "head": "HEAD"},
    )

    assert response.status_code == 200
    assert response.json()["result"]["isGit"] is True
    assert store.user_ids == ["user_1"]
    assert rpc.calls == [
        (
            "git.diff",
            {
                "sessionId": "sess_1",
                "root": "/work/repo",
                "base": "HEAD~1",
                "head": "HEAD",
                "maxBytes": sessions_changes.MAX_CHANGES_BYTES,
                "maxFiles": sessions_changes.MAX_CHANGES_FILES,
            },
            sessions_changes.CHANGES_TIMEOUT_SECONDS,
        )
    ]


def test_changes_rejects_unsupported_scopes_before_calling_the_connector() -> None:
    rpc = FakeRpc()
    response = _client(FakeStore(), rpc).get(
        "/sessions/sess_1/changes", params={"scope": "commit"}
    )
    assert response.status_code == 422
    assert rpc.calls == []


def test_changes_reports_an_offline_connector_as_conflict() -> None:
    response = _client(FakeStore(), FakeRpc(online=False)).get(
        "/sessions/sess_1/changes"
    )
    assert response.status_code == 409


def test_changes_requires_a_session_workspace() -> None:
    response = _client(FakeStore(cwd=None), FakeRpc()).get(
        "/sessions/sess_1/changes"
    )
    assert response.status_code == 422


def test_changes_maps_connector_failures_to_bad_gateway() -> None:
    rpc = FakeRpc()
    rpc.error = ConnectorRpcError("git_failed", "not a repository")
    response = _client(FakeStore(), rpc).get("/sessions/sess_1/changes")
    assert response.status_code == 502


def test_changes_maps_a_dropped_connection_to_conflict() -> None:
    rpc = FakeRpc()
    rpc.error = ConnectorOfflineError("connector disconnected")
    response = _client(FakeStore(), rpc).get("/sessions/sess_1/changes")
    assert response.status_code == 409


def test_changes_rejects_a_response_over_the_file_limit() -> None:
    rpc = FakeRpc()
    rpc.response = {
        "isGit": True,
        "files": [{"path": f"f{index}"} for index in range(501)],
        "fileCount": 501,
        "truncated": False,
    }
    response = _client(FakeStore(), rpc).get("/sessions/sess_1/changes")
    assert response.status_code == 502

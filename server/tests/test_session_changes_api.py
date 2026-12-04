from __future__ import annotations

from types import SimpleNamespace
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
        self.items: list[Any] = []
        self.timeline_calls: list[dict[str, Any]] = []
        self.timeline_error: Exception | None = None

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

    async def list_timeline_latest(
        self, *, session_id: str, limit: int, main_only: bool = False
    ) -> tuple[list[Any], bool]:
        self.timeline_calls.append(
            {"session_id": session_id, "limit": limit, "main_only": main_only}
        )
        if self.timeline_error is not None:
            raise self.timeline_error
        return self.items, False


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
    assert store.timeline_calls == [
        {
            "session_id": "sess_1",
            "limit": sessions_changes.RECENT_TIMELINE_LIMIT,
            "main_only": True,
        }
    ]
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
                "paths": [],
            },
            sessions_changes.CHANGES_TIMEOUT_SECONDS,
        )
    ]


def test_changes_passes_recent_file_change_paths_for_repo_fallback() -> None:
    rpc = FakeRpc()
    store = FakeStore()
    store.items = [
        SimpleNamespace(
            content={"kind": "file_change", "path": "/home/ubuntu/wt/a.swift"}
        ),
        SimpleNamespace(
            content={
                "kind": "file_change",
                "changes": [{"path": "/home/ubuntu/wt/b.swift"}],
            }
        ),
        SimpleNamespace(content={"kind": "assistant_text", "text": "done"}),
        SimpleNamespace(
            content={"kind": "file_change", "path": "/home/ubuntu/wt/a.swift"}
        ),
    ]
    client = _client(store, rpc)

    response = client.get("/sessions/sess_1/changes")

    assert response.status_code == 200
    assert rpc.calls[0][1]["paths"] == [
        "/home/ubuntu/wt/a.swift",
        "/home/ubuntu/wt/b.swift",
    ]


def test_changes_synthesizes_turn_files_when_no_repository_exists() -> None:
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [
        SimpleNamespace(
            content={
                "kind": "file_change",
                "changes": [
                    {
                        "path": "/home/ubuntu/.claude/memory/MEMORY.md",
                        "action": "update",
                        "diff": (
                            "--- a/MEMORY.md\n"
                            "+++ b/MEMORY.md\n"
                            "@@ -1 +1,2 @@\n"
                            "-old\n"
                            "+new\n"
                            "+more\n"
                        ),
                    }
                ],
            }
        )
    ]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    assert response.status_code == 200
    result = response.json()["result"]
    assert result["isGit"] is True
    assert result["source"] == "turn"
    assert result["fileCount"] == 1
    file = result["files"][0]
    assert file["path"] == "/home/ubuntu/.claude/memory/MEMORY.md"
    assert file["status"] == "modified"
    assert (file["added"], file["removed"]) == (2, 1)


def test_changes_keeps_the_non_git_empty_state_without_turn_files() -> None:
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }

    response = _client(FakeStore(cwd="/home/ubuntu"), rpc).get(
        "/sessions/sess_1/changes"
    )

    assert response.status_code == 200
    assert response.json()["result"]["isGit"] is False


def test_changes_still_works_when_the_timeline_read_fails() -> None:
    rpc = FakeRpc()
    store = FakeStore()
    store.timeline_error = RuntimeError("timeline unavailable")
    client = _client(store, rpc)

    response = client.get("/sessions/sess_1/changes")

    assert response.status_code == 200
    assert rpc.calls[0][1]["paths"] == []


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

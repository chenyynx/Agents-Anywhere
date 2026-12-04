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
        self.timeline_has_more = False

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

    async def list_timeline_file_changes(
        self, *, session_id: str, limit: int
    ) -> tuple[list[Any], bool]:
        self.timeline_calls.append({"session_id": session_id, "limit": limit})
        if self.timeline_error is not None:
            raise self.timeline_error
        return self.items, self.timeline_has_more


class FakeRpc:
    def __init__(self, *, online: bool = True) -> None:
        self.online = online
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.response: Any = {"isGit": True, "files": [], "fileCount": 0, "truncated": False}
        self.responses: dict[str, Any] = {}
        self.error: Exception | None = None
        self.cumulative_error: Exception | None = None

    async def is_online(self, connector_id: str) -> bool:
        return self.online and connector_id == "conn_1"

    async def request(
        self, connector_id: str, method: str, params: dict[str, Any], *, timeout: float
    ) -> Any:
        self.calls.append((method, params, timeout))
        if method == "fs.cumulativeDiff":
            if self.cumulative_error is not None:
                raise self.cumulative_error
            return self.responses.get(
                method,
                {"files": [], "fileCount": 0, "truncated": False},
            )
        if self.error is not None:
            raise self.error
        return self.responses.get(method, self.response)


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
            "limit": sessions_changes.MAX_FILE_CHANGE_ROWS,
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


def _edit_item(path: str, old: str, new: str, diff: str) -> SimpleNamespace:
    return SimpleNamespace(
        content={
            "kind": "file_change",
            "toolName": "Edit",
            "input": {"old_string": old, "new_string": new, "replace_all": False},
            "changes": [
                {"path": path, "action": "update", "toolName": "Edit", "diff": diff}
            ],
        }
    )


_NOTE = "/home/ubuntu/note.md"
_ONE_LINE_DIFF = "--- a/note.md\n+++ b/note.md\n@@ -1 +1 @@\n-a\n+b\n"


def test_changes_prefers_the_cumulative_reconstruction() -> None:
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]
    rpc.responses["fs.cumulativeDiff"] = {
        "files": [
            {
                "path": _NOTE,
                "oldPath": None,
                "status": "modified",
                "added": 1,
                "removed": 1,
                "binary": False,
                "patch": _ONE_LINE_DIFF,
                "truncated": False,
            }
        ],
        "fileCount": 1,
        "truncated": False,
        "source": "cumulative",
    }

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    assert response.status_code == 200
    result = response.json()["result"]
    assert result["source"] == "cumulative"
    assert [call[0] for call in rpc.calls] == ["git.diff", "fs.cumulativeDiff"]
    assert rpc.calls[1][1]["files"] == [
        {
            "path": _NOTE,
            "steps": [
                {"action": "edit", "old": "a\n", "new": "b\n", "replaceAll": False}
            ],
        }
    ]


def _write_item(path: str, raw: str, line_stat: dict[str, Any]) -> SimpleNamespace:
    return SimpleNamespace(
        content={
            "kind": "file_change",
            "toolName": "Write",
            "lineStat": line_stat,
            "input": {"file_path": path, "content": raw},
            "changes": [
                {"path": path, "action": "add", "toolName": "Write", "diff": raw}
            ],
        }
    )


def test_changes_renders_a_counted_write_create_as_an_added_file(
    monkeypatch,
) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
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
        _write_item(
            _NOTE,
            "hello\nworld\n",
            {"addedLineCount": 2, "removedLineCount": 0},
        )
    ]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    result = response.json()["result"]
    assert result["source"] == "turn"
    file = result["files"][0]
    assert file["status"] == "added"
    assert (file["added"], file["removed"]) == (2, 0)
    assert "new file mode 100644" in file["patch"]
    assert "+hello" in file["patch"] and "+world" in file["patch"]


def test_changes_skips_failed_file_changes(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    item = _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)
    item.content["isError"] = True
    store.items = [item]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    result = response.json()["result"]
    assert result["isGit"] is False
    assert result["files"] == []
    assert [call[0] for call in rpc.calls] == ["git.diff"]


def test_changes_never_renders_a_write_update_as_a_whole_file_addition(
    monkeypatch,
) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [_write_item(_NOTE, "replacement\n", {"skipped": True})]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    result = response.json()["result"]
    assert result["isGit"] is False
    assert result["files"] == []


def test_changes_concatenates_per_edit_patches_when_reconstruction_fails() -> None:
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    rpc.cumulative_error = RuntimeError("connector does not support cumulative diff")
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [
        _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(_NOTE, "b\n", "c\n", _ONE_LINE_DIFF),
    ]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    assert response.status_code == 200
    result = response.json()["result"]
    assert result["source"] == "turn"
    file = result["files"][0]
    assert (file["added"], file["removed"]) == (2, 2)
    assert file["patch"].count("diff --git ") == 2


def test_changes_skips_cumulative_when_the_row_window_is_truncated() -> None:
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    store.timeline_has_more = True
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    result = response.json()["result"]
    assert result["source"] == "turn"
    assert result["truncated"] is True
    assert [call[0] for call in rpc.calls] == ["git.diff"]


def test_changes_cumulative_flag_off_skips_the_connector(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    assert response.status_code == 200
    assert [call[0] for call in rpc.calls] == ["git.diff"]
    assert response.json()["result"]["source"] == "turn"


def test_changes_git_repo_never_calls_cumulative() -> None:
    rpc = FakeRpc()
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    assert response.status_code == 200
    assert [call[0] for call in rpc.calls] == ["git.diff"]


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


def test_changes_counts_header_like_content_inside_a_hunk() -> None:
    patch = (
        "diff --git a/f b/f\n"
        "--- a/f\n"
        "+++ b/f\n"
        "@@ -1 +1,2 @@\n"
        "--- sql comment\n"
        "+++i;\n"
        "+ok\n"
    )
    assert sessions_changes._diff_counts(patch) == (2, 1)


def test_changes_groups_relative_and_absolute_paths(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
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
        _edit_item("note.md", "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item("/home/ubuntu/note.md", "b\n", "c\n", _ONE_LINE_DIFF),
    ]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    result = response.json()["result"]
    assert result["fileCount"] == 1
    file = result["files"][0]
    assert file["path"] == "/home/ubuntu/note.md"
    assert (file["added"], file["removed"]) == (2, 2)


def test_edit_chains_group_relative_and_absolute_paths() -> None:
    chains = sessions_changes._edit_chains(
        [
            _edit_item("note.md", "a\n", "b\n", _ONE_LINE_DIFF),
            _edit_item("/home/ubuntu/note.md", "b\n", "c\n", _ONE_LINE_DIFF),
        ],
        "/home/ubuntu",
    )

    assert len(chains) == 1
    assert chains[0]["path"] == "/home/ubuntu/note.md"
    assert len(chains[0]["steps"]) == 2


def test_changes_reads_a_codex_kind_object(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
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
                "tool": "apply_patch",
                "changes": [
                    {
                        "path": _NOTE,
                        "kind": {"type": "modify"},
                        "diff": _ONE_LINE_DIFF,
                    }
                ],
            }
        )
    ]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    file = response.json()["result"]["files"][0]
    assert file["status"] == "modified"
    assert (file["added"], file["removed"]) == (1, 1)


def test_changes_reads_an_old_write_create_without_line_stat(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    item = _write_item(_NOTE, "hello\n", {})
    del item.content["lineStat"]
    item.content["output"] = "File created successfully at: /home/ubuntu/note.md"
    store.items = [item]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    file = response.json()["result"]["files"][0]
    assert file["status"] == "added"
    assert "+hello" in file["patch"]


def test_changes_skips_a_running_file_change(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    item = _write_item(
        _NOTE, "hello\n", {"addedLineCount": 1, "removedLineCount": 0}
    )
    item.status = "running"
    store.items = [item]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    result = response.json()["result"]
    assert result["isGit"] is False
    assert result["files"] == []


def test_changes_skips_synthetic_file_changes(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
    rpc = FakeRpc()
    rpc.response = {
        "isGit": False,
        "root": "/home/ubuntu",
        "files": [],
        "fileCount": 0,
        "truncated": False,
    }
    store = FakeStore(cwd="/home/ubuntu")
    item = _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)
    item.content["synthetic"] = True
    item.content["missingResult"] = True
    store.items = [item]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    result = response.json()["result"]
    assert result["isGit"] is False
    assert result["files"] == []


def test_changes_reads_the_dsh_change_kind(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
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
                "tool": "edit",
                "changes": [
                    {"path": _NOTE, "kind": "update", "diff": _ONE_LINE_DIFF}
                ],
            }
        )
    ]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    file = response.json()["result"]["files"][0]
    assert (file["added"], file["removed"]) == (1, 1)
    assert file["status"] == "modified"


def test_changes_reads_a_dsh_write_create_with_its_kind(monkeypatch) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_CUMULATIVE", "0")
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
                "tool": "write",
                "lineStat": {"addedLineCount": 1, "removedLineCount": 0},
                "changes": [{"path": _NOTE, "kind": "add", "diff": "hello\n"}],
            }
        )
    ]

    response = _client(store, rpc).get("/sessions/sess_1/changes")

    file = response.json()["result"]["files"][0]
    assert file["status"] == "added"
    assert (file["added"], file["removed"]) == (1, 0)
    assert "+hello" in file["patch"]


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
        "/sessions/sess_1/changes", params={"scope": "turn"}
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


# --- M4a: scope=commit and the scope menu ---------------------------------

SHA = "0123456789abcdef0123456789abcdef01234567"


def test_commit_scope_diffs_the_commit_against_its_first_parent() -> None:
    rpc = FakeRpc()
    response = _client(FakeStore(), rpc).get(
        "/sessions/sess_1/changes", params={"scope": "commit", "commit": SHA}
    )

    assert response.status_code == 200
    method, params, _ = rpc.calls[0]
    assert method == "git.diff"
    assert (params["base"], params["head"]) == (f"{SHA}^", SHA)
    result = response.json()["result"]
    assert result["scope"] == "commit" and result["commit"] == SHA


def test_commit_scope_never_falls_back_to_turn_files() -> None:
    rpc = FakeRpc()
    rpc.response = {"isGit": False, "files": [], "fileCount": 0, "truncated": False}
    store = FakeStore()
    store.items = [
        SimpleNamespace(
            content={
                "kind": "file_change",
                "changes": [
                    {
                        "path": "/work/repo/a.txt",
                        "action": "update",
                        "diff": "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n",
                    }
                ],
            },
            status="completed",
        )
    ]
    response = _client(store, rpc).get(
        "/sessions/sess_1/changes", params={"scope": "commit", "commit": SHA}
    )

    assert response.status_code == 200
    assert [call[0] for call in rpc.calls] == ["git.diff"]
    assert response.json()["result"]["isGit"] is False
    assert response.json()["result"]["files"] == []


def test_commit_scope_validation() -> None:
    rpc = FakeRpc()
    client = _client(FakeStore(), rpc)
    cases = [
        {"scope": "commit"},
        {"scope": "commit", "commit": "HEAD"},
        {"scope": "commit", "commit": "abc"},
        {"scope": "commit", "commit": "0123456"},
        {"scope": "commit", "commit": SHA.upper()},
        {"scope": "commit", "commit": "--output=/tmp/x"},
        {"scope": "commit", "commit": SHA, "base": "HEAD"},
        {"scope": "commit", "commit": SHA, "head": "HEAD"},
        {"scope": "branch", "commit": SHA},
        {"base": "--output=/tmp/x"},
        {"head": "a b"},
    ]
    for params in cases:
        assert client.get("/sessions/sess_1/changes", params=params).status_code == 422, params
    assert rpc.calls == []


def test_scopes_proxies_git_scopes_with_the_same_repo_fallback_paths() -> None:
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {
        "isGit": True,
        "root": "/work/repo",
        "options": [{"id": "all", "source": "pushedCommitsAndOwnEdits", "base": "abc", "head": None}],
        "commits": [],
        "refs": [],
    }
    store = FakeStore(cwd="/work")
    response = _client(store, rpc).get("/sessions/sess_1/changes/scopes")

    assert response.status_code == 200
    result = response.json()["result"]
    assert result["supported"] is True and result["options"][0]["id"] == "all"
    method, params, timeout = rpc.calls[0]
    assert method == "git.scopes"
    assert params == {"sessionId": "sess_1", "root": "/work", "paths": []}
    assert timeout == sessions_changes.SCOPES_TIMEOUT_SECONDS
    assert store.timeline_calls == [
        {"session_id": "sess_1", "limit": sessions_changes.MAX_FILE_CHANGE_ROWS}
    ]


def test_scopes_reports_an_old_connector_as_unsupported() -> None:
    rpc = FakeRpc()
    rpc.error = ConnectorRpcError(
        "connector_error", "unsupported connector method: git.scopes"
    )
    response = _client(FakeStore(), rpc).get("/sessions/sess_1/changes/scopes")

    assert response.status_code == 200
    assert response.json()["result"] == {"supported": False}


def test_scopes_maps_other_failures() -> None:
    rpc = FakeRpc()
    rpc.error = ConnectorRpcError("git_failed", "boom")
    assert _client(FakeStore(), rpc).get("/sessions/sess_1/changes/scopes").status_code == 502
    assert (
        _client(FakeStore(), FakeRpc(online=False))
        .get("/sessions/sess_1/changes/scopes")
        .status_code
        == 409
    )
    assert _client(FakeStore(), FakeRpc()).get("/sessions/nope/changes/scopes").status_code == 404


def test_scopes_rejects_a_malformed_or_oversized_response() -> None:
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = ["not", "a", "dict"]
    assert _client(FakeStore(), rpc).get("/sessions/sess_1/changes/scopes").status_code == 502
    rpc.responses["git.scopes"] = {"options": [], "refs": ["x" * (600 * 1024)]}
    assert _client(FakeStore(), rpc).get("/sessions/sess_1/changes/scopes").status_code == 502


def test_commit_scope_maps_a_bad_revision_to_bad_gateway() -> None:
    rpc = FakeRpc()
    rpc.error = ConnectorRpcError("GitDiffError", "fatal: bad revision")
    response = _client(FakeStore(), rpc).get(
        "/sessions/sess_1/changes", params={"scope": "commit", "commit": SHA}
    )
    assert response.status_code == 502
    assert [call[0] for call in rpc.calls] == ["git.diff"]


def test_scopes_passes_a_non_git_answer_through_as_supported() -> None:
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": False, "root": "/w", "options": [], "commits": [], "refs": []}
    response = _client(FakeStore(), rpc).get("/sessions/sess_1/changes/scopes")
    assert response.status_code == 200
    assert response.json()["result"]["supported"] is True
    assert response.json()["result"]["isGit"] is False

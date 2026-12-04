from __future__ import annotations

import asyncio
import json
from types import SimpleNamespace
from typing import Any

import pytest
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
        "/sessions/sess_1/changes", params={"scope": "worktree"}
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
    assert response.json()["result"] == {
        "supported": False,
        "turnScope": True,
        "turns": [],
        "turnsTruncated": False,
    }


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


# --- M4b part 1: the session's files outside the repository ---------------

_REPO_FILE = "/work/repo/src/a.ts"
_REPO_DIFF = "diff --git a/src/a.ts b/src/a.ts\n--- a/src/a.ts\n+++ b/src/a.ts\n@@ -1 +1 @@\n-x\n+y\n"
#: Inside a cwd that is the parent of the repository (`cwd=/work`), so the
#: connector's cumulative reconstruction can read it.
_WORK_NOTE = "/work/notes/n.md"


def _git_file(path: str, patch: str = _REPO_DIFF) -> dict[str, Any]:
    return {
        "path": path,
        "oldPath": None,
        "status": "modified",
        "added": 1,
        "removed": 1,
        "binary": False,
        "patch": patch,
        "truncated": False,
    }


def _repo_result(
    files: list[dict[str, Any]], outside: list[str] | None, **extra: Any
) -> dict[str, Any]:
    result: dict[str, Any] = {
        "isGit": True,
        "root": "/work/repo",
        "base": "abc",
        "head": None,
        "files": files,
        "fileCount": len(files),
        "truncated": False,
    }
    if outside is not None:
        result["outsidePaths"] = outside
    result.update(extra)
    return result


def _cumulative_for(path: str, *, truncated: bool = False) -> dict[str, Any]:
    return {
        "files": [_git_file(path, _ONE_LINE_DIFF)],
        "fileCount": 1,
        "truncated": truncated,
        "source": "cumulative",
    }


def _methods(rpc: FakeRpc) -> list[str]:
    return [call[0] for call in rpc.calls]


def _page(store: FakeStore, rpc: FakeRpc, **params: Any) -> dict[str, Any]:
    response = _client(store, rpc).get("/sessions/sess_1/changes", params=params)
    assert response.status_code == 200, response.text
    return response.json()["result"]


def test_repo_page_merges_files_that_are_all_outside_the_repository() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_WORK_NOTE])
    rpc.responses["fs.cumulativeDiff"] = _cumulative_for(_WORK_NOTE)
    store = FakeStore(cwd="/work")
    store.items = [_edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert rpc.calls[0][1]["classifyPaths"] == [_WORK_NOTE]
    assert _methods(rpc) == ["git.diff", "fs.cumulativeDiff"]
    assert [entry["path"] for entry in rpc.calls[1][1]["files"]] == [_WORK_NOTE]
    assert rpc.calls[1][1]["root"] == "/work"
    # Still the repository page: the scope menu keys on a git payload with
    # no payload-level source.
    assert result["isGit"] is True
    assert result["root"] == "/work/repo"
    assert "source" not in result
    assert "outsidePaths" not in result
    assert "outsideIncomplete" not in result
    assert result["fileCount"] == 1
    assert result["truncated"] is False
    [note] = result["files"]
    assert note["path"] == _WORK_NOTE
    assert note["outsideRepo"] is True
    assert note["source"] == "cumulative"
    assert note["patch"] == _ONE_LINE_DIFF


def test_repo_page_keeps_git_files_first_and_marks_only_the_outside_ones() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE])
    store = FakeStore()
    store.items = [
        _edit_item(_REPO_FILE, "x\n", "y\n", _REPO_DIFF),
        _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    assert rpc.calls[0][1]["classifyPaths"] == [_REPO_FILE, _NOTE]
    assert [file["path"] for file in result["files"]] == ["src/a.ts", _NOTE]
    assert "outsideRepo" not in result["files"][0]
    assert "source" not in result["files"][0]
    assert result["files"][1]["outsideRepo"] is True
    assert result["files"][1]["source"] == "turn"
    assert result["fileCount"] == 2


def test_outside_files_fall_back_to_per_edit_patches_when_reconstruction_fails() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_WORK_NOTE])
    rpc.cumulative_error = RuntimeError("unsupported connector method")
    store = FakeStore(cwd="/work")
    store.items = [
        _edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(_WORK_NOTE, "b\n", "c\n", "--- a/n.md\n+++ b/n.md\n@@ -1 +1 @@\n-b\n+c\n"),
    ]

    result = _page(store, rpc)

    assert _methods(rpc) == ["git.diff", "fs.cumulativeDiff"]
    note = result["files"][1]
    assert note["path"] == _WORK_NOTE
    assert note["source"] == "turn"
    assert note["outsideRepo"] is True
    assert (note["added"], note["removed"]) == (2, 2)
    assert note["patch"].count("diff --git ") == 2
    assert "outsideIncomplete" not in result


# M1: one file never shows twice.


def test_an_outside_path_git_already_lists_is_not_shown_twice() -> None:
    lib = "/work/repo/lib/x.txt"
    rpc = FakeRpc()
    # An older connector judged a tracked directory with a later `git init`
    # as nested and echoed its file although git lists it.
    rpc.response = _repo_result([_git_file("lib/x.txt")], [lib])
    store = FakeStore()
    store.items = [_edit_item(lib, "x\n", "y\n", _REPO_DIFF)]

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["lib/x.txt"]
    assert result["fileCount"] == 1
    assert _methods(rpc) == ["git.diff"]
    assert "outsideIncomplete" not in result


def test_relative_and_dotted_spellings_of_a_git_file_are_not_shown_twice() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result(
        [_git_file("lib/x.txt")], ["/work/repo/lib/x.txt"]
    )
    store = FakeStore(cwd="/work/repo/src")
    store.items = [_edit_item("../lib/./x.txt", "x\n", "y\n", _REPO_DIFF)]

    result = _page(store, rpc)

    assert rpc.calls[0][1]["classifyPaths"] == ["/work/repo/lib/x.txt"]
    assert [file["path"] for file in result["files"]] == ["lib/x.txt"]


# M2: no wasted reconstruction, and the page stays inside the client budget.


def test_outside_files_not_under_the_cwd_never_call_the_reconstruction() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE, "~/memo.md"])
    store = FakeStore()
    store.items = [
        _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item("~/memo.md", "a\n", "b\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    assert _methods(rpc) == ["git.diff"]
    assert [file["path"] for file in result["files"]] == ["src/a.ts", _NOTE, "~/memo.md"]
    assert {file.get("source") for file in result["files"][1:]} == {"turn"}


def test_only_chains_under_the_cwd_are_sent_for_reconstruction() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_WORK_NOTE, _NOTE])
    rpc.responses["fs.cumulativeDiff"] = _cumulative_for(_WORK_NOTE)
    store = FakeStore(cwd="/work")
    store.items = [
        _edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    assert [entry["path"] for entry in rpc.calls[1][1]["files"]] == [_WORK_NOTE]
    sources = {file["path"]: file["source"] for file in result["files"]}
    assert sources == {_WORK_NOTE: "cumulative", _NOTE: "turn"}


def test_a_reconstruction_answer_for_an_unrequested_path_is_ignored() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_WORK_NOTE])
    rpc.responses["fs.cumulativeDiff"] = {
        "files": [_git_file(_WORK_NOTE, _ONE_LINE_DIFF), _git_file("/etc/shadow", "x")],
        "fileCount": 2,
        "truncated": False,
    }
    store = FakeStore(cwd="/work")
    store.items = [_edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == [_WORK_NOTE]


def test_reconstruction_timeout_is_what_is_left_of_the_request_budget(monkeypatch) -> None:
    monkeypatch.setattr(sessions_changes, "CHANGES_REQUEST_BUDGET_SECONDS", 8.0)
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_WORK_NOTE])
    rpc.responses["fs.cumulativeDiff"] = _cumulative_for(_WORK_NOTE)
    store = FakeStore(cwd="/work")
    store.items = [_edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    _page(store, rpc)

    method, _, timeout = rpc.calls[1]
    assert method == "fs.cumulativeDiff"
    assert sessions_changes.MIN_CUMULATIVE_SECONDS <= timeout <= 8.0
    assert sessions_changes.CHANGES_REQUEST_BUDGET_SECONDS < 30.0  # iOS request timeout


def test_a_spent_request_budget_skips_reconstruction_and_concatenates(monkeypatch) -> None:
    clock = iter([100.0, 124.5, 124.6, 124.7])
    monkeypatch.setattr(sessions_changes, "_monotonic", lambda: next(clock, 125.0))
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_WORK_NOTE])
    rpc.responses["fs.cumulativeDiff"] = _cumulative_for(_WORK_NOTE)
    store = FakeStore(cwd="/work")
    store.items = [_edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert _methods(rpc) == ["git.diff"]
    assert result["files"][1]["source"] == "turn"
    assert result["truncated"] is False


def test_the_non_git_reconstruction_also_honours_the_request_budget(monkeypatch) -> None:
    clock = iter([100.0, 124.5])
    monkeypatch.setattr(sessions_changes, "_monotonic", lambda: next(clock, 125.0))
    rpc = FakeRpc()
    rpc.response = {"isGit": False, "root": "/home/ubuntu", "files": [], "fileCount": 0, "truncated": False}
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert _methods(rpc) == ["git.diff"]
    assert result["source"] == "turn"


# M3 / L4 / L11: what `truncated` and `outsideIncomplete` mean.


def test_outside_files_respect_the_shared_file_ceiling(monkeypatch) -> None:
    monkeypatch.setattr(sessions_changes, "MAX_CHANGES_FILES", 2)
    other = "/home/ubuntu/other.md"
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE, other])
    store = FakeStore()
    store.items = [
        _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(other, "a\n", "b\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    # The file edited last is the one kept.
    assert [file["path"] for file in result["files"]] == ["src/a.ts", other]
    assert result["fileCount"] == 2
    # The git page itself is complete: no "too many changes" footer.
    assert result["truncated"] is False
    assert result["outsideIncomplete"] is True


def test_a_short_patch_budget_keeps_the_most_recently_edited_outside_file(
    monkeypatch,
) -> None:
    old = "/home/ubuntu/old.md"
    new = "/home/ubuntu/new.md"
    body = "--- a/x.md\n+++ b/x.md\n@@ -1 +1 @@\n-a\n+" + "b" * 600 + "\n"
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [old, new])
    store = FakeStore()
    store.items = [
        _edit_item(old, "a\n", "b\n", body),
        _edit_item(new, "a\n", "b\n", body),
    ]
    # Room for exactly one of the two (the per-edit fallback adds a short
    # `diff --git` header to each patch).
    monkeypatch.setattr(
        sessions_changes, "MAX_CHANGES_BYTES", len(_REPO_DIFF) + len(body) + 200
    )

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["src/a.ts", new]
    assert result["outsideIncomplete"] is True


def test_a_short_budget_ranks_by_latest_edit_and_keeps_the_display_order(
    monkeypatch,
) -> None:
    monkeypatch.setattr(sessions_changes, "MAX_CHANGES_FILES", 3)
    x, y, z = (f"/home/ubuntu/{name}.md" for name in "xyz")
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [x, y, z])
    store = FakeStore()
    store.items = [
        _edit_item(x, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(y, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(z, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(x, "b\n", "c\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    # `y` was edited longest ago and goes; `x` (edited again last) and `z`
    # stay, shown in the page's usual order.
    assert [file["path"] for file in result["files"]] == ["src/a.ts", x, z]
    assert result["outsideIncomplete"] is True


def test_the_response_cap_also_drops_the_oldest_outside_file_first(
    monkeypatch,
) -> None:
    old = "/home/ubuntu/old.md"
    new = "/home/ubuntu/new.md"
    store = FakeStore()
    store.items = [
        _edit_item(old, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(new, "a\n", "b\n", _ONE_LINE_DIFF),
    ]
    probe = FakeRpc()
    probe.response = _repo_result([_git_file("src/a.ts")], [old, new])
    full = _page(store, probe)
    assert [file["path"] for file in full["files"]] == ["src/a.ts", old, new]
    # The cap holds the repository page (measured with both flags, as the
    # merge does) plus one outside entry, not two.
    base = sessions_changes._encoded_size(
        {
            **_repo_result([_git_file("src/a.ts")], None),
            "outsideIncomplete": True,
            "outsideWindowed": True,
        }
    ) + 8
    entry = sessions_changes._encoded_size(full["files"][2]) + 1
    monkeypatch.setattr(
        sessions_changes, "MAX_CHANGES_RESPONSE_BYTES", base + entry + entry // 2
    )
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [old, new])

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["src/a.ts", new]
    assert result["outsideIncomplete"] is True


def test_outside_files_share_the_raw_patch_budget(monkeypatch) -> None:
    monkeypatch.setattr(sessions_changes, "MAX_CHANGES_BYTES", len(_REPO_DIFF) + 10)
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE])
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["src/a.ts"]
    assert result["truncated"] is False
    assert result["outsideIncomplete"] is True


def test_a_truncated_git_page_takes_no_outside_files_and_flags_them() -> None:
    rpc = FakeRpc()
    rpc.response = {**_repo_result([_git_file("src/a.ts")], [_NOTE]), "truncated": True}
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert result["truncated"] is True
    assert result["outsideIncomplete"] is True
    assert [file["path"] for file in result["files"]] == ["src/a.ts"]
    assert _methods(rpc) == ["git.diff"]


def test_a_row_truncated_window_skips_reconstruction_and_flags_only_the_outside_part() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_WORK_NOTE])
    store = FakeStore(cwd="/work")
    store.timeline_has_more = True
    store.items = [_edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert _methods(rpc) == ["git.diff"]
    assert result["files"][1]["source"] == "turn"
    assert result["truncated"] is False
    # Every file the server knows of is on the page; only rows older than
    # the window are unknown, which is its own, weaker flag.
    assert result["outsideWindowed"] is True
    assert "outsideIncomplete" not in result


def test_a_row_truncated_window_with_no_outside_file_flags_only_the_window() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [])
    store = FakeStore()
    store.timeline_has_more = True
    store.items = [_edit_item(_REPO_FILE, "x\n", "y\n", _REPO_DIFF)]

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["src/a.ts"]
    assert result["truncated"] is False
    assert result["outsideWindowed"] is True
    assert "outsideIncomplete" not in result


def test_a_cut_window_and_a_dropped_file_set_both_flags(monkeypatch) -> None:
    monkeypatch.setattr(sessions_changes, "MAX_CHANGES_FILES", 1)
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE])
    store = FakeStore()
    store.timeline_has_more = True
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["src/a.ts"]
    assert result["outsideIncomplete"] is True
    assert result["outsideWindowed"] is True


def test_a_complete_window_with_no_outside_file_is_unflagged() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [])
    store = FakeStore()
    store.items = [_edit_item(_REPO_FILE, "x\n", "y\n", _REPO_DIFF)]

    result = _page(store, rpc)

    assert result == _repo_result([_git_file("src/a.ts")], None)


def test_the_candidate_ceiling_flags_the_outside_part(monkeypatch) -> None:
    monkeypatch.setattr(sessions_changes, "MAX_TURN_FILES", 2)
    rpc = FakeRpc()
    rpc.response = _repo_result([], ["/work/repo/b", "/work/repo/c"])
    store = FakeStore()
    store.items = [
        _edit_item(f"/work/repo/{name}", "a\n", "b\n", _ONE_LINE_DIFF) for name in "abc"
    ]

    result = _page(store, rpc)

    # The newest edits are kept; the file edited longest ago is dropped.
    assert rpc.calls[0][1]["classifyPaths"] == ["/work/repo/b", "/work/repo/c"]
    assert [file["path"] for file in result["files"]] == ["/work/repo/b", "/work/repo/c"]
    assert result["outsideIncomplete"] is True
    assert result["truncated"] is False


def test_candidates_are_ordered_by_each_files_latest_edit(monkeypatch) -> None:
    monkeypatch.setattr(sessions_changes, "MAX_TURN_FILES", 3)
    rpc = FakeRpc()
    store = FakeStore()
    names = ["a", "b", "c", "a", "d"]
    store.items = [
        _edit_item(f"/work/repo/{name}", "a\n", "b\n", _ONE_LINE_DIFF) for name in names
    ]
    multi = _edit_item("/work/repo/e", "a\n", "b\n", _ONE_LINE_DIFF)
    multi.content["changes"].append(
        {"path": "/work/repo/f", "action": "update", "toolName": "Edit", "diff": ""}
    )
    store.items.append(multi)

    _page(store, rpc)

    # Newest first under the bound (f, e, d), then back to timeline order;
    # one row's own files keep their order.
    assert rpc.calls[0][1]["classifyPaths"] == ["/work/repo/d", "/work/repo/e", "/work/repo/f"]


def test_a_connector_that_stopped_classifying_early_flags_the_outside_part() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_NOTE], classifyIncomplete=True)
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == [_NOTE]
    assert result["outsideIncomplete"] is True
    assert "classifyIncomplete" not in result


def test_a_truncated_reconstruction_filled_by_the_fallback_is_not_incomplete() -> None:
    rpc = FakeRpc()
    second = "/work/notes/m.md"
    rpc.response = _repo_result([], [_WORK_NOTE, second])
    # The reconstruction hit its own deadline after one file.
    rpc.responses["fs.cumulativeDiff"] = _cumulative_for(_WORK_NOTE, truncated=True)
    store = FakeStore(cwd="/work")
    store.items = [
        _edit_item(_WORK_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(second, "a\n", "b\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    sources = {file["path"]: file["source"] for file in result["files"]}
    assert sources == {_WORK_NOTE: "cumulative", second: "turn"}
    assert result["truncated"] is False
    assert "outsideIncomplete" not in result


# L1 / L3 / L9: the shared budgets.


def test_outside_files_never_push_a_fitting_page_over_the_response_cap(
    monkeypatch,
) -> None:
    alone = sessions_changes._encoded_size(_repo_result([_git_file("src/a.ts")], None))
    # Every cap from "the git page alone fits exactly" up past the old
    # 16-byte margin and the flag's own size: never a 502, never extras
    # that do not fit, and a dropped file is flagged whenever the flag fits.
    seen_both = False
    for slack in range(400):
        monkeypatch.setattr(sessions_changes, "MAX_CHANGES_RESPONSE_BYTES", alone + slack)
        rpc = FakeRpc()
        rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE])
        store = FakeStore()
        store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

        result = _page(store, rpc)

        assert result["truncated"] is False
        assert sessions_changes._encoded_size(result) <= alone + slack
        if len(result["files"]) == 1:
            flag_fits = alone + len(',"outsideIncomplete":true') <= alone + slack
            assert result.get("outsideIncomplete") is (True if flag_fits else None)
        else:
            seen_both = True
    assert seen_both


def test_a_large_outside_file_that_does_not_fit_leaves_room_for_a_small_one(
    monkeypatch,
) -> None:
    big = "/home/ubuntu/big.md"
    small = "/home/ubuntu/small.md"
    big_diff = "--- a/big.md\n+++ b/big.md\n@@ -1 +1 @@\n-a\n+" + "b" * 500 + "\n"
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [big, small])
    store = FakeStore()
    store.items = [
        _edit_item(big, "a\n", "b\n", big_diff),
        _edit_item(small, "a\n", "b\n", _ONE_LINE_DIFF),
    ]
    monkeypatch.setattr(
        sessions_changes, "MAX_CHANGES_BYTES", len(_REPO_DIFF) + 200
    )

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["src/a.ts", small]
    assert result["outsideIncomplete"] is True


def test_the_raw_patch_budget_counts_utf8_bytes(monkeypatch) -> None:
    cjk = "--- a/n.md\n+++ b/n.md\n@@ -1 +1 @@\n-a\n+" + "汉" * 100 + "\n"
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_NOTE])
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", cjk)]
    header = f"diff --git a/{_NOTE} b/{_NOTE}\n"
    chars = len(header) + len(cjk)
    # Fits in characters, not in bytes (3 bytes per CJK character).
    monkeypatch.setattr(sessions_changes, "MAX_CHANGES_BYTES", chars + 50)

    result = _page(store, rpc)

    assert result["files"] == []
    assert result["outsideIncomplete"] is True


# L2: the classification reply never reaches a client.


def test_the_classification_reply_never_reaches_the_client_on_any_branch() -> None:
    reply = {
        "outsidePaths": [_NOTE],
        "outsideAliases": {"~/note.md": _NOTE},
        "outsideIgnored": [_NOTE],
        "classifyIncomplete": True,
    }
    cases = [
        # Non-git, no turn files to render: the connector's answer as is.
        ({"isGit": False, "root": "/home/ubuntu", "files": [], "fileCount": 0, "truncated": False}, {}, []),
        # Commit views.
        (_repo_result([], None), {"base": "b" * 40, "head": "c" * 40}, [_edit_item(_NOTE, "a", "b", _ONE_LINE_DIFF)]),
        (_repo_result([], None), {"scope": "commit", "commit": "a" * 40}, []),
        # A repository page without candidates.
        (_repo_result([], None), {}, []),
    ]
    for response, params, items in cases:
        rpc = FakeRpc()
        rpc.response = {**response, **reply}
        store = FakeStore(cwd="/home/ubuntu")
        store.items = items
        result = _page(store, rpc, **params)
        for key in ("outsidePaths", "outsideAliases", "outsideIgnored", "classifyIncomplete"):
            assert key not in result, (params, key)


# L5: one file spelled two ways.


def test_aliased_spellings_of_one_outside_file_are_one_entry() -> None:
    home_note = "/work/n.md"
    rpc = FakeRpc()
    rpc.response = _repo_result(
        [], ["~/n.md"], outsideAliases={home_note: "~/n.md", "/etc/x": "~/n.md"}
    )
    rpc.responses["fs.cumulativeDiff"] = _cumulative_for(home_note)
    store = FakeStore(cwd="/work")
    store.items = [
        _edit_item("~/n.md", "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(home_note, "b\n", "c\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    # Shown under the spelling inside the cwd, so the whole chain replays.
    [chain] = rpc.calls[1][1]["files"]
    assert chain["path"] == home_note
    assert [step["old"] for step in chain["steps"]] == ["a\n", "b\n"]
    assert [file["path"] for file in result["files"]] == [home_note]
    assert result["files"][0]["source"] == "cumulative"


# L6 / L10: what is sent to the connector.


def test_candidate_and_change_paths_stay_below_an_old_connectors_frame() -> None:
    rpc = FakeRpc()
    store = FakeStore()
    long_dir = "/work/repo/" + "d" * 3000
    store.items = [
        _edit_item(f"{long_dir}/{index}.md", "a", "b", _ONE_LINE_DIFF) for index in range(500)
    ]
    store.items.append(_edit_item("/work/repo/" + "x" * 5000, "a", "b", _ONE_LINE_DIFF))

    result = _page(store, rpc)

    params = rpc.calls[0][1]
    encoded = sessions_changes._encoded_size(params)
    assert encoded < 1024 * 1024
    assert sessions_changes._encoded_size(params["classifyPaths"]) <= sessions_changes.MAX_PATH_LIST_BYTES
    assert all(len(path) <= sessions_changes.MAX_PATH_CHARS for path in params["classifyPaths"])
    assert all(len(path) <= sessions_changes.MAX_PATH_CHARS for path in params["paths"])
    assert len(params["classifyPaths"]) < 500
    assert result["files"] == []


def test_git_internals_are_never_candidates() -> None:
    rpc = FakeRpc()
    store = FakeStore()
    store.items = [
        _edit_item("/work/repo/.git/config", "a", "b", _ONE_LINE_DIFF),
        _edit_item(".git/hooks/pre-commit", "a", "b", _ONE_LINE_DIFF),
        _edit_item(_NOTE, "a", "b", _ONE_LINE_DIFF),
    ]

    _page(store, rpc)

    assert rpc.calls[0][1]["classifyPaths"] == [_NOTE]


# L7: the single-file row shape.


def _path_only_item(path: str, patch: str) -> SimpleNamespace:
    return SimpleNamespace(
        content={"kind": "file_change", "path": path, "action": "update", "patch": patch}
    )


def test_a_path_only_file_change_row_is_merged_like_any_other() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_NOTE])
    store = FakeStore()
    store.items = [_path_only_item(_NOTE, _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert rpc.calls[0][1]["classifyPaths"] == [_NOTE]
    [note] = result["files"]
    assert note["path"] == _NOTE
    assert (note["added"], note["removed"]) == (1, 1)


def test_a_path_only_row_renders_on_the_non_git_page_and_changes_win() -> None:
    rpc = FakeRpc()
    rpc.response = {"isGit": False, "root": "/home/ubuntu", "files": [], "fileCount": 0, "truncated": False}
    store = FakeStore(cwd="/home/ubuntu")
    both = _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)
    both.content["path"] = "/home/ubuntu/ignored-when-changes-exist.md"
    store.items = [_path_only_item("/home/ubuntu/p.md", _ONE_LINE_DIFF), both]

    result = _page(store, rpc)

    assert [file["path"] for file in result["files"]] == ["/home/ubuntu/p.md", _NOTE]


# L8: the merge can never break a page that worked without it.


def test_a_failing_merge_keeps_the_repository_page(monkeypatch) -> None:
    def boom(*args: Any, **kwargs: Any) -> Any:
        raise RuntimeError("bug")

    monkeypatch.setattr(sessions_changes, "_turn_changes", boom)
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE])
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert result == _repo_result([_git_file("src/a.ts")], None)


# Unchanged behavior.


def test_own_edits_scope_also_merges_outside_files() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_NOTE])
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc, base="HEAD")

    assert rpc.calls[0][1]["classifyPaths"] == [_NOTE]
    assert [file["path"] for file in result["files"]] == [_NOTE]


def test_pushed_commits_and_commit_scope_never_merge_outside_files() -> None:
    sha = "a" * 40
    for params in (
        {"base": "b" * 40, "head": "c" * 40},
        {"scope": "commit", "commit": sha},
    ):
        rpc = FakeRpc()
        # Even a connector that answers with outsidePaths is ignored here.
        rpc.response = _repo_result([_git_file("src/a.ts")], [_NOTE])
        store = FakeStore()
        store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

        result = _page(store, rpc, **params)

        assert "classifyPaths" not in rpc.calls[0][1]
        assert _methods(rpc) == ["git.diff"]
        assert [file["path"] for file in result["files"]] == ["src/a.ts"]
        assert "outsidePaths" not in result
        assert "outsideIncomplete" not in result


def test_an_old_connector_without_outside_paths_keeps_the_repository_page() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], None)
    store = FakeStore()
    store.timeline_has_more = True
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert rpc.calls[0][1]["classifyPaths"] == [_NOTE]
    assert _methods(rpc) == ["git.diff"]
    assert result == _repo_result([_git_file("src/a.ts")], None)


def test_outside_paths_the_server_never_sent_are_ignored() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([], ["/etc/passwd"], outsideAliases={"/etc/shadow": "/etc/passwd"})
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert _methods(rpc) == ["git.diff"]
    assert result["files"] == []
    assert "outsidePaths" not in result
    assert "outsideIncomplete" not in result


def test_failed_and_live_rows_are_not_classification_candidates() -> None:
    rpc = FakeRpc()
    store = FakeStore()
    failed = _edit_item("/home/ubuntu/failed.md", "a", "b", _ONE_LINE_DIFF)
    failed.content["isError"] = True
    live = _edit_item("/home/ubuntu/live.md", "a", "b", _ONE_LINE_DIFF)
    live.status = "running"
    store.items = [failed, live]

    _client(store, rpc).get("/sessions/sess_1/changes")

    assert "classifyPaths" not in rpc.calls[0][1]


def test_outside_repo_flag_off_keeps_the_repository_page(monkeypatch) -> None:
    monkeypatch.setenv(sessions_changes.OUTSIDE_REPO_FLAG_ENV, "0")
    rpc = FakeRpc()
    rpc.response = _repo_result([], [_NOTE])
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert "classifyPaths" not in rpc.calls[0][1]
    assert _methods(rpc) == ["git.diff"]
    assert result["files"] == []
    assert "outsidePaths" not in result



# N5: files the repository's `.gitignore` hides.


def test_ignored_files_in_the_repository_are_marked_apart_from_outside_ones() -> None:
    env = "/work/repo/.env"
    rpc = FakeRpc()
    rpc.response = _repo_result(
        [_git_file("src/a.ts")],
        [env, _NOTE],
        outsideIgnored=[env, "/etc/passwd"],
    )
    store = FakeStore()
    store.items = [
        _edit_item(env, "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    by_path = {file["path"]: file for file in result["files"]}
    # Still not from the repository's diff (compatible `outsideRepo`), but
    # in its tree: `ignored` tells the two apart. Not hidden: the session
    # edited it and the chat already showed the edit.
    assert by_path[env]["outsideRepo"] is True
    assert by_path[env]["ignored"] is True
    assert by_path[_NOTE]["outsideRepo"] is True
    assert "ignored" not in by_path[_NOTE]
    assert "ignored" not in by_path["src/a.ts"]
    assert "outsideIgnored" not in result


def test_ignored_marks_follow_the_spelling_an_alias_group_is_shown_under() -> None:
    shown = "/work/repo/build/out.txt"
    rpc = FakeRpc()
    rpc.response = _repo_result(
        [], ["~/link/out.txt"], outsideAliases={shown: "~/link/out.txt"}, outsideIgnored=["~/link/out.txt"]
    )
    store = FakeStore(cwd="/work/repo")
    store.items = [
        _edit_item("~/link/out.txt", "a\n", "b\n", _ONE_LINE_DIFF),
        _edit_item(shown, "b\n", "c\n", _ONE_LINE_DIFF),
    ]

    result = _page(store, rpc)

    [entry] = result["files"]
    assert entry["path"] == shown
    assert entry["ignored"] is True


# N8: classification inside the request budget.


def test_classification_gets_what_is_left_of_the_request_budget(monkeypatch) -> None:
    clock = iter([100.0, 110.0])
    monkeypatch.setattr(sessions_changes, "_monotonic", lambda: next(clock, 111.0))
    rpc = FakeRpc()
    rpc.response = _repo_result([], [])
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    _page(store, rpc)

    method, params, timeout = rpc.calls[0]
    assert method == "git.diff"
    expected = sessions_changes.CHANGES_REQUEST_BUDGET_SECONDS - 10.0
    assert params["classifyBudgetSeconds"] == expected - sessions_changes.CLASSIFY_RESERVE_SECONDS
    # The diff's own timeout is unchanged (the page needs it).
    assert timeout == sessions_changes.CHANGES_TIMEOUT_SECONDS


def test_a_spent_budget_sends_zero_and_never_a_negative_budget(monkeypatch) -> None:
    clock = iter([100.0, 200.0])
    monkeypatch.setattr(sessions_changes, "_monotonic", lambda: next(clock, 201.0))
    rpc = FakeRpc()
    rpc.response = _repo_result([], [], classifyIncomplete=True)
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    result = _page(store, rpc)

    assert rpc.calls[0][1]["classifyBudgetSeconds"] == 0.0
    assert result["outsideIncomplete"] is True


# N3: with the merge switched off, the page is what it was before M4b.


def test_flag_off_sends_no_classification_keys(monkeypatch) -> None:
    monkeypatch.setenv(sessions_changes.OUTSIDE_REPO_FLAG_ENV, "off")
    rpc = FakeRpc()
    store = FakeStore()
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    _page(store, rpc)

    params = rpc.calls[0][1]
    assert "classifyPaths" not in params
    assert "classifyBudgetSeconds" not in params


def test_flag_off_does_not_read_path_only_rows_on_the_non_git_page(monkeypatch) -> None:
    rpc = FakeRpc()
    rpc.response = {"isGit": False, "root": "/home/ubuntu", "files": [], "fileCount": 0, "truncated": False}
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [
        _path_only_item("/home/ubuntu/p.md", _ONE_LINE_DIFF),
        _edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF),
    ]

    monkeypatch.setenv(sessions_changes.OUTSIDE_REPO_FLAG_ENV, "0")
    off = _page(store, rpc)
    off_chains = [entry["path"] for entry in rpc.calls[1][1]["files"]]
    monkeypatch.setenv(sessions_changes.OUTSIDE_REPO_FLAG_ENV, "1")
    rpc.calls.clear()
    on = _page(store, rpc)
    on_chains = [entry["path"] for entry in rpc.calls[1][1]["files"]]

    # Before M4b a row with only `content.path` was skipped on this page.
    assert [file["path"] for file in off["files"]] == [_NOTE]
    assert off_chains == [_NOTE]
    assert [file["path"] for file in on["files"]] == ["/home/ubuntu/p.md", _NOTE]
    assert on_chains == [_NOTE]


def test_flag_off_keeps_the_non_git_reconstructions_own_timeout(monkeypatch) -> None:
    monkeypatch.setenv(sessions_changes.OUTSIDE_REPO_FLAG_ENV, "0")
    # A clock that says the request budget is long gone.
    clock = iter([100.0])
    monkeypatch.setattr(sessions_changes, "_monotonic", lambda: next(clock, 1000.0))
    rpc = FakeRpc()
    rpc.response = {"isGit": False, "root": "/home/ubuntu", "files": [], "fileCount": 0, "truncated": False}
    store = FakeStore(cwd="/home/ubuntu")
    store.items = [_edit_item(_NOTE, "a\n", "b\n", _ONE_LINE_DIFF)]

    _page(store, rpc)

    method, _, timeout = rpc.calls[1]
    assert method == "fs.cumulativeDiff"
    assert timeout == sessions_changes.CUMULATIVE_TIMEOUT_SECONDS


def test_flag_off_keeps_the_change_paths_unbounded_per_entry(monkeypatch) -> None:
    long_path = "/work/repo/" + "x" * 5000
    rpc = FakeRpc()
    store = FakeStore()
    store.items = [_edit_item(long_path, "a", "b", _ONE_LINE_DIFF)]

    monkeypatch.setenv(sessions_changes.OUTSIDE_REPO_FLAG_ENV, "0")
    _page(store, rpc)
    assert rpc.calls[0][1]["paths"] == [long_path]

    monkeypatch.setenv(sessions_changes.OUTSIDE_REPO_FLAG_ENV, "1")
    rpc.calls.clear()
    _page(store, rpc)
    assert rpc.calls[0][1]["paths"] == []


# --- M4b part 2: scope=turn -------------------------------------------------


def _turn_row(
    turn_id: str | None,
    path: str,
    diff: str = _ONE_LINE_DIFF,
    *,
    status: str = "completed",
    created: str = "2026-12-04T08:00:00Z",
    **content: Any,
) -> SimpleNamespace:
    return SimpleNamespace(
        content={
            "kind": "file_change",
            "toolName": "Edit",
            "changes": [
                {"path": path, "action": "update", "toolName": "Edit", "diff": diff}
            ],
            **content,
        },
        source=SimpleNamespace(turnId=turn_id),
        status=status,
        createdAt=created,
        updatedAt=created,
    )


def _turn_page(store: FakeStore, rpc: FakeRpc, **params: Any) -> dict[str, Any]:
    return _page(store, rpc, scope="turn", **params)


_TURN_A_DIFF = "--- a/a.ts\n+++ b/a.ts\n@@ -1 +1 @@\n-a1\n+a2\n"
_TURN_B_DIFF = "--- a/a.ts\n+++ b/a.ts\n@@ -1 +1 @@\n-a2\n+a3\n"


def test_turn_scope_shows_only_that_turns_edits_without_the_connector() -> None:
    rpc = FakeRpc()
    store = FakeStore(cwd="/work")
    store.items = [
        _turn_row("t1", "/work/repo/src/a.ts", _TURN_A_DIFF),
        _turn_row("t2", "/work/repo/src/a.ts", _TURN_B_DIFF),
        _turn_row("t2", "/home/u/.claude/memory/n.md"),
        _turn_row(None, "/work/repo/old.ts"),
    ]

    newest = _turn_page(store, rpc)
    older = _turn_page(store, rpc, turn="t1")

    assert rpc.calls == []
    assert newest["turn"] == "t2" and newest["scope"] == "turn"
    # No payload-level source: the sheet keeps its scope menu.
    assert "source" not in newest
    assert newest["isGit"] is True and newest["truncated"] is False
    assert [f["path"] for f in newest["files"]] == [
        "repo/src/a.ts",
        "/home/u/.claude/memory/n.md",
    ]
    assert {f["source"] for f in newest["files"]} == {"turn"}
    assert "+a3" in newest["files"][0]["patch"]
    assert "+a2" not in newest["files"][0]["patch"]
    assert all("outsideRepo" not in f for f in newest["files"])
    assert [f["path"] for f in older["files"]] == ["repo/src/a.ts"]
    assert "+a2" in older["files"][0]["patch"] and "+a3" not in older["files"][0]["patch"]
    assert newest["fileCount"] == 2 and older["fileCount"] == 1


def test_turn_scope_skips_failed_live_and_synthetic_rows() -> None:
    store = FakeStore(cwd="/work")
    store.items = [
        _turn_row("t1", "/work/ok.md"),
        _turn_row("t1", "/work/failed.md", isError=True),
        _turn_row("t1", "/work/live.md", status="running"),
        _turn_row("t1", "/work/lost.md", synthetic=True),
    ]
    page = _turn_page(store, FakeRpc(), turn="t1")
    assert [f["path"] for f in page["files"]] == ["ok.md"]


def test_turn_scope_reads_path_only_rows_even_with_the_outside_flag_off(
    monkeypatch,
) -> None:
    monkeypatch.setenv("AGENT_SERVER_CHANGES_OUTSIDE_REPO", "0")
    store = FakeStore(cwd="/work")
    store.items = [
        SimpleNamespace(
            content={"kind": "file_change", "path": "/work/p.md", "patch": _ONE_LINE_DIFF},
            source={"turnId": "t1"},
            status="completed",
        )
    ]
    page = _turn_page(store, FakeRpc())
    assert [f["path"] for f in page["files"]] == ["p.md"]
    assert (page["files"][0]["added"], page["files"][0]["removed"]) == (1, 1)


def test_turn_scope_without_any_turn_is_an_empty_page() -> None:
    store = FakeStore(cwd="/work")
    store.items = [_turn_row(None, "/work/a.md")]
    page = _turn_page(store, FakeRpc())
    assert page["turn"] is None
    assert page["files"] == [] and page["fileCount"] == 0
    assert page["isGit"] is True and page["truncated"] is False


def test_an_unknown_turn_is_not_found() -> None:
    store = FakeStore(cwd="/work")
    store.items = [_turn_row("t1", "/work/a.md")]
    response = _client(store, FakeRpc()).get(
        "/sessions/sess_1/changes", params={"scope": "turn", "turn": "gone"}
    )
    assert response.status_code == 404
    assert response.json()["detail"] == "turn not found"


def test_turn_scope_validation() -> None:
    rpc = FakeRpc()
    client = _client(FakeStore(), rpc)
    cases = [
        {"scope": "turn", "base": "HEAD"},
        {"scope": "turn", "head": "HEAD"},
        {"scope": "turn", "commit": SHA},
        {"scope": "branch", "turn": "t1"},
        {"scope": "commit", "commit": SHA, "turn": "t1"},
        {"turn": "t1"},
        {"scope": "turn", "turn": "x" * (sessions_changes.MAX_TURN_ID_CHARS + 1)},
    ]
    for params in cases:
        assert client.get("/sessions/sess_1/changes", params=params).status_code == 422, params
    assert rpc.calls == []


def test_turn_scope_marks_a_turn_the_window_starts_inside_as_truncated() -> None:
    store = FakeStore(cwd="/work")
    store.items = [_turn_row("t1", "/work/a.md"), _turn_row("t2", "/work/b.md")]
    store.timeline_has_more = True

    first = _turn_page(store, FakeRpc(), turn="t1")
    second = _turn_page(store, FakeRpc(), turn="t2")

    assert first["truncated"] is True
    assert second["truncated"] is False


@pytest.mark.parametrize("child_status", ["completed", "running"])
def test_a_background_child_row_on_an_older_turn_does_not_make_it_this_turn(
    child_status: str,
) -> None:
    # A background agent dispatched in t1 writes after t2's last edit; its
    # child rows are recorded on t1 (the dispatching turn). The pill shows t2
    # (it scans main rows only), so the server's newest turn must be t2 too.
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": True, "options": [], "commits": [], "refs": []}
    store = FakeStore(cwd="/w")
    store.items = [
        _turn_row("t1", "/w/a.md"),
        _turn_row("t2", "/w/b.md"),
        _turn_row("t2", "/w/c.md"),
        _turn_row("t1", "/w/bg.md", status=child_status, parentItemId="card_1"),
    ]

    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    page = _turn_page(store, FakeRpc())

    assert [turn["id"] for turn in result["turns"]] == ["t2", "t1"]
    assert page["turn"] == "t2"
    assert [f["path"] for f in page["files"]] == ["b.md", "c.md"]
    # The child row still belongs to t1's own page once it has settled.
    older = _turn_page(store, FakeRpc(), turn="t1")
    expected = ["a.md", "bg.md"] if child_status == "completed" else ["a.md"]
    assert [f["path"] for f in older["files"]] == expected


def test_a_turn_with_only_child_rows_in_the_window_sorts_after_main_turns() -> None:
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": True, "options": [], "commits": [], "refs": []}
    store = FakeStore(cwd="/w")
    store.items = [
        _turn_row("t2", "/w/b.md"),
        _turn_row("t1", "/w/bg.md", parentItemId="card_1"),
        _turn_row("t1", "/w/bg2.md", parentItemId="card_1"),
    ]

    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]

    assert [turn["id"] for turn in result["turns"]] == ["t2", "t1"]
    assert _turn_page(store, FakeRpc())["turn"] == "t2"


def test_a_cut_window_flags_every_turn_it_cannot_prove_whole() -> None:
    # Child rows interleave turns: the window's oldest row belongs to t1 (a
    # background agent's late write), yet t2 may also have older rows beyond
    # the window. Only a turn whose first main row follows another turn's
    # main row is proven to start inside the window.
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": True, "options": [], "commits": [], "refs": []}
    store = FakeStore(cwd="/w")
    store.items = [
        _turn_row("t1", "/w/bg.md", parentItemId="card_1"),
        _turn_row("t2", "/w/b.md"),
        _turn_row("t1", "/w/bg2.md", parentItemId="card_1"),
        _turn_row("t3", "/w/c-child.md", parentItemId="card_3"),
        _turn_row("t3", "/w/c.md"),
    ]
    store.timeline_has_more = True

    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    partial = {turn["id"]: turn["partial"] for turn in result["turns"]}

    assert [turn["id"] for turn in result["turns"]] == ["t3", "t2", "t1"]
    assert partial == {"t3": False, "t2": True, "t1": True}
    assert _turn_page(store, FakeRpc(), turn="t1")["truncated"] is True
    assert _turn_page(store, FakeRpc(), turn="t2")["truncated"] is True
    assert _turn_page(store, FakeRpc(), turn="t3")["truncated"] is False

    # The same rows in a complete window flag nothing.
    store.timeline_has_more = False
    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    assert [turn["partial"] for turn in result["turns"]] == [False, False, False]
    assert _turn_page(store, FakeRpc(), turn="t2")["truncated"] is False


def test_turn_scope_shares_the_page_patch_budget(monkeypatch) -> None:
    monkeypatch.setattr(sessions_changes, "MAX_CHANGES_BYTES", 120)
    big = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-" + "a" * 60 + "\n+" + "b" * 60 + "\n"
    store = FakeStore(cwd="/work")
    store.items = [_turn_row("t1", "/work/a.md"), _turn_row("t1", "/work/big.md", big)]
    page = _turn_page(store, FakeRpc())
    assert [f["path"] for f in page["files"]] == ["a.md"]
    assert page["truncated"] is True


def test_turn_scope_drops_files_instead_of_exceeding_the_response_cap(
    monkeypatch,
) -> None:
    store = FakeStore(cwd="/work")
    store.items = [
        _turn_row("t1", "/work/a.md"),
        _turn_row("t1", "/work/b.md"),
    ]
    whole = _turn_page(store, FakeRpc())
    size = len(json.dumps(whole, ensure_ascii=False, separators=(",", ":")).encode())
    monkeypatch.setattr(sessions_changes, "MAX_CHANGES_RESPONSE_BYTES", size - 10)

    page = _turn_page(store, FakeRpc())

    assert [f["path"] for f in page["files"]] == ["a.md"]
    assert page["fileCount"] == 1 and page["truncated"] is True


def test_turn_scope_reports_a_failed_timeline_read() -> None:
    store = FakeStore(cwd="/work")
    store.timeline_error = RuntimeError("db down")
    response = _client(store, FakeRpc()).get(
        "/sessions/sess_1/changes", params={"scope": "turn"}
    )
    assert response.status_code == 503


def test_turn_scope_honours_the_request_budget(monkeypatch) -> None:
    store = FakeStore(cwd="/work")
    store.items = [_turn_row("t1", "/work/a.md")]
    clock = iter([100.0, 126.0])
    monkeypatch.setattr(sessions_changes, "_monotonic", lambda: next(clock, 200.0))
    response = _client(store, FakeRpc()).get(
        "/sessions/sess_1/changes", params={"scope": "turn"}
    )
    assert response.status_code == 504
    assert store.timeline_calls == []


def test_a_slow_timeline_read_times_out_inside_the_budget(monkeypatch) -> None:
    class SlowStore(FakeStore):
        async def list_timeline_file_changes(
            self, *, session_id: str, limit: int
        ) -> tuple[list[Any], bool]:
            await asyncio.sleep(5)
            return [], False

    clock = iter([100.0, 124.95])
    monkeypatch.setattr(sessions_changes, "_monotonic", lambda: next(clock, 200.0))
    response = _client(SlowStore(cwd="/work"), FakeRpc()).get(
        "/sessions/sess_1/changes", params={"scope": "turn"}
    )
    assert response.status_code == 504


def test_turn_scope_needs_an_online_connector_like_every_changes_read() -> None:
    response = _client(FakeStore(), FakeRpc(online=False)).get(
        "/sessions/sess_1/changes", params={"scope": "turn"}
    )
    assert response.status_code == 409


def test_scopes_list_the_turns_newest_first() -> None:
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": True, "options": [], "commits": [], "refs": []}
    store = FakeStore(cwd="/work")
    store.items = [
        _turn_row("t1", "/work/a.md", created="2026-12-04T01:00:00Z"),
        _turn_row("t1", "a.md", created="2026-12-04T01:05:00Z"),
        _turn_row("t2", "/work/b.md", created="2026-12-04T02:00:00Z"),
        _turn_row("t2", "/work/c.md", created="2026-12-04T02:01:00Z"),
        _turn_row("t3", "/work/d.md", status="running"),
        _turn_row(None, "/work/e.md"),
    ]

    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]

    assert result["supported"] is True and result["turnScope"] is True
    assert result["turnsTruncated"] is False
    assert result["turns"] == [
        {
            "id": "t2",
            "fileCount": 2,
            "startedAt": "2026-12-04T02:00:00Z",
            "endedAt": "2026-12-04T02:01:00Z",
            "partial": False,
        },
        {
            "id": "t1",
            "fileCount": 1,
            "startedAt": "2026-12-04T01:00:00Z",
            "endedAt": "2026-12-04T01:05:00Z",
            "partial": False,
        },
    ]


def test_scopes_cap_the_turn_list_and_mark_a_cut_window() -> None:
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": True, "options": [], "commits": [], "refs": []}
    store = FakeStore(cwd="/work")
    count = sessions_changes.MAX_SCOPE_TURNS + 3
    store.items = [_turn_row(f"t{index}", f"/work/{index}.md") for index in range(count)]
    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    assert len(result["turns"]) == sessions_changes.MAX_SCOPE_TURNS
    assert result["turns"][0]["id"] == f"t{count - 1}"
    assert result["turnsTruncated"] is True

    store.items = store.items[:2]
    store.timeline_has_more = True
    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    assert [turn["id"] for turn in result["turns"]] == ["t1", "t0"]
    assert [turn["partial"] for turn in result["turns"]] == [False, True]
    assert result["turnsTruncated"] is True


def test_scopes_carry_turns_for_an_old_connector_and_a_non_git_session() -> None:
    store = FakeStore(cwd="/work")
    store.items = [_turn_row("t1", "/work/a.md")]
    rpc = FakeRpc()
    rpc.error = ConnectorRpcError(
        "connector_error", "unsupported connector method: git.scopes"
    )
    old = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    assert old["supported"] is False
    assert [turn["id"] for turn in old["turns"]] == ["t1"]

    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": False, "options": [], "commits": [], "refs": []}
    plain = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    assert plain["isGit"] is False
    assert [turn["id"] for turn in plain["turns"]] == ["t1"]


def test_scopes_still_answer_when_the_timeline_read_fails() -> None:
    rpc = FakeRpc()
    rpc.responses["git.scopes"] = {"isGit": True, "options": [], "commits": [], "refs": []}
    store = FakeStore(cwd="/work")
    store.timeline_error = RuntimeError("db down")
    result = _client(store, rpc).get("/sessions/sess_1/changes/scopes").json()["result"]
    assert result["supported"] is True
    assert result["turns"] == []


def test_branch_pages_are_unchanged_by_the_turn_scope() -> None:
    rpc = FakeRpc()
    rpc.response = _repo_result([_git_file("src/a.ts")], None)
    store = FakeStore(cwd="/work")
    store.items = [_turn_row("t1", "/work/repo/src/a.ts")]
    page = _page(store, rpc)
    assert "turn" not in page and "scope" not in page
    assert page["files"] == [_git_file("src/a.ts")]

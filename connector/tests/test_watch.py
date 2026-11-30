from __future__ import annotations

import asyncio
import time

import pytest
from watchfiles import Change

from connector.local import create_local_ops
from connector.local.watch import (
    WATCH_MAX_PATHS,
    WATCH_MAX_WATCHERS,
    _Watcher,
    _ingest,
    _lease_seconds,
    _take_payload,
    WikiWatchManager,
)
from connector.server.local_rpc import LocalRpcHandler


def _watcher(tmp_path, **overrides) -> _Watcher:
    return _Watcher(
        path=str(tmp_path.resolve()),
        root=str(tmp_path.resolve()),
        lease_seconds=overrides.get("lease_seconds", 90.0),
        ensured_at=overrides.get("ensured_at", time.monotonic()),
    )


def test_lease_seconds_defaults_and_bounds() -> None:
    assert _lease_seconds(None) == 90.0
    assert _lease_seconds(1) == 30.0
    assert _lease_seconds(9999) == 600.0
    with pytest.raises(ValueError):
        _lease_seconds(True)
    with pytest.raises(ValueError):
        _lease_seconds("soon")


def test_aggregation_caps_paths_and_requests_resync(tmp_path) -> None:
    watcher = _watcher(tmp_path)
    changes = {(Change.modified, str(tmp_path / f"n-{i}.md")) for i in range(WATCH_MAX_PATHS)}
    _ingest(watcher, changes)
    payload = _take_payload(watcher)
    assert payload["kind"] == "changes"
    assert len(payload["paths"]) == WATCH_MAX_PATHS
    assert payload["count"] == WATCH_MAX_PATHS

    overflow = {(Change.modified, str(tmp_path / f"m-{i}.md")) for i in range(WATCH_MAX_PATHS + 1)}
    _ingest(watcher, overflow)
    payload = _take_payload(watcher)
    assert payload["kind"] == "resync"
    assert payload["paths"] == []
    assert payload["count"] == WATCH_MAX_PATHS + 1
    # Draining resets the state for the next batch.
    assert _take_payload(watcher)["count"] == 0


def test_aggregation_uses_posix_relative_paths_and_drops_outside(tmp_path) -> None:
    vault = tmp_path / "vault"
    vault.mkdir()
    watcher = _Watcher(
        path=str(vault.resolve()),
        root=str(tmp_path.resolve()),
        lease_seconds=90.0,
        ensured_at=time.monotonic(),
    )
    _ingest(
        watcher,
        {
            (Change.added, str(vault / "笔记" / "A.md")),
            (Change.deleted, str(tmp_path / "outside.md")),
        },
    )
    payload = _take_payload(watcher)
    assert payload["paths"] == ["笔记/A.md"]
    assert payload["count"] == 1


def test_watch_rejects_missing_directory(tmp_path) -> None:
    async def scenario() -> None:
        manager = WikiWatchManager()
        try:
            with pytest.raises(FileNotFoundError):
                await manager.watch({"root": str(tmp_path), "path": "missing"})
        finally:
            await manager.close()

    asyncio.run(scenario())


def test_watch_is_idempotent_and_enforces_the_watcher_cap(tmp_path) -> None:
    async def scenario() -> None:
        manager = WikiWatchManager()
        try:
            first = await manager.watch({"root": str(tmp_path), "path": "."})
            second = await manager.watch({"root": str(tmp_path), "path": "."})
            assert first["already"] is False
            assert second["already"] is True
            assert first["path"] == second["path"] == str(tmp_path.resolve())

            for index in range(WATCH_MAX_WATCHERS - 1):
                folder = tmp_path / f"v{index}"
                folder.mkdir()
                await manager.watch({"root": str(tmp_path), "path": folder.name})
            with pytest.raises(ValueError):
                extra = tmp_path / "extra"
                extra.mkdir()
                await manager.watch({"root": str(tmp_path), "path": extra.name})
        finally:
            await manager.close()

    asyncio.run(scenario())


def test_reap_stops_only_expired_watchers(tmp_path) -> None:
    async def scenario() -> None:
        manager = WikiWatchManager()
        try:
            await manager.watch({"root": str(tmp_path), "path": ".", "leaseSeconds": 30})
            assert await manager.reap(now=time.monotonic() + 10) == 0
            assert await manager.reap(now=time.monotonic() + 31) == 1
            restarted = await manager.watch(
                {"root": str(tmp_path), "path": ".", "leaseSeconds": 30}
            )
            assert restarted["already"] is False
        finally:
            await manager.close()

    asyncio.run(scenario())


def test_native_watch_reports_a_created_note(tmp_path) -> None:
    async def scenario() -> list[tuple[str, dict]]:
        events: list[tuple[str, dict]] = []

        async def notify(method: str, params: dict) -> None:
            events.append((method, params))

        manager = WikiWatchManager(notify)
        try:
            # The folder exists before the watch: a write inside it is the
            # event, not the folder creation.
            (tmp_path / "笔记").mkdir()
            await manager.watch({"root": str(tmp_path), "path": "."})
            # awatch registers its native watch asynchronously; give it a
            # moment so the fixture's first write is not before the watch.
            await asyncio.sleep(0.5)
            (tmp_path / "笔记" / "A.md").write_text("hello\n")
            deadline = time.monotonic() + 8
            while not any("笔记/A.md" in params["paths"] for _, params in events):
                assert time.monotonic() < deadline, events
                await asyncio.sleep(0.05)
        finally:
            await manager.close()
        return events

    events = asyncio.run(scenario())
    method, payload = next(
        item for item in events if "笔记/A.md" in item[1]["paths"]
    )
    assert method == "fs.changed"
    assert payload["kind"] == "changes"
    assert payload["path"] == str(tmp_path.resolve())


def test_native_watch_ignores_hidden_trash_and_node_modules(tmp_path) -> None:
    async def scenario() -> list[tuple[str, dict]]:
        events: list[tuple[str, dict]] = []

        async def notify(method: str, params: dict) -> None:
            events.append((method, params))

        manager = WikiWatchManager(notify)
        try:
            await manager.watch({"root": str(tmp_path), "path": "."})
            await asyncio.sleep(0.5)
            for folder in (".trash", "node_modules", ".obsidian"):
                (tmp_path / folder).mkdir()
                (tmp_path / folder / "ignored.md").write_text("x")
            (tmp_path / ".hidden.md").write_text("x")
            (tmp_path / "ok.md").write_text("x")
            deadline = time.monotonic() + 8
            while not any(params["paths"] == ["ok.md"] for _, params in events):
                assert time.monotonic() < deadline, events
                await asyncio.sleep(0.05)
        finally:
            await manager.close()
        return events

    events = asyncio.run(scenario())
    paths = {path for _, params in events for path in params["paths"]}
    assert paths == {"ok.md"}
    # Ignored names must not produce empty "something changed" hints either.
    assert events
    assert all(params["kind"] == "changes" and params["paths"] for _, params in events)


def test_local_rpc_routes_fs_watch_and_unwatch(tmp_path) -> None:
    async def scenario() -> None:
        ops = create_local_ops()

        async def unused(params):  # pragma: no cover - never dispatched here
            raise AssertionError("unexpected dispatch")

        def unused_background(awaitable) -> None:  # pragma: no cover
            raise AssertionError("unexpected background task")

        handler = LocalRpcHandler(
            local_ops=ops,
            upload_prepared_download=unused,
            start_terminal_relay=unused,
            schedule_background=unused_background,
        )
        try:
            assert handler.supports("fs.watch")
            assert handler.supports("fs.unwatch")
            started = await handler.dispatch(
                "fs.watch", {"root": str(tmp_path), "path": "."}
            )
            assert started["watching"] is True
            assert started["path"] == str(tmp_path.resolve())
            stopped = await handler.dispatch(
                "fs.unwatch", {"root": str(tmp_path), "path": "."}
            )
            assert stopped["stopped"] is True
        finally:
            await ops.close()

    asyncio.run(scenario())


def test_unwatch_stops_the_watcher(tmp_path) -> None:
    async def scenario() -> list[tuple[str, dict]]:
        events: list[tuple[str, dict]] = []

        async def notify(method: str, params: dict) -> None:
            events.append((method, params))

        manager = WikiWatchManager(notify)
        try:
            started = await manager.watch({"root": str(tmp_path), "path": "."})
            stopped = await manager.unwatch({"root": str(tmp_path), "path": "."})
            assert started["watching"] is True
            assert stopped == {"path": str(tmp_path.resolve()), "stopped": True}
            (tmp_path / "after.md").write_text("x")
            await asyncio.sleep(1.2)
            assert events == []
            missing = await manager.unwatch({"root": str(tmp_path), "path": "."})
            assert missing["stopped"] is False
        finally:
            await manager.close()
        return events

    assert asyncio.run(scenario()) == []

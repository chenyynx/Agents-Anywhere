from __future__ import annotations

import asyncio

import pytest

from agent_server.infra.terminal_broker import TerminalBroker
from agent_server.infra.terminal_stream_hub import TerminalStreamHub
from agent_server.infra.wiki_watch_broker import (
    WIKI_QUEUE_SIZE,
    WikiWatchBroker,
    wiki_ws_scope,
)
from agent_server.services.connector_realtime import ConnectorRealtimeService
from agent_server.services.shell_tasks import ShellTaskManager


class FakeRpcManager:
    def __init__(self) -> None:
        self.calls: list[tuple[str, str, dict]] = []
        self.result: object = None
        self.error: Exception | None = None
        self.canonical = "/srv/vault"
        self.already = True

    async def request(self, connector_id, method, params, *, timeout=30):
        self.calls.append((connector_id, method, dict(params)))
        if self.error is not None:
            raise self.error
        return {"path": self.canonical, "watching": True, "already": self.already}


def test_ticket_scope_is_exact() -> None:
    assert wiki_ws_scope("c1", "/srv/vault") == "wiki:c1:/srv/vault"
    assert wiki_ws_scope("c1", "C:\\vault") == "wiki:c1:C:\\vault"


def test_attach_ensures_watch_and_detach_is_silent() -> None:
    async def run() -> None:
        manager = FakeRpcManager()
        broker = WikiWatchBroker(manager=manager)
        try:
            key, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            assert manager.calls == [
                (
                    "c1",
                    "fs.watch",
                    {
                        "sessionId": "browse_c1",
                        "root": "/srv/vault",
                        "path": "/srv/vault",
                        "leaseSeconds": 90,
                    },
                )
            ]
            await broker.handle_change(
                "c1",
                {
                    "path": "/srv/vault",
                    "kind": "changes",
                    "paths": ["A.md"],
                    "count": 1,
                    "at": "2026-11-30T12:00:00Z",
                },
            )
            payload = queue.get_nowait()
            assert payload == {
                "type": "wiki.changed",
                "kind": "changes",
                "paths": ["A.md"],
                "count": 1,
                "at": "2026-11-30T12:00:00Z",
            }

            await broker.detach(key, queue)
            await broker.handle_change(
                "c1", {"path": "/srv/vault", "kind": "changes", "paths": ["A.md"]}
            )
            assert queue.empty()
            # Detaching never sends fs.unwatch: another worker may need it.
            assert [call[1] for call in manager.calls] == ["fs.watch"]
        finally:
            await broker.close()

    asyncio.run(run())


def test_change_ignores_other_connectors_and_paths() -> None:
    async def run() -> None:
        broker = WikiWatchBroker(manager=FakeRpcManager())
        try:
            _, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            await broker.handle_change(
                "c2", {"path": "/srv/vault", "kind": "changes", "paths": ["A.md"]}
            )
            await broker.handle_change(
                "c1", {"path": "/srv/other", "kind": "changes", "paths": ["A.md"]}
            )
            assert queue.empty()
        finally:
            await broker.close()

    asyncio.run(run())


def test_resync_payload_carries_no_paths() -> None:
    async def run() -> None:
        broker = WikiWatchBroker(manager=FakeRpcManager())
        try:
            _, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            await broker.handle_change(
                "c1",
                {
                    "path": "/srv/vault",
                    "kind": "resync",
                    "paths": ["A.md"],
                    "count": 200,
                },
            )
            payload = queue.get_nowait()
            assert payload["kind"] == "resync"
            assert payload["paths"] == []
            assert payload["count"] == 200
            # An unknown kind is treated as a resync, never as a path list.
            await broker.handle_change(
                "c1", {"path": "/srv/vault", "kind": "weird", "paths": ["A.md"]}
            )
            assert queue.get_nowait()["kind"] == "resync"
        finally:
            await broker.close()

    asyncio.run(run())


def test_ensure_retries_a_failed_connector() -> None:
    async def run() -> None:
        manager = FakeRpcManager()
        manager.error = ConnectionError("offline")
        broker = WikiWatchBroker(manager=manager)
        try:
            _, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            assert queue.empty()
            manager.error = None
            await broker.ensure()
            await broker.handle_change(
                "c1", {"path": "/srv/vault", "kind": "changes", "paths": ["A.md"]}
            )
            assert queue.get_nowait()["paths"] == ["A.md"]
            assert len(manager.calls) == 2
        finally:
            await broker.close()

    asyncio.run(run())


def test_ensure_announces_resync_when_the_connector_restarted() -> None:
    async def run() -> None:
        manager = FakeRpcManager()
        broker = WikiWatchBroker(manager=manager)
        try:
            _, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            # The attach's own ensure must not echo a resync: the tab is
            # already scanning. Only the periodic ensure announces a restart.
            assert queue.empty()
            manager.already = False
            await broker.ensure()
            payload = queue.get_nowait()
            assert payload["type"] == "wiki.changed"
            assert payload["kind"] == "resync"
            assert payload["paths"] == []
        finally:
            await broker.close()

    asyncio.run(run())


def test_full_queue_collapses_to_one_resync() -> None:
    async def run() -> None:
        broker = WikiWatchBroker(manager=FakeRpcManager())
        try:
            _, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            for index in range(WIKI_QUEUE_SIZE):
                queue.put_nowait(
                    {"type": "wiki.changed", "kind": "changes", "paths": [f"{index}.md"]}
                )
            await broker.handle_change(
                "c1", {"path": "/srv/vault", "kind": "changes", "paths": ["late.md"]}
            )
            payloads = [queue.get_nowait() for _ in range(WIKI_QUEUE_SIZE)]
            assert payloads[-1] == {"type": "wiki.changed", "kind": "resync"}
            assert queue.empty()
        finally:
            await broker.close()

    asyncio.run(run())


def test_same_canonical_path_serves_two_roots() -> None:
    async def run() -> None:
        manager = FakeRpcManager()
        broker = WikiWatchBroker(manager=manager)
        try:
            _, first = await broker.attach(
                connector_id="c1", root="~/vault", path="~/vault"
            )
            _, second = await broker.attach(
                connector_id="c1", root="/home/u/vault", path="/home/u/vault"
            )
            # The Connector resolves both requests to one canonical folder.
            manager.canonical = "/home/u/vault"
            await broker.ensure()
            await broker.handle_change(
                "c1", {"path": "/home/u/vault", "kind": "changes", "paths": ["A.md"]}
            )
            assert first.get_nowait()["paths"] == ["A.md"]
            assert second.get_nowait()["paths"] == ["A.md"]
        finally:
            await broker.close()

    asyncio.run(run())


def test_attach_requires_no_redis() -> None:
    async def run() -> None:
        broker = WikiWatchBroker(manager=FakeRpcManager())
        await broker.start()
        await broker.close()

    asyncio.run(run())


def test_redis_listener_resubscribes_after_a_connection_error() -> None:
    class FakePubSub:
        def __init__(self) -> None:
            self.listen_calls = 0

        async def psubscribe(self, pattern: str) -> None:
            return None

        async def aclose(self) -> None:
            return None

        async def listen(self):
            self.listen_calls += 1
            if self.listen_calls == 1:
                raise ConnectionError("redis restarted")
            await asyncio.Event().wait()
            yield  # pragma: no cover - keeps this an async generator

    class FakeClient:
        def __init__(self) -> None:
            self.pubsub_instance = FakePubSub()

        def pubsub(self) -> FakePubSub:
            return self.pubsub_instance

    class FakeCoordinator:
        distributed = True

        def __init__(self) -> None:
            self.client = FakeClient()

        def channel(self, *parts: str) -> str:
            return "channel:" + ":".join(parts)

    async def run() -> None:
        coordinator = FakeCoordinator()
        broker = WikiWatchBroker(coordinator=coordinator)
        try:
            await broker.start()
            await asyncio.sleep(1.4)
            assert broker._listener_task is not None
            assert not broker._listener_task.done()
            assert coordinator.client.pubsub_instance.listen_calls >= 2
        finally:
            await broker.close()

    asyncio.run(run())


def test_realtime_service_routes_fs_changed_to_the_broker() -> None:
    class RecordingBroker:
        def __init__(self) -> None:
            self.changes: list[tuple[str, dict]] = []

        async def handle_change(self, connector_id: str, params: dict) -> None:
            self.changes.append((connector_id, params))

    async def run() -> None:
        broker = RecordingBroker()
        service = ConnectorRealtimeService(
            ShellTaskManager(),
            TerminalBroker(),
            TerminalStreamHub(),
            broker,
        )
        params = {"path": "/srv/vault", "kind": "changes", "paths": ["A.md"]}
        assert await service.apply(
            connector_id="c1", method="fs.changed", params=params
        )
        assert broker.changes == [("c1", params)]
        # Without a broker the notification is still consumed, never leaked to
        # the business handlers (which would reject it as unknown).
        bare = ConnectorRealtimeService(
            ShellTaskManager(), TerminalBroker(), TerminalStreamHub()
        )
        assert await bare.apply(connector_id="c1", method="fs.changed", params=params)

    asyncio.run(run())


def test_missing_manager_is_inert() -> None:
    async def run() -> None:
        broker = WikiWatchBroker()
        try:
            _, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            await broker.handle_change(
                "c1", {"path": "/srv/vault", "kind": "changes", "paths": ["A.md"]}
            )
            # Without a Connector handle there is nothing to attach to, so no
            # event can be routed either (canonical path is never learned).
            assert queue.empty()
        finally:
            await broker.close()

    asyncio.run(run())


@pytest.mark.parametrize(
    "params",
    [
        {},
        {"path": ""},
        {"path": 3},
        {"path": None},
    ],
)
def test_malformed_change_is_ignored(params) -> None:
    async def run() -> None:
        broker = WikiWatchBroker(manager=FakeRpcManager())
        try:
            _, queue = await broker.attach(
                connector_id="c1", root="/srv/vault", path="/srv/vault"
            )
            await broker.handle_change("c1", params)
            assert queue.empty()
        finally:
            await broker.close()

    asyncio.run(run())

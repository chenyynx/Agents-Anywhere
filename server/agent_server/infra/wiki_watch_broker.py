"""Ephemeral change feed for Wiki vaults.

The Connector owns the files and the watcher; this broker only keeps track of
which vault folders an attached client wants hints for, forwards those hints
to every attached socket (across Server workers through Redis pubsub), and
periodically re-arms the Connector's watcher.

Why a lease instead of watch/unwatch refcounts: any Server worker with a
client ensures the same Connector watcher every 30 s, and the Connector stops
it by itself once no worker has ensured it for 90 s. A crashed worker cannot
leave a watcher behind, and a second worker cannot stop a watcher the first
one still needs.
"""

from __future__ import annotations

import asyncio
import json
import ntpath
import posixpath
from contextlib import suppress
from dataclasses import dataclass, field
from typing import Any

from loguru import logger
from redis.asyncio.retry import Retry
from redis.backoff import NoBackoff

from agent_server.infra.connector_rpc import ConnectorRpcManager
from agent_server.infra.redis_coordinator import RedisCoordinator
from agent_server.services.workspace import request_connector

WIKI_ENSURE_INTERVAL_SECONDS = 30.0
WIKI_WATCH_LEASE_SECONDS = 90
WIKI_WATCH_TIMEOUT_SECONDS = 15.0
WIKI_QUEUE_SIZE = 64
WIKI_MAX_PATHS = 64


def wiki_ws_scope(connector_id: str, root: str) -> str:
    """Ticket scope for one Wiki vault socket. Exact string match on connect."""
    return f"wiki:{connector_id}:{root}"


def wiki_root_is_absolute(root: str) -> bool:
    """Whether the Connector can resolve this vault root on its own.

    Absolute POSIX/Windows paths and `~`-relative paths are accepted; a bare
    relative path would be joined under the workspace root twice, leaving a
    healthy socket that never receives a hint.
    """
    value = root.strip()
    if not value:
        return False
    if value.startswith(("~", "\\\\")):
        return True
    return posixpath.isabs(value) or ntpath.isabs(value)


@dataclass
class _Entry:
    connector_id: str
    root: str
    path: str
    queues: set[asyncio.Queue[dict[str, Any]]] = field(default_factory=set)
    canonical: str | None = None
    ensure_task: asyncio.Task[None] | None = None
    failures: int = 0


class WikiWatchBroker:
    def __init__(
        self,
        coordinator: RedisCoordinator | None = None,
        manager: ConnectorRpcManager | None = None,
        *,
        ensure_interval: float = WIKI_ENSURE_INTERVAL_SECONDS,
    ) -> None:
        self._coordinator = coordinator or RedisCoordinator()
        self._manager = manager
        self._ensure_interval = ensure_interval
        self._entries: dict[tuple[str, str, str], _Entry] = {}
        self._by_canonical: dict[tuple[str, str], set[tuple[str, str, str]]] = {}
        self._lock = asyncio.Lock()
        self._ensure_loop_task: asyncio.Task[None] | None = None
        self._pubsub = None
        self._listener_task: asyncio.Task[None] | None = None

    async def start(self) -> None:
        if self._ensure_loop_task is None:
            self._ensure_loop_task = asyncio.create_task(
                self._ensure_loop(), name="wiki-watch-ensure"
            )
        if not self._coordinator.distributed or self._listener_task is not None:
            return
        # The listener supervises its own subscription: a Redis restart must
        # not leave the feed silently dead until the process restarts (the
        # same trap `TimelineBroker` documents).
        self._listener_task = asyncio.create_task(
            self._listen(), name="redis-wiki-watch-listener"
        )

    async def close(self) -> None:
        tasks = [
            task
            for task in (self._ensure_loop_task, self._listener_task)
            if task is not None
        ]
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        self._ensure_loop_task = None
        self._listener_task = None
        async with self._lock:
            ensure_tasks = [
                entry.ensure_task
                for entry in self._entries.values()
                if entry.ensure_task is not None
            ]
            self._entries.clear()
            self._by_canonical.clear()
        for task in ensure_tasks:
            task.cancel()
        if ensure_tasks:
            await asyncio.gather(*ensure_tasks, return_exceptions=True)
        if self._pubsub is not None:
            with suppress(Exception):
                await self._pubsub.aclose()
            self._pubsub = None

    async def attach(
        self,
        *,
        connector_id: str,
        root: str,
        path: str,
    ) -> tuple[tuple[str, str, str], asyncio.Queue[dict[str, Any]]]:
        """Register one socket and make sure the Connector watches that folder."""
        key = (connector_id, root, path)
        queue: asyncio.Queue[dict[str, Any]] = asyncio.Queue(maxsize=WIKI_QUEUE_SIZE)
        async with self._lock:
            entry = self._entries.get(key)
            if entry is None:
                entry = _Entry(connector_id=connector_id, root=root, path=path)
                self._entries[key] = entry
            entry.queues.add(queue)
        await self._ensure(entry)
        return key, queue

    async def detach(
        self,
        key: tuple[str, str, str],
        queue: asyncio.Queue[dict[str, Any]],
    ) -> None:
        async with self._lock:
            entry = self._entries.get(key)
            if entry is None:
                return
            entry.queues.discard(queue)
            if entry.queues:
                return
            self._entries.pop(key, None)
            self._forget_canonical(entry)
        # No unwatch: a different Server worker may still need this watcher.
        # Its lease runs out on the Connector within 90 s of the last ensure.

    async def ensure(self) -> None:
        """Re-arm every watched folder; the loop calls this, tests call it too."""
        async with self._lock:
            entries = [entry for entry in self._entries.values() if entry.queues]
        await asyncio.gather(
            *(self._ensure(entry, announce_restart=True) for entry in entries)
        )

    async def handle_change(
        self, connector_id: str, params: dict[str, Any]
    ) -> None:
        """Turn one Connector `fs.changed` hint into socket frames."""
        path = params.get("path")
        if not isinstance(path, str) or not path:
            return
        kind = params.get("kind")
        if kind not in {"changes", "resync"}:
            kind = "resync"
        raw_paths = params.get("paths")
        paths = (
            [item for item in raw_paths if isinstance(item, str)][:WIKI_MAX_PATHS]
            if kind == "changes" and isinstance(raw_paths, list)
            else []
        )
        count = params.get("count")
        payload: dict[str, Any] = {
            "type": "wiki.changed",
            "kind": kind,
            "paths": paths,
            "count": count if isinstance(count, int) and count >= 0 else len(paths),
        }
        at = params.get("at")
        if isinstance(at, str):
            payload["at"] = at
        if self._coordinator.distributed:
            await self._coordinator.client.publish(
                self._coordinator.channel("wiki-watch", connector_id),
                json.dumps(
                    {"connectorId": connector_id, "path": path, "payload": payload},
                    separators=(",", ":"),
                ),
            )
            return
        await self._fan_out(connector_id, path, payload)

    async def _ensure(
        self, entry: _Entry, *, announce_restart: bool = False
    ) -> None:
        if self._manager is None:
            return
        try:
            result = await request_connector(
                self._manager,
                entry.connector_id,
                "fs.watch",
                {
                    "sessionId": f"browse_{entry.connector_id}",
                    "root": entry.root,
                    "path": entry.path,
                    "leaseSeconds": WIKI_WATCH_LEASE_SECONDS,
                },
                timeout=WIKI_WATCH_TIMEOUT_SECONDS,
            )
        except Exception as exc:  # noqa: BLE001 - offline/old Connector retries
            entry.failures += 1
            # A missing connector or an old Connector without fs.watch would
            # otherwise warn every 30 s forever for each open vault.
            log = (
                logger.warning
                if entry.failures in {1, 10, 60}
                else logger.debug
            )
            log(
                "wiki watch ensure failed connector_id={} root={} failures={} error={!r}",
                entry.connector_id,
                entry.root,
                entry.failures,
                exc,
            )
            return
        canonical = result.get("path") if isinstance(result, dict) else None
        if not isinstance(canonical, str) or not canonical:
            return
        entry.failures = 0
        # `already: false` means the Connector just (re)started this watcher
        # (a Connector restart drops every watcher). Changes made during the
        # gap were never observed, so clients must re-scan.
        restarted = result.get("already") is False
        if entry.canonical != canonical:
            async with self._lock:
                if (
                    self._entries.get(
                        (entry.connector_id, entry.root, entry.path)
                    )
                    is not entry
                ):
                    return
                self._forget_canonical(entry)
                entry.canonical = canonical
                self._by_canonical.setdefault(
                    (entry.connector_id, canonical), set()
                ).add((entry.connector_id, entry.root, entry.path))
        if restarted and announce_restart:
            # Fan out through the same path as a real change so every worker
            # and every root alias of this folder receives the hint, not just
            # the entry whose ensure happened to win the race.
            await self.handle_change(
                entry.connector_id, {"path": canonical, "kind": "resync"}
            )

    def _forget_canonical(self, entry: _Entry) -> None:
        if entry.canonical is None:
            return
        key = (entry.connector_id, entry.canonical)
        keys = self._by_canonical.get(key)
        if keys is not None:
            keys.discard((entry.connector_id, entry.root, entry.path))
            if not keys:
                self._by_canonical.pop(key, None)
        entry.canonical = None

    async def _fan_out(
        self, connector_id: str, path: str, payload: dict[str, Any]
    ) -> None:
        async with self._lock:
            keys = list(self._by_canonical.get((connector_id, path), ()))
            queues = []
            for key in keys:
                entry = self._entries.get(key)
                if entry is not None:
                    queues.extend(entry.queues)
        self._put(queues, payload)

    @staticmethod
    def _put(
        queues: list[asyncio.Queue[dict[str, Any]]], payload: dict[str, Any]
    ) -> None:
        for queue in queues:
            try:
                queue.put_nowait(payload)
            except asyncio.QueueFull:
                # A stuck socket must not grow memory or block others; the
                # resync hint is the smallest thing that lets it recover.
                with suppress(asyncio.QueueEmpty):
                    queue.get_nowait()
                with suppress(asyncio.QueueFull):
                    queue.put_nowait({"type": "wiki.changed", "kind": "resync"})

    async def _listen(self) -> None:
        channel_prefix = self._coordinator.channel("wiki-watch", "")
        backoff = 1.0
        while True:
            try:
                await self._subscribe()
                async for event in self._pubsub.listen():
                    # The subscription acknowledgement is the first event; a
                    # connection that dies before it keeps the longer backoff.
                    backoff = 1.0
                    if event.get("type") != "pmessage":
                        continue
                    channel = self._as_text(event.get("channel"))
                    if not channel.startswith(channel_prefix):
                        continue
                    try:
                        message = json.loads(self._as_text(event.get("data")))
                    except (TypeError, ValueError, json.JSONDecodeError):
                        continue
                    if not isinstance(message, dict):
                        continue
                    connector_id = message.get("connectorId")
                    path = message.get("path")
                    payload = message.get("payload")
                    if (
                        isinstance(connector_id, str)
                        and isinstance(path, str)
                        and isinstance(payload, dict)
                    ):
                        await self._fan_out(connector_id, path, payload)
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # noqa: BLE001 - a dead feed is silent
                logger.warning(
                    "wiki watch redis listener failed; resubscribing error={!r}",
                    exc,
                )
                await self._drop_pubsub()
                try:
                    await asyncio.sleep(backoff)
                except asyncio.CancelledError:
                    raise
                backoff = min(backoff * 2, 30.0)

    async def _subscribe(self) -> None:
        pubsub = self._coordinator.client.pubsub()
        try:
            await pubsub.psubscribe(self._coordinator.channel("wiki-watch", "*"))
        except Exception:
            with suppress(Exception):
                await pubsub.aclose()
            raise
        # Same rule as the timeline broker: let this supervisor own retries.
        # A transparent redis-py reconnect can silently drop the subscription.
        # The connection only exists after the first command, hence the move
        # after `psubscribe` (fakes in tests have no connection at all).
        with suppress(AttributeError):
            pubsub.connection.retry = Retry(NoBackoff(), 0)
        self._pubsub = pubsub

    async def _drop_pubsub(self) -> None:
        pubsub = self._pubsub
        self._pubsub = None
        if pubsub is not None:
            with suppress(Exception):
                await pubsub.aclose()

    async def _ensure_loop(self) -> None:
        while True:
            await asyncio.sleep(self._ensure_interval)
            try:
                await self.ensure()
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001 - the loop must survive one vault
                logger.exception("wiki watch ensure loop failed")

    @staticmethod
    def _as_text(value: object) -> str:
        if isinstance(value, bytes):
            return value.decode("utf-8")
        return str(value)

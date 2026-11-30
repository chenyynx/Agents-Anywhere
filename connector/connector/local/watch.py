"""Wiki vault watcher: native filesystem hints, not a second source of truth.

The connector watches one directory tree per active vault and reports
*that something changed*; the phone still re-scans the vault and the files
remain the only truth. That keeps this layer small: no diffs, no contents,
no ordering guarantees beyond "this batch happened".

Lifecycle is lease based. The Server calls ``fs.watch`` every 30 s while a
Wiki socket is attached; a watcher that has not been ensured for its lease
is stopped by a reaper. A lease (rather than refcounted watch/unwatch) is
what keeps multiple Server workers safe: any worker's ensure keeps the
watcher alive, and a crashed worker's watcher expires on its own.
"""

from __future__ import annotations

import asyncio
import contextlib
import os
import time
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from loguru import logger
from watchfiles import BaseFilter, Change, awatch

from connector.local.common import Notify, resolve_path, workspace_root

WATCH_DEBOUNCE_MS = 300
WATCH_DEFAULT_LEASE_SECONDS = 90.0
WATCH_MIN_LEASE_SECONDS = 30.0
WATCH_MAX_LEASE_SECONDS = 600.0
# One batch larger than this means the caller should re-scan instead of
# interpreting the list; the same threshold caps what goes over the wire.
WATCH_MAX_PATHS = 64
WATCH_REAP_INTERVAL_SECONDS = 30.0
WATCH_MAX_WATCHERS = 16
WATCH_RETRY_SECONDS = 5.0
WATCH_SKIPPED_DIRS = {"node_modules", ".trash"}


class WikiWatchFilter(BaseFilter):
    """Drop hidden names, `.trash` and `node_modules` below the watched root.

    Only the path relative to the target is inspected: a vault living under
    a hidden ancestor (``~/.local/share/...``) must still be watched.
    """

    def __init__(self, target: str) -> None:
        super().__init__()
        self._target = target

    def __call__(self, change: Change, path: str) -> bool:
        relative = _relative_path(self._target, path)
        if relative is None:
            return False
        return not any(
            part in WATCH_SKIPPED_DIRS or part.startswith(".")
            for part in relative.split("/")
        )


def _relative_path(target: str, path: str) -> str | None:
    """Vault-relative POSIX path, or None when `path` is outside the target."""
    try:
        relative = os.path.relpath(path, target)
    except ValueError:
        # Windows cannot relate two drives; the event is not ours.
        return None
    if relative == ".":
        return None
    if relative == ".." or relative.startswith((".." + os.sep, "../")):
        return None
    return relative.replace(os.sep, "/")


def _utc_now_iso() -> str:
    return datetime.now(UTC).isoformat().replace("+00:00", "Z")


def _lease_seconds(value: Any) -> float:
    if value is None:
        return WATCH_DEFAULT_LEASE_SECONDS
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError("leaseSeconds must be a number")
    return min(max(float(value), WATCH_MIN_LEASE_SECONDS), WATCH_MAX_LEASE_SECONDS)


@dataclass
class _Watcher:
    path: str
    root: str
    lease_seconds: float
    ensured_at: float
    stop: asyncio.Event = field(default_factory=asyncio.Event)
    wake: asyncio.Event = field(default_factory=asyncio.Event)
    pending: set[str] = field(default_factory=set)
    pending_count: int = 0
    resync: bool = False
    task: asyncio.Task[None] | None = None


def _ingest(watcher: _Watcher, changes: set[tuple[Change, str]]) -> None:
    """Merge one debounced batch into the watcher's pending notification."""
    accepted = False
    for _change, raw_path in changes:
        relative = _relative_path(watcher.path, raw_path)
        if relative is None:
            continue
        accepted = True
        watcher.pending_count += 1
        if len(watcher.pending) < WATCH_MAX_PATHS:
            watcher.pending.add(relative)
        elif relative not in watcher.pending:
            watcher.resync = True
    if watcher.pending_count > WATCH_MAX_PATHS:
        watcher.resync = True
    # A batch that only touched ignored names (`.trash`, hidden files) is not
    # a vault change and must not wake the client.
    if accepted:
        watcher.wake.set()


def _take_payload(watcher: _Watcher) -> dict[str, Any]:
    """Drain the pending state into one `fs.changed` payload."""
    paths = sorted(watcher.pending)
    count = watcher.pending_count
    resync = watcher.resync
    watcher.pending.clear()
    watcher.pending_count = 0
    watcher.resync = False
    return {
        "path": watcher.path,
        "root": watcher.root,
        "kind": "resync" if resync or count > WATCH_MAX_PATHS else "changes",
        # A resync needs no path list; sending a partial one would invite the
        # client to treat it as complete.
        "paths": [] if resync or count > WATCH_MAX_PATHS else paths,
        "count": count,
        "at": _utc_now_iso(),
    }


class WikiWatchManager:
    def __init__(
        self,
        notify: Notify | None = None,
        *,
        debounce_ms: int = WATCH_DEBOUNCE_MS,
        reap_interval: float = WATCH_REAP_INTERVAL_SECONDS,
    ) -> None:
        self.notify = notify
        self._debounce_ms = debounce_ms
        self._reap_interval = reap_interval
        self._watchers: dict[str, _Watcher] = {}
        self._lock = asyncio.Lock()
        self._reaper: asyncio.Task[None] | None = None

    async def watch(self, params: dict[str, Any]) -> dict[str, Any]:
        """Start or refresh the watcher for one vault directory (idempotent)."""
        target = _target_dir(params)
        path = str(target)
        lease = _lease_seconds(params.get("leaseSeconds"))
        async with self._lock:
            watcher = self._watchers.get(path)
            if watcher is not None:
                watcher.ensured_at = time.monotonic()
                watcher.lease_seconds = lease
                return {"path": path, "watching": True, "already": True}
            if len(self._watchers) >= WATCH_MAX_WATCHERS:
                raise ValueError("too many active file watchers")
            watcher = _Watcher(
                path=path,
                root=str(workspace_root(params)),
                lease_seconds=lease,
                ensured_at=time.monotonic(),
            )
            self._watchers[path] = watcher
            watcher.task = asyncio.create_task(
                self._run(watcher), name=f"wiki-watch-{len(self._watchers)}"
            )
            self._ensure_reaper()
        logger.debug("wiki watch started path={} lease={}s", path, lease)
        return {"path": path, "watching": True, "already": False}

    async def unwatch(self, params: dict[str, Any]) -> dict[str, Any]:
        """Stop one watcher now; the Server normally relies on lease expiry."""
        target = _target_dir(params)
        path = str(target)
        async with self._lock:
            watcher = self._watchers.pop(path, None)
        if watcher is None:
            return {"path": path, "stopped": False}
        await self._stop(watcher)
        logger.debug("wiki watch stopped path={}", path)
        return {"path": path, "stopped": True}

    async def close(self) -> None:
        async with self._lock:
            watchers = list(self._watchers.values())
            self._watchers.clear()
            reaper = self._reaper
            self._reaper = None
        if reaper is not None:
            reaper.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await reaper
        for watcher in watchers:
            await self._stop(watcher)

    async def _stop(self, watcher: _Watcher) -> None:
        watcher.stop.set()
        task = watcher.task
        watcher.task = None
        if task is not None and task is not asyncio.current_task():
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task

    def _ensure_reaper(self) -> None:
        if self._reaper is None or self._reaper.done():
            self._reaper = asyncio.create_task(
                self._reap_loop(), name="wiki-watch-reaper"
            )

    async def _reap_loop(self) -> None:
        while True:
            await asyncio.sleep(self._reap_interval)
            try:
                await self.reap(now=time.monotonic())
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001 - the watcher must keep serving
                logger.exception("wiki watch reaper failed")

    async def reap(self, *, now: float | None = None) -> int:
        """Stop watchers whose lease ran out. Returns how many were stopped."""
        current = time.monotonic() if now is None else now
        async with self._lock:
            expired = [
                watcher
                for watcher in self._watchers.values()
                if current - watcher.ensured_at >= watcher.lease_seconds
            ]
            for watcher in expired:
                self._watchers.pop(watcher.path, None)
        for watcher in expired:
            await self._stop(watcher)
            logger.debug("wiki watch lease expired path={}", watcher.path)
        return len(expired)

    async def _run(self, watcher: _Watcher) -> None:
        sender = asyncio.create_task(
            self._send_loop(watcher), name=f"wiki-watch-sender-{watcher.path}"
        )
        try:
            while not watcher.stop.is_set():
                try:
                    async for changes in awatch(
                        watcher.path,
                        watch_filter=WikiWatchFilter(watcher.path),
                        debounce=self._debounce_ms,
                        stop_event=watcher.stop,
                    ):
                        _ingest(watcher, changes)
                        if watcher.stop.is_set():
                            return
                    return
                except asyncio.CancelledError:
                    raise
                except Exception as exc:  # noqa: BLE001 - the folder may be gone
                    # A vault moved/deleted mid-watch, an inotify limit, or a
                    # transient backend error: the client should re-scan and
                    # the watcher retries while its lease is still fresh.
                    logger.warning(
                        "wiki watch failed path={} error={!r}; retrying", watcher.path, exc
                    )
                    watcher.resync = True
                    watcher.wake.set()
                    with contextlib.suppress(TimeoutError):
                        await asyncio.wait_for(
                            watcher.stop.wait(), timeout=WATCH_RETRY_SECONDS
                        )
        finally:
            sender.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await sender

    async def _send_loop(self, watcher: _Watcher) -> None:
        while True:
            await watcher.wake.wait()
            watcher.wake.clear()
            payload = _take_payload(watcher)
            notify = self.notify
            if notify is None:
                continue
            try:
                await notify("fs.changed", payload)
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # noqa: BLE001 - delivery is best effort
                # The backend websocket may be reconnecting; the next batch
                # and the client's periodic scan both recover from a drop.
                logger.warning(
                    "wiki change notification failed path={} error={!r}",
                    watcher.path,
                    exc,
                )


def _target_dir(params: dict[str, Any]) -> Path:
    root = workspace_root(params)
    raw_path = params.get("path", ".")
    if not isinstance(raw_path, str):
        raise ValueError("path must be a string")
    target = root if raw_path in ("", ".") else resolve_path(root, raw_path)
    if not target.is_dir():
        raise FileNotFoundError(f"directory not found: {target}")
    return target

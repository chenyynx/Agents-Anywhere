from __future__ import annotations

import sys
from typing import Any

from connector.local.common import Notify
from connector.local.cumulative_diff import CumulativeDiffBackend
from connector.local.file_ops import FileOps
from connector.local.git_ops import GitBackend
from connector.local.shell import ShellBackend, UnixShellBackend, WindowsShellBackend
from connector.local.terminal import TerminalBackend, default_terminal_backend
from connector.local.watch import WikiWatchManager


class LocalOps:
    def __init__(
        self,
        *,
        files: FileOps,
        shell: ShellBackend,
        terminal: TerminalBackend,
        watch: WikiWatchManager | None = None,
        git: GitBackend | None = None,
        cumulative: CumulativeDiffBackend | None = None,
    ) -> None:
        self.files = files
        self.shell = shell
        self.terminal = terminal
        self.watch = watch or WikiWatchManager()
        self.git = git or GitBackend()
        self.cumulative = cumulative or CumulativeDiffBackend()

    @property
    def notify(self) -> Notify | None:
        return self.shell.notify

    @notify.setter
    def notify(self, value: Notify | None) -> None:
        self.shell.notify = value
        self.terminal.notify = value
        self.watch.notify = value

    async def close(self) -> None:
        await self.watch.close()

    async def prepare_download(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.prepare_download(params)

    def prepared_download_path(self, params: dict[str, Any]) -> str:
        return self.files.prepared_download_path(params)

    async def write_file(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.write_file(params)

    async def read_text(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.read_text(params)

    async def read_dir(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.read_dir(params)

    async def walk(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.walk(params)

    async def mkdir(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.mkdir(params)

    async def move(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.move(params)

    async def trash(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.trash(params)

    async def delete(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.delete(params)

    async def upload(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.upload(params)

    async def search(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.search(params)

    async def read_bytes(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.files.read_bytes(params)

    async def fs_watch(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.watch.watch(params)

    async def fs_unwatch(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.watch.unwatch(params)

    async def git_diff(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.git.diff(params)

    async def git_scopes(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.git.scopes(params)

    async def cumulative_diff(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.cumulative.diff(params)

    async def shell_exec(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.shell.exec(params)

    async def shell_task_start(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.shell.task_start(params)

    async def shell_task_cancel(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.shell.task_cancel(params)

    async def terminal_create(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.create(params)

    async def terminal_write(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.write(params)

    async def terminal_resize(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.resize(params)

    async def terminal_close(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.close(params)

    async def terminal_rename(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.rename(params)

    async def terminal_set_persistent(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.set_persistent(params)

    async def terminal_list(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.list(params)

    async def terminal_release(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.release(params)

    async def terminal_snapshot(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.terminal.snapshot(params)


def create_local_ops(
    notify: Notify | None = None,
) -> LocalOps:
    files = FileOps()
    shell: ShellBackend
    if sys.platform == "win32":
        shell = WindowsShellBackend(notify=notify)
    else:
        shell = UnixShellBackend(notify=notify)
    terminal = default_terminal_backend(notify=notify)
    return LocalOps(
        files=files,
        shell=shell,
        terminal=terminal,
        watch=WikiWatchManager(notify=notify),
    )

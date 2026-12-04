"""Read-only git diff for the Changes sheet.

Only a fixed set of subcommands runs (``rev-parse`` / ``merge-base`` / ``diff``
/ ``ls-files``, plus ``symbolic-ref`` / ``for-each-ref`` / ``log`` / ``status`` for the scope
menu), always as an argv array with no shell, and revisions are
validated before they reach git. The caller names a session workspace; the
service resolves the repository root itself and never writes to the index or
the worktree (``GIT_OPTIONAL_LOCKS=0``, no add/reset/commit).
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import sys
import threading
import time
import unicodedata
from pathlib import Path
from typing import Any

from connector.local.common import workspace_root

#: One page must fit in a mobile response. The patch is capped before parsing;
#: the client receives a `truncated` flag and the files that did fit.
DEFAULT_MAX_BYTES = 2 * 1024 * 1024
DEFAULT_MAX_FILES = 500
MAX_PATCH_CHARS_PER_FILE = 256_000
MAX_UNTRACKED_BYTES = 256_000
MAX_UNTRACKED_FILES = 200
#: `git diff <empty-tree>` renders an unborn repository's tracked files as
#: added; it is the only base that exists before the first commit.
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
MAX_LS_FILES_BYTES = 1_000_000
#: The Changes endpoint may pass the turn's edited paths so a session whose
#: cwd is not itself a repository (a worktree opened from a parent directory)
#: can still resolve the repository that holds those files.
MAX_FALLBACK_PATHS = 64
#: `classifyPaths`: the session's edited files the server wants sorted into
#: "this repository" and "elsewhere". Only stats run, no reads; the server's
#: own file ceiling bounds the list.
MAX_CLASSIFY_PATHS = 500
#: PATH_MAX on Linux; a longer string cannot name a file.
MAX_CLASSIFY_PATH_CHARS = 4096
#: Total characters classified per call (the server sends at most 256 KiB).
MAX_CLASSIFY_TOTAL_CHARS = 256 * 1024
#: Total characters of `outsideAliases` values per answer. Each alias repeats
#: its primary's spelling, so without a ceiling one long path written many
#: ways would multiply into the connector→server frame; past it the extra
#: spellings are dropped and the answer says it is incomplete.
MAX_CLASSIFY_ALIAS_CHARS = 256 * 1024
#: Wall-clock budget for the stat walk plus git's own listing. The
#: classification is an extra on the diff page: past the budget the rest stay
#: in the repository's bucket (the page as it was) and the answer says so.
CLASSIFY_BUDGET_SECONDS = 5.0
#: Pathspecs per `git ls-files` call, bounded by characters so argv stays far
#: below ARG_MAX.
MAX_PATHSPEC_CHARS_PER_CALL = 64 * 1024
#: The scope menu lists at most this many refs and commits; a long-lived
#: branch beyond it is marked truncated rather than paged.
MAX_SCOPE_REFS = 50
MAX_SCOPE_COMMITS = 50
MAX_SCOPE_SUBJECT_CHARS = 200

_REVISION_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_./~^@{}-]{0,199}$")
_CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")


class GitRevisionError(ValueError):
    """The caller supplied a revision git must never see as an option."""


class GitDiffError(RuntimeError):
    """git itself failed; the message is safe to show the user."""


def _git_env() -> dict[str, str]:
    env = dict(os.environ)
    env.update(
        {
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_PAGER": "cat",
            "LC_ALL": "C",
        }
    )
    return env


def _validate_revision(value: Any, *, name: str) -> str | None:
    if value is None or value == "":
        return None
    if not isinstance(value, str):
        raise GitRevisionError(f"{name} must be a string")
    if _CONTROL_RE.search(value) or not _REVISION_RE.fullmatch(value):
        raise GitRevisionError(f"{name} is not a valid revision")
    return value


def _run(root: Path, args: list[str], *, timeout: float = 20.0) -> subprocess.CompletedProcess[bytes]:
    try:
        return subprocess.run(
            ["git", "-C", str(root), "-c", "core.quotePath=false", *args],
            capture_output=True,
            timeout=timeout,
            env=_git_env(),
            check=False,
        )
    except FileNotFoundError as exc:
        raise GitDiffError("git is not installed on the connector host") from exc
    except subprocess.TimeoutExpired as exc:
        raise GitDiffError("git timed out") from exc


def _run_text(root: Path, args: list[str], *, timeout: float = 20.0) -> str | None:
    result = _run(root, args, timeout=timeout)
    if result.returncode != 0:
        return None
    return result.stdout.decode("utf-8", errors="replace").strip()


def _read_capped(root: Path, args: list[str], max_bytes: int, timeout: float = 60.0) -> tuple[bytes, bool]:
    """Run git and stop reading past ``max_bytes`` (kill the child if it runs on)."""

    try:
        process = subprocess.Popen(
            ["git", "-C", str(root), "-c", "core.quotePath=false", *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=_git_env(),
        )
    except FileNotFoundError as exc:
        raise GitDiffError("git is not installed on the connector host") from exc
    assert process.stdout is not None
    chunks: list[bytes] = []
    total = 0
    truncated = False
    # A blocking pipe read has no deadline of its own (a git config can point
    # at a FIFO); kill the child after the budget so the read wakes on EOF.
    def _kill() -> None:
        try:
            process.kill()
        except OSError:
            pass

    watchdog = threading.Timer(timeout, _kill)
    watchdog.daemon = True
    watchdog.start()
    try:
        while True:
            chunk = process.stdout.read(64 * 1024)
            if not chunk:
                break
            remaining = max_bytes - total
            if remaining <= 0:
                truncated = True
                break
            if len(chunk) > remaining:
                chunks.append(chunk[:remaining])
                truncated = True
                break
            chunks.append(chunk)
            total += len(chunk)
    finally:
        watchdog.cancel()
        if truncated:
            process.kill()
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
    stderr = b""
    if process.stderr is not None:
        try:
            stderr = process.stderr.read()
        except OSError:
            stderr = b""
    if process.returncode not in (0, None) and not truncated:
        message = stderr.decode("utf-8", errors="replace").strip()
        raise GitDiffError(message or f"git exited with {process.returncode}")
    return b"".join(chunks), truncated


def _unquote_path(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value.startswith('"') and value.endswith('"'):
        try:
            # Git's C-style quoting: decode escapes, then recover the original
            # UTF-8 bytes (unicode_escape alone mangles non-ASCII paths).
            escaped = bytes(value[1:-1], "utf-8").decode("unicode_escape")
            return escaped.encode("latin-1").decode("utf-8")
        except (UnicodeDecodeError, UnicodeEncodeError, ValueError):
            return value[1:-1]
    return value


def _paths_from_diff_git(line: str) -> tuple[str, str]:
    rest = line[len("diff --git ") :].rstrip("\n")
    if rest.startswith('"'):
        # Quoted paths: split the two quoted strings.
        parts = re.findall(r'"(?:[^"\\]|\\.)*"', rest)
        if len(parts) >= 2:
            left = _unquote_path(parts[0])
            right = _unquote_path(parts[1])
            return _strip_ab(left), _strip_ab(right)
    marker = rest.find(" b/")
    if marker >= 0:
        return _strip_ab(rest[:marker]), _strip_ab(rest[marker + 1 :])
    return _strip_ab(rest), _strip_ab(rest)


def _strip_ab(path: str) -> str:
    if path.startswith(("a/", "b/")):
        return path[2:]
    return path


class _FileBuilder:
    def __init__(self, path: str, old_path: str | None) -> None:
        self.path = path
        self.old_path = old_path
        self.status = "modified"
        self.added = 0
        self.removed = 0
        self.binary = False
        self.patch: list[str] = []
        self.truncated = False

    def to_mapping(self) -> dict[str, Any]:
        patch = "".join(self.patch)
        if len(patch) > MAX_PATCH_CHARS_PER_FILE:
            patch = patch[:MAX_PATCH_CHARS_PER_FILE]
            self.truncated = True
        return {
            "path": self.path,
            "oldPath": self.old_path,
            "status": self.status,
            "added": self.added,
            "removed": self.removed,
            "binary": self.binary,
            "patch": patch,
            "truncated": self.truncated,
        }


def _parse_patch(text: str) -> list[dict[str, Any]]:
    files: list[_FileBuilder] = []
    current: _FileBuilder | None = None
    in_hunk = False

    for line in text.splitlines(keepends=True):
        if line.startswith("diff --git "):
            if current is not None:
                files.append(current)
            left, right = _paths_from_diff_git(line)
            current = _FileBuilder(path=right, old_path=None)
            current.patch.append(line)
            in_hunk = False
            continue
        if current is None:
            continue
        current.patch.append(line)
        if line.startswith("new file mode"):
            current.status = "added"
        elif line.startswith("deleted file mode"):
            current.status = "deleted"
        elif line.startswith("rename from "):
            current.status = "renamed"
            current.old_path = _unquote_path(line[len("rename from ") :].rstrip("\n"))
        elif line.startswith("rename to "):
            current.status = "renamed"
            current.path = _unquote_path(line[len("rename to ") :].rstrip("\n"))
        elif line.startswith(("Binary files ", "GIT binary patch")):
            current.binary = True
        elif line.startswith("@@"):
            in_hunk = True
        elif in_hunk and line.startswith("+"):
            current.added += 1
        elif in_hunk and line.startswith("-"):
            current.removed += 1
        elif line.startswith("\\"):
            continue

    if current is not None:
        files.append(current)
    return [file.to_mapping() for file in files]


def _default_base(root: Path) -> str:
    """The branch's fork point, for a pushed feature branch.

    `@{upstream}` alone is wrong once the branch has been pushed: its
    upstream is itself, so the merge-base is HEAD and the sheet shows only
    uncommitted work — every commit the session made disappears. AA's
    integration line is `core`; `main`/`master` cover other repositories.
    When HEAD is already the integration branch, the uncommitted worktree is
    the only new state, so `HEAD` is the right base.
    """

    head = _run_text(root, ["rev-parse", "HEAD"])
    for name in ("origin/core", "origin/main", "origin/master"):
        exists = _run_text(root, ["rev-parse", "--verify", "--quiet", name])
        if not exists:
            continue
        merge_base = _run_text(root, ["merge-base", "HEAD", name])
        if not merge_base:
            # An unrelated `origin/core` must not stop the search; a
            # repository can have a stale branch with that name.
            continue
        if merge_base == head:
            return "HEAD"
        return merge_base
    upstream = _run_text(root, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"])
    if upstream:
        merge_base = _run_text(root, ["merge-base", "HEAD", upstream])
        if merge_base and merge_base != head:
            return merge_base
    return "HEAD"


def _is_binary(data: bytes) -> bool:
    return b"\x00" in data[:8192]


def _synthetic_added_patch(path: str, data: bytes, *, truncated: bool) -> tuple[str, int, bool]:
    text = data.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
    if text.endswith("\n"):
        text = text[:-1]
    lines = text.split("\n") if text else []
    count = len(lines)
    body = "\n".join(f"+{line}" for line in lines)
    patch = (
        f"diff --git a/{path} b/{path}\n"
        "new file mode 100644\n"
        "--- /dev/null\n"
        f"+++ b/{path}\n"
        f"@@ -0,0 +1,{count} @@\n"
        f"{body}\n"
    )
    return patch, count, truncated


def _untracked_files(root: Path, *, limit: int) -> list[str]:
    output, capped = _read_capped(
        root,
        ["ls-files", "--others", "--exclude-standard", "-z"],
        MAX_LS_FILES_BYTES,
    )
    entries = output.split(b"\x00")
    if capped and entries:
        # The cap can cut a path in half; it is not a real entry.
        entries = entries[:-1]
    paths: list[str] = []
    for entry in entries:
        if not entry:
            continue
        path = entry.decode("utf-8", errors="replace")
        if path:
            paths.append(path)
        if len(paths) >= limit:
            break
    return paths


def _json_size(text: str) -> int:
    return len(json.dumps(text, ensure_ascii=False).encode("utf-8"))


def _read_untracked(root: Path, path: str) -> bytes | None:
    """Read a regular file only; a FIFO/socket/device must never block us."""

    try:
        target = (root / path).resolve(strict=True)
        target.relative_to(root.resolve())
    except (OSError, RuntimeError, ValueError):
        return None
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(target, flags)
    except OSError:
        return None
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode):
            return None
        return os.read(descriptor, MAX_UNTRACKED_BYTES + 1)
    finally:
        os.close(descriptor)


def _append_untracked(
    root: Path,
    files: list[dict[str, Any]],
    limit: int,
    budget_bytes: int,
) -> bool:
    """Append untracked files as added-file patches; return whether capped.

    The synthetic patches share the response budget with the tracked diff.
    Without that, 200 files × 256 KB bypassed `maxBytes` entirely and could
    exceed the server's WebSocket frame limit.
    """

    paths = _untracked_files(root, limit=limit + 1)
    truncated = len(paths) > limit
    remaining = max(0, budget_bytes)
    for path in paths[:limit]:
        data = _read_untracked(root, path)
        if data is None:
            continue
        capped = len(data) > MAX_UNTRACKED_BYTES
        data = data[:MAX_UNTRACKED_BYTES]
        if _is_binary(data):
            patch = ""
            added = 0
            binary = True
        else:
            patch, added, capped = _synthetic_added_patch(path, data, truncated=capped)
            binary = False
        size = _json_size(patch)
        if size > remaining:
            truncated = True
            break
        remaining -= size
        files.append(
            {
                "path": path,
                "oldPath": None,
                "status": "added",
                "added": added,
                "removed": 0,
                "binary": binary,
                "patch": patch,
                "truncated": capped,
            }
        )
    return truncated


def _fallback_repo_root(root: Path, raw_paths: Any) -> Path | None:
    """The repository that owns the turn's edited files.

    A session's cwd is not always a repository: Claude Code can be launched
    from a parent directory and edit files inside a git worktree below it.
    ``root`` is the workspace boundary; a path outside it is ignored (the
    timeline content is model output, not trusted input). A worktree's
    ``.git`` is a file, so the marker is ``exists()`` rather than a directory
    check.
    """

    if not isinstance(raw_paths, list):
        return None
    root = root.resolve(strict=False)
    counts: dict[Path, int] = {}
    for raw in raw_paths[:MAX_FALLBACK_PATHS]:
        if not isinstance(raw, str) or not raw.strip():
            continue
        candidate = Path(raw).expanduser()
        if not candidate.is_absolute():
            candidate = root / candidate
        try:
            candidate = candidate.resolve(strict=False)
            candidate.relative_to(root)
        except (OSError, ValueError):
            continue
        current = candidate if candidate.is_dir() else candidate.parent
        while True:
            if (current / ".git").exists():
                counts[current] = counts.get(current, 0) + 1
                break
            if current == root or current.parent == current:
                break
            current = current.parent
    if not counts:
        return None
    # A turn normally touches one repository; if it touched several, the one
    # with the most edited paths wins (ties go to the deeper root).
    return max(counts, key=lambda path: (counts[path], len(path.parts)))


def _resolve_top(root: Path, raw_paths: Any) -> str | None:
    top = _run_text(root, ["rev-parse", "--show-toplevel"])
    if not top:
        fallback = _fallback_repo_root(root, raw_paths)
        if fallback is not None:
            top = _run_text(fallback, ["rev-parse", "--show-toplevel"])
    return top or None


_CASE_INSENSITIVE_NAMES = sys.platform in ("win32", "darwin")


def _is_git_marker_name(name: str) -> bool:
    # NTFS and default APFS volumes are case-insensitive: `.GIT` is `.git`.
    return (name.casefold() if _CASE_INSENSITIVE_NAMES else name) == ".git"


def _name_key(name: str) -> str:
    """How the host's default volumes compare names.

    APFS and NTFS are case-insensitive by default, and APFS also treats NFC
    and NFD spellings of one name as the same file; git on macOS stores names
    precomposed (`core.precomposeunicode`). Elsewhere names compare exactly.
    """

    if not _CASE_INSENSITIVE_NAMES:
        return name
    return unicodedata.normalize("NFC", name).casefold()


def _on_disk_relative(
    repo: Path, relative: str, listings: dict[Path, list[str] | None]
) -> str | None:
    """``relative`` respelled with the names actually stored on disk.

    Only meaningful on a case/normalization-insensitive volume, where
    ``README.md`` opens ``Readme.md`` but git, asked about the literal
    spelling, may not list it. ``None`` when some component cannot be found
    (it then stays as spelled). ``listings`` caches one ``listdir`` per
    directory across candidates.
    """

    current = repo
    parts: list[str] = []
    for part in relative.split("/"):
        if part in ("", "."):
            continue
        if current not in listings:
            try:
                listings[current] = os.listdir(current)
            except OSError:
                listings[current] = None
        names = listings[current]
        if names is None:
            return None
        if part in names:
            match = part
        else:
            wanted = _name_key(part)
            match = next((name for name in names if _name_key(name) == wanted), None)
            if match is None:
                return None
        parts.append(match)
        current = current / match
    return "/".join(parts) if parts else None


def _is_shown_kind(path: Path) -> bool:
    """Whether ``path`` could be a file on a diff page.

    A regular file (after symlinks), or nothing yet (a deleted or not yet
    created file keeps its edits). A directory, FIFO, socket, or device is
    never a page entry: it is neither asked about nor merged.
    """

    try:
        info = os.stat(path)
    except OSError:
        return True
    return stat.S_ISREG(info.st_mode)


def _valid_git_marker(directory: Path) -> bool:
    """Whether ``directory/.git`` can make git treat ``directory`` as a repository.

    Git ignores an empty ``.git/`` directory, and a ``.git`` file whose
    ``gitdir:`` points nowhere: files under such a directory still belong to
    the enclosing repository and show in its diff. This is a necessary
    condition only (git also wants ``objects/`` and ``refs/``); git's own
    listing settles the remaining cases in `_outside_repo_paths`.
    """

    marker = directory / ".git"
    try:
        info = os.lstat(marker)
    except OSError:
        return False
    if stat.S_ISLNK(info.st_mode):
        try:
            info = os.stat(marker)
        except OSError:
            return False
    if stat.S_ISDIR(info.st_mode):
        return os.path.isfile(marker / "HEAD")
    if not stat.S_ISREG(info.st_mode):
        return False
    try:
        with open(marker, "rb") as handle:
            head = handle.read(4096 + 16)
    except OSError:
        return False
    text = head.decode("utf-8", errors="replace").strip()
    if not text.startswith("gitdir:"):
        return False
    target = Path(text[len("gitdir:") :].strip())
    if not target.is_absolute():
        target = directory / target
    return target.is_dir()


def _owned_by_repo(path: Path, repo_key: tuple[int, int]) -> str:
    """Where ``path`` sits relative to the repository identified by ``repo_key``.

    ``"inside"``: the walk reached the repository with no other checkout in
    between. ``"nested"``: a valid ``.git`` (another repository, a
    submodule, a worktree checked out inside this one) was met first; git's
    own listing may still claim the file (a tracked directory that later got
    a ``git init``). ``"internal"``: inside a ``.git`` directory, git's own
    data, never shown and never merged. ``"outside"``: the walk never reached
    the repository.

    Identity is by ``(st_dev, st_ino)``, not by string prefix: a symlinked
    parent, a bind mount, or a case-insensitive volume (macOS) spells the same
    directory differently.
    """

    current = path.parent
    nested = False
    while True:
        try:
            info = os.stat(current)
        except OSError:
            info = None
        if info is not None and (info.st_dev, info.st_ino) == repo_key:
            return "nested" if nested else "inside"
        if _is_git_marker_name(current.name):
            return "internal"
        if info is not None and not nested and _valid_git_marker(current):
            nested = True
        if current.parent == current:
            return "outside"
        current = current.parent


def _git_listed(repo: Path, relative: list[str], deadline: float) -> set[str] | None:
    """The given repository-relative paths that git itself lists.

    ``ls-files --cached --others --exclude-standard`` is exactly what the
    page can show: tracked files (their diff) and untracked, non-ignored ones
    (the synthetic added patch). Literal pathspecs, so a name with ``*`` or
    ``:`` is never a pattern. ``None`` when git could not answer in time.
    """

    listed: set[str] = set()
    batch: list[str] = []
    size = 0

    def flush() -> bool:
        nonlocal size
        if not batch:
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0.2:
            return False
        try:
            output, capped = _read_capped(
                repo,
                [
                    "--literal-pathspecs",
                    "ls-files",
                    "-z",
                    "--cached",
                    "--others",
                    "--exclude-standard",
                    "--",
                    *batch,
                ],
                MAX_LS_FILES_BYTES,
                timeout=remaining,
            )
        except GitDiffError:
            return False
        if capped:
            # A cut listing cannot say a later path is absent: treat it as no
            # answer, never as "git does not list it" (which would read as
            # ignored and move a tracked file out of the repository).
            return False
        entries = output.split(b"\x00")
        listed.update(
            entry.decode("utf-8", errors="replace") for entry in entries if entry
        )
        batch.clear()
        size = 0
        return True

    for path in relative:
        if size + len(path) > MAX_PATHSPEC_CHARS_PER_CALL and not flush():
            return None
        batch.append(path)
        size += len(path) + 1
    if not flush():
        return None
    return listed


def _identity(path: Path) -> tuple[Any, ...]:
    try:
        info = os.stat(path)
    except OSError:
        return ("path", str(path))
    return ("inode", info.st_dev, info.st_ino)


def _outside_repo_paths(
    root: Path, repo: Path, raw_paths: Any, budget_seconds: float | None = None
) -> tuple[list[str], dict[str, str], list[str], bool] | None:
    """The given paths that this repository's diff can never show.

    Returns ``(outside, aliases, ignored, incomplete)``. Paths are the
    server's canonical spellings of the session's edited files (model output,
    not trusted): only ``stat``/``lstat``, ``listdir`` (case-insensitive
    hosts), reading a ``.git`` file's ``gitdir:`` line, and read-only
    ``git ls-files`` runs on them; no file is read. Each path is echoed back
    verbatim so the server can match it to its own rows. ``aliases`` maps
    another spelling of an outside file (``~/n.md`` beside ``/home/u/n.md``,
    a symlinked parent, a case variant) to the one in ``outside``. ``ignored``
    is the subset of ``outside`` that sits inside this repository's tree but
    is ignored by ``.gitignore`` (in the repository, never in its diff).
    ``incomplete`` says a bound or the time budget stopped classification
    early (the rest stay in the repository's bucket).

    A path git lists (tracked, or untracked and not ignored) is the
    repository's, whatever ``.git`` markers sit above it. A path the walk
    places in the repository that git does not list and that exists is
    ignored by ``.gitignore``: git can never show it, so it is merged too. A
    path that cannot be resolved (symlink loop) stays in the repository's
    bucket: the server then shows exactly what it showed before. Paths in a
    ``.git`` directory are neither, and neither are directories or other
    non-regular files. ``None`` means the repository itself could not be
    identified.

    ``budget_seconds`` is what the caller can still wait (the server's
    remaining request budget); the walk takes at most
    `CLASSIFY_BUDGET_SECONDS` of it.
    """

    if not isinstance(raw_paths, list):
        return None
    try:
        info = os.stat(repo)
        repo_resolved = repo.resolve(strict=False)
    except (OSError, RuntimeError):
        return None
    budget = CLASSIFY_BUDGET_SECONDS
    if budget_seconds is not None:
        budget = min(budget, budget_seconds)
    deadline = time.monotonic() + budget
    repo_key = (info.st_dev, info.st_ino)
    incomplete = len(raw_paths) > MAX_CLASSIFY_PATHS
    total = 0
    # (raw, resolved, verdict, repository-relative path or None)
    rows: list[tuple[str, Path, str, str | None]] = []
    seen: set[str] = set()
    for raw in raw_paths[:MAX_CLASSIFY_PATHS]:
        if not isinstance(raw, str) or not raw.strip() or raw in seen:
            continue
        if len(raw) > MAX_CLASSIFY_PATH_CHARS or "\x00" in raw:
            # Cannot name a file; dropped, but the answer no longer covers
            # every candidate it was given.
            incomplete = True
            continue
        if total + len(raw) > MAX_CLASSIFY_TOTAL_CHARS or time.monotonic() > deadline:
            incomplete = True
            break
        total += len(raw)
        seen.add(raw)
        try:
            candidate = Path(raw).expanduser()
            if not candidate.is_absolute():
                candidate = root / candidate
            candidate = candidate.resolve(strict=False)
        except (OSError, RuntimeError, ValueError):
            continue
        if not _is_shown_kind(candidate):
            continue
        verdict = _owned_by_repo(candidate, repo_key)
        if verdict == "internal":
            continue
        try:
            relative: str | None = candidate.relative_to(repo_resolved).as_posix()
        except ValueError:
            relative = None
        if relative == ".":
            relative = None
        rows.append((raw, candidate, verdict, relative))

    # A missing "inside" path stays in the repository's bucket whatever git
    # says (only an existing path can read as ignored), so git is not asked:
    # a deleted directory still in the index would list every entry under it
    # and cut the listing for the whole batch. A "nested" path needs git's
    # answer either way.
    to_ask = [
        relative
        for _, candidate, verdict, relative in rows
        if relative is not None
        and (verdict == "nested" or (verdict == "inside" and os.path.lexists(candidate)))
    ]
    listed = _git_listed(repo, to_ask, deadline) if to_ask else set()
    if listed is None:
        incomplete = True
    keys = {_name_key(path) for path in listed} if listed is not None else set()
    respelled: dict[str, str] = {}
    if listed is not None and _CASE_INSENSITIVE_NAMES:
        # On a case/normalization-insensitive volume `README.md` may open the
        # tracked `Readme.md` while git, asked about the literal spelling,
        # lists nothing: it would then read as ignored and show twice. Ask
        # again with the spelling stored on disk.
        listings: dict[Path, list[str] | None] = {}
        for _, candidate, verdict, relative in rows:
            if (
                relative is None
                or verdict not in ("inside", "nested")
                or _name_key(relative) in keys
                or not os.path.lexists(candidate)
            ):
                continue
            if time.monotonic() > deadline:
                incomplete = True
                break
            stored = _on_disk_relative(repo_resolved, relative, listings)
            if stored is not None and stored != relative:
                respelled[relative] = stored
        if respelled:
            again = _git_listed(repo, list(dict.fromkeys(respelled.values())), deadline)
            if again is None:
                listed = None
                incomplete = True
            else:
                keys.update(_name_key(path) for path in again)

    def git_lists(relative: str | None) -> bool:
        if relative is None:
            return False
        if _name_key(relative) in keys:
            return True
        stored = respelled.get(relative)
        return stored is not None and _name_key(stored) in keys

    outside: list[str] = []
    aliases: dict[str, str] = {}
    ignored: list[str] = []
    by_identity: dict[tuple[Any, ...], str] = {}
    alias_chars = 0
    for raw, candidate, verdict, relative in rows:
        is_ignored = False
        if verdict == "nested":
            # Git's listing wins; without it the nested checkout owns the file.
            is_outside = listed is None or not git_lists(relative)
        elif verdict == "inside":
            is_outside = is_ignored = (
                listed is not None
                and relative is not None
                and not git_lists(relative)
                and os.path.lexists(candidate)
            )
        else:
            is_outside = True
        if not is_outside:
            continue
        key = _identity(candidate)
        primary = by_identity.get(key)
        if primary is None:
            by_identity[key] = raw
            outside.append(raw)
            if is_ignored:
                ignored.append(raw)
        elif alias_chars + len(primary) > MAX_CLASSIFY_ALIAS_CHARS:
            # This spelling stays in the repository's bucket (no entry of
            # its own); the answer says so.
            incomplete = True
        else:
            alias_chars += len(primary)
            aliases[raw] = primary
    return outside, aliases, ignored, incomplete


def _classify_budget(raw: Any, started: float) -> float | None:
    """What is left of the server's ``classifyBudgetSeconds`` right now.

    The server sends its remaining request budget with `git.diff`; the diff
    itself has spent part of it by the time classification starts. ``None``
    (an older server, or garbage) keeps the connector's own budget.
    """

    if isinstance(raw, bool) or not isinstance(raw, (int, float)):
        return None
    if raw != raw or raw in (float("inf"), float("-inf")):
        return None
    return float(raw) - (time.monotonic() - started)


#: Total wall-clock budget for one `git.scopes` call, below the server's
#: 20 s RPC timeout so the connector answers (with fewer entries) first.
SCOPES_BUDGET_SECONDS = 12.0
SCOPES_STEP_TIMEOUT_SECONDS = 5.0
_SHA_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")


class _Budget:
    def __init__(self, seconds: float) -> None:
        self._deadline = time.monotonic() + seconds

    def step(self) -> float:
        remaining = self._deadline - time.monotonic()
        if remaining <= 0.2:
            raise GitDiffError("git scopes ran out of time")
        return min(SCOPES_STEP_TIMEOUT_SECONDS, remaining)


def _integration_ref(root: Path, budget: _Budget) -> tuple[str | None, str | None]:
    """(merge-base sha, integration ref name) — the same search as `_default_base`."""

    for name in ("origin/core", "origin/main", "origin/master"):
        if not _run_text(root, ["rev-parse", "--verify", "--quiet", name], timeout=budget.step()):
            continue
        merge_base = _run_text(root, ["merge-base", "HEAD", name], timeout=budget.step())
        if merge_base:
            return merge_base, name
    return None, None


def _scope_refs(root: Path, budget: _Budget) -> tuple[list[dict[str, Any]], bool]:
    output, capped = _read_capped(
        root,
        [
            "for-each-ref",
            "--sort=-committerdate",
            "--format=%(refname)%00%(refname:short)%00%(objectname)",
            "refs/heads",
            "refs/remotes",
        ],
        256 * 1024,
        timeout=budget.step(),
    )
    refs: list[dict[str, Any]] = []
    for line in output.decode("utf-8", errors="replace").splitlines():
        parts = line.split("\x00")
        if len(parts) != 3:
            continue
        full, short, sha = parts
        # `origin/HEAD` is a symbolic alias of another listed ref.
        if full.endswith("/HEAD") or not _SHA_RE.fullmatch(sha):
            continue
        kind = "local" if full.startswith("refs/heads/") else "remote"
        refs.append({"name": short, "sha": sha, "kind": kind})
    truncated = capped or len(refs) > MAX_SCOPE_REFS
    return refs[:MAX_SCOPE_REFS], truncated


def _scope_commits(root: Path, base: str, budget: _Budget) -> tuple[list[dict[str, Any]], bool]:
    output, capped = _read_capped(
        root,
        [
            "log",
            "--no-color",
            # `log.showSignature=true` would prefix gpg text onto %H.
            "--no-show-signature",
            # A merge's first-parent diff is the whole merged line, not
            # "this commit's change"; the menu lists the branch's own work.
            "--no-merges",
            f"--max-count={MAX_SCOPE_COMMITS + 1}",
            "--format=%H%x00%h%x00%P%x00%aI%x00%s%x1e",
            f"{base}..HEAD",
            "--",
        ],
        512 * 1024,
        timeout=budget.step(),
    )
    commits: list[dict[str, Any]] = []
    for record in output.decode("utf-8", errors="replace").split("\x1e"):
        record = record.strip("\n")
        if not record:
            continue
        parts = record.split("\x00")
        if len(parts) != 5:
            continue
        sha, short, parents, author_time, subject = parts
        if not _SHA_RE.fullmatch(sha):
            continue
        commits.append(
            {
                "sha": sha,
                "shortSha": short,
                "parents": parents.split() if parents else [],
                "authorTime": author_time,
                "subject": subject[:MAX_SCOPE_SUBJECT_CHARS],
            }
        )
    truncated = capped or len(commits) > MAX_SCOPE_COMMITS
    return commits[:MAX_SCOPE_COMMITS], truncated


class GitBackend:
    """A fixed-subcommand, read-only view of one workspace's git diff."""

    async def diff(self, params: dict[str, Any]) -> dict[str, Any]:
        import asyncio

        return await asyncio.to_thread(self._diff_sync, params)

    async def scopes(self, params: dict[str, Any]) -> dict[str, Any]:
        import asyncio

        return await asyncio.to_thread(self._scopes_sync, params)

    def _scopes_sync(self, params: dict[str, Any]) -> dict[str, Any]:
        """What the Changes scope menu can offer, as ready-made base/head pairs.

        The client never composes git revisions: each option carries the
        exact `base`/`head` to send back to `git.diff`, as SHAs.

        * ``all`` (default, official ``pushedCommitsAndOwnEdits``): the fork
          point from the integration line to the worktree — `git.diff`'s
          own default.
        * ``ownEdits``: ``HEAD`` to the worktree, untracked files included;
          omitted when ``all`` is already that (on the integration branch).
        * ``pushedCommits``: the *upstream's* fork point from the integration
          line to the upstream tip. Anchoring on the upstream (not HEAD)
          keeps a local rebase/merge of the integration line, or an upstream
          that is the integration line itself, from leaking other people's
          commits into "pushed". Omitted when the upstream adds nothing.
        * commits: ``<fork point>..HEAD`` without merges, newest first; a
          commit's diff is ``<commit>^..<commit>`` (the server builds it).
        """

        budget = _Budget(SCOPES_BUDGET_SECONDS)
        root = workspace_root(params)
        top = _resolve_top(root, params.get("paths"))
        if not top:
            return {"isGit": False, "root": str(root), "options": [], "commits": [], "refs": []}
        repo = Path(top)
        branch = _run_text(repo, ["symbolic-ref", "--quiet", "--short", "HEAD"], timeout=budget.step())
        head_sha = _run_text(repo, ["rev-parse", "--verify", "--quiet", "HEAD"], timeout=budget.step())
        if not head_sha:
            # Unborn: only the worktree exists. `git.diff` renders it against
            # the empty tree, so the default option is the only one.
            return {
                "isGit": True,
                "root": str(repo),
                "branch": branch,
                "head": None,
                "upstream": None,
                "base": None,
                "baseRef": None,
                "options": [
                    {"id": "all", "source": "pushedCommitsAndOwnEdits", "base": None, "head": None},
                ],
                "commits": [],
                "commitsTruncated": False,
                "refs": [],
                "refsTruncated": False,
            }
        try:
            # The upstream's *name* is display only (it may hold characters
            # the revision check rejects); every revision sent back is a SHA.
            upstream = _run_text(
                repo,
                ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"],
                timeout=budget.step(),
            )
            upstream_sha = (
                _run_text(repo, ["rev-parse", "--verify", "--quiet", "@{upstream}"], timeout=budget.step())
                if upstream
                else None
            )
            if upstream_sha and not _SHA_RE.fullmatch(upstream_sha):
                upstream_sha = None
            fork_sha, base_ref = _integration_ref(repo, budget)
            if fork_sha:
                # Same answer `_default_base` gives, without a second search.
                default_base = "HEAD" if fork_sha == head_sha else fork_sha
            else:
                default_base = _default_base(repo)
            base_sha = head_sha if default_base == "HEAD" else default_base

            options: list[dict[str, Any]] = [
                {"id": "all", "source": "pushedCommitsAndOwnEdits", "base": default_base, "head": None},
            ]
            if default_base != "HEAD":
                # On the integration line itself "all" already is
                # HEAD..worktree; a second, identical entry only confuses.
                options.append({"id": "ownEdits", "source": "ownEdits", "base": "HEAD", "head": None})
            # Without an integration line there is no fork point that tells
            # "my pushed work" from "commits I have not pulled yet", so the
            # option is left out rather than shown wrong.
            if upstream_sha and base_ref:
                pushed_base = _run_text(repo, ["merge-base", base_ref, upstream_sha], timeout=budget.step())
                if pushed_base and pushed_base != upstream_sha:
                    options.append(
                        {
                            "id": "pushedCommits",
                            "source": "pushedCommits",
                            "base": pushed_base,
                            "head": upstream_sha,
                        }
                    )
        except GitDiffError:
            # The menu is an extra: a slow or failing repository still gets
            # its default view (`git.diff`'s own default base), never a 502.
            return {
                "isGit": True,
                "root": str(repo),
                "branch": branch,
                "head": head_sha,
                "upstream": None,
                "base": None,
                "baseRef": None,
                "options": [
                    {"id": "all", "source": "pushedCommitsAndOwnEdits", "base": None, "head": None},
                ],
                "commits": [],
                "commitsTruncated": True,
                "refs": [],
                "refsTruncated": True,
            }

        commits: list[dict[str, Any]] = []
        commits_truncated = False
        refs: list[dict[str, Any]] = []
        refs_truncated = False
        # A menu with fewer entries beats a failed sheet: list failures (and
        # an exhausted budget) are reported as truncated, never as an error.
        if base_sha != head_sha:
            try:
                commits, commits_truncated = _scope_commits(repo, base_sha, budget)
            except GitDiffError:
                commits_truncated = True
        try:
            refs, refs_truncated = _scope_refs(repo, budget)
        except GitDiffError:
            refs_truncated = True
        return {
            "isGit": True,
            "root": str(repo),
            "branch": branch,
            "head": head_sha,
            "upstream": upstream if upstream_sha else None,
            "base": base_sha,
            "baseRef": base_ref if fork_sha and default_base != "HEAD" else None,
            "options": options,
            "commits": commits,
            "commitsTruncated": commits_truncated,
            "refs": refs,
            "refsTruncated": refs_truncated,
        }

    def _diff_sync(self, params: dict[str, Any]) -> dict[str, Any]:
        started = time.monotonic()
        root = workspace_root(params)
        base = _validate_revision(params.get("base"), name="base")
        head = _validate_revision(params.get("head"), name="head")
        max_bytes = params.get("maxBytes")
        if not isinstance(max_bytes, int) or isinstance(max_bytes, bool) or max_bytes <= 0:
            max_bytes = DEFAULT_MAX_BYTES
        max_bytes = min(max_bytes, DEFAULT_MAX_BYTES)
        max_files = params.get("maxFiles")
        if not isinstance(max_files, int) or isinstance(max_files, bool) or max_files <= 0:
            max_files = DEFAULT_MAX_FILES
        max_files = min(max_files, DEFAULT_MAX_FILES)

        top = _resolve_top(root, params.get("paths"))
        if not top:
            return {
                "isGit": False,
                "root": str(root),
                "base": base or "HEAD",
                "head": head,
                "files": [],
                "fileCount": 0,
                "truncated": False,
            }
        repo = Path(top)
        if base is None:
            base = _default_base(repo)
            if base == "HEAD" and _run_text(repo, ["rev-parse", "--verify", "HEAD"]) is None:
                base = EMPTY_TREE

        args = [
            "diff",
            "--no-color",
            "--no-ext-diff",
            "--no-textconv",
            "--find-renames",
            "--src-prefix=a/",
            "--dst-prefix=b/",
            "--patch",
        ]
        args.append(base)
        if head is not None:
            args.append(head)
        args.append("--")
        output, truncated = _read_capped(repo, args, max_bytes)
        files = _parse_patch(output.decode("utf-8", errors="replace"))
        if len(files) > max_files:
            files = files[:max_files]
            truncated = True

        if head is None and not truncated:
            remaining = max_files - len(files)
            budget = max(0, max_bytes - len(output))
            if remaining > 0:
                if _append_untracked(
                    repo,
                    files,
                    min(remaining, MAX_UNTRACKED_FILES),
                    budget,
                ):
                    truncated = True
            elif _untracked_files(repo, limit=1):
                truncated = True

        result: dict[str, Any] = {
            "isGit": True,
            "root": str(repo),
            "base": base,
            "head": head,
            "files": files,
            "fileCount": len(files),
            "truncated": truncated,
        }
        if "classifyPaths" in params:
            # The server merges the session's files outside this repository
            # into the page; it only does so when this key is present, so an
            # older connector (no key) keeps the repository-only view.
            remaining = _classify_budget(params.get("classifyBudgetSeconds"), started)
            if remaining is not None and remaining <= 0.2:
                # The server's request budget went to the diff itself: the
                # page goes out repository-only and says so.
                result["outsidePaths"] = []
                result["classifyIncomplete"] = True
                return result
            classified = _outside_repo_paths(
                root, repo, params.get("classifyPaths"), remaining
            )
            if classified is not None:
                outside, aliases, ignored, incomplete = classified
                result["outsidePaths"] = outside
                if aliases:
                    result["outsideAliases"] = aliases
                if ignored:
                    result["outsideIgnored"] = ignored
                if incomplete:
                    result["classifyIncomplete"] = True
        return result

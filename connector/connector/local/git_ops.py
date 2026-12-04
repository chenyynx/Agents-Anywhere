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
import threading
import time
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

        return {
            "isGit": True,
            "root": str(repo),
            "base": base,
            "head": head,
            "files": files,
            "fileCount": len(files),
            "truncated": truncated,
        }

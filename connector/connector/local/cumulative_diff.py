"""Cumulative diffs for files that live outside any git repository.

The Changes sheet normally asks git for a branch diff. A session can still
edit a file with no repository at all (the Claude memory notes under
``~/.claude`` are the common case). The timeline keeps one row per edit with
the original ``old_string``/``new_string`` and the unified diff of that call;
the current file on disk is the final state. Undoing the edits in reverse
reconstructs the pre-session text, so the sheet can show one cumulative diff
instead of a pile of per-edit hunks.

Only a chain of Edit-style replacements (plus a first Write/create) is
reconstructible. A full overwrite, a delete, a rename, a binary file, an
ambiguous repeated snippet, or a file changed outside the session is reported
as not reconstructible; the server then falls back to the per-edit patches.
"""

from __future__ import annotations

import asyncio
import os
import stat
import time
from array import array
from pathlib import Path
from typing import Any

from connector.local.common import workspace_root

MAX_FILES = 500
MAX_STEPS_PER_FILE = 200
MAX_STEP_CHARS = 1_000_000
MAX_FILE_BYTES = 2 * 1024 * 1024
MAX_TOTAL_BYTES = 2 * 1024 * 1024
MAX_PATCH_CHARS = 256_000
#: Same quadratic bound as the turn's exact line counts; past it the file is
#: left to the per-edit fallback rather than stalling the request.
MAX_DIFF_CELLS = 4_000_000
#: The table is a row of arrays per old line; a 4M-line file would spend more
#: on Python array objects than on the cells themselves.
MAX_DIFF_LINES = 20_000
CONTEXT_LINES = 3
#: One request's total CPU budget; the server RPC timeout is 20 s. The LCS
#: table is quadratic, so a large chain of large files must stop early rather
#: than burn the whole timeout.
DEADLINE_SECONDS = 10.0


def _string(value: Any) -> str | None:
    return value if isinstance(value, str) else None


def _steps(raw: Any) -> list[dict[str, Any]] | None:
    if not isinstance(raw, list) or not raw:
        return None
    # A prefix would reconstruct from an intermediate body; refuse the chain
    # and let the server keep every per-edit hunk instead.
    if len(raw) > MAX_STEPS_PER_FILE:
        return None
    steps: list[dict[str, Any]] = []
    for entry in raw:
        if not isinstance(entry, dict):
            return None
        action = entry.get("action")
        if action not in ("create", "edit"):
            return None
        old = _string(entry.get("old"))
        new = _string(entry.get("new"))
        if action == "edit" and (old is None or new is None):
            return None
        if old is not None and len(old) > MAX_STEP_CHARS:
            return None
        if new is not None and len(new) > MAX_STEP_CHARS:
            return None
        steps.append(
            {
                "action": action,
                "old": old,
                "new": new,
                "replaceAll": bool(entry.get("replaceAll")),
            }
        )
    return steps


def _read_regular(root: Path, raw_path: Any) -> str | None:
    """Read a regular UTF-8 file under ``root`` without ever blocking.

    The same rules as the git reader's untracked path: a FIFO, socket, or
    symlink escaping the workspace is refused, and the size is bounded before
    a single read.
    """

    if not isinstance(raw_path, str) or not raw_path.strip():
        return None
    try:
        target = Path(raw_path).expanduser()
        if not target.is_absolute():
            target = root / target
        target = target.resolve(strict=True)
        target.relative_to(root)
    except (OSError, RuntimeError, ValueError):
        return None
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(target, flags)
    except OSError:
        return None
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_FILE_BYTES:
            return None
        chunks: list[bytes] = []
        total = 0
        while total <= MAX_FILE_BYTES:
            chunk = os.read(descriptor, 64 * 1024)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        data = b"".join(chunks)[: MAX_FILE_BYTES + 1]
    except OSError:
        return None
    finally:
        os.close(descriptor)
    if len(data) > MAX_FILE_BYTES or b"\x00" in data[:8192]:
        return None
    return data.decode("utf-8", errors="replace")


def _replay(original: str, steps: list[dict[str, Any]]) -> str | None:
    """Apply the chain forward; a mismatch means the reverse was not exact."""

    text = original
    for step in steps:
        if step["action"] != "edit":
            return None
        old = step["old"]
        new = step["new"]
        if old is None or new is None:
            return None
        if step["replaceAll"]:
            return None
        if text.count(old) != 1:
            return None
        text = text.replace(old, new, 1)
    return text


def _original_text(current: str, steps: list[dict[str, Any]]) -> str | None:
    """Undo the edit chain, or return None when it cannot be reconstructed."""

    if steps[0]["action"] == "create":
        # A first Write/create means the file did not exist before the
        # session; its text before the session is the empty file. The
        # create's own body is not needed for the cumulative diff.
        return ""
    text = current
    for step in reversed(steps):
        if step["action"] != "edit":
            return None
        old = step["old"]
        new = step["new"]
        if old is None or new is None or not new:
            return None
        # `replace_all` has no way to tell which occurrences existed before
        # the edit; a reverse replacement can silently move an unrelated
        # occurrence. Leave such files to the per-edit fallback.
        if step["replaceAll"]:
            return None
        # The Edit tool only replaced a unique occurrence; if the current
        # file has none or several, the chain no longer describes it.
        if text.count(new) != 1:
            return None
        text = text.replace(new, old, 1)
    if _replay(text, steps) != current:
        return None
    return text


def _lines(text: str) -> list[str]:
    """Every line with its terminator; only a final unterminated line lacks one.

    Unlike the turn's line-count tokenizer (where the terminator is a property
    of the last line alone, so a final-newline change counts), a patch body
    needs each line's real ending.
    """

    if not text:
        return []
    lines = text.split("\n")
    final_newline = bool(lines) and lines[-1] == ""
    if final_newline:
        lines.pop()
        return [line + "\n" for line in lines]
    return [line + "\n" for line in lines[:-1]] + [lines[-1]]


def _line_ops(old: list[str], new: list[str]) -> list[tuple[str, str]] | None:
    """Minimal equal/delete/insert script, or None past the quadratic bound."""

    start = 0
    while start < len(old) and start < len(new) and old[start] == new[start]:
        start += 1
    end_old = len(old)
    end_new = len(new)
    while end_old > start and end_new > start and old[end_old - 1] == new[end_new - 1]:
        end_old -= 1
        end_new -= 1
    old_mid = old[start:end_old]
    new_mid = new[start:end_new]
    if (
        len(old_mid) * len(new_mid) > MAX_DIFF_CELLS
        or max(len(old_mid), len(new_mid)) > MAX_DIFF_LINES
    ):
        return None
    rows = len(old_mid) + 1
    cols = len(new_mid) + 1
    table = [array("I", [0]) * cols for _ in range(rows)]
    for i in range(1, rows):
        row = table[i]
        previous = table[i - 1]
        old_line = old_mid[i - 1]
        for j in range(1, cols):
            if old_line == new_mid[j - 1]:
                row[j] = previous[j - 1] + 1
            else:
                row[j] = previous[j] if previous[j] >= row[j - 1] else row[j - 1]
    changes: list[tuple[str, str]] = []
    i = len(old_mid)
    j = len(new_mid)
    while i > 0 or j > 0:
        if i > 0 and j > 0 and old_mid[i - 1] == new_mid[j - 1]:
            changes.append(("equal", old_mid[i - 1]))
            i -= 1
            j -= 1
        elif j > 0 and (i == 0 or table[i][j - 1] >= table[i - 1][j]):
            changes.append(("insert", new_mid[j - 1]))
            j -= 1
        else:
            changes.append(("delete", old_mid[i - 1]))
            i -= 1
    changes.reverse()
    return (
        [("equal", line) for line in old[:start]]
        + changes
        + [("equal", line) for line in old[end_old:]]
    )


def _body_line(prefix: str, token: str, *, marker: bool) -> list[str]:
    body = prefix + token
    if token.endswith("\n"):
        return [body]
    if not marker:
        return [body + "\n"]
    return [body + "\n", "\\ No newline at end of file\n"]


def _hunks(ops: list[tuple[str, str]]) -> list[list[tuple[int, int, str, str]]]:
    """Group ops into hunks with context, carrying line numbers per op."""

    numbered: list[tuple[str, str, int, int]] = []
    old_line = 1
    new_line = 1
    for kind, token in ops:
        numbered.append((kind, token, old_line, new_line))
        if kind in ("equal", "delete"):
            old_line += 1
        if kind in ("equal", "insert"):
            new_line += 1
    change_indexes = [index for index, (kind, _, _, _) in enumerate(numbered) if kind != "equal"]
    if not change_indexes:
        return []
    groups: list[list[tuple[str, str, int, int]]] = []
    start = max(0, change_indexes[0] - CONTEXT_LINES)
    last = change_indexes[0]
    for index in change_indexes[1:]:
        if index - last > CONTEXT_LINES * 2 + 1:
            end = min(len(numbered), last + CONTEXT_LINES + 1)
            groups.append(numbered[start:end])
            start = max(0, index - CONTEXT_LINES)
        last = index
    end = min(len(numbered), last + CONTEXT_LINES + 1)
    groups.append(numbered[start:end])
    return groups


def _patch(path: str, old_text: str, new_text: str) -> tuple[str, int, int] | None:
    ops = _line_ops(_lines(old_text), _lines(new_text))
    if ops is None:
        return None
    added = sum(1 for kind, _ in ops if kind == "insert")
    removed = sum(1 for kind, _ in ops if kind == "delete")
    if not added and not removed:
        return None
    status = "added" if not old_text else "deleted" if not new_text else "modified"
    lines = [f"diff --git a/{path} b/{path}\n"]
    if status == "added":
        lines.append("new file mode 100644\n")
    elif status == "deleted":
        lines.append("deleted file mode 100644\n")
    lines.append("--- /dev/null\n" if status == "added" else f"--- a/{path}\n")
    lines.append("+++ /dev/null\n" if status == "deleted" else f"+++ b/{path}\n")
    for hunk in _hunks(ops):
        old_start = hunk[0][2]
        new_start = hunk[0][3]
        old_count = sum(1 for kind, _, _, _ in hunk if kind != "insert")
        new_count = sum(1 for kind, _, _, _ in hunk if kind != "delete")
        # A pure insertion/deletion names the line before the affected range.
        old_header = old_start if old_count else max(0, old_start - 1)
        new_header = new_start if new_count else max(0, new_start - 1)
        lines.append(f"@@ -{old_header},{old_count} +{new_header},{new_count} @@\n")
        for kind, token, _, _ in hunk:
            if kind == "equal":
                # An unchanged final line without a newline still needs the
                # marker, or `git apply` rejects the patch.
                lines.extend(_body_line(" ", token, marker=True))
            elif kind == "delete":
                lines.extend(_body_line("-", token, marker=True))
            else:
                lines.extend(_body_line("+", token, marker=True))
    patch = "".join(lines)
    if len(patch) > MAX_PATCH_CHARS:
        patch = patch[:MAX_PATCH_CHARS]
    return patch, added, removed


class CumulativeDiffBackend:
    """The read-only non-git diff used when no repository owns the files."""

    async def diff(self, params: dict[str, Any]) -> dict[str, Any]:
        return await asyncio.to_thread(self._diff_sync, params)

    def _diff_sync(self, params: dict[str, Any]) -> dict[str, Any]:
        root = workspace_root(params)
        raw_files = params.get("files")
        if not isinstance(raw_files, list):
            return {"files": [], "fileCount": 0, "truncated": False}
        raw_max_files = params.get("maxFiles")
        max_files = (
            min(raw_max_files, MAX_FILES)
            if isinstance(raw_max_files, int) and not isinstance(raw_max_files, bool)
            and raw_max_files > 0
            else MAX_FILES
        )
        raw_max_bytes = params.get("maxBytes")
        max_bytes = (
            min(raw_max_bytes, MAX_TOTAL_BYTES)
            if isinstance(raw_max_bytes, int) and not isinstance(raw_max_bytes, bool)
            and raw_max_bytes > 0
            else MAX_TOTAL_BYTES
        )
        deadline = time.monotonic() + DEADLINE_SECONDS
        files: list[dict[str, Any]] = []
        truncated = len(raw_files) > max_files
        total = 0
        for entry in raw_files[:max_files]:
            if time.monotonic() > deadline:
                truncated = True
                break
            if not isinstance(entry, dict):
                continue
            path = entry.get("path")
            steps = _steps(entry.get("steps"))
            if not isinstance(path, str) or steps is None:
                continue
            current = _read_regular(root, path)
            if current is None:
                continue
            original = _original_text(current, steps)
            if original is None:
                continue
            built = _patch(path, original, current)
            if built is None:
                continue
            patch, added, removed = built
            if total + len(patch) > max_bytes:
                truncated = True
                break
            total += len(patch)
            files.append(
                {
                    "path": path,
                    "oldPath": None,
                    "status": "added"
                    if not original
                    else "deleted"
                    if not current
                    else "modified",
                    "added": added,
                    "removed": removed,
                    "binary": False,
                    "patch": patch,
                    "truncated": len(patch) >= MAX_PATCH_CHARS,
                }
            )
        return {
            "files": files,
            "fileCount": len(files),
            "truncated": truncated,
            "source": "cumulative",
        }

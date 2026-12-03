from __future__ import annotations

import re
from collections.abc import Iterable, Mapping
from dataclasses import dataclass
from typing import Any


@dataclass(frozen=True, slots=True)
class DiffCounts:
    added: int = 0
    removed: int = 0


@dataclass(frozen=True, slots=True)
class DiffStat:
    """One call's normalized diff contribution (official DiffStatContribution).

    ``counts`` carries exact line counts. ``uncounted`` means the call changed
    files but the counts are unknown, so a sum over it must not be presented as
    a complete total. ``skipped`` is the official "ignore this call" verdict
    (failed calls and Write-updates): it contributes nothing and does not make
    the total incomplete.
    """

    counts: DiffCounts | None = None
    uncounted: bool = False
    skipped: bool = False

    @classmethod
    def counted(cls, added: int, removed: int) -> DiffStat:
        return cls(counts=DiffCounts(max(0, added), max(0, removed)))

    @classmethod
    def unknown(cls) -> DiffStat:
        return cls(uncounted=True)

    @classmethod
    def ignore(cls) -> DiffStat:
        return cls(skipped=True)


def split_lines(text: str) -> list[str]:
    """Lines of a file body, without the empty line a final newline adds."""

    if not text:
        return []
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = normalized.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def content_line_count(text: str) -> int:
    return len(split_lines(text))


#: The LCS table is quadratic. An Edit that replaces two large, wholly
#: different blocks is rare and not worth stalling a turn over; past this many
#: remaining line pairs the call is reported uncounted.
MAX_DIFF_CELLS = 4_000_000


def _diff_lines(text: str) -> list[str]:
    """Lines with their line ending, so a final-newline/CRLF change counts.

    Git treats ``"a\\nb"`` and ``"a\\nb\\n"`` as different lines, and a
    CRLF-to-LF rewrite as a change of every line. Keeping the terminator on the
    token reproduces that without treating the final empty segment as a line.
    """

    if not text:
        return []
    lines = text.split("\n")
    has_final_newline = bool(lines) and lines[-1] == ""
    if has_final_newline:
        lines.pop()
    # Only the last line's terminator is a property of that line; marking
    # every line would count a whole file changed when just the final newline
    # differs.
    if has_final_newline and lines:
        lines[-1] += "\n"
    return lines


def diff_line_counts(old_text: str, new_text: str) -> DiffCounts | None:
    """Exact added/removed lines between two bodies (LCS edit distance).

    Used for Claude Edit/MultiEdit inputs, whose old/new strings are the whole
    truth of the call. A longest-common-subsequence table gives the minimal
    insert/delete count; ``SequenceMatcher`` does not guarantee a minimal
    script and disagreed with the DSH LCS on real edits. Returns None when the
    unaligned middle is too large to diff safely (the caller reports
    ``uncounted``).
    """

    old = _diff_lines(old_text)
    new = _diff_lines(new_text)
    if not old:
        return DiffCounts(added=len(new), removed=0)
    if not new:
        return DiffCounts(added=0, removed=len(old))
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
    if not old_mid:
        return DiffCounts(added=len(new_mid), removed=0)
    if not new_mid:
        return DiffCounts(added=0, removed=len(old_mid))
    if len(old_mid) * len(new_mid) > MAX_DIFF_CELLS:
        return None
    # Two rows of the LCS table; the middle is capped above.
    previous = [0] * (len(new_mid) + 1)
    current = [0] * (len(new_mid) + 1)
    for old_line in old_mid:
        for index, new_line in enumerate(new_mid, start=1):
            if old_line == new_line:
                current[index] = previous[index - 1] + 1
            else:
                current[index] = max(previous[index], current[index - 1])
        previous, current = current, previous
        current[:] = [0] * len(current)
    lcs = previous[-1]
    return DiffCounts(
        added=len(new_mid) - lcs,
        removed=len(old_mid) - lcs,
    )


_PATCH_FILE_HEADERS = ("+++ ", "--- ")


def patch_line_counts(patch: str) -> DiffCounts:
    """Count a unified diff's body lines; `+++`/`---` are headers only
    *outside* a hunk. Inside one they are ordinary content (a removed SQL
    comment renders as `--- ...`)."""

    added = 0
    removed = 0
    in_hunk = False
    for line in patch.split("\n"):
        if line.startswith("diff --git"):
            in_hunk = False
            continue
        if line.startswith("@@"):
            in_hunk = True
            continue
        if not in_hunk:
            if line.startswith(_PATCH_FILE_HEADERS) or line.startswith("index "):
                continue
        if line.startswith("+"):
            added += 1
        elif line.startswith("-"):
            removed += 1
    return DiffCounts(added=added, removed=removed)


def patch_hunks_line_counts(hunks: Any) -> DiffCounts | None:
    """Count a Claude ``structuredPatch`` (list of hunks with prefixed lines)."""

    if not isinstance(hunks, list):
        return None
    added = 0
    removed = 0
    for hunk in hunks:
        if not isinstance(hunk, Mapping):
            continue
        lines = hunk.get("lines")
        if not isinstance(lines, list):
            continue
        for line in lines:
            # Hunk `lines` are pure body lines; a line starting `+++` is an
            # added line whose content begins with `++`.
            if not isinstance(line, str):
                continue
            if line.startswith("+"):
                added += 1
            elif line.startswith("-"):
                removed += 1
    return DiffCounts(added=added, removed=removed)


def line_stat_payload(stat: DiffStat | None) -> dict[str, Any] | None:
    """The wire ``lineStat`` object, or None when the call is not countable."""

    if stat is None:
        return None
    if stat.counts is not None:
        return {
            "addedLineCount": stat.counts.added,
            "removedLineCount": stat.counts.removed,
        }
    if stat.skipped:
        return {"skipped": True}
    return {"uncounted": True}


def sum_line_stats(stats: Iterable[DiffStat]) -> DiffStat | None:
    """Sum a call's files: any unknown file makes the call's total unknown."""

    added = 0
    removed = 0
    found = False
    for stat in stats:
        if stat.uncounted:
            return DiffStat.unknown()
        if stat.skipped:
            continue
        if stat.counts is not None:
            added += stat.counts.added
            removed += stat.counts.removed
            found = True
    if not found:
        return None
    return DiffStat.counted(added, removed)


def merge_line_stats(*stats: DiffStat | None) -> DiffStat | None:
    return sum_line_stats(stat for stat in stats if stat is not None)


# MARK: - Codex apply_patch

_APPLY_PATCH_ADD = "*** Add File: "
_APPLY_PATCH_UPDATE = "*** Update File: "
_APPLY_PATCH_DELETE = "*** Delete File: "
_APPLY_PATCH_MOVE = "*** Move to:"


@dataclass(frozen=True, slots=True)
class FilePatchChange:
    path: str
    action: str
    added: int = 0
    removed: int = 0
    counted: bool = True
    diff: str | None = None

    def to_mapping(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "path": self.path,
            "action": self.action,
            "kind": self.action,
        }
        if self.counted:
            payload["addedLineCount"] = self.added
            payload["removedLineCount"] = self.removed
        if self.diff:
            payload["diff"] = self.diff
        return payload

    def line_stat(self) -> DiffStat:
        if not self.counted:
            return DiffStat.unknown()
        return DiffStat.counted(self.added, self.removed)


def apply_patch_changes(patch: str) -> tuple[FilePatchChange, ...]:
    """Parse Codex's ``*** Begin Patch`` format into per-file line counts."""

    if not isinstance(patch, str) or "***" not in patch:
        return ()
    changes: list[FilePatchChange] = []
    path: str | None = None
    action = "update"
    added = 0
    removed = 0
    counted = True
    body: list[str] = []

    def flush() -> None:
        nonlocal path, action, added, removed, counted, body
        if path is None:
            return
        changes.append(
            FilePatchChange(
                path=path,
                action=action,
                added=added,
                removed=removed,
                counted=counted,
                diff="\n".join(body) if body else None,
            )
        )
        path = None
        added = 0
        removed = 0
        counted = True
        body = []

    for line in patch.splitlines():
        if line.startswith(_APPLY_PATCH_ADD):
            flush()
            path = line[len(_APPLY_PATCH_ADD) :].strip()
            action = "add"
            continue
        if line.startswith(_APPLY_PATCH_UPDATE):
            flush()
            path = line[len(_APPLY_PATCH_UPDATE) :].strip()
            action = "update"
            continue
        if line.startswith(_APPLY_PATCH_DELETE):
            flush()
            path = line[len(_APPLY_PATCH_DELETE) :].strip()
            action = "delete"
            # The delete section carries no body, so the removed line count is
            # not in the patch. The file still changed; the call is uncounted.
            counted = False
            continue
        if line.startswith(_APPLY_PATCH_MOVE):
            continue
        if path is None:
            continue
        if line.startswith("@@"):
            continue
        if action == "add":
            if line.startswith("+"):
                added += 1
                body.append(line)
            continue
        if action == "update":
            if line.startswith("+"):
                added += 1
                body.append(line)
            elif line.startswith("-"):
                removed += 1
                body.append(line)
            elif line.startswith(" "):
                body.append(line)
            continue
    flush()
    return tuple(changes)


def patch_text_from_input(value: Any) -> str | None:
    """Find the ``*** Begin Patch`` text inside a Codex tool argument."""

    if isinstance(value, str):
        if "*** Begin Patch" in value or "*** Update File" in value:
            return value
        return None
    if isinstance(value, Mapping):
        for key in ("input", "patch", "content", "arguments"):
            candidate = value.get(key)
            if isinstance(candidate, str) and (
                "*** Begin Patch" in candidate or "*** Update File" in candidate
            ):
                return candidate
            if isinstance(candidate, Mapping):
                nested = patch_text_from_input(candidate)
                if nested is not None:
                    return nested
    return None


# MARK: - Generic changes list


def change_counts(change: Mapping[str, Any]) -> DiffStat:
    """Line contribution of one ``changes[]`` entry.

    Accepts the shapes the runtimes already publish: an explicit patch
    (``diff``/``patch``) or a whole body for an add (``content``).
    """

    kind = change.get("kind")
    kind_type = kind.get("type") if isinstance(kind, Mapping) else kind
    action = str(
        change.get("action") or kind_type or change.get("type") or ""
    ).lower()
    explicit_added = _int(change.get("addedLineCount"))
    explicit_removed = _int(change.get("removedLineCount"))
    if explicit_added is not None or explicit_removed is not None:
        return DiffStat.counted(explicit_added or 0, explicit_removed or 0)

    text = change.get("diff")
    if not isinstance(text, str):
        text = change.get("patch")
    if isinstance(text, str) and text:
        if _looks_like_patch(text):
            return DiffStat(counts=patch_line_counts(text))
        if action in {"add", "added", "create", "created", "new"}:
            return DiffStat.counted(content_line_count(text), 0)
        if action in {"delete", "deleted", "remove", "removed"}:
            return DiffStat.counted(0, content_line_count(text))
        return DiffStat.unknown()

    content = change.get("content")
    if isinstance(content, str):
        if action in {"add", "added", "create", "created", "new"}:
            return DiffStat.counted(content_line_count(content), 0)
        return DiffStat.unknown()
    return DiffStat.unknown()


def changes_line_stat(changes: Any) -> DiffStat | None:
    """Aggregate a ``changes`` list (or path→change mapping) into one stat."""

    entries: list[Mapping[str, Any]] = []
    if isinstance(changes, Mapping):
        for path, value in changes.items():
            if isinstance(path, str) and isinstance(value, Mapping):
                entries.append({"path": path, **value})
    elif isinstance(changes, list | tuple):
        entries = [item for item in changes if isinstance(item, Mapping)]
    if not entries:
        return None
    return sum_line_stats(change_counts(entry) for entry in entries)


#: A real hunk header, not a content line that happens to start with `@@`.
_HUNK_HEADER_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+\d+(?:,\d+)? @@")


def _looks_like_patch(text: str) -> bool:
    for line in text.split("\n"):
        if line.startswith("diff --git") or _HUNK_HEADER_RE.match(line):
            return True
    return False


def _int(value: Any) -> int | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    return None

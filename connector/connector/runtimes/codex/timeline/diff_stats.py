"""Codex's DiffStatContribution.

Codex publishes file changes two ways: a freeform ``apply_patch`` call whose
argument is the ``*** Begin Patch`` text, and native ``fileChange`` items whose
``changes`` map carries a diff or the new body. Both are projected into the same
per-file counts; anything the wire does not prove is ``uncounted``.
"""

from __future__ import annotations

from collections.abc import Mapping
from typing import Any

from connector.changes import (
    DiffStat,
    apply_patch_changes,
    change_counts,
    changes_line_stat,
    line_stat_payload,
    patch_line_counts,
    patch_text_from_input,
    sum_line_stats,
)

CODEX_FILE_CHANGE_TOOLS = frozenset({"apply_patch", "file_change"})


def codex_custom_tool_content(tool_name: str, tool_input: Any) -> dict[str, Any] | None:
    """The normalized content for an apply_patch-style custom call."""

    if tool_name not in CODEX_FILE_CHANGE_TOOLS:
        return None
    patch = patch_text_from_input(tool_input)
    parsed = apply_patch_changes(patch) if patch is not None else ()
    if not parsed:
        return {
            "kind": "file_change",
            "tool": tool_name,
            "changes": tool_input,
            "lineStat": {"uncounted": True},
        }
    changes = [change.to_mapping() for change in parsed]
    stat = sum_line_stats(change.line_stat() for change in parsed)
    payload = line_stat_payload(stat) or {"uncounted": True}
    return {
        "kind": "file_change",
        "tool": tool_name,
        "changes": changes,
        "lineStat": payload,
    }


def codex_file_change_stat(
    *,
    changes: Any,
    patch: Any,
    action: str | None,
) -> DiffStat:
    """One native ``fileChange`` item's contribution."""

    if isinstance(patch, str) and patch:
        counts = patch_line_counts(patch)
        if counts.added or counts.removed:
            # `item/fileChange/patchUpdated` sends a patch fragment with no
            # hunk header; its +/- prefixes are still the contribution.
            return DiffStat(counts=counts)
        if _looks_like_patch(patch) or (action or "").lower() in {
            "add",
            "create",
            "created",
            "new",
        }:
            return change_counts({"action": action, "content": patch})
    stat = changes_line_stat(changes)
    if stat is not None:
        return stat
    return DiffStat.unknown()


def annotate_changes(value: Any) -> Any:
    """Add per-file counts to a changes map/list when they are provable."""

    if isinstance(value, Mapping):
        annotated: dict[str, Any] = {}
        for path, change in value.items():
            if not isinstance(path, str) or not isinstance(change, Mapping):
                annotated[str(path)] = change
                continue
            entry = {"path": path, **dict(change)}
            stat = change_counts(entry)
            if stat.counts is not None:
                entry["addedLineCount"] = stat.counts.added
                entry["removedLineCount"] = stat.counts.removed
            annotated[path] = entry
        return annotated
    if isinstance(value, list | tuple):
        annotated_list: list[Any] = []
        for change in value:
            if not isinstance(change, Mapping):
                annotated_list.append(change)
                continue
            entry = dict(change)
            stat = change_counts(entry)
            if stat.counts is not None:
                entry["addedLineCount"] = stat.counts.added
                entry["removedLineCount"] = stat.counts.removed
            annotated_list.append(entry)
        return annotated_list
    return value


def _looks_like_patch(text: str) -> bool:
    for line in text.split("\n"):
        if line.startswith(("@@", "diff --git")):
            return True
        if line.startswith("--- ") and "+++ " in text:
            return True
    return False

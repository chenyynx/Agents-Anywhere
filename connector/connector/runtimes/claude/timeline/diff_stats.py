"""Claude's DiffStatContribution.

Claude's file tools carry the full before/after text in the call input, and the
transcript's ``toolUseResult`` adds the authoritative ``structuredPatch`` plus
the Write's create/update kind. The projector uses the patch when it is there,
falls back to a line diff of the input, and reports ``uncounted`` whenever the
result cannot be proven (a ``replace_all`` edit still running, a Write whose
kind is unknown, a notebook edit).
"""

from __future__ import annotations

from collections.abc import Mapping
from typing import Any

from connector.changes import (
    DiffStat,
    content_line_count,
    diff_line_counts,
    patch_hunks_line_counts,
    sum_line_stats,
)

CLAUDE_FILE_CHANGE_TOOLS = frozenset({"Edit", "Write", "MultiEdit", "NotebookEdit"})


def claude_call_stat(tool_name: str, tool_input: Mapping[str, Any]) -> DiffStat | None:
    """The contribution visible at tool_use time (before the result lands)."""

    if tool_name == "Edit":
        if tool_input.get("replace_all") is True:
            # One replacement is visible in the input, but the call replaces
            # every occurrence; the true count needs the file or the patch.
            return DiffStat.unknown()
        counts = diff_line_counts(
            _string(tool_input.get("old_string")),
            _string(tool_input.get("new_string")),
        )
        return DiffStat(counts=counts) if counts is not None else DiffStat.unknown()
    if tool_name == "MultiEdit":
        edits = tool_input.get("edits")
        if not isinstance(edits, list):
            return DiffStat.unknown()
        stats: list[DiffStat] = []
        for edit in edits:
            if not isinstance(edit, Mapping) or edit.get("replace_all") is True:
                return DiffStat.unknown()
            counts = diff_line_counts(
                _string(edit.get("old_string")),
                _string(edit.get("new_string")),
            )
            if counts is None:
                return DiffStat.unknown()
            stats.append(DiffStat(counts=counts))
        return sum_line_stats(stats) or DiffStat.counted(0, 0)
    if tool_name == "Write":
        content = _string(tool_input.get("content"))
        if not content:
            return DiffStat.counted(0, 0)
        # A brand-new file is the common Write; an overwrite is corrected from
        # the result's structuredPatch/kind before the row settles.
        return DiffStat.counted(content_line_count(content), 0)
    if tool_name == "NotebookEdit":
        return DiffStat.unknown()
    return None


def claude_result_stat(
    tool_name: str,
    tool_input: Mapping[str, Any],
    details: Mapping[str, Any],
    output: str,
    *,
    is_error: bool,
) -> DiffStat | None:
    """The authoritative contribution once the tool result is known."""

    if not isinstance(details, Mapping):
        details = {}
    if is_error:
        # Failed calls are skipped by the official aggregation: the patch did
        # not land, so its attempted lines are not a change.
        return DiffStat.ignore()

    kind = _string(details.get("type"))
    hunks = details.get("structuredPatch")
    if isinstance(hunks, list):
        if tool_name == "Write":
            if kind == "update":
                # Official `fileWriteKind == update` skip: the replacement
                # diff re-counts lines earlier calls in the same turn already
                # contributed, and the official span aggregation ignores it.
                return DiffStat.ignore()
            if kind == "create":
                return DiffStat.counted(
                    content_line_count(_write_content(details, tool_input)), 0
                )
        counts = patch_hunks_line_counts(hunks)
        if counts is not None:
            return DiffStat(counts=counts)

    if kind == "create":
        return DiffStat.counted(
            content_line_count(_write_content(details, tool_input)), 0
        )
    if kind == "update":
        return DiffStat.ignore()

    if tool_name == "Write":
        write_kind = _write_kind_from_output(output)
        if write_kind == "update":
            return DiffStat.ignore()
        if write_kind == "create":
            return DiffStat.counted(
                content_line_count(_write_content(details, tool_input)), 0
            )
        # A Write result that names neither is not evidence of a create; do
        # not publish the provisional all-lines-added count as fact.
        return DiffStat.unknown()
    if tool_name == "NotebookEdit":
        return DiffStat.unknown()
    return None


def _write_content(details: Mapping[str, Any], tool_input: Mapping[str, Any]) -> str:
    content = details.get("content")
    if isinstance(content, str):
        return content
    return _string(tool_input.get("content"))


def _write_kind_from_output(output: str) -> str | None:
    text = output.lower()
    if "has been updated" in text or "file updated" in text:
        return "update"
    if "created successfully" in text or "file created" in text:
        return "create"
    return None


def _string(value: Any) -> str:
    return value if isinstance(value, str) else ""

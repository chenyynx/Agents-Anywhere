"""Runtime-independent turn diff statistics.

Every runtime projects its own tool events into the same two wire shapes:

* ``changes`` — the per-file change list the timeline already carries;
* ``lineStat`` — the normalized contribution of one call.

``lineStat`` is either a pair of line counts, ``{"uncounted": true}`` when the
call changed files but the line counts cannot be known, or
``{"skipped": true}`` for a call the official aggregation deliberately ignores
(a failed call, or a Write that replaced an existing file).
"""

from connector.changes.stats import (
    DiffCounts,
    DiffStat,
    apply_patch_changes,
    change_counts,
    changes_line_stat,
    content_line_count,
    diff_line_counts,
    line_stat_payload,
    merge_line_stats,
    patch_hunks_line_counts,
    patch_line_counts,
    patch_text_from_input,
    sum_line_stats,
)

__all__ = [
    "DiffCounts",
    "DiffStat",
    "apply_patch_changes",
    "change_counts",
    "changes_line_stat",
    "content_line_count",
    "diff_line_counts",
    "line_stat_payload",
    "merge_line_stats",
    "patch_hunks_line_counts",
    "patch_line_counts",
    "patch_text_from_input",
    "sum_line_stats",
]

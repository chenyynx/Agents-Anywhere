from __future__ import annotations

import json

from connector.changes import (
    DiffCounts,
    apply_patch_changes,
    content_line_count,
    diff_line_counts,
    line_stat_payload,
    patch_hunks_line_counts,
    patch_line_counts,
)
from connector.runtimes.claude.timeline.diff_stats import (
    claude_call_stat,
    claude_result_stat,
)
from connector.runtimes.claude.timeline.messages import (
    ClaudeMessageProjector,
    ClaudeToolBlock,
    _tool_call_content,
    _tool_result_content,
)
from connector.runtimes.claude.domain.session import ClaudeSession
from connector.runtimes.claude.sessions.subagent_oracle import scan_raw_transcript
from connector.runtimes.codex.timeline.diff_stats import (
    codex_custom_tool_content,
    codex_file_change_stat,
)


def test_diff_counts_measure_changed_lines_not_whole_blocks() -> None:
    assert diff_line_counts("a\nb\nc", "a\nB\nc") == DiffCounts(added=1, removed=1)
    assert diff_line_counts("", "a\nb\n") == DiffCounts(added=2, removed=0)
    assert diff_line_counts("a\nb\n", "") == DiffCounts(added=0, removed=2)
    assert diff_line_counts("a\nb", "a\nb") == DiffCounts()


def test_an_oversized_diff_is_uncounted_instead_of_stalling(monkeypatch) -> None:
    monkeypatch.setattr("connector.changes.stats.MAX_DIFF_CELLS", 4)
    assert diff_line_counts("a\nb\nc", "x\ny\nz") is None


def test_content_line_count_drops_the_final_newline_line() -> None:
    assert content_line_count("a\nb\n") == 2
    assert content_line_count("a\nb") == 2
    assert content_line_count("") == 0


def test_patch_counts_never_count_file_headers() -> None:
    patch = "--- a/x\n+++ b/x\n@@ -1 +1,2 @@\n-old\n+new\n+more"
    assert patch_line_counts(patch) == DiffCounts(added=2, removed=1)


def test_structured_patch_hunks_count_only_prefixed_body_lines() -> None:
    hunks = [
        {"lines": [" context", "-old", "+new"]},
        {"lines": ["+another"]},
    ]
    assert patch_hunks_line_counts(hunks) == DiffCounts(added=2, removed=1)
    assert patch_hunks_line_counts(None) is None


def test_apply_patch_parses_update_add_delete_and_move() -> None:
    patch = """*** Begin Patch
*** Update File: src/a.py
@@
-old
+new
*** Move to: src/b.py
*** Add File: src/c.py
+one
+two
*** Delete File: src/d.py
*** End Patch"""
    changes = apply_patch_changes(patch)
    assert [(c.path, c.action, c.added, c.removed, c.counted) for c in changes] == [
        ("src/a.py", "update", 1, 1, True),
        ("src/c.py", "add", 2, 0, True),
        ("src/d.py", "delete", 0, 0, False),
    ]


def test_codex_apply_patch_call_becomes_a_changes_list_with_stats() -> None:
    content = codex_custom_tool_content(
        "apply_patch",
        {
            "input": (
                "*** Begin Patch\n"
                "*** Update File: a.py\n"
                "@@\n"
                "-old\n"
                "+new\n"
                "*** End Patch"
            )
        },
    )
    assert content is not None
    assert content["kind"] == "file_change"
    assert content["lineStat"] == {"addedLineCount": 1, "removedLineCount": 1}
    assert content["changes"][0]["path"] == "a.py"
    assert content["changes"][0]["addedLineCount"] == 1


def test_codex_unparseable_patch_is_uncounted_not_zero() -> None:
    content = codex_custom_tool_content("apply_patch", "not a patch")
    assert content is not None
    assert content["lineStat"] == {"uncounted": True}


def test_codex_native_file_change_counts_a_patch_and_an_added_body() -> None:
    patch_stat = codex_file_change_stat(
        changes={"a.py": {"action": "update", "diff": "@@ -1,1 +1,3 @@\n-a\n+b\n+c"}},
        patch=None,
        action="update",
    )
    assert patch_stat.counts == DiffCounts(added=2, removed=1)

    add_stat = codex_file_change_stat(
        changes={"a.py": {"action": "add", "content": "one\ntwo\n"}},
        patch=None,
        action="add",
    )
    assert add_stat.counts == DiffCounts(added=2, removed=0)

    unknown = codex_file_change_stat(
        changes={"a.py": {"action": "update"}},
        patch=None,
        action="update",
    )
    assert unknown.uncounted is True


def test_claude_edit_counts_the_replacement_not_the_whole_strings() -> None:
    stat = claude_call_stat(
        "Edit",
        {"old_string": "a\nb\nc", "new_string": "a\nB\nc"},
    )
    assert stat is not None
    assert stat.counts == DiffCounts(added=1, removed=1)


def test_claude_replace_all_and_notebook_are_uncounted() -> None:
    replace_all = claude_call_stat(
        "Edit",
        {"old_string": "a", "new_string": "b", "replace_all": True},
    )
    notebook = claude_call_stat("NotebookEdit", {"notebook_path": "n.ipynb"})
    assert replace_all is not None and replace_all.uncounted is True
    assert notebook is not None and notebook.uncounted is True


def test_claude_multi_edit_sums_each_replacement() -> None:
    stat = claude_call_stat(
        "MultiEdit",
        {
            "edits": [
                {"old_string": "a", "new_string": "b"},
                {"old_string": "x\ny", "new_string": "x"},
            ]
        },
    )
    assert stat is not None
    assert stat.counts == DiffCounts(added=1, removed=2)


def test_claude_write_update_is_skipped_like_the_official_span_logic() -> None:
    stat = claude_result_stat(
        "Write",
        {"file_path": "/tmp/a.py", "content": "new body\n"},
        {"type": "update", "structuredPatch": [{"lines": ["-old", "+new body"]}]},
        "The file /tmp/a.py has been updated successfully.",
        is_error=False,
    )
    assert stat is not None
    assert stat.skipped is True
    assert line_stat_payload(stat) == {"skipped": True}


def test_claude_write_create_and_edit_patch_are_counted() -> None:
    create = claude_result_stat(
        "Write",
        {"file_path": "/tmp/new.py", "content": "a\nb\n"},
        {"type": "create", "content": "a\nb\n", "structuredPatch": []},
        "File created successfully at: /tmp/new.py",
        is_error=False,
    )
    assert create is not None
    assert create.counts == DiffCounts(added=2, removed=0)

    edit = claude_result_stat(
        "Edit",
        {"old_string": "a", "new_string": "b"},
        {"structuredPatch": [{"lines": [" ctx", "-a", "+b", "+c"]}]},
        "updated",
        is_error=False,
    )
    assert edit is not None
    assert edit.counts == DiffCounts(added=2, removed=1)


def test_claude_write_with_unknown_kind_is_not_published_as_all_added() -> None:
    stat = claude_result_stat(
        "Write",
        {"file_path": "/tmp/a.py", "content": "a\nb\n"},
        {},
        "done",
        is_error=False,
    )
    assert stat is not None
    assert stat.uncounted is True


def test_claude_call_content_carries_line_stat() -> None:
    call = ClaudeToolBlock(
        block_type="tool_use",
        tool_use_id="tool-1",
        tool_name="Edit",
        tool_input={"file_path": "/tmp/a.py", "old_string": "a", "new_string": "b"},
    )
    content = _tool_call_content(call).to_mapping()
    assert content["kind"] == "file_change"
    assert content["lineStat"] == {"addedLineCount": 1, "removedLineCount": 1}


def test_projector_keeps_the_result_stat_on_the_settled_row() -> None:
    session = ClaudeSession(session_id="s", external_session_id="ext")
    projector = ClaudeMessageProjector()
    call = ClaudeToolBlock(
        block_type="tool_use",
        tool_use_id="tool-1",
        tool_name="Edit",
        tool_input={"file_path": "/tmp/a.py", "old_string": "a", "new_string": "b"},
    )
    running = projector.tool_item(session, "turn-1", call)
    assert running.content["lineStat"] == {
        "addedLineCount": 1,
        "removedLineCount": 1,
    }

    result = ClaudeToolBlock(
        block_type="tool_result",
        tool_use_id="tool-1",
        tool_result="The file /tmp/a.py has been updated successfully.",
        tool_result_metadata={
            "structuredPatch": [{"lines": [" context", "-a", "+b", "+c"]}]
        },
    )
    settled = projector.tool_item(session, "turn-1", result)
    assert settled.status == "done"
    assert settled.content["lineStat"] == {
        "addedLineCount": 2,
        "removedLineCount": 1,
    }


def test_projector_uses_the_history_map_when_the_frame_drops_tool_use_result() -> None:
    session = ClaudeSession(session_id="s", external_session_id="ext")
    projector = ClaudeMessageProjector(
        tool_result_metadata={
            "tool-1": {
                "type": "update",
                "structuredPatch": [{"lines": ["-old", "+new"]}],
            }
        }
    )
    call = ClaudeToolBlock(
        block_type="tool_use",
        tool_use_id="tool-1",
        tool_name="Write",
        tool_input={"file_path": "/tmp/a.py", "content": "a\nb\n"},
    )
    projector.tool_item(session, "turn-1", call)
    result = ClaudeToolBlock(
        block_type="tool_result",
        tool_use_id="tool-1",
        tool_result="The file /tmp/a.py has been updated successfully.",
    )
    settled = projector.tool_item(session, "turn-1", result)
    assert settled.content["lineStat"] == {"skipped": True}


def test_raw_scan_keeps_the_diff_fields_for_history_rebuilds() -> None:
    row = {
        "type": "user",
        "uuid": "result-row",
        "message": {
            "role": "user",
            "content": [
                {"type": "tool_result", "tool_use_id": "tool-1", "content": "updated"}
            ],
        },
        "toolUseResult": {
            "type": "update",
            "structuredPatch": [{"lines": ["-old", "+new"]}],
            "originalFile": "the whole old body",
        },
    }
    scan = scan_raw_transcript((json.dumps(row),))
    assert scan.tool_result_metadata["tool-1"] == {
        "type": "update",
        "structuredPatch": [{"lines": ["-old", "+new"]}],
    }


def test_claude_result_content_overrides_the_provisional_write_count() -> None:
    call = ClaudeToolBlock(
        block_type="tool_use",
        tool_use_id="tool-1",
        tool_name="Write",
        tool_input={"file_path": "/tmp/a.py", "content": "a\nb\n"},
    )
    result = ClaudeToolBlock(
        block_type="tool_result",
        tool_use_id="tool-1",
        tool_result="The file /tmp/a.py has been updated successfully.",
        tool_result_metadata={
            "type": "update",
            "structuredPatch": [{"lines": ["-old", "+a", "+b"]}],
        },
    )
    content = _tool_result_content(result, call).to_mapping()
    assert content["lineStat"] == {"skipped": True}


def test_codex_typed_file_change_unwraps_the_root_model_kind() -> None:
    from openai_codex.generated import v2_all
    from connector.runtimes.codex.timeline.typed_events import file_update_change_mapping

    add = v2_all.FileUpdateChange(
        path="src/new.py",
        diff="one\ntwo\n",
        kind=v2_all.PatchChangeKind(v2_all.AddPatchChangeKind(type="add")),
    )
    mapping = file_update_change_mapping(add)
    assert mapping["action"] == "add"
    stat = codex_file_change_stat(
        changes={"src/new.py": mapping}, patch=None, action="unknown"
    )
    assert stat.counts == DiffCounts(added=2, removed=0)

    delete = v2_all.FileUpdateChange(
        path="src/gone.py",
        diff="old1\nold2\nold3\n",
        kind=v2_all.PatchChangeKind(v2_all.DeletePatchChangeKind(type="delete")),
    )
    mapping = file_update_change_mapping(delete)
    assert mapping["action"] == "delete"
    stat = codex_file_change_stat(
        changes={"src/gone.py": mapping}, patch=None, action="unknown"
    )
    assert stat.counts == DiffCounts(added=0, removed=3)


def test_final_newline_and_crlf_changes_are_real_lines() -> None:
    # Git counts the missing final newline and a CRLF->LF rewrite as changes.
    assert diff_line_counts("a\nb", "a\nb\n") == DiffCounts(added=1, removed=1)
    assert diff_line_counts("a\r\nb\r\n", "a\nb\n") == DiffCounts(added=2, removed=2)


def test_patch_counting_keeps_header_lookalike_content_inside_a_hunk() -> None:
    patch = (
        "diff --git a/h b/h\n"
        "--- a/h\n"
        "+++ b/h\n"
        "@@ -1,2 +1,3 @@\n"
        " keep\n"
        "--- old comment\n"
        "+++ plus\n"
        "+++ second\n"
    )
    assert patch_line_counts(patch) == DiffCounts(added=2, removed=1)
    assert patch_hunks_line_counts([{"lines": ["--- old", "+++ plus"]}]) == DiffCounts(
        added=1, removed=1
    )


def test_a_synthetic_edit_result_never_publishes_the_call_estimate() -> None:
    call = ClaudeToolBlock(
        block_type="tool_use",
        tool_use_id="tool-1",
        tool_name="Edit",
        tool_input={"file_path": "/tmp/a.py", "old_string": "a", "new_string": "b"},
    )
    result = ClaudeToolBlock(
        block_type="tool_result",
        tool_use_id="tool-1",
        tool_result=None,
        is_synthetic=True,
    )
    content = _tool_result_content(result, call).to_mapping()
    assert content["lineStat"] == {"uncounted": True}

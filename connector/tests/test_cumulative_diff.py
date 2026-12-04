from __future__ import annotations

import os
import subprocess
from pathlib import Path

from connector.local.cumulative_diff import CumulativeDiffBackend
from connector.server.local_rpc import LocalRpcHandler


def _run(root: Path, files: list[dict]) -> dict:
    return CumulativeDiffBackend()._diff_sync({"root": str(root), "files": files})


def _file(result: dict, path: str = "note.md") -> dict:
    return next(item for item in result["files"] if item["path"] == path)


def test_one_edit_is_a_cumulative_diff(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("two\n")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [{"action": "edit", "old": "one\n", "new": "two\n"}],
            }
        ],
    )

    file = _file(result)
    assert file["status"] == "modified"
    assert (file["added"], file["removed"]) == (1, 1)
    assert "-one" in file["patch"] and "+two" in file["patch"]
    assert file["patch"].startswith("diff --git a/note.md b/note.md\n")


def test_three_edits_collapse_to_one_patch(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("a\nBB\nC\n")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [
                    {"action": "edit", "old": "b\n", "new": "B\n"},
                    {"action": "edit", "old": "B\n", "new": "BB\n"},
                    {"action": "edit", "old": "c\n", "new": "C\n"},
                ],
            }
        ],
    )

    file = _file(result)
    assert (file["added"], file["removed"]) == (2, 2)
    assert "+BB" in file["patch"] and "-b" in file["patch"]
    assert "+C" in file["patch"] and "-c" in file["patch"]
    assert sum(1 for line in file["patch"].splitlines() if line.startswith("@@")) == 1


def test_create_then_edit_is_an_added_file(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("hello\nthere\n")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [
                    {"action": "create"},
                    {"action": "edit", "old": "world\n", "new": "there\n"},
                ],
            }
        ],
    )

    file = _file(result)
    assert file["status"] == "added"
    assert (file["added"], file["removed"]) == (2, 0)
    assert "--- /dev/null" in file["patch"]
    assert "@@ -0,0 +1,2 @@" in file["patch"]
    assert "+hello" in file["patch"] and "+there" in file["patch"]


def test_replace_all_is_left_to_the_fallback(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("y\ny\n")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [
                    {
                        "action": "edit",
                        "old": "x\n",
                        "new": "y\n",
                        "replaceAll": True,
                    }
                ],
            }
        ],
    )

    # Reversing a replace-all cannot tell which occurrences existed before
    # the edit; the server's per-edit patches are the safe answer.
    assert result["files"] == []


def test_an_ambiguous_snippet_is_left_to_the_fallback(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("y\ny\n")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [{"action": "edit", "old": "x\n", "new": "y\n"}],
            }
        ],
    )

    assert result["files"] == []


def test_an_overlong_chain_is_left_to_the_fallback(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("x\n")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [
                    {"action": "edit", "old": "x\n", "new": "x\n"}
                    for _ in range(201)
                ],
            }
        ],
    )

    assert result["files"] == []


def test_an_unsupported_step_drops_the_file(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("new\n")
    result = _run(
        tmp_path,
        [{"path": "note.md", "steps": [{"action": "delete"}]}],
    )

    assert result["files"] == []


def test_paths_outside_the_workspace_are_ignored(tmp_path: Path) -> None:
    root = tmp_path / "root"
    root.mkdir()
    outside = tmp_path / "outside.md"
    outside.write_text("two\n")
    result = _run(
        root,
        [
            {
                "path": str(outside),
                "steps": [{"action": "edit", "old": "one\n", "new": "two\n"}],
            }
        ],
    )

    assert result["files"] == []


def test_symlinks_and_parent_paths_cannot_escape_the_workspace(
    tmp_path: Path,
) -> None:
    root = tmp_path / "root"
    root.mkdir()
    outside = tmp_path / "outside.md"
    outside.write_text("two\n")
    (root / "link.md").symlink_to(outside)
    result = _run(
        root,
        [
            {
                "path": "link.md",
                "steps": [{"action": "edit", "old": "one\n", "new": "two\n"}],
            },
            {
                "path": "../outside.md",
                "steps": [{"action": "edit", "old": "one\n", "new": "two\n"}],
            },
        ],
    )

    assert result["files"] == []


def test_missing_files_are_skipped(tmp_path: Path) -> None:
    result = _run(
        tmp_path,
        [
            {
                "path": "missing.md",
                "steps": [{"action": "edit", "old": "one\n", "new": "two\n"}],
            }
        ],
    )

    assert result["files"] == []


def test_a_fifo_is_never_read(tmp_path: Path) -> None:
    pipe = tmp_path / "pipe"
    os.mkfifo(pipe)
    result = _run(
        tmp_path,
        [
            {
                "path": "pipe",
                "steps": [{"action": "edit", "old": "one\n", "new": "two\n"}],
            }
        ],
    )

    assert result["files"] == []


def test_a_missing_final_newline_is_marked(tmp_path: Path) -> None:
    (tmp_path / "note.md").write_text("b")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [{"action": "edit", "old": "a", "new": "b"}],
            }
        ],
    )

    file = _file(result)
    assert (file["added"], file["removed"]) == (1, 1)
    assert "\\ No newline at end of file" in file["patch"]


def test_a_context_line_without_a_final_newline_gets_the_marker(
    tmp_path: Path,
) -> None:
    (tmp_path / "note.md").write_text("a\nc")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [{"action": "edit", "old": "b", "new": "c"}],
            }
        ],
    )

    file = _file(result)
    assert "\\ No newline at end of file" in file["patch"]


def test_an_inexact_reverse_is_rejected_by_replay(tmp_path: Path) -> None:
    # Reversing `y -> x` gives "x\nx x"; replaying `x -> y` now sees two
    # `x\n` lines and cannot reproduce the current file, so the chain must be
    # left to the fallback.
    (tmp_path / "note.md").write_text("x\nx y\n")
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [{"action": "edit", "old": "x\n", "new": "y\n"}],
            }
        ],
    )

    assert result["files"] == []


def test_a_generated_patch_applies_to_the_original_file(tmp_path: Path) -> None:
    original = "a\nb"
    current = "a\nc"
    (tmp_path / "note.md").write_text(current)
    result = _run(
        tmp_path,
        [
            {
                "path": "note.md",
                "steps": [{"action": "edit", "old": "b", "new": "c"}],
            }
        ],
    )
    file = _file(result)

    repo = tmp_path / "apply"
    repo.mkdir()
    subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
    (repo / "note.md").write_text(original)
    patch_file = tmp_path / "note.patch"
    patch_file.write_text(file["patch"])
    subprocess.run(
        ["git", "-C", str(repo), "apply", "--check", str(patch_file)],
        check=True,
    )


def test_the_rpc_whitelist_exposes_cumulative_diff() -> None:
    assert "fs.cumulativeDiff" in LocalRpcHandler.METHODS

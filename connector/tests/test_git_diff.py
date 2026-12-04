from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import pytest

from connector.local.git_ops import EMPTY_TREE, GitBackend, GitRevisionError


def _git(repo: Path, *args: str) -> None:
    subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
    )


def _repo(tmp_path: Path) -> Path:
    _git(tmp_path, "init", "-q")
    _git(tmp_path, "config", "user.email", "t@example.com")
    _git(tmp_path, "config", "user.name", "t")
    return tmp_path


def _diff(repo: Path, **params: object) -> dict:
    return GitBackend()._diff_sync({"root": str(repo), "base": "HEAD", **params})


def _by_path(result: dict) -> dict[str, dict]:
    return {file["path"]: file for file in result["files"]}


def test_tracked_changes_untracked_files_rename_and_delete(tmp_path: Path) -> None:
    repo = _repo(tmp_path)
    (repo / "a.txt").write_text("one\ntwo\nthree\n")
    (repo / "b.txt").write_text("x\ny\nz\n")
    (repo / "old-name.txt").write_text("same body\n")
    (repo / "my file.txt").write_text("before\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")

    (repo / "a.txt").write_text("one\nTWO\nthree\nfour\n")
    (repo / "b.txt").unlink()
    _git(repo, "mv", "old-name.txt", "moved.txt")
    (repo / "new.txt").write_text("alpha\nbeta\n")
    (repo / "my file.txt").write_text("after\n")

    result = _diff(repo)
    files = _by_path(result)

    assert result["isGit"] is True and result["fileCount"] == 5
    assert files["my file.txt"]["status"] == "modified"
    assert (files["my file.txt"]["added"], files["my file.txt"]["removed"]) == (1, 1)
    assert files["a.txt"]["status"] == "modified"
    assert (files["a.txt"]["added"], files["a.txt"]["removed"]) == (2, 1)
    assert "@@ -1,3 +1,4 @@" in files["a.txt"]["patch"]

    assert files["b.txt"]["status"] == "deleted"
    assert (files["b.txt"]["added"], files["b.txt"]["removed"]) == (0, 3)

    assert files["moved.txt"]["status"] == "renamed"
    assert files["moved.txt"]["oldPath"] == "old-name.txt"

    assert files["new.txt"]["status"] == "added"
    assert (files["new.txt"]["added"], files["new.txt"]["removed"]) == (2, 0)
    assert "+alpha" in files["new.txt"]["patch"]


def test_a_non_git_directory_reports_no_git_rather_than_failing(tmp_path: Path) -> None:
    result = _diff(tmp_path)
    assert result["isGit"] is False
    assert result["files"] == []


def test_a_non_git_root_falls_back_to_the_repository_of_an_edited_path(
    tmp_path: Path,
) -> None:
    root = tmp_path / "root"
    root.mkdir()
    (root / "worktree").mkdir()
    repo = _repo(root / "worktree")
    (repo / "a.txt").write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    (repo / "a.txt").write_text("two\n")

    result = _diff(root, paths=[str(repo / "a.txt")])

    assert result["isGit"] is True
    assert Path(result["root"]) == repo
    assert _by_path(result)["a.txt"]["status"] == "modified"


def test_the_fallback_resolves_a_relative_edited_path(tmp_path: Path) -> None:
    root = tmp_path / "root"
    root.mkdir()
    (root / "worktree").mkdir()
    repo = _repo(root / "worktree")
    (repo / "a.txt").write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    (repo / "a.txt").write_text("two\n")

    result = _diff(root, paths=["worktree/a.txt"])

    assert result["isGit"] is True
    assert Path(result["root"]) == repo


def test_default_base_uses_the_integration_branch_not_the_pushed_branch(
    tmp_path: Path,
) -> None:
    repo = _repo(tmp_path)
    (repo / "a.txt").write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    fork = subprocess.check_output(
        ["git", "-C", str(repo), "rev-parse", "HEAD"], text=True
    ).strip()
    # A pushed feature branch tracks itself; if origin/core names the fork
    # point, the committed change must still be in the sheet.
    _git(repo, "update-ref", "refs/remotes/origin/core", fork)
    (repo / "a.txt").write_text("two\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "change")

    result = GitBackend()._diff_sync({"root": str(repo)})

    assert result["base"] == fork
    assert _by_path(result)["a.txt"]["status"] == "modified"


def test_default_base_skips_an_unrelated_integration_branch(tmp_path: Path) -> None:
    repo = _repo(tmp_path)
    (repo / "a.txt").write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    fork = subprocess.check_output(
        ["git", "-C", str(repo), "rev-parse", "HEAD"], text=True
    ).strip()

    (repo / "other.txt").write_text("other\n")
    _git(repo, "add", ".")
    tree = subprocess.check_output(
        ["git", "-C", str(repo), "write-tree"], text=True
    ).strip()
    unrelated = subprocess.check_output(
        ["git", "-C", str(repo), "commit-tree", tree, "-m", "unrelated"],
        text=True,
    ).strip()
    _git(repo, "update-ref", "refs/remotes/origin/core", unrelated)
    _git(repo, "update-ref", "refs/remotes/origin/main", fork)
    _git(repo, "reset", "-q", "--hard", "HEAD")

    (repo / "a.txt").write_text("two\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "change")

    result = GitBackend()._diff_sync({"root": str(repo)})

    assert result["base"] == fork
    assert _by_path(result)["a.txt"]["status"] == "modified"


def test_the_fallback_ignores_paths_outside_the_workspace(tmp_path: Path) -> None:
    root = tmp_path / "root"
    root.mkdir()
    (tmp_path / "outside").mkdir()
    outside = _repo(tmp_path / "outside")
    (outside / "a.txt").write_text("one\n")
    _git(outside, "add", ".")
    _git(outside, "commit", "-qm", "init")
    (outside / "a.txt").write_text("two\n")

    result = _diff(root, paths=[str(outside / "a.txt")])

    assert result["isGit"] is False


def test_the_fallback_resolves_a_worktree_from_its_git_file(tmp_path: Path) -> None:
    (tmp_path / "main").mkdir()
    repo = _repo(tmp_path / "main")
    (repo / "a.txt").write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    worktree = tmp_path / "linked"
    _git(repo, "worktree", "add", "-q", str(worktree), "-b", "linked-branch")
    (worktree / "a.txt").write_text("two\n")

    result = _diff(tmp_path, paths=[str(worktree / "a.txt")])

    assert result["isGit"] is True
    assert Path(result["root"]) == worktree
    assert _by_path(result)["a.txt"]["status"] == "modified"


@pytest.mark.parametrize("bad", ["-u", "--output=/tmp/pwn", "HEAD\nstatus", "HEAD;rm"])
def test_revisions_cannot_smuggle_git_options(tmp_path: Path, bad: str) -> None:
    repo = _repo(tmp_path)
    with pytest.raises(GitRevisionError):
        _diff(repo, base=bad)


def test_binary_untracked_files_are_flagged_without_a_patch(tmp_path: Path) -> None:
    repo = _repo(tmp_path)
    (repo / "keep.txt").write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    (repo / "image.bin").write_bytes(b"\x00\x01\x02binary")

    files = _by_path(_diff(repo))
    assert files["image.bin"]["binary"] is True
    assert files["image.bin"]["patch"] == ""
    assert files["image.bin"]["status"] == "added"


def test_the_byte_cap_stops_reading_and_says_so(tmp_path: Path) -> None:
    repo = _repo(tmp_path)
    (repo / "big.txt").write_text("".join(f"line {index}\n" for index in range(2000)))
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    (repo / "big.txt").write_text("".join(f"CHANGED {index}\n" for index in range(2000)))

    result = _diff(repo, maxBytes=512)
    assert result["truncated"] is True
    assert result["isGit"] is True


def test_the_page_caps_file_count_and_says_so(tmp_path: Path) -> None:
    repo = _repo(tmp_path)
    for name in ("a.txt", "b.txt", "c.txt"):
        (repo / name).write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    (repo / "a.txt").write_text("two\n")
    (repo / "b.txt").write_text("two\n")

    result = _diff(repo, maxFiles=1)
    assert result["truncated"] is True
    assert result["fileCount"] == 1


def test_untracked_files_share_the_byte_budget(tmp_path: Path) -> None:
    repo = _repo(tmp_path)
    (repo / "tracked.txt").write_text("x\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    for index in range(3):
        (repo / f"u{index}.txt").write_bytes(b"a" * 100_000)

    result = _diff(repo, maxBytes=150_000)
    assert result["truncated"] is True
    encoded = json.dumps(result, ensure_ascii=False).encode()
    assert len(encoded) < 1_000_000
    assert 1 <= result["fileCount"] < 3


def test_an_unborn_repository_lists_untracked_files_from_the_empty_tree(
    tmp_path: Path,
) -> None:
    repo = _repo(tmp_path)
    (repo / "first.txt").write_text("one\ntwo\n")

    result = GitBackend()._diff_sync({"root": str(repo), "maxBytes": 2_000_000})
    assert result["isGit"] is True
    assert result["base"] == EMPTY_TREE
    files = _by_path(result)
    assert files["first.txt"]["status"] == "added"
    assert files["first.txt"]["added"] == 2


def test_repo_diff_prefix_config_cannot_change_the_reported_path(
    tmp_path: Path,
) -> None:
    repo = _repo(tmp_path)
    (repo / "a.txt").write_text("one\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    (repo / "a.txt").write_text("two\n")
    _git(repo, "config", "diff.noprefix", "true")

    files = _by_path(_diff(repo))
    assert list(files) == ["a.txt"]
    assert files["a.txt"]["status"] == "modified"


def test_hunk_content_starting_with_file_header_prefixes_is_still_counted(
    tmp_path: Path,
) -> None:
    repo = _repo(tmp_path)
    (repo / "h.txt").write_text("keep\n-- old\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    (repo / "h.txt").write_text("keep\n++ plus\n++ second\n")

    files = _by_path(_diff(repo))
    assert (files["h.txt"]["added"], files["h.txt"]["removed"]) == (2, 1)


def test_symlink_loops_and_fifos_are_skipped_without_hanging(tmp_path: Path) -> None:
    repo = _repo(tmp_path)
    (repo / "base.txt").write_text("x\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    os.symlink("loop-b", repo / "loop-a")
    os.symlink("loop-a", repo / "loop-b")
    os.mkfifo(repo / "pipe")
    os.symlink("pipe", repo / "pipe-link")

    result = _diff(repo)
    assert result["isGit"] is True
    assert all(file["path"] not in {"loop-a", "loop-b", "pipe-link"} for file in result["files"])

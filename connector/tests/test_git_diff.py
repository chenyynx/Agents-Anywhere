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


# --- classifyPaths: the session's files this repository's diff cannot show --


def _mkrepo(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True)
    return _repo(path)


def _classify(root: Path, paths: list[str]) -> dict:
    return _diff(root, classifyPaths=paths)


def _classified(root: Path, paths: list[str]) -> list[str] | None:
    return _classify(root, paths).get("outsidePaths")


def _committed_repo(path: Path) -> Path:
    repo = _mkrepo(path)
    (repo / "a.txt").write_text("a\n")
    _git(repo, "add", "a.txt")
    _git(repo, "commit", "-qm", "init")
    return repo


def test_no_classify_paths_key_means_no_outside_paths(tmp_path: Path) -> None:
    repo = _committed_repo(tmp_path / "repo")

    result = _diff(repo)
    assert "outsidePaths" not in result
    assert "outsideAliases" not in result
    assert "classifyIncomplete" not in result


def test_classify_paths_sorts_repository_and_outside_files(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    repo = _committed_repo(tmp_path / "repo")
    note = tmp_path / "notes" / "note.md"
    note.parent.mkdir()
    note.write_text("n\n")
    # A repository nested inside the checkout owns its own files.
    nested = repo / "vendor" / "lib"
    _mkrepo(nested)
    (nested / "x.txt").write_text("x\n")
    # A worktree-style `.git` file that points at a real git dir marks a
    # checkout too.
    gitdir = tmp_path / "gitdirs" / "wt"
    gitdir.mkdir(parents=True)
    (gitdir / "HEAD").write_text("ref: refs/heads/x\n")
    other_wt = repo / "wt"
    other_wt.mkdir()
    (other_wt / ".git").write_text(f"gitdir: {gitdir}\n")
    # Reached through a symlinked parent, the same file is still in the repo.
    alias = tmp_path / "alias"
    alias.symlink_to(repo, target_is_directory=True)
    # A symlinked file inside the repository writes through to its target.
    (repo / "link.md").symlink_to(note)

    paths = [
        str(repo / "a.txt"),
        "a.txt",  # relative to the session root
        str(repo / "new" / "deep" / "file.txt"),  # not created yet
        str(alias / "a.txt"),
        str(repo / ".git" / "config"),  # git internals: neither bucket
        str(nested / ".git" / "HEAD"),
        str(nested / "x.txt"),
        str(other_wt / "y.txt"),
        str(note),
        str(repo / "link.md"),  # the same file as `note`
        "~/notes/note.md",  # the same file again
        str(tmp_path / "missing" / "gone.md"),
        "/",  # a directory is never a page entry
        str(tmp_path / "notes"),
        "",
        str(note),  # duplicate
    ]
    result = _classify(repo, paths)

    assert result["outsidePaths"] == [
        str(nested / "x.txt"),
        str(other_wt / "y.txt"),
        str(note),
        str(tmp_path / "missing" / "gone.md"),
    ]
    assert result["outsideAliases"] == {
        str(repo / "link.md"): str(note),
        "~/notes/note.md": str(note),
    }
    # None of these is an ignored file inside the repository.
    assert "outsideIgnored" not in result
    assert "classifyIncomplete" not in result


def test_a_tracked_directory_that_later_got_git_init_stays_in_the_repository(
    tmp_path: Path,
) -> None:
    repo = _mkrepo(tmp_path / "repo")
    (repo / "lib").mkdir()
    (repo / "lib" / "x.txt").write_text("1\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "init")
    _git(repo / "lib", "init", "-q")
    (repo / "lib" / "x.txt").write_text("2\n")
    (repo / "lib" / "new.txt").write_text("n\n")

    result = _classify(repo, [str(repo / "lib" / "x.txt"), str(repo / "lib" / "new.txt")])

    # Git still diffs both; the page lists them once, as repository files.
    assert {"lib/x.txt", "lib/new.txt"} <= {file["path"] for file in result["files"]}
    assert result["outsidePaths"] == []


def test_invalid_or_empty_git_markers_do_not_hide_files_from_the_repository(
    tmp_path: Path,
) -> None:
    repo = _committed_repo(tmp_path / "repo")
    broken = repo / "wt"
    broken.mkdir()
    (broken / ".git").write_text("gitdir: /nonexistent-aa-gitdir\n")
    (broken / "y.txt").write_text("y\n")
    empty = repo / "e"
    (empty / ".git").mkdir(parents=True)
    (empty / "z.txt").write_text("z\n")
    garbage = repo / "g"
    garbage.mkdir()
    (garbage / ".git").write_text("not a gitdir line\n")
    (garbage / "w.txt").write_text("w\n")

    paths = [str(broken / "y.txt"), str(empty / "z.txt"), str(garbage / "w.txt")]
    result = _classify(repo, paths)

    assert {"wt/y.txt", "e/z.txt", "g/w.txt"} <= {file["path"] for file in result["files"]}
    assert result["outsidePaths"] == []


def test_the_walk_alone_rejects_invalid_markers_when_git_cannot_answer(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    monkeypatch.setattr(git_ops, "_git_listed", lambda *args, **kwargs: None)
    repo = _committed_repo(tmp_path / "repo")
    broken = repo / "wt"
    broken.mkdir()
    (broken / ".git").write_text("gitdir: /nonexistent-aa-gitdir\n")
    (broken / "y.txt").write_text("y\n")
    (repo / "e" / ".git").mkdir(parents=True)
    (repo / "e" / "z.txt").write_text("z\n")
    nested = repo / "v"
    _mkrepo(nested)
    (nested / "q.txt").write_text("q\n")
    (repo / ".gitignore").write_text("*.log\n")
    (repo / "x.log").write_text("l\n")

    result = _classify(
        repo,
        [
            str(broken / "y.txt"),
            str(repo / "e" / "z.txt"),
            str(nested / "q.txt"),
            str(repo / "x.log"),
        ],
    )

    # Without git's listing: invalid markers are no checkout, a valid nested
    # repository still owns its file, and an ignored file stays put (the page
    # as it was). The answer says it could not finish.
    assert result["outsidePaths"] == [str(nested / "q.txt")]
    assert result["classifyIncomplete"] is True


def test_ignored_files_in_the_repository_are_outside_its_diff(tmp_path: Path) -> None:
    repo = _mkrepo(tmp_path / "repo")
    (repo / ".gitignore").write_text("*.log\nbuild/\n")
    (repo / "keep.log").write_text("k\n")
    (repo / "a.txt").write_text("a\n")
    _git(repo, "add", "a.txt", ".gitignore")
    _git(repo, "add", "-f", "keep.log")
    _git(repo, "commit", "-qm", "init")
    (repo / "x*.log").write_text("star\n")
    (repo / "build").mkdir()
    (repo / "build" / "out.txt").write_text("o\n")

    result = _classify(
        repo,
        [
            str(repo / "keep.log"),  # tracked despite the ignore rule
            str(repo / "x*.log"),  # literal: not a pattern matching keep.log
            str(repo / "build" / "out.txt"),
            str(repo / "gone.log"),  # ignored but absent: nothing to show
        ],
    )

    assert result["outsidePaths"] == [str(repo / "x*.log"), str(repo / "build" / "out.txt")]
    # Both sit in the repository's tree: the server marks them `ignored`.
    assert result["outsideIgnored"] == [str(repo / "x*.log"), str(repo / "build" / "out.txt")]


def test_git_listing_is_batched_below_the_argv_limit(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    monkeypatch.setattr(git_ops, "MAX_PATHSPEC_CHARS_PER_CALL", 20)
    repo = _committed_repo(tmp_path / "repo")
    (repo / ".gitignore").write_text("*.log\n")
    for index in range(6):
        (repo / f"f{index}.txt").write_text("x\n")
        (repo / f"i{index}.log").write_text("x\n")

    result = _classify(
        repo,
        [str(repo / f"f{index}.txt") for index in range(6)]
        + [str(repo / f"i{index}.log") for index in range(6)],
    )

    assert result["outsidePaths"] == [str(repo / f"i{index}.log") for index in range(6)]
    assert "classifyIncomplete" not in result


def test_a_case_insensitive_volume_treats_dot_git_in_any_case_as_internal(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    monkeypatch.setattr(git_ops, "_CASE_INSENSITIVE_NAMES", True)
    repo = _committed_repo(tmp_path / "repo")
    (repo / ".GIT").mkdir()
    (repo / ".GIT" / "config").write_text("c\n")
    note = tmp_path / "n.md"
    note.write_text("n\n")

    assert _classified(repo, [str(repo / ".GIT" / "config"), str(note)]) == [str(note)]


def test_classify_paths_from_a_parent_cwd_uses_the_resolved_repository(
    tmp_path: Path,
) -> None:
    repo = _committed_repo(tmp_path / "wt")
    (repo / "a.txt").write_text("b\n")
    scratch = tmp_path / "scratch.md"
    scratch.write_text("s\n")

    result = GitBackend()._diff_sync(
        {
            "root": str(tmp_path),
            "base": "HEAD",
            "paths": [str(repo / "a.txt")],
            "classifyPaths": [str(repo / "a.txt"), str(scratch)],
        }
    )

    assert result["isGit"] is True
    assert [file["path"] for file in result["files"]] == ["a.txt"]
    assert result["outsidePaths"] == [str(scratch)]


def test_classify_paths_is_bounded_and_ignores_garbage(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    repo = _committed_repo(tmp_path / "repo")
    outside = [f"/nonexistent-aa/{index}.md" for index in range(600)]

    many = _classify(repo, outside)
    assert many["outsidePaths"] == outside[:500]
    assert many["classifyIncomplete"] is True
    assert _diff(repo, classifyPaths="nope").get("outsidePaths") is None
    garbage = _classify(repo, [1, None, {"p": 1}])
    assert garbage["outsidePaths"] == []
    assert "classifyIncomplete" not in garbage

    monkeypatch.setattr(git_ops, "MAX_CLASSIFY_TOTAL_CHARS", 40)
    capped = _classify(repo, ["/nonexistent-aa/1.md", "/nonexistent-aa/2.md", "/nonexistent-aa/3.md"])
    assert capped["outsidePaths"] == ["/nonexistent-aa/1.md", "/nonexistent-aa/2.md"]
    assert capped["classifyIncomplete"] is True


def test_a_path_that_cannot_name_a_file_is_dropped_and_flagged(tmp_path: Path) -> None:
    repo = _committed_repo(tmp_path / "repo")
    too_long = "/nonexistent-aa/" + "x" * 5000

    long_result = _classify(repo, [too_long, "/nonexistent-aa/ok.md"])
    assert long_result["outsidePaths"] == ["/nonexistent-aa/ok.md"]
    assert long_result["classifyIncomplete"] is True

    nul_result = _classify(repo, ["/nonexistent-aa/bad\x00path", "/nonexistent-aa/ok.md"])
    assert nul_result["outsidePaths"] == ["/nonexistent-aa/ok.md"]
    assert nul_result["classifyIncomplete"] is True


def test_classification_stops_at_its_time_budget(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    repo = _committed_repo(tmp_path / "repo")
    monkeypatch.setattr(git_ops, "CLASSIFY_BUDGET_SECONDS", -1.0)

    result = _classify(repo, ["/nonexistent-aa/1.md"])

    assert result["outsidePaths"] == []
    assert result["classifyIncomplete"] is True


# --- N1/N2: directories and a cut git listing --------------------------------


def _big_tracked_directory(repo: Path, count: int, width: int) -> Path:
    big = repo / "big"
    big.mkdir()
    for index in range(count):
        (big / f"{index:05d}-{'n' * width}.txt").write_text("x\n")
    (repo / "zz.txt").write_text("z\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "big")
    return big


def test_a_directory_candidate_never_cuts_git_listing_short(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    # The review reproduced this with 9000 names of 120 characters against
    # the real 1 MB cap; a smaller cap shows the same thing quickly.
    monkeypatch.setattr(git_ops, "MAX_LS_FILES_BYTES", 4000)
    repo = _committed_repo(tmp_path / "repo")
    big = _big_tracked_directory(repo, 200, 60)

    result = _classify(repo, [str(big), str(repo / "zz.txt")])

    # `zz.txt` is tracked and unchanged: it is the repository's, never an
    # ignored file merged from outside. The directory is no entry either.
    assert result["outsidePaths"] == []
    assert "outsideIgnored" not in result
    assert "classifyIncomplete" not in result


def test_a_cut_git_listing_is_no_answer_and_says_so(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    monkeypatch.setattr(git_ops, "MAX_LS_FILES_BYTES", 4000)
    repo = _committed_repo(tmp_path / "repo")
    big = _big_tracked_directory(repo, 200, 60)
    files = sorted(str(path) for path in big.iterdir())

    result = _classify(repo, [*files, str(repo / "zz.txt")])

    # Git's answer was cut before `zz.txt`: nothing it did not get to is
    # judged ignored; the answer is marked incomplete instead.
    assert result["outsidePaths"] == []
    assert result["classifyIncomplete"] is True


def test_a_deleted_directory_still_in_the_index_does_not_cut_the_batch(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import shutil

    from connector.local import git_ops

    monkeypatch.setattr(git_ops, "MAX_LS_FILES_BYTES", 4000)
    repo = _committed_repo(tmp_path / "repo")
    big = _big_tracked_directory(repo, 200, 60)
    (repo / ".gitignore").write_text("*.log\n")
    (repo / "x.log").write_text("ignored\n")
    shutil.rmtree(big)
    # A deleted tracked file keeps its place in the repository's page.
    (repo / "zz.txt").unlink()

    result = _classify(repo, [str(big), str(repo / "x.log"), str(repo / "zz.txt")])

    # Asked about `big`, git would list all 200 index entries under it and
    # cut the listing; a missing path is not asked about, so the ignored
    # file in the same batch is still sorted out.
    assert result["outsidePaths"] == [str(repo / "x.log")]
    assert result["outsideIgnored"] == [str(repo / "x.log")]
    assert "classifyIncomplete" not in result
    files = _by_path(result)
    assert files["zz.txt"]["status"] == "deleted"
    assert "big/00000-" + "n" * 60 + ".txt" in files


def test_outside_aliases_are_bounded_in_total(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from connector.local import git_ops

    repo = _committed_repo(tmp_path / "repo")
    note = tmp_path / "notes" / "note.md"
    note.parent.mkdir()
    note.write_text("n\n")
    spellings = []
    for index in range(4):
        link = tmp_path / f"via{index}"
        link.symlink_to(note.parent, target_is_directory=True)
        spellings.append(str(link / "note.md"))
    # Room for exactly two repetitions of the primary spelling.
    monkeypatch.setattr(git_ops, "MAX_CLASSIFY_ALIAS_CHARS", 2 * len(str(note)) + 1)

    result = _classify(repo, [str(note), *spellings])

    assert result["outsidePaths"] == [str(note)]
    assert result["outsideAliases"] == {spellings[0]: str(note), spellings[1]: str(note)}
    assert result["classifyIncomplete"] is True

    monkeypatch.setattr(git_ops, "MAX_CLASSIFY_ALIAS_CHARS", 256 * 1024)
    roomy = _classify(repo, [str(note), *spellings])
    assert len(roomy["outsideAliases"]) == 4
    assert "classifyIncomplete" not in roomy


def test_directories_fifos_and_devices_are_never_outside_paths(tmp_path: Path) -> None:
    repo = _committed_repo(tmp_path / "repo")
    (repo / ".gitignore").write_text("ignored-dir/\n")
    (repo / "ignored-dir").mkdir()
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    fifo = tmp_path / "pipe"
    os.mkfifo(fifo)
    real = tmp_path / "real.md"
    real.write_text("r\n")

    result = _classify(
        repo,
        ["/", str(elsewhere), str(repo / "ignored-dir"), str(fifo), "/dev/null", str(real)],
    )

    assert result["outsidePaths"] == [str(real)]
    assert "outsideIgnored" not in result


# --- N7: case- and normalization-insensitive volumes --------------------------


def test_on_disk_spelling_matches_case_and_unicode_normalization(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import unicodedata

    from connector.local import git_ops

    (tmp_path / "Docs").mkdir()
    nfc = unicodedata.normalize("NFC", "Café.md")
    (tmp_path / "Docs" / nfc).write_text("c\n")
    nfd = unicodedata.normalize("NFD", "café.MD")

    monkeypatch.setattr(git_ops, "_CASE_INSENSITIVE_NAMES", True)
    listings: dict = {}
    assert git_ops._on_disk_relative(tmp_path, f"docs/{nfd}", listings) == f"Docs/{nfc}"
    assert git_ops._on_disk_relative(tmp_path, "docs/missing.md", listings) is None

    monkeypatch.setattr(git_ops, "_CASE_INSENSITIVE_NAMES", False)
    assert git_ops._on_disk_relative(tmp_path, f"docs/{nfd}", {}) is None


def test_a_case_variant_of_a_tracked_file_is_not_merged_twice(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import unicodedata

    from connector.local import git_ops

    repo = _committed_repo(tmp_path / "repo")
    nfc = unicodedata.normalize("NFC", "Café.md")
    (repo / "Readme.md").write_text("1\n")
    (repo / nfc).write_text("1\n")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "docs")
    (repo / "Readme.md").write_text("2\n")
    (repo / nfc).write_text("2\n")
    variants = {
        str(repo / "README.md"),
        str(repo / unicodedata.normalize("NFD", "café.md")),
    }
    # Simulate an APFS volume on Linux: the variant spellings open the real
    # files, as they would on macOS.
    real_lexists = os.path.lexists
    monkeypatch.setattr(
        git_ops.os.path,
        "lexists",
        lambda path: str(path) in variants or real_lexists(path),
    )
    monkeypatch.setattr(git_ops, "_CASE_INSENSITIVE_NAMES", True)

    result = _classify(repo, sorted(variants))

    assert {"Readme.md", nfc} <= {file["path"] for file in result["files"]}
    assert result["outsidePaths"] == []
    assert "classifyIncomplete" not in result

    # On a case-sensitive host the same spellings are other (ignored-like)
    # names: the respelling is only done where the volume folds names.
    monkeypatch.setattr(git_ops, "_CASE_INSENSITIVE_NAMES", False)
    assert sorted(_classified(repo, sorted(variants))) == sorted(variants)


# --- N8: the server's remaining request budget --------------------------------


def test_classification_takes_at_most_the_servers_remaining_budget(
    tmp_path: Path,
) -> None:
    repo = _committed_repo(tmp_path / "repo")
    note = tmp_path / "n.md"
    note.write_text("n\n")

    spent = _diff(repo, classifyPaths=[str(note)], classifyBudgetSeconds=0)
    assert spent["outsidePaths"] == []
    assert spent["classifyIncomplete"] is True

    ample = _diff(repo, classifyPaths=[str(note)], classifyBudgetSeconds=20)
    assert ample["outsidePaths"] == [str(note)]
    assert "classifyIncomplete" not in ample

    # An older server (no key) or garbage keeps the connector's own budget.
    for garbage in ("5", True, None, float("nan"), float("inf")):
        answer = _diff(repo, classifyPaths=[str(note)], classifyBudgetSeconds=garbage)
        assert answer["outsidePaths"] == [str(note)], garbage


def test_the_remaining_budget_is_measured_from_the_start_of_the_request() -> None:
    import time

    from connector.local import git_ops

    started = time.monotonic() - 3.0
    remaining = git_ops._classify_budget(4.0, started)
    assert remaining is not None and remaining <= 1.0
    assert git_ops._classify_budget("4", started) is None

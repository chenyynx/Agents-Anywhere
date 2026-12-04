from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

from connector.local import git_ops
from connector.local.git_ops import GitBackend


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
    ).stdout.strip()


def _repo(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True)
    _git(path, "init", "-q", "-b", "core")
    _git(path, "config", "user.email", "t@example.com")
    _git(path, "config", "user.name", "t")
    return path


def _commit(repo: Path, name: str, body: str, message: str) -> str:
    (repo / name).write_text(body)
    _git(repo, "add", name)
    _git(repo, "commit", "-qm", message)
    return _git(repo, "rev-parse", "HEAD")


def _with_remote(tmp_path: Path) -> tuple[Path, Path, str]:
    remote = tmp_path / "remote.git"
    subprocess.run(["git", "init", "-q", "--bare", str(remote)], check=True)
    repo = _repo(tmp_path / "work")
    fork = _commit(repo, "a.txt", "a\n", "init")
    _git(repo, "remote", "add", "origin", str(remote))
    _git(repo, "push", "-q", "origin", "core")
    _git(repo, "fetch", "-q", "origin")
    return repo, remote, fork


def _scopes(root: Path, **params: object) -> dict:
    return GitBackend()._scopes_sync({"root": str(root), **params})


def _option(result: dict, option_id: str) -> dict | None:
    return next((o for o in result["options"] if o["id"] == option_id), None)


def test_feature_branch_with_pushed_upstream_and_own_edits(tmp_path: Path) -> None:
    repo, _, fork = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/x")
    first = _commit(repo, "b.txt", "b\n", "feat: one")
    _git(repo, "push", "-q", "-u", "origin", "feat/x")
    second = _commit(repo, "c.txt", "c\n", "feat: two (local only)")
    (repo / "a.txt").write_text("edited\n")

    result = _scopes(repo)

    assert result["isGit"] is True
    assert result["branch"] == "feat/x"
    assert result["upstream"] == "origin/feat/x"
    assert result["base"] == fork and result["baseRef"] == "origin/core"
    assert _option(result, "all") == {
        "id": "all", "source": "pushedCommitsAndOwnEdits", "base": fork, "head": None,
    }
    assert _option(result, "ownEdits")["base"] == "HEAD"
    pushed = _option(result, "pushedCommits")
    assert pushed == {
        "id": "pushedCommits", "source": "pushedCommits", "base": fork, "head": first,
    }
    assert [c["sha"] for c in result["commits"]] == [second, first]
    assert result["commits"][1]["parents"] == [fork]
    assert result["commits"][0]["subject"] == "feat: two (local only)"
    names = {r["name"] for r in result["refs"]}
    assert {"core", "feat/x", "origin/core", "origin/feat/x"} <= names
    assert not any(n.endswith("/HEAD") for n in names)

    # The option pairs round-trip through git.diff unchanged.
    diff = GitBackend()._diff_sync({"root": str(repo), **{k: pushed[k] for k in ("base", "head")}})
    assert {f["path"] for f in diff["files"]} == {"b.txt"}
    own = GitBackend()._diff_sync({"root": str(repo), "base": "HEAD"})
    assert {f["path"] for f in own["files"]} == {"a.txt"}


def test_no_upstream_has_no_pushed_option(tmp_path: Path) -> None:
    repo, _, fork = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "local-only")
    sha = _commit(repo, "b.txt", "b\n", "wip")

    result = _scopes(repo)

    assert result["upstream"] is None
    assert _option(result, "pushedCommits") is None
    assert [c["sha"] for c in result["commits"]] == [sha]


def test_on_the_integration_branch_lists_no_commits(tmp_path: Path) -> None:
    repo, _, _ = _with_remote(tmp_path)
    (repo / "new.txt").write_text("n\n")

    result = _scopes(repo)

    assert _option(result, "all")["base"] == "HEAD"
    assert [o["id"] for o in result["options"]] == ["all"]
    assert result["baseRef"] is None
    assert result["commits"] == []
    assert _option(result, "pushedCommits") is None


def test_no_integration_ref_falls_back_to_upstream_fork(tmp_path: Path) -> None:
    remote = tmp_path / "r.git"
    subprocess.run(["git", "init", "-q", "--bare", str(remote)], check=True)
    repo = _repo(tmp_path / "w")
    _git(repo, "switch", "-q", "-c", "trunk")
    fork = _commit(repo, "a.txt", "a\n", "init")
    _git(repo, "remote", "add", "origin", str(remote))
    _git(repo, "push", "-q", "-u", "origin", "trunk")
    _commit(repo, "b.txt", "b\n", "local")

    result = _scopes(repo)

    assert result["base"] == fork
    assert result["baseRef"] is None
    assert len(result["commits"]) == 1
    # Upstream equals the fork point: nothing pushed beyond it.
    assert _option(result, "pushedCommits") is None


def test_unborn_repository(tmp_path: Path) -> None:
    repo = _repo(tmp_path / "u")
    (repo / "x.txt").write_text("x\n")

    result = _scopes(repo)

    assert result["isGit"] is True and result["head"] is None
    assert [o["id"] for o in result["options"]] == ["all"]
    assert result["commits"] == []


def test_not_a_repository(tmp_path: Path) -> None:
    result = _scopes(tmp_path)
    assert result == {
        "isGit": False, "root": str(tmp_path), "options": [], "commits": [], "refs": [],
    }


def test_commits_and_refs_are_capped(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(git_ops, "MAX_SCOPE_COMMITS", 3)
    monkeypatch.setattr(git_ops, "MAX_SCOPE_REFS", 2)
    repo, _, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/long")
    for index in range(5):
        _commit(repo, f"f{index}.txt", f"{index}\n", f"c{index}")
    for index in range(3):
        _git(repo, "branch", f"extra-{index}")

    result = _scopes(repo)

    assert len(result["commits"]) == 3 and result["commitsTruncated"] is True
    assert [c["subject"] for c in result["commits"]] == ["c4", "c3", "c2"]
    assert len(result["refs"]) == 2 and result["refsTruncated"] is True


def test_worktree_below_a_parent_cwd_resolves_by_paths(tmp_path: Path) -> None:
    repo, _, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/y")
    _commit(repo, "b.txt", "b\n", "y")

    result = _scopes(tmp_path, paths=[str(repo / "b.txt")])

    assert result["isGit"] is True and result["root"] == str(repo.resolve())
    assert result["branch"] == "feat/y"


def test_outside_paths_are_ignored(tmp_path: Path) -> None:
    outer = tmp_path / "outer"
    repo, _, _ = _with_remote(outer)
    cwd = tmp_path / "cwd"
    cwd.mkdir()

    result = _scopes(cwd, paths=[str(repo / "a.txt")])

    assert result["isGit"] is False


def test_long_subject_is_clipped(tmp_path: Path) -> None:
    repo, _, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/z")
    _commit(repo, "b.txt", "b\n", "s" * 500)

    result = _scopes(repo)

    assert len(result["commits"][0]["subject"]) == git_ops.MAX_SCOPE_SUBJECT_CHARS


def test_scopes_is_a_whitelisted_local_rpc_method() -> None:
    from connector.server.local_rpc import LocalRpcHandler

    assert "git.scopes" in LocalRpcHandler.METHODS


def _advance_core(repo: Path, remote: Path, tmp_path: Path, name: str) -> str:
    """Someone else pushes to core; the worktree fetches it."""
    other = tmp_path / f"other-{name}"
    subprocess.run(["git", "clone", "-q", "-b", "core", str(remote), str(other)], check=True)
    _git(other, "config", "user.email", "o@example.com")
    _git(other, "config", "user.name", "o")
    sha = _commit(other, f"{name}.txt", "core\n", f"core: {name}")
    _git(other, "push", "-q", "origin", "HEAD:core")
    _git(repo, "fetch", "-q", "origin")
    return sha


def _pushed_paths(repo: Path, result: dict) -> set[str]:
    pushed = _option(result, "pushedCommits")
    assert pushed is not None
    diff = GitBackend()._diff_sync({"root": str(repo), "base": pushed["base"], "head": pushed["head"]})
    return {f["path"] for f in diff["files"]}


def test_pushed_commits_survive_a_rebase_onto_new_core(tmp_path: Path) -> None:
    repo, remote, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/r")
    _commit(repo, "b.txt", "b\n", "feat")
    _git(repo, "push", "-q", "-u", "origin", "feat/r")
    _advance_core(repo, remote, tmp_path, "c1")
    _git(repo, "rebase", "-q", "origin/core")

    result = _scopes(repo)

    assert _pushed_paths(repo, result) == {"b.txt"}


def test_pushed_commits_after_merging_core(tmp_path: Path) -> None:
    repo, remote, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/m")
    _commit(repo, "b.txt", "b\n", "feat")
    _git(repo, "push", "-q", "-u", "origin", "feat/m")
    _advance_core(repo, remote, tmp_path, "c2")
    _git(repo, "merge", "-q", "--no-edit", "origin/core")

    result = _scopes(repo)

    assert _pushed_paths(repo, result) == {"b.txt"}
    # The merge commit is not a "this commit's change" entry.
    assert [c["subject"] for c in result["commits"]] == ["feat"]


def test_branch_tracking_the_integration_line_has_no_pushed_option(tmp_path: Path) -> None:
    repo, remote, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/t", "--track", "origin/core")
    _commit(repo, "b.txt", "b\n", "local")
    _advance_core(repo, remote, tmp_path, "c3")

    result = _scopes(repo)

    assert _option(result, "pushedCommits") is None


def test_on_core_behind_upstream_has_no_menu_choice(tmp_path: Path) -> None:
    repo, remote, _ = _with_remote(tmp_path)
    _git(repo, "branch", "-q", "--set-upstream-to=origin/core")
    _advance_core(repo, remote, tmp_path, "c4")

    result = _scopes(repo)

    assert [o["id"] for o in result["options"]] == ["all"]
    assert result["commits"] == []


def test_unusual_branch_names_keep_the_pushed_option(tmp_path: Path) -> None:
    repo, _, fork = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/修复+1#2,3")
    sha = _commit(repo, "b.txt", "b\n", "feat")
    _git(repo, "push", "-q", "-u", "origin", "feat/修复+1#2,3")

    result = _scopes(repo)

    assert _option(result, "pushedCommits") == {
        "id": "pushedCommits", "source": "pushedCommits", "base": fork, "head": sha,
    }
    assert result["upstream"] == "origin/feat/修复+1#2,3"
    assert "feat/修复+1#2,3" in {r["name"] for r in result["refs"]}


def test_signature_output_never_reaches_the_sha(tmp_path: Path) -> None:
    repo, _, _ = _with_remote(tmp_path)
    _git(repo, "config", "log.showSignature", "true")
    _git(repo, "switch", "-q", "-c", "feat/s")
    sha = _commit(repo, "b.txt", "b\n", "s")

    result = _scopes(repo)

    assert [c["sha"] for c in result["commits"]] == [sha]


def test_filtered_refs_do_not_hide_truncation(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(git_ops, "MAX_SCOPE_REFS", 3)
    repo, _, _ = _with_remote(tmp_path)
    _git(repo, "remote", "set-head", "origin", "core")
    for index in range(4):
        _git(repo, "branch", f"b{index}")

    result = _scopes(repo)

    assert len(result["refs"]) == 3 and result["refsTruncated"] is True


def test_an_exhausted_budget_degrades_the_lists(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    repo, _, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/slow")
    _commit(repo, "b.txt", "b\n", "s")
    real = git_ops._scope_commits

    def slow(*args, **kwargs):
        raise git_ops.GitDiffError("git scopes ran out of time")

    monkeypatch.setattr(git_ops, "_scope_commits", slow)
    result = _scopes(repo)
    assert result["commits"] == [] and result["commitsTruncated"] is True
    assert _option(result, "all") is not None
    monkeypatch.setattr(git_ops, "_scope_commits", real)


def test_without_an_integration_line_pushed_is_not_offered(tmp_path: Path) -> None:
    remote = tmp_path / "remote.git"
    subprocess.run(["git", "init", "-q", "--bare", "-b", "trunk", str(remote)], check=True)
    repo = tmp_path / "repo"
    subprocess.run(["git", "init", "-q", "-b", "trunk", str(repo)], check=True)
    _git(repo, "config", "user.email", "t@example.com")
    _git(repo, "config", "user.name", "t")
    _commit(repo, "a.txt", "a\n", "init")
    _git(repo, "remote", "add", "origin", str(remote))
    _git(repo, "push", "-q", "-u", "origin", "trunk")
    other = tmp_path / "other"
    subprocess.run(["git", "clone", "-q", "-b", "trunk", str(remote), str(other)], check=True)
    _git(other, "config", "user.email", "o@example.com")
    _git(other, "config", "user.name", "o")
    _commit(other, "other.txt", "o\n", "theirs")
    _git(other, "push", "-q", "origin", "trunk")
    _git(repo, "fetch", "-q", "origin")

    result = _scopes(repo)

    assert _option(result, "pushedCommits") is None


def test_a_failing_menu_step_degrades_to_the_default_view(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo, _, _ = _with_remote(tmp_path)
    _git(repo, "switch", "-q", "-c", "feat/f")

    def boom(*args, **kwargs):
        raise git_ops.GitDiffError("git scopes ran out of time")

    monkeypatch.setattr(git_ops, "_integration_ref", boom)
    result = _scopes(repo)

    assert result["isGit"] is True
    assert result["options"] == [
        {"id": "all", "source": "pushedCommitsAndOwnEdits", "base": None, "head": None},
    ]
    assert result["commitsTruncated"] is True

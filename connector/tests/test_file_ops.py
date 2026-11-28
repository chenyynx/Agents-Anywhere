from __future__ import annotations

import asyncio
import os
from pathlib import Path

import pytest

from connector.local.common import MAX_DIR_ENTRIES, StaleFileError
from connector.local.file_ops import FileOps


def read_dir(root, path: str):
    return asyncio.run(FileOps().read_dir({"root": str(root), "path": path}))


def test_read_dir_reports_canonical_target_before_directory_fallback(tmp_path) -> None:
    source = tmp_path / "src"
    source.mkdir()
    main_file = source / "main.ts"
    main_file.write_text("export {}\n")

    directory_result = read_dir(tmp_path, "src")
    assert directory_result["targetPath"] == str(source.resolve())
    assert directory_result["targetType"] == "directory"
    assert directory_result["path"] == str(source.resolve())

    file_result = read_dir(tmp_path, "src/main.ts")
    assert file_result["targetPath"] == str(main_file.resolve())
    assert file_result["targetType"] == "file"
    assert file_result["path"] == str(source.resolve())

    missing_target = tmp_path / "missing" / "deep" / "main.ts"
    missing_result = read_dir(tmp_path, "missing/deep/main.ts")
    assert missing_result["targetPath"] == str(missing_target.resolve())
    assert missing_result["targetType"] == "missing"
    assert missing_result["path"] == str(tmp_path.resolve())


def test_read_dir_keeps_the_requested_file_visible_when_its_parent_is_truncated(tmp_path) -> None:
    large_directory = tmp_path / "large"
    large_directory.mkdir()
    for index in range(MAX_DIR_ENTRIES):
        (large_directory / f"a-{index:04d}.txt").touch()
    target = large_directory / "zz-target.txt"
    target.write_text("target\n")

    result = read_dir(tmp_path, "large/zz-target.txt")

    assert result["targetType"] == "file"
    assert result["truncated"] is True
    assert len(result["entries"]) == MAX_DIR_ENTRIES
    assert any(entry["path"] == str(target.resolve()) for entry in result["entries"])


def walk(root, path: str = ".", **params):
    return asyncio.run(FileOps().walk({"root": str(root), "path": path, **params}))


def write(root, path: str, content: str, if_match=None):
    params = {"root": str(root), "path": path, "content": content}
    if if_match is not None:
        params["ifMatch"] = if_match
    return asyncio.run(FileOps().write_file(params))


def test_write_file_empty_if_match_is_create_only(tmp_path) -> None:
    (tmp_path / "A.md").write_text("old")

    with pytest.raises(StaleFileError):
        write(tmp_path, "A.md", "new", "")
    assert (tmp_path / "A.md").read_text() == "old"

    result = write(tmp_path, "B.md", "new", "")
    assert (tmp_path / "B.md").read_text() == "new"
    assert len(result["sha256"]) == 64


def test_write_file_rejects_a_stale_hash(tmp_path) -> None:
    (tmp_path / "A.md").write_text("old")

    with pytest.raises(StaleFileError):
        write(tmp_path, "A.md", "new", "0" * 64)
    assert (tmp_path / "A.md").read_text() == "old"


def mkdir(root, path: str):
    return asyncio.run(FileOps().mkdir({"root": str(root), "path": path}))


def move(root, path: str, destination: str):
    return asyncio.run(
        FileOps().move(
            {"root": str(root), "path": path, "destination": destination}
        )
    )


def trash(root, path: str):
    return asyncio.run(FileOps().trash({"root": str(root), "path": path}))


def test_walk_filters_extensions_and_skips_hidden_directories(tmp_path) -> None:
    notes = tmp_path / "notes"
    notes.mkdir()
    (notes / "A.md").write_text("# A\n")
    (notes / "image.png").write_bytes(b"\x89PNG")
    (tmp_path / ".obsidian").mkdir()
    (tmp_path / ".obsidian" / "config.md").write_text("x")
    (tmp_path / ".trash").mkdir()
    (tmp_path / ".trash" / "old.md").write_text("x")
    (tmp_path / "node_modules").mkdir()
    (tmp_path / "node_modules" / "dep.md").write_text("x")

    result = walk(tmp_path, extensions=["md"])

    assert result["path"] == str(tmp_path.resolve())
    assert [item["relativePath"] for item in result["files"]] == ["notes/A.md"]
    assert result["truncated"] is False


def test_walk_reports_truncation_when_the_cap_is_hit(tmp_path) -> None:
    for index in range(5):
        (tmp_path / f"{index}.md").write_text("x")

    result = walk(tmp_path, extensions=["md"], maxFiles=2)

    assert len(result["files"]) == 2
    assert result["truncated"] is True


def test_mkdir_creates_nested_directories_and_is_idempotent(tmp_path) -> None:
    result = mkdir(tmp_path, "vault/notes/deep")

    assert Path(result["path"]).is_dir()
    assert result["path"] == str((tmp_path / "vault" / "notes" / "deep").resolve())

    again = mkdir(tmp_path, "vault/notes/deep")
    assert again["path"] == result["path"]


def test_move_renames_without_overwriting(tmp_path) -> None:
    (tmp_path / "A.md").write_text("a")
    (tmp_path / "B.md").write_text("b")
    notes = tmp_path / "notes"
    notes.mkdir()

    result = move(tmp_path, "A.md", "notes/C.md")

    assert (notes / "C.md").read_text() == "a"
    assert result["path"] == str((notes / "C.md").resolve())

    with pytest.raises(FileExistsError):
        move(tmp_path, "notes/C.md", "B.md")


def test_trash_moves_the_file_into_dot_trash(tmp_path) -> None:
    source = tmp_path / "A.md"
    source.write_text("a")

    result = trash(tmp_path, "A.md")

    destination = Path(result["path"])
    assert destination.parent == (tmp_path / ".trash").resolve()
    assert destination.read_text() == "a"
    assert not source.exists()

    with pytest.raises(ValueError):
        trash(tmp_path, str(destination))


@pytest.mark.skipif(os.name == "nt", reason="symlink creation is not reliably available on Windows CI")
def test_read_dir_reports_final_symlink_target_type_and_path(tmp_path) -> None:
    real_directory = tmp_path / "real" / "docs"
    real_directory.mkdir(parents=True)
    real_file = real_directory / "README.md"
    real_file.write_text("# Docs\n")

    directory_link = tmp_path / "linked-docs"
    directory_link.symlink_to(real_directory, target_is_directory=True)
    directory_result = read_dir(tmp_path, "linked-docs")
    assert directory_result["targetPath"] == str(real_directory.resolve())
    assert directory_result["targetType"] == "directory"
    assert directory_result["path"] == str(real_directory.resolve())

    file_link = tmp_path / "readme-link"
    file_link.symlink_to(real_file)
    file_result = read_dir(tmp_path, "readme-link")
    assert file_result["targetPath"] == str(real_file.resolve())
    assert file_result["targetType"] == "file"
    assert file_result["path"] == str(real_directory.resolve())

    missing_target = tmp_path / "missing-target"
    broken_link = tmp_path / "broken-link"
    broken_link.symlink_to(missing_target)
    broken_result = read_dir(tmp_path, "broken-link")
    assert broken_result["targetPath"] == str(missing_target.resolve())
    assert broken_result["targetType"] == "missing"
    assert broken_result["path"] == str(tmp_path.resolve())

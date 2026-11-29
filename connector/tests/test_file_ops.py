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


def test_walk_without_extras_keeps_the_original_shape(tmp_path) -> None:
    notes = tmp_path / "notes"
    notes.mkdir()
    (notes / "A.md").write_text("[[B]]\n")
    (notes / "image.png").write_bytes(b"\x89PNG")

    result = walk(tmp_path)

    assert set(result) == {"path", "files", "truncated"}
    expected_keys = {"path", "relativePath", "name", "size", "modifiedMs"}
    assert all(set(item) == expected_keys for item in result["files"])


def test_walk_rejects_non_boolean_extras(tmp_path) -> None:
    with pytest.raises(ValueError):
        walk(tmp_path, includeLinks="yes")
    with pytest.raises(ValueError):
        walk(tmp_path, includeDirs=1)


def test_walk_include_links_parses_wikilinks_like_ios(tmp_path) -> None:
    (tmp_path / "Note.md").write_text(
        "[[Alpha]]\n"
        "[[Beta|shown alias]]\n"
        "[[Gamma#Heading]]\n"
        "[[alpha.md]]\n"
        "[[./Alpha.md]]\n"
        "[[Base\\Path\\Note.md]]\n"
        "[[#only-heading]]\n"
        "[[]]\n"
        "[[ |alias-only]]\n"
        "[[Missing Page]]\n"
        "inline `[[CodeSpan]]` text\n"
        "``x `[[InnerTick]]` y`` [[AfterSpan]]\n"
        "```\n"
        "[[Fenced]]\n"
        "```\n"
        "~~~\n"
        "[[TildeFenced]]\n"
        "~~~\n"
    )
    (tmp_path / "UPPER.MD").write_text("[[Upper]]\n")
    (tmp_path / "image.png").write_bytes(b"\x89PNG")
    (tmp_path / "Broken.md").write_bytes(b"\xff\xfe[[Still Linked]]\x00")

    result = walk(tmp_path, includeLinks=True)

    by_name = {item["name"]: item for item in result["files"]}
    assert by_name["Note.md"]["links"] == [
        "Alpha",
        "Beta",
        "Gamma",
        "Base\\Path\\Note.md",
        "Missing Page",
        "AfterSpan",
    ]
    assert by_name["UPPER.MD"]["links"] == ["Upper"]
    assert by_name["Broken.md"]["links"] == ["Still Linked"]
    assert "links" not in by_name["image.png"]


def test_walk_include_links_trims_like_swift_whitespaces(tmp_path) -> None:
    # Form feed must not be trimmed (Swift's .whitespaces does not strip it):
    # the first line is text, so the fence only opens on line 3 and swallows B.
    (tmp_path / "FormFeed.md").write_text("\x0c```\n[[A]]\n```\n[[B]]\n", encoding="utf-8")

    result = walk(tmp_path, includeLinks=True)

    by_name = {item["name"]: item for item in result["files"]}
    assert by_name["FormFeed.md"]["links"] == ["A"]


def test_walk_include_links_matches_ios_grapheme_delimiters(tmp_path) -> None:
    # Swift compares grapheme clusters: a bracket/backtick followed by a
    # combining mark is not a standalone delimiter, so neither form is a link.
    (tmp_path / "Combining.md").write_text("[[\u0301X]]\n", encoding="utf-8")
    (tmp_path / "Tick.md").write_text("`\u0301x` [[A]]\n", encoding="utf-8")

    result = walk(tmp_path, includeLinks=True)

    by_name = {item["name"]: item for item in result["files"]}
    assert by_name["Combining.md"]["links"] == []
    assert by_name["Tick.md"]["links"] == []


def _make_directory_tree(tmp_path) -> None:
    (tmp_path / "empty").mkdir()
    (tmp_path / "notes" / "deep").mkdir(parents=True)
    (tmp_path / "notes" / "A.md").write_text("[[B]]\n")
    (tmp_path / ".hidden").mkdir()
    (tmp_path / ".hidden" / "inside.md").write_text("x")
    (tmp_path / "node_modules").mkdir()
    (tmp_path / "node_modules" / "dep.md").write_text("x")


def test_walk_include_dirs_lists_visited_directories(tmp_path) -> None:
    _make_directory_tree(tmp_path)

    result = walk(tmp_path, includeDirs=True)

    assert [item["relativePath"] for item in result["dirs"]] == [
        "empty",
        "notes",
        "notes/deep",
    ]
    assert result["dirs"][0]["path"] == str((tmp_path / "empty").resolve())
    assert result["dirs"][1]["path"] == str((tmp_path / "notes").resolve())
    assert result["dirs"][2]["path"] == str((tmp_path / "notes" / "deep").resolve())
    assert all(item["path"] != str(tmp_path.resolve()) for item in result["dirs"])
    assert walk(tmp_path, includeDirs=True)["dirs"] == result["dirs"]


def test_walk_include_dirs_honors_skip_hidden(tmp_path) -> None:
    _make_directory_tree(tmp_path)

    visible = walk(tmp_path, includeDirs=True, skipHidden=False)

    assert [item["relativePath"] for item in visible["dirs"]] == [
        ".hidden",
        "empty",
        "notes",
        "notes/deep",
    ]


def test_walk_include_dirs_stops_collecting_after_truncation(tmp_path) -> None:
    (tmp_path / "a").mkdir()
    (tmp_path / "b").mkdir()
    (tmp_path / "a" / "one.md").write_text("x")
    (tmp_path / "b" / "two.md").write_text("x")

    result = walk(tmp_path, includeDirs=True, maxFiles=1)

    assert result["truncated"] is True
    assert [item["relativePath"] for item in result["dirs"]] == ["a"]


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

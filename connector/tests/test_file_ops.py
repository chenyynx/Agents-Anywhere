from __future__ import annotations

import asyncio
import base64
import json
import os
import shutil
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


def delete(root, path: str):
    return asyncio.run(FileOps().delete({"root": str(root), "path": path}))


def upload(root, path: str, offset: int, data: bytes, eof: bool = False, overwrite: bool = False):
    return asyncio.run(
        FileOps().upload(
            {
                "root": str(root),
                "path": path,
                "offset": offset,
                "dataBase64": base64.b64encode(data).decode("ascii"),
                "eof": eof,
                "overwrite": overwrite,
            }
        )
    )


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


def test_trash_moves_the_file_into_a_batch_that_keeps_its_relative_path(tmp_path) -> None:
    source = tmp_path / "A.md"
    source.write_text("a")

    result = trash(tmp_path, "A.md")

    destination = Path(result["path"])
    trash_dir = (tmp_path / ".trash").resolve()
    assert destination.parent.parent == trash_dir
    assert destination.parent.name == result["batch"]
    assert destination.read_text() == "a"
    assert result["relativePath"] == "A.md"
    assert result["previousPath"] == str(source.resolve())
    assert not source.exists()

    with pytest.raises(ValueError):
        trash(tmp_path, str(destination))


def test_trash_keeps_a_subdirectory_path_and_creates_its_parents(tmp_path) -> None:
    notes = tmp_path / "notes" / "deep"
    notes.mkdir(parents=True)
    source = notes / "A.md"
    source.write_text("a")

    result = trash(tmp_path, "notes/deep/A.md")

    destination = Path(result["path"])
    assert destination == (tmp_path / ".trash").resolve() / result["batch"] / "notes" / "deep" / "A.md"
    assert destination.read_text() == "a"
    assert result["relativePath"] == "notes/deep/A.md"


def test_trash_moves_a_directory_as_a_whole(tmp_path) -> None:
    folder = tmp_path / "notes"
    (folder / "deep").mkdir(parents=True)
    (folder / "A.md").write_text("a")
    (folder / "deep" / "B.md").write_text("b")

    result = trash(tmp_path, "notes")

    destination = Path(result["path"])
    assert destination.is_dir()
    assert (destination / "A.md").read_text() == "a"
    assert (destination / "deep" / "B.md").read_text() == "b"
    assert not folder.exists()
    assert result["relativePath"] == "notes"


def test_trash_keeps_hidden_path_segments(tmp_path) -> None:
    hidden = tmp_path / ".hidden"
    hidden.mkdir()
    (hidden / "A.md").write_text("a")

    result = trash(tmp_path, ".hidden/A.md")

    destination = Path(result["path"])
    assert destination.name == "A.md"
    assert destination.parent.name == ".hidden"
    assert destination.read_text() == "a"


def test_trash_uses_a_suffix_when_the_same_second_already_has_a_batch(tmp_path, monkeypatch) -> None:
    monkeypatch.setattr("connector.local.file_ops._timestamp", lambda: "20260101-000000")
    (tmp_path / "A.md").write_text("a")
    (tmp_path / "B.md").write_text("b")

    first = trash(tmp_path, "A.md")
    second = trash(tmp_path, "B.md")

    assert first["batch"] == "20260101-000000"
    assert second["batch"] == "20260101-000000-2"
    assert Path(first["path"]).read_text() == "a"
    assert Path(second["path"]).read_text() == "b"


def test_trash_writes_a_manifest_for_files_and_directories(tmp_path) -> None:
    (tmp_path / "A.md").write_text("a")
    (tmp_path / "notes").mkdir()
    (tmp_path / "notes" / "B.md").write_text("b")

    file_result = trash(tmp_path, "A.md")
    dir_result = trash(tmp_path, "notes")

    file_manifest = json.loads(
        (Path(file_result["path"]).parent / ".aa-trash.json").read_text(encoding="utf-8")
    )
    dir_manifest = json.loads(
        (Path(dir_result["path"]).parent / ".aa-trash.json").read_text(encoding="utf-8")
    )
    assert file_manifest == {"version": 1, "roots": ["A.md"]}
    assert dir_manifest == {"version": 1, "roots": ["notes"]}


def test_trash_walk_hides_the_manifest_by_default(tmp_path) -> None:
    (tmp_path / "A.md").write_text("a")
    result = trash(tmp_path, "A.md")

    default = walk(tmp_path, ".trash")
    visible = walk(tmp_path, ".trash", skipHidden=False, includeDirs=True)

    assert all(item["name"] != ".aa-trash.json" for item in default["files"])
    assert any(item["name"] == ".aa-trash.json" for item in visible["files"])
    assert Path(result["path"]).is_file()


def test_trash_rejects_the_reserved_manifest_name(tmp_path) -> None:
    (tmp_path / ".aa-trash.json").write_text("{}")

    with pytest.raises(ValueError, match="manifest"):
        trash(tmp_path, ".aa-trash.json")


def test_move_can_restore_a_whole_trashed_directory(tmp_path) -> None:
    notes = tmp_path / "notes"
    (notes / "deep").mkdir(parents=True)
    (notes / "A.md").write_text("a")
    (notes / "deep" / "B.md").write_text("b")
    trashed = trash(tmp_path, "notes")

    restored = move(tmp_path, trashed["path"], "notes")

    assert restored["path"] == str((tmp_path / "notes").resolve())
    assert (tmp_path / "notes" / "A.md").read_text() == "a"
    assert (tmp_path / "notes" / "deep" / "B.md").read_text() == "b"


def test_same_second_trash_keeps_one_manifest_per_batch(tmp_path, monkeypatch) -> None:
    monkeypatch.setattr("connector.local.file_ops._timestamp", lambda: "20260101-000000")
    (tmp_path / "A.md").write_text("a")
    (tmp_path / "B.md").write_text("b")

    first = trash(tmp_path, "A.md")
    second = trash(tmp_path, "B.md")

    assert first["batch"] != second["batch"]
    first_manifest = json.loads(
        (Path(first["path"]).parent / ".aa-trash.json").read_text(encoding="utf-8")
    )
    second_manifest = json.loads(
        (Path(second["path"]).parent / ".aa-trash.json").read_text(encoding="utf-8")
    )
    assert first_manifest["roots"] == ["A.md"]
    assert second_manifest["roots"] == ["B.md"]


def test_trash_retries_when_the_atomic_batch_claim_collides_once(tmp_path, monkeypatch) -> None:
    monkeypatch.setattr("connector.local.file_ops._timestamp", lambda: "20260101-000000")
    (tmp_path / "A.md").write_text("a")
    real_mkdir = Path.mkdir
    state = {"raised": False}

    def collide_once(self, *args, **kwargs):
        if (
            not state["raised"]
            and self.name == "20260101-000000"
            and self.parent.name == ".trash"
        ):
            state["raised"] = True
            raise FileExistsError(self)
        return real_mkdir(self, *args, **kwargs)

    monkeypatch.setattr(Path, "mkdir", collide_once)

    result = trash(tmp_path, "A.md")

    assert state["raised"] is True
    assert result["batch"] == "20260101-000000-2"
    assert Path(result["path"]).read_text() == "a"


def test_failed_trash_removes_the_empty_batch_scaffolding(tmp_path, monkeypatch) -> None:
    monkeypatch.setattr("connector.local.file_ops._timestamp", lambda: "20260101-000000")
    source = tmp_path / "notes" / "deep" / "A.md"
    source.parent.mkdir(parents=True)
    source.write_text("a")

    def boom(self, target):
        raise OSError("simulated rename failure")

    monkeypatch.setattr(Path, "rename", boom)

    with pytest.raises(OSError, match="simulated"):
        trash(tmp_path, "notes/deep/A.md")

    assert source.read_text() == "a"
    assert not (tmp_path / ".trash" / "20260101-000000").exists()


def test_trash_skips_a_non_directory_claiming_the_batch_name(tmp_path, monkeypatch) -> None:
    monkeypatch.setattr("connector.local.file_ops._timestamp", lambda: "20260101-000000")
    trash_dir = tmp_path / ".trash"
    trash_dir.mkdir()
    (trash_dir / "20260101-000000").write_text("occupied")
    (tmp_path / "A.md").write_text("a")

    result = trash(tmp_path, "A.md")

    assert result["batch"] == "20260101-000000-2"


def test_move_rejects_root_trash_and_paths_outside_the_workspace(tmp_path) -> None:
    (tmp_path / "A.md").write_text("a")
    outside = tmp_path.parent / f"{tmp_path.name}-outside"
    outside.mkdir()
    (outside / "B.md").write_text("b")
    try:
        with pytest.raises(ValueError, match="workspace root"):
            move(tmp_path, ".", "moved")
        with pytest.raises(ValueError, match="\\.trash"):
            move(tmp_path, ".trash", "trash-moved")
        with pytest.raises(ValueError, match="inside the workspace root"):
            move(tmp_path, str(outside / "B.md"), "B.md")
        with pytest.raises(ValueError, match="inside the workspace root"):
            move(tmp_path, "A.md", str(outside / "C.md"))
        with pytest.raises(ValueError, match="inside \\.trash"):
            move(tmp_path, "A.md", ".trash/A.md")
    finally:
        shutil.rmtree(outside)


@pytest.mark.skipif(os.name == "nt", reason="symlink creation is not reliably available on Windows CI")
def test_delete_refuses_a_symlink_that_escapes_dot_trash(tmp_path) -> None:
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("keep")
    batch = tmp_path / ".trash" / "20260101-000000"
    batch.mkdir(parents=True)
    (batch / "escape").symlink_to(outside, target_is_directory=True)

    with pytest.raises(ValueError, match="\\.trash"):
        delete(tmp_path, ".trash/20260101-000000/escape")

    assert (outside / "keep.txt").read_text() == "keep"


@pytest.mark.skipif(os.name == "nt", reason="symlink creation is not reliably available on Windows CI")
def test_purging_a_trashed_directory_does_not_follow_symlinks(tmp_path) -> None:
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("keep")
    notes = tmp_path / "notes"
    notes.mkdir()
    (notes / "A.md").write_text("a")
    (notes / "link").symlink_to(outside, target_is_directory=True)
    trashed = trash(tmp_path, "notes")

    delete(tmp_path, trashed["path"])

    assert not Path(trashed["path"]).exists()
    assert (outside / "keep.txt").read_text() == "keep"


def test_trash_rejects_paths_outside_the_workspace_and_missing_paths(tmp_path) -> None:
    outside = tmp_path.parent / f"{tmp_path.name}-outside.md"
    outside.write_text("x")
    try:
        with pytest.raises(ValueError):
            trash(tmp_path, str(outside))
        with pytest.raises(ValueError, match="workspace root"):
            trash(tmp_path, ".")
        with pytest.raises(FileNotFoundError):
            trash(tmp_path, "missing.md")
    finally:
        outside.unlink()


def test_move_renames_a_directory(tmp_path) -> None:
    folder = tmp_path / "notes"
    folder.mkdir()
    (folder / "A.md").write_text("a")
    target = tmp_path / "archive"
    target.mkdir()

    result = move(tmp_path, "notes", "archive/notes")

    assert (target / "notes" / "A.md").read_text() == "a"
    assert result["path"] == str((target / "notes").resolve())
    assert not folder.exists()


def test_move_refuses_an_existing_destination_or_moving_a_directory_into_itself(tmp_path) -> None:
    (tmp_path / "A.md").write_text("a")
    (tmp_path / "notes").mkdir()
    (tmp_path / "notes" / "B.md").write_text("b")

    with pytest.raises(FileExistsError):
        move(tmp_path, "A.md", "notes")

    with pytest.raises(ValueError):
        move(tmp_path, "notes", "notes/deep")


def test_move_can_restore_a_path_out_of_dot_trash(tmp_path) -> None:
    (tmp_path / "notes").mkdir()
    (tmp_path / "notes" / "A.md").write_text("a")
    trashed = trash(tmp_path, "notes/A.md")

    restored = move(tmp_path, trashed["path"], "notes/A.md")

    assert (tmp_path / "notes" / "A.md").read_text() == "a"
    assert restored["path"] == str((tmp_path / "notes" / "A.md").resolve())
    assert not Path(trashed["path"]).exists()


def test_delete_only_removes_paths_inside_dot_trash(tmp_path) -> None:
    (tmp_path / "A.md").write_text("a")
    (tmp_path / "notes").mkdir()
    (tmp_path / "notes" / "B.md").write_text("b")
    trashed_file = trash(tmp_path, "A.md")
    trashed_dir = trash(tmp_path, "notes")

    with pytest.raises(ValueError):
        delete(tmp_path, "A.md")
    with pytest.raises(ValueError):
        delete(tmp_path, ".trash")
    with pytest.raises(ValueError):
        delete(tmp_path, ".trash/../A.md")
    with pytest.raises(FileNotFoundError):
        delete(tmp_path, ".trash/missing.md")

    file_result = delete(tmp_path, trashed_file["path"])
    assert file_result["deleted"] is True
    assert not Path(trashed_file["path"]).exists()

    dir_result = delete(tmp_path, trashed_dir["path"])
    assert dir_result["deleted"] is True
    assert not Path(trashed_dir["path"]).exists()


def test_upload_concatenates_chunks_in_order(tmp_path) -> None:
    first = upload(tmp_path, ".aa-upload-photo.bin", 0, b"abc")
    second = upload(tmp_path, ".aa-upload-photo.bin", 3, b"def", eof=True)

    assert first["size"] == 3
    assert first["done"] is False
    assert second["size"] == 6
    assert second["done"] is True
    assert (tmp_path / ".aa-upload-photo.bin").read_bytes() == b"abcdef"


def test_upload_rejects_an_offset_that_does_not_match_the_file_size(tmp_path) -> None:
    upload(tmp_path, ".aa-upload-photo.bin", 0, b"abc")

    with pytest.raises(ValueError, match="offset mismatch"):
        upload(tmp_path, ".aa-upload-photo.bin", 1, b"def")
    with pytest.raises(ValueError, match="does not match an existing upload"):
        upload(tmp_path, ".aa-upload-missing.bin", 2, b"def")


def test_upload_rejects_appending_to_a_regular_file(tmp_path) -> None:
    (tmp_path / "note.md").write_text("hello")

    with pytest.raises(ValueError, match="upload sidecars"):
        upload(tmp_path, "note.md", 5, b"!")
    assert (tmp_path / "note.md").read_text() == "hello"


def test_upload_respects_the_overwrite_flag_on_the_first_block(tmp_path) -> None:
    (tmp_path / "photo.bin").write_bytes(b"old")

    with pytest.raises(FileExistsError):
        upload(tmp_path, "photo.bin", 0, b"new")

    result = upload(tmp_path, "photo.bin", 0, b"new", eof=True, overwrite=True)
    assert result["size"] == 3
    assert (tmp_path / "photo.bin").read_bytes() == b"new"


def test_upload_rejects_oversized_chunks_and_cleans_up_an_oversized_file(tmp_path, monkeypatch) -> None:
    with pytest.raises(ValueError, match="512 KiB"):
        upload(tmp_path, "big.bin", 0, b"x" * (512 * 1024 + 1))

    monkeypatch.setattr("connector.local.file_ops.MAX_UPLOAD_BYTES", 10)
    upload(tmp_path, ".aa-upload-grow.bin", 0, b"12345")
    with pytest.raises(ValueError, match="100 MB"):
        upload(tmp_path, ".aa-upload-grow.bin", 5, b"678901")
    assert not (tmp_path / ".aa-upload-grow.bin").exists()


def test_upload_rejects_invalid_base64_and_a_missing_parent(tmp_path) -> None:
    with pytest.raises(ValueError, match="valid base64"):
        asyncio.run(
            FileOps().upload(
                {"root": str(tmp_path), "path": "A.bin", "offset": 0, "dataBase64": "***"}
            )
        )
    with pytest.raises(FileNotFoundError):
        upload(tmp_path, "missing/A.bin", 0, b"abc")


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

from __future__ import annotations

import asyncio
import pathlib

import pytest

import connector.local.search_index as search_index
from connector.local.file_ops import FileOps


@pytest.fixture(autouse=True)
def _index_env(tmp_path, monkeypatch):
    monkeypatch.setenv("AGENT_CONNECTOR_DATA_DIR", str(tmp_path / "connector-data"))
    # Every search must see the file mutation in the same test.
    monkeypatch.setattr(search_index, "REFRESH_CACHE_SECONDS", 0.0)


def _vault(tmp_path: pathlib.Path) -> pathlib.Path:
    root = tmp_path / "vault"
    (root / "notes").mkdir(parents=True)
    (root / "潘琪案.md").write_text("# 潘琪案\n\n今天开庭，证据清单已经整理。\n", encoding="utf-8")
    (root / "project.md").write_text("# Project Notes\n\nThe deployment pipeline is green.\n", encoding="utf-8")
    (root / "notes" / "nested.md").write_text("# Nested\n\nalpha beta gamma\n", encoding="utf-8")
    (root / ".trash" / "old").mkdir(parents=True)
    (root / ".trash" / "old" / "hidden.md").write_text("# hidden\n\nsecret\n", encoding="utf-8")
    (root / ".hidden.md").write_text("# hidden\n\nsecret\n", encoding="utf-8")
    return root


def test_search_cjk_and_english(tmp_path):
    root = _vault(tmp_path)
    cjk = search_index.search_notes(
        root=root, folder="", query="潘琪", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert [item["path"] for item in cjk["results"]] == ["潘琪案.md"]
    assert "<mark>潘琪</mark>" in cjk["results"][0]["snippet"]
    assert cjk["results"][0]["sha256"]

    english = search_index.search_notes(
        root=root, folder="", query="deployment", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert [item["path"] for item in english["results"]] == ["project.md"]
    assert "<mark>deployment</mark>" in english["results"][0]["snippet"]

    missing = search_index.search_notes(
        root=root, folder="", query="zzzz-not-there", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert missing["results"] == []


def test_search_respects_folder_and_ignores_hidden(tmp_path):
    root = _vault(tmp_path)
    nested = search_index.search_notes(
        root=root,
        folder="notes",
        query="alpha",
        limit=10,
        offset=0,
        snippet_chars=120,
        mode="all",
    )
    assert [item["path"] for item in nested["results"]] == ["notes/nested.md"]

    hidden = search_index.search_notes(
        root=root, folder="", query="secret", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert hidden["results"] == []


def test_index_reconciles_changed_and_removed_files(tmp_path):
    root = _vault(tmp_path)
    first = search_index.search_notes(
        root=root, folder="", query="alpha", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert first["total"] == 1

    (root / "notes" / "nested.md").write_text("# Nested\n\ndelta epsilon\n", encoding="utf-8")
    second = search_index.search_notes(
        root=root, folder="", query="delta", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert [item["path"] for item in second["results"]] == ["notes/nested.md"]
    old = search_index.search_notes(
        root=root, folder="", query="alpha", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert old["results"] == []

    (root / "notes" / "nested.md").unlink()
    removed = search_index.search_notes(
        root=root, folder="", query="delta", limit=10, offset=0, snippet_chars=120, mode="all"
    )
    assert removed["results"] == []


def test_file_ops_search_and_read_bytes(tmp_path):
    root = _vault(tmp_path)
    ops = FileOps()

    async def run():
        result = await ops.search(
            {"root": str(root), "path": str(root), "query": "潘琪", "limit": 5}
        )
        assert result["total"] == 1
        raw = await ops.read_bytes(
            {"root": str(root), "path": str(root / "project.md"), "maxBytes": 1024}
        )
        assert raw["size"] > 0
        assert raw["dataBase64"]
        assert raw["mediaType"] == "text/markdown"

    asyncio.run(run())

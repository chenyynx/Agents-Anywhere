from __future__ import annotations

import asyncio
import base64

import pytest
from agent_server.core.mcp_models import WikiVault
from agent_server.services import wiki_mcp
from agent_server.services.mcp_context import (
    MCPPrincipal,
    MCPRuntime,
    set_runtime,
)
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import ImageContent


class FakeStore:
    def __init__(self, vault: WikiVault) -> None:
        self.vault = vault
        self.audits: list[dict[str, object]] = []

    async def get_wiki_vault(self, user_id: str, vault_id: str) -> WikiVault:
        if vault_id != self.vault.id:
            raise KeyError(vault_id)
        return self.vault

    async def append_mcp_audit(self, **kwargs) -> None:
        self.audits.append(kwargs)


class FakeRpc:
    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, object]]] = []

    async def request(self, connector_id, method, params, timeout=60):
        self.calls.append((method, params))
        if method == "fs.readText":
            return {
                "content": "hello",
                "sha256": "hash-1",
                "size": 5,
                "truncated": False,
                "binary": False,
                "path": params["path"],
            }
        if method == "fs.writeFile":
            return {"sha256": "hash-2", "bytesWritten": 5}
        if method == "fs.search":
            return {"results": [{"path": "note.md"}], "total": 1}
        if method == "fs.readDir":
            return {
                "entries": [
                    {"name": "note.md", "path": "/vault/note.md", "type": "file", "size": 5}
                ]
            }
        if method == "fs.readBytes":
            return {
                "dataBase64": base64.b64encode(b"# hello").decode(),
                "mediaType": "text/markdown",
                "size": 7,
            }
        if method == "fs.trash":
            return {"path": "/vault/.trash/20261202-120000/note.md"}
        return {}


def _vault(sensitive: bool = False) -> WikiVault:
    return WikiVault(
        id="vault-1",
        user_id="user-1",
        connector_id="conn-1",
        root="/vault",
        name="SecondBrain",
        sensitive=sensitive,
        created_at="now",
        updated_at="now",
        last_seen_at="now",
    )


def _runtime(
    *,
    scopes: tuple[str, ...] = ("wiki:read", "wiki:write"),
    sensitive: bool = False,
) -> tuple[FakeStore, FakeRpc]:
    store = FakeStore(_vault(sensitive=sensitive))
    rpc = FakeRpc()
    principal = MCPPrincipal(
        user_id="user-1",
        client_id="client-1",
        grant_id="grant-1",
        token_id="token-1",
        scopes=scopes,
        vault_ids=("vault-1",),
    )
    set_runtime(MCPRuntime(principal=principal, store=store, rpc=rpc))
    return store, rpc


def test_read_note_resolves_path_inside_vault():
    store, rpc = _runtime()
    try:
        result = asyncio.run(wiki_mcp.wiki_read_note(vault_id="vault-1", path="note.md"))
        assert '"content": "hello"' in result
        assert rpc.calls[0][0] == "fs.readText"
        assert rpc.calls[0][1]["path"] == "/vault/note.md"
        assert len(store.audits) == 1
        assert store.audits[0]["outcome"] == "ok"
    finally:
        set_runtime(None)


def test_write_requires_base_hash_and_forwards_if_match():
    _store, rpc = _runtime()
    try:
        with pytest.raises(ToolError, match="base_hash is required"):
            asyncio.run(
                wiki_mcp.wiki_write_note(
                    vault_id="vault-1", path="note.md", content="new", base_hash=""
                )
            )
        result = asyncio.run(
            wiki_mcp.wiki_write_note(
                vault_id="vault-1", path="note.md", content="new", base_hash="hash-1"
            )
        )
        assert '"sha256": "hash-2"' in result
        assert rpc.calls[-1][1]["ifMatch"] == "hash-1"
    finally:
        set_runtime(None)


def test_path_traversal_is_rejected():
    _store, _rpc = _runtime()
    try:
        for path in ("../outside.md", "/etc/passwd", "~/.ssh/id_rsa"):
            with pytest.raises(ToolError, match="relative to the vault|inside the vault"):
                asyncio.run(wiki_mcp.wiki_read_note(vault_id="vault-1", path=path))
    finally:
        set_runtime(None)


def test_ungranted_vault_is_rejected():
    _store, _rpc = _runtime()
    try:
        with pytest.raises(ToolError, match="vault_not_granted"):
            asyncio.run(wiki_mcp.wiki_read_note(vault_id="other", path="note.md"))
    finally:
        set_runtime(None)


def test_scope_enforcement():
    _store, _rpc = _runtime(scopes=("wiki:read",))
    try:
        with pytest.raises(ToolError, match="wiki:write scope"):
            asyncio.run(
                wiki_mcp.wiki_write_note(
                    vault_id="vault-1", path="note.md", content="x", base_hash="hash-1"
                )
            )
    finally:
        set_runtime(None)


def test_sensitive_vault_requires_persona_scope():
    _store, _rpc = _runtime(scopes=("wiki:read",), sensitive=True)
    try:
        with pytest.raises(ToolError, match="persona_read_required"):
            asyncio.run(wiki_mcp.wiki_list_dir(vault_id="vault-1", path=""))
    finally:
        set_runtime(None)


def test_search_forwards_folder_and_limits():
    _store, rpc = _runtime()
    try:
        result = asyncio.run(
            wiki_mcp.wiki_search(vault_id="vault-1", query="hello", folder="notes", limit=500)
        )
        assert '"total": 1' in result
        method, params = rpc.calls[-1]
        assert method == "fs.search"
        assert params["path"] == "/vault/notes"
        assert params["limit"] == 50
    finally:
        set_runtime(None)


def test_attachment_text_and_image():
    _store, _rpc = _runtime()
    try:
        text = asyncio.run(
            wiki_mcp.wiki_read_attachment(vault_id="vault-1", path="note.md")
        )
        assert '"content": "# hello"' in text
    finally:
        set_runtime(None)


def test_attachment_image_returns_image_content():
    _store, rpc = _runtime()

    async def fake_request(connector_id, method, params, timeout=60):
        return {
            "dataBase64": base64.b64encode(b"\x89PNG").decode(),
            "mediaType": "image/png",
            "size": 4,
        }

    rpc.request = fake_request
    try:
        result = asyncio.run(
            wiki_mcp.wiki_read_attachment(vault_id="vault-1", path="photo.png")
        )
        assert isinstance(result, ImageContent)
        assert result.mime_type == "image/png"
    finally:
        set_runtime(None)

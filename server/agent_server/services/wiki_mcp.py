"""Wiki Anywhere tool implementations.

Every tool resolves one vault from the caller's grant, keeps paths inside that
vault, forwards to the connector's fs RPC, and writes an audit row. The MCP
transport layer only authenticates the request; all authorization decisions
live here.
"""

from __future__ import annotations

import functools
import json
import mimetypes
import ntpath
import posixpath
import re
import time
from typing import Any

from loguru import logger
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import ImageContent

from agent_server.core.mcp_models import (
    SCOPE_PERSONA_READ,
    SCOPE_WIKI_READ,
    SCOPE_WIKI_WRITE,
    WikiVault,
)
from agent_server.services.connector_rpc import ConnectorServiceError
from agent_server.services.mcp_context import current_runtime
from agent_server.services.workspace import request_connector

MAX_NOTE_BYTES = 1_048_576
MAX_WRITE_BYTES = 2 * 1024 * 1024
MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024
MAX_SEARCH_LIMIT = 50
MAX_DIR_LIMIT = 200
_WINDOWS_DRIVE_RE = re.compile(r"^[A-Za-z]:")


def _connector_scope_id(connector_id: str) -> str:
    return f"browse_{connector_id}"


def _looks_windows(root: str) -> bool:
    return bool(_WINDOWS_DRIVE_RE.match(root)) or root.startswith(("\\\\", "//")) or (
        "\\" in root and not root.startswith("/")
    )


def _vault_path(root: str, relative: str) -> str:
    """Resolve a client-supplied path and prove it stays inside the vault."""
    raw = (relative or "").replace("\\", "/").strip()
    if not raw or raw == ".":
        parts: list[str] = []
    else:
        if raw.startswith(("/", "~")) or _WINDOWS_DRIVE_RE.match(raw):
            raise ToolError("path must be relative to the vault")
        parts = [part for part in raw.split("/") if part not in ("", ".")]
        if any(part == ".." for part in parts):
            raise ToolError("path must stay inside the vault")
    if _looks_windows(root):
        norm = ntpath.normpath(root)
        joined = ntpath.join(norm, *parts) if parts else norm
        prefix = norm.rstrip("\\/") + "\\"
        if joined.lower() != norm.lower() and not joined.lower().startswith(prefix.lower()):
            raise ToolError("path must stay inside the vault")
        return joined
    norm = posixpath.normpath(root)
    joined = posixpath.join(norm, *parts) if parts else norm
    prefix = norm.rstrip("/") + "/"
    if joined != norm and not joined.startswith(prefix):
        raise ToolError("path must stay inside the vault")
    return joined


def _relative_path(root: str, absolute: str) -> str:
    if _looks_windows(root):
        return ntpath.relpath(absolute, root).replace("\\", "/")
    return posixpath.relpath(absolute, root)


def _json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True)


def _require_read() -> None:
    if not current_runtime().principal.has_scope(SCOPE_WIKI_READ):
        raise ToolError("wiki:read scope is required")


def _require_write() -> None:
    if not current_runtime().principal.has_scope(SCOPE_WIKI_WRITE):
        raise ToolError("wiki:write scope is required")


async def _vault(vault_id: str) -> WikiVault:
    runtime = current_runtime()
    if vault_id not in runtime.principal.vault_ids:
        raise ToolError("vault_not_granted: this client is not authorized for that vault")
    try:
        vault = await runtime.store.get_wiki_vault(runtime.principal.user_id, vault_id)
    except KeyError:
        raise ToolError("vault_not_found") from None
    if vault.sensitive and not runtime.principal.has_scope(SCOPE_PERSONA_READ):
        raise ToolError("persona_read_required: this vault is marked sensitive")
    return vault


async def _fs(vault: WikiVault, method: str, *, path: str, **params: Any) -> Any:
    runtime = current_runtime()
    try:
        return await request_connector(
            runtime.rpc,
            vault.connector_id,
            method,
            {
                "sessionId": _connector_scope_id(vault.connector_id),
                "root": vault.root,
                "path": path,
                **params,
            },
            timeout=60,
        )
    except ConnectorServiceError as exc:
        raise ToolError(exc.detail) from exc


def audited(tool_name: str):
    """Audit one tool call without ever masking its result or error."""

    def decorator(fn):
        @functools.wraps(fn)
        async def wrapper(**kwargs: Any):
            runtime = current_runtime()
            started = time.monotonic()
            outcome = "ok"
            try:
                return await fn(**kwargs)
            except Exception as exc:  # noqa: BLE001 - audit then re-raise
                outcome = f"error:{type(exc).__name__}"
                raise
            finally:
                vault_id = kwargs.get("vault_id")
                path = kwargs.get("path") or kwargs.get("destination") or kwargs.get("trash_path")
                try:
                    await runtime.store.append_mcp_audit(
                        user_id=runtime.principal.user_id,
                        client_id=runtime.principal.client_id,
                        resource_key="wiki-anywhere",
                        vault_id=vault_id if isinstance(vault_id, str) else None,
                        tool=tool_name,
                        path=path if isinstance(path, str) else None,
                        outcome=outcome,
                        latency_ms=int((time.monotonic() - started) * 1000),
                        ip=runtime.ip,
                    )
                except Exception:  # noqa: BLE001 - auditing must not fail the call
                    logger.exception("failed to append MCP audit tool={}", tool_name)

        return wrapper

    return decorator


@audited("wiki_list_vaults")
async def wiki_list_vaults() -> str:
    """List the Wiki vaults this client is allowed to access."""
    _require_read()
    runtime = current_runtime()
    vaults: list[dict[str, Any]] = []
    for vault_id in runtime.principal.vault_ids:
        try:
            vault = await runtime.store.get_wiki_vault(runtime.principal.user_id, vault_id)
        except KeyError:
            continue
        if vault.sensitive and not runtime.principal.has_scope(SCOPE_PERSONA_READ):
            continue
        vaults.append(
            {
                "id": vault.id,
                "name": vault.name,
                "sensitive": vault.sensitive,
                "last_seen_at": vault.last_seen_at,
            }
        )
    return _json({"vaults": vaults})


@audited("wiki_search")
async def wiki_search(
    vault_id: str,
    query: str,
    folder: str = "",
    limit: int = 20,
    offset: int = 0,
    snippet_chars: int = 200,
    mode: str = "all",
) -> str:
    """Full-text search a Wiki vault. Returns matching notes with snippets."""
    _require_read()
    if not query.strip():
        raise ToolError("query is required")
    limit = max(1, min(int(limit), MAX_SEARCH_LIMIT))
    offset = max(0, int(offset))
    snippet_chars = max(40, min(int(snippet_chars), 300))
    if mode not in ("all", "any", "phrase"):
        raise ToolError("mode must be all, any or phrase")
    vault = await _vault(vault_id)
    folder_path = _vault_path(vault.root, folder) if folder else vault.root
    result = await _fs(
        vault,
        "fs.search",
        path=folder_path,
        query=query,
        limit=limit,
        offset=offset,
        snippetChars=snippet_chars,
        mode=mode,
    )
    return _json(result)


@audited("wiki_list_dir")
async def wiki_list_dir(
    vault_id: str,
    path: str = "",
    limit: int = 100,
    offset: int = 0,
) -> str:
    """List one folder inside a Wiki vault (folders and files, paginated)."""
    _require_read()
    limit = max(1, min(int(limit), MAX_DIR_LIMIT))
    offset = max(0, int(offset))
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, path)
    result = await _fs(vault, "fs.readDir", path=target)
    entries = []
    for entry in result.get("entries", []):
        entry_path = entry.get("path", "")
        relative = _relative_path(vault.root, entry_path) if entry_path else entry.get("name", "")
        if relative.startswith(".trash") or "/.trash/" in relative:
            continue
        if any(part.startswith(".") for part in relative.split("/")):
            continue
        entries.append(
            {
                "name": entry.get("name"),
                "path": relative,
                "type": entry.get("type"),
                "size": entry.get("size"),
            }
        )
    page = entries[offset : offset + limit]
    return _json(
        {
            "path": _relative_path(vault.root, target) if target != vault.root else "",
            "entries": page,
            "total": len(entries),
            "truncated": offset + limit < len(entries),
        }
    )


@audited("wiki_read_note")
async def wiki_read_note(vault_id: str, path: str) -> str:
    """Read one Markdown note. Returns its text and the SHA-256 hash for writes."""
    _require_read()
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, path)
    result = await _fs(vault, "fs.readText", path=target, maxBytes=MAX_NOTE_BYTES)
    if result.get("truncated") or result.get("binary"):
        raise ToolError("note is too large or is not UTF-8 text")
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "content": result.get("content", ""),
            "sha256": result.get("sha256"),
            "size": result.get("size"),
        }
    )


@audited("wiki_write_note")
async def wiki_write_note(vault_id: str, path: str, content: str, base_hash: str) -> str:
    """Replace a note's content. base_hash must be the sha256 returned by wiki_read_note."""
    _require_write()
    if not base_hash:
        raise ToolError("base_hash is required: call wiki_read_note first")
    if len(content.encode("utf-8")) > MAX_WRITE_BYTES:
        raise ToolError("content is larger than 2 MB")
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, path)
    result = await _fs(vault, "fs.writeFile", path=target, content=content, ifMatch=base_hash)
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "sha256": result.get("sha256"),
            "bytes_written": result.get("bytesWritten"),
        }
    )


@audited("wiki_append_note")
async def wiki_append_note(
    vault_id: str, path: str, content: str, base_hash: str | None = None
) -> str:
    """Append text to a note without rewriting the whole note."""
    _require_write()
    if len(content.encode("utf-8")) > MAX_WRITE_BYTES:
        raise ToolError("content is larger than 2 MB")
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, path)
    current = await _fs(vault, "fs.readText", path=target, maxBytes=MAX_WRITE_BYTES)
    if current.get("truncated") or current.get("binary"):
        raise ToolError("note is too large or is not UTF-8 text")
    current_hash = current.get("sha256")
    if base_hash and base_hash != current_hash:
        raise ToolError(f"stale: note changed on disk (current sha256={current_hash})")
    existing = current.get("content", "")
    separator = "" if existing.endswith("\n") or not existing else "\n"
    updated = f"{existing}{separator}{content}"
    result = await _fs(
        vault, "fs.writeFile", path=target, content=updated, ifMatch=current_hash
    )
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "sha256": result.get("sha256"),
            "bytes_written": result.get("bytesWritten"),
        }
    )


@audited("wiki_create_note")
async def wiki_create_note(vault_id: str, path: str, content: str = "") -> str:
    """Create a new note. Fails if the path already exists."""
    _require_write()
    if len(content.encode("utf-8")) > MAX_WRITE_BYTES:
        raise ToolError("content is larger than 2 MB")
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, path)
    result = await _fs(vault, "fs.writeFile", path=target, content=content, ifMatch="")
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "sha256": result.get("sha256"),
            "bytes_written": result.get("bytesWritten"),
        }
    )


@audited("wiki_move")
async def wiki_move(vault_id: str, path: str, destination: str) -> str:
    """Move or rename a file or folder inside the vault."""
    _require_write()
    vault = await _vault(vault_id)
    source = _vault_path(vault.root, path)
    target = _vault_path(vault.root, destination)
    result = await _fs(vault, "fs.move", path=source, destination=target)
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "previous_path": _relative_path(vault.root, source),
            "result": result,
        }
    )


@audited("wiki_trash")
async def wiki_trash(vault_id: str, path: str) -> str:
    """Move a file or folder to the vault trash (recoverable)."""
    _require_write()
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, path)
    result = await _fs(vault, "fs.trash", path=target)
    trashed = result.get("path", "")
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "trash_path": _relative_path(vault.root, trashed) if trashed else None,
        }
    )


@audited("wiki_restore")
async def wiki_restore(vault_id: str, trash_path: str, destination: str | None = None) -> str:
    """Restore an item from the vault trash."""
    _require_write()
    vault = await _vault(vault_id)
    source = _vault_path(vault.root, trash_path)
    if not _relative_path(vault.root, source).startswith(".trash/"):
        raise ToolError("trash_path must point inside .trash")
    target = _vault_path(vault.root, destination or _trash_original_path(trash_path))
    result = await _fs(vault, "fs.move", path=source, destination=target)
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "previous_path": _relative_path(vault.root, source),
            "result": result,
        }
    )


def _trash_original_path(trash_path: str) -> str:
    parts = [part for part in trash_path.replace("\\", "/").split("/") if part]
    if len(parts) >= 3 and parts[0] == ".trash":
        return "/".join(parts[2:])
    return parts[-1] if parts else "restored"


@audited("wiki_list_attachments")
async def wiki_list_attachments(
    vault_id: str, folder: str = "", limit: int = 100, offset: int = 0
) -> str:
    """List non-Markdown attachments in a vault folder."""
    _require_read()
    limit = max(1, min(int(limit), MAX_DIR_LIMIT))
    offset = max(0, int(offset))
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, folder)
    result = await _fs(vault, "fs.walk", path=target, maxFiles=5000)
    items = []
    for file in result.get("files", []):
        relative = file.get("relativePath", "")
        if relative.lower().endswith(".md"):
            continue
        if relative.startswith(".trash") or "/.trash/" in relative:
            continue
        if any(part.startswith(".") for part in relative.split("/")):
            continue
        items.append(
            {
                "path": relative,
                "name": file.get("name"),
                "size": file.get("size"),
                "modified_ms": file.get("modifiedMs"),
            }
        )
    page = items[offset : offset + limit]
    return _json(
        {
            "path": _relative_path(vault.root, target) if target != vault.root else "",
            "attachments": page,
            "total": len(items),
            "truncated": offset + limit < len(items),
        }
    )


@audited("wiki_read_attachment")
async def wiki_read_attachment(
    vault_id: str, path: str, max_bytes: int = MAX_ATTACHMENT_BYTES
) -> str | ImageContent:
    """Read an attachment. Images are returned as image content; text as text."""
    _require_read()
    max_bytes = max(1, min(int(max_bytes), MAX_ATTACHMENT_BYTES))
    vault = await _vault(vault_id)
    target = _vault_path(vault.root, path)
    result = await _fs(vault, "fs.readBytes", path=target, maxBytes=max_bytes)
    data_b64 = result.get("dataBase64", "")
    media_type = result.get("mediaType") or mimetypes.guess_type(target)[0] or "application/octet-stream"
    size = result.get("size", 0)
    if media_type.startswith("image/"):
        return ImageContent(type="image", data=data_b64, mimeType=media_type)
    if media_type.startswith("text/") or media_type in ("application/json", "application/xml"):
        import base64

        text = base64.b64decode(data_b64, validate=True).decode("utf-8", errors="replace")
        return _json(
            {
                "path": _relative_path(vault.root, target),
                "media_type": media_type,
                "size": size,
                "content": text,
            }
        )
    return _json(
        {
            "path": _relative_path(vault.root, target),
            "media_type": media_type,
            "size": size,
            "binary": True,
            "note": "binary attachment; use the AA app to download it",
        }
    )


WIKI_TOOLS = (
    wiki_list_vaults,
    wiki_search,
    wiki_list_dir,
    wiki_read_note,
    wiki_write_note,
    wiki_append_note,
    wiki_create_note,
    wiki_move,
    wiki_trash,
    wiki_restore,
    wiki_list_attachments,
    wiki_read_attachment,
)

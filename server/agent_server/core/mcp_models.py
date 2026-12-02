"""Internal models shared by the MCP repository, OAuth consent and tools."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

WIKI_RESOURCE_KEY = "wiki-anywhere"
WIKI_DISPLAY_NAME = "Wiki Anywhere"
WIKI_ENDPOINT_PATH = "/api/v2/mcp/wiki"

SCOPE_WIKI_READ = "wiki:read"
SCOPE_WIKI_WRITE = "wiki:write"
SCOPE_PERSONA_READ = "persona:read"

WIKI_SCOPES: tuple[str, ...] = (
    SCOPE_WIKI_READ,
    SCOPE_WIKI_WRITE,
    SCOPE_PERSONA_READ,
)

# Scopes a client must hold for each tool. `persona:read` additionally gates
# sensitive vaults; it is never implied by `wiki:read`.
READ_TOOLS = {
    "wiki_list_vaults",
    "wiki_search",
    "wiki_list_dir",
    "wiki_read_note",
    "wiki_list_attachments",
    "wiki_read_attachment",
}
WRITE_TOOLS = {
    "wiki_write_note",
    "wiki_append_note",
    "wiki_create_note",
    "wiki_move",
    "wiki_trash",
    "wiki_restore",
}


@dataclass(frozen=True, slots=True)
class WikiVault:
    id: str
    user_id: str
    connector_id: str
    root: str
    name: str
    sensitive: bool
    created_at: str
    updated_at: str
    last_seen_at: str


@dataclass(frozen=True, slots=True)
class MCPOAuthClient:
    client_id: str
    name: str
    redirect_uris: tuple[str, ...]
    scopes: tuple[str, ...]
    source: str
    token_endpoint_auth_method: str
    has_secret: bool
    metadata: dict[str, Any] = field(default_factory=dict)

    def allows_redirect(self, uri: str) -> bool:
        return uri in self.redirect_uris


@dataclass(frozen=True, slots=True)
class MCPResource:
    key: str
    display_name: str
    endpoint: str
    scopes: tuple[str, ...]
    risk: str
    enabled: bool


@dataclass(frozen=True, slots=True)
class MCPGrant:
    id: str
    user_id: str
    client_id: str
    resource_key: str
    scopes: tuple[str, ...]
    selector: dict[str, Any] = field(default_factory=dict)
    created_at: str = ""
    updated_at: str = ""
    revoked_at: str | None = None

    @property
    def vault_ids(self) -> tuple[str, ...]:
        raw = self.selector.get("vault_ids") if isinstance(self.selector, dict) else None
        if not isinstance(raw, list):
            return ()
        return tuple(item for item in raw if isinstance(item, str))


@dataclass(frozen=True, slots=True)
class MCPToken:
    id: str
    grant_id: str
    client_id: str
    user_id: str
    resource_key: str
    scopes: tuple[str, ...]
    expires_at: str
    refresh_expires_at: str | None
    revoked_at: str | None
    last_used_at: str | None
    created_at: str


def scopes_from_json(value: Any) -> tuple[str, ...]:
    if not isinstance(value, list):
        return ()
    return tuple(item for item in value if isinstance(item, str) and item)


def selector_from_json(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}

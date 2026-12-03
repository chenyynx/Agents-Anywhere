"""Persistence for MCP resources, grants, tokens, audit and Wiki vaults."""

from __future__ import annotations

import hashlib
import secrets
from datetime import UTC, datetime, timedelta
from typing import Any

from sqlalchemy import delete, select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert

from agent_server.core.mcp_models import (
    MCPGrant,
    MCPOAuthClient,
    MCPResource,
    MCPToken,
    WikiVault,
    scopes_from_json,
    selector_from_json,
)
from agent_server.core.utc import utc_now
from agent_server.infra.repositories.oauth import (
    _normalize_redirect_uri,
    _oauth_code_hash,
    _pkce_challenge,
)
from agent_server.infra.repositories.store_support import *


def _hash_token(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def _iso_after(seconds: int) -> str:
    return (datetime.now(UTC) + timedelta(seconds=seconds)).isoformat().replace("+00:00", "Z")


def _wiki_vault_from_row(row: Any) -> WikiVault:
    return WikiVault(
        id=row["id"],
        user_id=row["user_id"],
        connector_id=row["connector_id"],
        root=row["root"],
        name=row["name"],
        sensitive=bool(row["sensitive"]),
        created_at=row["created_at"],
        updated_at=row["updated_at"],
        last_seen_at=row["last_seen_at"],
    )


def _mcp_resource_from_row(row: Any) -> MCPResource:
    return MCPResource(
        key=row["key"],
        display_name=row["display_name"],
        endpoint=row["endpoint"],
        scopes=scopes_from_json(_json_loads(row["scopes_json"])),
        risk=row["risk"],
        enabled=bool(row["enabled"]),
    )


def _mcp_grant_from_row(row: Any) -> MCPGrant:
    return MCPGrant(
        id=row["id"],
        user_id=row["user_id"],
        client_id=row["client_id"],
        resource_key=row["resource_key"],
        scopes=scopes_from_json(_json_loads(row["scopes_json"])),
        selector=selector_from_json(_json_loads(row["selector_json"])),
        created_at=row["created_at"],
        updated_at=row["updated_at"],
        revoked_at=row["revoked_at"],
    )


def _mcp_token_from_row(row: Any) -> MCPToken:
    return MCPToken(
        id=row["id"],
        grant_id=row["grant_id"],
        client_id=row["client_id"],
        user_id=row["user_id"],
        resource_key=row["resource_key"],
        scopes=scopes_from_json(_json_loads(row["scopes_json"])),
        expires_at=row["expires_at"],
        refresh_expires_at=row["refresh_expires_at"],
        revoked_at=row["revoked_at"],
        last_used_at=row["last_used_at"],
        created_at=row["created_at"],
    )


def _oauth_client_full_from_row(row: Any) -> MCPOAuthClient:
    metadata = _json_loads(row["metadata_json"]) if row["metadata_json"] else {}
    return MCPOAuthClient(
        client_id=row["id"],
        name=row["name"],
        redirect_uris=tuple(_json_loads(row["redirect_uris_json"]) or []),
        scopes=scopes_from_json(_json_loads(row["scopes_json"]) if row["scopes_json"] else []),
        source=row["source"] or "admin",
        token_endpoint_auth_method=row["token_endpoint_auth_method"] or "none",
        has_secret=bool(row["client_secret_hash"]),
        metadata=metadata if isinstance(metadata, dict) else {},
    )


class MCPRepositoryMixin:
    # ------------------------------------------------------------------ vaults

    async def list_wiki_vaults(self, user_id: str) -> list[WikiVault]:
        async with self._engine.connect() as conn:
            rows = (
                await conn.execute(
                    select(wiki_vaults_t)
                    .where(wiki_vaults_t.c.user_id == user_id)
                    .order_by(wiki_vaults_t.c.created_at.asc())
                )
            ).mappings().all()
        return [_wiki_vault_from_row(row) for row in rows]

    async def get_wiki_vault(self, user_id: str, vault_id: str) -> WikiVault:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(wiki_vaults_t).where(
                        wiki_vaults_t.c.id == vault_id,
                        wiki_vaults_t.c.user_id == user_id,
                    )
                )
            ).mappings().first()
        if row is None:
            raise KeyError(vault_id)
        return _wiki_vault_from_row(row)

    async def upsert_wiki_vault(
        self,
        *,
        user_id: str,
        connector_id: str,
        root: str,
        name: str,
        sensitive: bool = False,
    ) -> WikiVault:
        clean_root = (root or "").strip()
        if not clean_root:
            raise ValueError("vault root is required")
        clean_name = (name or "").strip() or clean_root.rstrip("/").rsplit("/", 1)[-1] or "Wiki"
        now = utc_now()
        vault_id = f"vault_{secrets.token_urlsafe(12)}"
        async with self._engine.begin() as conn:
            await conn.execute(
                pg_insert(wiki_vaults_t)
                .values(
                    id=vault_id,
                    user_id=user_id,
                    connector_id=connector_id,
                    root=clean_root,
                    name=clean_name,
                    sensitive=1 if sensitive else 0,
                    created_at=now,
                    updated_at=now,
                    last_seen_at=now,
                )
                .on_conflict_do_update(
                    constraint="uq_wiki_vaults_user_connector_root",
                    set_={
                        "name": clean_name,
                        "last_seen_at": now,
                        "updated_at": now,
                    },
                )
            )
            row = (
                await conn.execute(
                    select(wiki_vaults_t).where(
                        wiki_vaults_t.c.user_id == user_id,
                        wiki_vaults_t.c.connector_id == connector_id,
                        wiki_vaults_t.c.root == clean_root,
                    )
                )
            ).mappings().one()
        return _wiki_vault_from_row(row)

    async def set_wiki_vault_sensitive(
        self, *, user_id: str, vault_id: str, sensitive: bool
    ) -> WikiVault:
        async with self._engine.begin() as conn:
            result = await conn.execute(
                update(wiki_vaults_t)
                .where(
                    wiki_vaults_t.c.id == vault_id,
                    wiki_vaults_t.c.user_id == user_id,
                )
                .values(sensitive=1 if sensitive else 0, updated_at=utc_now())
            )
            if result.rowcount != 1:
                raise KeyError(vault_id)
        return await self.get_wiki_vault(user_id, vault_id)

    async def delete_wiki_vault(self, *, user_id: str, vault_id: str) -> None:
        async with self._engine.begin() as conn:
            result = await conn.execute(
                delete(wiki_vaults_t).where(
                    wiki_vaults_t.c.id == vault_id,
                    wiki_vaults_t.c.user_id == user_id,
                )
            )
            if result.rowcount == 0:
                raise KeyError(vault_id)

    # --------------------------------------------------------------- resources

    async def ensure_builtin_mcp_resources(self) -> None:
        """Idempotently seed the capability rows the code knows about.

        Migrations seed them too, but tests truncate every table and a fresh
        database recovered from metadata may not have run the data part; the
        server must never start with a capability row missing.
        """
        from agent_server.core.mcp_models import (
            WIKI_DISPLAY_NAME,
            WIKI_ENDPOINT_PATH,
            WIKI_RESOURCE_KEY,
            WIKI_SCOPES,
        )

        now = utc_now()
        async with self._engine.begin() as conn:
            await conn.execute(
                pg_insert(mcp_resources_t)
                .values(
                    key=WIKI_RESOURCE_KEY,
                    display_name=WIKI_DISPLAY_NAME,
                    endpoint=WIKI_ENDPOINT_PATH,
                    scopes_json=_json_dumps(list(WIKI_SCOPES)),
                    risk="normal",
                    enabled=1,
                    created_at=now,
                    updated_at=now,
                )
                .on_conflict_do_update(
                    index_elements=[mcp_resources_t.c.key],
                    set_={
                        "display_name": WIKI_DISPLAY_NAME,
                        "endpoint": WIKI_ENDPOINT_PATH,
                        "scopes_json": _json_dumps(list(WIKI_SCOPES)),
                        "enabled": 1,
                        "updated_at": now,
                    },
                )
            )

    async def list_mcp_resources(self) -> list[MCPResource]:
        async with self._engine.connect() as conn:
            rows = (
                await conn.execute(select(mcp_resources_t).order_by(mcp_resources_t.c.key))
            ).mappings().all()
        return [_mcp_resource_from_row(row) for row in rows]

    async def get_mcp_resource(self, key: str) -> MCPResource:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(mcp_resources_t).where(mcp_resources_t.c.key == key)
                )
            ).mappings().first()
        if row is None:
            raise KeyError(key)
        return _mcp_resource_from_row(row)

    # ------------------------------------------------------------------ grants

    async def create_mcp_grant(
        self,
        *,
        user_id: str,
        client_id: str,
        resource_key: str,
        scopes: tuple[str, ...],
        selector: dict[str, Any],
    ) -> MCPGrant:
        now = utc_now()
        grant_id = f"grant_{secrets.token_urlsafe(16)}"
        async with self._engine.begin() as conn:
            await conn.execute(
                insert(mcp_grants_t).values(
                    id=grant_id,
                    user_id=user_id,
                    client_id=client_id,
                    resource_key=resource_key,
                    scopes_json=_json_dumps(list(scopes)),
                    selector_json=_json_dumps(selector),
                    created_at=now,
                    updated_at=now,
                    revoked_at=None,
                )
            )
        return await self.get_mcp_grant(grant_id)

    async def get_mcp_grant(self, grant_id: str) -> MCPGrant:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(mcp_grants_t).where(mcp_grants_t.c.id == grant_id)
                )
            ).mappings().first()
        if row is None:
            raise KeyError(grant_id)
        return _mcp_grant_from_row(row)

    async def find_matching_mcp_grant(
        self,
        *,
        user_id: str,
        client_id: str,
        resource_key: str,
        scopes: tuple[str, ...],
        selector: dict[str, Any],
    ) -> MCPGrant | None:
        """Reuse an identical live grant instead of multiplying it per click."""
        wanted_selector = {
            key: sorted(value) if isinstance(value, list) else value
            for key, value in selector.items()
        }
        for grant in await self.list_mcp_grants(user_id=user_id, client_id=client_id):
            if grant.revoked_at is not None or grant.resource_key != resource_key:
                continue
            if tuple(grant.scopes) != tuple(scopes):
                continue
            current_selector = {
                key: sorted(value) if isinstance(value, list) else value
                for key, value in grant.selector.items()
            }
            if current_selector == wanted_selector:
                return grant
        return None

    async def list_mcp_grants(
        self, *, user_id: str, client_id: str | None = None
    ) -> list[MCPGrant]:
        query = select(mcp_grants_t).where(mcp_grants_t.c.user_id == user_id)
        if client_id is not None:
            query = query.where(mcp_grants_t.c.client_id == client_id)
        async with self._engine.connect() as conn:
            rows = (
                await conn.execute(query.order_by(mcp_grants_t.c.created_at.desc()))
            ).mappings().all()
        return [_mcp_grant_from_row(row) for row in rows]

    async def update_mcp_grant(
        self,
        *,
        user_id: str,
        grant_id: str,
        scopes: tuple[str, ...],
        selector: dict[str, Any],
    ) -> MCPGrant:
        async with self._engine.begin() as conn:
            result = await conn.execute(
                update(mcp_grants_t)
                .where(
                    mcp_grants_t.c.id == grant_id,
                    mcp_grants_t.c.user_id == user_id,
                    mcp_grants_t.c.revoked_at.is_(None),
                )
                .values(
                    scopes_json=_json_dumps(list(scopes)),
                    selector_json=_json_dumps(selector),
                    updated_at=utc_now(),
                )
            )
            if result.rowcount != 1:
                raise KeyError(grant_id)
            # Existing access tokens carry a scope snapshot. A narrowed grant
            # must take effect immediately, without waiting for the next
            # refresh, so update every live token in the same transaction.
            await conn.execute(
                update(mcp_tokens_t)
                .where(
                    mcp_tokens_t.c.grant_id == grant_id,
                    mcp_tokens_t.c.revoked_at.is_(None),
                )
                .values(scopes_json=_json_dumps(list(scopes)))
            )
        return await self.get_mcp_grant(grant_id)

    async def revoke_mcp_grant(self, *, user_id: str, grant_id: str) -> None:
        now = utc_now()
        async with self._engine.begin() as conn:
            result = await conn.execute(
                update(mcp_grants_t)
                .where(
                    mcp_grants_t.c.id == grant_id,
                    mcp_grants_t.c.user_id == user_id,
                )
                .values(revoked_at=now, updated_at=now)
            )
            if result.rowcount != 1:
                raise KeyError(grant_id)
            await conn.execute(
                update(mcp_tokens_t)
                .where(
                    mcp_tokens_t.c.grant_id == grant_id,
                    mcp_tokens_t.c.revoked_at.is_(None),
                )
                .values(revoked_at=now)
            )

    # ------------------------------------------------------------------ tokens

    async def issue_mcp_tokens(
        self,
        *,
        grant: MCPGrant,
        access_ttl_seconds: int,
        refresh_ttl_seconds: int,
    ) -> tuple[MCPToken, str, str]:
        access = f"aat_{secrets.token_urlsafe(32)}"
        refresh = f"art_{secrets.token_urlsafe(48)}"
        now = utc_now()
        token_id = f"mtok_{secrets.token_urlsafe(16)}"
        async with self._engine.begin() as conn:
            await conn.execute(
                insert(mcp_tokens_t).values(
                    id=token_id,
                    grant_id=grant.id,
                    client_id=grant.client_id,
                    user_id=grant.user_id,
                    resource_key=grant.resource_key,
                    access_hash=_hash_token(access),
                    refresh_hash=_hash_token(refresh),
                    scopes_json=_json_dumps(list(grant.scopes)),
                    expires_at=_iso_after(access_ttl_seconds),
                    refresh_expires_at=_iso_after(refresh_ttl_seconds),
                    revoked_at=None,
                    last_used_at=None,
                    created_at=now,
                )
            )
        return await self.get_mcp_token(token_id), access, refresh

    async def list_mcp_tokens_for_grant(self, grant_id: str) -> list[MCPToken]:
        async with self._engine.connect() as conn:
            rows = (
                await conn.execute(
                    select(mcp_tokens_t)
                    .where(mcp_tokens_t.c.grant_id == grant_id)
                    .order_by(mcp_tokens_t.c.created_at.desc())
                )
            ).mappings().all()
        return [_mcp_token_from_row(row) for row in rows]

    async def issue_mcp_pat(
        self, *, grant: MCPGrant, ttl_seconds: int
    ) -> tuple[MCPToken, str]:
        access = f"apat_{secrets.token_urlsafe(32)}"
        token_id = f"mtok_{secrets.token_urlsafe(16)}"
        async with self._engine.begin() as conn:
            await conn.execute(
                insert(mcp_tokens_t).values(
                    id=token_id,
                    grant_id=grant.id,
                    client_id=grant.client_id,
                    user_id=grant.user_id,
                    resource_key=grant.resource_key,
                    access_hash=_hash_token(access),
                    refresh_hash=None,
                    scopes_json=_json_dumps(list(grant.scopes)),
                    expires_at=_iso_after(ttl_seconds),
                    refresh_expires_at=None,
                    revoked_at=None,
                    last_used_at=None,
                    created_at=utc_now(),
                )
            )
        return await self.get_mcp_token(token_id), access

    async def get_mcp_token(self, token_id: str) -> MCPToken:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(mcp_tokens_t).where(mcp_tokens_t.c.id == token_id)
                )
            ).mappings().first()
        if row is None:
            raise KeyError(token_id)
        return _mcp_token_from_row(row)

    async def get_mcp_token_by_access(self, access: str) -> MCPToken | None:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(mcp_tokens_t).where(
                        mcp_tokens_t.c.access_hash == _hash_token(access)
                    )
                )
            ).mappings().first()
        return _mcp_token_from_row(row) if row is not None else None

    async def get_mcp_token_by_refresh(self, refresh: str) -> MCPToken | None:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(mcp_tokens_t).where(
                        mcp_tokens_t.c.refresh_hash == _hash_token(refresh)
                    )
                )
            ).mappings().first()
        return _mcp_token_from_row(row) if row is not None else None

    async def rotate_mcp_token(
        self,
        *,
        token_id: str,
        access_ttl_seconds: int,
        refresh_ttl_seconds: int,
    ) -> tuple[MCPToken, str, str]:
        access = f"aat_{secrets.token_urlsafe(32)}"
        refresh = f"art_{secrets.token_urlsafe(48)}"
        async with self._engine.begin() as conn:
            result = await conn.execute(
                update(mcp_tokens_t)
                .where(
                    mcp_tokens_t.c.id == token_id,
                    mcp_tokens_t.c.revoked_at.is_(None),
                )
                .values(
                    access_hash=_hash_token(access),
                    refresh_hash=_hash_token(refresh),
                    expires_at=_iso_after(access_ttl_seconds),
                    refresh_expires_at=_iso_after(refresh_ttl_seconds),
                )
            )
            if result.rowcount != 1:
                raise KeyError(token_id)
        return await self.get_mcp_token(token_id), access, refresh

    async def revoke_mcp_token(self, *, user_id: str, token_id: str) -> None:
        async with self._engine.begin() as conn:
            result = await conn.execute(
                update(mcp_tokens_t)
                .where(
                    mcp_tokens_t.c.id == token_id,
                    mcp_tokens_t.c.user_id == user_id,
                )
                .values(revoked_at=utc_now())
            )
            if result.rowcount != 1:
                raise KeyError(token_id)

    async def touch_mcp_token(self, token_id: str) -> None:
        async with self._engine.begin() as conn:
            await conn.execute(
                update(mcp_tokens_t)
                .where(mcp_tokens_t.c.id == token_id)
                .values(last_used_at=utc_now())
            )

    # ------------------------------------------------------------------- audit

    async def append_mcp_audit(
        self,
        *,
        user_id: str,
        client_id: str,
        resource_key: str,
        vault_id: str | None,
        tool: str,
        path: str | None,
        outcome: str,
        latency_ms: int,
        ip: str | None,
    ) -> None:
        async with self._engine.begin() as conn:
            await conn.execute(
                insert(mcp_audit_t).values(
                    id=f"audit_{secrets.token_urlsafe(16)}",
                    user_id=user_id,
                    client_id=client_id,
                    resource_key=resource_key,
                    vault_id=vault_id,
                    tool=tool,
                    path=path,
                    outcome=outcome,
                    latency_ms=latency_ms,
                    ip=ip,
                    created_at=utc_now(),
                )
            )

    async def list_mcp_audit(
        self, *, user_id: str, limit: int = 50, offset: int = 0
    ) -> list[dict[str, Any]]:
        async with self._engine.connect() as conn:
            rows = (
                await conn.execute(
                    select(mcp_audit_t)
                    .where(mcp_audit_t.c.user_id == user_id)
                    .order_by(mcp_audit_t.c.created_at.desc())
                    .limit(limit)
                    .offset(offset)
                )
            ).mappings().all()
        return [dict(row) for row in rows]

    # ----------------------------------------------------------- oauth clients

    async def create_mcp_oauth_client(
        self,
        *,
        name: str,
        redirect_uris: tuple[str, ...],
        scopes: tuple[str, ...],
        source: str,
        token_endpoint_auth_method: str,
        metadata: dict[str, Any] | None = None,
    ) -> tuple[MCPOAuthClient, str | None]:
        clean_name = (name or "").strip() or "MCP client"
        cleaned = [_normalize_redirect_uri(uri) for uri in redirect_uris if uri.strip()]
        if not cleaned:
            raise ValueError("at least one redirect uri is required")
        client_id = f"mcp_{secrets.token_urlsafe(18)}"
        secret = None
        secret_hash = None
        if token_endpoint_auth_method != "none":
            secret = f"mcp_secret_{secrets.token_urlsafe(32)}"
            secret_hash = _hash_token(secret)
        now = utc_now()
        async with self._engine.begin() as conn:
            await conn.execute(
                insert(oauth_clients_t).values(
                    id=client_id,
                    name=clean_name,
                    redirect_uris_json=_json_dumps(cleaned),
                    client_secret_hash=secret_hash,
                    scopes_json=_json_dumps(list(scopes)),
                    source=source,
                    token_endpoint_auth_method=token_endpoint_auth_method,
                    metadata_json=_json_dumps(metadata) if metadata is not None else None,
                    created_at=now,
                    updated_at=now,
                )
            )
        client = await self.get_mcp_oauth_client(client_id)
        assert client is not None
        return client, secret

    async def get_mcp_oauth_client(self, client_id: str) -> MCPOAuthClient | None:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(oauth_clients_t).where(oauth_clients_t.c.id == client_id)
                )
            ).mappings().first()
        return _oauth_client_full_from_row(row) if row is not None else None

    async def verify_mcp_oauth_client_secret(self, client_id: str, secret: str) -> bool:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(oauth_clients_t.c.client_secret_hash).where(
                        oauth_clients_t.c.id == client_id
                    )
                )
            ).first()
        if row is None or not row[0]:
            return False
        return secrets.compare_digest(row[0], _hash_token(secret))

    async def upsert_cimd_oauth_client(
        self,
        *,
        client_id: str,
        name: str,
        redirect_uris: tuple[str, ...],
        scopes: tuple[str, ...],
        metadata: dict[str, Any],
    ) -> MCPOAuthClient:
        cleaned = [_normalize_redirect_uri(uri) for uri in redirect_uris if uri.strip()]
        if not cleaned:
            raise ValueError("at least one redirect uri is required")
        now = utc_now()
        async with self._engine.begin() as conn:
            await conn.execute(
                pg_insert(oauth_clients_t)
                .values(
                    id=client_id,
                    name=name or client_id,
                    redirect_uris_json=_json_dumps(cleaned),
                    client_secret_hash=None,
                    scopes_json=_json_dumps(list(scopes)),
                    source="cimd",
                    token_endpoint_auth_method="none",
                    metadata_json=_json_dumps(metadata),
                    created_at=now,
                    updated_at=now,
                )
                .on_conflict_do_update(
                    index_elements=[oauth_clients_t.c.id],
                    set_={
                        "name": name or client_id,
                        "redirect_uris_json": _json_dumps(cleaned),
                        "scopes_json": _json_dumps(list(scopes)),
                        "source": "cimd",
                        "token_endpoint_auth_method": "none",
                        "metadata_json": _json_dumps(metadata),
                        "updated_at": now,
                    },
                )
            )
        client = await self.get_mcp_oauth_client(client_id)
        assert client is not None
        return client

    async def update_mcp_oauth_client_metadata(
        self, *, client_id: str, metadata: dict[str, Any], source: str
    ) -> None:
        async with self._engine.begin() as conn:
            await conn.execute(
                update(oauth_clients_t)
                .where(oauth_clients_t.c.id == client_id)
                .values(
                    metadata_json=_json_dumps(metadata),
                    source=source,
                    updated_at=utc_now(),
                )
            )

    # ---------------------------------------------- authorization code (MCP)

    async def create_mcp_authorization_code(
        self,
        *,
        client_id: str,
        user_id: str,
        redirect_uri: str,
        scope: str,
        code_challenge: str,
        code_challenge_method: str,
        resource: str | None,
        selector: dict[str, Any],
    ) -> str:
        if code_challenge_method != "S256":
            raise ValueError("code challenge method must be S256")
        if not code_challenge:
            raise ValueError("code challenge is required")
        await self.get_user(user_id)
        code = secrets.token_urlsafe(32)
        now_dt = datetime.now(UTC)
        now = now_dt.isoformat().replace("+00:00", "Z")
        expires_at = (now_dt + timedelta(minutes=5)).isoformat().replace("+00:00", "Z")
        async with self._engine.begin() as conn:
            await conn.execute(
                insert(oauth_authorization_codes_t).values(
                    code_hash=_oauth_code_hash(code),
                    client_id=client_id,
                    user_id=user_id,
                    redirect_uri=_normalize_redirect_uri(redirect_uri),
                    scope=scope or "",
                    code_challenge=code_challenge,
                    code_challenge_method=code_challenge_method,
                    resource=resource,
                    selector_json=_json_dumps(selector),
                    expires_at=expires_at,
                    consumed_at=None,
                    created_at=now,
                )
            )
        return code

    async def consume_mcp_authorization_code(
        self,
        *,
        code: str,
        client_id: str,
        redirect_uri: str,
        code_verifier: str,
    ) -> tuple[UserView, str, str | None, dict[str, Any]]:
        code_hash = _oauth_code_hash(code)
        now = utc_now()
        async with self._engine.begin() as conn:
            row = (
                await conn.execute(
                    select(oauth_authorization_codes_t).where(
                        oauth_authorization_codes_t.c.code_hash == code_hash,
                        oauth_authorization_codes_t.c.client_id == client_id,
                    )
                )
            ).mappings().first()
            if row is None or row["consumed_at"] is not None:
                raise ValueError("invalid authorization code")
            if row["redirect_uri"] != _normalize_redirect_uri(redirect_uri):
                raise ValueError("redirect uri mismatch")
            if row["expires_at"] < now:
                raise ValueError("authorization code expired")
            if row["code_challenge_method"] != "S256":
                raise ValueError("unsupported code challenge method")
            if _pkce_challenge(code_verifier) != row["code_challenge"]:
                raise ValueError("invalid code verifier")
            consumed = await conn.execute(
                update(oauth_authorization_codes_t)
                .where(
                    oauth_authorization_codes_t.c.code_hash == code_hash,
                    oauth_authorization_codes_t.c.consumed_at.is_(None),
                )
                .values(consumed_at=now)
            )
            if consumed.rowcount != 1:
                raise ValueError("invalid authorization code")
            user_id = row["user_id"]
            scope = row["scope"]
            resource = row["resource"]
            selector = selector_from_json(_json_loads(row["selector_json"]))
        return await self.get_user(user_id), scope, resource, selector

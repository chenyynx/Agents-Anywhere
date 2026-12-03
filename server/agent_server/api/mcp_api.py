"""MCP resource metadata, client registration, management and vault registry."""

from __future__ import annotations

import ipaddress
import time
from urllib.parse import urlparse

from fastapi import APIRouter, Depends, Form, HTTPException, Request
from fastapi.responses import JSONResponse

from agent_server.core.mcp_models import (
    SCOPE_PERSONA_READ,
    SCOPE_WIKI_READ,
    WIKI_ENDPOINT_PATH,
    WIKI_RESOURCE_KEY,
    WIKI_SCOPES,
    MCPOAuthClient,
)
from agent_server.core.models import (
    MCPAuditView,
    MCPClientCreateRequest,
    MCPClientRegistrationRequest,
    MCPClientRegistrationResponse,
    MCPGrantUpdateRequest,
    MCPGrantView,
    MCPPatCreateRequest,
    MCPPatCreateResponse,
    MCPResourceView,
    MCPTokenView,
    MCPVaultUpsertRequest,
    UserView,
    WikiVaultView,
)
from agent_server.deps import current_user, get_store
from agent_server.infra.repositories.facade import Store
from agent_server.services import mcp_oauth

router = APIRouter(tags=["mcp"])
well_known_router = APIRouter(tags=["mcp"])


def _resource_metadata(request: Request) -> dict[str, object]:
    origin = mcp_oauth.public_origin(request)
    resource = f"{origin}{WIKI_ENDPOINT_PATH}"
    return {
        "resource": resource,
        "authorization_servers": [origin],
        "scopes_supported": list(WIKI_SCOPES),
        "bearer_methods_supported": ["header"],
        "resource_name": "Wiki Anywhere",
        "resource_documentation": f"{origin}/docs",
    }


@well_known_router.get("/.well-known/oauth-protected-resource")
async def protected_resource_root(request: Request) -> JSONResponse:
    return JSONResponse(_resource_metadata(request))


@well_known_router.get("/.well-known/oauth-protected-resource/api/v2/mcp/wiki")
async def protected_resource_wiki(request: Request) -> JSONResponse:
    return JSONResponse(_resource_metadata(request))


def _validate_redirect_uri(value: str) -> str:
    uri = (value or "").strip()
    parsed = urlparse(uri)
    if parsed.scheme not in ("https", "http") or not parsed.hostname:
        raise ValueError("redirect_uris must be absolute https URLs (http only for loopback)")
    if parsed.fragment:
        raise ValueError("redirect_uris must not contain a fragment")
    if parsed.scheme == "http":
        try:
            address = ipaddress.ip_address(parsed.hostname)
        except ValueError:
            if parsed.hostname not in ("localhost",):
                raise ValueError("http redirect_uris are only allowed for loopback") from None
        else:
            if not address.is_loopback:
                raise ValueError("http redirect_uris are only allowed for loopback")
    return uri


def _clean_scopes(scope: str) -> tuple[str, ...]:
    requested = tuple(item for item in scope.replace(",", " ").split() if item)
    if not requested:
        return (SCOPE_WIKI_READ,)
    unknown = [item for item in requested if item not in WIKI_SCOPES]
    if unknown:
        raise ValueError(f"unsupported scope: {', '.join(unknown)}")
    return requested


@router.post("/oauth/register", response_model=MCPClientRegistrationResponse)
async def oauth_register(
    payload: MCPClientRegistrationRequest, db: Store = Depends(get_store)
) -> MCPClientRegistrationResponse:
    """RFC 7591 dynamic client registration (legacy compatibility)."""
    if payload.token_endpoint_auth_method not in (
        "none",
        "client_secret_basic",
        "client_secret_post",
    ):
        raise HTTPException(status_code=400, detail="unsupported token_endpoint_auth_method")
    if "authorization_code" not in payload.grant_types:
        raise HTTPException(status_code=400, detail="authorization_code grant is required")
    if "code" not in payload.response_types:
        raise HTTPException(status_code=400, detail="code response type is required")
    try:
        redirect_uris = tuple(_validate_redirect_uri(uri) for uri in payload.redirect_uris)
        scopes = _clean_scopes(payload.scope)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    client, secret = await db.create_mcp_oauth_client(
        name=payload.client_name or "MCP client",
        redirect_uris=redirect_uris,
        scopes=scopes,
        source="dcr",
        token_endpoint_auth_method=payload.token_endpoint_auth_method,
        metadata=payload.model_dump(),
    )
    return MCPClientRegistrationResponse(
        client_id=client.client_id,
        client_id_issued_at=int(time.time()),
        client_name=client.name,
        redirect_uris=list(client.redirect_uris),
        grant_types=["authorization_code", "refresh_token"],
        response_types=["code"],
        token_endpoint_auth_method=client.token_endpoint_auth_method,
        scope=" ".join(client.scopes),
        client_secret=secret,
    )


@router.post("/oauth/revoke")
async def oauth_revoke(
    request: Request,
    token: str = Form(..., min_length=1),
    client_id: str = Form(..., min_length=1),
    client_secret: str | None = Form(None),
    db: Store = Depends(get_store),
) -> JSONResponse:
    """RFC 7009 token revocation. Always returns 200 for unknown tokens."""
    client = await db.get_mcp_oauth_client(client_id)
    if client is not None and await _client_authenticated(request, db, client, client_secret):
        record = await db.get_mcp_token_by_access(token)
        if record is None:
            record = await db.get_mcp_token_by_refresh(token)
        if record is not None and record.client_id == client_id:
            try:
                await db.revoke_mcp_token(user_id=record.user_id, token_id=record.id)
            except KeyError:
                pass
    return JSONResponse({"revoked": True})


async def _client_authenticated(
    request: Request,
    db: Store,
    client: MCPOAuthClient,
    form_secret: str | None,
) -> bool:
    if not client.has_secret:
        return True
    from agent_server.api.oauth import _client_authenticated as check

    return await check(request, db, client, form_secret)


# ---------------------------------------------------------------- management


def _vault_view(vault: object) -> WikiVaultView:
    return WikiVaultView(
        id=vault.id,
        connectorId=vault.connector_id,
        root=vault.root,
        name=vault.name,
        sensitive=vault.sensitive,
        lastSeenAt=vault.last_seen_at,
    )


async def _owned_connector(db: Store, user_id: str, connector_id: str) -> None:
    try:
        connector = await db.get_connector(connector_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="connector not found") from None
    if connector.userId != user_id:
        raise HTTPException(status_code=404, detail="connector not found")


@router.get("/wiki/vaults", response_model=list[WikiVaultView])
async def list_wiki_vaults(
    user: UserView = Depends(current_user), db: Store = Depends(get_store)
) -> list[WikiVaultView]:
    return [_vault_view(vault) for vault in await db.list_wiki_vaults(user.userId)]


@router.post("/wiki/vaults", response_model=WikiVaultView)
async def upsert_wiki_vault(
    payload: MCPVaultUpsertRequest,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> WikiVaultView:
    await _owned_connector(db, user.userId, payload.connectorId)
    vault = await db.upsert_wiki_vault(
        user_id=user.userId,
        connector_id=payload.connectorId,
        root=payload.root,
        name=payload.name or "",
        sensitive=payload.sensitive,
    )
    return _vault_view(vault)


@router.patch("/wiki/vaults/{vault_id}", response_model=WikiVaultView)
async def update_wiki_vault(
    vault_id: str,
    payload: MCPVaultUpsertRequest,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> WikiVaultView:
    vault = await db.set_wiki_vault_sensitive(
        user_id=user.userId, vault_id=vault_id, sensitive=payload.sensitive
    )
    return _vault_view(vault)


@router.delete("/wiki/vaults/{vault_id}", status_code=204)
async def delete_wiki_vault(
    vault_id: str,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> None:
    try:
        await db.delete_wiki_vault(user_id=user.userId, vault_id=vault_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="vault not found") from None


@router.get("/mcp/resources", response_model=list[MCPResourceView])
async def list_mcp_resources(
    user: UserView = Depends(current_user), db: Store = Depends(get_store)
) -> list[MCPResourceView]:
    return [
        MCPResourceView(
            key=resource.key,
            displayName=resource.display_name,
            endpoint=resource.endpoint,
            scopes=list(resource.scopes),
            risk=resource.risk,
        )
        for resource in await db.list_mcp_resources()
    ]


async def _grant_views(db: Store, grants: list[object]) -> list[MCPGrantView]:
    names: dict[str, str] = {}
    for grant in grants:
        client_id = getattr(grant, "client_id")
        if client_id in names:
            continue
        if client_id.startswith("pat:"):
            names[client_id] = f"PAT · {client_id[4:]}"
            continue
        client = await db.get_mcp_oauth_client(client_id)
        names[client_id] = client.name if client is not None else client_id
    return [
        MCPGrantView(
            id=grant.id,
            clientId=grant.client_id,
            clientName=names.get(grant.client_id, grant.client_id),
            resourceKey=grant.resource_key,
            scopes=list(grant.scopes),
            vaultIds=list(grant.vault_ids),
            createdAt=grant.created_at,
            updatedAt=grant.updated_at,
            revokedAt=grant.revoked_at,
        )
        for grant in grants
    ]


async def _selected_vaults(
    db: Store, user: UserView, vault_ids: list[str], scopes: tuple[str, ...]
) -> list[object]:
    if not vault_ids:
        raise HTTPException(status_code=422, detail="at least one vault is required")
    vaults = {vault.id: vault for vault in await db.list_wiki_vaults(user.userId)}
    selected = [vaults[item] for item in vault_ids if item in vaults]
    if len(selected) != len(set(vault_ids)):
        raise HTTPException(status_code=422, detail="unknown vault")
    if any(vault.sensitive for vault in selected) and SCOPE_PERSONA_READ not in scopes:
        raise HTTPException(status_code=422, detail="persona:read is required")
    return selected


@router.post("/mcp/pats", response_model=MCPPatCreateResponse)
async def create_mcp_pat(
    payload: MCPPatCreateRequest,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> MCPPatCreateResponse:
    scopes = tuple(payload.scopes)
    if SCOPE_WIKI_READ not in scopes:
        raise HTTPException(status_code=422, detail="wiki:read is required")
    if any(scope not in WIKI_SCOPES for scope in scopes):
        raise HTTPException(status_code=422, detail="unsupported scope")
    selected = await _selected_vaults(db, user, payload.vaultIds, scopes)
    days = max(1, min(payload.expiresInDays, 365))
    grant = await db.create_mcp_grant(
        user_id=user.userId,
        client_id=f"pat:{payload.name.strip() or 'CLI token'}",
        resource_key=WIKI_RESOURCE_KEY,
        scopes=scopes,
        selector={"vault_ids": [vault.id for vault in selected]},
    )
    token, plain = await db.issue_mcp_pat(grant=grant, ttl_seconds=days * 86400)
    return MCPPatCreateResponse(
        id=token.id,
        token=plain,
        expiresAt=token.expires_at,
        scopes=list(scopes),
    )


@router.post("/mcp/clients", response_model=MCPClientRegistrationResponse)
async def create_mcp_client(
    payload: MCPClientCreateRequest,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> MCPClientRegistrationResponse:
    """Create a pre-registered client for servers that cannot use DCR/CIMD."""
    if payload.tokenEndpointAuthMethod not in (
        "none",
        "client_secret_basic",
        "client_secret_post",
    ):
        raise HTTPException(status_code=422, detail="unsupported token_endpoint_auth_method")
    try:
        redirect_uris = tuple(_validate_redirect_uri(uri) for uri in payload.redirectUris)
        scopes = tuple(payload.scopes) or (SCOPE_WIKI_READ,)
        if any(scope not in WIKI_SCOPES for scope in scopes):
            raise ValueError("unsupported scope")
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    client, secret = await db.create_mcp_oauth_client(
        name=payload.name,
        redirect_uris=redirect_uris,
        scopes=scopes,
        source="admin",
        token_endpoint_auth_method=payload.tokenEndpointAuthMethod,
        metadata={"created_by": user.userId},
    )
    return MCPClientRegistrationResponse(
        client_id=client.client_id,
        client_id_issued_at=int(time.time()),
        client_name=client.name,
        redirect_uris=list(client.redirect_uris),
        grant_types=["authorization_code", "refresh_token"],
        response_types=["code"],
        token_endpoint_auth_method=client.token_endpoint_auth_method,
        scope=" ".join(client.scopes),
        client_secret=secret,
    )


@router.get("/mcp/grants", response_model=list[MCPGrantView])
async def list_mcp_grants(
    user: UserView = Depends(current_user), db: Store = Depends(get_store)
) -> list[MCPGrantView]:
    return await _grant_views(db, await db.list_mcp_grants(user_id=user.userId))


@router.patch("/mcp/grants/{grant_id}", response_model=MCPGrantView)
async def update_mcp_grant(
    grant_id: str,
    payload: MCPGrantUpdateRequest,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> MCPGrantView:
    try:
        grant = await db.get_mcp_grant(grant_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="grant not found") from None
    if grant.user_id != user.userId or grant.revoked_at is not None:
        raise HTTPException(status_code=404, detail="grant not found")
    scopes = grant.scopes
    if payload.scopes is not None:
        scopes = tuple(payload.scopes)
        if SCOPE_WIKI_READ not in scopes:
            raise HTTPException(status_code=422, detail="wiki:read is required")
        if any(scope not in WIKI_SCOPES for scope in scopes):
            raise HTTPException(status_code=422, detail="unsupported scope")
        added = [scope for scope in scopes if scope not in grant.scopes]
        if added:
            # Adding a permission is a new authorization, not a settings edit.
            raise HTTPException(
                status_code=409, detail="re-authorize the client to add scopes"
            )
    selector = grant.selector
    if payload.vaultIds is not None:
        vaults = {vault.id: vault for vault in await db.list_wiki_vaults(user.userId)}
        selected = [vaults[item] for item in payload.vaultIds if item in vaults]
        if len(selected) != len(set(payload.vaultIds)):
            raise HTTPException(status_code=422, detail="unknown vault")
        if any(vault.sensitive for vault in selected) and SCOPE_PERSONA_READ not in scopes:
            raise HTTPException(status_code=422, detail="persona:read is required")
        selector = {"vault_ids": [vault.id for vault in selected]}
    updated = await db.update_mcp_grant(
        user_id=user.userId,
        grant_id=grant_id,
        scopes=scopes,
        selector=selector,
    )
    return (await _grant_views(db, [updated]))[0]


@router.post("/mcp/grants/{grant_id}/revoke", status_code=204)
async def revoke_mcp_grant(
    grant_id: str,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> None:
    try:
        await db.revoke_mcp_grant(user_id=user.userId, grant_id=grant_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="grant not found") from None


@router.get("/mcp/tokens", response_model=list[MCPTokenView])
async def list_mcp_tokens(
    user: UserView = Depends(current_user), db: Store = Depends(get_store)
) -> list[MCPTokenView]:
    grants = await db.list_mcp_grants(user_id=user.userId)
    tokens: list[MCPTokenView] = []
    for grant in grants:
        # Tokens are fetched by grant through the public token list on the grant
        # row; the store keeps the query bounded to this user's grants.
        for token in await db.list_mcp_tokens_for_grant(grant.id):
            tokens.append(
                MCPTokenView(
                    id=token.id,
                    grantId=token.grant_id,
                    clientId=token.client_id,
                    resourceKey=token.resource_key,
                    scopes=list(token.scopes),
                    expiresAt=token.expires_at,
                    refreshExpiresAt=token.refresh_expires_at,
                    revokedAt=token.revoked_at,
                    lastUsedAt=token.last_used_at,
                    createdAt=token.created_at,
                )
            )
    return tokens


@router.get("/mcp/audit", response_model=list[MCPAuditView])
async def list_mcp_audit(
    limit: int = 50,
    offset: int = 0,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> list[MCPAuditView]:
    rows = await db.list_mcp_audit(
        user_id=user.userId, limit=max(1, min(limit, 200)), offset=max(0, offset)
    )
    return [
        MCPAuditView(
            id=row["id"],
            clientId=row["client_id"],
            resourceKey=row["resource_key"],
            vaultId=row["vault_id"],
            tool=row["tool"],
            path=row["path"],
            outcome=row["outcome"],
            latencyMs=row["latency_ms"],
            createdAt=row["created_at"],
        )
        for row in rows
    ]


@router.post("/mcp/tokens/{token_id}/revoke", status_code=204)
async def revoke_mcp_token(
    token_id: str,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> None:
    try:
        await db.revoke_mcp_token(user_id=user.userId, token_id=token_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="token not found") from None

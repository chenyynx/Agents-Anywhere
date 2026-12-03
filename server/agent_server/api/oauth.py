from __future__ import annotations

import base64
import binascii
import time
from urllib.parse import unquote, urlencode

from fastapi import APIRouter, Depends, Form, Header, HTTPException, Request
from fastapi.responses import RedirectResponse, Response

from agent_server.core.api_namespace import api_v2_path
from agent_server.core.auth import DEFAULT_USER_EXPIRES_IN, create_user_access_token
from agent_server.core.mcp_models import (
    SCOPE_PERSONA_READ,
    SCOPE_WIKI_READ,
    SCOPE_WIKI_WRITE,
    WIKI_ENDPOINT_PATH,
    WIKI_RESOURCE_KEY,
    WIKI_SCOPES,
    MCPOAuthClient,
)
from agent_server.core.models import (
    OAuthAuthorizeRequest,
    OAuthAuthorizeResponse,
    OAuthMetadataResponse,
    OAuthTokenResponse,
    UserView,
)
from agent_server.core.oauth_clients import first_party_oauth_client
from agent_server.core.utc import utc_now
from agent_server.deps import current_user, get_store
from agent_server.infra.repositories.facade import Store
from agent_server.services import mcp_oauth
from agent_server.services.mcp_oauth import AuthorizeRequest

router = APIRouter(tags=["oauth"])


# The service renders framework-neutral pages/redirects; this module owns the
# FastAPI response construction (the architecture boundary keeps `services/`
# free of transport imports).
def _html_response(page: mcp_oauth.HtmlPage) -> Response:
    return Response(
        content=page.content,
        status_code=page.status_code,
        headers=dict(page.headers),
        media_type="text/html; charset=utf-8",
    )


def _render_login_page(*args, **kwargs) -> Response:
    return _html_response(mcp_oauth.render_login_page(*args, **kwargs))


def _render_consent_page(*args, **kwargs) -> Response:
    return _html_response(mcp_oauth.render_consent_page(*args, **kwargs))


def _render_error_page(*args, **kwargs) -> Response:
    return _html_response(mcp_oauth.render_error_page(*args, **kwargs))


def _redirect_with_error(*args, **kwargs) -> RedirectResponse:
    target = mcp_oauth.redirect_with_error(*args, **kwargs)
    return RedirectResponse(target.url, status_code=target.status_code)

# MCP clients discover the authorization server at the issuer root. The same
# metadata is also kept under /api/v2 for existing first-party clients.
well_known_router = APIRouter(tags=["oauth"])

MCP_ACCESS_TTL_SECONDS = 900
MCP_REFRESH_TTL_SECONDS = 30 * 24 * 60 * 60
_LOGIN_WINDOW_SECONDS = 300.0
_LOGIN_MAX_ATTEMPTS = 10
_login_attempts: dict[str, list[float]] = {}


def _check_login_rate(request: Request, email: str) -> None:
    """Bound password attempts for the browser consent flow.

    This is intentionally in-process: the production server runs one worker.
    The key includes the client address so one bad actor cannot lock out an
    email globally.
    """
    address = request.client.host if request.client else "unknown"
    key = f"{address}:{email.strip().lower()}"
    now = time.monotonic()
    if len(_login_attempts) > 10_000:
        _login_attempts.clear()
    bucket = [stamp for stamp in _login_attempts.get(key, []) if now - stamp < _LOGIN_WINDOW_SECONDS]
    if len(bucket) >= _LOGIN_MAX_ATTEMPTS:
        raise HTTPException(status_code=429, detail="too many login attempts; try again later")
    bucket.append(now)
    _login_attempts[key] = bucket


@router.get("/.well-known/oauth-authorization-server", response_model=OAuthMetadataResponse)
async def oauth_metadata(request: Request) -> OAuthMetadataResponse:
    issuer = _public_origin(request)
    return OAuthMetadataResponse(
        issuer=issuer,
        authorization_endpoint=f"{issuer}{api_v2_path('/oauth/authorize')}",
        token_endpoint=f"{issuer}{api_v2_path('/oauth/token')}",
        response_types_supported=["code"],
        grant_types_supported=["authorization_code", "refresh_token"],
        code_challenge_methods_supported=["S256"],
        scopes_supported=list(WIKI_SCOPES),
        registration_endpoint=f"{issuer}{api_v2_path('/oauth/register')}",
        revocation_endpoint=f"{issuer}{api_v2_path('/oauth/revoke')}",
    )


@well_known_router.get(
    "/.well-known/oauth-authorization-server", response_model=OAuthMetadataResponse
)
async def oauth_metadata_root(request: Request) -> OAuthMetadataResponse:
    return await oauth_metadata(request)


@router.get("/oauth/authorize")
async def oauth_authorize(
    request: Request,
    response_type: str = "code",
    client_id: str = "",
    redirect_uri: str = "",
    code_challenge: str = "",
    code_challenge_method: str = "S256",
    scope: str = "",
    state: str | None = None,
    resource: str | None = None,
    tx: str | None = None,
    authorization: str | None = Header(None),
    db: Store = Depends(get_store),
) -> Response:
    """Authorize a client.

    First-party AA clients keep the original behaviour: they present a user
    bearer token and are redirected immediately. Third-party MCP clients are
    opened in a browser, so this endpoint renders a login form and a consent
    page instead; the client never chooses a vault itself.
    """
    if tx:
        parsed = mcp_oauth.read_tx_token(tx)
        if parsed is None:
            return _render_error_page(
                "授权已过期", "这次授权请求已过期，请回到客户端重新发起。"
            )
    else:
        parsed = AuthorizeRequest(
            client_id=client_id,
            redirect_uri=redirect_uri,
            response_type=response_type,
            code_challenge=code_challenge,
            code_challenge_method=code_challenge_method,
            scope=scope,
            state=state,
            resource=resource,
        )

    first_party = first_party_oauth_client(parsed.client_id)
    if first_party is not None:
        user = await _user_from_bearer(authorization, db)
        redirect_url = await _create_authorization_redirect(
            response_type=parsed.response_type,
            client_id=parsed.client_id,
            redirect_uri=parsed.redirect_uri,
            code_challenge=parsed.code_challenge,
            code_challenge_method=parsed.code_challenge_method,
            scope=parsed.scope,
            state=parsed.state,
            user=user,
            db=db,
        )
        return RedirectResponse(redirect_url)

    try:
        client = await mcp_oauth.resolve_client(db, parsed.client_id)
        requested = mcp_oauth.validate_authorize_request(parsed, client)
    except mcp_oauth.MCPOAuthError as exc:
        return _render_error_page("无法授权", str(exc))
    assert client is not None
    tx_token = tx or mcp_oauth.make_tx_token(parsed)

    user_id = mcp_oauth.read_session_user(request)
    if user_id is None:
        return _render_login_page(tx=tx_token, client_name=client.name)
    try:
        user = await db.get_user(user_id)
    except KeyError:
        response = _render_login_page(
            tx=tx_token, client_name=client.name, error="登录状态已失效，请重新登录。"
        )
        mcp_oauth.clear_session_cookie(response)
        return response
    if user.disabled:
        return _render_error_page("账号不可用", "这个账号已被禁用。")

    vaults = await db.list_wiki_vaults(user.userId)
    return _render_consent_page(
        tx=tx_token,
        client=client,
        scopes=requested,
        vaults=vaults,
        sensitive_allowed=SCOPE_PERSONA_READ in requested,
    )


@router.post("/oauth/authorize/login")
async def oauth_authorize_login(
    request: Request,
    tx: str = Form(...),
    email: str = Form(...),
    password: str = Form(...),
    db: Store = Depends(get_store),
) -> Response:
    parsed = mcp_oauth.read_tx_token(tx)
    if parsed is None:
        return _render_error_page(
            "授权已过期", "这次授权请求已过期，请回到客户端重新发起。"
        )
    client = await mcp_oauth.resolve_client(db, parsed.client_id)
    if client is None:
        return _render_error_page("无法授权", "客户端未注册或已失效。")
    try:
        mcp_oauth.validate_authorize_request(parsed, client)
    except mcp_oauth.MCPOAuthError as exc:
        return _render_error_page("无法授权", str(exc))
    _check_login_rate(request, email)
    user = await db.verify_email_user(email=email.strip(), password=password)
    if user is None:
        return _render_login_page(
            tx=tx, client_name=client.name, error="邮箱或密码不正确。"
        )
    if user.disabled:
        return _render_error_page("账号不可用", "这个账号已被禁用。")
    vaults = await db.list_wiki_vaults(user.userId)
    scopes = mcp_oauth.requested_scopes(client, parsed.scope)
    response = _render_consent_page(
        tx=tx,
        client=client,
        scopes=scopes,
        vaults=vaults,
        sensitive_allowed=SCOPE_PERSONA_READ in scopes,
    )
    mcp_oauth.set_session_cookie(response, request, user.userId)
    return response


@router.post("/oauth/authorize/decision")
async def oauth_authorize_decision(
    request: Request,
    tx: str = Form(...),
    decision: str = Form(...),
    vault_ids: list[str] = Form(default=[]),
    allow_write: str = Form(default=""),
    allow_persona: str = Form(default=""),
    db: Store = Depends(get_store),
) -> Response:
    parsed = mcp_oauth.read_tx_token(tx)
    if parsed is None:
        return _render_error_page(
            "授权已过期", "这次授权请求已过期，请回到客户端重新发起。"
        )
    user_id = mcp_oauth.read_session_user(request)
    if user_id is None:
        return _render_error_page("登录已失效", "请重新发起授权。")
    try:
        user = await db.get_user(user_id)
    except KeyError:
        return _render_error_page("登录已失效", "请重新发起授权。")
    client = await mcp_oauth.resolve_client(db, parsed.client_id)
    if client is None:
        return _render_error_page("无法授权", "客户端未注册或已失效。")
    try:
        requested = mcp_oauth.validate_authorize_request(parsed, client)
    except mcp_oauth.MCPOAuthError as exc:
        return _render_error_page("无法授权", str(exc))

    if decision != "allow":
        return _redirect_with_error(parsed, "access_denied", "user denied the request")

    selected_ids = vault_ids
    allow_write = allow_write == "1"
    allow_persona = allow_persona == "1"

    scopes = [SCOPE_WIKI_READ]
    if allow_write and SCOPE_WIKI_WRITE in requested:
        scopes.append(SCOPE_WIKI_WRITE)
    if allow_persona and SCOPE_PERSONA_READ in requested:
        scopes.append(SCOPE_PERSONA_READ)

    vaults = {vault.id: vault for vault in await db.list_wiki_vaults(user.userId)}
    selected = [vaults[item] for item in selected_ids if item in vaults]
    if not selected:
        return _render_consent_page(
            tx=tx,
            client=client,
            scopes=requested,
            vaults=list(vaults.values()),
            sensitive_allowed=SCOPE_PERSONA_READ in requested,
        )
    if any(vault.sensitive for vault in selected) and SCOPE_PERSONA_READ not in scopes:
        return _redirect_with_error(
            parsed, "access_denied", "sensitive vault selected without persona:read"
        )

    canonical_resource = _canonical_resource(request)
    resource = (parsed.resource or canonical_resource).strip()
    if resource.rstrip("/") != canonical_resource.rstrip("/"):
        return _redirect_with_error(parsed, "invalid_target", "unknown resource")
    scope_value = " ".join(scopes)
    code = await db.create_mcp_authorization_code(
        client_id=client.client_id,
        user_id=user.userId,
        redirect_uri=parsed.redirect_uri,
        scope=scope_value,
        code_challenge=parsed.code_challenge,
        code_challenge_method=parsed.code_challenge_method,
        resource=resource,
        selector={"vault_ids": [vault.id for vault in selected]},
    )
    params = {"code": code}
    if parsed.state is not None:
        params["state"] = parsed.state
    separator = "&" if "?" in parsed.redirect_uri else "?"
    # 303 switches the browser to GET for the client's callback. A 307 would
    # replay the consent POST to grok.com and the client UI would appear to
    # hang even though the code was issued.
    return RedirectResponse(
        f"{parsed.redirect_uri}{separator}{urlencode(params)}", status_code=303
    )


@router.post("/oauth/authorize", response_model=OAuthAuthorizeResponse)
async def oauth_authorize_json(
    payload: OAuthAuthorizeRequest,
    user: UserView = Depends(current_user),
    db: Store = Depends(get_store),
) -> OAuthAuthorizeResponse:
    redirect_url = await _create_authorization_redirect(
        response_type=payload.response_type,
        client_id=payload.client_id,
        redirect_uri=payload.redirect_uri,
        code_challenge=payload.code_challenge,
        code_challenge_method=payload.code_challenge_method,
        scope=payload.scope,
        state=payload.state,
        user=user,
        db=db,
    )
    return OAuthAuthorizeResponse(redirectUrl=redirect_url, serverTime=utc_now())


@router.post("/oauth/token", response_model=OAuthTokenResponse)
async def oauth_token(
    request: Request,
    grant_type: str = Form(...),
    client_id: str = Form(...),
    code: str | None = Form(None),
    redirect_uri: str | None = Form(None),
    code_verifier: str | None = Form(None),
    refresh_token: str | None = Form(None),
    client_secret: str | None = Form(None),
    db: Store = Depends(get_store),
) -> OAuthTokenResponse:
    first_party = first_party_oauth_client(client_id)
    if first_party is not None:
        if grant_type != "authorization_code":
            raise HTTPException(status_code=422, detail="grant_type must be authorization_code")
        if not code or not redirect_uri or not code_verifier:
            raise HTTPException(status_code=422, detail="code, redirect_uri and code_verifier are required")
        if not first_party.allows_redirect(redirect_uri):
            raise HTTPException(status_code=422, detail="redirect uri is not allowed")
        try:
            user, scope = await db.consume_oauth_authorization_code(
                code=code,
                client_id=client_id,
                redirect_uri=redirect_uri,
                code_verifier=code_verifier,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return OAuthTokenResponse(
            access_token=create_user_access_token(user.userId),
            expires_in=DEFAULT_USER_EXPIRES_IN,
            scope=scope,
        )

    client = await mcp_oauth.resolve_client(db, client_id)
    if client is None:
        raise HTTPException(status_code=400, detail="unknown client")
    if not await _client_authenticated(request, db, client, client_secret):
        raise HTTPException(status_code=401, detail="invalid client credentials")

    if grant_type == "authorization_code":
        if not code or not redirect_uri or not code_verifier:
            raise HTTPException(status_code=422, detail="code, redirect_uri and code_verifier are required")
        try:
            user, scope, resource, selector = await db.consume_mcp_authorization_code(
                code=code,
                client_id=client_id,
                redirect_uri=redirect_uri,
                code_verifier=code_verifier,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        canonical = _canonical_resource(request)
        if resource and resource.rstrip("/") != canonical.rstrip("/"):
            raise HTTPException(status_code=400, detail="invalid_target")
        scopes = tuple(item for item in scope.split() if item)
        if SCOPE_WIKI_READ not in scopes:
            raise HTTPException(status_code=400, detail="invalid_scope")
        vault_ids = selector.get("vault_ids") if isinstance(selector, dict) else None
        if not isinstance(vault_ids, list) or not vault_ids:
            raise HTTPException(status_code=400, detail="no vault selected")
        grant = await db.find_matching_mcp_grant(
            user_id=user.userId,
            client_id=client_id,
            resource_key=WIKI_RESOURCE_KEY,
            scopes=scopes,
            selector={"vault_ids": vault_ids},
        )
        if grant is None:
            grant = await db.create_mcp_grant(
                user_id=user.userId,
                client_id=client_id,
                resource_key=WIKI_RESOURCE_KEY,
                scopes=scopes,
                selector={"vault_ids": vault_ids},
            )
        _, access, refresh = await db.issue_mcp_tokens(
            grant=grant,
            access_ttl_seconds=MCP_ACCESS_TTL_SECONDS,
            refresh_ttl_seconds=MCP_REFRESH_TTL_SECONDS,
        )
        return OAuthTokenResponse(
            access_token=access,
            expires_in=MCP_ACCESS_TTL_SECONDS,
            scope=" ".join(scopes),
            refresh_token=refresh,
        )

    if grant_type == "refresh_token":
        if not refresh_token:
            raise HTTPException(status_code=422, detail="refresh_token is required")
        token = await db.get_mcp_token_by_refresh(refresh_token)
        if token is None or token.revoked_at is not None:
            raise HTTPException(status_code=400, detail="invalid refresh token")
        if token.client_id != client_id:
            raise HTTPException(status_code=400, detail="invalid refresh token")
        if token.refresh_expires_at is None or token.refresh_expires_at < utc_now():
            raise HTTPException(status_code=400, detail="refresh token expired")
        try:
            grant = await db.get_mcp_grant(token.grant_id)
        except KeyError:
            raise HTTPException(status_code=400, detail="grant revoked") from None
        if grant.revoked_at is not None:
            raise HTTPException(status_code=400, detail="grant revoked")
        _, access, rotated = await db.rotate_mcp_token(
            token_id=token.id,
            access_ttl_seconds=MCP_ACCESS_TTL_SECONDS,
            refresh_ttl_seconds=MCP_REFRESH_TTL_SECONDS,
        )
        return OAuthTokenResponse(
            access_token=access,
            expires_in=MCP_ACCESS_TTL_SECONDS,
            scope=" ".join(token.scopes),
            refresh_token=rotated,
        )

    raise HTTPException(status_code=422, detail="unsupported grant_type")


async def _create_authorization_redirect(
    *,
    response_type: str,
    client_id: str,
    redirect_uri: str,
    code_challenge: str,
    code_challenge_method: str,
    scope: str,
    state: str | None,
    user: UserView,
    db: Store,
) -> str:
    if response_type != "code":
        raise HTTPException(status_code=422, detail="response_type must be code")
    client = first_party_oauth_client(client_id)
    if client is None:
        raise HTTPException(status_code=404, detail="oauth client not found")
    if not client.allows_redirect(redirect_uri):
        raise HTTPException(status_code=422, detail="redirect uri is not allowed")
    try:
        code = await db.create_oauth_authorization_code(
            client_id=client_id,
            user_id=user.userId,
            redirect_uri=redirect_uri,
            scope=scope,
            code_challenge=code_challenge,
            code_challenge_method=code_challenge_method,
        )
    except KeyError:
        raise HTTPException(status_code=404, detail="oauth client not found") from None
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    params = {"code": code}
    if state is not None:
        params["state"] = state
    return f"{redirect_uri}?{urlencode(params)}"


async def _user_from_bearer(authorization: str | None, db: Store) -> UserView:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="invalid user access token")
    from agent_server.core.auth import verify_user_access_token

    user_id = verify_user_access_token(authorization[7:])
    if user_id is None:
        raise HTTPException(status_code=401, detail="invalid user access token")
    try:
        return await db.get_user(user_id)
    except KeyError:
        raise HTTPException(status_code=401, detail="user no longer exists") from None


async def _client_authenticated(
    request: Request,
    db: Store,
    client: MCPOAuthClient,
    form_secret: str | None,
) -> bool:
    if not client.has_secret:
        return True
    secret = form_secret
    header = request.headers.get("authorization", "")
    if header.lower().startswith("basic "):
        try:
            decoded = base64.b64decode(header[6:], validate=True).decode("utf-8")
            basic_client, _, basic_secret = decoded.partition(":")
        except (binascii.Error, UnicodeDecodeError):
            return False
        if unquote(basic_client) != client.client_id:
            return False
        secret = unquote(basic_secret)
    if not secret:
        return False
    return await db.verify_mcp_oauth_client_secret(client.client_id, secret)


def _canonical_resource(request: Request) -> str:
    return f"{mcp_oauth.public_origin(request)}{WIKI_ENDPOINT_PATH}"


def _public_origin(request: Request) -> str:
    return mcp_oauth.public_origin(request)

"""Browser-facing MCP OAuth: client resolution, login, consent and cookies.

The MCP authorization code flow runs in a browser opened by the external AI
client. That browser has no AA bearer token, so the server renders a small
login form and a consent page itself. The consent page is the only place a
user chooses which vaults a client may see; the client can request scopes but
never a vault id.

State that must survive the login round trip (client, redirect URI, PKCE,
requested scopes, state, resource) is carried in a short-lived HMAC-signed
transaction token. The logged-in user is carried in an HttpOnly signed cookie
scoped to /api/v2/oauth.
"""

from __future__ import annotations

import asyncio
import html
import ipaddress
import socket
from dataclasses import dataclass
from typing import Any
from urllib.parse import parse_qs, urlencode, urlparse

import httpx
from fastapi import Request
from fastapi.responses import HTMLResponse, RedirectResponse, Response
from loguru import logger

from agent_server.core.auth import create_signed_token, verify_signed_token
from agent_server.core.mcp_models import (
    MCPOAuthClient,
    SCOPE_PERSONA_READ,
    SCOPE_WIKI_READ,
    SCOPE_WIKI_WRITE,
    WIKI_SCOPES,
    WikiVault,
)

MCP_SESSION_COOKIE = "aa_mcp_session"
MCP_SESSION_KIND = "mcp_oauth_session"
MCP_TX_KIND = "mcp_oauth_tx"
MCP_SESSION_TTL_SECONDS = 1800
MCP_TX_TTL_SECONDS = 600
CIMD_MAX_BYTES = 64 * 1024
CIMD_TIMEOUT_SECONDS = 5.0


class MCPOAuthError(ValueError):
    """A user-correctable OAuth error (bad client, redirect or scope)."""


@dataclass(frozen=True, slots=True)
class AuthorizeRequest:
    client_id: str
    redirect_uri: str
    response_type: str
    code_challenge: str
    code_challenge_method: str
    scope: str
    state: str | None
    resource: str | None

    def tx_payload(self) -> dict[str, Any]:
        return {
            "client_id": self.client_id,
            "redirect_uri": self.redirect_uri,
            "response_type": self.response_type,
            "code_challenge": self.code_challenge,
            "code_challenge_method": self.code_challenge_method,
            "scope": self.scope,
            "state": self.state,
            "resource": self.resource,
        }


def public_origin(request: Request) -> str:
    forwarded_proto = request.headers.get("x-forwarded-proto")
    forwarded_host = request.headers.get("x-forwarded-host")
    scheme = forwarded_proto or request.url.scheme
    host = forwarded_host or request.url.netloc
    return f"{scheme}://{host}"


def prm_path(resource_path: str) -> str:
    return f"/.well-known/oauth-protected-resource{resource_path}"


def prm_url(request: Request, resource_path: str) -> str:
    return f"{public_origin(request)}{prm_path(resource_path)}"


def _scope_set(value: str) -> tuple[str, ...]:
    return tuple(part for part in value.replace(",", " ").split() if part)


def requested_scopes(client: MCPOAuthClient | None, scope: str) -> tuple[str, ...]:
    requested = _scope_set(scope)
    if not requested:
        requested = (SCOPE_WIKI_READ,)
    unknown = [item for item in requested if item not in WIKI_SCOPES]
    if unknown:
        raise MCPOAuthError(f"unsupported scope: {', '.join(unknown)}")
    if client is not None and client.scopes:
        disallowed = [item for item in requested if item not in client.scopes]
        if disallowed:
            raise MCPOAuthError(f"scope not allowed for this client: {', '.join(disallowed)}")
    return requested


def validate_authorize_request(
    request: AuthorizeRequest, client: MCPOAuthClient | None
) -> tuple[str, ...]:
    if request.response_type != "code":
        raise MCPOAuthError("response_type must be code")
    if request.code_challenge_method != "S256":
        raise MCPOAuthError("code_challenge_method must be S256")
    if not request.code_challenge:
        raise MCPOAuthError("code_challenge is required")
    if client is None:
        raise MCPOAuthError("unknown oauth client")
    if request.redirect_uri not in client.redirect_uris:
        raise MCPOAuthError("redirect_uri is not registered for this client")
    return requested_scopes(client, request.scope)


async def resolve_client(store: Any, client_id: str) -> MCPOAuthClient | None:
    """Resolve a pre-registered/DCR client or a CIMD URL client."""
    client = await store.get_mcp_oauth_client(client_id)
    if client is not None:
        return client
    if client_id.startswith("https://"):
        return await fetch_cimd_client(store, client_id)
    return None


async def fetch_cimd_client(store: Any, client_id: str) -> MCPOAuthClient | None:
    """Fetch and cache an OAuth Client ID Metadata Document.

    CIMD is the preferred registration mechanism in MCP 2026-07-28. Only
    public HTTPS URLs are accepted; redirects are not followed so an attacker
    cannot bounce the fetch into an internal address.
    """
    try:
        await _assert_public_https(client_id)
        async with httpx.AsyncClient(timeout=CIMD_TIMEOUT_SECONDS, follow_redirects=False) as client:
            response = await client.get(client_id, headers={"Accept": "application/json"})
        if response.status_code != 200:
            return None
        if len(response.content) > CIMD_MAX_BYTES:
            return None
        payload = response.json()
    except (MCPOAuthError, httpx.HTTPError, ValueError, OSError):
        logger.warning("CIMD fetch failed client_id={}", client_id)
        return None
    if not isinstance(payload, dict):
        return None
    if payload.get("client_id") not in (None, client_id):
        return None
    redirect_uris = payload.get("redirect_uris")
    if not isinstance(redirect_uris, list) or not all(
        isinstance(item, str) for item in redirect_uris
    ):
        return None
    scope = payload.get("scope") if isinstance(payload.get("scope"), str) else ""
    scopes = _scope_set(scope) or WIKI_SCOPES
    name = payload.get("client_name") if isinstance(payload.get("client_name"), str) else client_id
    try:
        return await store.upsert_cimd_oauth_client(
            client_id=client_id,
            name=name,
            redirect_uris=tuple(redirect_uris),
            scopes=tuple(item for item in scopes if item in WIKI_SCOPES),
            metadata=payload,
        )
    except ValueError:
        return None


async def _assert_public_https(url: str) -> None:
    parsed = urlparse(url)
    if parsed.scheme != "https" or not parsed.hostname:
        raise MCPOAuthError("client_id must be a public https URL")
    try:
        infos = await asyncio.get_running_loop().getaddrinfo(
            parsed.hostname, parsed.port or 443, type=socket.SOCK_STREAM
        )
    except OSError as exc:
        raise MCPOAuthError("client_id host cannot be resolved") from exc
    for info in infos:
        address = ipaddress.ip_address(info[4][0])
        if (
            address.is_private
            or address.is_loopback
            or address.is_link_local
            or address.is_reserved
            or address.is_multicast
            or address.is_unspecified
        ):
            raise MCPOAuthError("client_id host is not public")


# ---------------------------------------------------------------------- tokens


def make_tx_token(request: AuthorizeRequest) -> str:
    return create_signed_token(MCP_TX_KIND, request.tx_payload(), MCP_TX_TTL_SECONDS)


def read_tx_token(value: str) -> AuthorizeRequest | None:
    payload = verify_signed_token(MCP_TX_KIND, value)
    if payload is None:
        return None
    try:
        return AuthorizeRequest(
            client_id=str(payload["client_id"]),
            redirect_uri=str(payload["redirect_uri"]),
            response_type=str(payload["response_type"]),
            code_challenge=str(payload["code_challenge"]),
            code_challenge_method=str(payload["code_challenge_method"]),
            scope=str(payload.get("scope") or ""),
            state=payload.get("state") if isinstance(payload.get("state"), str) else None,
            resource=payload.get("resource") if isinstance(payload.get("resource"), str) else None,
        )
    except (KeyError, TypeError):
        return None


def make_session_cookie(user_id: str) -> str:
    return create_signed_token(MCP_SESSION_KIND, {"sub": user_id}, MCP_SESSION_TTL_SECONDS)


def read_session_user(request: Request) -> str | None:
    value = request.cookies.get(MCP_SESSION_COOKIE)
    if not value:
        return None
    payload = verify_signed_token(MCP_SESSION_KIND, value)
    if payload is None:
        return None
    subject = payload.get("sub")
    return subject if isinstance(subject, str) and subject else None


def set_session_cookie(response: Response, request: Request, user_id: str) -> None:
    response.set_cookie(
        MCP_SESSION_COOKIE,
        make_session_cookie(user_id),
        max_age=MCP_SESSION_TTL_SECONDS,
        httponly=True,
        secure=request.url.scheme == "https"
        or request.headers.get("x-forwarded-proto") == "https",
        samesite="lax",
        path="/api/v2/oauth",
    )


def clear_session_cookie(response: Response) -> None:
    response.delete_cookie(MCP_SESSION_COOKIE, path="/api/v2/oauth")


def redirect_with_error(request: AuthorizeRequest, error: str, description: str) -> RedirectResponse:
    params: dict[str, str] = {"error": error, "error_description": description}
    if request.state is not None:
        params["state"] = request.state
    separator = "&" if "?" in request.redirect_uri else "?"
    return RedirectResponse(f"{request.redirect_uri}{separator}{urlencode(params)}")


# ------------------------------------------------------------------------ HTML

_PAGE_STYLE = """
:root{color-scheme:light dark}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;
background:#f4f2ed;color:#24231f;font:15px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",
"PingFang SC","Hiragino Sans GB",sans-serif;padding:24px}
.card{width:100%;max-width:440px;background:#fff;border:1px solid rgba(0,0,0,.08);
border-radius:20px;padding:28px;box-shadow:0 10px 30px rgba(0,0,0,.06)}
h1{font-size:21px;line-height:1.25;margin:0 0 6px;font-weight:650}
p{margin:0 0 16px;color:#6b6861}
label.row{display:flex;align-items:flex-start;gap:10px;padding:9px 0;border-top:1px solid #eeece7}
label.row:first-of-type{border-top:0}
label.row input{margin-top:3px;accent-color:#b4552d}
.small{font-size:12.5px;color:#8a867e}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
button{width:100%;border:0;border-radius:12px;padding:12px 16px;font-size:15px;font-weight:600;
cursor:pointer;margin-top:10px}
.primary{background:#24231f;color:#fff}
.secondary{background:#f1efe9;color:#24231f}
.danger{background:#fff;color:#a33a2a;border:1px solid #e6c9c1}
input[type=email],input[type=password]{width:100%;padding:11px 12px;border:1px solid #ddd9d1;
border-radius:11px;font-size:15px;background:#fbfaf7;margin:4px 0 12px}
.error{background:#fdf1ee;color:#a33a2a;border-radius:10px;padding:10px 12px;margin:0 0 14px;
font-size:13.5px}
.badge{display:inline-block;padding:2px 8px;border-radius:999px;background:#f1efe9;font-size:12px;
color:#6b6861;margin-left:6px}
@media (prefers-color-scheme:dark){
body{background:#171614;color:#f2efe9}
.card{background:#211f1c;border-color:rgba(255,255,255,.09);box-shadow:none}
p,.small{color:#a8a39a}
label.row{border-color:#33302b}
input[type=email],input[type=password]{background:#191816;border-color:#3a3731;color:#f2efe9}
.secondary{background:#2b2824;color:#f2efe9}
.primary{background:#f2efe9;color:#171614}
.badge{background:#2b2824;color:#a8a39a}
.error{background:#3a211d;color:#f0b4a8}
}
"""


def _page(title: str, body: str) -> HTMLResponse:
    document = f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(title)}</title><style>{_PAGE_STYLE}</style></head>
<body><main class="card">{body}</main></body></html>"""
    return HTMLResponse(
        document,
        headers={
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'",
            "X-Frame-Options": "DENY",
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "no-store",
        },
    )


def render_login_page(
    *,
    tx: str,
    client_name: str,
    error: str | None = None,
) -> HTMLResponse:
    error_html = f'<div class="error">{html.escape(error)}</div>' if error else ""
    body = f"""
<h1>登录 Agents Anywhere</h1>
<p><strong>{html.escape(client_name)}</strong> 想访问你的 Wiki。先登录你的 AA 账号。</p>
{error_html}
<form method="post" action="/api/v2/oauth/authorize/login">
  <input type="hidden" name="tx" value="{html.escape(tx)}">
  <label class="small" for="email">邮箱</label>
  <input id="email" type="email" name="email" autocomplete="username" required autofocus>
  <label class="small" for="password">密码</label>
  <input id="password" type="password" name="password" autocomplete="current-password" required>
  <button class="primary" type="submit">登录</button>
</form>
<p class="small" style="margin-top:14px">登录状态只用于这次授权，30 分钟后失效。</p>
"""
    return _page("登录 · Agents Anywhere", body)


def render_consent_page(
    *,
    tx: str,
    client: MCPOAuthClient,
    scopes: tuple[str, ...],
    vaults: list[WikiVault],
    sensitive_allowed: bool,
) -> HTMLResponse:
    write_requested = SCOPE_WIKI_WRITE in scopes
    read_requested = SCOPE_WIKI_READ in scopes or write_requested
    persona_requested = SCOPE_PERSONA_READ in scopes
    vault_rows: list[str] = []
    for vault in vaults:
        if vault.sensitive and not persona_requested:
            continue
        checked = " checked" if not vault.sensitive else ""
        badge = '<span class="badge">敏感</span>' if vault.sensitive else ""
        vault_rows.append(
            f"""<label class="row"><input type="checkbox" name="vault_ids" value="{html.escape(vault.id)}"{checked}>
<span><strong>{html.escape(vault.name)}</strong>{badge}<br>
<span class="small mono">{html.escape(vault.root)}</span></span></label>"""
        )
    if not vault_rows:
        vault_block = (
            '<p class="small">还没有可授权的库。先在 AA 的 Wiki 里打开一次库，让服务端登记它。</p>'
        )
    else:
        vault_block = "".join(vault_rows)
    scope_rows = []
    if read_requested:
        scope_rows.append(
            '<label class="row"><input type="checkbox" checked disabled>'
            "<span>读取笔记和附件</span></label>"
        )
    if write_requested:
        scope_rows.append(
            '<label class="row"><input type="checkbox" name="allow_write" value="1" checked>'
            "<span>写入、移动和删除（删除进回收站，可恢复）</span></label>"
        )
    if persona_requested:
        scope_rows.append(
            '<label class="row"><input type="checkbox" name="allow_persona" value="1">'
            "<span>允许访问标记为「敏感」的库（例如关于我）</span></label>"
        )
    source_label = {
        "cimd": "CIMD",
        "dcr": "动态注册",
        "admin": "预注册",
        "first_party": "AA 官方",
    }.get(client.source, client.source)
    body = f"""
<h1>授权 {html.escape(client.name)}</h1>
<p>这个客户端将能以你的身份访问下列 Wiki 库。<span class="badge">{html.escape(source_label)}</span></p>
<form method="post" action="/api/v2/oauth/authorize/decision">
  <input type="hidden" name="tx" value="{html.escape(tx)}">
  <p class="small" style="margin-bottom:4px">可访问的库</p>
  {vault_block}
  <p class="small" style="margin:16px 0 4px">权限</p>
  {''.join(scope_rows)}
  <button class="primary" type="submit" name="decision" value="allow">允许</button>
  <button class="danger" type="submit" name="decision" value="deny" formnovalidate>拒绝</button>
</form>
<p class="small" style="margin-top:14px">你随时可以在 AA 的 MCP 管理里收窄或撤销这次授权。</p>
"""
    return _page(f"授权 · {client.name}", body)


def render_error_page(title: str, message: str) -> HTMLResponse:
    return _page(title, f"<h1>{html.escape(title)}</h1><p>{html.escape(message)}</p>")


def parse_form_body(body: bytes) -> dict[str, list[str]]:
    return parse_qs(body.decode("utf-8", errors="replace"), keep_blank_values=True)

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
    return RedirectResponse(
        f"{request.redirect_uri}{separator}{urlencode(params)}", status_code=303
    )


# ------------------------------------------------------------------------ HTML

_PAGE_STYLE = """
:root{
  color-scheme:light dark;
  --paper:#efe9dd; --sheet:#fbf8f0; --ink:#1d1b16; --muted:#6f685b;
  --line:#d8d0c0; --line-strong:#c4b9a5; --accent:#a64b2a; --accent-soft:#f0e2d7;
  --ok:#3f6b4f;
  --mono:ui-monospace,SFMono-Regular,"SF Mono",Menlo,Consolas,monospace;
  --serif:"New York",ui-serif,"Iowan Old Style",Georgia,"Songti SC",serif;
  --sans:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Hiragino Sans GB",sans-serif;
}
*{box-sizing:border-box}
html,body{min-height:100%}
body{
  margin:0; padding:28px 18px 36px; display:flex; align-items:center; justify-content:center;
  background:
    radial-gradient(120% 80% at 18% 0%, rgba(255,255,255,.55), transparent 60%),
    repeating-linear-gradient(90deg, transparent 0 6px, rgba(60,48,30,.018) 6px 7px),
    var(--paper);
  color:var(--ink); font:15px/1.6 var(--sans);
}
.sheet{
  width:100%; max-width:520px; position:relative; background:var(--sheet);
  border:1px solid var(--line); border-radius:3px;
  box-shadow:0 1px 0 rgba(60,45,25,.05), 0 26px 50px -34px rgba(40,30,15,.45);
  padding:28px 26px 22px 30px;
}
.sheet::before{
  content:""; position:absolute; left:16px; top:0; bottom:0; width:1px;
  background:rgba(166,75,42,.16);
}
.doc-head{display:flex; align-items:flex-start; justify-content:space-between; gap:16px;
  padding-bottom:14px; border-bottom:1px solid var(--line)}
.brand{font:600 11px/1.2 var(--mono); letter-spacing:.16em; text-transform:uppercase}
.brand span{display:block; margin-top:7px; color:var(--muted); font-weight:400;
  letter-spacing:.08em; font-size:9.5px; text-transform:none}
.seal{width:46px; height:46px; flex:0 0 46px; border:1.5px solid var(--accent);
  border-radius:50%; color:var(--accent); display:flex; flex-direction:column;
  align-items:center; justify-content:center; transform:rotate(-7deg); opacity:.8}
.seal b{font:700 12px/1 var(--mono); letter-spacing:.06em}
.seal small{font:8px/1 var(--mono); letter-spacing:.14em; margin-top:3px}
.kicker{margin-top:26px; font:600 10px/1 var(--mono); letter-spacing:.16em;
  text-transform:uppercase; color:var(--accent)}
h1{font:400 31px/1.18 var(--serif); letter-spacing:-.015em; margin:10px 0 10px}
h1 em{font-style:italic}
.lede{margin:0 0 24px; color:var(--muted); font-size:14px; max-width:44ch}
.section{margin-top:22px}
.section-head{display:flex; align-items:center; gap:9px; margin-bottom:4px}
.num{font:600 9.5px/1 var(--mono); letter-spacing:.1em; color:var(--accent)}
.section-title{font:600 9.5px/1 var(--mono); letter-spacing:.14em; text-transform:uppercase; color:var(--muted)}
.rule{flex:1; height:1px; background:var(--line)}
.source{font:9px/1 var(--mono); letter-spacing:.08em; color:var(--muted);
  border:1px solid var(--line); border-radius:2px; padding:3px 5px; text-transform:uppercase}
.vault{display:flex; gap:11px; align-items:flex-start; padding:12px 0;
  border-bottom:1px solid var(--line)}
.vault:last-child{border-bottom:0}
.check{appearance:none; -webkit-appearance:none; width:17px; height:17px; margin:2px 0 0;
  flex:0 0 17px; border:1.5px solid var(--line-strong); border-radius:2px;
  background:transparent; position:relative; cursor:pointer}
.check:checked{background:var(--ink); border-color:var(--ink)}
.check:checked::after{content:""; position:absolute; left:5px; top:1px; width:4px; height:9px;
  border:solid var(--sheet); border-width:0 1.5px 1.5px 0; transform:rotate(45deg)}
.check:disabled{opacity:.55; cursor:default}
.vault-body{min-width:0}
.vault-name{display:block; font-weight:600; font-size:15px; letter-spacing:-.01em}
.vault-path{display:block; margin-top:3px; font:10px/1.45 var(--mono); color:var(--muted);
  word-break:break-all}
.tag{display:inline-block; margin-left:7px; padding:1px 5px; border:1px solid #d9bfb2;
  color:var(--accent); font:8.5px/1.4 var(--mono); letter-spacing:.08em;
  text-transform:uppercase; border-radius:2px; vertical-align:2px}
.permission{display:flex; gap:11px; align-items:flex-start; padding:11px 0;
  border-bottom:1px solid var(--line)}
.permission:last-child{border-bottom:0}
.permission-name{display:block; font-size:14px; font-weight:550}
.permission-note{display:block; margin-top:2px; color:var(--muted); font-size:12px; line-height:1.5}
.actions{margin-top:26px}
button.primary{width:100%; border:0; border-radius:3px; padding:14px 16px;
  background:var(--ink); color:var(--sheet); font:600 15px/1 var(--sans); cursor:pointer}
button.primary:active{transform:translateY(1px)}
button.deny{display:block; width:100%; margin-top:10px; padding:10px; border:0;
  background:none; color:var(--muted); font:13px/1 var(--sans); text-decoration:underline;
  text-underline-offset:3px; cursor:pointer}
.field{margin:18px 0 0}
.field label{display:block; font:600 9.5px/1 var(--mono); letter-spacing:.14em;
  text-transform:uppercase; color:var(--muted); margin-bottom:5px}
.field input{width:100%; padding:8px 0 9px; border:0; border-bottom:1px solid var(--line-strong);
  border-radius:0; background:transparent; color:var(--ink); font:17px/1.3 var(--sans);
  outline:none}
.field input:focus{border-bottom-color:var(--accent)}
.field input:-webkit-autofill{-webkit-text-fill-color:var(--ink);
  transition:background-color 9999s ease-out}
.error{margin:0 0 14px; padding:10px 12px; border-left:2px solid var(--accent);
  background:var(--accent-soft); color:#7d3520; font-size:13px}
.doc-footer{display:flex; justify-content:space-between; gap:14px; margin-top:24px;
  padding-top:12px; border-top:1px solid var(--line); color:var(--muted); font-size:11px}
.doc-footer .ref{font:9px/1.4 var(--mono); letter-spacing:.08em; white-space:nowrap}
.empty{padding:12px 0; color:var(--muted); font-size:13px}
@media (prefers-color-scheme:dark){
  :root{--paper:#141210; --sheet:#1d1a16; --ink:#efe8db; --muted:#a49a89;
    --line:#332e27; --line-strong:#4a4339; --accent:#d07a55; --accent-soft:#33231c}
  body{background:
    radial-gradient(120% 80% at 18% 0%, rgba(255,255,255,.03), transparent 60%),
    repeating-linear-gradient(90deg, transparent 0 6px, rgba(255,255,255,.012) 6px 7px),
    var(--paper)}
  .sheet{box-shadow:0 26px 50px -34px rgba(0,0,0,.8)}
  .error{color:#f0b4a0}
  .tag{border-color:#5c3a2c}
}
@media (max-width:420px){
  body{padding:14px 12px 24px; align-items:flex-start}
  .sheet{padding:22px 18px 18px 24px}
  h1{font-size:28px}
}
"""


def _page(title: str, body: str) -> HTMLResponse:
    document = f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>{html.escape(title)}</title><style>{_PAGE_STYLE}</style></head>
<body><main class="sheet">{body}</main></body></html>"""
    return HTMLResponse(
        document,
        headers={
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'",
            "X-Frame-Options": "DENY",
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "no-store",
        },
    )


def _doc_head() -> str:
    return """
<header class="doc-head">
  <div class="brand">Agents Anywhere<span>Wiki Anywhere · Access</span></div>
  <div class="seal"><b>AA</b><small>AUTH</small></div>
</header>
"""


def _doc_footer(note: str, ref: str) -> str:
    return f"""
<footer class="doc-footer"><span>{html.escape(note)}</span><span class="ref">{html.escape(ref)}</span></footer>
"""


def render_login_page(
    *,
    tx: str,
    client_name: str,
    error: str | None = None,
) -> HTMLResponse:
    error_html = f'<div class="error">{html.escape(error)}</div>' if error else ""
    body = f"""
{_doc_head()}
<div class="kicker">登录继续</div>
<h1>登录以授权<br><em>{html.escape(client_name)}</em></h1>
<p class="lede">{html.escape(client_name)} 请求访问你的 Wiki。使用你的 Agents Anywhere 账号登录，登录状态只用于这次授权。</p>
{error_html}
<form method="post" action="/api/v2/oauth/authorize/login">
  <input type="hidden" name="tx" value="{html.escape(tx)}">
  <div class="field">
    <label for="email">邮箱</label>
    <input id="email" type="email" name="email" autocomplete="username" required autofocus>
  </div>
  <div class="field">
    <label for="password">密码</label>
    <input id="password" type="password" name="password" autocomplete="current-password" required>
  </div>
  <div class="actions">
    <button class="primary" type="submit">登录</button>
  </div>
</form>
{_doc_footer("登录状态 30 分钟后失效。", "REF · OAUTH")}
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
        tag = '<span class="tag">敏感</span>' if vault.sensitive else ""
        vault_rows.append(
            f"""<label class="vault"><input class="check" type="checkbox" name="vault_ids" value="{html.escape(vault.id)}"{checked}>
<span class="vault-body"><span class="vault-name">{html.escape(vault.name)}{tag}</span>
<span class="vault-path">{html.escape(vault.root)}</span></span></label>"""
        )
    if not vault_rows:
        vault_block = (
            '<p class="empty">还没有可授权的库。先在 AA 的 Wiki 里打开一次库，让服务端登记它。</p>'
        )
    else:
        vault_block = "".join(vault_rows)
    scope_rows = []
    if read_requested:
        scope_rows.append(
            '<label class="permission"><input class="check" type="checkbox" checked disabled>'
            '<span><span class="permission-name">读取笔记和附件</span>'
            '<span class="permission-note">搜索、打开、预览这个库里的内容</span></span></label>'
        )
    if write_requested:
        scope_rows.append(
            '<label class="permission"><input class="check" type="checkbox" name="allow_write" value="1" checked>'
            '<span><span class="permission-name">写入、移动和删除</span>'
            '<span class="permission-note">修改笔记；删除会进入回收站，可恢复</span></span></label>'
        )
    if persona_requested:
        scope_rows.append(
            '<label class="permission"><input class="check" type="checkbox" name="allow_persona" value="1">'
            '<span><span class="permission-name">访问标记为敏感的库</span>'
            '<span class="permission-note">敏感库由你在 AA 里标记，默认不勾选</span></span></label>'
        )
    source_label = {
        "cimd": "CIMD",
        "dcr": "动态注册",
        "admin": "预注册",
        "first_party": "AA 官方",
    }.get(client.source, client.source)
    body = f"""
{_doc_head()}
<div class="kicker">授权请求</div>
<h1><em>{html.escape(client.name)}</em><br>请求访问你的 Wiki</h1>
<p class="lede">确认它可以查看哪些库、执行哪些操作。授权随时可以在 AA 里收窄或撤销。</p>
<form method="post" action="/api/v2/oauth/authorize/decision">
  <input type="hidden" name="tx" value="{html.escape(tx)}">
  <section class="section">
    <div class="section-head"><span class="num">01</span><span class="section-title">可访问的库</span>
      <span class="rule"></span><span class="source">{html.escape(source_label)}</span></div>
    <div class="vault-list">{vault_block}</div>
  </section>
  <section class="section">
    <div class="section-head"><span class="num">02</span><span class="section-title">权限</span>
      <span class="rule"></span></div>
    {''.join(scope_rows)}
  </section>
  <div class="actions">
    <button class="primary" type="submit" name="decision" value="allow">允许访问</button>
    <button class="deny" type="submit" name="decision" value="deny" formnovalidate>拒绝</button>
  </div>
</form>
{_doc_footer("你随时可以在 AA 的 MCP 管理里收窄或撤销这次授权。", "REF · WIKI-ANYWHERE")}
"""
    return _page(f"授权 · {client.name}", body)


def render_error_page(title: str, message: str) -> HTMLResponse:
    body = f"""
{_doc_head()}
<div class="kicker">无法继续</div>
<h1>{html.escape(title)}</h1>
<p class="lede">{html.escape(message)}</p>
{_doc_footer("请回到客户端重新发起授权。", "REF · OAUTH")}
"""
    return _page(title, body)


def parse_form_body(body: bytes) -> dict[str, list[str]]:
    return parse_qs(body.decode("utf-8", errors="replace"), keep_blank_values=True)

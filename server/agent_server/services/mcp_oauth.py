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
import secrets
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
  color-scheme:light;
  --bg:#faf9f5; --ink:#141413; --body:#52514e; --muted:#7a7770;
  --line:#e8e6dc; --line-strong:#d1cfc5; --field:#f0eee6;
  --accent:#d97757; --danger-bg:#fdf1ee; --danger-ink:#8f3524;
  --sans:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Hiragino Sans GB",sans-serif;
  --serif:"Anthropic Serif","New York",ui-serif,"Iowan Old Style",Georgia,"Songti SC","Noto Serif SC",serif;
  --mono:ui-monospace,SFMono-Regular,"SF Mono",Menlo,Consolas,monospace;
}
*{box-sizing:border-box}
html,body{min-height:100%}
body{
  margin:0; background:var(--bg); color:var(--ink);
  font:16px/1.55 var(--sans); -webkit-font-smoothing:antialiased;
}
.page{width:100%; max-width:560px; margin:0 auto; padding:30px 22px 48px}
.top{
  display:flex; align-items:center; justify-content:space-between; gap:14px;
  padding-bottom:16px; border-bottom:1px solid var(--line);
}
.wordmark{display:flex; align-items:center; gap:9px; font-size:15px; font-weight:600;
  letter-spacing:-.01em; white-space:nowrap}
.mark{width:9px; height:9px; background:var(--accent); border-radius:2px;
  transform:rotate(45deg); flex:0 0 9px}
.crumb{font-size:12px; color:var(--muted); letter-spacing:.01em; white-space:nowrap}
.hero{padding-top:52px}
.eyebrow{font:600 11px/1 var(--sans); letter-spacing:.14em; text-transform:uppercase;
  color:var(--muted); margin:0}
h1{
  font:400 40px/1.12 var(--serif); letter-spacing:-.02em; margin:16px 0 18px;
  text-wrap:balance;
}
.lede{margin:0 0 34px; color:var(--body); font-size:17px; line-height:1.55; max-width:46ch}
.section{margin-top:34px}
.section-title{font:600 13px/1 var(--sans); color:var(--ink); margin:0 0 6px}
.vault{
  display:flex; align-items:flex-start; gap:14px; padding:15px 0;
  border-bottom:1px solid var(--line); cursor:pointer;
}
.vault:last-child{border-bottom:0}
.check{
  appearance:none; -webkit-appearance:none; width:21px; height:21px; margin:1px 0 0;
  flex:0 0 21px; border:1.5px solid #b8b5ac; border-radius:5px; background:#fff;
  position:relative; cursor:pointer;
}
.check:checked{background:#141413; border-color:#141413}
.check:checked::after{content:""; position:absolute; left:6px; top:2px; width:5px; height:10px;
  border:solid #faf9f5; border-width:0 2px 2px 0; transform:rotate(45deg)}
.check:disabled{opacity:.5; cursor:default}
.vault-body{min-width:0; flex:1}
.vault-name{display:block; font-size:16px; font-weight:600; letter-spacing:-.01em}
.vault-path{display:block; margin-top:3px; font:12.5px/1.5 var(--mono); color:var(--muted);
  word-break:break-all}
.tag{display:inline-block; margin-left:8px; padding:2px 7px; border-radius:6px;
  background:var(--field); color:var(--muted); font:11px/1.4 var(--sans);
  font-weight:500; vertical-align:2px}
.permission{display:flex; align-items:flex-start; gap:14px; padding:14px 0;
  border-bottom:1px solid var(--line); cursor:pointer}
.permission:last-child{border-bottom:0}
.permission-name{display:block; font-size:16px; font-weight:600; letter-spacing:-.01em}
.permission-note{display:block; margin-top:2px; color:var(--muted); font-size:13.5px;
  line-height:1.5}
.actions{margin-top:40px}
button.primary{
  width:100%; height:52px; border:0; border-radius:8px; background:#141413;
  color:#faf9f5; font:600 16px/1 var(--sans); cursor:pointer;
}
button.primary:active{opacity:.88}
button.secondary{
  width:100%; height:52px; margin-top:10px; border:1px solid var(--line-strong);
  border-radius:8px; background:#e8e6dc; color:#4d4c48;
  font:600 16px/1 var(--sans); cursor:pointer;
}
button.secondary:active{opacity:.88}
.field{margin-top:20px}
.field label{display:block; font:600 13px/1 var(--sans); color:var(--ink); margin-bottom:8px}
.field input{
  width:100%; height:50px; padding:0 14px; border:1px solid transparent; border-radius:8px;
  background:var(--field); color:var(--ink); font:16px/1.2 var(--sans); outline:none;
}
.field input:focus{border-color:var(--accent); background:var(--bg)}
.field input:-webkit-autofill{-webkit-text-fill-color:var(--ink);
  transition:background-color 9999s ease-out}
.error{
  margin:0 0 16px; padding:11px 13px; border:1px solid #f0c9bf; border-radius:8px;
  background:var(--danger-bg); color:var(--danger-ink); font-size:13.5px;
}
.note{margin-top:28px; color:var(--muted); font-size:12.5px; line-height:1.65}
.empty{padding:14px 0; color:var(--muted); font-size:14px}
@media (min-width:600px){
  .page{padding-top:40px}
  h1{font-size:48px}
  .hero{padding-top:64px}
}
"""


_SUBMIT_GUARD = """
(function () {
  document.addEventListener('submit', function (event) {
    var form = event.target;
    if (!form || form.tagName !== 'FORM') return;
    if (form.dataset.busy === '1') { event.preventDefault(); return; }
    form.dataset.busy = '1';
    var submitter = event.submitter;
    if (submitter && submitter.classList.contains('primary')) {
      submitter.textContent = form.dataset.busyLabel || '正在处理…';
      submitter.style.opacity = '.7';
    }
    setTimeout(function () { form.dataset.busy = '0'; }, 4000);
  }, true);
})();
"""


def _page(title: str, body: str) -> HTMLResponse:
    nonce = secrets.token_urlsafe(16)
    document = f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light">
<title>{html.escape(title)}</title><style>{_PAGE_STYLE}</style></head>
<body><main class="page">{body}</main>
<script nonce="{nonce}">{_SUBMIT_GUARD}</script></body></html>"""
    return HTMLResponse(
        document,
        headers={
            "Content-Security-Policy": (
                "default-src 'none'; style-src 'unsafe-inline'; "
                f"script-src 'nonce-{nonce}'; form-action 'self'"
            ),
            "X-Frame-Options": "DENY",
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "no-store",
        },
    )


def _top(crumb: str) -> str:
    return f"""
<header class="top">
  <div class="wordmark"><span class="mark" aria-hidden="true"></span>Agents Anywhere</div>
  <div class="crumb">{html.escape(crumb)}</div>
</header>
"""


def _note(text: str) -> str:
    return f'<p class="note">{html.escape(text)}</p>'


def render_login_page(
    *,
    tx: str,
    client_name: str,
    error: str | None = None,
) -> HTMLResponse:
    error_html = f'<div class="error">{html.escape(error)}</div>' if error else ""
    body = f"""
{_top("Agents Anywhere · Sign in")}
<section class="hero">
  <p class="eyebrow">登录继续</p>
  <h1>登录以授权<br>{html.escape(client_name)}</h1>
  <p class="lede">{html.escape(client_name)} 请求访问你的 Wiki。使用你的 Agents Anywhere 账号登录，登录状态只用于这次授权。</p>
  {error_html}
  <form method="post" action="/api/v2/oauth/authorize/login" data-busy-label="正在登录…">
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
  {_note("登录状态 30 分钟后失效。")}
</section>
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
    body = f"""
{_top("Wiki Anywhere · Access")}
<section class="hero">
  <p class="eyebrow">授权请求</p>
  <h1>{html.escape(client.name)}<br>请求访问你的 Wiki</h1>
  <p class="lede">确认它可以查看哪些库、执行哪些操作。授权随时可以在 AA 里收窄或撤销。</p>
  <form method="post" action="/api/v2/oauth/authorize/decision" data-busy-label="正在授权…">
    <input type="hidden" name="tx" value="{html.escape(tx)}">
    <section class="section">
      <p class="section-title">可访问的库</p>
      <div class="vault-list">{vault_block}</div>
    </section>
    <section class="section">
      <p class="section-title">权限</p>
      {''.join(scope_rows)}
    </section>
    <div class="actions">
      <button class="primary" type="submit" name="decision" value="allow">允许访问</button>
      <button class="secondary" type="submit" name="decision" value="deny" formnovalidate>拒绝</button>
    </div>
  </form>
  {_note("你随时可以在 AA 的 MCP 管理里收窄或撤销这次授权。")}
</section>
"""
    return _page(f"授权 · {client.name}", body)


def render_error_page(title: str, message: str) -> HTMLResponse:
    body = f"""
{_top("Wiki Anywhere · Access")}
<section class="hero">
  <p class="eyebrow">无法继续</p>
  <h1>{html.escape(title)}</h1>
  <p class="lede">{html.escape(message)}</p>
  {_note("请回到客户端重新发起授权。")}
</section>
"""
    return _page(title, body)


def parse_form_body(body: bytes) -> dict[str, list[str]]:
    return parse_qs(body.decode("utf-8", errors="replace"), keep_blank_values=True)

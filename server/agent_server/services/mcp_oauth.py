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
import re
import secrets
import socket
from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any, Protocol
from urllib.parse import parse_qs, urlencode, urlparse

import httpx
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


class RequestLike(Protocol):
    """The request surface this service reads (FastAPI Request satisfies it)."""

    headers: Mapping[str, str]
    cookies: Mapping[str, str]
    url: Any


class ResponseLike(Protocol):
    """The response surface this service mutates."""

    def set_cookie(self, key: str, value: str, **kwargs: Any) -> None: ...

    def delete_cookie(self, key: str, **kwargs: Any) -> None: ...


@dataclass(frozen=True, slots=True)
class HtmlPage:
    """A rendered page; the API layer wraps it in the framework response."""

    content: str
    headers: Mapping[str, str]
    status_code: int = 200


@dataclass(frozen=True, slots=True)
class RedirectTarget:
    """A redirect the API layer turns into the framework response."""

    url: str
    status_code: int = 303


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


def public_origin(request: RequestLike) -> str:
    forwarded_proto = request.headers.get("x-forwarded-proto")
    forwarded_host = request.headers.get("x-forwarded-host")
    scheme = forwarded_proto or request.url.scheme
    host = forwarded_host or request.url.netloc
    return f"{scheme}://{host}"


def prm_path(resource_path: str) -> str:
    return f"/.well-known/oauth-protected-resource{resource_path}"


def prm_url(request: RequestLike, resource_path: str) -> str:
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


def read_session_user(request: RequestLike) -> str | None:
    value = request.cookies.get(MCP_SESSION_COOKIE)
    if not value:
        return None
    payload = verify_signed_token(MCP_SESSION_KIND, value)
    if payload is None:
        return None
    subject = payload.get("sub")
    return subject if isinstance(subject, str) and subject else None


def set_session_cookie(
    response: ResponseLike, request: RequestLike, user_id: str
) -> None:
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


def clear_session_cookie(response: ResponseLike) -> None:
    response.delete_cookie(MCP_SESSION_COOKIE, path="/api/v2/oauth")


def redirect_with_error(
    request: AuthorizeRequest, error: str, description: str
) -> RedirectTarget:
    params: dict[str, str] = {"error": error, "error_description": description}
    if request.state is not None:
        params["state"] = request.state
    separator = "&" if "?" in request.redirect_uri else "?"
    return RedirectTarget(
        url=f"{request.redirect_uri}{separator}{urlencode(params)}"
    )


# ------------------------------------------------------------------------ HTML

_PAGE_STYLE = """
  :root {
    color-scheme: light;
    --gray-000: #fff;
    --gray-050: #faf9f5;
    --gray-150: #f0eee6;
    --gray-200: #e8e6dc;
    --gray-250: #dedcd1;
    --gray-350: #c2c0b6;
    --gray-450: #73726c;
    --gray-550: #73726c;
    --gray-650: #4d4c48;
    --gray-950: #141413;
    --clay-dark: #c46849;
    --peach: #ebc9b7;
    --sans: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", system-ui, sans-serif;
    --serif: "New York", "Iowan Old Style", ui-serif, Georgia, "PingFang SC", "Hiragino Sans GB", sans-serif;
    --mono: ui-monospace, "SF Mono", Menlo, monospace;
    --ease: .2s ease-in-out;
  }
  *, *::before, *::after { box-sizing: border-box; }
  html { -webkit-text-size-adjust: 100%; text-size-adjust: 100%; }
  body {
    margin: 0;
    background: var(--gray-050);
    color: var(--gray-950);
    font-family: var(--sans);
    font-size: 17px;
    line-height: 1.6;
    -webkit-font-smoothing: antialiased;
    overflow-x: hidden;
  }
  .page {
    width: 100%;
    max-width: calc(390px + 48px);
    margin: 0 auto;
    padding: calc(28px + env(safe-area-inset-top)) 24px calc(64px + env(safe-area-inset-bottom));
  }

  /* Illustration motion */
  .ill { display: block; max-width: 100%; }
  .ill-book-a, .ill-book-b, .ill-lock, .ill-mascot, .ill-eye, .ill-spark {
    transform-box: fill-box;
    transform-origin: center;
  }
  .ill-book-a, .ill-book-b { transform-origin: center bottom; }
  .ill-book-a { animation: ill-lift 3.6s ease-in-out infinite; }
  .ill-book-b { animation: ill-lift 3.6s ease-in-out infinite; animation-delay: .6s; }
  .ill-lock { animation: ill-shake 4s ease-in-out infinite; }
  .ill-mascot { animation: ill-bob 3.2s ease-in-out infinite; }
  .ill-eye { animation: ill-blink 4.5s ease-in-out infinite; }
  .ill-trail { animation: ill-flow 1.4s linear infinite; }
  .ill-spark { animation: ill-twinkle 2.4s ease-in-out infinite; }
  .ill-dot-static { display: none; }
  .ill-key, .ill-fallen, .ill-q { transform-box: fill-box; }
  .ill-key { transform-origin: right center; animation: ill-swing 3s ease-in-out infinite; }
  .ill-fallen { transform-origin: center bottom; animation: ill-rock 3.4s ease-in-out infinite; }
  .ill-q { transform-origin: center; animation: ill-float 2.8s ease-in-out infinite; }
  @keyframes ill-swing { 0%, 100% { transform: rotate(-6deg); } 50% { transform: rotate(6deg); } }
  @keyframes ill-rock { 0%, 50%, 100% { transform: rotate(0); } 25% { transform: rotate(-3deg); } 75% { transform: rotate(2deg); } }
  @keyframes ill-float { 0%, 100% { transform: translateY(0); } 50% { transform: translateY(-4px); } }
  @keyframes ill-lift { 0%, 100% { transform: translateY(0); } 50% { transform: translateY(-6px); } }
  @keyframes ill-shake { 0%, 80%, 92%, 100% { transform: rotate(0); } 83% { transform: rotate(-8deg); } 86% { transform: rotate(8deg); } 89% { transform: rotate(-5deg); } }
  @keyframes ill-bob { 0%, 100% { transform: translateY(0); } 50% { transform: translateY(-3px); } }
  @keyframes ill-blink { 0%, 91%, 97%, 100% { transform: scaleY(1); } 92%, 96% { transform: scaleY(.1); } }
  /* path starts at the mascot; a decreasing offset moves dashes toward the books */
  @keyframes ill-flow { from { stroke-dashoffset: 0; } to { stroke-dashoffset: -23; } }
  @keyframes ill-twinkle { 0%, 100% { opacity: 1; transform: scale(1); } 50% { opacity: .35; transform: scale(.85); } }

  /* Consent screen */
  .top {
    display: flex;
    align-items: center;
    justify-content: space-between;
    flex-wrap: wrap;
    gap: 4px 16px;
    min-height: 24px;
  }
  .brand { font-size: 15px; font-weight: 500; line-height: 1; color: var(--gray-950); }
  .caption { font-size: 12.5px; line-height: 18px; letter-spacing: .15px; color: var(--gray-450); }
  .banner { margin-top: 40px; }
  .banner .ill { width: 100%; height: auto; aspect-ratio: 400 / 168; }
  .app-caption { margin: 40px 0 0; font-size: 13px; line-height: 18px; color: #73726c; }
  .title {
    margin: 12px 0 0;
    font-family: var(--serif);
    font-weight: 500;
    font-size: clamp(1.75rem, 1.6rem + .6vw, 2rem);
    line-height: 1.2;
    letter-spacing: -0.01em;
    text-wrap: balance;
    color: var(--gray-950);
  }
  .lede { margin: 16px 0 0; color: var(--gray-650); text-wrap: balance; }
  .center { text-align: center; }
  .center .title { margin-left: auto; margin-right: auto; max-width: 14em; }
  .center .lede { margin-left: auto; margin-right: auto; max-width: 26ch; }

  form { margin: 0; }
  fieldset { margin: 48px 0 0; padding: 0; border: 0; min-width: 0; }
  legend { padding: 0; margin-bottom: 12px; font-size: 13px; font-weight: 500; line-height: 18px; color: var(--gray-550); }
  .rows { border-top: 1px solid var(--gray-200); }
  .row {
    display: flex;
    align-items: flex-start;
    gap: 14px;
    min-height: 56px;
    padding: 16px 0;
    border-bottom: 1px solid var(--gray-200);
    cursor: pointer;
    -webkit-tap-highlight-color: transparent;
  }
  .row.is-locked { cursor: default; }
  .row__text { flex: 1; min-width: 0; }
  .row__name { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; font-size: 16px; font-weight: 500; line-height: 24px; color: var(--gray-950); }
  .row__path { display: block; margin-top: 2px; font-family: var(--mono); font-size: 12.5px; line-height: 18px; color: var(--gray-450); overflow-wrap: anywhere; word-break: break-all; }
  .row__note { display: block; margin-top: 2px; font-size: 14px; line-height: 1.5; color: var(--gray-550); }
  .row__end { flex: none; line-height: 24px; }
  .tag { display: inline-block; padding: 1px 6px; border-radius: 4px; background: var(--peach); color: #6b3a26; font-size: 12px; font-weight: 500; line-height: 18px; }

  input[type="checkbox"] {
    -webkit-appearance: none;
    appearance: none;
    flex: none;
    width: 18px;
    height: 18px;
    margin: 3px 0 0;
    border: 0;
    border-radius: 4px;
    background: var(--gray-000) center / 12px 12px no-repeat;
    box-shadow: inset 0 0 0 1px var(--gray-350);
    cursor: pointer;
    transition: background-color var(--ease), box-shadow var(--ease);
  }
  input[type="checkbox"] { position: relative; }
  input[type="checkbox"]:checked {
    background-color: var(--gray-950);
    box-shadow: none;
  }
  /* checkmark drawn in CSS: the page CSP (default-src 'none') blocks data: image URLs */
  input[type="checkbox"]:checked::after {
    content: "";
    position: absolute;
    left: 6px;
    top: 2.5px;
    width: 4.5px;
    height: 9px;
    border: solid var(--gray-000);
    border-width: 0 1.75px 1.75px 0;
    border-radius: 0 0 1px 0;
    transform: rotate(45deg);
  }
  input[type="checkbox"]:disabled { cursor: default; }
  input[type="checkbox"]:disabled:checked { background-color: var(--gray-350); }
  input[type="checkbox"]:focus-visible { outline: 2px solid var(--clay-dark); outline-offset: 4px; }

  .actions { margin-top: 48px; display: flex; flex-direction: column; gap: 12px; }
  button {
    -webkit-appearance: none;
    appearance: none;
    width: 100%;
    height: 44px;
    padding: 0 16px;
    border: 0;
    border-radius: 8px;
    font: 500 16px/1 var(--sans);
    cursor: pointer;
    -webkit-tap-highlight-color: transparent;
    transition: box-shadow var(--ease), background-color var(--ease), transform var(--ease);
  }
  button.primary { background: var(--gray-950); color: var(--gray-050); }
  button.primary:hover, button.primary:active { box-shadow: 0 0 0 2px var(--gray-950); }
  button.secondary { background: var(--gray-150); color: #3d3d3a; box-shadow: 0 0 0 1px var(--gray-250); }
  button.secondary:hover, button.secondary:active { box-shadow: 0 0 0 2px var(--gray-250); }
  button:focus-visible { outline: 2px solid var(--clay-dark); outline-offset: 4px; }
  .foot { margin: 32px auto 0; max-width: 26em; text-align: center; }

  /* login and error pages have no app caption above the title */
  .no-caption .title { margin-top: 40px; }
  .empty { margin: 0; padding: 16px 0; border-bottom: 1px solid var(--gray-200); font-size: 14px; line-height: 1.5; color: var(--gray-550); }

  /* Login form */
  .form-error { margin: 48px 0 0; font-size: 14px; line-height: 1.5; color: #bf4d43; }
  .fields { margin-top: 48px; display: flex; flex-direction: column; gap: 20px; }
  .form-error + .fields { margin-top: 20px; }
  .field { display: flex; flex-direction: column; gap: 8px; min-width: 0; }
  .field label { font-size: 14px; font-weight: 500; line-height: 20px; color: var(--gray-950); }
  .field input {
    -webkit-appearance: none;
    appearance: none;
    width: 100%;
    min-width: 0;
    height: 48px;
    margin: 0;
    padding: 0 14px;
    border: 1px solid var(--gray-250);
    border-radius: 8px;
    background: #ffffff;
    color: var(--gray-950);
    font: 400 16px/1.25 var(--sans);
  }
  .field input:focus { outline: 2px solid var(--clay-dark); outline-offset: 2px; }

  @media (prefers-reduced-motion: reduce) {
    *, *::before, *::after { transition: none !important; animation: none !important; }
    .ill-key, .ill-fallen, .ill-q { animation: none !important; }
    .ill-dot { display: none; }
    .ill-dot-static { display: inline; }
  }
"""


_ILL_CONSENT = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 168" class="ill" role="img" aria-label="小助手在书架前，等你选择共享哪几本库">
<rect width="400" height="168" rx="24" fill="#DEDCD1"/><path d="M326.3305178858072,70.83191242034627 Q338.40879629629626,92 322.43158711866226,111.7722085956763 Q306.4543779410282,131.5444171913526 265.0406848903223,145.19737265983485 Q223.6269918396164,158.85032812831713 176.34626019449956,150.15773053460924 Q129.06552854938275,141.46513294090138 93.92978909036903,127.38619460877445 Q58.79404963135531,113.3072562766475 53.092891238449695,91.11464449883539 Q47.391732845544084,68.92203272102327 82.36185793511768,51.39285586303421 Q117.33198302469128,33.86367900504514 169.813361544336,31.11853149688469 Q222.29474006398073,28.373383988724235 268.2734897696494,39.018604414708385 Q314.2522394753181,49.663824840692534 326.3305178858072,70.83191242034627Z" fill="#FAF9F5"/><g transform="rotate(12 190 118)"><g class="ill-book-c"><path d="M159,48 C167.67,47.92 176.33,47.90 185.00,48.00 Q190,48 190,53 C190.05,73.00 190.48,93.00 190.00,113.00 Q190,118 185,118 C176.33,117.70 167.67,118.10 159.00,118.00 Q154,118 154,113 C153.99,93.00 154.11,73.00 154.00,53.00 Q154,48 159,48Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M161,62 C168.33,61.88 175.67,62.07 183.00,62.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M161,104 C168.33,103.92 175.67,104.09 183.00,104.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><g class="ill-lock"><path d="M165.1 81.7v-5.75a6.8999999999999995 6.8999999999999995 0 0 1 13.799999999999999 0v5.75" fill="none" stroke="#151513" stroke-width="4.0249999999999995" stroke-linecap="round"/><rect data-nohand="1" x="161.65" y="80.55" width="20.7" height="16.099999999999998" rx="3.4499999999999997" fill="#151513"/><circle cx="172" cy="88.025" r="2.3" fill="#FAF9F5"/></g></g></g><g class="ill-book ill-book-a"><path d="M85,38 C93.00,38.23 101.00,38.18 109.00,38.00 Q114,38 114,43 C113.54,66.33 114.53,89.67 114.00,113.00 Q114,118 109,118 C101.00,118.37 93.00,118.47 85.00,118.00 Q80,118 80,113 C80.37,89.67 80.30,66.33 80.00,43.00 Q80,38 85,38Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M87,52 C93.67,51.95 100.33,51.94 107.00,52.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M87,104 C93.67,104.02 100.33,103.99 107.00,104.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M91,64 C95.00,63.86 99.00,63.91 103.00,64.00 Q106,64 106,67 C105.85,72.47 105.88,77.93 106.00,83.40 Q106,86.4 103,86.4 C99.00,86.32 95.00,86.47 91.00,86.40 Q88,86.4 88,83.4 C87.94,77.93 87.92,72.47 88.00,67.00 Q88,64 91,64Z" fill="#151513"/></g><g class="ill-book ill-book-b"><path d="M123,26 C129.67,26.51 136.33,25.64 143.00,26.00 Q148,26 148,31 C147.85,58.33 148.36,85.67 148.00,113.00 Q148,118 143,118 C136.33,117.43 129.67,118.33 123.00,118.00 Q118,118 118,113 C118.34,85.67 117.94,58.33 118.00,31.00 Q118,26 123,26Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M125 40h16" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M125 104h16" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M129,52 C131.67,52.12 134.33,51.99 137.00,52.00 Q140,52 140,55 C140.06,61.59 140.02,68.17 140.00,74.76 Q140,77.76 137,77.76 C134.33,77.88 131.67,77.64 129.00,77.76 Q126,77.76 126,74.76 C125.95,68.17 126.00,61.59 126.00,55.00 Q126,52 129,52Z" fill="#151513"/></g><path d="M206,101 C224.67,100.61 243.33,101.25 262.00,101.00 Q266,101 266,105 C265.95,108.00 265.65,111.00 266.00,114.00 Q266,118 262,118 C243.33,117.87 224.67,117.72 206.00,118.00 Q202,118 202,114 C202.41,111.00 201.59,108.00 202.00,105.00 Q202,101 206,101Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M214,86 C228.67,86.26 243.33,86.22 258.00,86.00 Q262,86 262,90 C261.97,92.33 261.80,94.67 262.00,97.00 Q262,101 258,101 C243.33,101.20 228.67,100.98 214.00,101.00 Q210,101 210,97 C210.28,94.67 210.30,92.33 210.00,90.00 Q210,86 214,86Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M62,120 C133.33,119.71 204.67,119.54 276.00,120.00" stroke="#151513" stroke-width="6" stroke-linecap="round"/><path d="M90 123l8 12M254 123l-8 12" stroke="#151513" stroke-width="5" stroke-linecap="round"/><path class="ill-trail" d="M296 96 C 262 22, 160 6, 114 30" fill="none" stroke="#151513" stroke-width="3.5" stroke-linecap="round" stroke-dasharray="1.5 10"/><circle class="ill-dot-static" cx="114" cy="30" r="6.5" fill="#D9734F"/><circle class="ill-dot" r="6.5" fill="#D9734F"><animateMotion dur="3.2s" repeatCount="indefinite" keyPoints="0;1;1" keyTimes="0;0.65;1" calcMode="spline" keySplines="0.45 0 0.2 1;0 0 1 1" path="M296 96 C 262 22, 160 6, 114 30"/></circle><g class="ill-spark"><line x1="356.0" y1="38.0" x2="356.0" y2="30.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="358.8" y1="39.2" x2="364.5" y2="33.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="360.0" y1="42.0" x2="368.0" y2="42.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="358.8" y1="44.8" x2="364.5" y2="50.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="356.0" y1="46.0" x2="356.0" y2="54.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="353.2" y1="44.8" x2="347.5" y2="50.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="352.0" y1="42.0" x2="344.0" y2="42.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="353.2" y1="39.2" x2="347.5" y2="33.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/></g><g class="ill-mascot"><g><g transform="rotate(-14 318 110)"><path d="M338.26499444855585,91.7 Q343.98076211353316,95 343.98076211353316,101.6 L343.98076211353316,118.4 Q343.98076211353316,125 338.26499444855585,128.3 L323.7157676649773,136.7 Q318,140 312.2842323350227,136.7 L297.73500555144415,128.3 Q292.01923788646684,125 292.01923788646684,118.4 L292.01923788646684,101.6 Q292.01923788646684,95 297.73500555144415,91.7 L312.2842323350227,83.3 Q318,80 323.7157676649773,83.3 Z" fill="#151513"/>
<g class="ill-eye"><ellipse cx="321.6" cy="97.4" rx="2.418" ry="5.265000000000001" fill="#fff" transform="rotate(-18 321.6 97.4)"/></g>
<g class="ill-eye"><ellipse cx="331.8" cy="99.2" rx="2.418" ry="5.265000000000001" fill="#fff" transform="rotate(-18 331.8 99.2)"/></g></g></g></g></svg>"""

_ILL_LOGIN = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 168" class="ill" role="img" aria-label="小助手拿着钥匙，等你登录后打开书架">
<rect width="400" height="168" rx="24" fill="#DEDCD1"/><path d="M325.2204937043557,71.3206320401621 Q338.9189043209876,92 319.81961931841033,110.74576936558442 Q300.72033431583304,129.49153873116884 260.13980209741123,139.24950460786278 Q219.55926987898943,149.0074704845567 168.7230666524577,149.36686511638248 Q117.88686342592595,149.72625974820824 82.45392757302226,132.43090044357078 Q47.02099172011856,115.13554113893332 60.0071002373327,94.01666430259915 Q72.99320875454684,72.89778746626499 101.98645777233511,58.4236241091257 Q130.97970679012337,43.949460751986415 176.1199702577046,37.41304412841819 Q221.26023372528581,30.876627504849978 266.3911584065048,40.758945792587085 Q311.5220830877238,50.64126408032419 325.2204937043557,71.3206320401621Z" fill="#FAF9F5"/><g transform="rotate(12 176 118)"><g class="ill-book-c"><path d="M145,48 C153.67,47.92 162.33,47.90 171.00,48.00 Q176,48 176,53 C176.05,73.00 176.48,93.00 176.00,113.00 Q176,118 171,118 C162.33,117.70 153.67,118.10 145.00,118.00 Q140,118 140,113 C139.99,93.00 140.11,73.00 140.00,53.00 Q140,48 145,48Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M147,62 C154.33,61.88 161.67,62.07 169.00,62.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M147,104 C154.33,103.92 161.67,104.09 169.00,104.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><g class="ill-lock"><path d="M151.1 81.7v-5.75a6.8999999999999995 6.8999999999999995 0 0 1 13.799999999999999 0v5.75" fill="none" stroke="#151513" stroke-width="4.0249999999999995" stroke-linecap="round"/><rect data-nohand="1" x="147.65" y="80.55" width="20.7" height="16.099999999999998" rx="3.4499999999999997" fill="#151513"/><circle cx="158" cy="88.025" r="2.3" fill="#FAF9F5"/></g></g></g><g class="ill-book ill-book-a"><path d="M71,38 C79.00,38.23 87.00,38.18 95.00,38.00 Q100,38 100,43 C99.54,66.33 100.53,89.67 100.00,113.00 Q100,118 95,118 C87.00,118.37 79.00,118.47 71.00,118.00 Q66,118 66,113 C66.37,89.67 66.30,66.33 66.00,43.00 Q66,38 71,38Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M73,52 C79.67,51.95 86.33,51.94 93.00,52.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M73,104 C79.67,104.02 86.33,103.99 93.00,104.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M77,64 C81.00,63.86 85.00,63.91 89.00,64.00 Q92,64 92,67 C91.85,72.47 91.88,77.93 92.00,83.40 Q92,86.4 89,86.4 C85.00,86.32 81.00,86.47 77.00,86.40 Q74,86.4 74,83.4 C73.94,77.93 73.92,72.47 74.00,67.00 Q74,64 77,64Z" fill="#151513"/></g><g class="ill-book ill-book-b"><path d="M109,26 C115.67,26.51 122.33,25.64 129.00,26.00 Q134,26 134,31 C133.85,58.33 134.36,85.67 134.00,113.00 Q134,118 129,118 C122.33,117.43 115.67,118.33 109.00,118.00 Q104,118 104,113 C104.34,85.67 103.94,58.33 104.00,31.00 Q104,26 109,26Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M111 40h16" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M111 104h16" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M115,52 C117.67,52.12 120.33,51.99 123.00,52.00 Q126,52 126,55 C126.06,61.59 126.02,68.17 126.00,74.76 Q126,77.76 123,77.76 C120.33,77.88 117.67,77.64 115.00,77.76 Q112,77.76 112,74.76 C111.95,68.17 112.00,61.59 112.00,55.00 Q112,52 115,52Z" fill="#151513"/></g><path d="M192,101 C210.67,100.61 229.33,101.25 248.00,101.00 Q252,101 252,105 C251.95,108.00 251.65,111.00 252.00,114.00 Q252,118 248,118 C229.33,117.87 210.67,117.72 192.00,118.00 Q188,118 188,114 C188.41,111.00 187.59,108.00 188.00,105.00 Q188,101 192,101Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M200,86 C214.67,86.26 229.33,86.22 244.00,86.00 Q248,86 248,90 C247.97,92.33 247.80,94.67 248.00,97.00 Q248,101 244,101 C229.33,101.20 214.67,100.98 200.00,101.00 Q196,101 196,97 C196.28,94.67 196.30,92.33 196.00,90.00 Q196,86 200,86Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M48,120 C119.33,119.71 190.67,119.54 262.00,120.00" stroke="#151513" stroke-width="6" stroke-linecap="round"/><path d="M76 123l8 12M240 123l-8 12" stroke="#151513" stroke-width="5" stroke-linecap="round"/><g class="ill-spark"><line x1="356.0" y1="36.0" x2="356.0" y2="28.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="358.8" y1="37.2" x2="364.5" y2="31.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="360.0" y1="40.0" x2="368.0" y2="40.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="358.8" y1="42.8" x2="364.5" y2="48.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="356.0" y1="44.0" x2="356.0" y2="52.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="353.2" y1="42.8" x2="347.5" y2="48.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="352.0" y1="40.0" x2="344.0" y2="40.0" stroke="#151513" stroke-width="4" stroke-linecap="round"/><line x1="353.2" y1="37.2" x2="347.5" y2="31.5" stroke="#151513" stroke-width="4" stroke-linecap="round"/></g><g class="ill-mascot"><g><g transform="rotate(-14 318 112)"><path d="M338.26499444855585,93.7 Q343.98076211353316,97 343.98076211353316,103.6 L343.98076211353316,120.4 Q343.98076211353316,127 338.26499444855585,130.3 L323.7157676649773,138.7 Q318,142 312.2842323350227,138.7 L297.73500555144415,130.3 Q292.01923788646684,127 292.01923788646684,120.4 L292.01923788646684,103.6 Q292.01923788646684,97 297.73500555144415,93.7 L312.2842323350227,85.3 Q318,82 323.7157676649773,85.3 Z" fill="#151513"/>
<g class="ill-eye"><ellipse cx="321.6" cy="99.4" rx="2.418" ry="5.265000000000001" fill="#fff" transform="rotate(-18 321.6 99.4)"/></g>
<g class="ill-eye"><ellipse cx="331.8" cy="101.2" rx="2.418" ry="5.265000000000001" fill="#fff" transform="rotate(-18 331.8 101.2)"/></g></g></g></g><g class="ill-key"><circle cx="314.7" cy="62" r="10.5" fill="#FAF9F5" stroke="#151513" stroke-width="5.25"/><circle cx="314.7" cy="62" r="3.7800000000000002" fill="#D9734F"/><path d="M304.2 62H274.8M283.2 62v7.3500000000000005M275.85 62v5.25" fill="none" stroke="#151513" stroke-width="5.25" stroke-linecap="round"/></g></svg>"""

_ILL_ERROR = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 168" class="ill" role="img" aria-label="一本书掉下了书架，小助手在看">
<rect width="400" height="168" rx="24" fill="#DEDCD1"/><path d="M327.00044534145275,76.9137565523002 Q343.93912037037035,96 331.2354170293697,116.5550495626691 Q318.5317136883691,137.1100991253382 272.708159686061,148.06555248731985 Q226.88460568375285,159.02100584930147 179.70706943138262,151.66204007714782 Q132.5295331790124,144.3030743049942 95.50713278129616,130.79638847452628 Q58.48473238357994,117.28970264405834 62.330589992131166,96.57857478049206 Q66.1764476006824,75.86744691692579 97.72580096083499,60.617258069935936 Q129.27515432098758,45.367069222946085 176.2331876844418,43.501918215381565 Q223.191221047896,41.636767207817044 266.62649568021556,49.73214015620872 Q310.0617703125351,57.8275131046004 327.00044534145275,76.9137565523002Z" fill="#FAF9F5"/><g class="ill-book"><path d="M75,28 C83.00,28.23 91.00,28.18 99.00,28.00 Q104,28 104,33 C103.54,56.33 104.53,79.67 104.00,103.00 Q104,108 99,108 C91.00,108.37 83.00,108.47 75.00,108.00 Q70,108 70,103 C70.37,79.67 70.30,56.33 70.00,33.00 Q70,28 75,28Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M77,42 C83.67,41.95 90.33,41.94 97.00,42.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M77,94 C83.67,94.02 90.33,93.99 97.00,94.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M81,54 C85.00,53.86 89.00,53.91 93.00,54.00 Q96,54 96,57 C95.85,62.47 95.88,67.93 96.00,73.40 Q96,76.4 93,76.4 C89.00,76.32 85.00,76.47 81.00,76.40 Q78,76.4 78,73.4 C77.94,67.93 77.92,62.47 78.00,57.00 Q78,54 81,54Z" fill="#151513"/></g><g class="ill-book"><path d="M113,16 C119.67,16.51 126.33,15.64 133.00,16.00 Q138,16 138,21 C137.85,48.33 138.36,75.67 138.00,103.00 Q138,108 133,108 C126.33,107.43 119.67,108.33 113.00,108.00 Q108,108 108,103 C108.34,75.67 107.94,48.33 108.00,21.00 Q108,16 113,16Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M115 30h16" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M115 94h16" stroke="#151513" stroke-width="4" stroke-linecap="round"/><path d="M119,42 C121.67,42.12 124.33,41.99 127.00,42.00 Q130,42 130,45 C130.06,51.59 130.02,58.17 130.00,64.76 Q130,67.76 127,67.76 C124.33,67.88 121.67,67.64 119.00,67.76 Q116,67.76 116,64.76 C115.95,58.17 116.00,51.59 116.00,45.00 Q116,42 119,42Z" fill="#151513"/></g><path d="M156,91 C174.67,90.61 193.33,91.25 212.00,91.00 Q216,91 216,95 C215.95,98.00 215.65,101.00 216.00,104.00 Q216,108 212,108 C193.33,107.87 174.67,107.72 156.00,108.00 Q152,108 152,104 C152.41,101.00 151.59,98.00 152.00,95.00 Q152,91 156,91Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M52,110 C112.00,109.71 172.00,109.54 232.00,110.00" stroke="#151513" stroke-width="6" stroke-linecap="round"/><path d="M80 113l8 12M210 113l-8 12" stroke="#151513" stroke-width="5" stroke-linecap="round"/><g class="ill-fallen"><path d="M241,120 C261.00,120.09 281.00,120.01 301.00,120.00 Q306,120 306,125 C306.09,129.00 306.37,133.00 306.00,137.00 Q306,142 301,142 C281.00,142.38 261.00,142.22 241.00,142.00 Q236,142 236,137 C236.42,133.00 235.84,129.00 236.00,125.00 Q236,120 241,120Z" fill="#FAF9F5" stroke="#151513" stroke-width="5" stroke-linejoin="round"/><path d="M248,131 C255.33,130.95 262.67,131.04 270.00,131.00" stroke="#151513" stroke-width="4" stroke-linecap="round"/></g><g class="ill-q"><path d="M322,14 C327.33,14.14 332.67,14.12 338.00,14.00 Q350,14 350,26 C350.02,29.33 350.05,32.67 350.00,36.00 Q350,48 338,48 C332.67,47.86 327.33,48.04 322.00,48.00 Q310,48 310,36 C309.83,32.67 310.12,29.33 310.00,26.00 Q310,14 322,14Z" fill="#FAF9F5" stroke="#151513" stroke-width="5"/><path d="M320 46l-4 9 13-7" fill="#FAF9F5" stroke="#151513" stroke-width="4" stroke-linejoin="round"/><text x="330" y="40" text-anchor="middle" font-family="Georgia,serif" font-size="24" font-weight="700" fill="#D9734F">?</text></g><g class="ill-mascot"><g><g transform="rotate(-6 338 92)"><path d="M355.56299518874846,76.14 Q360.5166604983954,79 360.5166604983954,84.72 L360.5166604983954,99.28 Q360.5166604983954,105 355.56299518874846,107.86 L342.953665309647,115.14 Q338,118 333.046334690353,115.14 L320.43700481125154,107.86 Q315.4833395016046,105 315.4833395016046,99.28 L315.4833395016046,84.72 Q315.4833395016046,79 320.43700481125154,76.14 L333.046334690353,68.86 Q338,66 342.953665309647,68.86 Z" fill="#151513"/>
<g class="ill-eye"><ellipse cx="341.12" cy="81.08" rx="2.0956" ry="4.563" fill="#fff" transform="rotate(-18 341.12 81.08)"/></g>
<g class="ill-eye"><ellipse cx="349.96" cy="82.64" rx="2.0956" ry="4.563" fill="#fff" transform="rotate(-18 349.96 82.64)"/></g></g></g></g></svg>"""


_SUBMIT_GUARD = """
(function () {
  document.addEventListener('submit', function (event) {
    var form = event.target;
    if (!form || form.tagName !== 'FORM') return;
    if (form.dataset.busy === '1') { event.preventDefault(); return; }
    form.dataset.busy = '1';
    var submitter = event.submitter;
    var original = submitter ? submitter.textContent : '';
    if (submitter && submitter.classList.contains('primary')) {
      submitter.textContent = form.dataset.busyLabel || '正在处理…';
      submitter.style.opacity = '.7';
    }
    setTimeout(function () {
      form.dataset.busy = '0';
      if (submitter && document.contains(submitter)) {
        submitter.textContent = original;
        submitter.style.opacity = '';
      }
    }, 4000);
  }, true);
})();
"""


def _page(
    title: str, body: str, *, form_actions: tuple[str, ...] = ()
) -> HtmlPage:
    nonce = secrets.token_urlsafe(16)
    document = f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light">
<title>{html.escape(title)}</title><style>{_PAGE_STYLE}</style></head>
<body><main class="page">{body}</main>
<script nonce="{nonce}">{_SUBMIT_GUARD}</script></body></html>"""
    return HtmlPage(
        content=document,
        headers={
            "Content-Security-Policy": (
                "default-src 'none'; style-src 'unsafe-inline'; "
                f"script-src 'nonce-{nonce}'; form-action 'self'"
                + (" " + " ".join(form_actions) if form_actions else "")
            ),
            "X-Frame-Options": "DENY",
            "Referrer-Policy": "no-referrer",
            "Cache-Control": "no-store",
        },
    )


def _redirect_origin(tx: str) -> tuple[str, ...]:
    """The client's callback origin, allowed by CSP form-action.

    A form submission that ends in a 303 to another origin is blocked by
    `form-action 'self'` in Chromium; the OAuth callback must be allowed
    explicitly. Only a plain http(s) origin is emitted so a malformed
    redirect URI cannot inject CSP syntax.
    """
    parsed = read_tx_token(tx)
    if parsed is None:
        return ()
    target = urlparse(parsed.redirect_uri)
    if target.scheme not in ("http", "https") or not target.netloc:
        return ()
    if not re.fullmatch(r"[A-Za-z0-9.-]+(:[0-9]+)?", target.netloc):
        return ()
    return (f"{target.scheme}://{target.netloc}",)


def _top(crumb: str) -> str:
    return f"""
<header class="top">
  <span class="brand">Agents Anywhere</span>
  <span class="caption">{html.escape(crumb)}</span>
</header>
"""


def _note(text: str) -> str:
    return f'<p class="foot caption">{html.escape(text)}</p>'


_SOURCE_CAPTIONS = {
    "dcr": "第三方应用 · 未经 Agents Anywhere 审核",
    "cimd": "第三方应用 · 已验证发布方",
    "admin": "由管理员添加",
    "first_party": "Agents Anywhere 官方应用",
}


def _source_caption(source: object) -> str:
    # accepts a plain string or a str-valued Enum; anything unknown falls back to dcr
    key = getattr(source, "value", source)
    return _SOURCE_CAPTIONS.get(str(key), _SOURCE_CAPTIONS["dcr"])


def _banner(svg: str) -> str:
    return f'<div class="banner">{svg}</div>'


def render_login_page(
    *,
    tx: str,
    client_name: str,
    error: str | None = None,
) -> HtmlPage:
    name = html.escape(client_name)
    error_html = (
        f'<p class="form-error" role="alert">{html.escape(error)}</p>' if error else ""
    )
    body = f"""
{_top("Wiki Anywhere")}
{_banner(_ILL_LOGIN)}
<div class="center no-caption">
  <h1 class="title" id="login-title">先登录 Agents Anywhere</h1>
  <p class="lede">登录后，再由你决定 {name} 能看到哪些库。</p>
</div>
<form method="post" action="/api/v2/oauth/authorize/login" data-busy-label="正在登录…" aria-labelledby="login-title">
  <input type="hidden" name="tx" value="{html.escape(tx)}">
  {error_html}
  <div class="fields">
    <div class="field">
      <label for="email">邮箱</label>
      <input id="email" type="email" name="email" autocomplete="username" required>
    </div>
    <div class="field">
      <label for="password">密码</label>
      <input id="password" type="password" name="password" autocomplete="current-password" required>
    </div>
  </div>
  <div class="actions">
    <button class="primary" type="submit">登录</button>
  </div>
</form>
{_note("登录只用于这次授权，30 分钟后失效。")}
"""
    return _page(
        f"连接 {client_name} · Wiki Anywhere", body, form_actions=_redirect_origin(tx)
    )


def render_consent_page(
    *,
    tx: str,
    client: MCPOAuthClient,
    scopes: tuple[str, ...],
    vaults: list[WikiVault],
    sensitive_allowed: bool,
) -> HtmlPage:
    write_requested = SCOPE_WIKI_WRITE in scopes
    read_requested = SCOPE_WIKI_READ in scopes or write_requested
    persona_requested = SCOPE_PERSONA_READ in scopes
    name = html.escape(client.name)
    vault_rows: list[str] = []
    for index, vault in enumerate(vaults):
        if vault.sensitive and not persona_requested:
            continue
        checked = " checked" if not vault.sensitive else ""
        tag = ' <span class="tag">敏感</span>' if vault.sensitive else ""
        row_id = f"vault-{index}"
        vault_rows.append(
            f"""<label class="row" for="{row_id}">
  <input type="checkbox" id="{row_id}" name="vault_ids" value="{html.escape(vault.id)}"{checked}>
  <span class="row__text"><span class="row__name">{html.escape(vault.name)}{tag}</span><span class="row__path">{html.escape(vault.root)}</span></span>
</label>"""
        )
    if not vault_rows:
        vault_block = (
            '<p class="empty">还没有可授权的库。先在 AA 的 Wiki 里打开一次库，让服务端登记它。</p>'
        )
    else:
        vault_block = "\n".join(vault_rows)
    scope_rows: list[str] = []
    if read_requested:
        scope_rows.append(
            """<label class="row is-locked" for="perm-read">
  <input type="checkbox" id="perm-read" checked disabled>
  <span class="row__text"><span class="row__name">查看笔记和附件</span><span class="row__note">搜索、打开和预览所选库中的内容</span></span>
  <span class="row__end caption">始终包含</span>
</label>"""
        )
    if write_requested:
        scope_rows.append(
            """<label class="row" for="allow-write">
  <input type="checkbox" id="allow-write" name="allow_write" value="1" checked>
  <span class="row__text"><span class="row__name">编辑笔记</span><span class="row__note">新建、修改、移动和删除。删除的笔记会先进入回收站。</span></span>
</label>"""
        )
    if persona_requested:
        scope_rows.append(
            """<label class="row" for="allow-persona">
  <input type="checkbox" id="allow-persona" name="allow_persona" value="1">
  <span class="row__text"><span class="row__name">读取敏感库</span><span class="row__note">默认关闭。哪些库算敏感，由你在 Agents Anywhere 里标记。</span></span>
</label>"""
        )
    scope_block = "\n".join(scope_rows)
    body = f"""
{_top("Wiki Anywhere")}
{_banner(_ILL_CONSENT)}
<div class="center">
  <p class="app-caption">{html.escape(_source_caption(getattr(client, "source", None)))}</p>
  <h1 class="title" id="title">连接 {name} 与你的 Wiki</h1>
  <p class="lede">授权后，{name} 可以在你选定的库里查找和整理笔记。范围由你决定，随时可以收回。</p>
</div>
<form method="post" action="/api/v2/oauth/authorize/decision" data-busy-label="正在授权…" aria-labelledby="title">
  <input type="hidden" name="tx" value="{html.escape(tx)}">
  <fieldset>
    <legend>共享哪些库</legend>
    <div class="rows">
{vault_block}
    </div>
  </fieldset>
  <fieldset>
    <legend>{name} 可以</legend>
    <div class="rows">
{scope_block}
    </div>
  </fieldset>
  <div class="actions">
    <button class="primary" type="submit" name="decision" value="allow">允许连接</button>
    <button class="secondary" type="submit" name="decision" value="deny" formnovalidate>取消</button>
  </div>
</form>
{_note(f"此授权仅对 {client.name} 有效。可随时在 Agents Anywhere 的「MCP 管理」中查看或撤销。")}
"""
    return _page(
        f"连接 {client.name} · Wiki Anywhere", body, form_actions=_redirect_origin(tx)
    )


def render_error_page(title: str, message: str) -> HtmlPage:
    body = f"""
{_top("Wiki Anywhere")}
{_banner(_ILL_ERROR)}
<div class="center no-caption">
  <h1 class="title">{html.escape(title)}</h1>
  <p class="lede">{html.escape(message)}</p>
</div>
{_note("没有授予任何权限。")}
"""
    return _page(f"{title} · Wiki Anywhere", body)


def parse_form_body(body: bytes) -> dict[str, list[str]]:
    return parse_qs(body.decode("utf-8", errors="replace"), keep_blank_values=True)

"""Wiki Anywhere MCP transport: Streamable HTTP, legacy SSE and auth.

The MCP sub-apps are mounted under `/api/v2/mcp/wiki`. Authentication is done
by our own ASGI middleware against the `mcp_tokens` table so the same token
model drives both transports and both protocol eras.
"""

from __future__ import annotations

import json
import time
from typing import Any

from mcp.server.mcpserver import MCPServer
from starlette.types import ASGIApp, Receive, Scope, Send

from agent_server.core.mcp_models import (
    WIKI_DISPLAY_NAME,
)
from agent_server.core.utc import utc_now
from agent_server.services.mcp_context import (
    MCPPrincipal,
    MCPRuntime,
    reset_runtime,
    set_runtime,
)
from agent_server.services.wiki_mcp import WIKI_TOOLS

MCP_ENDPOINT_PREFIX = "/api/v2/mcp/wiki"
PRM_PATH = "/.well-known/oauth-protected-resource/api/v2/mcp/wiki"
REQUIRED_SCOPE_CHALLENGE = "wiki:read wiki:write"

_INSTRUCTIONS = """Wiki Anywhere exposes the user's markdown Wiki vaults.

Use wiki_list_vaults first to see which vaults this connection may access.
Search before reading when you do not know the exact path. Writes require the
sha256 returned by wiki_read_note (base_hash) so a note changed by the user or
another agent is never silently overwritten; a stale error means re-read and
merge. Deletes go to the vault trash and can be restored."""


def build_wiki_mcp(mcp_server: MCPServer) -> tuple[Any, Any, Any]:
    """Return (streamable app, legacy SSE app, session manager)."""
    streamable = mcp_server.streamable_http_app(
        streamable_http_path="/",
        stateless_http=False,
        host="0.0.0.0",
    )
    sse = mcp_server.sse_app(sse_path="/", message_path="/messages/", host="0.0.0.0")
    session_manager = getattr(
        getattr(mcp_server, "_lowlevel_server", None), "_session_manager", None
    )
    if session_manager is None:
        raise RuntimeError("MCP session manager was not created")
    return streamable, sse, session_manager


def create_mcp_server() -> MCPServer:
    server = MCPServer(name=WIKI_DISPLAY_NAME, instructions=_INSTRUCTIONS)
    for tool in WIKI_TOOLS:
        server.tool(structured_output=False)(tool)
    return server


class MCPPathRewrite:
    """Serve an MCP sub-app at an exact URL without a trailing slash."""

    def __init__(self, app: ASGIApp, *, path: str = "/", root_path: str = "") -> None:
        self.app = app
        self.path = path
        self.root_path = root_path

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] in ("http", "websocket"):
            scope = dict(scope)
            scope["path"] = self.path
            scope["root_path"] = self.root_path or scope.get("root_path", "")
        await self.app(scope, receive, send)


class MCPTokenAuthMiddleware:
    """Authenticate every MCP request and publish the principal for tools."""

    def __init__(self, app: ASGIApp, *, store: Any, rpc: Any) -> None:
        self.app = app
        self.store = store
        self.rpc = rpc
        self._last_touch: dict[str, float] = {}

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        headers = {
            key.decode("latin-1").lower(): value.decode("latin-1")
            for key, value in scope.get("headers", [])
        }
        authorization = headers.get("authorization", "")
        if not authorization.lower().startswith("bearer "):
            await self._unauthorized(scope, send)
            return
        access = authorization[7:].strip()
        try:
            token = await self.store.get_mcp_token_by_access(access)
        except Exception:  # noqa: BLE001 - a storage failure is an auth failure
            token = None
        if token is None or token.revoked_at is not None:
            await self._unauthorized(scope, send)
            return
        if token.expires_at < utc_now():
            await self._unauthorized(scope, send)
            return
        try:
            grant = await self.store.get_mcp_grant(token.grant_id)
        except KeyError:
            await self._unauthorized(scope, send)
            return
        if grant.revoked_at is not None:
            await self._unauthorized(scope, send)
            return
        try:
            user = await self.store.get_user(token.user_id)
        except KeyError:
            await self._unauthorized(scope, send)
            return
        if user.disabled:
            await self._unauthorized(scope, send)
            return
        principal = MCPPrincipal(
            user_id=token.user_id,
            client_id=token.client_id,
            grant_id=grant.id,
            token_id=token.id,
            scopes=token.scopes,
            vault_ids=grant.vault_ids,
        )
        runtime = MCPRuntime(
            principal=principal,
            store=self.store,
            rpc=self.rpc,
            ip=scope.get("client", (None, None))[0] if scope.get("client") else None,
        )
        token_handle = set_runtime(runtime)
        try:
            await self._touch(token.id)
            await self.app(scope, receive, send)
        finally:
            reset_runtime(token_handle)

    async def _touch(self, token_id: str) -> None:
        now = time.monotonic()
        last = self._last_touch.get(token_id, 0.0)
        if now - last < 60:
            return
        if len(self._last_touch) > 10_000:
            self._last_touch.clear()
        self._last_touch[token_id] = now
        try:
            await self.store.touch_mcp_token(token_id)
        except Exception:  # noqa: BLE001 - last-used is best effort
            pass

    async def _unauthorized(self, scope: Scope, send: Send) -> None:
        headers = {
            key.decode("latin-1").lower(): value.decode("latin-1")
            for key, value in scope.get("headers", [])
        }
        scheme = headers.get("x-forwarded-proto") or scope.get("scheme", "https")
        host = headers.get("x-forwarded-host") or headers.get("host", "")
        metadata = f"{scheme}://{host}{PRM_PATH}" if host else PRM_PATH
        body = json.dumps(
            {"error": "invalid_token", "error_description": "authentication required"}
        ).encode("utf-8")
        await send(
            {
                "type": "http.response.start",
                "status": 401,
                "headers": [
                    (b"content-type", b"application/json"),
                    (b"content-length", str(len(body)).encode("ascii")),
                    (
                        b"www-authenticate",
                        (
                            'Bearer resource_metadata="' + metadata + '", scope="'
                            + REQUIRED_SCOPE_CHALLENGE
                            + '"'
                        ).encode("utf-8"),
                    ),
                ],
            }
        )
        await send({"type": "http.response.body", "body": body})


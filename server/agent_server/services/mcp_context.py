"""Per-request MCP identity and runtime handles.

The MCP transport is a Starlette sub-app mounted under FastAPI, so tool
handlers cannot use FastAPI dependencies. The auth middleware verifies the
bearer token, then publishes one `MCPRuntime` in a context variable for the
request; handlers read it directly.
"""

from __future__ import annotations

from contextvars import ContextVar
from dataclasses import dataclass
from typing import Any


@dataclass(frozen=True, slots=True)
class MCPPrincipal:
    user_id: str
    client_id: str
    grant_id: str
    token_id: str
    scopes: tuple[str, ...]
    vault_ids: tuple[str, ...]

    def has_scope(self, scope: str) -> bool:
        return scope in self.scopes


@dataclass(frozen=True, slots=True)
class MCPRuntime:
    principal: MCPPrincipal
    store: Any
    rpc: Any
    ip: str | None = None


_current: ContextVar[MCPRuntime | None] = ContextVar("mcp_runtime", default=None)


def set_runtime(runtime: MCPRuntime):
    return _current.set(runtime)


def reset_runtime(token: Any) -> None:
    _current.reset(token)


def current_runtime() -> MCPRuntime:
    runtime = _current.get()
    if runtime is None:
        raise RuntimeError("MCP runtime is not bound to this request")
    return runtime

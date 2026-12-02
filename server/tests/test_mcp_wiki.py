from __future__ import annotations

import base64
import hashlib
import re

import pytest
from agent_server.app import create_app
from conftest import ApiV2TestClient as TestClient

REDIRECT_URI = "http://127.0.0.1:12345/callback"


def _pkce() -> tuple[str, str]:
    verifier = "v" * 64
    challenge = (
        base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest())
        .decode()
        .rstrip("=")
    )
    return verifier, challenge


def _mcp_headers(token: str, method: str, name: str = "") -> dict[str, str]:
    return {
        "Authorization": f"Bearer {token}",
        "MCP-Protocol-Version": "2026-07-28",
        "Mcp-Method": method,
        "Mcp-Name": name,
        "Accept": "application/json, text/event-stream",
        "Content-Type": "application/json",
    }


def _meta() -> dict[str, object]:
    return {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {},
        "io.modelcontextprotocol/clientInfo": {"name": "pytest", "version": "1"},
    }


def _register_client(client: TestClient, scope: str = "wiki:read wiki:write") -> str:
    response = client.post(
        "/api/v2/oauth/register",
        json={
            "redirect_uris": [REDIRECT_URI],
            "client_name": "Pytest MCP",
            "token_endpoint_auth_method": "none",
            "scope": scope,
        },
    )
    assert response.status_code == 200, response.text
    return response.json()["client_id"]


def _authorize(
    client: TestClient,
    client_id: str,
    *,
    scope: str = "wiki:read wiki:write",
    vault_ids: list[str] | None = None,
    allow_write: bool = True,
    allow_persona: bool = False,
) -> dict[str, str]:
    verifier, challenge = _pkce()
    params = {
        "response_type": "code",
        "client_id": client_id,
        "redirect_uri": REDIRECT_URI,
        "code_challenge": challenge,
        "code_challenge_method": "S256",
        "scope": scope,
        "state": "state-1",
        "resource": "http://testserver/api/v2/mcp/wiki",
    }
    response = client.get("/api/v2/oauth/authorize", params=params)
    assert response.status_code == 200
    if "先登录 Agents Anywhere" in response.text:
        tx = re.search(r'name="tx" value="([^"]+)"', response.text).group(1)
        response = client.post(
            "/api/v2/oauth/authorize/login",
            data={"tx": tx, "email": "owner@example.com", "password": "secret"},
        )
        assert response.status_code == 200
    assert "共享哪些库" in response.text
    tx = re.search(r'name="tx" value="([^"]+)"', response.text).group(1)

    form: dict[str, object] = {"tx": tx, "decision": "allow", "vault_ids": vault_ids or []}
    if allow_write:
        form["allow_write"] = "1"
    if allow_persona:
        form["allow_persona"] = "1"
    response = client.post(
        "/api/v2/oauth/authorize/decision", data=form, follow_redirects=False
    )
    assert response.status_code == 303, response.text
    location = response.headers["location"]
    code = re.search(r"code=([^&]+)", location).group(1)
    return {"code": code, "verifier": verifier}


def _exchange(client: TestClient, client_id: str, auth: dict[str, str]) -> dict[str, str]:
    response = client.post(
        "/api/v2/oauth/token",
        data={
            "grant_type": "authorization_code",
            "client_id": client_id,
            "code": auth["code"],
            "redirect_uri": REDIRECT_URI,
            "code_verifier": auth["verifier"],
        },
    )
    assert response.status_code == 200, response.text
    return response.json()


@pytest.fixture
def api(tmp_path):
    with TestClient(create_app()) as client:
        client.get("/api/v2/auth/config")
        registered = client.post(
            "/api/v2/auth/register",
            json={
                "email": "owner@example.com",
                "displayName": "Owner",
                "password": "secret",
                "setupToken": client.app.state.setup_token.peek(),
            },
        )
        assert registered.status_code == 200, registered.text
        headers = {"Authorization": f"Bearer {registered.json()['accessToken']}"}
        connector = client.post(
            "/api/v2/connectors", headers=headers, json={"name": "Device"}
        )
        assert connector.status_code == 200, connector.text
        connector_id = connector.json()["connector"]["id"]
        vault = client.post(
            "/api/v2/wiki/vaults",
            headers=headers,
            json={
                "connectorId": connector_id,
                "root": str(tmp_path / "vault"),
                "name": "SecondBrain",
            },
        )
        assert vault.status_code == 200, vault.text
        yield client, headers, vault.json()


def test_mcp_metadata_and_protected_resource(api):
    client, _headers, _vault = api
    metadata = client.get("/api/v2/.well-known/oauth-authorization-server")
    assert metadata.status_code == 200
    body = metadata.json()
    assert "wiki:read" in body["scopes_supported"]
    assert "refresh_token" in body["grant_types_supported"]
    assert body["registration_endpoint"].endswith("/api/v2/oauth/register")

    prm = client.get("http://testserver/.well-known/oauth-protected-resource/api/v2/mcp/wiki")
    assert prm.status_code == 200
    assert prm.json()["resource"].endswith("/api/v2/mcp/wiki")
    assert prm.json()["scopes_supported"] == ["wiki:read", "wiki:write", "persona:read"]


def test_mcp_requires_bearer_token(api):
    client, _headers, _vault = api
    response = client.post(
        "/api/v2/mcp/wiki",
        json={"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": _meta()}},
        headers={"Content-Type": "application/json"},
    )
    assert response.status_code == 401
    assert "resource_metadata=" in response.headers["www-authenticate"]


def test_consent_flow_issues_scoped_token_and_lists_vaults(api):
    client, _headers, vault = api
    client_id = _register_client(client)
    auth = _authorize(client, client_id, vault_ids=[vault["id"]])
    tokens = _exchange(client, client_id, auth)
    assert tokens["refresh_token"].startswith("art_")

    response = client.post(
        "/api/v2/mcp/wiki",
        headers=_mcp_headers(tokens["access_token"], "tools/list"),
        json={"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": _meta()}},
    )
    assert response.status_code == 200, response.text
    assert "wiki_search" in response.text

    response = client.post(
        "/api/v2/mcp/wiki",
        headers=_mcp_headers(
            tokens["access_token"], "tools/call", "wiki_list_vaults"
        ),
        json={
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {"name": "wiki_list_vaults", "arguments": {}, "_meta": _meta()},
        },
    )
    assert response.status_code == 200, response.text
    assert vault["id"] in response.text

    refreshed = client.post(
        "/api/v2/oauth/token",
        data={
            "grant_type": "refresh_token",
            "client_id": client_id,
            "refresh_token": tokens["refresh_token"],
        },
    )
    assert refreshed.status_code == 200, refreshed.text
    assert refreshed.json()["refresh_token"] != tokens["refresh_token"]


def test_sensitive_vault_requires_persona_scope(api):
    client, headers, vault = api
    client_id = _register_client(client, scope="wiki:read")
    auth = _authorize(
        client,
        client_id,
        scope="wiki:read",
        vault_ids=[vault["id"]],
        allow_write=False,
    )
    tokens = _exchange(client, client_id, auth)
    # The vault becomes sensitive after the grant was issued, so the tool-layer
    # gate must reject it rather than relying on the consent page.
    client.patch(
        f"/api/v2/wiki/vaults/{vault['id']}",
        headers=headers,
        json={
            "connectorId": vault["connectorId"],
            "root": vault["root"],
            "sensitive": True,
        },
    )
    response = client.post(
        "/api/v2/mcp/wiki",
        headers=_mcp_headers(tokens["access_token"], "tools/call", "wiki_list_dir"),
        json={
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "wiki_list_dir",
                "arguments": {"vault_id": vault["id"], "path": ""},
                "_meta": _meta(),
            },
        },
    )
    assert response.status_code == 200
    assert "persona_read_required" in response.text


def test_write_tool_requires_write_scope(api):
    client, _headers, vault = api
    client_id = _register_client(client, scope="wiki:read")
    auth = _authorize(
        client,
        client_id,
        scope="wiki:read",
        vault_ids=[vault["id"]],
        allow_write=False,
    )
    tokens = _exchange(client, client_id, auth)
    response = client.post(
        "/api/v2/mcp/wiki",
        headers=_mcp_headers(tokens["access_token"], "tools/call", "wiki_trash"),
        json={
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "wiki_trash",
                "arguments": {"vault_id": vault["id"], "path": "note.md"},
                "_meta": _meta(),
            },
        },
    )
    assert response.status_code == 200
    assert "wiki:write scope is required" in response.text


def test_pat_can_call_mcp_without_oauth(api):
    client, headers, vault = api
    pat = client.post(
        "/api/v2/mcp/pats",
        headers=headers,
        json={"name": "CLI", "scopes": ["wiki:read"], "vaultIds": [vault["id"]]},
    )
    assert pat.status_code == 200, pat.text
    token = pat.json()["token"]
    response = client.post(
        "/api/v2/mcp/wiki",
        headers=_mcp_headers(token, "tools/list"),
        json={"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": _meta()}},
    )
    assert response.status_code == 200
    assert "wiki_search" in response.text
    grants = client.get("/api/v2/mcp/grants", headers=headers)
    assert grants.status_code == 200
    assert any(item["clientName"].startswith("PAT") for item in grants.json())


def test_pre_registered_client_with_secret(api):
    client, headers, vault = api
    created = client.post(
        "/api/v2/mcp/clients",
        headers=headers,
        json={
            "name": "Static Client",
            "redirectUris": [REDIRECT_URI],
            "scopes": ["wiki:read"],
            "tokenEndpointAuthMethod": "client_secret_post",
        },
    )
    assert created.status_code == 200, created.text
    assert created.json()["client_secret"]
    client_id = created.json()["client_id"]
    auth = _authorize(
        client,
        client_id,
        scope="wiki:read",
        vault_ids=[vault["id"]],
        allow_write=False,
    )
    exchanged = client.post(
        "/api/v2/oauth/token",
        data={
            "grant_type": "authorization_code",
            "client_id": client_id,
            "client_secret": created.json()["client_secret"],
            "code": auth["code"],
            "redirect_uri": REDIRECT_URI,
            "code_verifier": auth["verifier"],
        },
    )
    assert exchanged.status_code == 200, exchanged.text


def test_repeated_consent_reuses_the_grant(api):
    client, headers, vault = api
    client_id = _register_client(client)
    first = _authorize(client, client_id, vault_ids=[vault["id"]])
    _exchange(client, client_id, first)
    second = _authorize(client, client_id, vault_ids=[vault["id"]])
    _exchange(client, client_id, second)
    grants = client.get("/api/v2/mcp/grants", headers=headers)
    assert grants.status_code == 200
    matching = [item for item in grants.json() if item["clientId"] == client_id]
    assert len(matching) == 1


def test_consent_page_guards_double_submit(api):
    client, _headers, vault = api
    client_id = _register_client(client)
    params = {
        "response_type": "code",
        "client_id": client_id,
        "redirect_uri": REDIRECT_URI,
        "code_challenge": _pkce()[1],
        "code_challenge_method": "S256",
        "scope": "wiki:read",
        "state": "s",
        "resource": "http://testserver/api/v2/mcp/wiki",
    }
    page = client.get("/api/v2/oauth/authorize", params=params)
    assert page.status_code == 200
    assert "data-busy-label" in page.text
    csp = page.headers["content-security-policy"]
    assert "script-src 'nonce-" in csp
    assert "form-action 'self' http://127.0.0.1:12345" in csp


def test_legacy_2025_session_and_tools_list(api):
    client, _headers, vault = api
    client_id = _register_client(client)
    auth = _authorize(client, client_id, vault_ids=[vault["id"]])
    tokens = _exchange(client, client_id, auth)
    headers = {
        "Authorization": f"Bearer {tokens['access_token']}",
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2025-11-25",
    }
    initialized = client.post(
        "/api/v2/mcp/wiki",
        headers=headers,
        json={
            "jsonrpc": "2.0",
            "id": 10,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-11-25",
                "capabilities": {},
                "clientInfo": {"name": "legacy", "version": "1"},
            },
        },
    )
    assert initialized.status_code == 200
    session_id = initialized.headers.get("mcp-session-id")
    assert session_id
    assert "2025-11-25" in initialized.text

    headers["mcp-session-id"] = session_id
    notified = client.post(
        "/api/v2/mcp/wiki",
        headers=headers,
        json={"jsonrpc": "2.0", "method": "notifications/initialized"},
    )
    assert notified.status_code == 202

    listed = client.post(
        "/api/v2/mcp/wiki",
        headers=headers,
        json={"jsonrpc": "2.0", "id": 11, "method": "tools/list", "params": {}},
    )
    assert listed.status_code == 200
    assert "wiki_search" in listed.text


def test_revoked_token_is_rejected(api):
    client, _headers, vault = api
    client_id = _register_client(client)
    auth = _authorize(client, client_id, vault_ids=[vault["id"]])
    tokens = _exchange(client, client_id, auth)
    revoked = client.post(
        "/api/v2/oauth/revoke",
        data={"token": tokens["access_token"], "client_id": client_id},
    )
    assert revoked.status_code == 200
    response = client.post(
        "/api/v2/mcp/wiki",
        headers=_mcp_headers(tokens["access_token"], "tools/list"),
        json={"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": _meta()}},
    )
    assert response.status_code == 401


def test_vault_management_endpoints(api):
    client, headers, vault = api
    listed = client.get("/api/v2/wiki/vaults", headers=headers)
    assert listed.status_code == 200
    assert [item["id"] for item in listed.json()] == [vault["id"]]
    updated = client.patch(
        f"/api/v2/wiki/vaults/{vault['id']}",
        headers=headers,
        json={
            "connectorId": vault["connectorId"],
            "root": vault["root"],
            "sensitive": True,
        },
    )
    assert updated.status_code == 200
    assert updated.json()["sensitive"] is True
    deleted = client.delete(f"/api/v2/wiki/vaults/{vault['id']}", headers=headers)
    assert deleted.status_code == 204

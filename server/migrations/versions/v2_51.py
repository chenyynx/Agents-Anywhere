"""Add the MCP resource, grant, token, audit and wiki-vault tables.

Wiki Anywhere is the first external MCP capability. The schema is generic on
purpose: a capability is one `mcp_resources` row, a user authorization is one
`mcp_grants` row (with a resource-specific selector), and every issued token is
bound to a grant and one resource. Adding another capability later (phone,
files, ...) only inserts a resource row; the consent and token code does not
change.

`oauth_clients` gains the metadata needed by third-party MCP clients: a hashed
client secret for pre-registered confidential clients, scopes, the registration
source (first-party / admin / dcr / cimd), token endpoint auth method and the
raw client metadata document. All new columns are nullable or defaulted so
existing first-party rows keep working during a rolling upgrade.

Revision ID: v2_51
Revises: v2_50
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = "v2_51"
down_revision: str | None = "v2_50"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

_WIKI_RESOURCE_KEY = "wiki-anywhere"


def _table_names() -> set[str]:
    return set(sa.inspect(op.get_bind()).get_table_names())


def _column_names(table: str) -> set[str]:
    inspector = sa.inspect(op.get_bind())
    if table not in inspector.get_table_names():
        return set()
    return {column["name"] for column in inspector.get_columns(table)}


def upgrade() -> None:
    columns = _column_names("oauth_clients")
    additions = {
        "client_secret_hash": sa.Column("client_secret_hash", sa.Text(), nullable=True),
        "scopes_json": sa.Column("scopes_json", sa.Text(), server_default="[]"),
        "source": sa.Column("source", sa.Text(), server_default="admin"),
        "token_endpoint_auth_method": sa.Column(
            "token_endpoint_auth_method", sa.Text(), server_default="none"
        ),
        "metadata_json": sa.Column("metadata_json", sa.Text(), nullable=True),
    }
    for name, column in additions.items():
        if name not in columns:
            op.add_column("oauth_clients", column)

    code_columns = _column_names("oauth_authorization_codes")
    if "resource" not in code_columns:
        op.add_column("oauth_authorization_codes", sa.Column("resource", sa.Text()))
    if "selector_json" not in code_columns:
        op.add_column(
            "oauth_authorization_codes",
            sa.Column("selector_json", sa.Text(), server_default="{}"),
        )

    tables = _table_names()
    if "wiki_vaults" not in tables:
        op.create_table(
            "wiki_vaults",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column(
                "user_id",
                sa.Text(),
                sa.ForeignKey("users.id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column(
                "connector_id",
                sa.Text(),
                sa.ForeignKey("connectors.id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column("root", sa.Text(), nullable=False),
            sa.Column("name", sa.Text(), nullable=False),
            sa.Column("sensitive", sa.Integer(), nullable=False, server_default="0"),
            sa.Column("created_at", sa.Text(), nullable=False),
            sa.Column("updated_at", sa.Text(), nullable=False),
            sa.Column("last_seen_at", sa.Text(), nullable=False),
            sa.UniqueConstraint(
                "user_id", "connector_id", "root", name="uq_wiki_vaults_user_connector_root"
            ),
        )
        op.create_index("idx_wiki_vaults_user", "wiki_vaults", ["user_id"])

    if "mcp_resources" not in tables:
        op.create_table(
            "mcp_resources",
            sa.Column("key", sa.Text(), primary_key=True),
            sa.Column("display_name", sa.Text(), nullable=False),
            sa.Column("endpoint", sa.Text(), nullable=False),
            sa.Column("scopes_json", sa.Text(), nullable=False),
            sa.Column("risk", sa.Text(), nullable=False, server_default="normal"),
            sa.Column("enabled", sa.Integer(), nullable=False, server_default="1"),
            sa.Column("created_at", sa.Text(), nullable=False),
            sa.Column("updated_at", sa.Text(), nullable=False),
        )

    if "mcp_grants" not in tables:
        op.create_table(
            "mcp_grants",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column(
                "user_id",
                sa.Text(),
                sa.ForeignKey("users.id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column("client_id", sa.Text(), nullable=False),
            sa.Column(
                "resource_key",
                sa.Text(),
                sa.ForeignKey("mcp_resources.key", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column("scopes_json", sa.Text(), nullable=False),
            sa.Column("selector_json", sa.Text(), nullable=False, server_default="{}"),
            sa.Column("created_at", sa.Text(), nullable=False),
            sa.Column("updated_at", sa.Text(), nullable=False),
            sa.Column("revoked_at", sa.Text(), nullable=True),
        )
        op.create_index("idx_mcp_grants_user", "mcp_grants", ["user_id"])
        op.create_index("idx_mcp_grants_client", "mcp_grants", ["client_id"])

    if "mcp_tokens" not in tables:
        op.create_table(
            "mcp_tokens",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column(
                "grant_id",
                sa.Text(),
                sa.ForeignKey("mcp_grants.id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column("client_id", sa.Text(), nullable=False),
            sa.Column(
                "user_id",
                sa.Text(),
                sa.ForeignKey("users.id", ondelete="CASCADE"),
                nullable=False,
            ),
            sa.Column("resource_key", sa.Text(), nullable=False),
            sa.Column("access_hash", sa.Text(), nullable=False, unique=True),
            sa.Column("refresh_hash", sa.Text(), unique=True),
            sa.Column("scopes_json", sa.Text(), nullable=False),
            sa.Column("expires_at", sa.Text(), nullable=False),
            sa.Column("refresh_expires_at", sa.Text(), nullable=True),
            sa.Column("revoked_at", sa.Text(), nullable=True),
            sa.Column("last_used_at", sa.Text(), nullable=True),
            sa.Column("created_at", sa.Text(), nullable=False),
        )
        op.create_index("idx_mcp_tokens_user", "mcp_tokens", ["user_id"])

    if "mcp_audit" not in tables:
        op.create_table(
            "mcp_audit",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column("user_id", sa.Text(), nullable=False),
            sa.Column("client_id", sa.Text(), nullable=False),
            sa.Column("resource_key", sa.Text(), nullable=False),
            sa.Column("vault_id", sa.Text(), nullable=True),
            sa.Column("tool", sa.Text(), nullable=False),
            sa.Column("path", sa.Text(), nullable=True),
            sa.Column("outcome", sa.Text(), nullable=False),
            sa.Column("latency_ms", sa.Integer(), nullable=False),
            sa.Column("ip", sa.Text(), nullable=True),
            sa.Column("created_at", sa.Text(), nullable=False),
        )
        op.create_index("idx_mcp_audit_user_time", "mcp_audit", ["user_id", "created_at"])
        op.create_index(
            "idx_mcp_audit_resource_time", "mcp_audit", ["resource_key", "created_at"]
        )

    resources = sa.table(
        "mcp_resources",
        sa.column("key", sa.Text()),
        sa.column("display_name", sa.Text()),
        sa.column("endpoint", sa.Text()),
        sa.column("scopes_json", sa.Text()),
        sa.column("risk", sa.Text()),
        sa.column("enabled", sa.Integer()),
        sa.column("created_at", sa.Text()),
        sa.column("updated_at", sa.Text()),
    )
    now = "2026-12-02T00:00:00Z"
    op.execute(
        resources.insert().values(
            key=_WIKI_RESOURCE_KEY,
            display_name="Wiki Anywhere",
            endpoint="/api/v2/mcp/wiki",
            scopes_json='["wiki:read", "wiki:write", "persona:read"]',
            risk="normal",
            enabled=1,
            created_at=now,
            updated_at=now,
        )
    )


def downgrade() -> None:
    tables = _table_names()
    if "mcp_audit" in tables:
        op.drop_table("mcp_audit")
    if "mcp_tokens" in tables:
        op.drop_table("mcp_tokens")
    if "mcp_grants" in tables:
        op.drop_table("mcp_grants")
    if "mcp_resources" in tables:
        op.drop_table("mcp_resources")
    if "wiki_vaults" in tables:
        op.drop_table("wiki_vaults")
    code_columns = _column_names("oauth_authorization_codes")
    for name in ("selector_json", "resource"):
        if name in code_columns:
            op.drop_column("oauth_authorization_codes", name)
    columns = _column_names("oauth_clients")
    for name in (
        "metadata_json",
        "token_endpoint_auth_method",
        "source",
        "scopes_json",
        "client_secret_hash",
    ):
        if name in columns:
            op.drop_column("oauth_clients", name)

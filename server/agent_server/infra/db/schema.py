from __future__ import annotations

from typing import Any

from sqlalchemy import (
    BigInteger,
    Boolean,
    Column,
    Float,
    ForeignKey,
    ForeignKeyConstraint,
    Index,
    Integer,
    MetaData,
    PrimaryKeyConstraint,
    SmallInteger,
    Table,
    Text,
    UniqueConstraint,
    false,
    text,
)

metadata = MetaData()


def _legacy_runtime_id_default(context: Any) -> str:
    runtime = context.get_current_parameters().get("runtime")
    if not isinstance(runtime, str) or not runtime:
        raise ValueError("runtime is required when runtime_id is omitted")
    return runtime


connectors = Table(
    "connectors",
    metadata,
    Column("id", Text, primary_key=True),
    Column("user_id", Text, nullable=False),
    Column("name", Text, nullable=False),
    Column("connector_kind", Text, nullable=False, server_default="cli"),
    Column("device_os", Text),
    Column("status", Text, nullable=False),
    Column("presence_instance_id", Text),
    Column("presence_connection_id", Text),
    Column("last_seen_at", Text),
    Column("token_hash", Text, nullable=False),
    Column("token_prefix", Text, nullable=False),
    Column("revoked", Integer, nullable=False, server_default="0"),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    # JSON blob written by the daemon to mirror the user's local agent
    # preferences (e.g. ~/.claude/settings.json fields). Read-only from the
    # backend's perspective; the daemon owns the write loop.
    Column("user_preferences", Text),
)


connector_runtime_types = Table(
    "connector_runtime_types",
    metadata,
    Column(
        "connector_id",
        Text,
        ForeignKey("connectors.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("runtime_type", Text, nullable=False),
    Column("implementation_type", Text, nullable=False),
    Column("display_name", Text, nullable=False),
    Column("description", Text),
    Column("present", Integer, nullable=False, server_default="1"),
    Column("available", Integer, nullable=False, server_default="1"),
    Column("reason", Text),
    Column("recommended", Integer, nullable=False, server_default="0"),
    Column("recommendation_rank", Integer),
    Column("discovery_json", Text, nullable=False),
    Column("config_schema_json", Text),
    Column("ui_schema_json", Text),
    Column("defaults_json", Text, nullable=False),
    Column("capabilities_json", Text, nullable=False),
    Column("metadata_json", Text, nullable=False),
    Column("instance_policy", Text, nullable=False),
    Column("max_instances", BigInteger),
    Column("last_discovered_at", Text, nullable=False),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    PrimaryKeyConstraint("connector_id", "runtime_type"),
)


device_runtimes = Table(
    "device_runtimes",
    metadata,
    Column(
        "connector_id",
        Text,
        ForeignKey("connectors.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("runtime_id", Text, nullable=False),
    Column("runtime_type", Text, nullable=False),
    Column("name", Text, nullable=False),
    Column("name_key", Text, nullable=False),
    # NULL means the runtime has not been configured. An empty JSON object is
    # a valid configured value and means "use every provider default".
    Column("config_json", Text),
    Column("active", Integer, nullable=False, server_default="0"),
    Column("status", Text, nullable=False, server_default="stopped"),
    Column("error_json", Text),
    # Optional step inside a non-error status (e.g. syncing while starting).
    Column("phase_json", Text),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    PrimaryKeyConstraint("connector_id", "runtime_id"),
    UniqueConstraint("connector_id", "name_key"),
    ForeignKeyConstraint(
        ["connector_id", "runtime_type"],
        [
            "connector_runtime_types.connector_id",
            "connector_runtime_types.runtime_type",
        ],
        ondelete="CASCADE",
    ),
)


retired_device_runtimes = Table(
    "retired_device_runtimes",
    metadata,
    Column("connector_id", Text, ForeignKey("connectors.id", ondelete="CASCADE"), nullable=False),
    Column("runtime_id", Text, nullable=False),
    Column("retired_at", Text, nullable=False),
    PrimaryKeyConstraint("connector_id", "runtime_id"),
)


connector_runtime_catalogs = Table(
    "connector_runtime_catalogs",
    metadata,
    Column(
        "connector_id",
        Text,
        ForeignKey("connectors.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("runtime", Text, nullable=False),
    Column(
        "runtime_id",
        Text,
        nullable=False,
        default=_legacy_runtime_id_default,
    ),
    Column("catalog_type", Text, nullable=False),
    Column("revision", BigInteger, nullable=False),
    Column("catalog_json", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    PrimaryKeyConstraint("connector_id", "runtime_id", "catalog_type"),
)


connector_protocol_capabilities = Table(
    "connector_protocol_capabilities",
    metadata,
    Column(
        "connector_id",
        Text,
        ForeignKey("connectors.id", ondelete="CASCADE"),
        primary_key=True,
    ),
    Column("revision", BigInteger, nullable=False),
    Column("capabilities_json", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
)


users = Table(
    "users",
    metadata,
    Column("id", Text, primary_key=True),
    Column("password_hash", Text, nullable=False),
    Column("role", Text, nullable=False, server_default="member"),
    Column("disabled", Integer, nullable=False, server_default="0"),
    Column("email", Text),
    Column("email_verified_at", Text),
    Column("display_name", Text, nullable=False, server_default=""),
    Index("idx_users_email", "email", unique=True),
    # Optional avatar stored inline as a data URL (image/png base64). Capped at
    # ~256 KB by the upload endpoint; small enough to keep in the row.
    Column("avatar", Text),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
)


email_verification_codes = Table(
    "email_verification_codes",
    metadata,
    Column("scope", Text, primary_key=True),
    Column("email", Text, nullable=False),
    Column("purpose", Text, nullable=False),
    Column("user_id", Text, nullable=False),
    Column("code_hash", Text, nullable=False),
    Column("nonce", Text, nullable=False),
    Column("sent_at", BigInteger, nullable=False),
    Column("expires_at", BigInteger, nullable=False),
    Column("failed_attempts", Integer, nullable=False, server_default="0"),
    Column("attempt_window", BigInteger, nullable=False),
    Column("consumed_at", BigInteger),
    Index("idx_email_codes_sent_at", "sent_at"),
)

email_verification_limits = Table(
    "email_verification_limits",
    metadata,
    Column("key", Text, primary_key=True),
    Column("window_start", BigInteger, nullable=False),
    Column("count", Integer, nullable=False),
    Index("idx_email_limits_window", "window_start"),
)


oauth_accounts = Table(
    "oauth_accounts",
    metadata,
    Column("provider", Text, nullable=False),
    Column("subject", Text, nullable=False),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column("email", Text),
    Column("display_name", Text),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    PrimaryKeyConstraint("provider", "subject"),
    Index("idx_oauth_accounts_user_id", "user_id"),
)


oauth_clients = Table(
    "oauth_clients",
    metadata,
    Column("id", Text, primary_key=True),
    Column("name", Text, nullable=False),
    Column("redirect_uris_json", Text, nullable=False),
    # OAuth client metadata used by MCP clients. First-party rows keep the
    # defaults: public client, no secret, no scopes, no metadata.
    Column("client_secret_hash", Text),
    Column("scopes_json", Text, server_default="[]"),
    Column("source", Text, server_default="admin"),
    Column("token_endpoint_auth_method", Text, server_default="none"),
    Column("metadata_json", Text),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
)


wiki_vaults = Table(
    "wiki_vaults",
    metadata,
    Column("id", Text, primary_key=True),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column("connector_id", Text, ForeignKey("connectors.id", ondelete="CASCADE"), nullable=False),
    Column("root", Text, nullable=False),
    Column("name", Text, nullable=False),
    Column("sensitive", Integer, nullable=False, server_default="0"),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    Column("last_seen_at", Text, nullable=False),
    UniqueConstraint(
        "user_id", "connector_id", "root", name="uq_wiki_vaults_user_connector_root"
    ),
    Index("idx_wiki_vaults_user", "user_id"),
)


# One row per externally exposed MCP capability. The rows are seed data: adding
# a capability (Wiki, phone, ...) registers a resource instead of changing the
# authorization/consent code.
mcp_resources = Table(
    "mcp_resources",
    metadata,
    Column("key", Text, primary_key=True),
    Column("display_name", Text, nullable=False),
    Column("endpoint", Text, nullable=False),
    Column("scopes_json", Text, nullable=False),
    Column("risk", Text, nullable=False, server_default="normal"),
    Column("enabled", Integer, nullable=False, server_default="1"),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
)


# A grant is the user-visible authorization: client × capability × scopes ×
# resource selector (for Wiki, the vault ids the client may read/write).
mcp_grants = Table(
    "mcp_grants",
    metadata,
    Column("id", Text, primary_key=True),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column("client_id", Text, nullable=False),
    Column(
        "resource_key",
        Text,
        ForeignKey("mcp_resources.key", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("scopes_json", Text, nullable=False),
    Column("selector_json", Text, nullable=False, server_default="{}"),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    Column("revoked_at", Text),
    Index("idx_mcp_grants_user", "user_id"),
    Index("idx_mcp_grants_client", "client_id"),
)


# Opaque access/refresh tokens. Only SHA-256 hashes are stored, so a database
# read cannot replay a live token.
mcp_tokens = Table(
    "mcp_tokens",
    metadata,
    Column("id", Text, primary_key=True),
    Column("grant_id", Text, ForeignKey("mcp_grants.id", ondelete="CASCADE"), nullable=False),
    Column("client_id", Text, nullable=False),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column("resource_key", Text, nullable=False),
    Column("access_hash", Text, nullable=False, unique=True),
    Column("refresh_hash", Text, unique=True),
    Column("scopes_json", Text, nullable=False),
    Column("expires_at", Text, nullable=False),
    Column("refresh_expires_at", Text),
    Column("revoked_at", Text),
    Column("last_used_at", Text),
    Column("created_at", Text, nullable=False),
    Index("idx_mcp_tokens_user", "user_id"),
)


# Append-only call log. User/connector rows may be deleted later, so this table
# deliberately has no foreign keys and never stores note content.
mcp_audit = Table(
    "mcp_audit",
    metadata,
    Column("id", Text, primary_key=True),
    Column("user_id", Text, nullable=False),
    Column("client_id", Text, nullable=False),
    Column("resource_key", Text, nullable=False),
    Column("vault_id", Text),
    Column("tool", Text, nullable=False),
    Column("path", Text),
    Column("outcome", Text, nullable=False),
    Column("latency_ms", Integer, nullable=False),
    Column("ip", Text),
    Column("created_at", Text, nullable=False),
    Index("idx_mcp_audit_user_time", "user_id", "created_at"),
    Index("idx_mcp_audit_resource_time", "resource_key", "created_at"),
)


oauth_authorization_codes = Table(
    "oauth_authorization_codes",
    metadata,
    Column("code_hash", Text, primary_key=True),
    Column("client_id", Text, nullable=False),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column("redirect_uri", Text, nullable=False),
    Column("scope", Text, nullable=False),
    Column("code_challenge", Text, nullable=False),
    Column("code_challenge_method", Text, nullable=False),
    # RFC 8707 resource indicator and the resource-specific grant selector
    # (for Wiki, the vault ids chosen on the consent page).
    Column("resource", Text),
    Column("selector_json", Text, server_default="{}"),
    Column("expires_at", Text, nullable=False),
    Column("consumed_at", Text),
    Column("created_at", Text, nullable=False),
)


mobile_login_tokens = Table(
    "mobile_login_tokens",
    metadata,
    Column("token_hash", Text, primary_key=True),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column("device_name", Text),
    Column("expires_at", Text, nullable=False),
    Column("created_at", Text, nullable=False),
    Column("requested_at", Text),
    Column("approved_at", Text),
    Column("rejected_at", Text),
    Column("consumed_at", Text),
)


fs_preview_tokens = Table(
    "fs_preview_tokens",
    metadata,
    Column("token_hash", Text, primary_key=True),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column(
        "connector_id",
        Text,
        ForeignKey("connectors.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("root", Text, nullable=False),
    Column("path", Text, nullable=False),
    Column("expires_at", Text, nullable=False),
    Column("created_at", Text, nullable=False),
    Column("consumed_at", Text),
)


connector_terminal_roots = Table(
    "connector_terminal_roots",
    metadata,
    Column(
        "connector_id",
        Text,
        ForeignKey("connectors.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("terminal_id", Text, nullable=False),
    Column("session_id", Text, nullable=False),
    Column("root", Text, nullable=False),
    Column("cwd", Text, nullable=False),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    PrimaryKeyConstraint("connector_id", "terminal_id"),
    Index("idx_connector_terminal_roots_session", "connector_id", "session_id"),
)


instance_settings = Table(
    "instance_settings",
    metadata,
    Column("key", Text, primary_key=True),
    Column("value", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
)


legacy_import_archive = Table(
    "legacy_import_archive",
    metadata,
    Column("source_table", Text, nullable=False),
    Column("row_key", Text, nullable=False),
    Column("payload_json", Text, nullable=False),
    Column("archived_at", Text, nullable=False),
    PrimaryKeyConstraint("source_table", "row_key"),
)


projects = Table(
    "projects",
    metadata,
    Column("id", Text, primary_key=True),
    Column(
        "user_id",
        Text,
        ForeignKey("users.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column(
        "connector_id",
        Text,
        ForeignKey("connectors.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("name", Text, nullable=False),
    Column("workspace_path", Text, nullable=False),
    Column("workspace_key", Text, nullable=False),
    Column("manually_created", Boolean, nullable=False, server_default=false()),
    Column("pinned", Integer, nullable=False, server_default="0"),
    Column("pinned_at", Text),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    Index(
        "idx_projects_user_pinned_updated",
        "user_id",
        "pinned",
        "pinned_at",
        "updated_at",
    ),
    Index(
        "idx_projects_connector_workspace",
        "connector_id",
        "workspace_key",
    ),
    UniqueConstraint(
        "user_id",
        "connector_id",
        "workspace_key",
        name="uq_projects_user_connector_workspace",
    ),
    UniqueConstraint(
        "user_id",
        "name",
        name="uq_projects_user_name",
    ),
)


sessions = Table(
    "sessions",
    metadata,
    Column("id", Text, primary_key=True),
    Column("connector_id", Text, ForeignKey("connectors.id"), nullable=False),
    Column(
        "project_id",
        Text,
        ForeignKey(
            "projects.id",
            name="fk_sessions_project_id_projects",
            ondelete="RESTRICT",
        ),
    ),
    Column("runtime", Text, nullable=False),
    Column(
        "runtime_id",
        Text,
        nullable=False,
        default=_legacy_runtime_id_default,
    ),
    Column("origin", Text, nullable=False, server_default="connector_import"),
    Column("model_selection_id", Text),
    Column("permission_selection_id", Text),
    Column("external_session_id", Text),
    Column("title", Text),
    Column("title_source", Text),
    Column("cwd", Text),
    Column("status", Text, nullable=False),
    Column("takeover", Integer, nullable=False),
    Column("pinned", Integer, nullable=False, server_default="0"),
    Column("pinned_at", Text),
    Column("archived", Integer, nullable=False, server_default="0"),
    Column("archived_at", Text),
    Column("dsh_archive_legacy", Integer, nullable=False, server_default="0"),
    Column("source_state", Text, nullable=False, server_default="visible"),
    Column("source_state_at", Text),
    Column("source_state_reason", Text),
    Column("source_observation_origin", Text),
    Column("source_scan_token", Text),
    Column("last_read_seq", BigInteger, nullable=False, server_default="0"),
    Column("latest_turn_end_seq", BigInteger, nullable=False, server_default="0"),
    # The Runtime turn id of that last ended turn. The connector declares it on
    # ``session.turnEnded`` and on rows' ``source.turnId``; clients use the id
    # match as the durable "turn is over" fact instead of inferring it from a
    # possibly stale runtime state. Nullable: old connectors never send it and
    # old servers ignore it (see migration v2_50).
    Column("latest_turn_id", Text, nullable=True),
    Column("timeline_reset_seq", BigInteger, nullable=False, server_default="0"),
    Column("last_synced_at", Text),
    Column("source_observed_at", Text),
    Column("last_activity_at", Text),
    Column("sort_at", Text),
    Column("seq", BigInteger, nullable=False),
    Column("seq_allocated_high", BigInteger, nullable=False, server_default="0"),
    Column("updated_seq", BigInteger, nullable=False),
    Column("created_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
    Index(
        "idx_sessions_connector_runtime_source_state",
        "connector_id",
        "runtime",
        "source_state",
    ),
    Index(
        "idx_sessions_project_archived_sort",
        "project_id",
        "archived",
        "pinned",
        "sort_at",
    ),
)


session_active_runs = Table(
    "session_active_runs",
    metadata,
    Column(
        "session_id",
        Text,
        ForeignKey("sessions.id", ondelete="CASCADE"),
        primary_key=True,
    ),
    Column("runtime", Text, nullable=False),
    Column(
        "runtime_id",
        Text,
        nullable=False,
        default=_legacy_runtime_id_default,
    ),
    Column("external_session_id", Text),
    Column("status", Text, nullable=False),
    Column("params_json", Text),
    Column("started_at", Text, nullable=False),
    Column("updated_at", Text, nullable=False),
)


#: The partial-index predicate of ``idx_timeline_items_session_turn_boundary``.
#: The turn-page reader filters with exactly this text so PostgreSQL matches
#: the partial index (a bound parameter in its place would hide the
#: implication from a generic plan).
TURN_BOUNDARY_INDEX_PREDICATE = (
    "parent_item_id IS NULL AND (type IN ('turn.start', 'turn.end') "
    "OR (type = 'message' AND role = 'user'))"
)


timeline_items = Table(
    "timeline_items",
    metadata,
    Column(
        "session_id",
        Text,
        ForeignKey("sessions.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("id", Text, nullable=False),
    Column("type", Text, nullable=False),
    Column("status", Text, nullable=False),
    Column("role", Text),
    Column("order_seq", Integer, nullable=False),
    Column("updated_seq", BigInteger, nullable=False),
    # The Runtime's native item id (``source.itemId``), the identity shared by
    # a message's body row and its reasoning rows: the intra-message order
    # invariant (v2_42) groups on it. NULL for rows written before v2_42 (no
    # backfill) and for items whose Runtime never reported one.
    Column("native_item_id", Text),
    # The Runtime's native *message* id (``source.nativeMessageId``), the
    # identity a message's tool rows share: each tool row's own
    # ``native_item_id`` is its call id, not the enclosing message's, so it
    # cannot group them. NULL for rows written before the connector declared
    # the field (v2_43 has no way to derive it) and for items whose Runtime
    # never reported one.
    Column("native_message_id", Text),
    # The Agent card this row was emitted inside (``content.parentItemId``).
    # Clients hide child rows from the main timeline; the server filters and
    # pages on this column (v2_47) so an opt-in main-only window never ends up
    # empty just because the newest rows all belong to subagents. NULL for
    # every row that is not a subagent child, and for pre-v2_47 rows whose
    # payload has no such id.
    Column("parent_item_id", Text),
    # Deferred-activity columns (v2_48). A session's newest window can be all
    # tool/reasoning rows, each megabytes large; the writer keeps a small
    # render-ready ``stub_json`` of every main-timeline tool row's payload
    # beside the full one, so a window reader never parses megabytes just to
    # collapse the row to one line. ``kind`` (``content.kind``) and
    # ``payload_bytes`` are mirrored for every row; ``stub_json`` /
    # ``stub_version`` are set only for main tool rows, NULL everywhere else.
    Column("kind", Text),
    Column("payload_bytes", Integer),
    Column("stub_json", Text),
    Column("stub_version", SmallInteger),
    Column("item_time", Text),
    Column("payload_json", Text, nullable=False),
    PrimaryKeyConstraint("session_id", "id"),
    Index("idx_timeline_items_session_updated_seq", "session_id", "updated_seq"),
    Index(
        "idx_timeline_items_session_native_item",
        "session_id",
        "native_item_id",
    ),
    Index(
        "idx_timeline_items_session_native_message",
        "session_id",
        "native_message_id",
    ),
    Index(
        "idx_timeline_items_session_latest",
        "session_id",
        text("coalesce(item_time, '') DESC"),
        text("order_seq DESC"),
        text("updated_seq DESC"),
    ),
    Index(
        "idx_timeline_items_session_order_seq",
        "session_id",
        "order_seq",
    ),
    Index(
        "idx_timeline_items_session_parent_order",
        "session_id",
        "parent_item_id",
        "order_seq",
    ),
    Index("idx_timeline_items_item_time_type_role", "item_time", "type", "role"),
    # Turn boundaries for the ``pageBy=turn`` timeline reader (v2_52): only
    # main rows that can open a turn — the hidden ``turn.start`` / ``turn.end``
    # markers and user messages. Partial, so the index holds a few rows per
    # turn; the reader repeats ``TURN_BOUNDARY_INDEX_PREDICATE`` verbatim (as
    # literal SQL, never bound parameters) so the planner can prove the
    # predicate and use it.
    Index(
        "idx_timeline_items_session_turn_boundary",
        "session_id",
        "type",
        "order_seq",
        postgresql_where=text(TURN_BOUNDARY_INDEX_PREDICATE),
    ),
)


session_shares = Table(
    "session_shares",
    metadata,
    Column("id", Text, primary_key=True),
    Column("user_id", Text, ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
    Column(
        "session_id",
        Text,
        ForeignKey("sessions.id", ondelete="CASCADE"),
        nullable=False,
    ),
    Column("scope", Text, nullable=False),
    Column("snapshot_json", Text, nullable=False),
    Column("allowed_file_ids_json", Text, nullable=False, server_default="[]"),
    Column("created_at", Text, nullable=False),
    Index("idx_session_shares_user_created", "user_id", "created_at"),
    Index("idx_session_shares_session_created", "session_id", "created_at"),
)


# Append-only usage facts recorded at the moment platform activity happens.
# `hour_bucket` is the UTC hour (`YYYY-MM-DDTHH`) so reports can aggregate in
# SQL and map hours onto local days for any requested timezone in Python.
# Connector and session ids are plain text on purpose: a device or session may
# be deleted later while its usage history must survive.
usage_events = Table(
    "usage_events",
    metadata,
    Column("id", Text, primary_key=True),
    Column("occurred_at", Text, nullable=False),
    Column("hour_bucket", Text, nullable=False),
    Column("event_type", Text, nullable=False),
    Column("user_id", Text, ForeignKey("users.id", ondelete="SET NULL")),
    Column("connector_id", Text),
    Column("session_id", Text),
    Column("runtime_type", Text),
    Column("runtime_id", Text),
    Column("device_os", Text),
    Column("outcome", Text),
    Column("duration_ms", Integer),
    Column("dedupe_key", Text),
    UniqueConstraint("dedupe_key", name="uq_usage_events_dedupe_key"),
    Index("idx_usage_events_hour", "hour_bucket"),
    Index("idx_usage_events_type_hour", "event_type", "hour_bucket"),
    Index("idx_usage_events_session_time", "session_id", "occurred_at"),
    Index("idx_usage_events_user_hour", "user_id", "hour_bucket"),
)


# Daily stock metrics (users, devices, configured runtimes) captured once per
# UTC day by the usage maintenance loop. Flow metrics live in `usage_events`.
usage_inventory_snapshots = Table(
    "usage_inventory_snapshots",
    metadata,
    Column("snapshot_date", Text, nullable=False),
    Column("metric_key", Text, nullable=False),
    Column("dimension", Text, nullable=False, server_default=""),
    Column("value", Float, nullable=False),
    Column("computed_at", Text, nullable=False),
    PrimaryKeyConstraint("snapshot_date", "metric_key", "dimension"),
)


pairing_codes = Table(
    "pairing_codes",
    metadata,
    Column("id", Text, primary_key=True),
    Column("code", Text, nullable=False, unique=True),
    Column("status", Text, nullable=False),
    Column("server_url", Text),
    Column("connector_id", Text),
    Column("connector_token", Text),
    Column("expires_at", Text, nullable=False),
    Column("created_at", Text, nullable=False),
    Column("claimed_at", Text),
    Column("consumed_at", Text),
)

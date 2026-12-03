from __future__ import annotations

import base64
import hashlib
import json
from typing import Any, Literal

from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    SerializerFunctionWrapHandler,
    model_serializer,
    model_validator,
)

from agent_server.core.models import (
    Approval,
    ConnectorStatus,
    NoticeIn,
    RuntimeName,
    SessionStatus,
    TimelineItem,
)

PROTOCOL_VERSION_1 = "1.0"
SUPPORTED_PROTOCOL_VERSIONS = [PROTOCOL_VERSION_1]
PROTOCOL_MAX_REVISION = 9_007_199_254_740_991

ProtocolVersion = Literal["1.0"]
ProtocolCapabilityScope = Literal["runtime", "session"]
TimelinePageBy = Literal["rows", "turn"]


def _omit_default_additional_properties(schema: dict[str, Any]) -> None:
    schema.pop("additionalProperties", None)


class ProtocolWireModel(BaseModel):
    model_config = ConfigDict(
        json_schema_serialization_defaults_required=True,
        extra="allow",
        json_schema_extra=_omit_default_additional_properties,
    )


class _ProtocolSnapshotExtensionModel(BaseModel):
    model_config = ConfigDict(
        extra="allow",
        json_schema_extra=_omit_default_additional_properties,
    )


class SessionView(_ProtocolSnapshotExtensionModel):
    id: str
    connectorId: str
    projectId: str | None = None
    connectorStatus: ConnectorStatus
    runtime: RuntimeName
    externalSessionId: str | None = None
    title: str | None = None
    cwd: str | None = None
    status: SessionStatus
    takeover: bool
    pinned: bool = False
    pinnedAt: str | None = None
    archived: bool = False
    archivedAt: str | None = None
    userArchived: bool = False
    sourceAvailability: Literal[
        "available",
        "archived",
        "unavailable",
        "deleted",
        "missing",
        "unknown",
    ] = "available"
    sourceAvailabilityReason: str | None = None
    sourceAvailabilityUpdatedAt: str | None = None
    sourceObservationOrigin: Literal["event", "inventory", "operation"] | None = None
    archiveSource: Literal["user", "runtime", "both"] | None = None
    unread: bool = False
    lastReadSeq: int = 0
    latestTurnEndSeq: int = 0
    # The Runtime turn id of the last ended turn. Additive: older servers omit
    # it and older clients ignore it; the client falls back to the runtime-state
    # rule when it is absent.
    latestTurnId: str | None = None
    lastSyncedAt: str | None = None
    sourceObservedAt: str | None = None
    lastActivityAt: str | None = None
    lastItemAt: str | None = None
    lastItemOrderSeq: int | None = None
    sortAt: str | None = None
    updatedSeq: int


class SessionRuntimeState(_ProtocolSnapshotExtensionModel):
    sessionId: str
    runtime: RuntimeName
    externalSessionId: str | None = None
    status: SessionStatus = "idle"
    selections: dict[str, str | None] = Field(default_factory=dict)
    statusReason: str | None = None
    error: dict[str, Any] | None = None
    metadata: dict[str, Any] = Field(default_factory=dict)
    updatedSeq: int
    createdAt: str
    updatedAt: str


class ProtocolRuntimeIdentity(ProtocolWireModel):
    runtime: RuntimeName
    runtimeVersion: str


class ProtocolHandshakeRequest(ProtocolWireModel):
    protocolVersions: list[str] = Field(min_length=1)
    connectorVersion: str
    runtimes: list[ProtocolRuntimeIdentity] = Field(default_factory=list)


class ProtocolHandshakeResponse(ProtocolWireModel):
    selectedProtocolVersion: ProtocolVersion
    serverVersion: str


class ProtocolCapability(ProtocolWireModel):
    capabilityId: str
    version: str = "1"
    scope: ProtocolCapabilityScope = "runtime"
    runtime: RuntimeName | None = None
    sessionId: str | None = None
    supported: bool = True
    available: bool = True
    allowed: bool = True
    unavailableReason: str | None = None
    parameters: dict[str, Any] = Field(default_factory=dict)


class ProtocolCapabilitySet(ProtocolWireModel):
    revision: int = Field(ge=0, le=PROTOCOL_MAX_REVISION)
    capabilities: list[ProtocolCapability] = Field(default_factory=list)


class ProtocolCapabilitiesResponse(ProtocolWireModel):
    connectorId: str
    capabilitySet: ProtocolCapabilitySet
    serverTime: str


class ProtocolReasoningItem(ProtocolWireModel):
    displayName: str
    id: str
    fullModelId: str | None = None
    selectionId: str
    description: str | None = None
    default: bool = False
    metadata: dict[str, Any] = Field(default_factory=dict)


class ProtocolModelItem(ProtocolWireModel):
    displayName: str
    id: str
    selectionId: str | None = None
    description: str | None = None
    default: bool = False
    reasoningItems: list[ProtocolReasoningItem] = Field(default_factory=list)
    metadata: dict[str, Any] = Field(default_factory=dict)


class ProtocolModelCatalog(ProtocolWireModel):
    runtime: RuntimeName
    revision: int = Field(ge=0, le=PROTOCOL_MAX_REVISION)
    models: list[ProtocolModelItem] = Field(default_factory=list)


class ProtocolModelCatalogResponse(ProtocolWireModel):
    catalog: ProtocolModelCatalog
    serverTime: str


class ProtocolPermissionItem(ProtocolWireModel):
    displayName: str
    id: str
    selectionId: str
    description: str | None = None
    default: bool = False
    metadata: dict[str, Any] = Field(default_factory=dict)


class ProtocolPermissionCatalog(ProtocolWireModel):
    runtime: RuntimeName
    revision: int = Field(ge=0, le=PROTOCOL_MAX_REVISION)
    permissions: list[ProtocolPermissionItem] = Field(default_factory=list)


class ProtocolPermissionCatalogResponse(ProtocolWireModel):
    catalog: ProtocolPermissionCatalog
    serverTime: str


class ProtocolContextUsageCategory(ProtocolWireModel):
    name: str
    tokens: int
    kind: str | None = None


class ProtocolContextUsageMcpTool(ProtocolWireModel):
    name: str
    serverName: str
    tokens: int


class ProtocolContextUsageMemoryFile(ProtocolWireModel):
    path: str
    tokens: int
    type: str | None = None


class ProtocolContextUsageAgent(ProtocolWireModel):
    agentType: str
    tokens: int
    source: str | None = None


class ProtocolContextUsageSkill(ProtocolWireModel):
    name: str
    tokens: int
    source: str | None = None
    pluginName: str | None = None


class ProtocolContextUsage(ProtocolWireModel):
    """One runtime's context-window answer.

    Detail lists are empty for runtimes that report only used/max (codex); the
    client renders the summary and hides the breakdown section in that case.
    """

    runtime: RuntimeName
    totalTokens: int
    model: str | None = None
    maxTokens: int | None = None
    percentage: float | None = None
    detail: str = "summary"
    source: str = "runtime"
    measuredAt: str | None = None
    categories: list[ProtocolContextUsageCategory] = Field(default_factory=list)
    mcpTools: list[ProtocolContextUsageMcpTool] = Field(default_factory=list)
    memoryFiles: list[ProtocolContextUsageMemoryFile] = Field(default_factory=list)
    agents: list[ProtocolContextUsageAgent] = Field(default_factory=list)
    skills: list[ProtocolContextUsageSkill] = Field(default_factory=list)


class ProtocolContextUsageResponse(ProtocolWireModel):
    usage: ProtocolContextUsage
    serverTime: str


class ProtocolTimelineSnapshot(ProtocolWireModel):
    items: list[TimelineItem] = Field(default_factory=list)
    nextSeq: int
    hasMore: bool = False


_TIMELINE_TURN_PAGING_FIELDS = (
    "pageBy",
    "firstTurnStartSeq",
    "turnPartial",
    "turnStartSeq",
)


def _timeline_response_schema_extra(schema: dict[str, Any]) -> None:
    """Keep the turn-paging fields optional in the published schema.

    ``json_schema_serialization_defaults_required`` marks every defaulted
    field required, but these four are omitted from the wire unless set.
    """

    _omit_default_additional_properties(schema)
    required = schema.get("required")
    if isinstance(required, list):
        schema["required"] = [
            name for name in required if name not in _TIMELINE_TURN_PAGING_FIELDS
        ]


class ProtocolTimelineResponse(ProtocolWireModel):
    model_config = ConfigDict(
        json_schema_serialization_defaults_required=True,
        extra="allow",
        json_schema_extra=_timeline_response_schema_extra,
    )

    sessionId: str
    items: list[TimelineItem] = Field(default_factory=list)
    nextSeq: int
    hasMore: bool = False
    # True only when the request asked for the main-timeline window
    # (``excludeAgentChildren``) and this mode honored it. Additive: older
    # servers omit it and older clients ignore it.
    excludesAgentChildren: bool = False
    # True only when the request asked for the activity-aware window
    # (``deferActivity``) and this mode served it: rows may carry the writer's
    # ``content.deferred`` summary and the client must fetch such a row by id
    # before rendering it expanded. Additive, like ``excludesAgentChildren``.
    deferredActivity: bool = False
    serverTime: str
    # Turn-aligned paging (``pageBy`` query parameter). All four are omitted
    # from the wire unless set, so a request without ``pageBy`` keeps its
    # exact pre-existing bytes. ``pageBy`` echoes the paging the server
    # actually applied whenever the request named one ("turn" only for
    # latest/history with ``excludeAgentChildren`` and ``deferActivity``).
    pageBy: TimelinePageBy | None = None
    # ``pageBy=turn`` and the page starts on a turn boundary: the order_seq at
    # which its oldest turn starts — the next page's ``beforeOrderSeq``.
    # Absent on an empty page and on a ``turnPartial`` page.
    firstTurnStartSeq: int | None = None
    # ``pageBy=turn``: true when even one turn did not fit the page, so the
    # page carries only that turn's newest rows. The next page
    # (``beforeOrderSeq`` = the first returned row's orderSeq, still
    # ``pageBy=turn``) completes the turn.
    turnPartial: bool | None = None
    # Only with ``turnPartial``: the order_seq at which the cut turn starts.
    turnStartSeq: int | None = None

    @model_serializer(mode="wrap")
    def _omit_unset_turn_paging(self, handler: SerializerFunctionWrapHandler):
        # No return annotation on purpose: pydantic then keeps the model's
        # own serialization schema (OpenAPI still lists every field).
        data = handler(self)
        for key in _TIMELINE_TURN_PAGING_FIELDS:
            if data.get(key) is None:
                data.pop(key, None)
        return data


class ProtocolSessionSnapshotResponse(ProtocolWireModel):
    session: SessionView
    state: SessionRuntimeState | None = None
    timeline: ProtocolTimelineSnapshot
    # Non-terminal Agent cards carried beside the timeline page (P1, session
    # open coverage): they stay visible to the client even when their rows sit
    # outside the timeline window / byte budget and no live frame has arrived.
    # Deliberately outside the timeline byte budget — a small, independently
    # limited list — and additive, so older clients simply ignore the field.
    activeAgents: list[TimelineItem] = Field(default_factory=list)
    approvals: list[Approval] = Field(default_factory=list)
    notices: list[NoticeIn] = Field(default_factory=list)
    effectiveCapabilities: ProtocolCapabilitySet
    runtimeCapabilities: ProtocolCapabilitySet
    catalogs: dict[str, Any] = Field(default_factory=dict)
    eventCursor: str = Field(pattern=r"^seq:(0|[1-9][0-9]*)$")
    # True when the request asked for the main-timeline window
    # (``excludeAgentChildren``) and the snapshot's timeline honored it.
    # Additive: older servers omit it and older clients ignore it.
    excludesAgentChildren: bool = False
    # True when the request asked for the activity-aware window
    # (``deferActivity``, together with ``excludeAgentChildren``) and this
    # snapshot served it. Deliberately top-level, not inside
    # ``ProtocolTimelineSnapshot``: the window is a property of the whole
    # read, and the nested object's shape stays unchanged for older clients.
    deferredActivity: bool = False
    serverTime: str


class ProtocolWsTicketScope(ProtocolWireModel):
    sessionId: str | None = None
    dashboard: bool = False
    # Phone Bridge: the phone's bridge socket is app-wide, not session-scoped.
    phone: bool = False
    # Wiki: a change feed for one vault folder on one Connector. The ticket is
    # scoped by both values so a socket cannot watch another user's vault.
    wiki: bool = False
    connectorId: str | None = Field(default=None, max_length=128)
    root: str | None = Field(default=None, max_length=4096)

    @model_validator(mode="after")
    def validate_single_scope(self) -> ProtocolWsTicketScope:
        scopes = [self.sessionId is not None, self.dashboard, self.phone, self.wiki]
        if sum(scopes) != 1:
            raise ValueError("exactly one WebSocket ticket scope is required")
        if self.wiki and (not self.connectorId or not self.root):
            raise ValueError("wiki scope requires connectorId and root")
        return self


class ProtocolWsTicketRequest(ProtocolWireModel):
    clientId: str
    scope: ProtocolWsTicketScope


class ProtocolWsTicketResponse(ProtocolWireModel):
    ticket: str
    expiresAt: str
    serverTime: str


class ProtocolPhoneDevice(ProtocolWireModel):
    deviceId: str = Field(min_length=1, max_length=128)
    name: str = Field(max_length=128)
    appVersion: str | None = Field(default=None, max_length=64)
    bridgeVersion: str | None = Field(default=None, max_length=16)
    online: bool = True
    lastSeen: str | None = None


class ProtocolPhoneDeviceList(ProtocolWireModel):
    devices: list[ProtocolPhoneDevice] = Field(default_factory=list, max_length=128)


class ProtocolPhoneBridgeRequest(ProtocolWireModel):
    deviceId: str | None = Field(default=None, min_length=1, max_length=128)
    port: int = Field(default=8200, ge=1, le=65535)
    purpose: str | None = Field(default=None, max_length=64)


class ProtocolPhoneBridgeResponse(ProtocolWireModel):
    bridgeId: str
    deviceId: str
    connectorId: str
    port: int
    relayToken: str
    expiresAt: str


class ProtocolEventEnvelope(ProtocolWireModel):
    protocolVersion: ProtocolVersion = PROTOCOL_VERSION_1
    eventId: str = Field(min_length=1)
    sequence: int = Field(ge=0, le=PROTOCOL_MAX_REVISION)
    cursor: str = Field(pattern=r"^seq:(0|[1-9][0-9]*)$")
    type: str = Field(min_length=1)
    sessionId: str = Field(min_length=1)
    emittedAt: str
    payload: dict[str, Any] = Field(default_factory=dict)


class ProtocolEventRecoveryResponse(ProtocolWireModel):
    events: list[ProtocolEventEnvelope] = Field(default_factory=list)
    nextCursor: str = Field(pattern=r"^seq:(0|[1-9][0-9]*)$")
    snapshotRequired: bool = False
    serverTime: str


def protocol_selection_id(runtime: str, catalog_type: str, identity: dict[str, Any]) -> str:
    canonical_identity = json.dumps(identity, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    raw = f"1:{runtime}:{catalog_type}:{canonical_identity}".encode()
    digest = base64.urlsafe_b64encode(hashlib.sha256(raw).digest()).decode().rstrip("=")
    return f"sel_{catalog_type}_{digest[:24]}"

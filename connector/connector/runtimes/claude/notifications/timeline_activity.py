from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass

from connector.runtime_protocol import RuntimeTimelineItem, RuntimeTimelineSnapshot
from connector.runtime_protocol.host import RuntimeHostClient
from connector.runtimes.claude.sessions.cache import ClaudeSessionStore
from connector.runtimes.claude.sessions.open_cards import ClaudeOpenAgentCards
from connector.runtimes.claude.timeline.child_turn import (
    parent_item_id,
    with_parent_turn,
)


@dataclass(slots=True)
class ClaudeTimelineActivityHandler:
    host: RuntimeHostClient
    session_store: ClaudeSessionStore
    open_cards: ClaudeOpenAgentCards | None = None

    async def timeline_item_upsert(self, item: RuntimeTimelineItem) -> None:
        # A sub-agent child keeps its Agent card's turn even when the main
        # session has moved on to a newer one (pp 2026-12-04).
        known = self.session_store.get(item.session_id)
        previous = None
        if known is not None:
            previous = known.timeline_items.get(item.id)
            item = with_parent_turn(item, known.timeline_items.get)
        self.session_store.record_timeline_item(item)
        await self.host.timeline_item_upsert(item)
        if self.open_cards is not None:
            # The startup reconciliation's work list: only sessions that once
            # published a non-terminal Agent card need a second look after a
            # restart (2026-10-21). Fail-soft inside — never breaks the publish.
            session = self.session_store.get(item.session_id)
            if session is not None:
                await self.open_cards.record(session, item)
        self.session_store.mark_synced(item.session_id)
        if (
            known is not None
            and item.turn_id
            and _may_own_children(item)
            and (previous is None or previous.turn_id != item.turn_id)
        ):
            # A card published after its children (its fold can land late):
            # re-key the children it already has, so the live side does not
            # wait for a history sync to agree (pp 2026-12-04 review).
            await self._rekey_children(known, item)

    async def _rekey_children(self, session, card: RuntimeTimelineItem) -> None:
        stale = [
            row
            for row in tuple(session.timeline_items.values())
            if parent_item_id(row) == card.id and row.turn_id != card.turn_id
        ]
        for row in stale:
            await self.timeline_item_upsert(row)

    async def timeline_sync(
        self,
        snapshot: RuntimeTimelineSnapshot,
        *,
        source: str,
    ) -> None:
        await self.host.timeline_sync(
            session_id=snapshot.session_id,
            runtime=snapshot.runtime,
            external_session_id=snapshot.external_session_id,
            items=snapshot.items,
            complete=snapshot.complete,
            metadata={
                **dict(snapshot.metadata),
                "source": source,
            },
        )


#: Tool calls whose rows a sub-agent's children hang off: the dispatch card
#: and a resume (its frames are keyed on the SendMessage call).
_PARENT_TOOL_NAMES = frozenset({"Agent", "Task", "SendMessage"})


def _may_own_children(item: RuntimeTimelineItem) -> bool:
    content = item.content
    if item.type != "tool" or not isinstance(content, Mapping):
        return False
    return (
        content.get("kind") == "agent_call"
        or content.get("toolName") in _PARENT_TOOL_NAMES
    )

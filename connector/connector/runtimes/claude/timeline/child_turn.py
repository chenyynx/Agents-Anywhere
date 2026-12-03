"""Sub-agent child rows carry their Agent card's turn (pp 2026-12-04).

A child row (``content.parentItemId``) is projected by whichever path sees the
sub-agent frame first. While the main session runs a newer turn — the user
sent a message while the sub-agent was still working — the in-turn projection
stamps the child with that newer turn. In production (sess_WkjBN-8hrFjxvQ,
card fc1db8999400) two child rows carried the main turn ``…3064ca27`` between
rows of the dispatch turn ``…8758dd0``; the client split the card's one run
into three step groups.

A card is one dispatched run, so its children belong to the card's turn. The
first publisher already owns a row's turn for the main timeline; this only
re-keys rows whose parent card is known and declares a turn.
"""

from __future__ import annotations

from collections.abc import Callable, Iterable, Mapping
from dataclasses import replace

from connector.runtime_protocol import RuntimeTimelineItem


def parent_item_id(item: RuntimeTimelineItem) -> str | None:
    content = item.content
    if not isinstance(content, Mapping):
        return None
    parent = content.get("parentItemId")
    return parent if isinstance(parent, str) and parent else None


def with_parent_turn(
    item: RuntimeTimelineItem,
    lookup: Callable[[str], RuntimeTimelineItem | None],
) -> RuntimeTimelineItem:
    """``item`` re-keyed to its parent card's turn, or unchanged.

    Unchanged when the row is not a child, the parent is unknown, or the
    parent declares no turn. A nested card is resolved through its own parent
    chain (bounded, cycle-safe).
    """

    parent_id = parent_item_id(item)
    if parent_id is None:
        return item
    turn_id: str | None = None
    seen: set[str] = {item.id}
    current = parent_id
    while current is not None and current not in seen and len(seen) < 16:
        seen.add(current)
        parent = lookup(current)
        if parent is None:
            break
        if parent.turn_id:
            turn_id = parent.turn_id
        current = parent_item_id(parent)
        if current is None:
            break
    if turn_id is None or item.turn_id == turn_id:
        return item
    return replace(item, turn_id=turn_id, source={**item.source, "turnId": turn_id})


def adopt_parent_turns(
    items: Iterable[RuntimeTimelineItem],
    fallback: Mapping[str, RuntimeTimelineItem],
) -> tuple[RuntimeTimelineItem, ...]:
    """Every child in ``items`` re-keyed to its card's turn.

    The card the live side already published (``fallback``) wins over the
    snapshot's copy, so the live upsert and the history sync resolve one
    child to the same turn and never re-key it back and forth; the
    snapshot's card is used only for a card that was never published live.
    """

    rows = tuple(items)
    by_id = {row.id: row for row in rows}

    def lookup(row_id: str) -> RuntimeTimelineItem | None:
        return fallback.get(row_id) or by_id.get(row_id)

    return tuple(with_parent_turn(row, lookup) for row in rows)

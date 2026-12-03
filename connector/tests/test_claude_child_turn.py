"""Sub-agent child rows carry their Agent card's turn (pp 2026-12-04)."""

from __future__ import annotations

from connector.runtime_protocol import RuntimeTimelineItem
from connector.runtimes.claude.timeline.child_turn import (
    adopt_parent_turns,
    with_parent_turn,
)


def _row(
    item_id: str,
    *,
    turn: str | None,
    parent: str | None = None,
) -> RuntimeTimelineItem:
    content = {"kind": "command"}
    if parent is not None:
        content["parentItemId"] = parent
    source = {"runtime": "claude"}
    if turn is not None:
        source["turnId"] = turn
    return RuntimeTimelineItem(
        id=item_id,
        session_id="s",
        type="tool",
        status="done",
        order_seq=1,
        content_hash=f"sha256:{item_id}",
        turn_id=turn,
        content=content,
        source=source,
    )


def test_child_stamped_with_a_newer_main_turn_takes_the_card_turn():
    card = _row("card", turn="turn_dispatch")
    child = _row("c1", turn="turn_main_newer", parent="card")
    fixed = with_parent_turn(child, {"card": card}.get)
    assert fixed.turn_id == "turn_dispatch"
    assert fixed.source["turnId"] == "turn_dispatch"
    assert fixed.content == child.content


def test_rows_without_a_known_parent_turn_are_untouched():
    plain = _row("m1", turn="turn_a")
    assert with_parent_turn(plain, {}.get) is plain
    orphan = _row("c1", turn="turn_b", parent="missing")
    assert with_parent_turn(orphan, {}.get) is orphan
    card = _row("card", turn=None)
    child = _row("c2", turn="turn_b", parent="card")
    assert with_parent_turn(child, {"card": card}.get) is child


def test_nested_card_resolves_to_the_outer_dispatch_turn():
    outer = _row("outer", turn="turn_dispatch")
    inner = _row("inner", turn="turn_newer", parent="outer")
    child = _row("c1", turn="turn_newer", parent="inner")
    rows = adopt_parent_turns([outer, inner, child], {})
    assert [row.turn_id for row in rows] == ["turn_dispatch"] * 3


def test_the_published_card_wins_so_live_and_history_agree():
    published = {"card": _row("card", turn="turn_live")}
    snapshot = [_row("card", turn="turn_min"), _row("c1", turn="turn_x", parent="card")]
    rows = adopt_parent_turns(snapshot, published)
    assert rows[1].turn_id == "turn_live"
    # The live upsert resolves the same child to the same turn.
    live = with_parent_turn(_row("c1", turn="turn_x", parent="card"), published.get)
    assert live.turn_id == rows[1].turn_id
    # Idempotent: a second pass changes nothing.
    again = adopt_parent_turns(rows, published)
    assert again == rows


def test_snapshot_card_is_used_when_none_was_published():
    rows = adopt_parent_turns(
        [_row("card", turn="turn_new"), _row("c1", turn="turn_x", parent="card")],
        {},
    )
    assert rows[1].turn_id == "turn_new"


def test_a_child_without_a_turn_gets_both_fields():
    card = _row("card", turn="turn_dispatch")
    fixed = with_parent_turn(_row("c1", turn=None, parent="card"), {"card": card}.get)
    assert fixed.turn_id == "turn_dispatch"
    assert fixed.source["turnId"] == "turn_dispatch"


def test_parent_cycle_terminates():
    a = _row("a", turn="turn_a", parent="b")
    b = _row("b", turn="turn_b", parent="a")
    child = _row("c", turn="turn_c", parent="a")
    fixed = with_parent_turn(child, {"a": a, "b": b}.get)
    assert fixed.turn_id in {"turn_a", "turn_b"}


def test_a_card_published_after_its_children_rekeys_them_live():
    import asyncio

    from connector.runtimes.claude.notifications.timeline_activity import (
        ClaudeTimelineActivityHandler,
    )
    from connector.runtimes.claude.sessions.cache import ClaudeSessionStore

    sent: list[RuntimeTimelineItem] = []

    class Host:
        async def timeline_item_upsert(self, item):
            sent.append(item)

    store = ClaudeSessionStore({})
    store.ensure("s")
    handler = ClaudeTimelineActivityHandler(host=Host(), session_store=store)

    from dataclasses import replace

    card = replace(
        _row("card", turn="turn_dispatch"),
        content={"kind": "agent_call", "toolName": "Agent"},
    )

    async def run():
        await handler.timeline_item_upsert(_row("c1", turn="turn_newer", parent="card"))
        await handler.timeline_item_upsert(card)
        # An unchanged card upsert re-keys nothing more.
        await handler.timeline_item_upsert(card)

    asyncio.run(run())
    assert [row.id for row in sent] == ["c1", "card", "c1", "card"]
    assert sent[2].turn_id == "turn_dispatch"
    assert store.get("s").timeline_items["c1"].turn_id == "turn_dispatch"

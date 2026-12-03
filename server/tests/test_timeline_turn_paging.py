"""``pageBy=turn``: timeline pages cut only at turn starts.

A row-count page splits a turn (user message → steps → reply) in the middle
and the client had to fetch up to three more pages to complete it. These tests
pin the turn-aligned reader: pages start on a turn boundary, the default
request is untouched, a turn too large for one page is served from its newest
rows (``turnPartial``) and the next ``pageBy=turn`` request completes it, and
history stored without ``turn.start`` markers is delimited by user messages.
"""

from __future__ import annotations

import asyncio
import json

from agent_server.core.models import TimelineItemIn
from agent_server.infra.db import timeline_items
from test_backend_mvp import create_connector_and_session, make_client

TURN_PARAMS = {
    "excludeAgentChildren": "true",
    "deferActivity": "true",
    "pageBy": "turn",
}
LEGACY_RESPONSE_KEYS = {
    "sessionId",
    "items",
    "nextSeq",
    "hasMore",
    "excludesAgentChildren",
    "deferredActivity",
    "serverTime",
}
TURN_FIELDS = {"pageBy", "firstTurnStartSeq", "turnPartial", "turnStartSeq"}


def _row(
    session_id: str,
    order_seq: int,
    *,
    item_type: str,
    role: str | None,
    content: dict,
    item_kind: str,
) -> TimelineItemIn:
    return TimelineItemIn.model_validate(
        {
            "id": f"{item_kind}_{order_seq}",
            "sessionId": session_id,
            "type": item_type,
            "status": "done",
            "role": role,
            "content": content,
            "source": {
                "runtime": "codex",
                "sessionId": "thr_1",
                "itemId": f"item_{item_kind}_{order_seq}",
                "itemType": item_kind,
            },
            "orderSeq": order_seq,
            "revision": 1,
            "contentHash": f"sha256:{item_kind}_{order_seq}",
        }
    )


def _user(session_id: str, order_seq: int) -> TimelineItemIn:
    return _row(
        session_id,
        order_seq,
        item_type="message",
        role="user",
        content={"text": f"ask {order_seq}"},
        item_kind="user",
    )


def _assistant(session_id: str, order_seq: int, *, text: str = "") -> TimelineItemIn:
    return _row(
        session_id,
        order_seq,
        item_type="message",
        role="assistant",
        content={"text": text or f"reply {order_seq}", "format": "markdown"},
        item_kind="assistant",
    )


def _tool(session_id: str, order_seq: int) -> TimelineItemIn:
    return _row(
        session_id,
        order_seq,
        item_type="tool",
        role="tool",
        content={"kind": "command", "command": "ls", "output": "ok"},
        item_kind="tool",
    )


def _turn(session_id: str, start: int, *, tools: int) -> list[TimelineItemIn]:
    """One turn at ``start``: user message, ``tools`` tool rows, reply."""

    rows = [_user(session_id, start)]
    rows += [_tool(session_id, start + 1 + index) for index in range(tools)]
    rows.append(_assistant(session_id, start + 1 + tools))
    return rows


def _seed(client, session_id: str, items: list[TimelineItemIn]) -> None:
    async def seed() -> None:
        for item in items:
            await client.app.state.store.upsert_timeline_item(
                session_id=session_id, item=item
            )

    asyncio.run(seed())


def _seed_marker(client, session_id: str, order_seq: int, marker: str) -> None:
    """Write a hidden ``turn.start`` / ``turn.end`` row the way older servers
    stored it (ingest rejects new ones; v2_9 removed the stored ones)."""

    async def seed() -> None:
        async with client.app.state.store.engine.begin() as conn:
            await conn.execute(
                timeline_items.insert().values(
                    session_id=session_id,
                    id=f"{marker}_{order_seq}",
                    type=marker,
                    status="done",
                    role=None,
                    order_seq=order_seq,
                    updated_seq=order_seq,
                    payload_json=json.dumps({"id": f"{marker}_{order_seq}"}),
                )
            )

    asyncio.run(seed())


def _timeline(client, session_id: str, headers, **params) -> dict:
    response = client.get(
        f"/sessions/{session_id}/timeline", params=params, headers=headers
    )
    assert response.status_code == 200, response.text
    return response.json()


def _seqs(body: dict) -> list[int]:
    return [item["orderSeq"] for item in body["items"]]


def _thirty_turns(client, session_id: str) -> None:
    """30 turns of five rows each: turn ``t`` (1-based) spans
    ``5t-4 .. 5t`` and starts with its user message at ``5t-4``."""

    items: list[TimelineItemIn] = []
    for turn in range(30):
        items += _turn(session_id, turn * 5 + 1, tools=3)
    _seed(client, session_id, items)


def test_requests_without_page_by_keep_their_exact_response(tmp_path):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    _thirty_turns(client, session_id)
    deferred = {"excludeAgentChildren": "true", "deferActivity": "true", "limit": 7}

    for mode_params in (
        {"mode": "latest"},
        {"mode": "history", "beforeOrderSeq": 128},
    ):
        legacy = _timeline(client, session_id, headers, **deferred, **mode_params)
        assert set(legacy) == LEGACY_RESPONSE_KEYS
        explicit_rows = _timeline(
            client, session_id, headers, **deferred, **mode_params, pageBy="rows"
        )
        assert explicit_rows["pageBy"] == "rows"
        assert set(explicit_rows) - LEGACY_RESPONSE_KEYS == {"pageBy"}
        assert explicit_rows["items"] == legacy["items"]
        assert explicit_rows["hasMore"] == legacy["hasMore"]

        # pageBy=turn without the window flags is ignored: the plain reader.
        plain = _timeline(client, session_id, headers, limit=7, **mode_params)
        plain_turn = _timeline(
            client, session_id, headers, limit=7, **mode_params, pageBy="turn"
        )
        assert set(plain) == LEGACY_RESPONSE_KEYS
        assert plain_turn["pageBy"] == "rows"
        assert plain_turn["items"] == plain["items"]
        assert plain_turn["hasMore"] == plain["hasMore"]


def test_history_turn_page_starts_on_a_turn(tmp_path):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    _thirty_turns(client, session_id)

    body = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=126,
        turns=5,
    )

    assert _seqs(body) == list(range(101, 126))
    assert body["items"][0]["role"] == "user"
    assert body["pageBy"] == "turn"
    assert body["firstTurnStartSeq"] == 101
    assert body["turnPartial"] is False
    assert "turnStartSeq" not in body
    assert body["hasMore"] is True
    assert body["deferredActivity"] is True


def test_cursor_inside_a_turn_completes_that_turn(tmp_path):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    _thirty_turns(client, session_id)

    # 128 sits inside turn 26 (126..130): the page is the rest of turn 26
    # below the cursor plus the turn before it — never a partial turn.
    body = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=128,
        turns=2,
    )

    assert _seqs(body) == list(range(121, 128))
    assert body["firstTurnStartSeq"] == 121
    assert body["turnPartial"] is False


def test_latest_turn_page(tmp_path):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    _thirty_turns(client, session_id)

    body = _timeline(client, session_id, headers, **TURN_PARAMS, turns=2)

    assert _seqs(body) == list(range(141, 151))
    assert body["firstTurnStartSeq"] == 141
    assert body["hasMore"] is True
    assert body["turnPartial"] is False


def test_fewer_turns_than_asked_reaches_the_session_start(tmp_path):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    # A reply before any user message (an imported or resumed history) is
    # still served: it counts as the oldest turn.
    items = [_assistant(session_id, 1)]
    items += _turn(session_id, 2, tools=1)
    items += _turn(session_id, 5, tools=1)
    _seed(client, session_id, items)

    latest = _timeline(client, session_id, headers, **TURN_PARAMS, turns=20)
    assert _seqs(latest) == list(range(1, 8))
    assert latest["hasMore"] is False
    assert latest["firstTurnStartSeq"] == 1

    history = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=5,
        turns=20,
    )
    assert _seqs(history) == [1, 2, 3, 4]
    assert history["hasMore"] is False

    empty = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=1,
    )
    assert empty["items"] == []
    assert empty["hasMore"] is False
    assert "firstTurnStartSeq" not in empty


def test_oversized_turn_is_partial_and_the_next_page_completes_it(
    tmp_path, monkeypatch
):
    from agent_server.infra import timeline_store

    monkeypatch.setattr(timeline_store, "TURN_PAGE_MAX_ROWS", 4)
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    items = _turn(session_id, 1, tools=1)  # 1..3
    items += _turn(session_id, 4, tools=8)  # 4..13: ten rows, over the cap
    _seed(client, session_id, items)

    first = _timeline(client, session_id, headers, **TURN_PARAMS, turns=2)
    assert _seqs(first) == [10, 11, 12, 13], "the newest rows of the cut turn"
    assert first["turnPartial"] is True
    assert first["turnStartSeq"] == 4
    assert "firstTurnStartSeq" not in first
    assert first["hasMore"] is True

    # Still pageBy=turn, cursor = first returned row: the rest of the turn.
    second = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=first["items"][0]["orderSeq"],
        turns=2,
    )
    assert _seqs(second) == [6, 7, 8, 9]
    assert second["turnPartial"] is True
    assert second["turnStartSeq"] == 4

    third = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=second["items"][0]["orderSeq"],
        turns=2,
    )
    # Rows 4..5 close the turn; adding turn 1 (3 rows) would exceed the cap,
    # so the page holds just the completed remainder and starts on its turn.
    assert _seqs(third) == [4, 5]
    assert third["turnPartial"] is False
    assert third["firstTurnStartSeq"] == 4
    assert third["hasMore"] is True

    fourth = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=third["firstTurnStartSeq"],
        turns=2,
    )
    assert _seqs(fourth) == [1, 2, 3]
    assert fourth["hasMore"] is False


def test_byte_budget_drops_whole_turns(tmp_path, monkeypatch):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    items: list[TimelineItemIn] = []
    for turn in range(4):
        start = turn * 3 + 1
        items += [
            _user(session_id, start),
            _assistant(session_id, start + 1, text="x" * 3000),
            _assistant(session_id, start + 2, text="y" * 3000),
        ]
    _seed(client, session_id, items)
    # Room for about one and a half turns.
    monkeypatch.setenv("AGENT_SERVER_SNAPSHOT_TIMELINE_BYTE_BUDGET", "10000")

    body = _timeline(client, session_id, headers, **TURN_PARAMS, turns=4)

    assert _seqs(body) == [10, 11, 12]
    assert body["firstTurnStartSeq"] == 10
    assert body["turnPartial"] is False
    assert body["hasMore"] is True


def test_turn_start_markers_delimit_turns_and_stay_hidden(tmp_path):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    # Old segment without markers: two user-message turns.
    _seed(
        client,
        session_id,
        [
            _user(session_id, 1),
            _assistant(session_id, 2),
            _user(session_id, 3),
            _assistant(session_id, 4),
        ],
    )
    # Marker-led turn whose user message stays inside it.
    _seed_marker(client, session_id, 5, "turn.start")
    _seed(
        client,
        session_id,
        [_user(session_id, 6), _tool(session_id, 7), _assistant(session_id, 8)],
    )
    _seed_marker(client, session_id, 9, "turn.end")
    # Marker-led turn with no user message at all.
    _seed_marker(client, session_id, 10, "turn.start")
    _seed(client, session_id, [_assistant(session_id, 11)])
    _seed_marker(client, session_id, 12, "turn.end")

    latest = _timeline(client, session_id, headers, **TURN_PARAMS, turns=2)
    assert _seqs(latest) == [6, 7, 8, 11]
    assert {item["type"] for item in latest["items"]} <= {"message", "tool"}
    assert latest["firstTurnStartSeq"] == 5
    assert latest["hasMore"] is True

    older = _timeline(
        client,
        session_id,
        headers,
        **TURN_PARAMS,
        mode="history",
        beforeOrderSeq=latest["firstTurnStartSeq"],
        turns=1,
    )
    assert _seqs(older) == [3, 4], "markerless history falls back to user messages"
    assert older["firstTurnStartSeq"] == 3
    assert older["hasMore"] is True


def test_turns_parameter_is_bounded(tmp_path):
    client = make_client(tmp_path)
    _, _, session_id, headers = create_connector_and_session(client)
    for turns in (0, 101):
        response = client.get(
            f"/sessions/{session_id}/timeline",
            params={**TURN_PARAMS, "turns": turns},
            headers=headers,
        )
        assert response.status_code == 422
    response = client.get(
        f"/sessions/{session_id}/timeline",
        params={**TURN_PARAMS, "mode": "history"},
        headers=headers,
    )
    assert response.status_code == 422

"""Rows declare the message's real block order — from the request ledger only.

The transcript writes one content block per assistant line (thinking / tool_use
/ text lines sharing one message id), in block COMPLETION order. On the
OpenAI-format model channel a tool call completes before the text it follows,
so deriving the absolute index from line order inverted every text+tool message
and the server moved the tool row above the body (pp 2026-11-20).

The message's real order only exists in the CLI's request ledger
(``api-request-blob`` lines, the assembled ``content`` array). These tests pin:

- the index comes from the ledger, even when line order disagrees (T1);
- the ``[thinking, tool, trailing text]`` shape still declares 0/1/2;
- a message without a ledger declares NOTHING — no guess (T4);
- conflicting ledgers declare nothing (T6);
- the declaration carries ``contentBlockIndexSource = "message"``;
- a shared/blank thinking fingerprint never names a message (2026-12-05);
- a ledger with tool ids the window cannot place is not attributed;
- a unique thinking text still anchors a tool-less message (positive path);
- an empty text keeps its signature fingerprint as an anchor.
"""

from __future__ import annotations

import json
from types import SimpleNamespace
from typing import Any

from claude_agent_sdk._internal.message_parser import parse_message

from connector.runtimes.claude.domain.session import ClaudeSession
from connector.runtimes.claude.sessions.reader import (
    _history_items_from_messages,
    _message_block_orders,
)
from connector.runtimes.claude.timeline.block_order import (
    MessageBlockOrder,
    blob_ledgers,
    resolve_message_orders,
    thinking_key,
)
from connector.server.runtime_host import _timeline_source_payload

SESSION = "block-order-declaration"


def _session() -> ClaudeSession:
    return ClaudeSession(session_id=SESSION, external_session_id=SESSION)


def _parse(frame: dict[str, Any]) -> Any:
    message = parse_message(frame)
    assert message is not None
    return message


def _line(block: dict[str, Any], uuid: str, mid: str = "msg-order-1") -> Any:
    """One production transcript line: one block, sharing the message id."""

    return _parse(
        {
            "type": "assistant",
            "message": {
                "id": mid,
                "role": "assistant",
                "model": "deepseek-v4.1-flash",
                "content": [block],
            },
            "parent_tool_use_id": None,
            "session_id": SESSION,
            "uuid": uuid,
        }
    )


def _blob_line(content: list[dict[str, Any]]) -> str:
    """The CLI's request ledger entry for one assembled assistant message."""

    return json.dumps(
        {
            "type": "api-request-blob",
            "sessionId": SESSION,
            "hash": "h",
            "message": {"role": "assistant", "content": content},
        }
    )


def _by_kind(items: tuple[Any, ...]) -> dict[str, Any]:
    rows: dict[str, Any] = {}
    for item in items:
        if item.type == "tool":
            rows["tool"] = item
        elif item.type == "system":
            rows["reasoning"] = item
        elif item.type == "message" and item.role == "assistant":
            rows["body"] = item
    return rows


THINKING = {"type": "thinking", "thinking": "think", "signature": "s"}
TOOL = {"type": "tool_use", "id": "call_1", "name": "Bash", "input": {}}
TEXT = {"type": "text", "text": "lead-in"}


def test_line_completion_order_does_not_decide_the_index() -> None:
    """T1: tool line completes first, but the message is [text, tool_use].

    The production failure (pp 2026-11-20): lines arrive tool → text, the
    assembled message is text → tool. The declared indexes must follow the
    ledger: body 0, tool 1 — never the line order.
    """

    messages = (
        _line(TOOL, "line-tool"),
        _line(TEXT, "line-text"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(_blob_line([TEXT, TOOL]),),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    assert rows["body"].source.get("contentBlockIndex") == 0
    assert rows["body"].source.get("contentBlockIndexSource") == "message"
    assert rows["tool"].source.get("contentBlockIndex") == 1
    assert rows["tool"].source.get("contentBlockIndexSource") == "message"
    # The legacy tool ordinal is still declared separately.
    assert rows["tool"].source.get("blockIndex") == 0


def test_thinking_tool_trailing_text_keeps_its_real_order() -> None:
    """The 2026-11-19 shape: [thinking, tool_use, trailing text] → 0/1/2."""

    messages = (
        _line(THINKING, "line-thinking"),
        _line(TOOL, "line-tool"),
        _line({"type": "text", "text": "trailing text"}, "line-text"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(_blob_line([THINKING, TOOL, {"type": "text", "text": "trailing text"}]),),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    assert rows["reasoning"].source.get("contentBlockIndex") == 0
    assert rows["tool"].source.get("contentBlockIndex") == 1
    assert rows["body"].source.get("contentBlockIndex") == 2
    for row in rows.values():
        assert row.source.get("contentBlockIndexSource") == "message"


def test_the_body_index_is_the_first_text_block() -> None:
    """A message with two text blocks places its body row at the first one."""

    second_text = {"type": "text", "text": "closing"}
    messages = (
        _line(THINKING, "line-thinking"),
        _line(TEXT, "line-text-1"),
        _line(TOOL, "line-tool"),
        _line(second_text, "line-text-2"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(_blob_line([THINKING, TEXT, TOOL, second_text]),),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    assert rows["body"].source.get("contentBlockIndex") == 1
    assert rows["tool"].source.get("contentBlockIndex") == 2


def test_without_a_ledger_nothing_is_declared() -> None:
    """T4: no request ledger (older CLI builds) → no index, never a guess."""

    messages = (
        _line(TOOL, "line-tool"),
        _line(TEXT, "line-text"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    for row in rows.values():
        assert row.source.get("contentBlockIndex") is None
        assert "contentBlockIndexSource" not in row.source


def test_conflicting_ledgers_declare_nothing() -> None:
    """T6: two different ledgers for one message are broken truth → no order."""

    messages = (
        _line(TOOL, "line-tool"),
        _line(TEXT, "line-text"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(
            _blob_line([TEXT, TOOL]),
            _blob_line([TOOL, TEXT]),
        ),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    for row in rows.values():
        assert row.source.get("contentBlockIndex") is None


def test_a_ledger_of_another_message_is_not_attributed() -> None:
    """A ledger whose anchors belong to no projected message declares nothing."""

    other_tool = {"type": "tool_use", "id": "call_other", "name": "Bash", "input": {}}
    other_text = {"type": "text", "text": "other"}
    messages = (
        _line(TOOL, "line-tool"),
        _line(TEXT, "line-text"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(_blob_line([other_text, other_tool]),),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    for row in rows.values():
        assert row.source.get("contentBlockIndex") is None


def test_the_wire_source_payload_carries_the_source() -> None:
    messages = (_line(TOOL, "line-tool"), _line(TEXT, "line-text"))
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(_blob_line([TEXT, TOOL]),),
        turn_ids={"msg-order-1": "turn-1"},
    )
    payload = _timeline_source_payload(_by_kind(items)["tool"])
    assert payload["contentBlockIndex"] == 1
    assert payload["contentBlockIndexSource"] == "message"


def test_a_shared_redacted_thinking_never_pulls_in_an_old_ledger() -> None:
    """2026-12-05: redacted thinking is " " in every message.

    The newest message must keep its own ledger's order. An older ledger
    (thinking " " + a tool call this view cannot see) must not be adopted
    through the shared text and reported as a conflict — that phantom
    conflict dropped the new message's index and fed the Bark alarm.
    """

    redacted = {"type": "thinking", "thinking": " ", "signature": ""}
    old_tool = {"type": "tool_use", "id": "call_old", "name": "Bash", "input": {}}
    messages = (
        _line(redacted, "line-thinking"),
        _line(TOOL, "line-tool"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(
            _blob_line([redacted, old_tool]),
            _blob_line([redacted, TOOL]),
        ),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    assert rows["tool"].source.get("contentBlockIndex") == 1
    assert rows["tool"].source.get("contentBlockIndexSource") == "message"


def test_a_blank_thinking_without_tools_never_borrows_an_old_ledger() -> None:
    """Only the blank-fingerprint rule can stop this phantom.

    The foreign ledger has no tool block, so the "all tool ids are the
    owner's" rule does not apply to it; if the shared " " text were still an
    anchor, it would be adopted and conflict with the message's own ledger.
    """

    redacted = {"type": "thinking", "thinking": " ", "signature": ""}
    old_text = {"type": "text", "text": "old reply"}
    messages = (
        _line(redacted, "line-thinking"),
        _line(TOOL, "line-tool"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(
            _blob_line([redacted, old_text]),
            _blob_line([redacted, TOOL]),
        ),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    assert rows["tool"].source.get("contentBlockIndex") == 1
    assert rows["tool"].source.get("contentBlockIndexSource") == "message"


def test_a_unique_thinking_text_still_anchors_a_tool_less_message() -> None:
    """The positive path: thinking-only identification must keep working.

    Disabling thinking anchors entirely would pass every other test in this
    file; this pins the non-blank fingerprint as a legitimate identity.
    """

    thinking = {"type": "thinking", "thinking": "check the diff", "signature": "s"}
    body = {"type": "text", "text": "It is clean."}
    messages = (
        _line(thinking, "line-thinking"),
        _line(body, "line-body"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(_blob_line([thinking, body]),),
        turn_ids={"msg-order-1": "turn-1"},
    )
    rows = _by_kind(items)
    assert rows["body"].source.get("contentBlockIndex") == 1
    assert rows["body"].source.get("contentBlockIndexSource") == "message"


def test_a_signature_only_thinking_block_still_anchors() -> None:
    """``""`` + signature is content-less but still a real identity.

    The typed ``ThinkingBlock`` hides the signature, so this view is built
    from the production-shaped dict message. A whitespace-only text never
    anchors, signature or not.
    """

    sig_block = {"type": "thinking", "thinking": "", "signature": "sig-abc"}
    text = {"type": "text", "text": "the answer"}

    def dict_line(block: dict[str, Any], uuid: str) -> Any:
        return SimpleNamespace(
            type="assistant",
            uuid=uuid,
            session_id=SESSION,
            message={"id": "msg-sig", "role": "assistant", "content": [block]},
            parent_tool_use_id=None,
        )

    items = _history_items_from_messages(
        _session(),
        (dict_line(sig_block, "sig-1"), dict_line(text, "sig-2")),
        raw_lines=(_blob_line([sig_block, text]),),
        turn_ids={"msg-sig": "turn-1"},
    )
    body = next(
        item for item in items if item.type == "message" and item.role == "assistant"
    )
    assert body.source.get("contentBlockIndex") == 1
    assert body.source.get("contentBlockIndexSource") == "message"

    # A whitespace-only text never anchors, even with a signature.
    ws = {"type": "thinking", "thinking": " ", "signature": "sig-xyz"}
    orders = _message_block_orders(
        (dict_line(ws, "ws-1"), dict_line(text, "ws-2")),
        None,
        (_blob_line([ws, text]),),
    )
    assert "msg-sig" not in orders


def test_a_ledger_with_unanchored_tool_blocks_is_not_attributed() -> None:
    """A ledger carrying a tool id the view cannot place is another message's.

    Even when its thinking text is claimed by a message inside the view, the
    unanchored tool call proves the ledger's owner is elsewhere; adopting it
    would fake a conflict. The owner's own ledger still resolves.
    """

    shared = {"type": "thinking", "thinking": "same thought", "signature": ""}
    old_tool = {"type": "tool_use", "id": "call_old", "name": "Bash", "input": {}}
    new_tool = {"type": "tool_use", "id": "call_new", "name": "Bash", "input": {}}
    ledgers = blob_ledgers(
        (
            _blob_line([shared, old_tool]),
            _blob_line([shared, new_tool]),
        )
    )
    orders = resolve_message_orders(
        {
            ("thinking", thinking_key(None, "same thought")): "msg-new",
            ("tool", "call_new"): "msg-new",
        },
        ledgers,
    )
    order = orders["msg-new"]
    assert isinstance(order, MessageBlockOrder)
    assert order.index_for("tool", "call_new") == 1
    assert "msg-old" not in orders


def test_shared_thinking_text_between_window_messages_drops_the_anchor() -> None:
    """A fingerprint two messages claim must not name either of them.

    Both messages carry their own tool call, so each ledger still resolves
    through that unique id; last-wins on the shared thinking text would drop
    the earlier message's order instead.
    """

    shared = {"type": "thinking", "thinking": "same thought", "signature": ""}
    tool_a = {"type": "tool_use", "id": "call_a", "name": "Bash", "input": {}}
    tool_b = {"type": "tool_use", "id": "call_b", "name": "Bash", "input": {}}
    messages = (
        _line(shared, "line-a-thinking", mid="msg-a"),
        _line(tool_a, "line-a-tool", mid="msg-a"),
        _line(shared, "line-b-thinking", mid="msg-b"),
        _line(tool_b, "line-b-tool", mid="msg-b"),
    )
    items = _history_items_from_messages(
        _session(),
        messages,
        raw_lines=(
            _blob_line([shared, tool_a]),
            _blob_line([shared, tool_b]),
        ),
        turn_ids={"msg-a": "turn-1", "msg-b": "turn-1"},
    )
    tool_rows = [item for item in items if item.type == "tool"]
    assert len(tool_rows) == 2
    assert {row.source.get("contentBlockIndex") for row in tool_rows} == {1}
    assert all(
        row.source.get("contentBlockIndexSource") == "message"
        for row in tool_rows
    )


def test_blob_ledgers_and_resolution_are_pure() -> None:
    """The resolver itself: attribution by anchor, conflicts dropped."""

    ledgers = blob_ledgers(
        (
            _blob_line([TEXT, TOOL]),
            _blob_line([{"type": "tool_use", "id": "call_x", "name": "Bash", "input": {}}]),
        )
    )
    assert len(ledgers) == 2
    orders = resolve_message_orders(
        {("tool", "call_1"): "msg-a"},
        ledgers,
    )
    order = orders["msg-a"]
    assert isinstance(order, MessageBlockOrder)
    assert order.first_text_index == 0
    assert order.index_for("tool", "call_1") == 1
    # The second ledger has no anchor of ours: it is not attributed anywhere.
    assert "msg-b" not in orders

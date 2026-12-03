# Protocol 1.0 Contract

The Server Pydantic wire models are the source of truth for these artifacts.
Files under `schemas/` and `manifest.json` are generated and must not be edited
by hand.

Regenerate the contract from the repository root:

```bash
cd server
uv run python -m scripts.export_protocol_schemas
```

Regenerate or verify the Web TypeScript modules:

```bash
cd web-next
yarn protocol:generate
yarn protocol:check
```

The `fixtures/valid` and `fixtures/invalid` directories are reviewed compatibility
examples shared by the Server, Connector, and Web test suites. Extensible
capability identifiers and catalog metadata remain strings and JSON objects;
only well-known identifiers may enable product behavior.

Protocol version `1.0` is independent of the application version and database
schema revision.

## Attachment MIME restrictions

`runtime.attachment` can declare an optional `metadata.allowedMimeTypes` array of
exact, lowercase MIME types. For example, DSH declares
`["image/png", "image/jpeg", "image/webp", "image/gif"]`.

- Omitted: no additional MIME restriction, preserving existing runtime behavior.
- Empty array or malformed value: no attachment type is allowed.
- Present: each attachment must match one listed type; extensions and wildcards
  such as `image/*` do not grant permission.

Desktop and Web apply the list to file picking, pasting, dropping and submission,
including files selected before switching runtimes. The Server validates the
stored upload's MIME before dispatch. Runtime adapters still validate actual
content using their native attachment interface; MIME metadata alone does not
prove that a file is a valid image. `supported`, `available` and `allowed` must
also permit `runtime.attachment`.

## Timeline resync keys (`refetch` / `timelineReset` / `deleted`)

The Server's realtime timeline envelope (before projection to protocol events)
carries three keys a client may observe. They are transport hints, not protocol
event types; the Server projects them to `session.refetch_required` and
`timeline.snapshot` (see `docs/api/realtime.md`).

- `refetch` — re-pull `/sessions/{id}/snapshot`; the incremental stream cannot
  express the change. Clients MUST honor this.
- `timelineReset` — the envelope's `items` is the complete new timeline
  (replace, not merge); an empty array clears the view.
- `deleted` — ids the Server removed, as a **Server-reserved field**. Clients MAY
  ignore it and rely on `refetch`; shipped clients do. It is bounded and may be
  omitted for a large removal. Do not treat an unknown `deleted` key as an error.

`refetch` wins over every other signal in the same envelope.

## Turn-aligned timeline pages (`pageBy=turn`)

`GET /sessions/{id}/timeline` (`ProtocolTimelineResponse`) is not one of the
generated artifacts above; this section is its contract for turn paging.

Request (opt-in; without `pageBy` the response is byte-for-byte the existing
one and carries none of the fields below):

- `pageBy` — `rows` (existing row-count paging) or `turn`.
- `turns` — whole turns per page, default `20`, `1..100`. `limit` is unused
  when turn paging applies.

`pageBy=turn` applies only to `mode=latest|history` with
`excludeAgentChildren=true` and `deferActivity=true`; any other combination
runs the row reader and echoes `pageBy: "rows"`.

A turn starts at a main (non-child) `turn.start` row, or at a main user
message (`type=message`, `role=user`) that no `turn.start` encloses — stored
history without markers is delimited by user messages. A page is every main
row with `start <= orderSeq < beforeOrderSeq` (`latest`: no upper bound), where
`start` is the `turns`-th turn start below the cursor; with fewer turn starts
the page reaches the first row of the session. A cursor inside a turn
therefore completes that turn. Hidden `turn.start` / `turn.end` rows are never
returned. Rows are served like a deferred window (`deferredActivity: true`).
Too many rows (server cap) or bytes (the snapshot byte budget) drop whole
turns, oldest first.

Response fields (all optional, present only when `pageBy` was sent):

- `pageBy` — paging actually applied: `turn` or `rows`.
- `firstTurnStartSeq` — `orderSeq` at which the page's oldest turn starts; the
  next page's `beforeOrderSeq`. Absent on an empty page and when
  `turnPartial` is true.
- `turnPartial` — with `pageBy=turn`: `true` when a single turn did not fit, so
  the page carries only that turn's newest rows. Continue with
  `beforeOrderSeq` = the first returned row's `orderSeq` and `pageBy=turn`;
  that page completes the turn (or is partial again).
- `turnStartSeq` — only when `turnPartial`: `orderSeq` at which the cut turn
  starts.

Feature probe: `GET /health` lists `timeline.pageByTurn` in `features`. An
older server ignores `pageBy` and omits the `pageBy` response field.

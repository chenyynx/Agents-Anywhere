import Foundation
import Testing
@testable import ClientCore

// The collapsed tool row's label shape. Device report 2026-10-23 caught the
// span summary counting calls instead of files: six edits to one file read as
// "Edited 6 files". These tests pin the official counting rules from
// `EVIDENCE/resources-r6.md` §3.3 (`ccr_summary_*` counts distinct files /
// commands / agents / tools).

private func makeCall(_ id: String,
                      name: String,
                      kind: CodeToolKind,
                      input: [String: Any] = [:],
                      status: String = "done",
                      text: String? = nil,
                      extraContent: [String: Any] = [:]) throws -> CodeToolCall {
    var content: [String: Any] = ["kind": "tool_call", "toolName": name, "input": input]
    if let text { content["text"] = text }
    content.merge(extraContent) { _, new in new }
    let item: V2TimelineItem = try decode([
        "id": id,
        "sessionId": "session",
        "type": "tool",
        "status": status,
        "content": content,
        "source": ["itemId": id, "nativeMessageId": "msg-1", "blockIndex": 1],
        "orderSeq": 1,
        "revision": 1,
        "updatedSeq": 1,
        "contentHash": id,
    ])
    return CodeToolCall(item: item, kind: kind)
}

@Suite("Code tool label plan")
struct CodeToolLabelPlanTests {
    @Test func singleEditCarriesItsTarget() throws {
        let call = try makeCall("e1", name: "Edit", kind: .edit,
                                input: ["file_path": "/repo/Sources/A.swift"])
        let plan = try #require(CodeToolLabelPlan.make(calls: [call], cwd: nil))
        #expect(plan.verb == .edited)
        #expect(plan.target == "/repo/Sources/A.swift")
        #expect(plan.phrases.isEmpty)
    }

    /// Six Edit calls, one file: the official server summary would name the
    /// file; the client derives the same shape instead of saying "6 files".
    @Test func sixEditsToOneFileKeepTheSingleFileShape() throws {
        let calls = try (0..<6).map { index in
            try makeCall("e\(index)", name: "Edit", kind: .edit,
                         input: ["file_path": "/home/u/memory/MEMORY.md"])
        }
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == .edited)
        #expect(plan.target == "/home/u/memory/MEMORY.md")
        #expect(plan.phrases.isEmpty)
    }

    @Test func editsToDistinctFilesCountFilesNotCalls() throws {
        let calls = try (0..<6).map { index in
            try makeCall("e\(index)", name: "Edit", kind: .edit,
                         input: ["file_path": "/repo/F\(index).swift"])
        }
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == nil)
        #expect(plan.phrases == [
            .init(verb: .edited, unit: .files, count: 6),
        ])
    }

    @Test func duplicateReadsOfOneFileCountOnce() throws {
        let calls = try (0..<3).map { index in
            try makeCall("r\(index)", name: "Read", kind: .read,
                         input: ["file_path": "/repo/Only.swift"])
        }
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == .read)
        #expect(plan.target == "/repo/Only.swift")
    }

    @Test func mixedSpanCountsFilesAndCommands() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read, input: ["file_path": "/repo/A.swift"]),
            try makeCall("r2", name: "Read", kind: .read, input: ["file_path": "/repo/B.swift"]),
            try makeCall("b1", name: "Bash", kind: .bash, input: ["command": "ls"]),
            try makeCall("b2", name: "Bash", kind: .bash, input: ["command": "pwd"]),
            try makeCall("b3", name: "Bash", kind: .bash, input: ["command": "git status"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == nil)
        #expect(plan.phrases == [
            .init(verb: .read, unit: .files, count: 2),
            .init(verb: .ran, unit: .commands, count: 3),
        ])
    }

    // MARK: Category cap (`0x10313fdf4`)

    /// Fewer than four category groups: every phrase is shown, in first-seen
    /// order.
    @Test func fewerThanFourCategoriesShowEveryPhrase() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read, input: ["file_path": "/repo/A.swift"]),
            try makeCall("b1", name: "Bash", kind: .bash, input: ["command": "ls"]),
            try makeCall("t1", name: "Task", kind: .task, input: ["description": "look"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .read, unit: .files, count: 1),
            .init(verb: .ran, unit: .commands, count: 1),
            .init(verb: .ranAgent, unit: .agents, count: 1),
        ])
    }

    /// Four clean categories: only the first three are shown, still in
    /// first-seen order.
    @Test func fourCleanCategoriesKeepTheFirstThree() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read, input: ["file_path": "/repo/A.swift"]),
            try makeCall("b1", name: "Bash", kind: .bash, input: ["command": "ls"]),
            try makeCall("t1", name: "Task", kind: .task, input: ["description": "look"]),
            try makeCall("m1", name: "mcp__github__search", kind: .mcp),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .read, unit: .files, count: 1),
            .init(verb: .ran, unit: .commands, count: 1),
            .init(verb: .ranAgent, unit: .agents, count: 1),
        ])
    }

    /// Five categories, the failed one seen last: it displaces the third
    /// clean category, and the kept phrases print in first-seen order.
    @Test func fourOrMoreCategoriesKeepThreeWithFailuresFirst() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read, input: ["file_path": "/repo/A.swift"]),
            try makeCall("t1", name: "Task", kind: .task, input: ["description": "look"]),
            try makeCall("m1", name: "mcp__github__search", kind: .mcp),
            try makeCall("td1", name: "TodoWrite", kind: .todo, input: ["todos": []]),
            try makeCall("b1", name: "Bash", kind: .bash,
                         input: ["command": "ls"], status: "failed"),
            try makeCall("b2", name: "Bash", kind: .bash, input: ["command": "pwd"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .read, unit: .files, count: 1),
            .init(verb: .ranAgent, unit: .agents, count: 1),
            .init(verb: .ran, unit: .commands, count: 2, failed: 1),
        ])
    }

    // MARK: Official 13 categories (round27 §4.1)

    /// `web` has one fixed phrase: WebSearch and WebFetch share it.
    @Test func webSearchAndWebFetchShareTheWebCategory() throws {
        let calls = [
            try makeCall("w1", name: "WebSearch", kind: .search,
                         input: ["query": "swift"]),
            try makeCall("w2", name: "WebFetch", kind: .search,
                         input: ["url": "https://example.com"]),
            try makeCall("w3", name: "web_fetch", kind: .search,
                         input: ["url": "https://example.org"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .browsedWeb, unit: .none, count: 1),
        ])
    }

    /// `todo` has one fixed phrase whether the list was cleared or updated.
    @Test func emptyAndFilledTodosShareTheTodoCategory() throws {
        let calls = [
            try makeCall("td1", name: "TodoWrite", kind: .todo,
                         input: ["todos": []]),
            try makeCall("td2", name: "TodoWrite", kind: .todo,
                         input: ["todos": [["content": "ship it", "status": "pending"]]]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .updatedTodos, unit: .none, count: 1),
        ])
    }

    /// SendMessage is the official `sessionMessage` category, recognised by
    /// name because AA has no kind for it (the runtime may stamp `mcp`).
    @Test func sendMessageCallsUseTheSessionMessageCategory() throws {
        let calls = [
            try makeCall("s1", name: "SendMessage", kind: .mcp,
                         input: ["content": "hi"]),
            try makeCall("s2", name: "send_message", kind: .other,
                         input: ["content": "yo"]),
            try makeCall("s3", name: "SendMessage", kind: .mcp,
                         input: ["content": "hey"], status: "failed"),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .used, unit: .sessions, count: 3, failed: 1),
        ])
    }

    /// The connector publishes an `AskUserQuestion` tool row as an input
    /// request whose questions live in the flattened `questions` array (no
    /// flat `question` key). The row names the first question instead of
    /// reading a bare "Asked" (pp 2026-11-16).
    @Test func askUserQuestionNamesItsFirstQuestion() throws {
        let questions: [[String: Any]] = [["question": "Continue?", "header": "Step"]]
        // The connector's payload: `questions` flattened onto the content.
        let fromContent = try makeCall("q1", name: "AskUserQuestion", kind: .question,
                                       input: ["questions": questions],
                                       extraContent: ["kind": "input_request",
                                                      "questions": questions])
        let contentPlan = try #require(CodeToolLabelPlan.make(calls: [fromContent], cwd: nil))
        #expect(contentPlan.verb == .asked)
        #expect(contentPlan.target == "Continue?")

        // A row carrying the array only in its raw input still names it.
        let fromInput = try makeCall("q2", name: "AskUserQuestion", kind: .question,
                                     input: ["questions": questions])
        let inputPlan = try #require(CodeToolLabelPlan.make(calls: [fromInput], cwd: nil))
        #expect(inputPlan.target == "Continue?")

        // A flat `question` keeps its older, direct read.
        let flat = try makeCall("q3", name: "AskUserQuestion", kind: .question,
                                input: ["question": "Flat?"])
        let flatPlan = try #require(CodeToolLabelPlan.make(calls: [flat], cwd: nil))
        #expect(flatPlan.target == "Flat?")
    }

    /// AskUserQuestion has no category of its own; it counts as `other`.
    @Test func askUserQuestionJoinsTheOtherCategory() throws {
        let calls = [
            try makeCall("q1", name: "AskUserQuestion", kind: .question,
                         input: ["question": "Continue?"]),
            try makeCall("m1", name: "mcp__github__search", kind: .mcp),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .used, unit: .tools, count: 2),
        ])
    }

    /// A search tool that names neither Grep, Glob nor a web tool has no
    /// official category either, so it counts as `other`.
    @Test func unnamedSearchToolsJoinTheOtherCategory() throws {
        let calls = [
            try makeCall("s1", name: "Search", kind: .search,
                         input: ["query": "a"]),
            try makeCall("m1", name: "mcp__x__y", kind: .mcp),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .used, unit: .tools, count: 2),
        ])
    }

    /// Merged categories count once toward the cap: web + webfetch and both
    /// todo shapes are two groups here, so nothing is dropped.
    @Test func mergedCategoriesCountOnceTowardTheCap() throws {
        let calls = [
            try makeCall("w1", name: "WebSearch", kind: .search,
                         input: ["query": "swift"]),
            try makeCall("w2", name: "WebFetch", kind: .search,
                         input: ["url": "https://example.com"]),
            try makeCall("td1", name: "TodoWrite", kind: .todo,
                         input: ["todos": []]),
            try makeCall("td2", name: "TodoWrite", kind: .todo,
                         input: ["todos": [["content": "ship it", "status": "pending"]]]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .browsedWeb, unit: .none, count: 1),
            .init(verb: .updatedTodos, unit: .none, count: 1),
        ])
    }

    @Test func grepSpanUsesSearchedCodeSummary() throws {
        let calls = [
            try makeCall("g1", name: "Grep", kind: .search, input: ["pattern": "a"]),
            try makeCall("g2", name: "Grep", kind: .search, input: ["pattern": "b"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .searchedCode, unit: .none, count: 1),
        ])
    }

    @Test func emptyTodoCallIsClearedTodos() throws {
        let call = try makeCall("t1", name: "TodoWrite", kind: .todo,
                                input: ["todos": []])
        let plan = try #require(CodeToolLabelPlan.make(calls: [call], cwd: nil))
        #expect(plan.verb == .clearedTodos)
        #expect(plan.target == nil)
    }

    @Test func usedToolKeepsItsNameAsTarget() throws {
        let call = try makeCall("m1", name: "mcp__github__search", kind: .mcp)
        let plan = try #require(CodeToolLabelPlan.make(calls: [call], cwd: nil))
        #expect(plan.verb == .used)
        #expect(plan.target == "mcp__github__search")
    }

    @Test func writeCountsFiles() throws {
        let calls = [
            try makeCall("w1", name: "Write", kind: .write, input: ["file_path": "/repo/New1.swift"]),
            try makeCall("w2", name: "Write", kind: .write, input: ["file_path": "/repo/New2.swift"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .created, unit: .files, count: 2),
        ])
    }

    // MARK: Official Write kind (fileWriteKind)

    @Test func writeCreateResultUsesTheCreatedVerb() throws {
        let call = try makeCall("w1", name: "Write", kind: .write,
                                input: ["file_path": "/repo/A.swift"],
                                text: "File created successfully at: /repo/A.swift (file state is current in your context — no need to Read it back)")
        #expect(CodeToolLabelPlan.fileWriteKind(for: call) == .create)
        let plan = try #require(CodeToolLabelPlan.make(calls: [call], cwd: nil))
        #expect(plan.verb == .created)
        #expect(plan.target == "/repo/A.swift")
    }

    @Test func writeUpdateResultUsesTheUpdatedVerb() throws {
        let call = try makeCall("w1", name: "Write", kind: .write,
                                input: ["file_path": "/repo/A.swift"],
                                text: "The file /repo/A.swift has been updated successfully. (file state is current in your context — no need to Read it back)")
        #expect(CodeToolLabelPlan.fileWriteKind(for: call) == .update)
        let plan = try #require(CodeToolLabelPlan.make(calls: [call], cwd: nil))
        #expect(plan.verb == .updated)
        #expect(plan.target == "/repo/A.swift")
    }

    @Test func unknownWriteResultKeepsTheCreatedVerb() throws {
        let call = try makeCall("w1", name: "Write", kind: .write,
                                input: ["file_path": "/repo/A.swift"],
                                text: "No tool result was recorded in Claude history.")
        #expect(CodeToolLabelPlan.fileWriteKind(for: call) == nil)
        let plan = try #require(CodeToolLabelPlan.make(calls: [call], cwd: nil))
        #expect(plan.verb == .created)
    }

    /// Claude Code's Edit shares the "has been updated successfully"
    /// wording; it is not a fileWriteKind and its diff must keep counting.
    @Test func editWithUpdateWordingIsNotAnUpdateWrite() throws {
        let item: V2TimelineItem = try decode([
            "id": "e1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "input": ["file_path": "/repo/A.swift"],
                "text": "The file /repo/A.swift has been updated successfully.",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1,
                    "lines": ["-old", "+new"],
                ]],
            ],
            "source": ["itemId": "e1"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "e1",
        ])
        let call = CodeToolCall(item: item, kind: .edit)
        #expect(CodeToolLabelPlan.fileWriteKind(for: call) == nil)
        #expect(CodeToolLabelPlan.diffStat(for: [call])
            == CodeDiffStat(added: 1, removed: 1))
    }

    /// Official `0x10288fa10` skips an update write but keeps counting the
    /// other calls; the update write's own patch must not reach the badge.
    @Test func diffBadgeSkipsUpdateWriteButKeepsTheEdit() throws {
        let writeItem: V2TimelineItem = try decode([
            "id": "w1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Write",
                "input": ["file_path": "/repo/A.swift"],
                "text": "The file /repo/A.swift has been updated successfully. (file state is current in your context — no need to Read it back)",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1,
                    "lines": ["-old", "+new"],
                ]],
            ],
            "source": ["itemId": "w1"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "w1",
        ])
        let editItem: V2TimelineItem = try decode([
            "id": "e1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 3,
                    "lines": ["-c", "+d", "+e"],
                ]],
            ],
            "source": ["itemId": "e1"],
            "orderSeq": 2, "revision": 1, "updatedSeq": 1, "contentHash": "e1",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [
            CodeToolCall(item: writeItem, kind: .write),
            CodeToolCall(item: editItem, kind: .edit),
        ]) == CodeDiffStat(added: 2, removed: 1))
    }

    /// A create write is not skipped: its patch is a real diff and is summed
    /// with its siblings.
    @Test func diffBadgeCountsCreateWriteWithTheEdit() throws {
        let writeItem: V2TimelineItem = try decode([
            "id": "w1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Write",
                "input": ["file_path": "/repo/B.swift"],
                "text": "File created successfully at: /repo/B.swift (file state is current in your context — no need to Read it back)",
                "structuredPatch": [[
                    "oldStart": 0, "oldLines": 0, "newStart": 1, "newLines": 2,
                    "lines": ["+a", "+b"],
                ]],
            ],
            "source": ["itemId": "w1"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "w1",
        ])
        let editItem: V2TimelineItem = try decode([
            "id": "e1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1,
                    "lines": ["-c", "+d"],
                ]],
            ],
            "source": ["itemId": "e1"],
            "orderSeq": 2, "revision": 1, "updatedSeq": 1, "contentHash": "e1",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [
            CodeToolCall(item: writeItem, kind: .write),
            CodeToolCall(item: editItem, kind: .edit),
        ]) == CodeDiffStat(added: 3, removed: 1))
    }

    // MARK: Diff badge counts

    @Test func diffBadgeCountsStructuredPatchLines() throws {
        let item: V2TimelineItem = try decode([
            "id": "e1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 2, "newStart": 1, "newLines": 3,
                    "lines": [" a", "-b", "+c", "+d"],
                ]],
            ],
            "source": ["itemId": "e1"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "e1",
        ])
        let call = CodeToolCall(item: item, kind: .edit)
        #expect(CodeToolLabelPlan.diffStat(for: [call])
            == CodeDiffStat(added: 2, removed: 1))
    }

    @Test func diffBadgeCountsBareChangeDiff() throws {
        let item: V2TimelineItem = try decode([
            "id": "e2", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "changes": [[
                    "path": "a.swift", "action": "update",
                    "diff": "--- a.swift\n+++ a.swift\n@@\n-let a = 1\n+let a = 2\n",
                ]],
            ],
            "source": ["itemId": "e2"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "e2",
        ])
        let call = CodeToolCall(item: item, kind: .edit)
        #expect(CodeToolLabelPlan.diffStat(for: [call])
            == CodeDiffStat(added: 1, removed: 1))
    }

    /// `0x10288fa10`: a summed stat of +0 −0 draws no badge.
    @Test func diffBadgeHidesAnAllZeroStat() throws {
        let item: V2TimelineItem = try decode([
            "id": "e0", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "output": ["lineStat": ["addedLineCount": 0, "removedLineCount": 0]],
            ],
            "source": ["itemId": "e0"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "e0",
        ])
        let call = CodeToolCall(item: item, kind: .edit)
        #expect(CodeToolLabelPlan.diffStat(for: [call]) == nil)
    }

    /// The connector's normalized `lineStat` carries a verdict, not just
    /// numbers: `skipped` (failed / Write-update) contributes nothing, and
    /// `uncounted` must not fall through to prefix-counting the raw diff.
    @Test func diffBadgeHonorsTheConnectorVerdict() throws {
        let skipped: V2TimelineItem = try decode([
            "id": "s1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "lineStat": ["skipped": true],
                "changes": [["path": "a.swift", "action": "update",
                             "diff": "-old\n+new"]],
            ],
            "source": ["itemId": "s1"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "s1",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [CodeToolCall(item: skipped, kind: .edit)]) == nil)

        let uncounted: V2TimelineItem = try decode([
            "id": "u1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "lineStat": ["uncounted": true],
                "changes": [["path": "a.swift", "action": "update",
                             "diff": "-old\n+new"]],
            ],
            "source": ["itemId": "u1"],
            "orderSeq": 2, "revision": 1, "updatedSeq": 2, "contentHash": "u1",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [CodeToolCall(item: uncounted, kind: .edit)]) == nil)
    }

    /// Device report 2026-11-03: a created file's body can begin lines with
    /// `-`/`+` (Markdown bullets, front matter). `_file_diff` puts the whole
    /// file into `changes[].diff`, so those lines are additions, not removals.
    @Test func diffBadgeCountsCreatedFileBodyAsAdditions() throws {
        let item: V2TimelineItem = try decode([
            "id": "w1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Write",
                "text": "File created successfully at: /repo/NOTES.md",
                "changes": [[
                    "path": "/repo/NOTES.md", "action": "add",
                    "diff": "# Title\n\n- one\n- two\n---\n",
                ]],
            ],
            "source": ["itemId": "w1"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "w1",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [CodeToolCall(item: item, kind: .write)])
            == CodeDiffStat(added: 5, removed: 0))
    }

    /// Content without any `-`/`+` body line still earns its +N badge; the old
    /// prefix scan found nothing and suppressed the indicator entirely.
    @Test func diffBadgeCountsCreatedFileWithoutPrefixes() throws {
        let item: V2TimelineItem = try decode([
            "id": "w2", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Write",
                "text": "File created successfully at: /repo/state.json",
                "changes": [["path": "/repo/state.json", "action": "add",
                             "diff": "{\n  \"a\": 1\n}\n"]],
            ],
            "source": ["itemId": "w2"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "w2",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [CodeToolCall(item: item, kind: .write)])
            == CodeDiffStat(added: 3, removed: 0))
    }

    /// A created path that really carries a patch keeps prefix counting.
    @Test func diffBadgeKeepsPrefixCountingForDeclaredCreatePatch() throws {
        let item: V2TimelineItem = try decode([
            "id": "w3", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Write",
                "text": "File created successfully at: /repo/a.swift",
                "changes": [[
                    "path": "/repo/a.swift", "action": "add",
                    "diff": "--- a.swift\n+++ a.swift\n@@ -0,0 +1 @@\n-let a = 1\n+let a = 2\n",
                ]],
            ],
            "source": ["itemId": "w3"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "w3",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [CodeToolCall(item: item, kind: .write)])
            == CodeDiffStat(added: 1, removed: 1))
    }

    // MARK: Official failure counts and target rule

    /// `0x10288e3c0`: each category's `failed` is the number of distinct
    /// keys whose status is failed, using the same key as `count`.
    @Test func failedCallsAreCountedPerCategory() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"], status: "failed"),
            try makeCall("r2", name: "Read", kind: .read,
                         input: ["file_path": "/repo/B.swift"]),
            try makeCall("b1", name: "Bash", kind: .bash,
                         input: ["command": "ls"], status: "failed"),
            try makeCall("b2", name: "Bash", kind: .bash,
                         input: ["command": "pwd"], status: "failed"),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .read, unit: .files, count: 2, failed: 1),
            // Both commands failed, so the category carries the `whole` mark
            // instead of the written suffix (round21 §1.11).
            .init(verb: .ran, unit: .commands, count: 2, failed: 2, whole: true),
        ])
    }

    @Test func repeatedFailedReadOfOneFileCountsOnce() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"], status: "failed"),
            try makeCall("r2", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"], status: "failed"),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == .read)
        #expect(plan.target == "/repo/A.swift")
        #expect(plan.failed == 2)
        #expect(plan.total == 2)
    }

    /// round21 §1.11: `whole` means every distinct entry in the category
    /// failed. A partial failure keeps a real suffix count; a fixed phrase
    /// ("Searched code") still compares against the category's distinct
    /// calls, not its displayed count of 1.
    @Test func allFailedCategoriesCarryTheWholeMark() throws {
        let allFailed = [
            try makeCall("r1", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"], status: "failed"),
            try makeCall("r2", name: "Read", kind: .read,
                         input: ["file_path": "/repo/B.swift"], status: "failed"),
        ]
        let wholePlan = try #require(CodeToolLabelPlan.make(calls: allFailed, cwd: nil))
        #expect(wholePlan.phrases == [
            .init(verb: .read, unit: .files, count: 2, failed: 2, whole: true),
        ])

        let partial = [
            try makeCall("r1", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"], status: "failed"),
            try makeCall("r2", name: "Read", kind: .read,
                         input: ["file_path": "/repo/B.swift"]),
        ]
        let partialPlan = try #require(CodeToolLabelPlan.make(calls: partial, cwd: nil))
        #expect(partialPlan.phrases == [
            .init(verb: .read, unit: .files, count: 2, failed: 1),
        ])

        let failedGreps = [
            try makeCall("g1", name: "Grep", kind: .search,
                         input: ["pattern": "a"], status: "failed"),
            try makeCall("g2", name: "Grep", kind: .search,
                         input: ["pattern": "b"], status: "failed"),
        ]
        let grepPlan = try #require(CodeToolLabelPlan.make(calls: failedGreps, cwd: nil))
        #expect(grepPlan.phrases == [
            .init(verb: .searchedCode, unit: .none, count: 1, failed: 2, whole: true),
        ])
    }

    /// The failed count inside a file category deduplicates by path, the same
    /// key `count` uses (`0x10288e3c0`).
    @Test func failedFilesDedupeByPathInTheSummary() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"], status: "failed"),
            try makeCall("r2", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"], status: "failed"),
            try makeCall("r3", name: "Read", kind: .read,
                         input: ["file_path": "/repo/B.swift"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.phrases == [
            .init(verb: .read, unit: .files, count: 2, failed: 1),
        ])
    }

    /// AA's current single-target predicate is target equality, whatever the
    /// tool; the official 1023 predicate is undecoded (round27 A3). Two Bash
    /// calls with the same command therefore keep the single-call shape.
    @Test func sameCommandBashSpanKeepsTheSingleTargetShape() throws {
        let calls = [
            try makeCall("b1", name: "Bash", kind: .bash, input: ["command": "git status"]),
            try makeCall("b2", name: "Bash", kind: .bash, input: ["command": "git status"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == .ran)
        #expect(plan.target == "git status")
        #expect(plan.phrases.isEmpty)
    }

    /// Kept as a regression pin for the status quo the round28 work must
    /// revisit: different tools on one target stay a single-target row.
    @Test func differentToolsOnOneTargetKeepTheSingleTargetShape() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"]),
            try makeCall("e1", name: "Edit", kind: .edit,
                         input: ["file_path": "/repo/A.swift"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == .read)
        #expect(plan.target == "/repo/A.swift")
        #expect(plan.phrases.isEmpty)
    }

    @Test func differentTargetsFallBackToTheSummary() throws {
        let calls = [
            try makeCall("r1", name: "Read", kind: .read,
                         input: ["file_path": "/repo/A.swift"]),
            try makeCall("e1", name: "Edit", kind: .edit,
                         input: ["file_path": "/repo/B.swift"]),
        ]
        let plan = try #require(CodeToolLabelPlan.make(calls: calls, cwd: nil))
        #expect(plan.verb == nil)
        #expect(plan.phrases == [
            .init(verb: .read, unit: .files, count: 1),
            .init(verb: .edited, unit: .files, count: 1),
        ])
    }

    /// `0x10288fa10`: a call that is neither a diff nor failed makes the
    /// whole span show no badge.
    @Test func diffBadgeIgnoresMixWithNonDiffCalls() throws {
        let read = try makeCall("r1", name: "Read", kind: .read,
                                input: ["file_path": "/repo/A.swift"])
        let editItem: V2TimelineItem = try decode([
            "id": "e1", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1,
                    "lines": ["-old", "+new"],
                ]],
            ],
            "source": ["itemId": "e1"],
            "orderSeq": 2, "revision": 1, "updatedSeq": 1, "contentHash": "e1",
        ])
        let edit = CodeToolCall(item: editItem, kind: .edit)
        #expect(CodeToolLabelPlan.diffStat(for: [read, edit]) == nil)
    }

    @Test func diffBadgeSkipsFailedEdit() throws {
        let item: V2TimelineItem = try decode([
            "id": "e3", "sessionId": "session", "type": "tool", "status": "failed",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1,
                    "lines": ["-old", "+new"],
                ]],
            ],
            "source": ["itemId": "e3"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "e3",
        ])
        let call = CodeToolCall(item: item, kind: .edit)
        #expect(CodeToolLabelPlan.diffStat(for: [call]) == nil)
    }

    @Test func diffBadgeSumsOnlyTheSettledCalls() throws {
        let failedItem: V2TimelineItem = try decode([
            "id": "e4", "sessionId": "session", "type": "tool", "status": "failed",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1,
                    "lines": ["-a", "+b"],
                ]],
            ],
            "source": ["itemId": "e4"],
            "orderSeq": 1, "revision": 1, "updatedSeq": 1, "contentHash": "e4",
        ])
        let doneItem: V2TimelineItem = try decode([
            "id": "e5", "sessionId": "session", "type": "tool", "status": "done",
            "content": [
                "kind": "file_change", "toolName": "Edit",
                "structuredPatch": [[
                    "oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 3,
                    "lines": ["-c", "+d", "+e"],
                ]],
            ],
            "source": ["itemId": "e5"],
            "orderSeq": 2, "revision": 1, "updatedSeq": 1, "contentHash": "e5",
        ])
        #expect(CodeToolLabelPlan.diffStat(for: [
            CodeToolCall(item: failedItem, kind: .edit),
            CodeToolCall(item: doneItem, kind: .edit),
        ]) == CodeDiffStat(added: 2, removed: 1))
    }

    // MARK: String catalog (`Localizable.xcstrings`)

    /// The official failed suffix is `ccr_summary_failed_count`
    /// (`(%lld failed)` / `（%lld 项失败）`, zh full-width with no space), the
    /// separator is the hard-coded `", "` (`0x103140514`), and the session
    /// message phrases are `ccr_summary_session_message_*` (round27 §4.2).
    /// The row lives in the app target, so these values are asserted from the
    /// catalog data.
    @Test func summaryCatalogCarriesTheOfficialSeparatorAndFailedSuffix() throws {
        let catalog = try stringCatalog()
        #expect(catalog["ccr_summary_separator"]?["en"] == ", ")
        #expect(catalog["ccr_summary_separator"]?["zh-Hans"] == ", ")

        let en = try #require(catalog["ccr_summary_failed_count"]?["en"])
        let zh = try #require(catalog["ccr_summary_failed_count"]?["zh-Hans"])
        #expect(en == " (%lld failed)")
        #expect(zh == "（%lld 项失败）")
        // The suffix is inline per category: "<phrase> (N failed)".
        #expect("Read 2 files" + String(format: en, 2) == "Read 2 files (2 failed)")
        #expect("读取了 2 个文件" + String(format: zh, 2) == "读取了 2 个文件（2 项失败）")

        // The row's current key must keep the same wording until it moves to
        // the official key.
        #expect(catalog["(%lld failed)"]?["en"] == en)
        #expect(catalog["(%lld failed)"]?["zh-Hans"] == zh)

        // Official `sessionMessage` (round27 §4.2).
        let sessionOne = try #require(catalog["ccr_summary_session_message_one"]?["en"])
        let sessionOther = try #require(catalog["ccr_summary_session_message_other"]?["en"])
        #expect(sessionOne == "Messaged another session")
        #expect(sessionOther == "Messaged %lld other sessions")
        #expect(String(format: sessionOther, 3) == "Messaged 3 other sessions")
        let sessionOtherZH = try #require(catalog["ccr_summary_session_message_other"]?["zh-Hans"])
        #expect(sessionOtherZH == "已向其他 %lld 个会话发送消息")
        #expect(String(format: sessionOtherZH, 3) == "已向其他 3 个会话发送消息")
    }
}

private enum CatalogError: Error {
    case notFound
    case unreadable
}

/// Reads `Localizable.xcstrings` as key → language → value. ClientCore
/// excludes the app's Resources, so `String(localized:)` cannot resolve these
/// keys in tests; the catalog is read from the repo instead.
private func stringCatalog() throws -> [String: [String: String]] {
    let relative = "Agents Anywhere/Agents Anywhere/Resources/Localization/Localizable.xcstrings"
    var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    var catalogURL: URL?
    for _ in 0..<6 {
        let candidate = directory.appendingPathComponent(relative)
        if FileManager.default.fileExists(atPath: candidate.path) {
            catalogURL = candidate
            break
        }
        directory = directory.deletingLastPathComponent()
    }
    guard let catalogURL else { throw CatalogError.notFound }
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL))
    guard let root = object as? [String: Any],
          let strings = root["strings"] as? [String: Any] else {
        throw CatalogError.unreadable
    }
    var values: [String: [String: String]] = [:]
    for (key, entry) in strings {
        guard let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any] else {
            continue
        }
        var byLanguage: [String: String] = [:]
        for (language, localization) in localizations {
            guard let unit = (localization as? [String: Any])?["stringUnit"] as? [String: Any],
                  let value = unit["value"] as? String else { continue }
            byLanguage[language] = value
        }
        values[key] = byLanguage
    }
    return values
}

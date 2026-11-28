import Foundation
import Testing
@testable import ClientCore

@Suite("Perf run support")
struct PerfRunSupportTests {
    @Test("run begin and end parse from the custom scheme")
    func parseRun() {
        let begin = PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/run/begin?run=20261128-01")!
        )
        #expect(begin == .runBegin(runId: "20261128-01", sessionId: nil))
        let withSession = PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/run/begin?run=r1&session=sess_abc")!
        )
        #expect(withSession == .runBegin(runId: "r1", sessionId: "sess_abc"))
        let end = PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/run/end?run=20261128-01")!
        )
        #expect(end == .runEnd(runId: "20261128-01"))
    }

    @Test("scenario markers parse and require a name")
    func parseScenario() {
        let begin = PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/scenario/begin?name=scroll_long")!
        )
        #expect(begin == .scenarioBegin(name: "scroll_long"))
        #expect(PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/scenario/begin")!
        ) == nil)
    }

    @Test("open selects a fixture session")
    func parseOpen() {
        let command = PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/open?session=sess_fixture")!
        )
        #expect(command == .open(sessionId: "sess_fixture"))
        #expect(PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/open")!
        ) == nil)
    }

    @Test("config carries an optional Perf Lab session")
    func parseConfig() {
        let set = PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/config?session=sess_abc")!
        )
        #expect(set == .config(sessionId: "sess_abc"))
        let clear = PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/config")!
        )
        #expect(clear == .config(sessionId: nil))
    }

    @Test("foreign schemes and hosts are ignored")
    func rejectForeignURLs() {
        #expect(PerfRunCommand.parse(
            URL(string: "https://perf/run/begin?run=x")!
        ) == nil)
        #expect(PerfRunCommand.parse(
            URL(string: "agents-anywhere://other/run/begin?run=x")!
        ) == nil)
        #expect(PerfRunCommand.parse(
            URL(string: "agents-anywhere://perf/run/begin")!
        ) == nil)
    }

    @Test("run ids cannot escape the perf directory")
    func safeRunId() {
        let sanitized = PerfRunPaths.safeRunId("../../etc/passwd")
        #expect(!sanitized.contains("/"))
        #expect(!sanitized.contains(".."))
        #expect(PerfRunPaths.safeRunId("") == "run")
        let url = PerfRunPaths.fileURL(
            runId: "../../etc/passwd",
            directory: URL(fileURLWithPath: "/tmp/perf")
        )
        #expect(url.path.hasPrefix("/tmp/perf/"))
    }

    @Test("a steady 120 Hz feed reports no hitch")
    func steadyWindow() {
        var window = PerfFrameWindow()
        window.begin(at: 0)
        var snapshots: [PerfFrameWindow.Snapshot] = []
        var timestamp = 0.0
        for _ in 0..<130 {
            timestamp += 1.0 / 120.0
            if let snapshot = window.record(
                timestamp: timestamp,
                hitchThreshold: 2.0 / 120.0
            ) {
                snapshots.append(snapshot)
            }
        }
        #expect(snapshots.count == 1)
        #expect(snapshots.first?.hitches == 0)
        #expect((snapshots.first?.frames ?? 0) >= 115)
        #expect((snapshots.first?.fps ?? 0) > 110)
    }

    @Test("a long frame gap counts as a hitch and records where it began")
    func hitchWindow() {
        var window = PerfFrameWindow()
        window.begin(at: 0)
        _ = window.record(timestamp: 0.008, hitchThreshold: 2.0 / 120.0)
        let snapshot = window.record(
            timestamp: 1.108,
            hitchThreshold: 2.0 / 120.0
        )
        #expect(snapshot?.hitches == 1)
        #expect((snapshot?.worstMs ?? 0) > 100)
        #expect((snapshot?.worstAtMs ?? 0) >= 1000)
    }

    @Test("flush emits a short tail window once")
    func flushTail() {
        var window = PerfFrameWindow()
        window.begin(at: 0)
        _ = window.record(timestamp: 0.1, hitchThreshold: 2.0 / 120.0)
        let tail = window.flush(at: 0.5)
        #expect(tail?.frames == 1)
        #expect((tail?.elapsedMs ?? 0) > 400)
        #expect(window.flush(at: 0.6) == nil)
    }

    @Test("event lines are one JSON object plus newline")
    func jsonLine() throws {
        let data = try #require(PerfJSON.line(["kind": "perf.frame", "n": 3]))
        #expect(data.last == 0x0A)
        let object = try JSONSerialization.jsonObject(
            with: Data(data.dropLast())
        ) as? [String: Any]
        #expect(object?["kind"] as? String == "perf.frame")
        #expect(object?["n"] as? Int == 3)
    }

    @Test("cleanup removes only old perf files")
    func cleanupOnlyPerfFiles() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("aa-perf-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let old = directory.appendingPathComponent("perf-old.jsonl")
        let fresh = directory.appendingPathComponent("perf-new.jsonl")
        let other = directory.appendingPathComponent("keep.txt")
        fileManager.createFile(atPath: old.path, contents: Data("{}".utf8))
        fileManager.createFile(atPath: fresh.path, contents: Data("{}".utf8))
        fileManager.createFile(atPath: other.path, contents: Data("x".utf8))
        let now = Date()
        try fileManager.setAttributes(
            [.modificationDate: now.addingTimeInterval(-9 * 24 * 60 * 60)],
            ofItemAtPath: old.path
        )
        try fileManager.setAttributes(
            [.modificationDate: now],
            ofItemAtPath: fresh.path
        )

        PerfRunPaths.cleanup(
            directory: directory,
            now: now,
            olderThan: 7,
            keepLatest: 20
        )

        #expect(!fileManager.fileExists(atPath: old.path))
        #expect(fileManager.fileExists(atPath: fresh.path))
        #expect(fileManager.fileExists(atPath: other.path))
    }
}

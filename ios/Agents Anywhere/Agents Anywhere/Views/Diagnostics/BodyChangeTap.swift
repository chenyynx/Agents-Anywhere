import Foundation
import QuartzCore

/// Names *which input* re-ran a shell body, from SwiftUI itself.
///
/// The hand-written `shell.body.cause` probe can only compare inputs it
/// lists, and listing an input means reading it, which adds the dependency it
/// was meant to observe (b1894). b1895 still showed shell passes with
/// `cause=none` on every tab switch and `sidebar` on drawer commits. SwiftUI's
/// `_printChanges()` prints the changed dependency (`@self`, `_panes`,
/// `\AppState.sessions`, …) to stdout without reading anything; this tap
/// tees stdout through a pipe, keeps the recent "changed" lines with their
/// time, and `TabSwitchProbe` attaches the ones inside its window
/// (`body.changes`).
nonisolated final class BodyChangeTap: @unchecked Sendable {
    static let shared = BodyChangeTap()

    private let lock = NSLock()
    private var lines: [(at: CFTimeInterval, text: String)] = []
    private var started = false

    private init() {}

    /// Once, at launch. Idempotent.
    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        let original = dup(STDOUT_FILENO)
        guard original >= 0 else { return }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { close(original); return }
        // `print` buffers fully once stdout is a pipe; line-buffer it so each
        // line arrives with the time it was printed.
        setvbuf(stdout, nil, _IOLBF, 0)
        guard dup2(fds[1], STDOUT_FILENO) >= 0 else { return }
        close(fds[1])
        let readEnd = fds[0]
        let thread = Thread { [weak self] in
            let capacity = 4096
            var buffer = [UInt8](repeating: 0, count: capacity)
            var pending = Data()
            while true {
                let n = read(readEnd, &buffer, capacity)
                if n <= 0 { break }
                // Tee: the console keeps everything it had.
                _ = buffer.withUnsafeBytes { write(original, $0.baseAddress, n) }
                pending.append(contentsOf: buffer[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    let lineData = pending[pending.startIndex..<nl]
                    pending.removeSubrange(pending.startIndex...nl)
                    guard let text = String(data: lineData, encoding: .utf8),
                          text.contains("changed") else { continue }
                    self?.append(text)
                }
            }
        }
        thread.name = "aa.body-change-tap"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func append(_ text: String) {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        lines.append((now, String(text.prefix(200))))
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
    }

    /// The distinct change lines printed since `since`, with counts, most
    /// frequent first.
    func summary(since: CFTimeInterval) -> String {
        lock.lock()
        let window = lines.filter { $0.at >= since }.map(\.text)
        lock.unlock()
        var counts: [String: Int] = [:]
        var order: [String] = []
        for text in window {
            if counts[text] == nil { order.append(text) }
            counts[text, default: 0] += 1
        }
        let joined = order
            .sorted { counts[$0, default: 0] > counts[$1, default: 0] }
            .map { "\(counts[$0, default: 0])× \($0)" }
            .joined(separator: " | ")
        return String(joined.prefix(1500))
    }
}

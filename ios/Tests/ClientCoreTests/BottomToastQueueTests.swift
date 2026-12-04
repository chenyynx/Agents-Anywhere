import Testing
@testable import ClientCore

@Suite struct BottomToastQueueTests {
    @Test func aPostShowsTheToastForTwoSeconds() {
        var queue = BottomToastQueue()
        let result = queue.post(.messageCopied, now: 100)

        #expect(result.isNew)
        #expect(queue.current?.kind == .messageCopied)
        #expect(result.entry.expiresAt == 100 + BottomToastQueue.displayDuration)

        #expect(!queue.expire(now: 101.9))
        #expect(queue.current != nil)
        #expect(queue.expire(now: 102))
        #expect(queue.current == nil)
        // Nothing left to expire.
        #expect(!queue.expire(now: 103))
    }

    /// Copying again while the toast is up keeps one toast (same serial, so
    /// the view does not re-animate it) and restarts its two seconds.
    @Test func theSameToastIsDeduplicatedAndItsTimerRestarts() {
        var queue = BottomToastQueue()
        let first = queue.post(.messageCopied, now: 100)
        let second = queue.post(.messageCopied, now: 101.5)

        #expect(!second.isNew)
        #expect(second.entry.serial == first.entry.serial)
        #expect(second.entry.expiresAt == 103.5)
        #expect(!queue.expire(now: 102.5))
        #expect(queue.expire(now: 103.5))
    }

    @Test func aDifferentToastReplacesTheCurrentOne() {
        var queue = BottomToastQueue()
        let first = queue.post(.messageCopied, now: 100)
        let second = queue.post(.sessionIDCopied, now: 100.5)

        #expect(second.isNew)
        #expect(second.entry.serial != first.entry.serial)
        #expect(queue.current?.kind == .sessionIDCopied)
    }

    /// The same kind after the old toast timed out is a new toast.
    @Test func theSameToastAfterExpiryIsNew() {
        var queue = BottomToastQueue()
        let first = queue.post(.messageCopied, now: 100)
        let again = queue.post(.messageCopied, now: 105)

        #expect(again.isNew)
        #expect(again.entry.serial != first.entry.serial)
    }

    /// The expiry timer's fallback: after a device sleep the uptime clock can
    /// lag the sleep clock, so the timer clears the entry it scheduled even
    /// before `expiresAt` on uptime.
    @Test func clearIfCurrentClearsTheScheduledEntry() {
        var queue = BottomToastQueue()
        let posted = queue.post(.messageCopied, now: 100)

        #expect(!queue.expire(now: 100.5))
        #expect(queue.clear(ifCurrent: posted.entry))
        #expect(queue.current == nil)
        #expect(!queue.clear(ifCurrent: posted.entry))
    }

    /// A stale timer never clears a newer toast: neither a refresh of the
    /// same toast (new deadline) nor a replacement (new serial).
    @Test func clearIfCurrentIgnoresARefreshedOrReplacedToast() {
        var queue = BottomToastQueue()
        let first = queue.post(.messageCopied, now: 100)
        let refreshed = queue.post(.messageCopied, now: 101)

        #expect(!queue.clear(ifCurrent: first.entry))
        #expect(queue.current == refreshed.entry)

        let replaced = queue.post(.sessionIDCopied, now: 101.5)
        #expect(!queue.clear(ifCurrent: refreshed.entry))
        #expect(queue.current == replaced.entry)
        #expect(queue.clear(ifCurrent: replaced.entry))
    }

    @Test func dismissClearsTheSlot() {
        var queue = BottomToastQueue()
        _ = queue.post(.messageCopied, now: 100)
        queue.dismiss()
        #expect(queue.current == nil)
    }

    /// A toast that carries a sentence (a command result, a routed notice)
    /// stays 4 s; the same text again refreshes it, different text replaces it.
    @Test func aTextToastStaysLongerAndDedupesOnItsText() {
        var queue = BottomToastQueue()
        let first = queue.post(.commandSucceeded(title: "指令已完成。", detail: nil), now: 100)
        #expect(first.entry.expiresAt == 100 + BottomToastQueue.textDisplayDuration)
        #expect(!queue.expire(now: 103.9))

        let again = queue.post(.commandSucceeded(title: "指令已完成。", detail: nil), now: 101)
        #expect(!again.isNew)
        #expect(again.entry.serial == first.entry.serial)

        let other = queue.post(.commandSucceeded(title: "已切换到 Model B", detail: nil), now: 101.5)
        #expect(other.isNew)
        #expect(queue.current?.kind == .commandSucceeded(title: "已切换到 Model B", detail: nil))
    }

    /// A scoped host's toast is its own entry: the same kind for another host
    /// is a new toast, and dismissing one host leaves another host's toast.
    @Test func scopedHostsKeepTheirOwnToast() {
        var queue = BottomToastQueue()
        let kind = BottomToastKind.notice(title: "上传失败", detail: "网络已断开", isFailure: true)
        let scoped = queue.post(kind, host: "router-a", now: 100)
        #expect(scoped.entry.host == "router-a")

        let otherHost = queue.post(kind, host: "router-b", now: 100.5)
        #expect(otherHost.isNew)
        #expect(!queue.dismiss(host: "router-a"))
        #expect(queue.current?.host == "router-b")
        #expect(!queue.dismiss(host: nil))
        #expect(queue.dismiss(host: "router-b"))
        #expect(queue.current == nil)
    }
}

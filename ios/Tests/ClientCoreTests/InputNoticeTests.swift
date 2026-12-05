import Foundation
import Testing
@testable import ClientCore

/// The composer's single notice slot: every source maps to one kind, the
/// slot shows exactly one notice by the redesign's priority, and a dismissal
/// reveals the next one without reviving itself on identical copy.
@Suite @MainActor struct InputNoticeTests {
    private func failure(_ kind: V2ClientFailure.Kind, _ message: String = "m", code: String? = nil) -> V2ClientFailure {
        V2ClientFailure(kind: kind, message: message, code: code)
    }

    private func notice(_ kind: InputNoticeKind, id: String? = nil, title: String = "t") -> InputNotice {
        InputNotice(id: id ?? "src-\(kind.rawValue)", kind: kind, tier: kind.defaultTier,
                    title: title, detail: "d", action: nil, isDismissible: true)
    }

    @Test func thePriorityOrderMatchesTheRedesign() {
        let order: [InputNoticeKind] = [.sessionFailure, .networkOffline, .deviceOffline, .needsSignIn,
                                        .sendRejected, .commandFailed, .rateLimited, .needsUpgrade,
                                        .unsavedWork, .general, .notification]
        #expect(InputNoticeKind.allCases == order)
        #expect(order.map(\.rank) == order.map(\.rank).sorted())
    }

    @Test func theSlotShowsOnlyTheHighestPriorityNotice() {
        let slot = InputNoticeSlot()
        let candidates = [notice(.unsavedWork), notice(.commandFailed), notice(.deviceOffline), notice(.notification)]
        #expect(slot.current(from: candidates)?.kind == .deviceOffline)
        #expect(slot.waitingCount(in: candidates) == 3)
        #expect(slot.current(from: []) == nil)
    }

    @Test func aTieKeepsTheEarlierCandidate() {
        let slot = InputNoticeSlot()
        let first = notice(.general, id: "browser")
        let second = notice(.general, id: "download")
        #expect(slot.current(from: [first, second])?.id == "browser")
    }

    @Test func dismissingRevealsTheNextAndStaysDismissedForTheSameCopy() {
        var slot = InputNoticeSlot()
        let session = notice(.sessionFailure, id: "session")
        let command = notice(.commandFailed, id: "command")
        slot.dismiss(session)
        #expect(slot.current(from: [session, command])?.id == "command")
        // The same copy observed again stays closed.
        slot.prune(keeping: [session, command])
        #expect(slot.current(from: [session, command])?.id == "command")
        // Changed copy is a new notice.
        let changed = notice(.sessionFailure, id: "session", title: "other")
        #expect(slot.current(from: [changed, command])?.id == "session")
    }

    @Test func aDismissalIsForgottenOnceItsNoticeLeaves() {
        var slot = InputNoticeSlot()
        let session = notice(.sessionFailure, id: "session")
        slot.dismiss(session)
        slot.prune(keeping: [])
        #expect(slot.dismissed.isEmpty)
        #expect(slot.current(from: [session])?.id == "session")
    }

    @Test func aNonDismissibleNoticeCannotBeClosed() {
        var slot = InputNoticeSlot()
        let fixed = InputNotice(id: "x", kind: .needsUpgrade, tier: .standard, title: "t", detail: "",
                                action: nil, isDismissible: false)
        slot.dismiss(fixed)
        #expect(slot.current(from: [fixed])?.id == "x")
        #expect(fixed.isExpandable == false)
    }

    @Test func storeSourcesMapToTheirKinds() {
        #expect(InputNoticeSources.kind(source: "session", failure: failure(.transient)) == .sessionFailure)
        #expect(InputNoticeSources.kind(source: "opening", failure: failure(.unavailable)) == .sessionFailure)
        #expect(InputNoticeSources.kind(source: "session", failure: failure(.authentication)) == .needsSignIn)
        #expect(InputNoticeSources.kind(source: "operation", failure: failure(.rejected)) == .sendRejected)
        #expect(InputNoticeSources.kind(source: "command", failure: failure(.rejected)) == .commandFailed)
        #expect(InputNoticeSources.kind(source: "command", failure: failure(.rejected, code: "quota_exceeded")) == .rateLimited)
        #expect(InputNoticeSources.kind(source: "session", failure: failure(.rejected, code: "upgrade_required")) == .needsUpgrade)
        #expect(InputNoticeSources.kind(source: "account", failure: failure(.rejected)) == .general)
        #expect(InputNoticeSources.kind(source: "notif:n1", failure: nil) == .notification)
    }

    /// The self-heal acknowledgement stays silent; the runtime's reason stays
    /// in the slot (the timeline's interrupted card cannot show it), ranked
    /// as a general notice below a session failure.
    @Test func selfHealIsSilencedButTheRuntimeReasonKeepsItsNotice() throws {
        let store = ChatToastStore()
        store.update(source: "session", failure: failure(.transient, "lost"), canRetry: true)
        store.update(source: "sync-recovery", failure: failure(.transient, "healed"), title: "同步已自动恢复")
        store.update(source: "runtime", notice: ChatRuntimeErrorNotice.make(
            for: V2RuntimeError(code: "claude_process_retired", message: "wire text", params: nil)))
        let candidates = InputNoticeSources.candidates(store: store)
        #expect(candidates.map(\.id) == ["session", "runtime"])
        let runtime = try #require(candidates.last)
        #expect(runtime.kind == .general)
        #expect(runtime.title == "任务已中断")
        #expect(!runtime.detail.isEmpty)
        #expect(InputNoticeSlot().current(from: candidates)?.id == "session")
        #expect(InputNoticeSources.candidates(store: store, silencesSelfHeal: false).map(\.id)
            == ["session", "sync-recovery", "runtime"])
    }

    /// A success that fell back from the bottom toast is information: the
    /// slot must not play the warning cue the old success toast never had.
    @Test func successFallbacksStaySilent() {
        // The producers share these constants, so the helper and the ids the
        // page posts cannot drift apart silently.
        #expect(InputNoticeSources.isSilentSuccess(InputNoticeSources.commandSuccessSource))
        #expect(InputNoticeSources.isSilentSuccess(InputNoticeSources.switchSuccessSource))
        #expect(!InputNoticeSources.isSilentSuccess("session"))
        #expect(!InputNoticeSources.isSilentSuccess("device-offline"))
    }

    /// An info toast (a command success that fell back from the bottom toast)
    /// draws in the standard skin, not the warning one.
    @Test func anInfoToastUsesTheStandardTier() throws {
        let store = ChatToastStore()
        store.showInfo(source: "command-success", title: "指令已完成。", message: "")
        let notice = try #require(InputNoticeSources.candidates(store: store).first)
        #expect(notice.kind == .general)
        #expect(notice.tier == .standard)
        #expect(notice.action == nil)
        store.dismiss("command-success")
        #expect(InputNoticeSources.candidates(store: store).isEmpty)
    }

    @Test func candidatesCarryRetryTierAndDirectFacts() throws {
        let store = ChatToastStore()
        store.update(source: "session", failure: failure(.transient, "lost"), canRetry: true)
        store.update(source: "command", failure: failure(.rejected, "bad"), title: "命令失败")
        let offline = InputNoticeSources.deviceOffline(deviceName: "Mac")
        let candidates = InputNoticeSources.candidates(store: store, extra: [offline])
        #expect(candidates.map(\.id) == ["session", "command", InputNoticeSources.deviceOfflineID])
        let session = try #require(candidates.first)
        #expect(session.action == .retry)
        #expect(session.tier == .danger)
        #expect(session.detail == "lost")
        #expect(candidates[1].title == "命令失败")
        #expect(candidates[1].action == nil)
        #expect(offline.tier == .warning)
        #expect(InputNoticeSlot().current(from: candidates)?.id == "session")
    }

    @Test func notificationTierFollowsItsSeverity() {
        #expect(InputNoticeSources.tier(for: .error) == .danger)
        #expect(InputNoticeSources.tier(for: .warning) == .warning)
        #expect(InputNoticeSources.tier(for: .info) == .standard)
        let toast = ChatToast(id: "notif:a", title: "切换已延后", message: "", canRetry: false, severity: .info)
        let mapped = InputNoticeSources.notice(for: toast, failure: nil)
        #expect(mapped?.kind == .notification)
        #expect(mapped?.tier == .standard)
    }

    @Test func theStoreExposesTheFailureItHolds() {
        let store = ChatToastStore()
        #expect(store.failure(for: "session") == nil)
        store.update(source: "session", failure: failure(.offline, "x"))
        #expect(store.failure(for: "session")?.kind == .offline)
        store.update(source: "session", failure: nil)
        #expect(store.failure(for: "session") == nil)
    }
}

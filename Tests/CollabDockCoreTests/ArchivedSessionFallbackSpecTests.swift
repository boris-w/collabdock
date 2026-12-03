import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：Lody 后端恢复归档会话失败、改为新开会话时，执行服务如实记录——
/// 不算「续聊了原会话」，卡片摘要说明原因，用量记录的复审方式为「新开会话 · 复审模板」，卡片存新会话。
@Suite("SPEC — a fallback to a new Lody session is reported as such")
struct ArchivedSessionFallbackSpecTests {
    static let fallbackSummaryKey = "The previous Lody session could not be restored; started a new Lody session."

    private func previous() -> PreviousReviewContext {
        PreviousReviewContext(
            previousItemID: "r1", reviewedHeadSHA: "1111111", reviewedAt: Date(),
            engine: .lody, sessionID: "lody-old", reviewRound: 1
        )
    }

    private func dispatched(_ sessionID: String, fellBack: Bool) -> AgentRunResult {
        AgentRunResult(
            output: nil,
            sessionHandle: AgentSessionHandle(engine: .lody, sessionID: sessionID, workspacePath: "/tmp/wt", launchMode: .nativeBackgroundSession),
            rawOutputText: "",
            wasBackgroundDispatched: true,
            fellBackToNewSession: fellBack
        )
    }

    private func run(_ result: AgentRunResult) async throws -> (ReviewExecutionOutcome, InMemoryTaskStore, CollaborationItem) {
        let lody = FakeBackend()
        lody.result = result
        let store = InMemoryTaskStore()
        let service = ReviewExecutionService(backend: lody, store: store)
        var item = Fixtures.prItem(status: .pendingConfirmation)
        item.previousReview = previous()
        item.reviewRound = 2
        let plan = ExecutionPlan(
            engine: .lody, model: "default", launchMode: .nativeBackgroundSession,
            continuityMode: .continueSessionIncremental, previousReview: previous()
        )
        let outcome = try await service.execute(
            ReviewExecutionRequest(item: item, plan: plan, preset: TaskPreset.defaults[0], ticket: ExecutionRunTicket(itemID: item.id))
        )
        return (outcome, store, item)
    }

    @Test("Fallback: not a continuation, new session stored, summary explains, usage says new session · follow-up")
    func fallbackIsReported() async throws {
        let (outcome, store, item) = try await run(dispatched("lody-new", fellBack: true))

        guard case .backgroundDispatched(let dispatchedItem, let handle, let continued, let usageRuns) = outcome else {
            Issue.record("expected .backgroundDispatched, got \(outcome)"); return
        }
        #expect(continued == false)
        #expect(handle?.sessionID == "lody-new")
        #expect(dispatchedItem.sessionID == "lody-new")
        guard case .structuredReply(let reply)? = dispatchedItem.executionOutput else {
            Issue.record("expected a summary on the card"); return
        }
        #expect(reply.summary == CoreL10n.string(Self.fallbackSummaryKey))
        let usage = try #require(usageRuns.first)
        #expect(usage.continuityMode == .freshSessionIncremental)
        #expect(usage.sessionID == "lody-new")
        #expect(await store.items[item.id]?.sessionID == "lody-new")
    }

    @Test("No fallback: still a continuation of the same session, with the usual summary")
    func normalContinuation() async throws {
        let (outcome, _, _) = try await run(dispatched("lody-old", fellBack: false))

        guard case .backgroundDispatched(let dispatchedItem, _, let continued, let usageRuns) = outcome else {
            Issue.record("expected .backgroundDispatched, got \(outcome)"); return
        }
        #expect(continued == true)
        #expect(usageRuns.first?.continuityMode == .continueSessionIncremental)
        guard case .structuredReply(let reply)? = dispatchedItem.executionOutput else {
            Issue.record("expected a summary on the card"); return
        }
        #expect(reply.summary != CoreL10n.string(Self.fallbackSummaryKey))
    }

    @Test("AgentRunResult is not a fallback by default")
    func defaultIsNoFallback() {
        let result = AgentRunResult(output: nil, sessionHandle: nil, rawOutputText: "")
        #expect(result.fellBackToNewSession == false)
    }
}

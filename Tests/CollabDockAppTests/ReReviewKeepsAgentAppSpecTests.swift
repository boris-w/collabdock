import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// SPEC（实现前为红）：续聊复审的默认计划沿用上一轮的 Lody agent 与模型（App 层）。
///
/// 真实复现（2026-12-01）：第 1 轮 Antigravity · Gemini 4 Neon，第 2 轮「续聊原会话」的确认卡片只列出
/// 默认 agent（Claude Code）的模型。续聊同一个 Lody 会话不能换 agent，把 Claude 的模型发给 Gemini 会话是错的。
/// - 续聊：agent = 上一轮的 agent，模型 = 上一轮的模型；不知道或不属于该 agent 时用 "default"（不传 --model）。
/// - 上一轮是改动前派发的（卡片上没记）：用用量账本里的 agent 名称 + 当前 Lody 目录反查；查不到也只用 "default"。
/// - 新开会话的策略保持现状（默认 agent，可以任选）。
/// - 续聊复审不改变「新审查默认用哪个 agent」。
@MainActor
@Suite("SPEC — a continued re-review keeps the previous Lody agent and model (App)", .serialized)
struct ReReviewKeepsAgentAppSpecTests {
    static let claude = LodyAgentConfigOption(
        id: "cfg-claude",
        name: "Claude Code",
        agentType: "claude",
        models: [ModelOption(id: "opus", displayName: "Opus"), ModelOption(id: "sonnet", displayName: "Sonnet")]
    )
    static let antigravity = LodyAgentConfigOption(
        id: "cfg-agy",
        name: "Antigravity",
        agentType: "antigravity",
        models: [
            ModelOption(id: "gemini-4-neon", displayName: "Gemini 4 Neon"),
            ModelOption(id: "gemini-4-neon-xhigh", displayName: "Gemini 4 Neon (XHigh)")
        ]
    )

    private struct Harness {
        let backend: ScriptedBackend
        let settingsStore: InMemorySettingsStore
        let coordinator: AppCoordinator

        @MainActor
        init() {
            var settings = AppSettings()
            settings.lodyConfig.defaultAgentConfig = "cfg-claude"
            // 用户给默认 agent 记住的模型：新开会话 / 首轮仍按它来；续聊时绝不能拿它给别的 agent 用
            settings.lodyConfig.defaultModelByAgentConfig = ["cfg-claude": "opus"]
            backend = ScriptedBackend()
            settingsStore = InMemorySettingsStore(settings)
            coordinator = AppCoordinator(
                autoStart: false,
                settingsStore: settingsStore,
                detector: StaticEnvironment(),
                taskStore: MemoryTaskStore(),
                connectorFactory: FakeConnectorFactory(),
                backendFactory: QueueBackendFactory([backend]),
                ariesBackend: .offlineForTesting,
                systemIntegration: RecordingSystemIntegration(),
                clock: FixedClock()
            )
            coordinator.lodyCatalog = LodyCatalogSnapshot(agentConfigs: [ReReviewKeepsAgentAppSpecTests.claude, ReReviewKeepsAgentAppSpecTests.antigravity])
        }
    }

    static let previousItemID = "github:acme/backend#7:reviewRequested:aaaaaaa"

    /// 第 2 轮卡片：上一轮在 Lody 会话 lody-sess-1 上审过
    private func round2(agent: String?, model: String?, sessionID: String? = "lody-sess-1", engine: AgentEngine = .lody) -> CollaborationItem {
        var item = AppFixtures.prItem(number: 7, sha: "bbbbbbb", status: .pendingConfirmation)
        item.reviewRound = 2
        item.previousReview = PreviousReviewContext(
            previousItemID: Self.previousItemID,
            reviewedHeadSHA: "aaaaaaa",
            reviewedAt: Date(timeIntervalSince1970: 1_800_000_000),
            engine: engine,
            model: model,
            sessionID: sessionID,
            reviewRound: 1,
            lodyAgentConfig: agent
        )
        return item
    }

    private func usageRun(agentName: String?, model: String) -> ReviewUsageRun {
        ReviewUsageRun(
            itemID: Self.previousItemID,
            platform: .github,
            scope: "acme/backend",
            externalRef: "#7",
            title: "PR 7",
            engine: .lody,
            lodyAgentName: agentName,
            model: model,
            effort: .high,
            sessionID: "lody-sess-1",
            usage: AgentUsageMetrics(inputTokens: 10, outputTokens: 2)
        )
    }

    // MARK: default plan

    @Test("Continuing the previous session: the plan uses the previous round's agent and model")
    func continuedPlanKeepsAgentAndModel() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: round2(agent: "cfg-agy", model: "gemini-4-neon"))

        #expect(plan.continuityMode == .continueSessionIncremental)
        #expect(plan.lodyAgentConfig == "cfg-agy")
        #expect(plan.model == "gemini-4-neon")
    }

    @Test("Unknown previous model: the plan keeps the previous agent and sends no model (\"default\")")
    func unknownModelIsDefault() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: round2(agent: "cfg-agy", model: nil))

        #expect(plan.continuityMode == .continueSessionIncremental)
        #expect(plan.lodyAgentConfig == "cfg-agy")
        #expect(plan.model == "default")
    }

    @Test("A previous model that isn't one of that agent's models is never used: \"default\" instead")
    func foreignModelIsNeverUsed() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: round2(agent: "cfg-agy", model: "opus"))

        #expect(plan.lodyAgentConfig == "cfg-agy")
        #expect(plan.model == "default")
    }

    @Test("Legacy previous round (nothing recorded): agent and model are recovered from the usage ledger and the Lody catalog",
          arguments: ["Antigravity", "antigravity"])
    func legacyFallbackThroughUsageLedger(agentName: String) {
        let h = Harness()
        h.coordinator.usageRuns = [usageRun(agentName: agentName, model: "Gemini 4 Neon")]

        let plan = h.coordinator.defaultPlan(for: round2(agent: nil, model: nil))

        #expect(plan.continuityMode == .continueSessionIncremental)
        #expect(plan.lodyAgentConfig == "cfg-agy")
        #expect(plan.model == "gemini-4-neon", "the ledger may hold the display name; it maps back to that agent's model id")
    }

    @Test("Legacy fallback: an agent that matches but a model that doesn't → that agent with \"default\"")
    func legacyFallbackUnknownModel() {
        let h = Harness()
        h.coordinator.usageRuns = [usageRun(agentName: "Antigravity", model: "Some Retired Model")]

        let plan = h.coordinator.defaultPlan(for: round2(agent: nil, model: nil))

        #expect(plan.lodyAgentConfig == "cfg-agy")
        #expect(plan.model == "default")
    }

    @Test("Legacy fallback with no match: no model from another agent is ever picked")
    func legacyFallbackNoMatch() {
        let h = Harness()
        h.coordinator.usageRuns = [usageRun(agentName: "Mystery Agent", model: "opus")]

        let plan = h.coordinator.defaultPlan(for: round2(agent: nil, model: nil))

        #expect(plan.continuityMode == .continueSessionIncremental)
        #expect(plan.model == "default")
        #expect(plan.lodyAgentConfig != "cfg-claude", "the default agent belongs to a different session")
    }

    @Test("Legacy fallback with no ledger entry at all: \"default\" model, not the default agent's model")
    func legacyFallbackNoLedger() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: round2(agent: nil, model: nil))

        #expect(plan.model == "default")
        #expect(plan.lodyAgentConfig != "cfg-claude")
    }

    // MARK: new-session strategies unchanged

    @Test("When the previous session can't be continued (no session id), the plan is a new session on the default agent, as today")
    func newSessionUsesDefaultAgent() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: round2(agent: "cfg-agy", model: "gemini-4-neon", sessionID: nil))

        #expect(plan.continuityMode == .freshSessionIncremental)
        #expect(plan.lodyAgentConfig == "cfg-claude")
        #expect(plan.model == "opus")
    }

    @Test("A first review is unaffected: default agent and its preferred model")
    func firstReviewUnaffected() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: AppFixtures.prItem(number: 8, sha: "ccccccc"))

        #expect(plan.continuityMode == .freshSessionFull)
        #expect(plan.lodyAgentConfig == "cfg-claude")
        #expect(plan.model == "opus")
    }

    // MARK: running it

    @Test("Running a continued re-review sends the previous agent's model to Lody")
    func confirmAndRunSendsPreviousModel() async throws {
        let h = Harness()
        let item = round2(agent: "cfg-agy", model: "gemini-4-neon")
        h.coordinator.items = [item]

        let task = h.coordinator.confirmAndRun(itemID: item.id, plan: h.coordinator.defaultPlan(for: item))
        await task?.value

        let sent = try #require(h.backend.requests.first)
        #expect(sent.plan.continuityMode == .continueSessionIncremental)
        #expect(sent.plan.lodyAgentConfig == "cfg-agy")
        #expect(sent.plan.model == "gemini-4-neon")
    }

    @Test("Running a continued re-review with an unknown model sends \"default\" (no --model), never another agent's model")
    func confirmAndRunUnknownModel() async throws {
        let h = Harness()
        let item = round2(agent: "cfg-agy", model: nil)
        h.coordinator.items = [item]

        let task = h.coordinator.confirmAndRun(itemID: item.id, plan: h.coordinator.defaultPlan(for: item))
        await task?.value

        let sent = try #require(h.backend.requests.first)
        #expect(sent.plan.model == "default")
    }

    @Test("A continued re-review on another agent does not change which agent new reviews use by default")
    func continuingDoesNotChangeDefaultAgent() async throws {
        let h = Harness()
        let item = round2(agent: "cfg-agy", model: "gemini-4-neon")
        h.coordinator.items = [item]

        let task = h.coordinator.confirmAndRun(itemID: item.id, plan: h.coordinator.defaultPlan(for: item))
        await task?.value

        #expect(h.coordinator.settings.lodyConfig.defaultAgentConfig == "cfg-claude")
        #expect(h.settingsStore.savedSettings.last.map { $0.lodyConfig.defaultAgentConfig } ?? "cfg-claude" == "cfg-claude")
    }
}

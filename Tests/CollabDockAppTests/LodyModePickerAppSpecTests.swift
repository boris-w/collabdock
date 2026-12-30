import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// SPEC（实现前为红）：恢复 Lody 会话模式选择；默认「跟随 Agent 默认」，绝不偷偷用 Plan / 只读（App 层）。
///
/// 背景：#14（只保留 Lody）误删了确认卡片和设置里的「模式」选择，但后台仍按记住的偏好传 `--mode`；
/// 没有记住偏好时，`preferredLodyMode` 还会依次回退到 agent 的只读模式 / plan / read-only——用户平时用 Auto，
/// Plan 模式下 agent 无法在 PR 上发 review。
/// - 默认模式 = 该 agent 记住且仍然提供的模式；否则 `__agent_default__`（不传 --mode，由 Lody 按 agent 自己的默认运行）。
/// - 可选项 = 「跟随 Agent 默认」+ 生效 agent 的模式；续聊时生效 agent 是上一轮的 agent（同 #25）。
/// - 新开会话确认运行时记住所选模式；续聊不改任何偏好（同 #25）。
@MainActor
@Suite("SPEC — Lody mode picker: follow the agent's default, never a silent Plan (App)", .serialized)
struct LodyModePickerAppSpecTests {
    static let claudeModes = [
        AgentModeOption(id: "default", displayName: "Manual"),
        AgentModeOption(id: "acceptEdits", displayName: "Accept edits"),
        AgentModeOption(id: "plan", displayName: "Plan"),
        AgentModeOption(id: "auto", displayName: "Auto"),
        AgentModeOption(id: "bypassPermissions", displayName: "Bypass permissions")
    ]
    static let agyModes = [
        AgentModeOption(id: "default", displayName: "Default"),
        AgentModeOption(id: "accept-edits", displayName: "Accept edits"),
        AgentModeOption(id: "auto", displayName: "Auto"),
        AgentModeOption(id: "plan", displayName: "Plan")
    ]
    static let claude = LodyAgentConfigOption(
        id: "cfg-claude", name: "Claude Code", agentType: "claude",
        models: [ModelOption(id: "opus", displayName: "Opus")],
        modes: claudeModes, readOnlyModeID: "plan"
    )
    static let antigravity = LodyAgentConfigOption(
        id: "cfg-agy", name: "Antigravity", agentType: "antigravity",
        models: [ModelOption(id: "gemini-4-neon", displayName: "Gemini 4 Neon")],
        modes: agyModes, readOnlyModeID: "plan"
    )
    /// 目录里已经自带「跟随默认」项的 agent：合并后不能重复
    static let withOwnDefault = LodyAgentConfigOption(
        id: "cfg-kimi", name: "Kimi Code", agentType: "kimi",
        modes: [
            AgentModeOption(id: "__agent_default__", displayName: "Agent default"),
            AgentModeOption(id: "auto", displayName: "Auto")
        ]
    )

    private struct Harness {
        let backend: ScriptedBackend
        let settingsStore: InMemorySettingsStore
        let coordinator: AppCoordinator

        @MainActor
        init(savedModes: [String: String] = [:]) {
            var settings = AppSettings()
            settings.lodyConfig.defaultAgentConfig = "cfg-claude"
            settings.lodyConfig.defaultModelByAgentConfig = ["cfg-claude": "opus"]
            settings.lodyConfig.defaultModeByAgentConfig = savedModes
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
            coordinator.lodyCatalog = LodyCatalogSnapshot(agentConfigs: [
                LodyModePickerAppSpecTests.claude,
                LodyModePickerAppSpecTests.antigravity,
                LodyModePickerAppSpecTests.withOwnDefault
            ])
        }
    }

    /// 第 2 轮卡片：上一轮在 Antigravity 的 Lody 会话 lody-sess-1 上审过
    private func round2() -> CollaborationItem {
        var item = AppFixtures.prItem(number: 7, sha: "bbbbbbb", status: .pendingConfirmation)
        item.reviewRound = 2
        item.previousReview = PreviousReviewContext(
            previousItemID: "github:acme/backend#7:reviewRequested:aaaaaaa",
            reviewedHeadSHA: "aaaaaaa",
            reviewedAt: Date(timeIntervalSince1970: 1_800_000_000),
            engine: .lody,
            model: "gemini-4-neon",
            sessionID: "lody-sess-1",
            reviewRound: 1,
            lodyAgentConfig: "cfg-agy"
        )
        return item
    }

    // MARK: preferred mode

    @Test("Nothing saved: the preferred mode is \"follow agent default\", even when the agent offers Plan / declares a read-only mode")
    func nothingSavedFollowsAgentDefault() {
        let h = Harness()
        #expect(h.coordinator.preferredLodyMode(forAgentConfig: "cfg-claude") == "__agent_default__")
        #expect(h.coordinator.preferredLodyMode(forAgentConfig: "cfg-agy") == "__agent_default__")
    }

    @Test("A saved mode that the agent still offers wins")
    func savedOfferedModeWins() {
        let h = Harness(savedModes: ["cfg-claude": "auto", "cfg-agy": "accept-edits"])
        #expect(h.coordinator.preferredLodyMode(forAgentConfig: "cfg-claude") == "auto")
        #expect(h.coordinator.preferredLodyMode(forAgentConfig: "cfg-agy") == "accept-edits")
    }

    @Test("A saved mode the agent no longer offers falls back to \"follow agent default\" (not Plan)")
    func savedButGoneFallsBack() {
        let h = Harness(savedModes: ["cfg-claude": "read-only"])
        #expect(h.coordinator.preferredLodyMode(forAgentConfig: "cfg-claude") == "__agent_default__")
    }

    // MARK: options shown in the picker

    @Test("New review: options are \"follow agent default\" first, then the chosen agent's modes in catalog order")
    func optionsForNewReview() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: AppFixtures.prItem(number: 8, sha: "ccccccc"))
        let ids = h.coordinator.lodyModeOptions(for: plan).map(\.id)
        #expect(ids == ["__agent_default__"] + Self.claudeModes.map(\.id))
    }

    @Test("Continued re-review: options are the previous round's agent's modes, not the default agent's")
    func optionsForContinuedReReview() {
        let h = Harness()
        let plan = h.coordinator.defaultPlan(for: round2())
        #expect(plan.continuityMode == .continueSessionIncremental)
        let ids = h.coordinator.lodyModeOptions(for: plan).map(\.id)
        #expect(ids == ["__agent_default__"] + Self.agyModes.map(\.id))
    }

    @Test("An agent whose catalog already has \"follow agent default\" is not listed twice")
    func noDuplicateDefaultOption() {
        let h = Harness()
        var plan = h.coordinator.defaultPlan(for: AppFixtures.prItem(number: 9, sha: "ddddddd"))
        plan.lodyAgentConfig = "cfg-kimi"
        let ids = h.coordinator.lodyModeOptions(for: plan).map(\.id)
        #expect(ids == ["__agent_default__", "auto"])
    }

    // MARK: default plan

    @Test("Default plan for a new review uses the default agent's preferred mode")
    func defaultPlanModeForNewReview() {
        #expect(Harness().coordinator.defaultPlan(for: AppFixtures.prItem(number: 8, sha: "ccccccc")).mode == "__agent_default__")
        let saved = Harness(savedModes: ["cfg-claude": "auto"])
        #expect(saved.coordinator.defaultPlan(for: AppFixtures.prItem(number: 8, sha: "ccccccc")).mode == "auto")
    }

    @Test("Default plan for a continued re-review uses the previous agent's preferred mode, never the default agent's")
    func defaultPlanModeForContinuedReReview() {
        let onlyDefaultAgentSaved = Harness(savedModes: ["cfg-claude": "auto"])
        #expect(onlyDefaultAgentSaved.coordinator.defaultPlan(for: round2()).mode == "__agent_default__")
        let agySaved = Harness(savedModes: ["cfg-claude": "auto", "cfg-agy": "accept-edits"])
        #expect(agySaved.coordinator.defaultPlan(for: round2()).mode == "accept-edits")
    }

    // MARK: confirm & run

    @Test("Confirming a new review dispatches the chosen mode and remembers it for that agent",
          arguments: ["plan", "__agent_default__"])
    func confirmNewReviewRemembersMode(mode: String) async throws {
        let h = Harness(savedModes: ["cfg-claude": "auto"])
        let item = AppFixtures.prItem(number: 8, sha: "ccccccc")
        h.coordinator.items = [item]
        var plan = h.coordinator.defaultPlan(for: item)
        plan.mode = mode

        await h.coordinator.confirmAndRun(itemID: item.id, plan: plan)?.value

        let request = try #require(h.backend.requests.first)
        #expect(request.plan.mode == mode)
        #expect(h.coordinator.settings.lodyConfig.defaultModeByAgentConfig["cfg-claude"] == mode)
        #expect(h.settingsStore.savedSettings.last?.lodyConfig.defaultModeByAgentConfig["cfg-claude"] == mode)
    }

    @Test("Confirming a continued re-review dispatches the chosen mode but changes no saved mode")
    func confirmContinuedReReviewKeepsPreferences() async throws {
        let h = Harness(savedModes: ["cfg-claude": "auto"])
        let item = round2()
        h.coordinator.items = [item]
        var plan = h.coordinator.defaultPlan(for: item)
        plan.mode = "plan"

        await h.coordinator.confirmAndRun(itemID: item.id, plan: plan)?.value

        let request = try #require(h.backend.requests.first)
        #expect(request.plan.mode == "plan")
        #expect(h.coordinator.settings.lodyConfig.defaultModeByAgentConfig == ["cfg-claude": "auto"])
    }
}

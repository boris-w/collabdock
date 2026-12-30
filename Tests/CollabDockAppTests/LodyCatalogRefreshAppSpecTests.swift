import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// App 层回归测试：验证点击「刷新 Lody 目录」时，同一工作区出现部分空结果/临时失败不会清掉有效缓存或改写用户偏好，
/// 首次无缓存可正常回退，切换工作区不串用旧目录，且后续成功刷新可更新新增动态模型。
@MainActor
@Suite("SPEC — AppCoordinator Lody catalog refresh resilience", .serialized)
struct LodyCatalogRefreshAppSpecTests {
    static let wsAlpha = LodyWorkspaceOption(id: "ws-alpha-1111", name: "Acme Alpha", slug: "acme-alpha")
    static let wsBeta = LodyWorkspaceOption(id: "ws-beta-2222", name: "Acme Beta", slug: "acme-beta")

    static let codexID = "11111111-2222-4333-8444-555555555555"
    static let claudeID = "22222222-3333-4444-8555-666666666666"
    static let agyID = "33333333-4444-4555-8666-777777777777"
    static let betaAgentID = "44444444-5555-4666-8777-888888888888"

    static func makeSevenAlphaAgents(includeCodex63Astra: Bool = false) -> [LodyAgentConfigOption] {
        var codexModels = [
            ModelOption(id: "gpt-5.3-codex", displayName: "GPT-5.3 Codex")
        ]
        if includeCodex63Astra {
            codexModels.append(ModelOption(id: "gpt-6.3-astra", displayName: "Codex 6.3 Astra"))
        }
        return [
            LodyAgentConfigOption(
                id: codexID,
                name: "Codex",
                agentType: "codex",
                models: codexModels,
                modes: [
                    AgentModeOption(id: "read-only", displayName: "Read-only"),
                    AgentModeOption(id: "agent-auto-review", displayName: "Agent (auto review)"),
                    AgentModeOption(id: "custom-codex-mode", displayName: "Custom Codex Mode")
                ],
                effortOptionKey: "reasoning_effort",
                reasoningEffortValues: ["low", "medium", "high", "xhigh"],
                readOnlyModeID: "read-only"
            ),
            LodyAgentConfigOption(
                id: claudeID,
                name: "Claude Code",
                agentType: "claude",
                models: [ModelOption(id: "opus", displayName: "Claude Opus")],
                modes: [AgentModeOption(id: "auto", displayName: "Auto")],
                effortOptionKey: "effort",
                reasoningEffortValues: ["low", "medium", "high"]
            ),
            LodyAgentConfigOption(
                id: agyID,
                name: "Antigravity",
                agentType: "antigravity",
                models: [ModelOption(id: "gemini-4-neon", displayName: "Gemini 4 Neon")],
                modes: [AgentModeOption(id: "auto", displayName: "Auto")]
            ),
            LodyAgentConfigOption(id: "55555555-6666-4777-8888-999999999991", name: "Agent Four", agentType: "claude", models: [ModelOption(id: "sonnet", displayName: "Sonnet")]),
            LodyAgentConfigOption(id: "55555555-6666-4777-8888-999999999992", name: "Agent Five", agentType: "codex", models: [ModelOption(id: "gpt-5-codex", displayName: "GPT-5 Codex")]),
            LodyAgentConfigOption(id: "55555555-6666-4777-8888-999999999993", name: "Agent Six", agentType: "antigravity", models: [ModelOption(id: "gemini-4-carbon", displayName: "Gemini 4 Carbon")]),
            LodyAgentConfigOption(id: "55555555-6666-4777-8888-999999999994", name: "Agent Seven", agentType: "other", models: [ModelOption(id: "custom-1", displayName: "Custom 1")])
        ]
    }

    static func makeProjects(count: Int) -> [LodyLocalProjectOption] {
        (1...count).map { idx in
            LodyLocalProjectOption(
                id: "lp-\(idx)",
                name: "repo-\(idx)",
                rootPath: "/Users/dev/code/repo-\(idx)",
                repositoryFullName: "acme/repo-\(idx)"
            )
        }
    }

    final class CachingSettingsStore: SettingsStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var current: AppSettings
        private var cachedCatalog: LodyCatalogSnapshot?
        private var savedCatalogHistory: [LodyCatalogSnapshot] = []

        init(settings: AppSettings = AppSettings(), cachedCatalog: LodyCatalogSnapshot? = nil) {
            self.current = settings
            self.cachedCatalog = cachedCatalog
        }

        var currentCache: LodyCatalogSnapshot? { lock.withLock { cachedCatalog } }
        var savedCatalogs: [LodyCatalogSnapshot] { lock.withLock { savedCatalogHistory } }

        func load() -> AppSettings { lock.withLock { current } }
        func save(_ settings: AppSettings) throws { lock.withLock { current = settings } }
        func exportTeamPresetData(teamName: String, from settings: AppSettings) throws -> Data { Data() }
        func decodeTeamPreset(from data: Data) throws -> TeamPreset { try JSONDecoder().decode(TeamPreset.self, from: data) }
        func loadLodyCatalogCache() -> LodyCatalogSnapshot? { lock.withLock { cachedCatalog } }
        func saveLodyCatalogCache(_ snapshot: LodyCatalogSnapshot) {
            lock.withLock {
                cachedCatalog = snapshot
                savedCatalogHistory.append(snapshot)
            }
        }
    }

    final class ScriptedCatalogEnvironment: EnvironmentDetecting, @unchecked Sendable {
        private let lock = NSLock()
        private let baseSnapshot = StaticEnvironment().snapshot
        private var handler: @Sendable (String?) async -> LodyCatalogSnapshot?
        private var recordedWorkspaces: [String?] = []

        init(handler: @escaping @Sendable (String?) async -> LodyCatalogSnapshot?) {
            self.handler = handler
        }

        func setHandler(_ newHandler: @escaping @Sendable (String?) async -> LodyCatalogSnapshot?) {
            lock.withLock { handler = newHandler }
        }

        var requestedWorkspaces: [String?] { lock.withLock { recordedWorkspaces } }

        func detectAll(customPaths: [String: String], manualGitHubPAT: String?) async -> EnvironmentSnapshot {
            baseSnapshot
        }
        func resolveGitHubToken(ghExecutablePath: String?, manualPAT: String?) async -> String? { "gho_placeholder" }
        func fetchLodyCatalog(lodyProbe: CLIProbeStatus, workspace: String?, resolvedPATH: String?) async -> LodyCatalogSnapshot? {
            let fn = lock.withLock { () -> @Sendable (String?) async -> LodyCatalogSnapshot? in
                recordedWorkspaces.append(workspace)
                return handler
            }
            return await fn(workspace)
        }
        func fetchLodySessionUsage(lodyProbe: CLIProbeStatus, sessionID: String, workspace: String?, resolvedPATH: String?) async -> EnvironmentDetector.LodySessionUsageSnapshot? { nil }
    }

    private func makeCoordinator(
        settings: AppSettings = AppSettings(),
        cachedCatalog: LodyCatalogSnapshot? = nil,
        detector: ScriptedCatalogEnvironment
    ) -> (coordinator: AppCoordinator, store: CachingSettingsStore) {
        let store = CachingSettingsStore(settings: settings, cachedCatalog: cachedCatalog)
        let coord = AppCoordinator(
            autoStart: false,
            settingsStore: store,
            detector: detector,
            taskStore: MemoryTaskStore(),
            connectorFactory: FakeConnectorFactory(),
            backendFactory: QueueBackendFactory([ScriptedBackend()]),
            ariesBackend: .offlineForTesting,
            systemIntegration: RecordingSystemIntegration(),
            clock: FixedClock()
        )
        coord.environment = StaticEnvironment().snapshot
        return (coord, store)
    }

    @Test("Same-workspace partial/empty or failing refresh keeps cached agents, models, modes & preferences; later full refresh adds new dynamic model")
    func sameWorkspacePartialRefreshPreservesValidCacheThenUpdatesNewModel() async {
        var settings = AppSettings()
        settings.lodyConfig.workspace = ""
        settings.lodyConfig.defaultAgentConfig = Self.codexID
        settings.lodyConfig.defaultModelByAgentConfig[Self.codexID] = "gpt-5.3-codex"
        settings.lodyConfig.defaultModeByAgentConfig[Self.codexID] = "custom-codex-mode"

        let initialCatalog = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha],
            agentConfigs: Self.makeSevenAlphaAgents(includeCodex63Astra: false),
            localProjects: Self.makeProjects(count: 10),
            linkedGitHubRepos: ["acme/repo-1"],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )

        // 1. 复现用户现场：刷新返回 1 个工作区、16 个项目，但 agentConfigs 为空
        let partialCatalog = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha],
            agentConfigs: [],
            localProjects: Self.makeProjects(count: 16),
            linkedGitHubRepos: [],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        let detector = ScriptedCatalogEnvironment { _ in partialCatalog }
        let (coord, store) = makeCoordinator(settings: settings, cachedCatalog: initialCatalog, detector: detector)

        await coord.refreshLodyCatalog()

        // 内存与磁盘缓存都保留原有 7 个 Agent、模型与模式，并吸纳新拉到的 16 个项目
        #expect(coord.lodyCatalog?.agentConfigs.count == 7)
        #expect(store.currentCache?.agentConfigs.count == 7)
        #expect(coord.lodyCatalog?.localProjects.count == 16)
        #expect(coord.lodyAgentConfigOptions.count == 7, "must not fall back to 3 built-in cards")
        #expect(coord.lodyAgentConfigDisplayName(for: Self.codexID) == "Codex", "must not expose raw UUID")
        #expect(coord.modelsForLody(agentConfig: Self.codexID).map(\.id) == ["default", "gpt-5.3-codex"])
        #expect(coord.lodyModeOptions(forAgentConfig: Self.codexID).map(\.id).contains("custom-codex-mode"))
        // 用户偏好不得被改写
        #expect(coord.settings.lodyConfig.defaultAgentConfig == Self.codexID)
        #expect(coord.settings.lodyConfig.defaultModelByAgentConfig[Self.codexID] == "gpt-5.3-codex")
        #expect(coord.settings.lodyConfig.defaultModeByAgentConfig[Self.codexID] == "custom-codex-mode")

        // 2. 临时完全失败（返回 nil）：仍然保留有效缓存且不覆盖磁盘缓存
        let savesBeforeFailure = store.savedCatalogs.count
        detector.setHandler { _ in nil }
        await coord.refreshLodyCatalog()

        #expect(coord.lodyCatalog?.agentConfigs.count == 7)
        #expect(store.savedCatalogs.count == savesBeforeFailure)
        #expect(coord.settings.lodyConfig.defaultAgentConfig == Self.codexID)

        // 3. 再次成功刷新拿到 7 个 Agent 且 Codex 新增动态模型 6.3 Astra：必须正常更新
        let recoveredCatalog = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha],
            agentConfigs: Self.makeSevenAlphaAgents(includeCodex63Astra: true),
            localProjects: Self.makeProjects(count: 16),
            linkedGitHubRepos: ["acme/repo-1"],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
        detector.setHandler { _ in recoveredCatalog }
        await coord.refreshLodyCatalog()

        #expect(coord.lodyCatalog?.agentConfigs.count == 7)
        #expect(coord.modelsForLody(agentConfig: Self.codexID).map(\.id) == ["default", "gpt-5.3-codex", "gpt-6.3-astra"])
        #expect(store.currentCache?.matchAgentConfig(selector: Self.codexID)?.models.map(\.id) == ["gpt-5.3-codex", "gpt-6.3-astra"])
        #expect(coord.settings.lodyConfig.defaultAgentConfig == Self.codexID)
        #expect(coord.settings.lodyConfig.defaultModelByAgentConfig[Self.codexID] == "gpt-5.3-codex")
    }

    @Test("First-time launch without cache falls back cleanly to built-in presets on partial or failed refresh")
    func firstTimeNoCacheFallsBackNormally() async {
        let partialFirst = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha],
            agentConfigs: [],
            localProjects: Self.makeProjects(count: 2),
            linkedGitHubRepos: [],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_050)
        )
        let detector = ScriptedCatalogEnvironment { _ in nil }
        let (coord, _) = makeCoordinator(settings: AppSettings(), cachedCatalog: nil, detector: detector)

        await coord.refreshLodyCatalog()
        #expect(coord.lodyCatalog == nil)
        #expect(coord.lodyAgentConfigOptions == LodyAgentConfigOption.fallbackPresets)

        detector.setHandler { _ in partialFirst }
        await coord.refreshLodyCatalog()
        #expect(coord.lodyCatalog?.workspaceID == Self.wsAlpha.id)
        #expect(coord.lodyCatalog?.agentConfigs.isEmpty == true)
        #expect(coord.lodyAgentConfigOptions == LodyAgentConfigOption.fallbackPresets)
    }

    @Test("Switching workspace never leaks the old workspace's agents on failed or partial refresh, and loads new workspace on success")
    func workspaceSwitchDoesNotCrossContaminate() async {
        var settings = AppSettings()
        settings.lodyConfig.workspace = Self.wsAlpha.id
        settings.lodyConfig.defaultAgentConfig = Self.codexID
        settings.lodyConfig.defaultModelByAgentConfig[Self.codexID] = "gpt-5.3-codex"

        let alphaCatalog = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: Self.makeSevenAlphaAgents(),
            localProjects: Self.makeProjects(count: 3),
            linkedGitHubRepos: ["acme/alpha-only"],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let detector = ScriptedCatalogEnvironment { _ in nil }
        let (coord, store) = makeCoordinator(settings: settings, cachedCatalog: alphaCatalog, detector: detector)

        // 切换到 wsBeta：即使刷新完全失败，内存中也不能继续暴露 wsAlpha 的 Agent / 绑定仓库
        coord.settings.lodyConfig.workspace = Self.wsBeta.id
        #expect(coord.lodyCatalog?.agentConfigs.isEmpty == true)
        #expect(coord.lodyCatalog?.linkedGitHubRepos.isEmpty == true)
        #expect(coord.lodyCatalog?.workspaces.count == 2, "keeps global workspace picker options")
        #expect(coord.lodyAgentConfigOptions == LodyAgentConfigOption.fallbackPresets)
        // 用户偏好不得被改写
        #expect(coord.settings.lodyConfig.defaultAgentConfig == Self.codexID)
        #expect(coord.settings.lodyConfig.defaultModelByAgentConfig[Self.codexID] == "gpt-5.3-codex")

        // 刷新 wsBeta 返回部分结果（agentConfigs 为空）：同样绝不能串用 wsAlpha 的 Agent
        let betaPartial = LodyCatalogSnapshot(
            workspaceID: Self.wsBeta.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: [],
            localProjects: Self.makeProjects(count: 4),
            linkedGitHubRepos: [],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        detector.setHandler { _ in betaPartial }
        await coord.refreshLodyCatalog()
        #expect(coord.lodyCatalog?.workspaceID == Self.wsBeta.id)
        #expect(coord.lodyCatalog?.agentConfigs.isEmpty == true)
        #expect(coord.lodyAgentConfigOptions == LodyAgentConfigOption.fallbackPresets)

        // 刷新 wsBeta 成功返回新工作区的 Agent
        let betaAgent = LodyAgentConfigOption(
            id: Self.betaAgentID,
            name: "Beta Codex",
            agentType: "codex",
            models: [ModelOption(id: "gpt-6.3-astra", displayName: "Codex 6.3 Astra")]
        )
        let betaFull = LodyCatalogSnapshot(
            workspaceID: Self.wsBeta.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: [betaAgent],
            localProjects: Self.makeProjects(count: 4),
            linkedGitHubRepos: ["acme/beta-repo"],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
        detector.setHandler { _ in betaFull }
        await coord.refreshLodyCatalog()
        #expect(coord.lodyCatalog?.workspaceID == Self.wsBeta.id)
        #expect(coord.lodyCatalog?.agentConfigs.map(\.id) == [Self.betaAgentID])
        #expect(store.currentCache?.workspaceID == Self.wsBeta.id)
        #expect(store.currentCache?.agentConfigs.map(\.id) == [Self.betaAgentID])
    }

    @Test("Startup disk cache belonging to another workspace does not expose old workspace's agents")
    func mismatchedStartupCacheIsScopedOut() {
        var settings = AppSettings()
        settings.lodyConfig.workspace = Self.wsBeta.id

        let alphaDiskCache = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: Self.makeSevenAlphaAgents(),
            localProjects: Self.makeProjects(count: 2),
            linkedGitHubRepos: ["acme/alpha-only"]
        )
        let detector = ScriptedCatalogEnvironment { _ in nil }
        let (coord, _) = makeCoordinator(settings: settings, cachedCatalog: alphaDiskCache, detector: detector)

        #expect(coord.lodyCatalog?.agentConfigs.isEmpty == true)
        #expect(coord.lodyCatalog?.linkedGitHubRepos.isEmpty == true)
        #expect(coord.lodyCatalog?.workspaces.count == 2)
    }

    @Test("Returning to the default workspace cannot restore the old explicit selection after restarting offline")
    func defaultSwitchClearsDiskScope() async {
        var settings = AppSettings()
        settings.lodyConfig.workspace = Self.wsBeta.id
        let beta = LodyCatalogSnapshot(
            workspaceID: Self.wsBeta.id, workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: [LodyAgentConfigOption(id: Self.betaAgentID, name: "Beta Codex")],
            linkedGitHubRepos: ["acme/beta"]
        )
        let detector = ScriptedCatalogEnvironment { _ in nil }
        let (coord, store) = makeCoordinator(settings: settings, cachedCatalog: beta, detector: detector)
        coord.settings.lodyConfig.workspace = ""
        await coord.refreshLodyCatalog()
        let (restarted, _) = makeCoordinator(settings: store.load(), cachedCatalog: store.currentCache, detector: detector)
        #expect(restarted.lodyCatalog?.agentConfigs.isEmpty == true)
        #expect(restarted.lodyCatalog?.linkedGitHubRepos.isEmpty == true)
    }

    @Test("An explicitly requested workspace ignores a response identified as a different workspace")
    func ignoresMismatchedResponse() async {
        var settings = AppSettings()
        settings.lodyConfig.workspace = Self.wsBeta.id
        settings.lodyConfig.defaultAgentConfig = "codex"
        let alpha = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id, workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: Self.makeSevenAlphaAgents(), linkedGitHubRepos: ["acme/alpha"]
        )
        let detector = ScriptedCatalogEnvironment { _ in alpha }
        let (coord, store) = makeCoordinator(settings: settings, detector: detector)
        await coord.refreshLodyCatalog()
        #expect(coord.lodyCatalog == nil)
        #expect(store.currentCache == nil)
        #expect(coord.settings.lodyConfig.defaultAgentConfig == "codex")
    }

    @Test("A late in-flight refresh for the previous workspace cannot overwrite the newly selected workspace")
    func inFlightWorkspaceSwitchDoesNotOverwrite() async {
        var settings = AppSettings()
        settings.lodyConfig.workspace = Self.wsAlpha.id

        let alphaFull = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: Self.makeSevenAlphaAgents(),
            localProjects: Self.makeProjects(count: 2),
            linkedGitHubRepos: ["acme/alpha-only"]
        )
        let betaAgent = LodyAgentConfigOption(
            id: Self.betaAgentID,
            name: "Beta Codex",
            agentType: "codex",
            models: [ModelOption(id: "gpt-6.3-astra", displayName: "Codex 6.3 Astra")]
        )
        let betaFull = LodyCatalogSnapshot(
            workspaceID: Self.wsBeta.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: [betaAgent],
            localProjects: Self.makeProjects(count: 2),
            linkedGitHubRepos: ["acme/beta-repo"]
        )

        let alphaID = Self.wsAlpha.id
        let detector = ScriptedCatalogEnvironment { ws in
            if ws == alphaID {
                try? await Task.sleep(for: .milliseconds(120))
                return alphaFull
            }
            return betaFull
        }
        let (coord, _) = makeCoordinator(settings: settings, cachedCatalog: nil, detector: detector)

        let firstRefresh = Task { await coord.refreshLodyCatalog() }
        try? await Task.sleep(for: .milliseconds(25))
        // 在 wsAlpha 刷新尚未返回时切到 wsBeta 并触发刷新
        coord.settings.lodyConfig.workspace = Self.wsBeta.id
        let secondRefresh = Task { await coord.refreshLodyCatalog() }

        await firstRefresh.value
        await secondRefresh.value

        #expect(coord.lodyCatalog?.workspaceID == Self.wsBeta.id)
        #expect(coord.lodyCatalog?.agentConfigs.map(\.id) == [Self.betaAgentID])
    }
}

import Foundation
import Testing
@testable import CollabDockCore

/// 回归测试：Lody 目录抓取与部分结果合并边界（全部使用脱敏占位数据）。
@Suite("SPEC — Lody catalog fetch & safe merge semantics")
struct LodyCatalogRefreshSpecTests {
    static let wsAlpha = LodyWorkspaceOption(id: "ws-alpha-1111", name: "Acme Alpha", slug: "acme-alpha")
    static let wsBeta = LodyWorkspaceOption(id: "ws-beta-2222", name: "Acme Beta", slug: "acme-beta")

    static let codexUUID = "11111111-2222-4333-8444-555555555555"
    static let claudeUUID = "22222222-3333-4444-8555-666666666666"
    static let betaAgentUUID = "33333333-4444-4555-8666-777777777777"

    static let codexInitial = LodyAgentConfigOption(
        id: codexUUID,
        name: "Codex",
        agentType: "codex",
        models: [
            ModelOption(id: "gpt-5.3-codex", displayName: "GPT-5.3 Codex")
        ],
        modes: [
            AgentModeOption(id: "read-only", displayName: "Read-only"),
            AgentModeOption(id: "agent-auto-review", displayName: "Agent (auto review)"),
            AgentModeOption(id: "custom-fast", displayName: "Custom Fast")
        ],
        effortOptionKey: "reasoning_effort",
        reasoningEffortValues: ["low", "medium", "high", "xhigh"],
        readOnlyModeID: "read-only",
        availabilityState: "available"
    )

    static let claudeInitial = LodyAgentConfigOption(
        id: claudeUUID,
        name: "Claude Code",
        agentType: "claude",
        models: [
            ModelOption(id: "opus", displayName: "Claude Opus")
        ],
        modes: [
            AgentModeOption(id: "plan", displayName: "Plan"),
            AgentModeOption(id: "auto", displayName: "Auto")
        ],
        effortOptionKey: "effort",
        reasoningEffortValues: ["low", "medium", "high"],
        readOnlyModeID: "plan",
        availabilityState: "available"
    )

    static let alphaCatalog = LodyCatalogSnapshot(
        workspaceID: wsAlpha.id,
        workspaces: [wsAlpha, wsBeta],
        agentConfigs: [codexInitial, claudeInitial],
        localProjects: [
            LodyLocalProjectOption(id: "lp-1", name: "backend", rootPath: "/Users/dev/code/backend", repositoryFullName: "acme/backend")
        ],
        linkedGitHubRepos: ["acme/backend"],
        fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )

    private func lodyProbe(_ path: String) -> CLIProbeStatus {
        CLIProbeStatus(name: "lody", isInstalled: true, executablePath: path)
    }

    @Test("The first listed workspace is not necessarily the default when the Agent request fails")
    func unknownDefaultDoesNotDiscardCachedAgents() async throws {
        let runner = FakeProcessRunner()
        runner.on("lody", ["workspace", "list", "--json"], stdout: """
        {"ok":true,"workspaces":[{"id":"ws-beta-2222"},{"id":"ws-alpha-1111"}]}
        """)
        let result = await EnvironmentDetector(runner: runner).fetchLodyCatalog(
            lodyProbe: lodyProbe("/usr/bin/lody"), resolvedPATH: "/usr/bin"
        )
        let incoming = try #require(result)
        let merged = LodyCatalogSnapshot.mergingRefresh(previous: Self.alphaCatalog, incoming: incoming)
        #expect(merged.workspaceID == Self.wsAlpha.id)
        #expect(merged.agentConfigs == Self.alphaCatalog.agentConfigs)
        #expect(merged.workspaces.first?.id == Self.wsBeta.id)
    }

    @Test("A successful empty list removes the last project or repo, while a failed list keeps the cache")
    func confirmedEmptyRoutingLists() async throws {
        for success in [false, true] {
            let runner = FakeProcessRunner()
            runner.on("lody", ["agent-config", "list", "--json"], stdout: """
            {"ok":true,"workspaceId":"ws-alpha-1111","items":[]}
            """)
            runner.on("lody", ["project", "list", "--json"],
                      stdout: #"{"ok":true,"result":{"workspaces":[{"projects":[]}]}}"#, exitCode: success ? 0 : 1)
            runner.on("lody", ["github", "list", "--json"],
                      stdout: success ? #"{"ok":true,"repositories":[]}"# : #"{"ok":false,"repositories":[]}"#)
            let fetched = await EnvironmentDetector(runner: runner).fetchLodyCatalog(
                lodyProbe: lodyProbe("/usr/bin/lody"), resolvedPATH: "/usr/bin"
            )
            let merged = LodyCatalogSnapshot.mergingRefresh(previous: Self.alphaCatalog, incoming: try #require(fetched))
            #expect(merged.agentConfigs == Self.alphaCatalog.agentConfigs)
            #expect(merged.localProjects.isEmpty == success)
            #expect(merged.linkedGitHubRepos.isEmpty == success)
        }
    }

    @Test("Repeated IDs from the CLI or old cache do not break the next refresh")
    func duplicateAgentIDs() throws {
        let response = """
        {"workspaceId":"ws-alpha-1111","items":[{"id":"\(Self.codexUUID)","name":"Codex"},{"id":"\(Self.codexUUID)"}]}
        """
        let parsed = try #require(EnvironmentDetector.parseLodyAgentConfigsOutput(response))
        try #require(parsed.agentConfigs.count == 1)
        let old = LodyCatalogSnapshot(workspaceID: Self.wsAlpha.id, agentConfigs: [Self.codexInitial, Self.codexInitial])
        let merged = LodyCatalogSnapshot.mergingRefresh(previous: old, incoming: parsed)
        #expect(merged.agentConfigs.first?.models == Self.codexInitial.models)
    }

    @Test("A partial Agent payload cannot replace a cached display name with its raw ID")
    func incompleteNameAndRefreshedModes() throws {
        let response = """
        {"items":[{"id":"\(Self.codexUUID)","runConfig":{"modes":[{"id":"agent"}]}}],"workspaceId":"ws-alpha-1111"}
        """
        let incoming = try #require(EnvironmentDetector.parseLodyAgentConfigsOutput(response))
        let merged = LodyCatalogSnapshot.mergingRefresh(previous: Self.alphaCatalog, incoming: incoming)
        let agent = try #require(merged.agentConfigs.first)
        #expect(agent.name == "Codex")
        #expect(agent.modes.map(\.id) == ["agent"])
        #expect(agent.readOnlyModeID == nil)
    }

    @Test("fetchLodyCatalog resolves workspaceID to the explicitly requested workspace when agent-config list fails")
    func explicitWorkspacePreservedWhenAgentsFail() async throws {
        let bins = try FakeBinaries(["lody"])
        defer { bins.cleanup() }
        let r = FakeProcessRunner()
        r.on("lody", ["agent-config", "list", "--json", "--workspace", "acme-beta"], stdout: #"{"ok":false,"error":"temporary rpc error"}"#, exitCode: 1)
        r.on("lody", ["workspace", "list", "--json"], stdout: #"{"ok":true,"workspaces":[{"id":"ws-alpha-1111","name":"Acme Alpha","slug":"acme-alpha"},{"id":"ws-beta-2222","name":"Acme Beta","slug":"acme-beta"}]}"#)
        r.on("lody", ["project", "list", "--json"], stdout: #"{"ok":true,"projects":[{"localProjectId":"lp-1","name":"backend","rootPath":"/Users/dev/code/backend"}]}"#)

        let fetched = await EnvironmentDetector(runner: r).fetchLodyCatalog(
            lodyProbe: lodyProbe(bins.path("lody")),
            workspace: "acme-beta",
            resolvedPATH: "/usr/bin"
        )

        #expect(fetched != nil)
        #expect(fetched?.workspaceID == "ws-beta-2222", "must resolve requested workspace slug instead of blindly taking workspaces.first")
        #expect(fetched?.agentConfigs.isEmpty == true)
        #expect(fetched?.workspaces.count == 2)
        #expect(fetched?.localProjects.count == 1)
    }

    @Test("fetchLodyCatalog ignores non-zero exit stdout and ok:false payloads")
    func rejectsFailedExitAndOkFalsePayloads() async throws {
        let bins = try FakeBinaries(["lody"])
        defer { bins.cleanup() }
        let r = FakeProcessRunner()
        // 即使 stdout 里恰好带了 items，非零退出也必须视为失败而不是有效目录
        r.on(
            "lody",
            ["agent-config", "list", "--json"],
            stdout: #"{"ok":true,"workspaceId":"ws-alpha-1111","items":[{"id":"stale","name":"Stale"}]}"#,
            exitCode: 1
        )
        r.on("lody", ["workspace", "list", "--json"], stdout: #"{"ok":false,"workspaces":[{"id":"ws-alpha-1111","name":"Acme Alpha"}]}"#, exitCode: 0)
        r.on("lody", ["project", "list", "--json"], stdout: #"{"ok":false,"projects":[{"localProjectId":"lp-1","name":"backend","rootPath":"/Users/dev/code/backend"}]}"#, exitCode: 0)

        let fetched = await EnvironmentDetector(runner: r).fetchLodyCatalog(
            lodyProbe: lodyProbe(bins.path("lody")),
            workspace: nil,
            resolvedPATH: "/usr/bin"
        )
        #expect(fetched == nil)
        #expect(EnvironmentDetector.parseLodyAgentConfigsOutput(#"{"ok":false,"workspaceId":"ws-alpha-1111","items":[]}"#) == nil)
    }

    @Test("parseLodyAgentConfigsOutput tolerates preamble log lines containing braces before multi-line JSON")
    func parsesMultiLineJSONAfterBracedPreamble() {
        let output = """
        [ws] transport connected {mode: "streams"}
        {"event":"handshake","ok":true}
        {
          "ok": true,
          "workspaceId": "ws-alpha-1111",
          "items": [
            {
              "id": "\(Self.codexUUID)",
              "name": "Codex",
              "agentType": "codex",
              "runConfig": {
                "models": [
                  { "id": "gpt-6.3-astra", "name": "Codex 6.3 Astra" }
                ],
                "modes": [
                  { "id": "agent", "name": "Agent" }
                ]
              }
            }
          ]
        }
        """

        let parsed = EnvironmentDetector.parseLodyAgentConfigsOutput(output)
        #expect(parsed?.workspaceID == "ws-alpha-1111")
        #expect(parsed?.agentConfigs.count == 1)
        #expect(parsed?.agentConfigs.first?.models.map(\.id) == ["gpt-6.3-astra"])
    }

    @Test("Same-workspace merge preserves valid agents, dynamic models and live modes when incoming agents are empty")
    func sameWorkspacePreservesAgentsOnEmptyPartialRefresh() {
        let partial = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha],
            agentConfigs: [],
            localProjects: (1...16).map {
                LodyLocalProjectOption(id: "lp-\($0)", name: "proj-\($0)", rootPath: "/Users/dev/code/proj-\($0)")
            },
            linkedGitHubRepos: [],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )

        let merged = LodyCatalogSnapshot.mergingRefresh(
            previous: Self.alphaCatalog,
            incoming: partial,
            requestedWorkspace: nil
        )

        #expect(merged.workspaceID == Self.wsAlpha.id)
        #expect(merged.agentConfigs == Self.alphaCatalog.agentConfigs)
        #expect(merged.localProjects.count == 16, "still adopts freshly fetched projects")
        #expect(merged.linkedGitHubRepos == ["acme/backend"])
    }

    @Test("Same-workspace merge preserves per-agent cached models & live modes on partial agent payload, then updates on full refresh")
    func sameWorkspacePreservesPerAgentModelsAndModesThenUpdates() {
        let incompleteCodex = LodyAgentConfigOption(
            id: Self.codexUUID,
            name: "Codex",
            agentType: "codex",
            models: [],
            modes: [],
            effortOptionKey: nil,
            reasoningEffortValues: [],
            readOnlyModeID: nil,
            availabilityState: "available"
        )
        let partialAgents = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: [incompleteCodex, Self.claudeInitial],
            localProjects: Self.alphaCatalog.localProjects,
            linkedGitHubRepos: ["acme/backend"],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )

        let preserved = LodyCatalogSnapshot.mergingRefresh(
            previous: Self.alphaCatalog,
            incoming: partialAgents,
            requestedWorkspace: "acme-alpha"
        )
        let codexAfterPartial = preserved.agentConfigs.first { $0.id == Self.codexUUID }
        #expect(codexAfterPartial?.models.map(\.id) == ["gpt-5.3-codex"])
        #expect(codexAfterPartial?.modes.map(\.id) == ["read-only", "agent-auto-review", "custom-fast"])
        #expect(codexAfterPartial?.effortOptionKey == "reasoning_effort")
        #expect(codexAfterPartial?.reasoningEffortValues == ["low", "medium", "high", "xhigh"])

        // 后续完整刷新返回 Codex 新模型 6.3 Astra 与新模式，必须正常更新
        let updatedCodex = LodyAgentConfigOption(
            id: Self.codexUUID,
            name: "Codex",
            agentType: "codex",
            models: [
                ModelOption(id: "gpt-5.3-codex", displayName: "GPT-5.3 Codex"),
                ModelOption(id: "gpt-6.3-astra", displayName: "Codex 6.3 Astra")
            ],
            modes: [
                AgentModeOption(id: "read-only", displayName: "Read-only"),
                AgentModeOption(id: "agent", displayName: "Agent")
            ],
            effortOptionKey: "reasoning_effort",
            reasoningEffortValues: ["low", "medium", "high", "xhigh", "max"],
            readOnlyModeID: "read-only",
            availabilityState: "available"
        )
        let fullRefresh = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: [updatedCodex, Self.claudeInitial],
            localProjects: Self.alphaCatalog.localProjects,
            linkedGitHubRepos: ["acme/backend"],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_300)
        )

        let updated = LodyCatalogSnapshot.mergingRefresh(
            previous: preserved,
            incoming: fullRefresh,
            requestedWorkspace: "acme-alpha"
        )
        let codexAfterFull = updated.agentConfigs.first { $0.id == Self.codexUUID }
        #expect(codexAfterFull?.models.map(\.id) == ["gpt-5.3-codex", "gpt-6.3-astra"])
        #expect(codexAfterFull?.modes.map(\.id) == ["read-only", "agent"])
        #expect(codexAfterFull?.reasoningEffortValues == ["low", "medium", "high", "xhigh", "max"])
    }

    @Test("Switching workspace never carries over previous workspace's agents or linked repos")
    func workspaceSwitchNeverLeaksPreviousAgents() {
        let betaPartial = LodyCatalogSnapshot(
            workspaceID: Self.wsBeta.id,
            workspaces: [Self.wsAlpha, Self.wsBeta],
            agentConfigs: [],
            localProjects: Self.alphaCatalog.localProjects,
            linkedGitHubRepos: [],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_400)
        )

        let switchedByRequest = LodyCatalogSnapshot.mergingRefresh(
            previous: Self.alphaCatalog,
            incoming: betaPartial,
            requestedWorkspace: Self.wsBeta.id
        )
        #expect(switchedByRequest.workspaceID == Self.wsBeta.id)
        #expect(switchedByRequest.agentConfigs.isEmpty)
        #expect(switchedByRequest.linkedGitHubRepos.isEmpty)
        #expect(switchedByRequest.workspaces.count == 2)

        // 即使默认工作区（requestedWorkspace == nil）在 Lody CLI 侧切换为 beta，也绝不串用 alpha 的 agent
        let switchedByDefault = LodyCatalogSnapshot.mergingRefresh(
            previous: Self.alphaCatalog,
            incoming: betaPartial,
            requestedWorkspace: nil
        )
        #expect(switchedByDefault.workspaceID == Self.wsBeta.id)
        #expect(switchedByDefault.agentConfigs.isEmpty)
        #expect(switchedByDefault.linkedGitHubRepos.isEmpty)

        // 切区辅助方法只剥离工作区专属字段，保留全局工作区列表与本地项目
        let cleared = Self.alphaCatalog.clearedForWorkspaceSwitch(to: "acme-beta")
        #expect(cleared.workspaceID == Self.wsBeta.id)
        #expect(cleared.agentConfigs.isEmpty)
        #expect(cleared.linkedGitHubRepos.isEmpty)
        #expect(cleared.workspaces == Self.alphaCatalog.workspaces)
        #expect(cleared.localProjects == Self.alphaCatalog.localProjects)
    }

    @Test("First-time refresh with no previous cache keeps partial incoming snapshot without crashing")
    func firstTimeNoCacheFallback() {
        let partial = LodyCatalogSnapshot(
            workspaceID: Self.wsAlpha.id,
            workspaces: [Self.wsAlpha],
            agentConfigs: [],
            localProjects: Self.alphaCatalog.localProjects,
            linkedGitHubRepos: [],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_500)
        )

        let result = LodyCatalogSnapshot.mergingRefresh(
            previous: nil,
            incoming: partial,
            requestedWorkspace: nil
        )
        #expect(result == partial)
    }

    @Test("Legacy cached LodyAgentConfigOption without hasLiveModes decodes cleanly and preserves round-trip")
    func legacyAgentConfigDecodingAndRoundTrip() throws {
        let legacyJSON = Data("""
        {
          "id": "\(Self.codexUUID)",
          "name": "Codex",
          "agentType": "codex",
          "models": [{ "id": "gpt-5.3-codex", "displayName": "GPT-5.3 Codex" }],
          "modes": [{ "id": "custom-fast", "displayName": "Custom Fast" }]
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(LodyAgentConfigOption.self, from: legacyJSON)
        #expect(decodedLegacy.hasLiveModes == true)
        #expect(decodedLegacy.modes.map(\.id) == ["custom-fast"])

        let fallbackOnly = LodyAgentConfigOption(id: Self.codexUUID, name: "Codex", agentType: "codex", models: [], modes: [])
        #expect(fallbackOnly.hasLiveModes == false)
        let roundTripped = try JSONDecoder().decode(LodyAgentConfigOption.self, from: JSONEncoder().encode(fallbackOnly))
        #expect(roundTripped == fallbackOnly)
        #expect(roundTripped.hasLiveModes == false)
    }
}

import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// Real dispatch path, with a local fake for the Aries v1 wire format and Git.
private actor EffortService: AriesTransport, ProcessRunner {
    private(set) var configs: [[String: String]] = []
    private(set) var keys: [String] = []
    private(set) var followUps = 0
    var loseFirstReply = false

    func timeOutNextCreation() { loseFirstReply = true }

    func run(executablePath: String, arguments: [String], environment: [String: String],
             timeoutSeconds: TimeInterval) async -> ProcessOutput {
        .init(exitCode: 0, stdout: String(repeating: "a", count: 40), stderr: "")
    }

    func request(_ body: Data) async throws -> Data {
        let req = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        switch req?["type"] as? String {
        case "get_providers_snapshot_request":
            return Data(#"""
            {"entries":[{"provider":"codex","signedIn":true,"status":"ready","models":[
              {"id":"basic","thinkingOptions":[{"id":"low","label":"Low"}]},
              {"id":"advanced","isDefault":true,"defaultThinkingOptionId":"high","thinkingOptions":[
                {"id":"high","label":"High"},{"id":"ultra","label":"Ultra"},
                {"id":"persistent","label":"Persistent"},{"id":"custom-level","label":"Custom"}]},
              {"id":"plain","thinkingOptions":[]}
            ]}]}
            """#.utf8)
        case "workspace.create.request":
            guard let agent = req?["agent"] as? [String: Any],
                  let config = agent["config"] as? [String: String],
                  let key = req?["idempotencyKey"] as? String else { throw AriesError.invalidResponse }
            configs.append(config)
            keys.append(key)
            if loseFirstReply {
                loseFirstReply = false
                throw AriesError.timedOut
            }
            return Data(#"{"agent":{"id":"review-1","cwd":"/Users/dev/code/isolated"}}"#.utf8)
        case "fetch_agent_request":
            return Data(#"{"agent":{"id":"review-1","status":"idle","cwd":"/Users/dev/code/isolated","model":"advanced","lastUsage":{"contextWindowUsedTokens":123}}}"#.utf8)
        case "send_agent_message_request":
            followUps += 1
            return Data(#"{"agentId":"review-1"}"#.utf8)
        default: throw AriesError.rejected
        }
    }
}

@Suite("Aries model-specific reasoning effort")
@MainActor
struct AriesEffortSpecTests {
    let sha = String(repeating: "a", count: 40)

    // Decode persisted preferences and plans so pre-feature data and new IDs go through the real Codable path.
    private func makeApp(_ rpc: EffortService, model: String, effort: String?) throws -> AppCoordinator {
        var saved = ["defaultEngine":"aries", "ariesProvider":"codex", "ariesModel":model, "defaultEffort":"low"]
        saved["ariesEffort"] = effort
        let settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(saved))
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(settings),
            detector: StaticEnvironment(), taskStore: MemoryTaskStore(), connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: rpc),
            systemIntegration: RecordingSystemIntegration())
        app.items = [AppFixtures.prItem(sha: sha)]
        return app
    }

    private func cardPlan(_ app: AppCoordinator, override: String? = nil) throws -> ExecutionPlan {
        let item = try #require(app.items.first)
        var plan = app.defaultPlan(for: item)
        plan.targetDirectoryOverride = "/Users/dev/code/backend"
        guard let override else { return plan }
        var data = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        data["ariesEffort"] = override
        return try JSONDecoder().decode(ExecutionPlan.self, from: JSONSerialization.data(withJSONObject: data))
    }

    @Test("A fresh or re-review card sends the exact selected option and records it without changing defaults",
          arguments: ["ultra", "persistent", "custom-level"])
    func explicitSelection(level: String) async throws {
        let rpc = EffortService()
        let app = try makeApp(rpc, model: "advanced", effort: "high")
        defer { app.stopLifecycle() }
        if level == "persistent" {
            app.items[0].previousReview = PreviousReviewContext(previousItemID: "previous", reviewedHeadSHA: "old",
                reviewedAt: Date(), engine: .lody, model: "other", sessionID: "old-session")
        }
        await app.refreshAriesProviders()
        let plan = try cardPlan(app, override: level)
        await app.confirmAndRun(itemID: app.items[0].id, plan: plan)?.value
        let config = try #require(await rpc.configs.first)
        #expect(config["model"] == "advanced")
        #expect(config["thinkingOptionId"] == level)
        #expect(config["modeId"] == nil)
        let saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(app.settings)) as? [String: Any])
        #expect(saved["ariesEffort"] as? String == "high")
        #expect(app.settings.defaultEffort == .low)
        let runs = try JSONDecoder().decode([ReviewUsageRun].self, from: JSONEncoder().encode(app.usageRuns))
        #expect(UsageAggregator.exportCSV(runs: runs, currency: .usd).contains(",\(level),"))
    }

    @Test("Cold auto-start honors Aries defaults for explicit and provider-default models",
          arguments: ["advanced", "default"])
    func autoStart(model: String) async throws {
        let rpc = EffortService()
        let app = try makeApp(rpc, model: model, effort: "persistent")
        defer { app.stopLifecycle() }
        let plan = try cardPlan(app)
        await app.confirmAndRun(itemID: app.items[0].id, plan: plan, autoStarted: true)?.value
        let config = try #require(await rpc.configs.first)
        #expect(config["thinkingOptionId"] == "persistent")
        #expect(config["model"] == (model == "default" ? nil : model))
        #expect(app.defaultPlan(for: app.items[0], engine: .lody).effort == .low)
    }

    @Test("Old settings use Aries defaults, even when Lody has a preferred effort", arguments: ["advanced", "plain"])
    func followProvider(model: String) async throws {
        let rpc = EffortService()
        let app = try makeApp(rpc, model: model, effort: nil)
        defer { app.stopLifecycle() }
        await app.refreshAriesProviders()
        let plan = try cardPlan(app)
        await app.confirmAndRun(itemID: app.items[0].id, plan: plan)?.value
        let config = try #require(await rpc.configs.first)
        #expect(config["thinkingOptionId"] == nil)
    }

    @Test("An unavailable choice must never fall back or borrow options from another model",
          arguments: ["basic", "plain"])
    func stalePreference(model: String) async throws {
        let rpc = EffortService()
        let app = try makeApp(rpc, model: model, effort: "ultra")
        defer { app.stopLifecycle() }
        let plan = try cardPlan(app)
        await app.confirmAndRun(itemID: app.items[0].id, plan: plan, autoStarted: true)?.value
        #expect(await rpc.configs.isEmpty)
        #expect(app.items.first?.status == .failed)
        #expect(app.usageRuns.isEmpty)
    }

    @Test("Only retries with the same effort can reuse a timed-out creation key", arguments: ["high", "ultra"])
    func retry(level: String) async throws {
        let rpc = EffortService()
        let app = try makeApp(rpc, model: "advanced", effort: "high")
        defer { app.stopLifecycle() }
        let id = app.items[0].id
        await app.refreshAriesProviders()
        await rpc.timeOutNextCreation()
        let first = try cardPlan(app)
        await app.confirmAndRun(itemID: id, plan: first)?.value
        #expect(app.items.first?.status == .failed)
        app.retryFailedItem(id: id)
        let next = try cardPlan(app, override: level)
        await app.confirmAndRun(itemID: id, plan: next)?.value
        let keys = await rpc.keys
        try #require(keys.count == 2)
        #expect((keys[0] == keys[1]) == (level == "high"))
    }

    @Test("A continuation retains the remote session configuration across commits", arguments: [false, true])
    func continueSession(newCommit: Bool) async throws {
        let rpc = EffortService()
        let app = try makeApp(rpc, model: "plain", effort: "ultra")
        defer { app.stopLifecycle() }
        app.items[0].previousReview = PreviousReviewContext(previousItemID: "previous",
            reviewedHeadSHA: newCommit ? String(repeating: "b", count: 40) : sha,
            reviewedAt: Date(), engine: .aries, model: "advanced", sessionID: "review-1")
        let plan = try cardPlan(app)
        #expect(plan.continuityMode == .continueSessionIncremental)
        #expect(plan.model == "advanced")
        #expect(plan.ariesEffort == nil)
        await app.confirmAndRun(itemID: app.items[0].id, plan: plan)?.value
        #expect(await rpc.configs.isEmpty)
        #expect(await rpc.followUps == 1)
    }
}

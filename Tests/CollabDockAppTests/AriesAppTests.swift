import Foundation
import Testing
@testable import CollabDockCore
@testable import CollabDockApp

private actor ReviewServiceStub: AriesTransport, ProcessRunner {
    private(set) var calls: [String] = []
    let state: String
    init(state: String = "idle") { self.state = state }

    func run(executablePath: String, arguments: [String], environment: [String: String],
             timeoutSeconds: TimeInterval) async -> ProcessOutput {
        .init(exitCode: 0, stdout: String(repeating: "a", count: 40), stderr: "")
    }

    func request(_ body: Data) async throws -> Data {
        let message = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let type = message?["type"] as? String ?? ""
        calls.append(type)
        switch type {
        case "get_providers_snapshot_request":
            return Data(#"{"entries":[{"provider":"codex","status":"ready","signedIn":true}]}"#.utf8)
        case "workspace.create.request":
            return Data(#"{"agent":{"id":"review-1","cwd":"/Users/dev/code/isolated"}}"#.utf8)
        case "fetch_agent_request":
            return Data(#"{"agent":{"id":"review-1","status":"\#(state)","model":"example","lastUsage":{"contextWindowUsedTokens":123}}}"#.utf8)
        case "cancel_agent_request":
            return Data("{}".utf8)
        default: throw AriesError.rejected
        }
    }
}

@Suite("Aries in CollabDock")
@MainActor
struct AriesAppTests {
    let sha = String(repeating: "a", count: 40)

    @Test func savedPreferenceIsExplicit() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(old.defaultEngine == .lody)
        #expect(old.ariesProvider == "codex")
        var settings = AppSettings(defaultEngine: .aries)
        settings.ariesProvider = "example"
        settings.ariesModel = "model-x"
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(saved.defaultEngine == .aries)
        #expect(saved.ariesProvider == "example")
        #expect(saved.ariesModel == "model-x")
    }

    @Test func reReviewUsesOnlyMatchingAgentAndHead() {
        let app = AppCoordinator(previewMode: true, autoStart: false)
        var item = AppFixtures.prItem(sha: sha)
        for engine in AgentEngine.selectableEngines {
            for previous in [sha, "other"] {
                item.previousReview = PreviousReviewContext(previousItemID: "previous", reviewedHeadSHA: previous,
                    reviewedAt: Date(), engine: engine, model: "original", sessionID: "review-1")
                let plan = app.defaultPlan(for: item, engine: .aries)
                let mayContinue = engine == .aries && previous == sha
                #expect((plan.continuityMode == .continueSessionIncremental) == mayContinue)
                #expect(plan.lodyAgentConfig == nil)
                #expect(plan.model == (mayContinue ? "original" : "default"))
                #expect((app.defaultPlan(for: item).continuityMode == .continueSessionIncremental) == (engine == .lody))
            }
        }
    }

    @Test(arguments: [false, true])
    func dispatchAndTrack(auto: Bool) async throws {
        let rpc = ReviewServiceStub(state: auto ? "running" : "idle")
        let system = RecordingSystemIntegration()
        let settings = AppSettings(defaultEngine: auto ? .aries : .lody)
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(settings),
            detector: StaticEnvironment(), taskStore: MemoryTaskStore(), connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: rpc),
            systemIntegration: system)
        let item = AppFixtures.prItem(sha: sha)
        app.items = [item]
        await app.refreshAriesProviders()
        #expect(app.ariesProviders.map(\.id) == ["codex"])
        var plan = app.defaultPlan(for: item, engine: auto ? nil : .aries)
        #expect(plan.engine == .aries)
        #expect(plan.ariesProvider == "codex")
        plan.targetDirectoryOverride = "/Users/dev/code/backend"
        await app.confirmAndRun(itemID: item.id, plan: plan, autoStarted: auto)?.value
        #expect(app.settings.defaultEngine == settings.defaultEngine)
        #expect(app.settings.lodyConfig == settings.lodyConfig)
        #expect(app.items.first?.sessionHandle?.engine == .aries)
        #expect(app.items.first?.wasAutoStarted == auto)
        app.openHandoff(for: app.items[0])
        #expect(system.handoffs == ["review-1"])
        if auto {
            app.stopAndReconfigureItem(id: item.id)
            for _ in 0..<100 {
                if await rpc.calls.contains("cancel_agent_request") { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await rpc.calls.contains("cancel_agent_request"))
            #expect(app.items.first?.status == .pendingConfirmation)
        } else {
            for _ in 0..<100 {
                if app.usageRuns.first?.syncedAt != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(app.items.first?.remoteSessionStatus == .completed)
            #expect(app.usageRuns.first?.usage.totalTokens == 123)
            #expect(app.usageRuns.first?.displayModelKey == "Aries · example")
        }
    }
}

extension AriesAppTests {
    @Test("Auto-start must not substitute another provider or model when the saved choice is unavailable",
          arguments: ["other-provider", "codex"])
    func unavailableAriesTargetFailsClosed(provider: String) async {
        let rpc = ReviewServiceStub()
        // The service only has Codex ready and no selectable models.
        let settings = AppSettings(defaultEngine: .aries, ariesProvider: provider, ariesModel: "saved-model")
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(settings),
            detector: StaticEnvironment(), taskStore: MemoryTaskStore(), connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: rpc),
            systemIntegration: RecordingSystemIntegration())
        let item = AppFixtures.prItem(sha: sha)
        app.items = [item]
        // A cold start can schedule auto-review before the asynchronous catalog returns.
        #expect(app.defaultPlan(for: item).model == "saved-model")
        await app.refreshAriesProviders()
        var plan = app.defaultPlan(for: item)
        #expect(plan.ariesProvider == provider)
        #expect(plan.model == "saved-model")
        plan.targetDirectoryOverride = "/Users/dev/code/backend"
        await app.confirmAndRun(itemID: item.id, plan: plan, autoStarted: true)?.value
        #expect(app.items.first?.status == .failed)
        #expect(app.items.first?.sessionHandle == nil)
        #expect(await !rpc.calls.contains("workspace.create.request"))
        #expect(app.usageRuns.isEmpty)
    }

    @Test("Notification Stop must survive a reload and detach the canceled Aries session",
          arguments: [RemoteSessionStatus.running, .waitingPermission])
    func ariesStopSurvivesReload(state: RemoteSessionStatus) async {
        let system = RecordingSystemIntegration()
        let rpc = ReviewServiceStub()
        var item = AppFixtures.prItem(sha: sha, status: .draftReady)
        item.wasAutoStarted = true
        item.remoteSessionStatus = state
        item.sessionID = "review-1"
        item.sessionHandle = AgentSessionHandle(engine: .aries, sessionID: "review-1",
            workspacePath: "/Users/dev/code/isolated", launchMode: .nativeBackgroundSession)
        let store = MemoryTaskStore(items: [item])
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(),
            detector: StaticEnvironment(), taskStore: store, connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: rpc),
            systemIntegration: system)
        await app.loadPersistedItems()
        system.onNotificationAction?(item.id, .stop)
        #expect(await eventually { await rpc.calls.contains("cancel_agent_request") })
        #expect(app.items.first?.status == .pendingConfirmation)
        #expect(await eventually { await store.items[item.id]?.status == .pendingConfirmation })
        await app.loadPersistedItems()
        #expect(app.items.first?.status == .pendingConfirmation)
        #expect(app.items.first?.remoteSessionStatus == nil)
        #expect(app.items.first?.sessionID == nil)
        #expect(app.items.first?.sessionHandle == nil)
    }
}

import Foundation
import Testing
@testable import CollabDockCore
@testable import CollabDockApp

private actor ReviewServiceStub: AriesTransport, ProcessRunner {
    private(set) var calls: [String] = []
    private(set) var renamedTitles: [String] = []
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
        case "update_agent_request":
            guard message?["agentId"] as? String == "review-1", let name = message?["name"] as? String else {
                throw AriesError.rejected
            }
            renamedTitles.append(name)
            return Data(#"{"agent":{"id":"review-1","titleCustom":true}}"#.utf8)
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

    @Test func reReviewUsesMatchingAgentAcrossValidHeads() {
        let app = AppCoordinator(previewMode: true, autoStart: false)
        var item = AppFixtures.prItem(sha: sha)
        for engine in AgentEngine.selectableEngines {
            for previous in [sha, String(repeating: "b", count: 40), "other", ""] {
                item.previousReview = PreviousReviewContext(previousItemID: "previous", reviewedHeadSHA: previous,
                    reviewedAt: Date(), engine: engine, model: "original", sessionID: "review-1")
                let plan = app.defaultPlan(for: item, engine: .aries)
                let mayContinue = engine == .aries && previous.count == 40
                #expect((plan.continuityMode == .continueSessionIncremental) == mayContinue)
                #expect(plan.lodyAgentConfig == nil)
                #expect(plan.model == (mayContinue ? "original" : "default"))
                #expect((app.defaultPlan(for: item).continuityMode == .continueSessionIncremental) == (engine == .lody))
            }
        }
    }

    @Test func newHeadNeedsUsableOriginalSessionID() {
        let app = AppCoordinator(previewMode: true, autoStart: false)
        var item = AppFixtures.prItem(sha: sha)
        for id in [nil, "", " \n "] {
            item.previousReview = PreviousReviewContext(previousItemID: "previous",
                reviewedHeadSHA: String(repeating: "b", count: 40), reviewedAt: Date(),
                engine: .aries, model: "original", sessionID: id)
            #expect(app.defaultPlan(for: item, engine: .aries).continuityMode == .freshSessionIncremental)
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

/// Aries keeps successful creations by idempotency key after cancellation.
/// A repeated key returns the previous agent without starting another review.
private actor AriesCreationStub: AriesTransport, ProcessRunner {
    private var creations: [String: String] = [:]
    private(set) var canceled: Set<String> = []
    private var loseFirstReply: Bool
    var creationCount: Int { creations.count }

    init(loseFirstReply: Bool) {
        self.loseFirstReply = loseFirstReply
    }

    func run(executablePath: String, arguments: [String], environment: [String: String],
             timeoutSeconds: TimeInterval) async -> ProcessOutput {
        .init(exitCode: 0, stdout: String(repeating: "a", count: 40), stderr: "")
    }

    func request(_ body: Data) async throws -> Data {
        guard let request = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw AriesError.invalidResponse
        }
        switch request["type"] as? String {
        case "get_providers_snapshot_request":
            return Data(#"{"entries":[{"provider":"codex","status":"ready","signedIn":true}]}"#.utf8)
        case "workspace.create.request":
            guard let key = request["idempotencyKey"] as? String, !key.isEmpty else {
                throw AriesError.invalidResponse
            }
            let id = creations[key] ?? "review-\(creations.count + 1)"
            creations[key] = id
            if loseFirstReply {
                loseFirstReply = false
                throw AriesError.timedOut
            }
            return agent(id)
        case "cancel_agent_request":
            guard let id = request["agentId"] as? String else { throw AriesError.invalidResponse }
            canceled.insert(id)
            return try JSONSerialization.data(withJSONObject: ["agentId": id])
        case "fetch_agent_request":
            guard let id = request["agentId"] as? String else { throw AriesError.invalidResponse }
            return agent(id)
        default: throw AriesError.rejected
        }
    }

    private func agent(_ id: String) -> Data {
        let phase = canceled.contains(id) ? "canceled" : "running"
        let status = canceled.contains(id) ? "idle" : "running"
        return Data(#"{"agent":{"id":"\#(id)","cwd":"/Users/dev/code/\#(id)","status":"\#(status)","execution":{"phase":"\#(phase)"}}}"#.utf8)
    }
}

extension AriesAppTests {
    enum SecondAction: Sendable, CaseIterable {
        case retryAfterTimeout, changeDirectoryAfterTimeout, restartAfterStop
    }

    @Test("Only retrying the same uncertain Aries creation may reuse its agent", arguments: SecondAction.allCases)
    func ariesCreationLifetime(action: SecondAction) async throws {
        let service = AriesCreationStub(loseFirstReply: action != .restartAfterStop)
        let settings = AppSettings(defaultEngine: .aries)
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(settings),
            detector: StaticEnvironment(), taskStore: MemoryTaskStore(), connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: service), runner: service),
            systemIntegration: RecordingSystemIntegration())
        defer { app.stopLifecycle() }
        let item = AppFixtures.prItem(sha: sha)
        app.items = [item]
        await app.refreshAriesProviders()
        var first = app.defaultPlan(for: item)
        first.targetDirectoryOverride = "/Users/dev/code/backend"
        await app.confirmAndRun(itemID: item.id, plan: first)?.value
        #expect(await service.creationCount == 1)
        if action == .restartAfterStop {
            #expect(app.items.first?.sessionID == "review-1")
            app.stopAndReconfigureItem(id: item.id)
            #expect(await eventually { await service.canceled.contains("review-1") })
        } else {
            #expect(app.items.first?.status == .failed)
            app.retryFailedItem(id: item.id)
        }
        let pending = try #require(app.items.first)
        #expect(pending.status == .pendingConfirmation)
        var next = app.defaultPlan(for: pending)
        next.targetDirectoryOverride = action == .changeDirectoryAfterTimeout
            ? "/Users/dev/code/second-checkout" : first.targetDirectoryOverride
        await app.confirmAndRun(itemID: item.id, plan: next)?.value
        let reuse = action == .retryAfterTimeout
        #expect(await service.creationCount == (reuse ? 1 : 2))
        #expect(app.items.first?.sessionID == (reuse ? "review-1" : "review-2"))
        #expect(app.items.first?.remoteSessionStatus == .running)
    }

    @Test("An old Stop notification cannot erase a finished review or reopen an archived card",
          arguments: [CollaborationTaskStatus.draftReady, .completed])
    func ariesStaleNotification(state: CollaborationTaskStatus) async {
        let system = RecordingSystemIntegration()
        let rpc = ReviewServiceStub()
        var item = AppFixtures.prItem(sha: sha, status: state)
        item.wasAutoStarted = true
        item.remoteSessionStatus = .completed
        item.sessionID = "review-1"
        item.sessionHandle = AgentSessionHandle(engine: .aries, sessionID: "review-1",
            workspacePath: "/Users/dev/code/isolated", launchMode: .nativeBackgroundSession)
        item.executionOutput = .structuredReply(.init(summary: "Reviewed", replyMarkdown: ""))
        let store = MemoryTaskStore(items: [item])
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(),
            detector: StaticEnvironment(), taskStore: store, connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: rpc),
            systemIntegration: system)
        await app.loadPersistedItems()
        system.onNotificationAction?(item.id, .stop)
        #expect(app.items.first?.status == state)
        #expect(app.items.first?.sessionHandle == item.sessionHandle)
        #expect(app.items.first?.executionOutput == item.executionOutput)
        #expect(await !rpc.calls.contains("cancel_agent_request"))
    }
}

/// Hold the first reply until after Stop. Aries may have created the workspace
/// even when the caller never received its reply.
private actor DelayedAriesReply: AriesTransport {
    let service = AriesCreationStub(loseFirstReply: false)
    let firstTimesOut: Bool
    private var requestCount = 0
    private var reply: CheckedContinuation<Void, Never>?
    var hasPendingReply: Bool { reply != nil }

    init(firstTimesOut: Bool) { self.firstTimesOut = firstTimesOut }

    func release() {
        reply?.resume()
        reply = nil
    }

    func request(_ body: Data) async throws -> Data {
        let message = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let data = try await service.request(body)
        guard message?["type"] as? String == "workspace.create.request" else { return data }
        requestCount += 1
        switch requestCount {
        case 1:
            await withCheckedContinuation { reply = $0 }
            if firstTimesOut { throw AriesError.timedOut }
        case 2 where !firstTimesOut:
            throw AriesError.timedOut
        default: break
        }
        return data
    }
}

extension AriesAppTests {
    @Test("A stopped workspace request cannot restore its retry key or erase the next attempt's key",
          arguments: [true, false])
    func ariesLateCreationReply(firstTimesOut: Bool) async throws {
        let rpc = DelayedAriesReply(firstTimesOut: firstTimesOut)
        let service = rpc.service
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(AppSettings(defaultEngine: .aries)),
            detector: StaticEnvironment(), taskStore: MemoryTaskStore(), connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: service),
            systemIntegration: RecordingSystemIntegration())
        defer { app.stopLifecycle() }
        let item = AppFixtures.prItem(sha: sha)
        app.items = [item]
        await app.refreshAriesProviders()
        var plan = app.defaultPlan(for: item)
        plan.targetDirectoryOverride = "/Users/dev/code/backend"
        let old = app.confirmAndRun(itemID: item.id, plan: plan)
        try #require(await eventually { await rpc.hasPendingReply })
        app.cancelRunningItem(id: item.id)
        #expect(app.items.first?.status == .pendingConfirmation)

        if !firstTimesOut {
            // B times out before A's late success. Retrying B must not start C.
            await app.confirmAndRun(itemID: item.id, plan: plan)?.value
            #expect(app.items.first?.status == .failed)
            #expect(await service.creationCount == 2)
        }
        await rpc.release()
        await old?.value
        if !firstTimesOut { app.retryFailedItem(id: item.id) }
        // For late timeout of A after Stop, this is a new B, never a retry of A.
        await app.confirmAndRun(itemID: item.id, plan: plan)?.value
        let actualCount = await service.creationCount
        #expect(actualCount == 2)
        #expect(app.items.first?.sessionID == "review-2")
    }
}

extension AriesAppTests {
    @Test("Aries and Lody use the same project PR title, including the saved prefix and 120-character cap",
          arguments: ["", "  🐱  ", " REV\nIEW123456 "], [true, false])
    func ariesTitleMatchesLody(prefix: String, worktree: Bool) async throws {
        let rpc = ReviewServiceStub()
        let settings = AppSettings(defaultEngine: worktree ? .lody : .aries, ariesWorktree: worktree)
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(settings),
            detector: StaticEnvironment(), taskStore: MemoryTaskStore(), connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: rpc), runner: rpc),
            systemIntegration: RecordingSystemIntegration())
        defer { app.stopLifecycle() }
        app.settings.lodyConfig.sessionTitlePrefix = prefix
        let base = AppFixtures.prItem(number: 482, sha: sha)
        let title = "  fix: retain [config.json] " + (worktree ? String(repeating: "👩‍💻", count: 130) : "on save  ")
        var item = CollaborationItem(id: base.id, platform: base.platform, itemKind: base.itemKind, scope: base.scope,
            externalRef: base.externalRef, title: title, url: base.url, author: base.author, triggeredBy: base.triggeredBy,
            triggerKind: base.triggerKind, payload: base.payload)
        if worktree {
            item.previousReview = PreviousReviewContext(previousItemID: "previous", reviewedHeadSHA: sha,
                reviewedAt: Date(), engine: .lody, sessionID: "old-session")
            item.reviewRound = 4
        }
        app.items = [item]
        var plan = app.defaultPlan(for: item, engine: .aries)
        plan.targetDirectoryOverride = "/Users/dev/code/backend"
        await app.confirmAndRun(itemID: item.id, plan: plan, autoStarted: !worktree)?.value
        let lodyTitle = LodyBackend(config: LodyConfig(sessionTitlePrefix: prefix))
            .formatSessionTitle(for: item, hasDedicatedProject: true)
        #expect(await rpc.renamedTitles == [String(lodyTitle.prefix(120))])
        #expect(app.items.first?.sessionID == "review-1")
        #expect(app.settings.lodyConfig.sessionTitlePrefix == prefix)
        #expect(app.settings.defaultEngine == settings.defaultEngine)
    }
}

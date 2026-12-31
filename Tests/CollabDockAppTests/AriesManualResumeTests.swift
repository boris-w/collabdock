import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// Archiving marks the last execution as canceled. Unarchiving only clears archivedAt.
private actor PreviousAriesTurn: AriesTransport, ProcessRunner {
    enum Scenario: Sendable {
        case canceled, archived, missingRef, waiting, pendingPermission, interrupted, wrongReply
        case stillArchived, becomesBusy, losesRef, restoreFails, changedDirectory, inbox, delayed
    }
    let scenario: Scenario
    private(set) var events: [String] = []
    private var restored = false
    private var sent = false
    private var pending: CheckedContinuation<Void, Never>?
    var isRestoring: Bool { pending != nil }
    func completeRestore() {
        pending?.resume()
        pending = nil
    }
    init(_ scenario: Scenario) { self.scenario = scenario }

    func run(executablePath: String, arguments: [String], environment: [String: String],
             timeoutSeconds: TimeInterval) async -> ProcessOutput {
        if arguments.contains("/Users/dev/code/review") && arguments.contains("refs/collabdock/pr-7^{commit}") {
            events.append("verify")
            if scenario == .missingRef || (restored && scenario == .losesRef) {
                return .init(exitCode: 1, stdout: "", stderr: "ref missing")
            }
        }
        return .init(exitCode: 0, stdout: String(repeating: "c", count: 40), stderr: "")
    }

    private func reply() throws -> Data {
        let phase = scenario == .interrupted ? "interrupted" : "canceled"
        var agent: [String: Any] = ["id": "old-agent", "cwd": "/Users/dev/code/review",
            "status": sent || (restored && scenario == .becomesBusy) ? "running" : "idle",
            "execution": ["phase": sent ? "running" : phase]]
        if ![.canceled, .interrupted].contains(scenario) && (!restored || scenario == .stillArchived) {
            agent["archivedAt"] = "2025-01-01T00:00:00Z"
        }
        if restored && scenario == .changedDirectory { agent["cwd"] = "/Users/dev/code/elsewhere" }
        if scenario == .inbox { agent["pendingInboxCount"] = 1 }
        if scenario == .waiting { agent["waitingOnWorkers"] = 1 }
        if scenario == .pendingPermission { agent["pendingPermissions"] = [["id": "pending"]] }
        if restored && scenario == .wrongReply { agent["id"] = "other" }
        return try JSONSerialization.data(withJSONObject: ["agent": agent])
    }

    func request(_ body: Data) async throws -> Data {
        let request = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        guard let type = request?["type"] as? String else { throw AriesError.invalidResponse }
        if type == "get_providers_snapshot_request" {
            return Data(#"{"entries":[{"provider":"codex","status":"ready","signedIn":true}]}"#.utf8)
        }
        events.append(type)
        guard request?["agentId"] as? String == "old-agent" else { throw AriesError.invalidResponse }
        switch type {
        case "fetch_agent_request":
            return try reply()
        case "refresh_agent_request":
            guard request?["restore"] as? Bool == true, scenario != .restoreFails else { throw AriesError.rejected }
            if scenario == .delayed { await withCheckedContinuation { pending = $0 } }
            restored = true
            return try reply()
        case "send_agent_message_request":
            sent = true
            return Data(#"{"agentId":"old-agent"}"#.utf8)
        default: throw AriesError.rejected
        }
    }
}

@MainActor
@Suite("Manual Aries follow-up after an ended turn")
struct AriesManualResumeTests {
    private func run(_ service: PreviousAriesTurn, automatic: Bool) async throws -> CollaborationItem {
        let app = AppCoordinator(autoStart: false, settingsStore: InMemorySettingsStore(AppSettings(defaultEngine: .aries)),
            detector: StaticEnvironment(), taskStore: MemoryTaskStore(), connectorFactory: FakeConnectorFactory(),
            ariesBackend: AriesBackend(client: AriesClient(transport: service), runner: service),
            systemIntegration: RecordingSystemIntegration())
        defer { app.stopLifecycle() }
        var item = AppFixtures.prItem(sha: String(repeating: "c", count: 40))
        item.previousReview = PreviousReviewContext(previousItemID: "before", reviewedHeadSHA: String(repeating: "b", count: 40),
            reviewedAt: Date(), engine: .aries, model: "original", sessionID: "old-agent")
        item.reviewRound = 2
        app.items = [item]
        var plan = app.defaultPlan(for: item)
        plan.targetDirectoryOverride = "/Users/dev/code/backend"
        let work = app.confirmAndRun(itemID: item.id, plan: plan, autoStarted: automatic)
        if service.scenario == .delayed {
            #expect(await eventually { await service.isRestoring })
            app.cancelRunningItem(id: item.id)
            await service.completeRestore()
        }
        await work?.value
        return try #require(app.items.first)
    }

    @Test("The last turn being canceled does not prevent a new user-initiated message")
    func previousTurnCanceled() async throws {
        let service = PreviousAriesTurn(.canceled)
        let card = try await run(service, automatic: false)
        #expect(card.sessionID == "old-agent")
        let events = await service.events
        #expect(!events.contains("refresh_agent_request"))
        #expect(events.filter { $0 == "send_agent_message_request" }.count == 1)
    }

    @Test("Auto-start never restores an archived session or restarts canceled work",
          arguments: [PreviousAriesTurn.Scenario.canceled, .archived])
    private func automaticBlocked(_ scenario: PreviousAriesTurn.Scenario) async throws {
        let service = PreviousAriesTurn(scenario)
        let card = try await run(service, automatic: true)
        #expect(card.status == .failed)
        let events = await service.events
        #expect(!events.contains("refresh_agent_request"))
        #expect(!events.contains("send_agent_message_request"))
        #expect(!events.contains("workspace.create.request"))
    }

    @Test("Invalid checkout, permission waits and active workers block any restore or send",
          arguments: [PreviousAriesTurn.Scenario.missingRef, .waiting, .pendingPermission, .interrupted, .inbox])
    private func neverDisturbActiveWork(_ scenario: PreviousAriesTurn.Scenario) async throws {
        let service = PreviousAriesTurn(scenario)
        let card = try await run(service, automatic: false)
        #expect(card.status == .failed)
        let events = await service.events
        #expect(!events.contains("refresh_agent_request"))
        #expect(!events.contains("send_agent_message_request"))
        #expect(!events.contains("workspace.create.request"))
    }
}

extension AriesManualResumeTests {
    @Test("An explicit continuation validates the worktree before and after restoring the archived agent")
    func manualRestore() async throws {
        let service = PreviousAriesTurn(.archived)
        let card = try await run(service, automatic: false)
        #expect(card.sessionID == "old-agent")
        let events = await service.events
        let restore = try #require(events.firstIndex(of: "refresh_agent_request"))
        let message = try #require(events.firstIndex(of: "send_agent_message_request"))
        #expect(restore < message)
        #expect(events[..<restore].contains("verify"))
        #expect(events[(restore + 1)..<message].contains("verify"))
        #expect(events.filter { $0 == "refresh_agent_request" }.count == 1)
        #expect(events.filter { $0 == "send_agent_message_request" }.count == 1)
        #expect(!events.contains("workspace.create.request"))
        #expect(!events.contains("update_agent_request"))
    }

    @Test("Stop during restore prevents the late reply from sending a new turn")
    func cancelWhileRestoring() async throws {
        let service = PreviousAriesTurn(.delayed)
        let card = try await run(service, automatic: false)
        #expect(card.status == .pendingConfirmation)
        #expect(card.sessionID == nil)
        let events = await service.events
        #expect(!events.contains("send_agent_message_request"))
        #expect(!events.contains("workspace.create.request"))
    }

    @Test("A restore must return the right idle agent with a valid checkout before a message is sent",
          arguments: [PreviousAriesTurn.Scenario.stillArchived, .wrongReply, .becomesBusy, .losesRef, .restoreFails, .changedDirectory])
    private func verifyAfterRestore(_ scenario: PreviousAriesTurn.Scenario) async throws {
        let service = PreviousAriesTurn(scenario)
        let card = try await run(service, automatic: false)
        #expect(card.status == .failed)
        let events = await service.events
        #expect(events.contains("refresh_agent_request"))
        #expect(!events.contains("send_agent_message_request"))
        #expect(!events.contains("workspace.create.request"))
    }
}

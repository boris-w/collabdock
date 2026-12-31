import Foundation
import Testing
@testable import CollabDockCore

private actor FakeAries: AriesTransport {
    var replies: [String]
    private(set) var messages: [Data] = []
    private var onRename: (@Sendable () throws -> Void)?
    init(_ replies: String...) { self.replies = replies }
    func whenRenaming(_ action: @escaping @Sendable () throws -> Void) { onRename = action }
    func request(_ body: Data) async throws -> Data {
        messages.append(body)
        if let onRename, let msg = try JSONSerialization.jsonObject(with: body) as? [String: Any],
           msg["type"] as? String == "update_agent_request" {
            try onRename()
        }
        guard !replies.isEmpty else { throw AriesError.invalidResponse }
        return Data(replies.removeFirst().utf8)
    }
}

@Suite("Aries local service")
struct AriesClientTests {
    @Test func localAddressOnly() throws {
        #expect(try LocalAriesTransport.endpoint("127.0.0.1:8000").absoluteString == "ws://127.0.0.1:8000/ws")
        for address in ["example.com:80", "127.0.0.1:123@other", "127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1:3/ws"] {
            #expect(throws: AriesError.self) { try LocalAriesTransport.endpoint(address) }
        }
    }

    @Test func matchingResponseOnly() throws {
        let other = #"{"message":{"type":"event","payload":{"requestId":"other"}}}"#
        #expect(try LocalAriesTransport.payload(other, id: "one") == nil)
        let reply = #"{"message":{"type":"ok","payload":{"requestId":"one","value":9}}}"#
        let bytes = try #require(try LocalAriesTransport.payload(reply, id: "one"))
        #expect((try JSONSerialization.jsonObject(with: bytes) as? [String: Any])?["value"] as? Int == 9)
        for error in [#"{"type":"hello.rejected"}"#, #"{"message":{"type":"rpc_error","payload":{"requestId":"one","error":"not available"}}}"#] {
            #expect(throws: AriesError.self) { try LocalAriesTransport.payload(error, id: "one") }
        }
    }

    @Test func catalogFiltersUnavailableAndHidden() async throws {
        let transport = FakeAries(#"""
        {"entries":[
          {"provider":"codex","label":"Codex","status":"ready","signedIn":true,
            "models":[{"id":"m","label":"Model"},{"id":"hide","isSelectable":false}]},
          {"provider":"alt","status":"ready","label":null,"signedIn":false},
          {"provider":"off","status":"ready","enabled":false},
          {"provider":"missing","status":"unavailable"}]}
        """#)
        let providers = try await AriesClient(transport: transport).providers()
        #expect(providers.map(\.id) == ["codex","alt"])
        #expect(providers[0].models == [ModelOption(id:"m", displayName:"Model")])
        #expect(providers[1].signedIn == false)
        #expect(providers[1].name == "alt")
        let first = try #require(await transport.messages.first)
        #expect(String(decoding:first, as: UTF8.self).contains("get_providers_snapshot_request"))
    }

    @Test func liveState() async throws {
        let transport = FakeAries(
            #"{"agent":{"id":"demo","status":"running","pendingPermissions":[{}]}}"#,
            #"{"agent":{"id":"demo","status":"idle","model":"model-x","lastUsage":{"contextWindowUsedTokens":2450},"updatedAt":"2026-01-01T00:00:01Z"}}"#,
            #"{"agent":{"id":"demo","status":"error"}}"#,
            #"{"agent":{"id":"unrelated","status":"idle"}}"#, "{}")
        let client = AriesClient(transport: transport)
        let active = try await client.snapshot("demo")
        #expect(active.statusType == "waiting")
        #expect(!active.isSettledIdle)
        let idle = try await client.snapshot("demo")
        #expect(idle.isSettledIdle)
        #expect(idle.contextUsedTokens == 2450)
        #expect(idle.modelID == "model-x")
        #expect(idle.lastMessageAt != nil)
        #expect(try await client.snapshot("demo").isError)
        await #expect(throws: AriesError.self) { try await client.snapshot("demo") }
        try await client.cancel("demo")
        let last = try #require(await transport.messages.last)
        let msg = try #require(try JSONSerialization.jsonObject(with:last) as? [String:String])
        #expect(msg == ["type":"cancel_agent_request","agentId":"demo"])
    }

    @Test func handoff() {
        #expect(AriesClient.link("demo-1")?.absoluteString == "aries://agent/demo-1")
        for bad in ["", "x?other", "../bad", "a#b", "a/b"] {
            #expect(AriesClient.link(bad) == nil)
        }
    }
}

@Suite("Aries review dispatch")
struct AriesBackendTests {
    private let catalog = #"{"entries":[{"provider":"codex","status":"ready","signedIn":true,"models":[{"id":"model-x"}]}]}"#
    private let created = #"{"agent":{"id":"agent-1","status":"running","cwd":"/tmp/isolated"}}"#
    private let sha = String(repeating: "a", count: 40)
    private let root = "/Users/dev/code/backend"

    private func request(
        previous: PreviousReviewContext? = nil,
        continuity: ReviewContinuityMode = .continueSessionIncremental,
        isolated: Bool = true,
        preset: TaskPreset = TaskPreset.defaults[0]
    ) -> ReviewExecutionRequest {
        let item = Fixtures.prItem(status: .pendingConfirmation)
        var plan = ExecutionPlan(engine: .aries, model: "model-x", previousReview: previous, extraInstructions: "review only")
        plan.ariesProvider = "codex"
        plan.useIsolatedWorktree = isolated
        if previous != nil { plan.continuityMode = continuity }
        return ReviewExecutionRequest(item: item, plan: plan, preset: preset,
                                      ticket: ExecutionRunTicket(itemID: item.id), preferredLocalPath: root)
    }

    private func git(_ commit: String, success: Bool = true) -> FakeProcessRunner {
        let runner = FakeProcessRunner()
        runner.on("git", ["-C", root, "fetch", "--no-tags", "--no-write-fetch-head", "origin",
                          "+refs/pull/1/head:refs/collabdock/pr-1", "+refs/heads/main:refs/remotes/origin/main"],
                  stderr: "Could not resolve hostname", exitCode: success ? 0 : 1)
        runner.on("git", ["-C", root, "rev-parse", "--verify", "refs/collabdock/pr-1^{commit}"], stdout: commit)
        return runner
    }

    private func service(_ rpc: FakeAries, _ runner: FakeProcessRunner) -> ReviewExecutionService {
        ReviewExecutionService(backend: AriesBackend(client: AriesClient(transport: rpc), runner: runner),
                               store: InMemoryTaskStore())
    }

    @Test func dispatchTracksAriesAndNeverSendsLodySessionIDs() async throws {
        for prior in [nil, AgentEngine.lody, .aries] {
            let previous = prior.map { PreviousReviewContext(previousItemID: "before", reviewedHeadSHA: String(repeating: "b", count: 40),
                                                            reviewedAt: Date(), engine: $0, sessionID: "old-session") }
            let rpc = FakeAries(catalog, created, #"{"agent":{"id":"agent-1","titleCustom":true}}"#)
            // Explicitly opting out of reuse must still create a new Aries session.
            // Requesting a Lody continuation on Aries must still fall back to a new session.
            let mode: ReviewContinuityMode = prior == .aries ? .freshSessionIncremental : .continueSessionIncremental
            let result = try await service(rpc, git(sha)).execute(request(previous: previous, continuity: mode))
            guard case .backgroundDispatched(let card, let handle, let continued, let runs) = result else {
                Issue.record("Expected dispatch"); return
            }
            #expect(!continued)
            #expect(card.sessionID == "agent-1")
            #expect(handle?.engine == .aries)
            #expect(handle?.workspacePath == "/tmp/isolated")
            #expect(runs.first?.engine == .aries)
            #expect(runs.first?.continuityMode == (prior == nil ? .freshSessionFull : .freshSessionIncremental))
            #expect(card.dispatchedLodyAgentConfig == nil)
            let messages = await rpc.messages
            // Aries v1 names the returned agent in a separate RPC after workspace creation.
            try #require(messages.count == 3)
            let data = messages[1]
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["type"] as? String == "workspace.create.request")
            let source = try #require(body["source"] as? [String: String])
            #expect(source["baseBranch"] == sha)
            #expect(source["kind"] == "worktree")
            #expect(source["cwd"] == root)
            let agent = try #require(body["agent"] as? [String: Any])
            let config = try #require(agent["config"] as? [String: String])
            #expect(config["provider"] == "codex")
            #expect(config["model"] == "model-x")
            #expect((agent["initialPrompt"] as? String)?.contains("review only") == true)
            #expect(!String(decoding:data, as: UTF8.self).contains("old-session"))
            let rename = try #require(try JSONSerialization.jsonObject(with: messages[2]) as? [String: Any])
            #expect(rename["type"] as? String == "update_agent_request")
            #expect(rename["agentId"] as? String == "agent-1")
            #expect(rename["name"] as? String == "🐱 #1 PR 1")
            #expect(rename["labels"] as? [String: String] == ["aries.named": "1"])
            #expect(!String(decoding: messages[2], as: UTF8.self).contains("old-session"))
        }
    }

    @Test func failedFetchOrMovedHeadNeverStartsAReview() async throws {
        for ok in [false,true] {
            let rpc = FakeAries(catalog, created)
            let runner = git(String(repeating:"b",count:40), success:ok)
            do {
                _ = try await service(rpc,runner).execute(request())
                Issue.record("Expected checkout failure")
            } catch {
                if ok { #expect(error as? AriesError == .staleHead) }
                else { #expect(error.localizedDescription.contains("DNS")) }
            }
            #expect(await rpc.messages.allSatisfy { String(decoding:$0, as:UTF8.self).contains("get_providers_snapshot_request") })
        }
    }

    @Test func sameCommitCanFollowUpOnIdleSession() async throws {
        let previous = PreviousReviewContext(previousItemID:"before",reviewedHeadSHA:sha,reviewedAt:Date(),
                                             engine:.aries,model:"model-x",sessionID:"agent-1")
        let rpc = FakeAries(#"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle","provider":"codex"}}"#,
                            #"{"agentId":"agent-1"}"#)
        let runner = git(sha)
        runner.on("git", ["-C","/tmp/isolated","rev-parse","--verify","HEAD^{commit}"],stdout:sha)
        let outcome = try await service(rpc,runner).execute(request(previous:previous))
        guard case .backgroundDispatched(_, _, let continued, _) = outcome else {
            Issue.record("Expected continuation"); return
        }
        #expect(continued)
        #expect(await rpc.messages.count == 2, "Fetch and follow up only. Preserve the existing title.")
        let last = try #require(await rpc.messages.last)
        #expect(String(decoding:last,as:UTF8.self).contains("send_agent_message_request"))
    }

    private var priorAriesReview: PreviousReviewContext {
        PreviousReviewContext(previousItemID: "before", reviewedHeadSHA: String(repeating: "b", count: 40),
                              reviewedAt: Date(), engine: .aries, model: "model-x", sessionID: "agent-1")
    }

    @Test("A newer commit reuses the idle agent even if its checkout is several rounds behind",
          arguments: [false, true])
    func followUpOnNewCommit(isolated: Bool) async throws {
        let previous = priorAriesReview
        let rpc = FakeAries(#"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle"}}"#,
                            #"{"agentId":"agent-1"}"#)
        let runner = git(sha)
        let cwd = "/tmp/isolated"
        runner.on("git", ["-C", cwd, "rev-parse", "--verify", "HEAD^{commit}"], stdout: String(repeating: "c", count: 40))
        runner.on("git", ["-C", cwd, "rev-parse", "--verify", "refs/collabdock/pr-1^{commit}"], stdout: sha)
        var preset = TaskPreset.defaults[0]
        preset.followUpPromptInstructions = "Check the fix at {{pr_url}}"
        let review = request(previous: previous, isolated: isolated, preset: preset)
        let outcome = try await service(rpc, runner).execute(review)
        guard case .backgroundDispatched(let card, let handle, let continued, let runs) = outcome else {
            Issue.record("Expected continuation"); return
        }
        #expect(continued)
        #expect(card.sessionID == "agent-1")
        #expect(handle?.workspacePath == cwd)
        #expect(runs.first?.continuityMode == .continueSessionIncremental)
        let messages = await rpc.messages
        try #require(messages.count == 2)
        let requests = try messages.map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        #expect(requests.compactMap { $0["type"] as? String } == ["fetch_agent_request", "send_agent_message_request"])
        #expect(requests.allSatisfy { $0["agentId"] as? String == "agent-1" })
        let text = try #require(requests.last?["text"] as? String)
        let preview = AgentCommandBuilder().buildPrompt(item: review.item, preset: preset, plan: review.plan)
        #expect(text == preview)
        for fragment in ["Check the fix at https://github.com/acme/backend/pull/1", "review only",
                         previous.reviewedHeadSHA, sha, "HEAD"] {
            #expect(text.contains(fragment))
        }
        let calls = runner.calls(to: "git")
        #expect(calls.filter { $0.contains("fetch") }.count == 1)
        #expect(calls.contains(["-C", cwd, "rev-parse", "--verify", "refs/collabdock/pr-1^{commit}"]))
        #expect(calls.allSatisfy { $0.count > 2 && ["fetch", "rev-parse"].contains($0[2]) })
    }

    @Test("A second request at the same SHA can still use the original checkout from an older round")
    func unchangedTargetWithOlderCheckout() async throws {
        let previous = PreviousReviewContext(previousItemID: "before", reviewedHeadSHA: sha, reviewedAt: Date(),
                                             engine: .aries, sessionID: "agent-1")
        let rpc = FakeAries(#"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle"}}"#,
                            #"{"agentId":"agent-1"}"#)
        let runner = git(sha)
        runner.on("git", ["-C", "/tmp/isolated", "rev-parse", "--verify", "HEAD^{commit}"],
                  stdout: String(repeating: "c", count: 40))
        runner.on("git", ["-C", "/tmp/isolated", "rev-parse", "--verify", "refs/collabdock/pr-1^{commit}"], stdout: sha)
        let outcome = try await service(rpc, runner).execute(request(previous: previous))
        guard case .backgroundDispatched(_, _, let resumed, _) = outcome else {
            Issue.record("Expected follow-up"); return
        }
        #expect(resumed)
        let data = try #require(await rpc.messages.last)
        let message = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let text = try #require(message["text"] as? String)
        #expect(text.contains(sha) && text.contains("HEAD"))
    }

    @Test("Do not send a new round into a stale or unrelated checkout", arguments: [false, true])
    func staleSessionRef(isolated: Bool) async {
        let rpc = FakeAries(#"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle"}}"#,
                            #"{"agentId":"agent-1"}"#)
        let runner = git(sha)
        runner.on("git", ["-C", "/tmp/isolated", "rev-parse", "--verify", "HEAD^{commit}"], stdout: sha)
        runner.on("git", ["-C", "/tmp/isolated", "rev-parse", "--verify", "refs/collabdock/pr-1^{commit}"],
                  stdout: priorAriesReview.reviewedHeadSHA)
        await #expect(throws: AriesError.staleHead) {
            try await service(rpc, runner).execute(request(previous: priorAriesReview, isolated: isolated))
        }
        #expect(await rpc.messages.count == 1)
    }

    @Test("A moved remote head blocks a follow-up before messaging the old agent")
    func changedAgainDuringFetch() async {
        let rpc = FakeAries()
        await #expect(throws: AriesError.staleHead) {
            try await service(rpc, git(String(repeating: "d", count: 40))).execute(request(previous: priorAriesReview))
        }
        #expect(await rpc.messages.isEmpty)
    }

    @Test("An unavailable existing agent must never receive the new round or silently start a new session",
          arguments: [
              #"{"agent":{"id":"agent-1","status":"idle"}}"#,
              #"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle","archived":true}}"#,
              #"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"running"}}"#,
              #"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle","pendingPermissions":[{}]}}"#,
              #"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle","waitingOnWorkers":1}}"#
          ])
    func unavailableOnNewCommit(reply: String) async throws {
        let rpc = FakeAries(reply, #"{"agentId":"agent-1"}"#)
        let runner = git(sha)
        runner.on("git", ["-C", "/tmp/isolated", "rev-parse", "--verify", "refs/collabdock/pr-1^{commit}"], stdout: sha)
        await #expect(throws: AriesError.self) {
            try await service(rpc, runner).execute(request(previous: priorAriesReview))
        }
        let messages = await rpc.messages
        try #require(messages.count == 1)
        #expect(String(decoding: messages[0], as: UTF8.self).contains("fetch_agent_request"))
    }

    @Test func existingWorkCannotBeInterruptedOrSilentlyRerouted() async {
        let previous = PreviousReviewContext(previousItemID:"before",reviewedHeadSHA:sha,reviewedAt:Date(),
                                             engine:.aries,sessionID:"agent-1")
        let rpc = FakeAries(#"{"agent":{"id":"agent-1","status":"running"}}"#)
        await #expect(throws: AriesError.self) { try await service(rpc,git(sha)).execute(request(previous:previous)) }
        #expect(await rpc.messages.count == 1)
    }

    @Test func offlineAndUnavailableProvider() async throws {
        let rpc = FakeAries(#"{"entries":[]}"#)
        await #expect(throws: AriesError.noProvider) { try await service(rpc,git(sha)).execute(request()) }
        #expect(await rpc.messages.count == 1)
    }
}

extension AriesClientTests {
    @Test("An idle parent can be waiting for other work, canceled, or actually complete")
    func ariesExecutionPhase() async throws {
        let rpc = FakeAries(
            #"{"agent":{"id":"demo","status":"idle","execution":{"phase":"waiting"},"waitingOnWorkers":1}}"#,
            #"{"agent":{"id":"demo","status":"idle","execution":{"phase":"canceled"}}}"#,
            #"{"agent":{"id":"demo","status":"idle","execution":{"phase":"completed"}}}"#
        )
        let client = AriesClient(transport: rpc)
        let waiting = try await client.snapshot("demo")
        #expect(!waiting.isSettledIdle)
        #expect(!waiting.isError)
        #expect(waiting.statusType != "waiting", "Waiting for workers is not a permission request")
        let canceled = try await client.snapshot("demo")
        #expect(!canceled.isSettledIdle)
        #expect(try await client.snapshot("demo").isSettledIdle)
    }
}

extension AriesBackendTests {
    @Test("Do not resume an Aries worktree when its HEAD cannot be checked or a child is still working",
          arguments: [
              #"{"agent":{"id":"agent-1","status":"idle"}}"#,
              #"{"agent":{"id":"agent-1","cwd":"/tmp/isolated","status":"idle","execution":{"phase":"waiting"},"waitingOnWorkers":1}}"#
          ])
    func ariesUnverifiedContinuation(reply: String) async {
        let previous = PreviousReviewContext(previousItemID: "before", reviewedHeadSHA: sha, reviewedAt: Date(),
                                             engine: .aries, sessionID: "agent-1")
        let rpc = FakeAries(reply, #"{"agentId":"agent-1"}"#)
        let runner = git(sha)
        runner.on("git", ["-C", "/tmp/isolated", "rev-parse", "--verify", "HEAD^{commit}"], stdout: sha)
        await #expect(throws: AriesError.self) {
            try await service(rpc, runner).execute(request(previous: previous))
        }
        #expect(await rpc.messages.count == 1, "No follow-up should be sent")
    }

    @Test("An empty selectable catalog does not validate a previously pinned model")
    func ariesExplicitModelDisappeared() async {
        let rpc = FakeAries(#"{"entries":[{"provider":"codex","status":"ready","models":[]}]}"#, created)
        await #expect(throws: AriesError.noProvider) {
            try await service(rpc, git(sha)).execute(request())
        }
        #expect(await rpc.messages.count == 1)
    }

    @Test("An explicit Aries request must never start a Lody session")
    func ariesCannotFallBackToLody() async {
        let lody = FakeBackend()
        let executor = ReviewExecutionService(backend: lody, store: InMemoryTaskStore())
        await #expect(throws: (any Error).self) { try await executor.execute(request()) }
        #expect(lody.prepareRequests.isEmpty)
        #expect(lody.executeRequests.isEmpty)
    }

    @Test("Git failure details shown in alerts and saved to disk exclude remote user info")
    func ariesFetchErrorPrivacy() async {
        let runner = FakeProcessRunner()
        runner.on("git", ["-C", root, "fetch", "--no-tags", "--no-write-fetch-head", "origin",
                         "+refs/pull/1/head:refs/collabdock/pr-1", "+refs/heads/main:refs/remotes/origin/main"],
                  stderr: "fatal: unable to access 'https://alice:example-only@example.invalid/acme/backend.git': Could not resolve host",
                  exitCode: 1)
        let store = InMemoryTaskStore()
        let rpc = FakeAries()
        let backend = AriesBackend(client: AriesClient(transport: rpc), runner: runner)
        let executor = ReviewExecutionService(backend: backend, store: store)
        let input = request()
        do {
            _ = try await executor.execute(input)
            Issue.record("Expected a DNS diagnostic")
        } catch {
            #expect(error.localizedDescription.contains("DNS"))
            #expect(!error.localizedDescription.contains("example-only"))
        }
        let saved = await store.items[input.item.id]
        #expect(saved?.status == .failed)
        #expect(saved?.errorMessage?.contains("example-only") == false)
    }
}

extension AriesBackendTests {
    @Test("Long Git diagnostics must be redacted before applying the display length limit")
    func ariesLongFetchDiagnostic() async {
        let runner = FakeProcessRunner()
        let padding = String(repeating: "x", count: 270)
        let diagnostic = "fatal: unable to access 'https://alice:example-only-\(padding)@example.invalid/acme/backend.git'"
        runner.on("git", ["-C", root, "fetch", "--no-tags", "--no-write-fetch-head", "origin",
                         "+refs/pull/1/head:refs/collabdock/pr-1", "+refs/heads/main:refs/remotes/origin/main"],
                  stderr: diagnostic, exitCode: 1)
        let store = InMemoryTaskStore()
        let backend = AriesBackend(client: AriesClient(transport: FakeAries()), runner: runner)
        let executor = ReviewExecutionService(backend: backend, store: store)
        let input = request()
        do {
            _ = try await executor.execute(input)
            Issue.record("Expected a fetch failure")
        } catch {
            #expect(!error.localizedDescription.contains("example-only"))
        }
        let saved = await store.items[input.item.id]
        #expect(saved?.status == .failed)
        #expect(saved?.errorMessage?.contains("example-only") == false)
    }
}

extension AriesBackendTests {
    @Test("A title update timeout must not lose or duplicate an already-running review")
    func ariesTitleTimeout() async throws {
        let rpc = FakeAries(catalog, created)
        await rpc.whenRenaming { throw AriesError.timedOut }
        let result = try await service(rpc, git(sha)).execute(request())
        guard case .backgroundDispatched(let card, let handle, _, let runs) = result else {
            Issue.record("Lost the created Aries session")
            return
        }
        #expect(card.sessionID == "agent-1")
        #expect(handle?.sessionID == "agent-1")
        #expect(runs.count == 1)
        let calls = try await rpc.messages.map { (try JSONSerialization.jsonObject(with: $0) as? [String: Any])?["type"] as? String }
        #expect(calls == ["get_providers_snapshot_request", "workspace.create.request", "update_agent_request"])
    }

    @Test("A stop during the title update still cancels the newly created remote agent")
    func ariesTitleCancellation() async throws {
        let rpc = FakeAries(catalog, created, "{}", "{}")
        let input = request()
        await rpc.whenRenaming { input.ticket.cancel() }
        let result = try await service(rpc, git(sha)).execute(input)
        guard case .cancelled = result else {
            Issue.record("Expected cancellation during the title update")
            return
        }
        let data = try #require(await rpc.messages.last)
        let stop = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(stop == ["type": "cancel_agent_request", "agentId": "agent-1"])
    }

    @Test("An idempotent create can return an agent that the user has already named", arguments: [
        #"{"agent":{"id":"agent-1","title":"My notes","titleCustom":true}}"#,
        #"{"agent":{"id":"agent-1","title":"My notes","labels":{"aries.named":"1"}}}"#
    ])
    func ariesTitlePreservesNamedAgent(reply: String) async throws {
        let rpc = FakeAries(catalog, reply)
        let outcome = try await service(rpc, git(sha)).execute(request())
        guard case .backgroundDispatched(_, let handle, _, _) = outcome else {
            Issue.record("Expected dispatch")
            return
        }
        #expect(handle?.sessionID == "agent-1")
        #expect(await rpc.messages.count == 2, "Do not overwrite a custom title on a recovered session")
    }
}

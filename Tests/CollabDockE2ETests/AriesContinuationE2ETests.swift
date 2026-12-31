import Foundation
import Testing
@testable import CollabDockCore

private actor ExistingAriesSession: AriesTransport {
    let cwd: String
    private(set) var prompts: [String] = []

    init(cwd: String) { self.cwd = cwd }

    func request(_ body: Data) async throws -> Data {
        guard let rpc = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              rpc["agentId"] as? String == "review-1" else { throw AriesError.invalidResponse }
        switch rpc["type"] as? String {
        case "fetch_agent_request":
            return try JSONSerialization.data(withJSONObject: [
                "agent": ["id": "review-1", "status": "idle", "cwd": cwd]
            ])
        case "send_agent_message_request":
            guard let text = rpc["text"] as? String else { throw AriesError.invalidResponse }
            prompts.append(text)
            return Data(#"{"agentId":"review-1"}"#.utf8)
        default:
            throw AriesError.rejected
        }
    }
}

@Suite("Aries follow-up on a real Git worktree", .enabled(if: GitSandbox.isGitAvailable))
struct AriesContinuationE2ETests {
    @Test("The old checkout stays dirty and unchanged while each new PR head becomes readable")
    func repeatedUpdates() async throws {
        let scenario = try await PRScenario.make()
        let git = scenario.sandbox
        defer { git.cleanup() }
        let worktree = git.root.appendingPathComponent("review")
        try await git.git(["-C", git.userRepo.path, "worktree", "add", "-b", "review", worktree.path, scenario.headSHA])
        let file = worktree.appendingPathComponent(PRScenario.filePath)
        let dirty = "// unfinished local edit\n"
        try dirty.write(to: file, atomically: true, encoding: .utf8)
        let rpc = ExistingAriesSession(cwd: worktree.path)
        let store = try SQLiteTaskStore(databasePath: git.root.appendingPathComponent("test.sqlite").path)
        let service = ReviewExecutionService(backend: AriesBackend(client: AriesClient(transport: rpc)), store: store)
        var last = scenario.headSHA
        for round in 2...3 {
            let content = PRScenario.prFile + "\n// round \(round)"
            let head = try await scenario.authorPushes(content: content, message: "round \(round)", rewriteHistory: round == 3)
            let previous = PreviousReviewContext(previousItemID: scenario.item(headSHA: last).id, reviewedHeadSHA: last,
                reviewedAt: Date(), engine: .aries, sessionID: "review-1", reviewRound: round - 1)
            let item = scenario.item(headSHA: head, previousReview: previous)
            let plan = ExecutionPlan(engine: .aries, model: "model-x", useIsolatedWorktree: true,
                                     continuityMode: .continueSessionIncremental, previousReview: previous)
            let result = try await service.execute(ReviewExecutionRequest(
                item: item, plan: plan, preset: TaskPreset.defaults[0],
                ticket: ExecutionRunTicket(itemID: item.id), preferredLocalPath: git.userRepo.path))
            guard case .backgroundDispatched(_, let handle, let resumed, _) = result else {
                Issue.record("Expected a follow-up"); return
            }
            #expect(resumed)
            #expect(handle?.sessionID == "review-1")
            let prompts = await rpc.prompts
            try #require(prompts.count == round - 1)
            let prompt = try #require(prompts.last)
            #expect(prompt.contains(last))
            #expect(prompt.contains(head))
            #expect(try await git.git(["-C", worktree.path, "show", "\(head):\(PRScenario.filePath)"]) == content)
            #expect(try await git.git(["-C", worktree.path, "rev-parse", "HEAD"]) == scenario.headSHA)
            #expect(try await git.git(["-C", worktree.path, "branch", "--show-current"]) == "review")
            #expect(try String(contentsOf: file, encoding: .utf8) == dirty)
            #expect(try await git.currentBranch() == "main")
            #expect(try String(contentsOf: git.userRepo.appendingPathComponent("WIP.txt"), encoding: .utf8) == "my uncommitted work\n")
            last = head
        }
    }
}

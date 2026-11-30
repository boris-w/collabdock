import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：👀 只表示「审查进行中」（ADR-010）。
///
/// - 加：Lody 会话派发成功后加（同 #21），并记下 CollabDock 自己加的那个表情（集合地址 + 表情 id + 加上的时间）；
/// - 撤：你的回应落到 GitHub 上之后撤掉——你在 👀 之后提交了 review（评论 / Approve / 要求修改，不含 PENDING），
///   或者你在 PR 对话里发了评论（agent 常用 `gh pr comment`）；
/// - 撤的请求只发往重新校验过的地址：同 scheme / host / port、无账号密码 / query / fragment、
///   路径严格是本条目仓库的 reactions 集合；数据库被篡改时绝不把 token 发到别处，无效记录直接清掉；
/// - 204 / 404 / 401 / 403 / 无效记录 → 清掉记录；网络错误 / 5xx → 保留，下次再试。
@Suite("SPEC — 👀 means review in progress: record it, remove it once your review lands")
struct StartReactionLifecycleSpecTests {
    static let api = URL(string: "https://api.github.com")!
    static let addedAt = Date(timeIntervalSince1970: 1_800_000_000)

    static func pr(repository: String = "acme/backend", number: Int = 7, commentURL: String? = nil) -> CollaborationItem {
        var item = CollaborationItem(
            id: "github:\(repository)#\(number):reviewRequested:abc1234",
            platform: .github,
            itemKind: .pullRequest,
            scope: repository,
            externalRef: "#\(number)",
            title: "PR \(number)",
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            author: "alice",
            triggeredBy: "alice",
            triggerKind: commentURL == nil ? .reviewRequested : .mention,
            payload: .codeChange(CodeChangePayload(
                repository: repository, number: number, baseRef: "main", headRef: "feat/x",
                headSHA: "abc1234abc1234abc1234abc1234abc1234abc12", additions: 1, deletions: 0, changedFiles: 1
            )),
            status: .draftReady
        )
        item.triggerCommentAPIURL = commentURL.flatMap(URL.init(string:))
        return item
    }

    static func record(_ collection: String = "https://api.github.com/repos/acme/backend/issues/7/reactions", id: Int = 4242) -> StartReactionRecord {
        StartReactionRecord(collectionURL: URL(string: collection)!, reactionID: id, addedAt: addedAt)
    }

    // MARK: model

    @Test("A new item has no start reaction; old items decode with none; the record round-trips")
    func model() throws {
        var item = Self.pr()
        #expect(item.startReaction == nil)
        item.startReaction = Self.record()
        let data = try JSONEncoder().encode(item)
        let decoded = try JSONDecoder().decode(CollaborationItem.self, from: data)
        #expect(decoded.startReaction == Self.record())

        var legacy = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "startReaction")
        let old = try JSONDecoder().decode(CollaborationItem.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.startReaction == nil)
        #expect(old.id == item.id)
    }

    @Test("Removal outcomes: only a transient failure keeps the record for a later retry")
    func outcomesClearRecord() {
        #expect(ReactionRemovalOutcome.removed.clearsRecord)
        #expect(ReactionRemovalOutcome.alreadyGone.clearsRecord)
        #expect(ReactionRemovalOutcome.rejected.clearsRecord)
        #expect(ReactionRemovalOutcome.invalidRecord.clearsRecord)
        #expect(!ReactionRemovalOutcome.retryLater.clearsRecord)
    }

    // MARK: adding returns the record

    @Test("Adding returns what was added: the collection URL used, the reaction id, and when CollabDock added it",
          arguments: [201, 200])
    func addReturnsRecord(status: Int) async throws {
        let transport = LifecycleTransport(status: status, body: #"{"id": 4242, "content": "eyes", "created_at": "2020-01-01T00:00:00Z"}"#)
        let connector = GitHubConnector(transport: transport, tokenProvider: LifecycleToken(value: "gho_placeholder"))
        let before = Date()

        let record = try await connector.addReaction(.eyes, to: Self.pr())

        let after = Date()
        #expect(record.reactionID == 4242)
        #expect(record.collectionURL.absoluteString == "https://api.github.com/repos/acme/backend/issues/7/reactions")
        // 200 = 已存在的表情（可能是上一轮加的）：仍以本次加上的时间为准，避免上一轮的 review 把本轮 👀 立刻撤掉
        #expect(record.addedAt >= before.addingTimeInterval(-1) && record.addedAt <= after.addingTimeInterval(1), "\(record.addedAt)")
    }

    @Test("A comment target is recorded with the comment's reactions collection")
    func addRecordsCommentTarget() async throws {
        let transport = LifecycleTransport(status: 201, body: #"{"id": 9, "content": "eyes"}"#)
        let connector = GitHubConnector(transport: transport, tokenProvider: LifecycleToken(value: "gho_placeholder"))

        let record = try await connector.addReaction(.eyes, to: Self.pr(commentURL: "https://api.github.com/repos/acme/backend/issues/comments/777"))

        #expect(record.collectionURL.absoluteString == "https://api.github.com/repos/acme/backend/issues/comments/777/reactions")
        #expect(record.reactionID == 9)
    }

    @Test("A success response without a reaction id is an error (nothing to remove later)")
    func addWithoutIDFails() async {
        let connector = GitHubConnector(transport: LifecycleTransport(status: 201, body: #"{"content": "eyes"}"#), tokenProvider: LifecycleToken(value: "gho_placeholder"))
        await #expect(throws: (any Error).self) { _ = try await connector.addReaction(.eyes, to: Self.pr()) }
    }

    // MARK: removing

    @Test("Removing DELETEs {collection}/{id} with the token")
    func removeDeletes() async throws {
        let transport = LifecycleTransport(status: 204, body: "")
        let connector = GitHubConnector(transport: transport, tokenProvider: LifecycleToken(value: "gho_placeholder"))

        let outcome = await connector.removeReaction(Self.record(), for: Self.pr())

        #expect(outcome == .removed)
        let req = try #require(transport.all.first)
        #expect(transport.all.count == 1)
        #expect(req.httpMethod == "DELETE")
        #expect(req.url?.absoluteString == "https://api.github.com/repos/acme/backend/issues/7/reactions/4242")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer gho_placeholder")
    }

    @Test("Status handling: gone or forbidden clears the record, server or network trouble retries later",
          arguments: [(204, ReactionRemovalOutcome.removed), (404, .alreadyGone), (401, .rejected), (403, .rejected),
                      (500, .retryLater), (502, .retryLater)])
    func removeStatuses(status: Int, expected: ReactionRemovalOutcome) async {
        let connector = GitHubConnector(transport: LifecycleTransport(status: status, body: "{}"), tokenProvider: LifecycleToken(value: "gho_placeholder"))
        #expect(await connector.removeReaction(Self.record(), for: Self.pr()) == expected, "\(status)")
    }

    @Test("A network error retries later; without a token nothing is sent and it retries later")
    func removeTransientFailures() async {
        let failing = LifecycleTransport(status: 204, body: "", fails: true)
        let connector = GitHubConnector(transport: failing, tokenProvider: LifecycleToken(value: "gho_placeholder"))
        #expect(await connector.removeReaction(Self.record(), for: Self.pr()) == .retryLater)

        let quiet = LifecycleTransport(status: 204, body: "")
        let noToken = GitHubConnector(transport: quiet, tokenProvider: LifecycleToken(value: nil))
        #expect(await noToken.removeReaction(Self.record(), for: Self.pr()) == .retryLater)
        #expect(quiet.all.isEmpty)
    }

    @Test("Trusted records: the PR, an issue comment, a PR review comment; GitHub Enterprise under its API path",
          arguments: [
            ("https://api.github.com", "https://api.github.com/repos/acme/backend/issues/7/reactions"),
            ("https://api.github.com", "https://api.github.com/repos/acme/backend/issues/comments/777/reactions"),
            ("https://api.github.com", "https://api.github.com/repos/acme/backend/pulls/comments/888/reactions"),
            ("https://API.github.com", "https://api.github.com/repos/Acme/Backend/issues/7/reactions"),
            ("https://ghe.acme.test/api/v3", "https://ghe.acme.test/api/v3/repos/acme/backend/issues/7/reactions"),
          ])
    func trustedRecords(base: String, collection: String) async throws {
        let baseURL = try #require(URL(string: base))
        #expect(GitHubReactionTarget.isTrustedRecord(Self.record(collection), for: Self.pr(), apiBaseURL: baseURL), "\(collection)")
        let transport = LifecycleTransport(status: 204, body: "")
        let connector = GitHubConnector(transport: transport, tokenProvider: LifecycleToken(value: "gho_placeholder"), baseURL: baseURL)
        #expect(await connector.removeReaction(Self.record(collection), for: Self.pr()) == .removed)
        #expect(transport.all.map { $0.url?.absoluteString } == ["\(collection)/4242"])
    }

    @Test("SPEC (security): a tampered record never receives the token; it is reported invalid and nothing is sent",
          arguments: [
            "https://evil.test/repos/acme/backend/issues/7/reactions",
            "http://api.github.com/repos/acme/backend/issues/7/reactions",
            "https://api.github.com:8443/repos/acme/backend/issues/7/reactions",
            "https://user:pw@api.github.com/repos/acme/backend/issues/7/reactions",
            "https://api.github.com/repos/acme/backend/issues/7/reactions?x=1",
            "https://api.github.com/repos/acme/backend/issues/7/reactions#frag",
            "https://api.github.com/repos/other/repo/issues/7/reactions",
            "https://api.github.com/repos/acme/backend/issues/8/reactions",
            "https://api.github.com/repos/acme/backend/issues/comments/77a/reactions",
            "https://api.github.com/repos/acme/backend/issues/comments/777/../../../../user/reactions",
            "https://api.github.com/repos/acme/backend/issues/7/reactions/extra",
            "https://api.github.com/repos/acme/backend/issues/7",
            "https://api.github.com/user/reactions",
            "https://api.github.com/repos/acme%2Fbackend/issues/7/reactions",
          ])
    func tamperedRecords(collection: String) async {
        let record = StartReactionRecord(collectionURL: URL(string: collection) ?? URL(string: "https://evil.test/x")!, reactionID: 4242, addedAt: Self.addedAt)
        #expect(!GitHubReactionTarget.isTrustedRecord(record, for: Self.pr(), apiBaseURL: Self.api), "\(collection)")
        let transport = LifecycleTransport(status: 204, body: "")
        let connector = GitHubConnector(transport: transport, tokenProvider: LifecycleToken(value: "gho_placeholder"))
        #expect(await connector.removeReaction(record, for: Self.pr()) == .invalidRecord, "\(collection)")
        #expect(transport.all.isEmpty, "\(collection)")
    }

    @Test("SPEC (security): a non-positive reaction id or a non-PR item is invalid")
    func invalidIDsAndItems() {
        #expect(!GitHubReactionTarget.isTrustedRecord(Self.record(id: 0), for: Self.pr(), apiBaseURL: Self.api))
        #expect(!GitHubReactionTarget.isTrustedRecord(Self.record(id: -3), for: Self.pr(), apiBaseURL: Self.api))
        let chat = CollaborationItem(
            id: "feishu:thread-1", platform: .feishu, itemKind: .conversation, scope: "#oncall", externalRef: "Thread",
            title: "help", url: URL(string: "https://example.com/thread/1")!, author: "bob", triggeredBy: "bob",
            triggerKind: .mention, payload: .conversation(ConversationPayload(channelName: "#oncall", threadID: "t1"))
        )
        #expect(!GitHubReactionTarget.isTrustedRecord(Self.record(), for: chat, apiBaseURL: Self.api))
    }

    // MARK: detecting that your response landed (reconcile)

    static func snapshot(reviews: [GitHubConnector.PRRemoteReviewEntry] = [], comments: [GitHubConnector.PRRemoteCommentEntry] = []) -> [String: GitHubConnector.PRRemoteStatusSnapshot] {
        [PRStateReconciler.key(repository: "acme/backend", number: 7): GitHubConnector.PRRemoteStatusSnapshot(
            repository: "acme/backend", number: 7, state: "OPEN", merged: false, headRefOID: "abc1234",
            reviews: reviews, comments: comments
        )]
    }

    static func review(_ state: String, by login: String = "me", secondsAfter: TimeInterval) -> GitHubConnector.PRRemoteReviewEntry {
        GitHubConnector.PRRemoteReviewEntry(state: state, authorLogin: login, submittedAt: addedAt.addingTimeInterval(secondsAfter), commitOID: "abc1234")
    }

    static func tracked() -> CollaborationItem {
        var item = pr()
        item.startReaction = record()
        item.remoteSessionStatus = .completed
        return item
    }

    @Test("Your review submitted after the 👀 (comment, approve or request changes) removes it",
          arguments: ["COMMENTED", "APPROVED", "CHANGES_REQUESTED"])
    func reviewAfterRemoves(state: String) {
        let ids = PRStateReconciler.startReactionRemovals(
            for: [Self.tracked()], snapshots: Self.snapshot(reviews: [Self.review(state, secondsAfter: 60)]), viewerLogin: "me"
        )
        #expect(ids == [Self.tracked().id], "\(state)")
    }

    @Test("Your plain PR comment after the 👀 removes it (agents often use `gh pr comment`); login matching ignores case")
    func commentAfterRemoves() {
        let comment = GitHubConnector.PRRemoteCommentEntry(authorLogin: "Me", createdAt: Self.addedAt.addingTimeInterval(30))
        let ids = PRStateReconciler.startReactionRemovals(
            for: [Self.tracked()], snapshots: Self.snapshot(comments: [comment]), viewerLogin: "me"
        )
        #expect(ids == [Self.tracked().id])
    }

    @Test("Nothing to remove: a review from before the 👀 (previous round), a pending review, someone else's review or comment")
    func notYet() {
        let cases: [[String: GitHubConnector.PRRemoteStatusSnapshot]] = [
            Self.snapshot(reviews: [Self.review("APPROVED", secondsAfter: -60)]),
            Self.snapshot(comments: [GitHubConnector.PRRemoteCommentEntry(authorLogin: "me", createdAt: Self.addedAt.addingTimeInterval(-5))]),
            Self.snapshot(reviews: [Self.review("PENDING", secondsAfter: 60)]),
            Self.snapshot(reviews: [Self.review("APPROVED", by: "carol", secondsAfter: 60)]),
            Self.snapshot(comments: [GitHubConnector.PRRemoteCommentEntry(authorLogin: "alice", createdAt: Self.addedAt.addingTimeInterval(60))]),
            [:],
        ]
        for snapshots in cases {
            #expect(PRStateReconciler.startReactionRemovals(for: [Self.tracked()], snapshots: snapshots, viewerLogin: "me").isEmpty)
        }
    }

    @Test("An item without a recorded 👀 is never selected")
    func noRecordNoRemoval() {
        var item = Self.tracked()
        item.startReaction = nil
        let ids = PRStateReconciler.startReactionRemovals(
            for: [item], snapshots: Self.snapshot(reviews: [Self.review("APPROVED", secondsAfter: 60)]), viewerLogin: "me"
        )
        #expect(ids.isEmpty)
    }

    @Test("The batch status query also reads your PR comments; the parser returns them")
    func graphQLReadsComments() async throws {
        let json = #"""
        {"data":{"viewer":{"login":"me"},"pr0":{"pullRequest":{"state":"OPEN","merged":false,"headRefOid":"abc1234",
          "reviews":{"nodes":[]},
          "comments":{"nodes":[{"author":{"login":"me"},"createdAt":"2027-01-15T08:00:30Z"}]}}}}}
        """#
        let transport = LifecycleTransport(status: 200, body: json)
        let connector = GitHubConnector(transport: transport, tokenProvider: LifecycleToken(value: "gho_placeholder"))

        let batch = try await connector.fetchPRStatusSnapshots(targets: [PRStateReconciler.Target(repository: "acme/backend", number: 7)])

        let body = try #require(transport.all.first?.httpBody)
        let query = try #require((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["query"] as? String)
        #expect(query.contains("comments(last:"), "\(query)")
        let snap = try #require(batch.snapshots[PRStateReconciler.key(repository: "acme/backend", number: 7)])
        let comment = try #require(snap.comments.first)
        #expect(comment.authorLogin == "me")
        #expect(comment.createdAt != nil)
    }

    // MARK: service keeps the record

    @Test("After a successful dispatch the service stores the returned record on the item (outcome and store)")
    func serviceStoresRecord() async throws {
        let backend = FakeBackend(context: Fixtures.workspace(path: "/tmp/collabdock-lody-worktree"))
        backend.result = AgentRunResult(
            output: nil,
            sessionHandle: AgentSessionHandle(engine: .lody, sessionID: "lody-9", workspacePath: "/tmp/collabdock-lody-worktree", launchMode: .nativeBackgroundSession),
            rawOutputText: "",
            wasBackgroundDispatched: true
        )
        let reactor = RecordingReactor()
        let store = InMemoryTaskStore()
        let service = ReviewExecutionService(backend: backend, store: store, reactor: reactor)
        let item = Fixtures.prItem(status: .pendingConfirmation)

        let outcome = try await service.execute(ReviewExecutionRequest(
            item: item,
            plan: ExecutionPlan(engine: .lody, model: "default", launchMode: .nativeBackgroundSession),
            preset: TaskPreset.defaults[0],
            ticket: ExecutionRunTicket(itemID: item.id),
            addStartReaction: true
        ))

        guard case .backgroundDispatched(let tracked, _, _, _) = outcome else { Issue.record("expected .backgroundDispatched, got \(outcome)"); return }
        let record = try #require(tracked.startReaction)
        #expect(record.reactionID == 101)
        #expect(await store.item(item.id)?.startReaction == record)
    }

    @Test("A failed reaction leaves no record and does not change the outcome")
    func serviceNoRecordOnFailure() async throws {
        let backend = FakeBackend(context: Fixtures.workspace(path: "/tmp/collabdock-lody-worktree"))
        backend.result = AgentRunResult(
            output: nil,
            sessionHandle: AgentSessionHandle(engine: .lody, sessionID: "lody-9", workspacePath: "/tmp/collabdock-lody-worktree", launchMode: .nativeBackgroundSession),
            rawOutputText: "",
            wasBackgroundDispatched: true
        )
        let reactor = RecordingReactor()
        reactor.error = GitHubConnectorError.httpError(statusCode: 403, message: "Resource not accessible by integration")
        let store = InMemoryTaskStore()
        let service = ReviewExecutionService(backend: backend, store: store, reactor: reactor)
        let item = Fixtures.prItem(status: .pendingConfirmation)

        let outcome = try await service.execute(ReviewExecutionRequest(
            item: item,
            plan: ExecutionPlan(engine: .lody, model: "default", launchMode: .nativeBackgroundSession),
            preset: TaskPreset.defaults[0],
            ticket: ExecutionRunTicket(itemID: item.id),
            addStartReaction: true
        ))

        guard case .backgroundDispatched(let tracked, _, _, _) = outcome else { Issue.record("expected .backgroundDispatched, got \(outcome)"); return }
        #expect(tracked.startReaction == nil)
        #expect(tracked.status == .draftReady)
        #expect(await store.item(item.id)?.startReaction == nil)
    }
}

// MARK: - Fakes

private struct LifecycleToken: GitHubTokenProvider {
    let value: String?
    func fetchToken() async -> String? { value }
}

/// 记录全部请求（任意方法）；按构造参数返回固定状态码与响应体，或模拟网络错误
private final class LifecycleTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private let status: Int
    private let body: String
    private let fails: Bool

    init(status: Int, body: String, fails: Bool = false) {
        self.status = status
        self.body = body
        self.fails = fails
    }

    var all: [URLRequest] { lock.withLock { requests } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { requests.append(request) }
        if fails { throw URLError(.notConnectedToInternet) }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

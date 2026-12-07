import Foundation
import Testing
@testable import CollabDockCore

/// 按顺序吐出预设结果的「我的 PR」抓取器；记录每次请求
final class QueuedAuthoredFetcher: AuthoredPullRequestFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Result<AuthoredPRFetchResult, Error>]
    private(set) var requests: [AuthoredPRFetchRequest] = []

    init(_ results: [Result<AuthoredPRFetchResult, Error>]) { queue = results }

    func fetchAuthoredPullRequests(_ request: AuthoredPRFetchRequest) async throws -> AuthoredPRFetchResult {
        let next: Result<AuthoredPRFetchResult, Error> = lock.withLock {
            requests.append(request)
            return queue.isEmpty ? .success(AuthoredPRFetchResult()) : queue.removeFirst()
        }
        return try next.get()
    }
}

/// SPEC（实现前为红）：`MyPRSyncService` 把一次抓取结果与已知状态合并、落库并给出要提醒的事件。
///
/// - 只把「开着且未归档」的 PR 交给抓取器（指纹 + 跟踪列表）；已归档的原样保留、不再跟踪；
/// - 抓取失败直接抛出，不碰存储，也不丢任何已有数据；
/// - 抓取结果没提到的已跟踪 PR 原样保留（宁可旧，不可丢）；
/// - 合并 / 关闭的 PR 写入最终状态并归档（archivedAt = 当前时间），不发 review 提醒；
/// - 只把变化了的 PR 写回存储。
@Suite("SPEC — My PRs: sync service")
struct MyPRSyncServiceSpecTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func review(_ login: String, _ state: AuthoredReviewState, at minutes: Double, body: String? = nil) -> AuthoredReviewerState {
        AuthoredReviewerState(login: login, isBot: false, state: state, submittedAt: t0.addingTimeInterval(minutes * 60), bodyExcerpt: body)
    }

    static func pr(
        _ repository: String = "acme/web",
        _ number: Int = 512,
        reviewers: [AuthoredReviewerState] = [],
        updatedAt: String = "2026-12-07T07:00:00Z",
        known: Set<String> = [],
        unread: Set<String> = [],
        archivedAt: Date? = nil,
        state: AuthoredPRState = .open
    ) -> AuthoredPullRequest {
        AuthoredPullRequest(
            repository: repository,
            number: number,
            title: "PR \(number)",
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            isDraft: false,
            state: state,
            reviewDecision: nil,
            reviewers: reviewers,
            pendingReviewers: [],
            commentCount: 0,
            unresolvedThreadCount: 0,
            updatedAt: updatedAt,
            knownReviewKeys: known,
            unreadReviewKeys: unread,
            archivedAt: archivedAt
        )
    }

    struct Boom: Error {}

    @Test("First sync: everything found is stored, existing reviews are silently known, nothing to notify")
    func firstSync() async throws {
        let alice = Self.review("alice", .approved, at: 1)
        let fetcher = QueuedAuthoredFetcher([.success(AuthoredPRFetchResult(
            viewerLogin: "me",
            refreshed: [Self.pr(reviewers: [alice]), Self.pr("acme/api", 498)]
        ))])
        let store = InMemoryTaskStore()
        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: TestClock(Self.t0))

        let result = try await service.sync(existing: [], settings: MyPRSettings(), viewerLogin: nil)

        #expect(fetcher.requests == [AuthoredPRFetchRequest(knownFingerprints: [:], trackedOpenIDs: [])])
        #expect(result.events.isEmpty)
        #expect(result.viewerLogin == "me")
        #expect(Set(result.pullRequests.map(\.id)) == ["acme/web#512", "acme/api#498"])
        let web = try #require(result.pullRequests.first { $0.id == "acme/web#512" })
        #expect(web.knownReviewKeys == [alice.reviewKey])
        #expect(web.isUnread == false)
        #expect(Set(await store.authoredPullRequests.keys) == ["acme/web#512", "acme/api#498"])
    }

    @Test("Later sync: the request carries fingerprints of open PRs; a new review yields one event, an unread PR, and a write")
    func newReview() async throws {
        let alice = Self.review("alice", .approved, at: 1)
        let existing = [Self.pr(reviewers: [alice], known: [alice.reviewKey]), Self.pr("acme/api", 498, updatedAt: "2026-12-06T10:00:00Z")]
        let bob = Self.review("bob", .changesRequested, at: 30, body: "两处金额计算没处理时区")
        let fetcher = QueuedAuthoredFetcher([.success(AuthoredPRFetchResult(
            viewerLogin: "me",
            refreshed: [Self.pr(reviewers: [bob, alice], updatedAt: "2026-12-07T07:42:00Z")],
            unchangedOpenIDs: ["acme/api#498"]
        ))])
        let store = InMemoryTaskStore(authoredPullRequests: existing)
        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: TestClock(Self.t0))

        let result = try await service.sync(existing: existing, settings: MyPRSettings(), viewerLogin: "me")

        let request = try #require(fetcher.requests.first)
        #expect(request.knownFingerprints == ["acme/web#512": "2026-12-07T07:00:00Z", "acme/api#498": "2026-12-06T10:00:00Z"])
        #expect(Set(request.trackedOpenIDs) == ["acme/web#512", "acme/api#498"])

        #expect(result.events.count == 1)
        #expect(result.events.first?.reviewer == "bob")
        #expect(result.events.first?.state == .changesRequested)
        let web = try #require(result.pullRequests.first { $0.id == "acme/web#512" })
        #expect(web.isUnread)
        #expect(web.updatedAt == "2026-12-07T07:42:00Z")
        #expect(await store.upsertedAuthoredIDs == ["acme/web#512"], "the unchanged PR is not rewritten")
        #expect(await store.authoredPullRequests["acme/web#512"] == web)
        #expect(result.pullRequests.first { $0.id == "acme/api#498" } == existing[1], "unchanged PRs are carried over as they were")
    }

    @Test("Merged or closed PRs get their final state and are archived now, without review notifications")
    func archivesFinishedPRs() async throws {
        let bob = Self.review("bob", .changesRequested, at: 30)
        let existing = [Self.pr(reviewers: [bob], known: [bob.reviewKey], unread: [bob.reviewKey]), Self.pr("acme/api", 498)]
        let fetcher = QueuedAuthoredFetcher([.success(AuthoredPRFetchResult(finalStates: ["acme/web#512": .merged, "acme/api#498": .closed]))])
        let store = InMemoryTaskStore(authoredPullRequests: existing)
        let clock = TestClock(Self.t0.addingTimeInterval(3600))
        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: clock)

        let result = try await service.sync(existing: existing, settings: MyPRSettings(), viewerLogin: "me")

        #expect(result.events.isEmpty)
        #expect(Set(result.newlyArchivedIDs) == ["acme/web#512", "acme/api#498"])
        let web = try #require(result.pullRequests.first { $0.id == "acme/web#512" })
        #expect(web.state == .merged)
        #expect(web.archivedAt == clock.now)
        #expect(try #require(result.pullRequests.first { $0.id == "acme/api#498" }).state == .closed)
        #expect(await store.authoredPullRequests["acme/web#512"]?.archivedAt == clock.now)
    }

    @Test("Archived PRs are kept as they are and no longer tracked")
    func archivedAreNotTracked() async throws {
        let done = Self.pr("acme/api", 487, archivedAt: Self.t0, state: .merged)
        let open = Self.pr()
        let fetcher = QueuedAuthoredFetcher([.success(AuthoredPRFetchResult(unchangedOpenIDs: ["acme/web#512"]))])
        let store = InMemoryTaskStore(authoredPullRequests: [done, open])
        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: TestClock(Self.t0))

        let result = try await service.sync(existing: [done, open], settings: MyPRSettings(), viewerLogin: "me")

        let request = try #require(fetcher.requests.first)
        #expect(request.trackedOpenIDs == ["acme/web#512"])
        #expect(request.knownFingerprints.keys.sorted() == ["acme/web#512"])
        #expect(result.pullRequests.first { $0.id == "acme/api#487" } == done)
        #expect(result.newlyArchivedIDs.isEmpty)
        #expect(await store.upsertedAuthoredIDs.isEmpty)
    }

    @Test("A tracked PR the fetch said nothing about is kept, not dropped")
    func unmentionedIsKept() async throws {
        let open = Self.pr()
        let fetcher = QueuedAuthoredFetcher([.success(AuthoredPRFetchResult(viewerLogin: "me"))])
        let store = InMemoryTaskStore(authoredPullRequests: [open])
        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: TestClock(Self.t0))

        let result = try await service.sync(existing: [open], settings: MyPRSettings(), viewerLogin: "me")

        #expect(result.pullRequests == [open])
        #expect(await store.authoredPullRequests["acme/web#512"] == open)
    }

    @Test("A failed fetch throws and leaves the store untouched")
    func fetchFailure() async throws {
        let open = Self.pr()
        let fetcher = QueuedAuthoredFetcher([.failure(Boom())])
        let store = InMemoryTaskStore(authoredPullRequests: [open])
        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: TestClock(Self.t0))

        await #expect(throws: (any Error).self) {
            _ = try await service.sync(existing: [open], settings: MyPRSettings(), viewerLogin: "me")
        }
        #expect(await store.upsertedAuthoredIDs.isEmpty)
        #expect(await store.authoredPullRequests["acme/web#512"] == open)
    }

    @Test("A failed write is reported, not swallowed")
    func writeFailure() async throws {
        let fetcher = QueuedAuthoredFetcher([.success(AuthoredPRFetchResult(viewerLogin: "me", refreshed: [Self.pr()]))])
        let store = InMemoryTaskStore()
        await store.fail(.upsertAuthoredPullRequest)
        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: TestClock(Self.t0))

        await #expect(throws: (any Error).self) {
            _ = try await service.sync(existing: [], settings: MyPRSettings(), viewerLogin: "me")
        }
    }

    @Test("The viewer's own review never notifies; the login falls back to the caller's when the fetch has none")
    func viewerFallback() async throws {
        let existing = [Self.pr()]
        let mine = Self.review("me", .commented, at: 5)
        let fetcher = QueuedAuthoredFetcher([.success(AuthoredPRFetchResult(viewerLogin: nil, refreshed: [Self.pr(reviewers: [mine], updatedAt: "2026-12-07T08:00:00Z")]))])
        let service = MyPRSyncService(fetcher: fetcher, store: InMemoryTaskStore(authoredPullRequests: existing), clock: TestClock(Self.t0))

        let result = try await service.sync(existing: existing, settings: MyPRSettings(), viewerLogin: "me")

        #expect(result.events.isEmpty)
        #expect(result.viewerLogin == "me")
    }

    // MARK: SQLite

    @Test("SQLite: authored PRs round-trip, update in place, delete, and survive reopening")
    func sqliteRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("collabdock-myprs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("store.sqlite").path

        let bob = Self.review("bob", .changesRequested, at: 30, body: "两处金额计算没处理时区")
        var web = Self.pr(reviewers: [bob], known: [bob.reviewKey], unread: [bob.reviewKey])
        let api = Self.pr("acme/api", 498)

        let store = try SQLiteTaskStore(databasePath: path)
        #expect(try await store.loadAllAuthoredPullRequests().isEmpty)
        try await store.upsertAuthoredPullRequest(web)
        try await store.upsertAuthoredPullRequest(api)
        #expect(Set(try await store.loadAllAuthoredPullRequests()) == [web, api])

        web.markRead()
        web.archivedAt = Self.t0
        try await store.upsertAuthoredPullRequest(web)
        try await store.deleteAuthoredPullRequest(id: api.id)
        #expect(try await store.loadAllAuthoredPullRequests() == [web])
        #expect(try await store.loadAllItems().isEmpty, "the inbox table is separate")

        let reopened = try SQLiteTaskStore(databasePath: path)
        #expect(try await reopened.loadAllAuthoredPullRequests() == [web])
    }
}

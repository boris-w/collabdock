import Foundation
import Testing
@testable import CollabDockCore

/// 假 GitHub 上「我发起的 PR」的远端状态：搜索结果 + 每个 PR 的 GraphQL 详情。
/// GraphQL 响应按请求里的 `prN: repository(owner: "o", name: "n") { pullRequest(number: k)` 别名逐个回填，
/// 所以实现可以自由决定批次与顺序；`reviews(last: N)` / `reviews(first: N)` 会像真 GitHub 一样截断 review 列表。
final class RemoteAuthoredPRs: @unchecked Sendable {
    struct Remote {
        var updatedAt: String
        var state: String = "OPEN"
        var inSearch: Bool = true
        var reviews: [String] = []
        var repositoryURLOverride: String?
    }

    private let lock = NSLock()
    private var prs: [(key: String, remote: Remote)] = []

    func set(_ key: String, _ remote: Remote) {
        lock.withLock {
            if let i = prs.firstIndex(where: { $0.key == key }) { prs[i].remote = remote } else { prs.append((key, remote)) }
        }
    }

    func update(_ key: String, _ change: (inout Remote) -> Void) {
        lock.withLock {
            guard let i = prs.firstIndex(where: { $0.key == key }) else { return }
            change(&prs[i].remote)
        }
    }

    static func split(_ key: String) -> (repo: String, number: Int) {
        let parts = key.split(separator: "#")
        return (String(parts[0]), Int(parts[1])!)
    }

    static func review(_ login: String, _ state: String, _ submittedAt: String, _ body: String = "") -> String {
        #"{ "state": "\#(state)", "submittedAt": "\#(submittedAt)", "body": "\#(body)", "author": { "__typename": "User", "login": "\#(login)" } }"#
    }

    func searchJSON() -> String {
        let items = lock.withLock { prs.filter { $0.remote.inSearch } }.map { entry -> String in
            let (repo, number) = Self.split(entry.key)
            let repositoryURL = entry.remote.repositoryURLOverride ?? "https://api.github.com/repos/\(repo)"
            return #"""
            { "number": \#(number), "title": "PR \#(number)", "body": "", "updated_at": "\#(entry.remote.updatedAt)",
              "repository_url": "\#(repositoryURL)",
              "comments_url": "https://api.github.com/repos/\#(repo)/issues/\#(number)/comments",
              "pull_request": { "url": "https://api.github.com/repos/\#(repo)/pulls/\#(number)" } }
            """#
        }
        return #"{ "total_count": \#(items.count), "items": [\#(items.joined(separator: ","))] }"#
    }

    func graphQLJSON(for request: URLRequest) -> String {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let query = body?["query"] as? String ?? ""
        let pattern = #"(pr\d+):\s*repository\(owner:\s*"([^"]+)",\s*name:\s*"([^"]+)"\)\s*\{\s*pullRequest\(number:\s*(\d+)\)"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let ns = query as NSString
        func limit(_ pattern: String) -> Int? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: query, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return Int(ns.substring(with: m.range(at: 1)))
        }
        let lastN = limit(#"reviews\(\s*last:\s*(\d+)"#)
        let firstN = limit(#"reviews\(\s*first:\s*(\d+)"#)
        var fields = [#""viewer": { "login": "me" }"#]
        for match in regex.matches(in: query, range: NSRange(location: 0, length: ns.length)) {
            let alias = ns.substring(with: match.range(at: 1))
            let key = "\(ns.substring(with: match.range(at: 2)))/\(ns.substring(with: match.range(at: 3)))#\(ns.substring(with: match.range(at: 4)))"
            guard let remote = lock.withLock({ prs.first { $0.key == key }?.remote }) else {
                fields.append(#""\#(alias)": null"#)
                continue
            }
            let (repo, number) = Self.split(key)
            var reviews = remote.reviews
            if let lastN { reviews = Array(reviews.suffix(lastN)) }
            if let firstN { reviews = Array(reviews.prefix(firstN)) }
            fields.append(#"""
            "\#(alias)": { "pullRequest": {
              "title": "PR \#(number)", "url": "https://github.com/\#(repo)/pull/\#(number)",
              "state": "\#(remote.state)", "isDraft": false, "updatedAt": "\#(remote.updatedAt)", "reviewDecision": null,
              "reviews": { "nodes": [\#(reviews.joined(separator: ","))] },
              "reviewRequests": { "nodes": [] },
              "comments": { "totalCount": 0 },
              "reviewThreads": { "totalCount": 0, "nodes": [] }
            } }
            """#)
        }
        return #"{ "data": { \#(fields.joined(separator: ",")) } }"#
    }
}

/// SPEC（实现前为红）：「我的 PR」端到端——假 GitHub（Search + GraphQL）→ GitHubConnector → MyPRSyncService → 真 SQLite。
@Suite("E2E — My PRs: GitHub search + GraphQL → sync service → SQLite", .serialized)
struct MyPRE2ETests {
    struct Harness {
        let github = FakeGitHub()
        let remote = RemoteAuthoredPRs()
        let store: SQLiteTaskStore
        let directory: URL
        let service: MyPRSyncService

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("collabdock-myprs-e2e-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            store = try SQLiteTaskStore(databasePath: directory.appendingPathComponent("store.sqlite").path)
            let connector = GitHubConnector(transport: github, tokenProvider: StaticTokenProvider(token: "test-token"))
            service = MyPRSyncService(fetcher: connector, store: store, clock: SystemClock())
            let remote = remote
            github.on("GET", "/search/issues") { _ in .init(body: remote.searchJSON()) }
            github.on("POST", "/graphql") { request in .init(body: remote.graphQLJSON(for: request)) }
        }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }

        var graphQLQueries: [String] {
            github.requests("POST", "/graphql").compactMap { $0.jsonBody?["query"] as? String }
        }

        func sync(_ existing: [AuthoredPullRequest]) async throws -> MyPRSyncResult {
            try await service.sync(existing: existing, settings: MyPRSettings(), viewerLogin: nil)
        }
    }

    static let aliceApproved = RemoteAuthoredPRs.review("alice", "APPROVED", "2026-12-07T06:30:00Z")

    @Test("First sync: one search for my open PRs, one GraphQL batch, everything stored, nothing notified, nothing written to GitHub")
    func firstSync() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z", reviews: [Self.aliceApproved]))
        h.remote.set("acme/api#498", .init(updatedAt: "2026-12-06T10:00:00Z"))

        let result = try await h.sync([])

        let search = try #require(h.github.requests("GET", "/search/issues").first)
        #expect(search.query.contains("q=is:pr is:open author:@me"))
        #expect(search.query.contains("per_page=50"))
        #expect(search.headers["Authorization"] == "Bearer test-token")
        #expect(h.graphQLQueries.count == 1)
        #expect(result.events.isEmpty)
        #expect(result.viewerLogin == "me")
        #expect(Set(try await h.store.loadAllAuthoredPullRequests().map(\.id)) == ["acme/web#512", "acme/api#498"])
        #expect(h.github.requests.allSatisfy { $0.method == "GET" || $0.path == "/graphql" }, "read-only")
        #expect(h.github.unmatchedRequests.isEmpty, "\(h.github.unmatchedRequests)")
    }

    @Test("bob requests changes: the next sync re-queries only that PR and reports exactly one review")
    func newReviewEndToEnd() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z", reviews: [Self.aliceApproved]))
        h.remote.set("acme/api#498", .init(updatedAt: "2026-12-06T10:00:00Z"))
        let first = try await h.sync([])

        h.remote.update("acme/web#512") {
            $0.updatedAt = "2026-12-07T07:42:00Z"
            $0.reviews.append(RemoteAuthoredPRs.review("bob", "CHANGES_REQUESTED", "2026-12-07T07:42:00Z", "两处金额计算没处理时区"))
        }
        let second = try await h.sync(first.pullRequests)

        #expect(h.graphQLQueries.count == 2)
        let lastQuery = try #require(h.graphQLQueries.last)
        #expect(lastQuery.contains(#"name: "web""#))
        #expect(!lastQuery.contains(#"name: "api""#), "the PR whose updated_at did not change is not re-queried")
        #expect(second.events.count == 1)
        let event = try #require(second.events.first)
        #expect(event.pullRequestID == "acme/web#512")
        #expect(event.reviewer == "bob")
        #expect(event.state == .changesRequested)
        #expect(event.excerpt == "两处金额计算没处理时区")
        let stored = try #require(try await h.store.loadAllAuthoredPullRequests().first { $0.id == "acme/web#512" })
        #expect(stored.isUnread)
    }

    @Test("bob requests changes and then comments before the next sync: one 'requested changes' event, card shows changes requested")
    func changesRequestedThenCommentEndToEnd() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z", reviews: [Self.aliceApproved]))
        let first = try await h.sync([])

        h.remote.update("acme/web#512") {
            $0.updatedAt = "2026-12-07T07:42:00Z"
            $0.reviews.append(RemoteAuthoredPRs.review("bob", "CHANGES_REQUESTED", "2026-12-07T07:30:00Z", "两处金额计算没处理时区"))
            $0.reviews.append(RemoteAuthoredPRs.review("bob", "COMMENTED", "2026-12-07T07:42:00Z", "补充：测试也要加"))
        }
        let second = try await h.sync(first.pullRequests)

        #expect(second.events.count == 1)
        let event = try #require(second.events.first)
        #expect(event.reviewer == "bob")
        #expect(event.state == .changesRequested)
        #expect(event.excerpt == "两处金额计算没处理时区")
        let stored = try #require(try await h.store.loadAllAuthoredPullRequests().first { $0.id == "acme/web#512" })
        #expect(stored.reviewers.first { $0.login == "bob" }?.state == .changesRequested)
        #expect(stored.group == .changesRequested)

        // 之后 bob 只是再评论一次：发一条「评论了」，卡片仍是「要求修改」
        h.remote.update("acme/web#512") {
            $0.updatedAt = "2026-12-07T08:10:00Z"
            $0.reviews.append(RemoteAuthoredPRs.review("bob", "COMMENTED", "2026-12-07T08:10:00Z", "再补一句"))
        }
        let third = try await h.sync(second.pullRequests)
        #expect(third.events.map(\.state) == [.commented])
        #expect(third.events.first?.excerpt == "再补一句")
        let after = try #require(third.pullRequests.first { $0.id == "acme/web#512" })
        #expect(after.reviewers.first { $0.login == "bob" }?.state == .changesRequested)
    }

    @Test("Enough review history is fetched to see a request for changes behind several later comments")
    func reviewHistoryDepth() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z"))
        let first = try await h.sync([])

        h.remote.update("acme/web#512") {
            $0.updatedAt = "2026-12-07T09:00:00Z"
            $0.reviews.append(RemoteAuthoredPRs.review("bob", "CHANGES_REQUESTED", "2026-12-07T07:30:00Z", "两处金额计算没处理时区"))
            for minute in 10..<40 {
                $0.reviews.append(RemoteAuthoredPRs.review("carol", "COMMENTED", "2026-12-07T08:\(minute):00Z", "nit \(minute)"))
            }
        }
        let second = try await h.sync(first.pullRequests)

        #expect(second.events.first { $0.reviewer == "bob" }?.state == .changesRequested, "31 reviews must fit in one fetch")
        #expect(second.events.first { $0.reviewer == "carol" }?.excerpt == "nit 39")
        #expect(second.events.count == 2)
    }

    @Test("Nothing changed on GitHub: no GraphQL request at all, nothing notified")
    func unchangedSkipsGraphQL() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z", reviews: [Self.aliceApproved]))
        let first = try await h.sync([])

        let second = try await h.sync(first.pullRequests)

        #expect(h.graphQLQueries.count == 1)
        #expect(second.events.isEmpty)
        #expect(Set(second.pullRequests) == Set(first.pullRequests))
    }

    @Test("A merged PR drops out of the search: its final state is fetched and it is archived")
    func disappearedIsArchived() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z"))
        h.remote.set("acme/api#498", .init(updatedAt: "2026-12-06T10:00:00Z"))
        let first = try await h.sync([])

        h.remote.update("acme/web#512") { $0.inSearch = false; $0.state = "MERGED"; $0.updatedAt = "2026-12-07T09:00:00Z" }
        let second = try await h.sync(first.pullRequests)

        let lastQuery = try #require(h.graphQLQueries.last)
        #expect(lastQuery.contains(#"name: "web""#))
        #expect(second.newlyArchivedIDs == ["acme/web#512"])
        let stored = try #require(try await h.store.loadAllAuthoredPullRequests().first { $0.id == "acme/web#512" })
        #expect(stored.state == .merged)
        #expect(stored.archivedAt != nil)
        #expect(second.events.isEmpty)
    }

    @Test("A failing search throws and leaves stored PRs alone")
    func searchFailure() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z"))
        let first = try await h.sync([])

        h.github.on("GET", "/search/issues", json: #"{"message":"Server Error"}"#, status: 500)
        await #expect(throws: (any Error).self) {
            _ = try await h.sync(first.pullRequests)
        }
        #expect(try await h.store.loadAllAuthoredPullRequests() == first.pullRequests)
    }

    @Test("More than 25 PRs are split into GraphQL batches of at most 25")
    func batching() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        for n in 1...30 { h.remote.set("acme/web#\(n)", .init(updatedAt: "2026-12-07T07:00:00Z")) }

        let result = try await h.sync([])

        #expect(result.pullRequests.count == 30)
        #expect(h.graphQLQueries.count == 2)
        #expect(h.graphQLQueries.allSatisfy { $0.components(separatedBy: "pullRequest(number:").count - 1 <= 25 })
    }

    @Test("A hostile repository_url is skipped and never reaches the GraphQL query")
    func hostileRepositoryIsSkipped() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        h.remote.set("acme/web#512", .init(updatedAt: "2026-12-07T07:00:00Z"))
        h.remote.set("evil/x#1", .init(updatedAt: "2026-12-07T07:00:00Z", repositoryURLOverride: "https://api.github.com/repos/ev%22il/x%22)%7B"))

        let result = try await h.sync([])

        #expect(result.pullRequests.map(\.id) == ["acme/web#512"])
        #expect(h.graphQLQueries.allSatisfy { !$0.contains("ev\"il") && !$0.contains("evil") })
    }
}

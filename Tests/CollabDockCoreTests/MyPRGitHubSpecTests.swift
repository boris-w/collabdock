import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：「我的 PR」的 GitHub 侧——搜索语句与 GraphQL 详情解析。
///
/// 抓取流程（只读）：Search `is:pr is:open author:@me` 拿到开着的 PR 和 `updated_at` 指纹，
/// 指纹变了的 PR（以及从搜索结果里消失的已跟踪 PR）再用一次批量 GraphQL 查询详情：
/// reviews（state / submittedAt / body / author 的 login 与 __typename）、reviewRequests、reviewDecision、isDraft、
/// 评论数、review thread 的 isResolved。
@Suite("SPEC — My PRs: GitHub search query and GraphQL parsing")
struct MyPRGitHubSpecTests {
    static let targets: [(key: String, repository: String, number: Int)] = [
        (key: "acme/web#512", repository: "acme/web", number: 512),
        (key: "acme/api#498", repository: "acme/api", number: 498),
    ]

    /// pr0：bob 先要求修改、后来又补了一条评论；alice 通过；dave 的 PENDING 草稿；机器人；我自己的回复；
    /// 待 review：用户 carol + 团队 Platform；2 条普通评论 + 4 个 review thread（3 个未解决）。
    /// pr1：Draft，没有任何 review。
    static let payload = #"""
    {
      "data": {
        "viewer": { "login": "me" },
        "pr0": { "pullRequest": {
          "title": "feat(billing): add usage-based plans",
          "url": "https://github.com/acme/web/pull/512",
          "state": "OPEN", "isDraft": false,
          "updatedAt": "2026-12-07T07:42:00Z",
          "reviewDecision": "CHANGES_REQUESTED",
          "reviews": { "nodes": [
            { "state": "CHANGES_REQUESTED", "submittedAt": "2026-12-07T06:00:00Z", "body": "\n\n  两处金额计算没处理时区  \n详见行内评论", "author": { "__typename": "User", "login": "bob" } },
            { "state": "APPROVED", "submittedAt": "2026-12-07T06:30:00Z", "body": "", "author": { "__typename": "User", "login": "alice" } },
            { "state": "COMMENTED", "submittedAt": "2026-12-07T06:40:00Z", "body": "Coverage report: 91%", "author": { "__typename": "Bot", "login": "ci-reporter" } },
            { "state": "COMMENTED", "submittedAt": "2026-12-07T06:50:00Z", "body": "thanks, fixing", "author": { "__typename": "User", "login": "me" } },
            { "state": "COMMENTED", "submittedAt": "2026-12-07T07:42:00Z", "body": "补充：测试也要加", "author": { "__typename": "User", "login": "bob" } },
            { "state": "PENDING", "submittedAt": null, "body": "draft notes", "author": { "__typename": "User", "login": "dave" } }
          ] },
          "reviewRequests": { "nodes": [
            { "requestedReviewer": { "__typename": "User", "login": "carol" } },
            { "requestedReviewer": { "__typename": "Team", "name": "Platform" } }
          ] },
          "comments": { "totalCount": 2 },
          "reviewThreads": { "totalCount": 4, "nodes": [
            { "isResolved": false }, { "isResolved": true }, { "isResolved": false }, { "isResolved": false }
          ] }
        } },
        "pr1": { "pullRequest": {
          "title": "chore: bump deps",
          "url": "https://github.com/acme/api/pull/498",
          "state": "OPEN", "isDraft": true,
          "updatedAt": "2026-12-06T10:00:00Z",
          "reviewDecision": null,
          "reviews": { "nodes": [] },
          "reviewRequests": { "nodes": [] },
          "comments": { "totalCount": 0 },
          "reviewThreads": { "totalCount": 0, "nodes": [] }
        } }
      }
    }
    """#

    static func parse(_ json: String = payload, fingerprints: [String: String] = [:]) -> (viewerLogin: String?, pullRequests: [String: AuthoredPullRequest]) {
        GitHubConnector.parseAuthoredPRDetails(data: Data(json.utf8), targets: targets, fingerprints: fingerprints)
    }

    @Test("The search lists the viewer's own open PRs (drafts included)")
    func searchQuery() {
        #expect(GitHubConnector.authoredOpenPRsSearchQuery == "is:pr is:open author:@me")
    }

    @Test("Parsing: identity, title, URL, state, draft flag, review decision, viewer login")
    func parsesBasics() throws {
        let parsed = Self.parse()
        #expect(parsed.viewerLogin == "me")
        let web = try #require(parsed.pullRequests["acme/web#512"])
        #expect(web.id == "acme/web#512")
        #expect(web.repository == "acme/web")
        #expect(web.number == 512)
        #expect(web.title == "feat(billing): add usage-based plans")
        #expect(web.url.absoluteString == "https://github.com/acme/web/pull/512")
        #expect(web.state == .open)
        #expect(web.isDraft == false)
        #expect(web.reviewDecision == "CHANGES_REQUESTED")
        #expect(web.knownReviewKeys.isEmpty, "the detector, not the parser, decides what is known")
        #expect(web.unreadReviewKeys.isEmpty)
        #expect(web.archivedAt == nil)

        let api = try #require(parsed.pullRequests["acme/api#498"])
        #expect(api.isDraft)
        #expect(api.reviewDecision == nil)
        #expect(api.reviews.isEmpty)
        #expect(api.pendingReviewers.isEmpty)
    }

    @Test("Reviews: every recent review is kept in order (the viewer's and PENDING ones left out) with a first-line excerpt; bots are flagged")
    func parsesReviews() throws {
        let web = try #require(Self.parse().pullRequests["acme/web#512"])
        #expect(web.reviews.map(\.login) == ["bob", "alice", "ci-reporter", "bob"], "oldest first, as GitHub returns them")
        #expect(web.reviews.map(\.state) == [.changesRequested, .approved, .commented, .commented])
        #expect(web.reviews.map(\.isBot) == [false, false, true, false])

        let bobCR = try #require(web.reviews.first)
        #expect(bobCR.submittedAt == ISO8601DateFormatter().date(from: "2026-12-07T06:00:00Z"))
        #expect(bobCR.bodyExcerpt == "两处金额计算没处理时区", "first non-empty line, trimmed")
        #expect(web.reviews.last?.bodyExcerpt == "补充：测试也要加")
        let alice = try #require(web.reviews.first { $0.login == "alice" })
        #expect(alice.bodyExcerpt == nil, "an empty body has no excerpt")
    }

    @Test("Card state from parsed reviews: bob's later comment does not cancel his request for changes")
    func parsedCardState() throws {
        let web = try #require(Self.parse().pullRequests["acme/web#512"])
        #expect(web.reviewers.map(\.login) == ["bob", "ci-reporter", "alice"], "most recent activity first")
        #expect(web.reviewers.map(\.state) == [.changesRequested, .commented, .approved])
        #expect(web.group == .changesRequested)
    }

    @Test("A login ending in [bot] counts as a bot even when GraphQL reports a User")
    func botSuffix() throws {
        let json = Self.payload.replacingOccurrences(
            of: #"{ "__typename": "Bot", "login": "ci-reporter" }"#,
            with: #"{ "__typename": "User", "login": "renovate[bot]" }"#
        )
        let web = try #require(Self.parse(json).pullRequests["acme/web#512"])
        let bot = try #require(web.reviews.first { $0.login == "renovate[bot]" })
        #expect(bot.isBot)
    }

    @Test("Card numbers: pending reviewers (users and teams), comments + review threads, unresolved threads")
    func parsesCounts() throws {
        let web = try #require(Self.parse().pullRequests["acme/web#512"])
        #expect(web.pendingReviewers == ["carol", "Platform"])
        #expect(web.commentCount == 6, "2 conversation comments + 4 review threads")
        #expect(web.unresolvedThreadCount == 3)
    }

    @Test("The stored fingerprint is the search result's updated_at when known, else GraphQL's updatedAt")
    func fingerprint() throws {
        let parsed = Self.parse(fingerprints: ["acme/web#512": "2026-12-07T07:42:05Z"])
        #expect(try #require(parsed.pullRequests["acme/web#512"]).updatedAt == "2026-12-07T07:42:05Z")
        #expect(try #require(parsed.pullRequests["acme/api#498"]).updatedAt == "2026-12-06T10:00:00Z")
    }

    @Test("Merged and closed PRs parse with their final state")
    func finalStates() throws {
        let json = Self.payload
            .replacingOccurrences(of: #""state": "OPEN", "isDraft": false"#, with: #""state": "MERGED", "isDraft": false"#)
            .replacingOccurrences(of: #""state": "OPEN", "isDraft": true"#, with: #""state": "CLOSED", "isDraft": true"#)
        let parsed = Self.parse(json)
        #expect(try #require(parsed.pullRequests["acme/web#512"]).state == .merged)
        #expect(try #require(parsed.pullRequests["acme/api#498"]).state == .closed)
    }

    @Test("A long first line is cut to 120 characters plus an ellipsis")
    func excerptTruncation() throws {
        let long = String(repeating: "很", count: 130)
        let json = Self.payload.replacingOccurrences(of: #"\n\n  两处金额计算没处理时区  \n详见行内评论"#, with: long)
        let bob = try #require(Self.parse(json).pullRequests["acme/web#512"]?.reviews.first { $0.login == "bob" && $0.state == .changesRequested })
        #expect(bob.bodyExcerpt == String(repeating: "很", count: 120) + "…")
    }

    @Test("A missing or broken node is skipped instead of failing the whole batch")
    func partialPayload() {
        let json = #"{"data":{"viewer":{"login":"me"},"pr0":null,"pr1":{"pullRequest":null}}}"#
        let parsed = Self.parse(json)
        #expect(parsed.viewerLogin == "me")
        #expect(parsed.pullRequests.isEmpty)
        #expect(Self.parse("not json").pullRequests.isEmpty)
    }
}

import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：「我的 PR」第一期（只做感知）的核心规则。
///
/// 交互方案已与用户确认：
/// - 列出我发起的、开着的 PR（含 Draft），按「要求修改 → 等待 review → 已通过」分组；
/// - 有人提交 review（通过 / 要求修改 / 评论）时提醒并标未读；普通评论、自己的 review、机器人、PENDING 不提醒；
/// - 第一次看到某个 PR 时，它已有的 review 一律算「已知」，不补发通知；
/// - 仓库范围默认全部，可以只看选中的仓库；范围外的 PR 不列出、不提醒，但仍静默记录已知 review，避免以后加入范围时补发。
///
/// 按 GitHub 的语义：之后的 COMMENTED 不会抵消 CHANGES_REQUESTED，只有 APPROVED 或 dismiss 才会。
/// - 卡片上每个 reviewer 的状态：有表态（APPROVED / CHANGES_REQUESTED）取最新的表态，否则取最新的 COMMENTED；
///   DISMISSED / PENDING 永远不算；
/// - 提醒：每次同步、每个 reviewer 只看此前没见过的 review——其中有表态就按最新的表态发一条，否则按最新的评论发一条。
@Suite("SPEC — My PRs: detector, grouping, settings")
struct MyPRModelSpecTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func review(_ login: String, _ state: AuthoredReviewState, at minutes: Double, body: String? = nil, bot: Bool = false) -> AuthoredReview {
        AuthoredReview(login: login, isBot: bot, state: state, submittedAt: t0.addingTimeInterval(minutes * 60), bodyExcerpt: body)
    }

    static func pr(
        repository: String = "acme/web",
        number: Int = 512,
        title: String = "feat(billing): add usage-based plans",
        state: AuthoredPRState = .open,
        isDraft: Bool = false,
        reviewDecision: String? = nil,
        reviews: [AuthoredReview] = [],
        pending: [String] = [],
        updatedAt: String = "2026-12-07T07:00:00Z",
        known: Set<String> = [],
        unread: Set<String> = []
    ) -> AuthoredPullRequest {
        AuthoredPullRequest(
            repository: repository,
            number: number,
            title: title,
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            isDraft: isDraft,
            state: state,
            reviewDecision: reviewDecision,
            reviews: reviews,
            pendingReviewers: pending,
            commentCount: 0,
            unresolvedThreadCount: 0,
            updatedAt: updatedAt,
            knownReviewKeys: known,
            unreadReviewKeys: unread
        )
    }

    static func merge(_ previous: AuthoredPullRequest?, _ current: AuthoredPullRequest, settings: MyPRSettings = MyPRSettings()) -> MyPRMergeResult {
        MyPRActivityDetector.merge(previous: previous, current: current, settings: settings, viewerLogin: "me")
    }

    // MARK: identity

    @Test("A PR is identified by repo and number; review keys distinguish reviewer and submission time")
    func identity() {
        #expect(AuthoredPullRequest.makeID(repository: "acme/web", number: 512) == "acme/web#512")
        #expect(Self.pr().id == "acme/web#512")
        let a = Self.review("Bob", .commented, at: 0)
        let b = Self.review("bob", .commented, at: 0)
        let c = Self.review("bob", .approved, at: 5)
        #expect(a.reviewKey == b.reviewKey, "logins compare case-insensitively")
        #expect(a.reviewKey != c.reviewKey, "a later submission is a different review")
    }

    // MARK: card state per reviewer

    @Test("Card state per reviewer: latest APPROVED/CHANGES_REQUESTED wins over later comments; else latest comment; dismissed never counts")
    func effectiveReviewerState() throws {
        let pr = Self.pr(reviews: [
            Self.review("alice", .changesRequested, at: 1),
            Self.review("bob", .changesRequested, at: 10, body: "两处金额计算没处理时区"),
            Self.review("carol", .commented, at: 5),
            Self.review("dave", .dismissed, at: 6),
            Self.review("erin", .dismissed, at: 7),
            Self.review("erin", .commented, at: 8, body: "看了下文档部分"),
            Self.review("bob", .commented, at: 20, body: "补充：测试也要加"),
            Self.review("alice", .approved, at: 30),
            Self.review("carol", .commented, at: 9, body: "nit: 命名"),
        ])

        // 排序：按该 reviewer 最近一次有效 review 的时间，新的在前；只有 dismissed 的 dave 不出现
        #expect(pr.reviewers.map(\.login) == ["alice", "bob", "carol", "erin"])
        #expect(pr.reviewers.map(\.state) == [.approved, .changesRequested, .commented, .commented])
        let bob = try #require(pr.reviewers.first { $0.login == "bob" })
        #expect(bob.bodyExcerpt == "两处金额计算没处理时区", "the card quotes the review that set the state")
        let carol = try #require(pr.reviewers.first { $0.login == "carol" })
        #expect(carol.bodyExcerpt == "nit: 命名", "latest comment when nothing opinionated")
    }

    // MARK: detector

    @Test("First discovery: existing reviews become known, nothing is unread, no notification")
    func firstDiscoveryIsSilent() {
        let current = Self.pr(reviews: [Self.review("alice", .approved, at: 5), Self.review("bob", .changesRequested, at: 10), Self.review("bob", .commented, at: 12)])
        let result = Self.merge(nil, current)
        #expect(result.events.isEmpty)
        #expect(result.pullRequest.unreadReviewKeys.isEmpty)
        #expect(result.pullRequest.knownReviewKeys == Set(current.reviews.map(\.reviewKey)))
        #expect(result.pullRequest.isUnread == false)
    }

    @Test("A review not seen before produces exactly one event and marks the PR unread")
    func newReviewNotifies() throws {
        let alice = Self.review("alice", .approved, at: 5)
        let previous = Self.pr(reviews: [alice], known: [alice.reviewKey])
        let bob = Self.review("bob", .changesRequested, at: 10, body: "两处金额计算没处理时区")
        let current = Self.pr(reviews: [alice, bob], updatedAt: "2026-12-07T07:42:00Z")

        let result = Self.merge(previous, current)

        #expect(result.events.count == 1)
        let event = try #require(result.events.first)
        #expect(event.pullRequestID == "acme/web#512")
        #expect(event.reviewer == "bob")
        #expect(event.state == .changesRequested)
        #expect(event.excerpt == "两处金额计算没处理时区")
        #expect(result.pullRequest.unreadReviewKeys == [bob.reviewKey])
        #expect(result.pullRequest.knownReviewKeys == [alice.reviewKey, bob.reviewKey])
        #expect(result.pullRequest.updatedAt == "2026-12-07T07:42:00Z", "fresh remote data wins")
    }

    @Test("One sync, one reviewer: request changes then a comment → one 'requested changes' event, card shows changes requested")
    func changesRequestedThenCommentInOneSync() throws {
        let cr = Self.review("bob", .changesRequested, at: 10, body: "两处金额计算没处理时区")
        let comment = Self.review("bob", .commented, at: 20, body: "补充：测试也要加")
        let result = Self.merge(Self.pr(), Self.pr(reviews: [cr, comment]))

        #expect(result.events.count == 1)
        let event = try #require(result.events.first)
        #expect(event.state == .changesRequested)
        #expect(event.excerpt == "两处金额计算没处理时区")
        #expect(result.pullRequest.reviewers.map(\.state) == [.changesRequested])
        #expect(result.pullRequest.knownReviewKeys == [cr.reviewKey, comment.reviewKey])
        #expect(result.pullRequest.group == .changesRequested)
    }

    @Test("One sync, one reviewer, comments only → one 'commented' event quoting the latest comment")
    func commentsOnlyInOneSync() throws {
        let first = Self.review("carol", .commented, at: 10, body: "先看了一半")
        let latest = Self.review("carol", .commented, at: 20, body: "nit: 命名")
        let result = Self.merge(Self.pr(), Self.pr(reviews: [first, latest]))

        #expect(result.events.map(\.state) == [.commented])
        #expect(result.events.first?.excerpt == "nit: 命名")
        #expect(result.pullRequest.group == .awaitingReview)
    }

    @Test("A later comment after an already-notified request for changes → one 'commented' event; the card still shows changes requested")
    func commentAfterNotifiedChangesRequest() throws {
        let cr = Self.review("bob", .changesRequested, at: 10)
        let previous = Self.pr(reviews: [cr], known: [cr.reviewKey])
        let comment = Self.review("bob", .commented, at: 20, body: "补充：测试也要加")

        let result = Self.merge(previous, Self.pr(reviews: [cr, comment]))

        #expect(result.events.map(\.state) == [.commented])
        #expect(result.events.first?.excerpt == "补充：测试也要加")
        #expect(result.pullRequest.reviewers.map(\.state) == [.changesRequested])
        #expect(result.pullRequest.group == .changesRequested)
    }

    @Test("Request for changes, then approval: the approval notifies and the card flips to approved")
    func changesRequestedThenApproved() throws {
        let cr = Self.review("bob", .changesRequested, at: 10)
        let approve = Self.review("bob", .approved, at: 30, body: "LGTM")

        let later = Self.merge(Self.pr(reviews: [cr], known: [cr.reviewKey]), Self.pr(reviewDecision: "APPROVED", reviews: [cr, approve]))
        #expect(later.events.map(\.state) == [.approved])
        #expect(later.pullRequest.reviewers.map(\.state) == [.approved])
        #expect(later.pullRequest.group == .approved)

        let sameSync = Self.merge(Self.pr(), Self.pr(reviewDecision: "APPROVED", reviews: [cr, approve]))
        #expect(sameSync.events.map(\.state) == [.approved], "the latest opinionated new review wins")
        #expect(sameSync.events.first?.excerpt == "LGTM")
    }

    @Test("Different reviewers each get their own event in the same sync")
    func oneEventPerReviewer() {
        let result = Self.merge(Self.pr(), Self.pr(reviews: [
            Self.review("bob", .changesRequested, at: 10),
            Self.review("alice", .approved, at: 11),
            Self.review("bob", .commented, at: 12),
        ]))
        #expect(result.events.count == 2)
        #expect(Set(result.events.map(\.reviewer)) == ["bob", "alice"])
        #expect(result.events.first { $0.reviewer == "bob" }?.state == .changesRequested)
    }

    @Test("Review kinds the user turned off are recorded as known but neither notify nor mark unread")
    func kindsFilter() {
        var settings = MyPRSettings()
        settings.notifyOn = [.changesRequested]
        let approved = Self.review("alice", .approved, at: 5)
        let result = Self.merge(Self.pr(), Self.pr(reviews: [approved]), settings: settings)
        #expect(result.events.isEmpty)
        #expect(result.pullRequest.unreadReviewKeys.isEmpty)
        #expect(result.pullRequest.knownReviewKeys.contains(approved.reviewKey))
    }

    @Test("Turned-off kinds are ignored before choosing: with only comments enabled, request changes + comment → 'commented'")
    func kindsFilterBeforeChoosing() {
        var settings = MyPRSettings()
        settings.notifyOn = [.commented]
        let result = Self.merge(Self.pr(), Self.pr(reviews: [
            Self.review("bob", .changesRequested, at: 10),
            Self.review("bob", .commented, at: 20, body: "补充：测试也要加"),
        ]), settings: settings)
        #expect(result.events.map(\.state) == [.commented])
        #expect(result.events.first?.excerpt == "补充：测试也要加")
    }

    @Test("Never notify about the viewer's own review (case-insensitive login), dismissed reviews, or bots while ignoreBots is on")
    func silentReviews() {
        let own = Self.review("Me", .commented, at: 1)
        let dismissed = Self.review("dave", .dismissed, at: 2)
        let bot = Self.review("ci-reporter", .commented, at: 3, bot: true)
        let current = Self.pr(reviews: [own, dismissed, bot])

        let quiet = Self.merge(Self.pr(), current)
        #expect(quiet.events.isEmpty)
        #expect(quiet.pullRequest.unreadReviewKeys.isEmpty)
        #expect(quiet.pullRequest.knownReviewKeys.isSuperset(of: [own.reviewKey, dismissed.reviewKey, bot.reviewKey]))

        var withBots = MyPRSettings()
        withBots.ignoreBots = false
        let loud = Self.merge(Self.pr(), current, settings: withBots)
        #expect(loud.events.map(\.reviewer) == ["ci-reporter"])
    }

    @Test("Unread carries over until read; markRead clears it")
    func unreadCarriesOver() {
        let bob = Self.review("bob", .changesRequested, at: 10)
        let previous = Self.pr(reviews: [bob], known: [bob.reviewKey], unread: [bob.reviewKey])
        let result = Self.merge(previous, Self.pr(reviews: [bob]))
        #expect(result.events.isEmpty)
        #expect(result.pullRequest.unreadReviewKeys == [bob.reviewKey])

        var read = result.pullRequest
        read.markRead()
        #expect(read.isUnread == false)
        #expect(read.knownReviewKeys == [bob.reviewKey])
    }

    @Test("PRs outside the repository scope stay silent but still learn their reviews")
    func repositoryScope() {
        var settings = MyPRSettings()
        settings.limitToRepositories = true
        settings.repositories = ["acme/api"]
        let bob = Self.review("bob", .changesRequested, at: 10)
        let result = Self.merge(Self.pr(repository: "acme/web"), Self.pr(repository: "acme/web", reviews: [bob]), settings: settings)
        #expect(result.events.isEmpty)
        #expect(result.pullRequest.unreadReviewKeys.isEmpty)
        #expect(result.pullRequest.knownReviewKeys == [bob.reviewKey])

        let inScope = Self.merge(Self.pr(repository: "acme/api", number: 9), Self.pr(repository: "acme/api", number: 9, reviews: [bob]), settings: settings)
        #expect(inScope.events.count == 1)
    }

    // MARK: notification text

    @Test("Notification title states who did what; body names the PR and quotes the review's first line")
    func notificationText() {
        func event(_ state: AuthoredReviewState, _ reviewer: String, excerpt: String? = nil) -> MyPRReviewEvent {
            MyPRReviewEvent(pullRequestID: "acme/web#512", repository: "acme/web", number: 512, title: "feat(billing): add usage-based plans", reviewer: reviewer, state: state, excerpt: excerpt)
        }
        #expect(event(.changesRequested, "bob").notificationTitle(in: .zhHans) == "bob 要求修改你的 PR")
        #expect(event(.changesRequested, "bob").notificationTitle(in: .en) == "bob requested changes on your PR")
        #expect(event(.approved, "alice").notificationTitle(in: .zhHans) == "alice 通过了你的 PR")
        #expect(event(.approved, "alice").notificationTitle(in: .en) == "alice approved your PR")
        #expect(event(.commented, "carol").notificationTitle(in: .zhHans) == "carol 评论了你的 PR")
        #expect(event(.commented, "carol").notificationTitle(in: .en) == "carol commented on your PR")

        #expect(event(.changesRequested, "bob", excerpt: "两处金额计算没处理时区").notificationBody == "acme/web #512 · feat(billing): add usage-based plans\n两处金额计算没处理时区")
        #expect(event(.approved, "alice").notificationBody == "acme/web #512 · feat(billing): add usage-based plans")
    }

    // MARK: grouping

    @Test("Group: reviewDecision CHANGES_REQUESTED or any reviewer whose card state is changes requested → changes requested; reviewDecision APPROVED → approved; otherwise awaiting review")
    func grouping() {
        #expect(Self.pr(reviewDecision: "CHANGES_REQUESTED", reviews: [Self.review("bob", .changesRequested, at: 1), Self.review("alice", .approved, at: 2)]).group == .changesRequested)
        #expect(Self.pr(reviewDecision: "CHANGES_REQUESTED", reviews: [Self.review("bob", .commented, at: 5)]).group == .changesRequested, "GitHub's own decision is trusted")
        #expect(Self.pr(reviews: [Self.review("bob", .changesRequested, at: 1), Self.review("bob", .commented, at: 5)]).group == .changesRequested, "a later comment does not cancel a request for changes")
        #expect(Self.pr(reviewDecision: "APPROVED", reviews: [Self.review("alice", .approved, at: 2)]).group == .approved)
        #expect(Self.pr(reviews: [Self.review("bob", .changesRequested, at: 1), Self.review("bob", .approved, at: 5)]).group == .awaitingReview, "approval replaces the request for changes; without reviewDecision APPROVED it is not 'approved' yet")
        #expect(Self.pr(reviews: [Self.review("carol", .commented, at: 1)], pending: ["dave"]).group == .awaitingReview)
        #expect(Self.pr(isDraft: true).group == .awaitingReview)
        #expect(Self.pr(reviews: [Self.review("bob", .dismissed, at: 1)]).group == .awaitingReview, "a dismissed review is not a request for changes")
        #expect(MyPRGroup.allCases == [.changesRequested, .awaitingReview, .approved])
    }

    @Test("Sections: only open, in-scope PRs; groups in fixed order, empty groups omitted, newest activity first")
    func sections() {
        let changes = Self.pr(number: 512, reviews: [Self.review("bob", .changesRequested, at: 1)], updatedAt: "2026-12-07T07:42:00Z")
        let waitingOld = Self.pr(repository: "acme/api", number: 498, updatedAt: "2026-12-06T10:00:00Z")
        let waitingNew = Self.pr(number: 520, isDraft: true, updatedAt: "2026-12-07T08:00:00Z")
        let merged = Self.pr(number: 487, state: .merged, reviewDecision: "APPROVED")

        let sections = MyPRGrouping.sections([waitingOld, merged, changes, waitingNew], settings: MyPRSettings())
        #expect(sections.map(\.group) == [.changesRequested, .awaitingReview])
        #expect(sections.first?.pullRequests.map(\.id) == ["acme/web#512"])
        #expect(sections.last?.pullRequests.map(\.id) == ["acme/web#520", "acme/api#498"])

        var scoped = MyPRSettings()
        scoped.limitToRepositories = true
        scoped.repositories = ["acme/api"]
        let onlyAPI = MyPRGrouping.sections([waitingOld, changes, waitingNew], settings: scoped)
        #expect(onlyAPI.flatMap(\.pullRequests).map(\.id) == ["acme/api#498"])
    }

    // MARK: settings

    @Test("Defaults: tracking on, all three review kinds notify, bots ignored, all repositories")
    func settingsDefaults() {
        let s = MyPRSettings()
        #expect(s.isEnabled)
        #expect(Set(s.notifyOn) == [.approved, .changesRequested, .commented])
        #expect(s.ignoreBots)
        #expect(s.limitToRepositories == false)
        #expect(s.repositories.isEmpty)
        #expect(s.includes(repository: "anything/at-all"))
        #expect(AppSettings().myPRs == MyPRSettings())
    }

    @Test("Repository scope compares owner/name case-insensitively and only applies when limited")
    func scopeMatching() {
        var s = MyPRSettings()
        s.repositories = ["acme/api"]
        #expect(s.includes(repository: "acme/web"), "the list is ignored until the user limits the scope")
        s.limitToRepositories = true
        #expect(s.includes(repository: "ACME/API"))
        #expect(!s.includes(repository: "acme/web"))
    }

    @Test("Settings saved before this feature load with the defaults; a broken field falls back on its own")
    func settingsDecoding() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"pollIntervalSeconds":120}"#.utf8))
        #expect(legacy.myPRs == MyPRSettings())

        let partial = try JSONDecoder().decode(
            AppSettings.self,
            from: Data(#"{"myPRs":{"isEnabled":false,"notifyOn":"oops","limitToRepositories":true,"repositories":["acme/api"]}}"#.utf8)
        )
        #expect(partial.myPRs.isEnabled == false)
        #expect(Set(partial.myPRs.notifyOn) == [.approved, .changesRequested, .commented], "a malformed field falls back to its default")
        #expect(partial.myPRs.limitToRepositories)
        #expect(partial.myPRs.repositories == ["acme/api"])

        var custom = AppSettings()
        custom.myPRs.ignoreBots = false
        custom.myPRs.notifyOn = [.changesRequested]
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(custom))
        #expect(roundTrip.myPRs == custom.myPRs)
    }

    @Test("A persisted PR survives a JSON round trip, including its reviews and known and unread review keys")
    func modelCodable() throws {
        let cr = Self.review("bob", .changesRequested, at: 10, body: "两处金额计算没处理时区")
        let comment = Self.review("bob", .commented, at: 20, body: "补充：测试也要加")
        var original = Self.pr(reviewDecision: "CHANGES_REQUESTED", reviews: [cr, comment], pending: ["carol", "Platform"], known: [cr.reviewKey, comment.reviewKey], unread: [comment.reviewKey])
        original.archivedAt = Self.t0
        let decoded = try JSONDecoder().decode(AuthoredPullRequest.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
        #expect(decoded.reviewers.map(\.state) == [.changesRequested])
    }
}

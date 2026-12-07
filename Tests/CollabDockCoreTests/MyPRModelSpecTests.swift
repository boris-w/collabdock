import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：「我的 PR」第一期（只做感知）的核心规则。
///
/// 交互方案已与用户确认：
/// - 列出我发起的、开着的 PR（含 Draft），按「要求修改 → 等待 review → 已通过」分组；
/// - 有人提交 review（通过 / 要求修改 / 评论）时提醒并标未读；普通评论、自己的 review、机器人、PENDING 不提醒；
/// - 第一次看到某个 PR 时，它已有的 review 一律算「已知」，不补发通知；
/// - 同一 reviewer 在一次同步之间提交的多条 review 只看最新一条（自然合并成一条通知）；
/// - 仓库范围默认全部，可以只看选中的仓库；范围外的 PR 不列出、不提醒，但仍静默记录已知 review，避免以后加入范围时补发。
@Suite("SPEC — My PRs: detector, grouping, settings")
struct MyPRModelSpecTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func reviewer(_ login: String, _ state: AuthoredReviewState, at minutes: Double, body: String? = nil, bot: Bool = false) -> AuthoredReviewerState {
        AuthoredReviewerState(login: login, isBot: bot, state: state, submittedAt: t0.addingTimeInterval(minutes * 60), bodyExcerpt: body)
    }

    static func pr(
        repository: String = "acme/web",
        number: Int = 512,
        title: String = "feat(billing): add usage-based plans",
        state: AuthoredPRState = .open,
        isDraft: Bool = false,
        reviewDecision: String? = nil,
        reviewers: [AuthoredReviewerState] = [],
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
            reviewers: reviewers,
            pendingReviewers: pending,
            commentCount: 0,
            unresolvedThreadCount: 0,
            updatedAt: updatedAt,
            knownReviewKeys: known,
            unreadReviewKeys: unread
        )
    }

    // MARK: identity

    @Test("A PR is identified by repo and number; review keys distinguish reviewer and submission time")
    func identity() {
        #expect(AuthoredPullRequest.makeID(repository: "acme/web", number: 512) == "acme/web#512")
        #expect(Self.pr().id == "acme/web#512")
        let a = Self.reviewer("Bob", .commented, at: 0)
        let b = Self.reviewer("bob", .commented, at: 0)
        let c = Self.reviewer("bob", .approved, at: 5)
        #expect(a.reviewKey == b.reviewKey, "logins compare case-insensitively")
        #expect(a.reviewKey != c.reviewKey, "a later submission is a different review")
    }

    // MARK: detector

    @Test("First discovery: existing reviews become known, nothing is unread, no notification")
    func firstDiscoveryIsSilent() {
        let current = Self.pr(reviewers: [Self.reviewer("bob", .changesRequested, at: 10), Self.reviewer("alice", .approved, at: 5)])
        let result = MyPRActivityDetector.merge(previous: nil, current: current, settings: MyPRSettings(), viewerLogin: "me")
        #expect(result.events.isEmpty)
        #expect(result.pullRequest.unreadReviewKeys.isEmpty)
        #expect(result.pullRequest.knownReviewKeys == Set(current.reviewers.map(\.reviewKey)))
        #expect(result.pullRequest.isUnread == false)
    }

    @Test("A review not seen before produces exactly one event and marks the PR unread")
    func newReviewNotifies() throws {
        let alice = Self.reviewer("alice", .approved, at: 5)
        let previous = Self.pr(reviewers: [alice], known: [alice.reviewKey])
        let bob = Self.reviewer("bob", .changesRequested, at: 10, body: "两处金额计算没处理时区")
        let current = Self.pr(reviewers: [bob, alice], updatedAt: "2026-12-07T07:42:00Z")

        let result = MyPRActivityDetector.merge(previous: previous, current: current, settings: MyPRSettings(), viewerLogin: "me")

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

    @Test("Several reviews by one reviewer between syncs: only the latest counts, so one event")
    func sameReviewerCoalesces() throws {
        let first = Self.reviewer("bob", .commented, at: 1)
        let previous = Self.pr(reviewers: [first], known: [first.reviewKey])
        let latest = Self.reviewer("bob", .approved, at: 20)
        let result = MyPRActivityDetector.merge(previous: previous, current: Self.pr(reviewers: [latest]), settings: MyPRSettings(), viewerLogin: "me")
        #expect(result.events.map(\.state) == [.approved])
        #expect(result.events.map(\.reviewer) == ["bob"])
    }

    @Test("Review kinds the user turned off are recorded as known but neither notify nor mark unread")
    func kindsFilter() {
        var settings = MyPRSettings()
        settings.notifyOn = [.changesRequested]
        let previous = Self.pr()
        let approved = Self.reviewer("alice", .approved, at: 5)
        let result = MyPRActivityDetector.merge(previous: previous, current: Self.pr(reviewers: [approved]), settings: settings, viewerLogin: "me")
        #expect(result.events.isEmpty)
        #expect(result.pullRequest.unreadReviewKeys.isEmpty)
        #expect(result.pullRequest.knownReviewKeys.contains(approved.reviewKey))
    }

    @Test("Never notify about the viewer's own review (case-insensitive login), dismissed reviews, or bots while ignoreBots is on")
    func silentReviews() {
        let previous = Self.pr()
        let own = Self.reviewer("Me", .commented, at: 1)
        let dismissed = Self.reviewer("dave", .dismissed, at: 2)
        let bot = Self.reviewer("ci-reporter", .commented, at: 3, bot: true)
        let current = Self.pr(reviewers: [own, dismissed, bot])

        let quiet = MyPRActivityDetector.merge(previous: previous, current: current, settings: MyPRSettings(), viewerLogin: "me")
        #expect(quiet.events.isEmpty)
        #expect(quiet.pullRequest.unreadReviewKeys.isEmpty)
        #expect(quiet.pullRequest.knownReviewKeys.isSuperset(of: [own.reviewKey, dismissed.reviewKey, bot.reviewKey]))

        var withBots = MyPRSettings()
        withBots.ignoreBots = false
        let loud = MyPRActivityDetector.merge(previous: previous, current: current, settings: withBots, viewerLogin: "me")
        #expect(loud.events.map(\.reviewer) == ["ci-reporter"])
    }

    @Test("Unread carries over until read; markRead clears it")
    func unreadCarriesOver() {
        let bob = Self.reviewer("bob", .changesRequested, at: 10)
        let previous = Self.pr(reviewers: [bob], known: [bob.reviewKey], unread: [bob.reviewKey])
        let result = MyPRActivityDetector.merge(previous: previous, current: Self.pr(reviewers: [bob]), settings: MyPRSettings(), viewerLogin: "me")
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
        let bob = Self.reviewer("bob", .changesRequested, at: 10)
        let result = MyPRActivityDetector.merge(previous: Self.pr(repository: "acme/web"), current: Self.pr(repository: "acme/web", reviewers: [bob]), settings: settings, viewerLogin: "me")
        #expect(result.events.isEmpty)
        #expect(result.pullRequest.unreadReviewKeys.isEmpty)
        #expect(result.pullRequest.knownReviewKeys == [bob.reviewKey])

        let inScope = MyPRActivityDetector.merge(previous: Self.pr(repository: "acme/api", number: 9), current: Self.pr(repository: "acme/api", number: 9, reviewers: [bob]), settings: settings, viewerLogin: "me")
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

    @Test("Group: a latest CHANGES_REQUESTED or reviewDecision CHANGES_REQUESTED → changes requested; reviewDecision APPROVED → approved; otherwise awaiting review")
    func grouping() {
        #expect(Self.pr(reviewDecision: "CHANGES_REQUESTED", reviewers: [Self.reviewer("bob", .changesRequested, at: 1), Self.reviewer("alice", .approved, at: 2)]).group == .changesRequested)
        #expect(Self.pr(reviewDecision: "APPROVED", reviewers: [Self.reviewer("alice", .approved, at: 2)]).group == .approved)
        #expect(Self.pr(reviewDecision: "CHANGES_REQUESTED", reviewers: [Self.reviewer("bob", .commented, at: 5)]).group == .changesRequested, "GitHub still blocks on an earlier request for changes after the reviewer only comments")
        #expect(Self.pr(reviewers: [Self.reviewer("carol", .commented, at: 1)], pending: ["dave"]).group == .awaitingReview)
        #expect(Self.pr(isDraft: true).group == .awaitingReview)
        #expect(Self.pr(reviewers: [Self.reviewer("bob", .dismissed, at: 1)]).group == .awaitingReview, "a dismissed review is not a request for changes")
        #expect(MyPRGroup.allCases == [.changesRequested, .awaitingReview, .approved])
    }

    @Test("Sections: only open, in-scope PRs; groups in fixed order, empty groups omitted, newest activity first")
    func sections() {
        let changes = Self.pr(number: 512, reviewers: [Self.reviewer("bob", .changesRequested, at: 1)], updatedAt: "2026-12-07T07:42:00Z")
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

    @Test("A persisted PR survives a JSON round trip, including known and unread review keys")
    func modelCodable() throws {
        let bob = Self.reviewer("bob", .changesRequested, at: 10, body: "两处金额计算没处理时区")
        var original = Self.pr(reviewDecision: "CHANGES_REQUESTED", reviewers: [bob], pending: ["carol", "Platform"], known: [bob.reviewKey], unread: [bob.reviewKey])
        original.archivedAt = Self.t0
        let decoded = try JSONDecoder().decode(AuthoredPullRequest.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
    }
}

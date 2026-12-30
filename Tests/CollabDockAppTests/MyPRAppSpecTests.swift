import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// SPEC（实现前为红）：「我的 PR」在 App 层的编排（第一期只做感知，不做任何处理动作）。
///
/// - 弹窗多一个 Tab：收件箱 | 我的 PR | 已完成；
/// - 同步节奏：手动刷新必跑；自动同步首次必跑，之后至少隔 180 秒；打开弹窗时距上次超过 60 秒也跑一次；
/// - 有人提交 review → 发系统通知、PR 标未读、Tab 未读数 / 菜单栏小圆点；点开卡片、「在 GitHub 打开」、「标为已读」、点通知都清掉未读；
/// - 合并 / 关闭 → 进「已完成」；「清空已完成」一并清掉；
/// - 关掉「跟踪我的 PR」就不抓取、不展示。
@MainActor
@Suite("SPEC — My PRs: app orchestration", .serialized)
struct MyPRAppSpecTests {
    struct Harness {
        let coordinator: AppCoordinator
        let fetcher: ScriptedAuthoredFetcher
        let system: RecordingSystemIntegration
        let store: MemoryTaskStore
        let clock: MutableClock
    }

    private func harness(
        settings: AppSettings = AppSettings(),
        store: MemoryTaskStore = MemoryTaskStore(),
        fetcher: ScriptedAuthoredFetcher = ScriptedAuthoredFetcher()
    ) -> Harness {
        let system = RecordingSystemIntegration()
        let clock = MutableClock()
        var factory = FakeConnectorFactory()
        factory.authored = fetcher
        let c = AppCoordinator(
            autoStart: false,
            settingsStore: InMemorySettingsStore(settings),
            detector: StaticEnvironment(),
            taskStore: store,
            connectorFactory: factory,
            ariesBackend: .offlineForTesting,
            systemIntegration: system,
            clock: clock
        )
        return Harness(coordinator: c, fetcher: fetcher, system: system, store: store, clock: clock)
    }

    static let alice = AppFixtures.review("alice", .approved, minutes: 1)
    static let bob = AppFixtures.review("bob", .changesRequested, minutes: 30, body: "两处金额计算没处理时区")

    @Test("The popover has three tabs: Inbox | My PRs | Done")
    func tabs() {
        #expect(AppCoordinator.PopoverTab.allCases == [.inbox, .myPRs, .completed])
        #expect(!AppCoordinator.PopoverTab.myPRs.displayName.isEmpty)
    }

    @Test("First sync lists my open PRs by group without notifying about reviews that already existed")
    func firstSyncIsQuiet() async throws {
        let fetcher = ScriptedAuthoredFetcher([.success(AuthoredPRFetchResult(
            viewerLogin: "me",
            refreshed: [
                AppFixtures.authoredPR(reviews: [Self.bob], reviewDecision: "CHANGES_REQUESTED"),
                AppFixtures.authoredPR(repository: "acme/api", number: 498, reviews: [Self.alice], reviewDecision: "APPROVED"),
            ]
        ))])
        let h = harness(fetcher: fetcher)

        await h.coordinator.syncNow(manual: true)

        #expect(h.fetcher.fetchCount == 1)
        #expect(h.coordinator.myPRSections.map(\.group) == [.changesRequested, .approved])
        #expect(h.coordinator.myPRUnreadCount == 0)
        #expect(h.system.myPRNotifications.isEmpty)
        #expect(await eventually { await h.store.authored.count == 2 })
    }

    @Test("A new review posts one notification, marks the PR unread, and counts toward the tab badge")
    func newReviewNotifies() async throws {
        let fetcher = ScriptedAuthoredFetcher([
            .success(AuthoredPRFetchResult(viewerLogin: "me", refreshed: [AppFixtures.authoredPR(reviews: [Self.alice])])),
            .success(AuthoredPRFetchResult(viewerLogin: "me", refreshed: [AppFixtures.authoredPR(reviews: [Self.bob, Self.alice], updatedAt: "2026-12-07T07:42:00Z")])),
        ])
        let h = harness(fetcher: fetcher)

        await h.coordinator.syncNow(manual: true)
        await h.coordinator.syncNow(manual: true)

        #expect(h.system.myPRNotifications.count == 1)
        let posted = try #require(h.system.myPRNotifications.first)
        #expect(posted.pullRequestID == "acme/web#512")
        #expect(posted.event.reviewer == "bob")
        #expect(posted.event.state == .changesRequested)
        #expect(h.coordinator.myPRUnreadCount == 1)
        #expect(try #require(h.coordinator.authoredPullRequests.first { $0.id == "acme/web#512" }).isUnread)
        #expect(await eventually { await h.store.authored["acme/web#512"]?.isUnread == true })
    }

    @Test("System notifications respect the global notification switch; the unread state does not")
    func notificationSwitch() async throws {
        var settings = AppSettings()
        settings.notificationsEnabled = false
        let fetcher = ScriptedAuthoredFetcher([
            .success(AuthoredPRFetchResult(viewerLogin: "me", refreshed: [AppFixtures.authoredPR()])),
            .success(AuthoredPRFetchResult(viewerLogin: "me", refreshed: [AppFixtures.authoredPR(reviews: [Self.bob], updatedAt: "2026-12-07T07:42:00Z")])),
        ])
        let h = harness(settings: settings, fetcher: fetcher)

        await h.coordinator.syncNow(manual: true)
        await h.coordinator.syncNow(manual: true)

        #expect(h.system.myPRNotifications.isEmpty)
        #expect(h.coordinator.myPRUnreadCount == 1)
    }

    @Test("Cadence: manual always; automatic first time then every 180 s; popover open after 60 s")
    func cadence() async throws {
        let h = harness()

        await h.coordinator.syncNow(manual: false)
        #expect(h.fetcher.fetchCount == 1, "the first automatic sync always checks my PRs")
        h.clock.advance(by: 30)
        await h.coordinator.syncNow(manual: false)
        #expect(h.fetcher.fetchCount == 1)
        h.clock.advance(by: 151)
        await h.coordinator.syncNow(manual: false)
        #expect(h.fetcher.fetchCount == 2)

        await h.coordinator.syncNow(manual: true)
        #expect(h.fetcher.fetchCount == 3, "a manual refresh always checks")

        h.clock.advance(by: 30)
        await h.coordinator.popoverDidOpen()
        #expect(h.fetcher.fetchCount == 3)
        h.clock.advance(by: 31)
        await h.coordinator.popoverDidOpen()
        #expect(h.fetcher.fetchCount == 4)
    }

    @Test("The sync hands the tracker what it already knows: fingerprints and tracked open PRs")
    func requestCarriesState() async throws {
        let open = AppFixtures.authoredPR()
        let done = AppFixtures.authoredPR(number: 487, state: .merged, archivedAt: Date(timeIntervalSince1970: 1_799_000_000))
        let h = harness(store: MemoryTaskStore(authored: [open, done]))
        await h.coordinator.loadPersistedItems()

        await h.coordinator.syncNow(manual: true)

        let request = try #require(h.fetcher.requests.last)
        #expect(request.knownFingerprints == ["acme/web#512": "2026-12-07T07:00:00Z"])
        #expect(request.trackedOpenIDs == ["acme/web#512"])
    }

    @Test("Opening the card, opening it on GitHub, or marking it read clears unread and is saved")
    func readActions() async throws {
        let unread = { (n: Int) in AppFixtures.authoredPR(number: n, reviews: [Self.bob], known: [Self.bob.reviewKey], unread: [Self.bob.reviewKey]) }
        let h = harness(store: MemoryTaskStore(authored: [unread(1), unread(2), unread(3)]))
        await h.coordinator.loadPersistedItems()
        #expect(h.coordinator.myPRUnreadCount == 3)

        h.coordinator.openMyPRDetail(id: "acme/web#1")
        #expect(h.coordinator.selectedTab == .myPRs)
        #expect(h.coordinator.requestedMyPRDetailID == "acme/web#1")

        h.coordinator.openMyPRInGitHub(id: "acme/web#2")
        #expect(h.system.openedURLs.map(\.absoluteString) == ["https://github.com/acme/web/pull/2"])

        h.coordinator.markMyPRRead(id: "acme/web#3")

        #expect(h.coordinator.myPRUnreadCount == 0)
        #expect(h.coordinator.authoredPullRequests.allSatisfy { !$0.isUnread })
        #expect(await eventually { await h.store.authored.values.allSatisfy { !$0.isUnread } })
    }

    @Test("Clicking a my-PR notification opens that PR in the My PRs tab and marks it read")
    func notificationClick() async throws {
        let pr = AppFixtures.authoredPR(reviews: [Self.bob], known: [Self.bob.reviewKey], unread: [Self.bob.reviewKey])
        let h = harness(store: MemoryTaskStore(authored: [pr]))
        await h.coordinator.loadPersistedItems()

        h.system.onNotificationSelectedItem?("acme/web#512")

        #expect(h.coordinator.selectedTab == .myPRs)
        #expect(h.coordinator.requestedMyPRDetailID == "acme/web#512")
        #expect(h.coordinator.myPRUnreadCount == 0)
    }

    @Test("Clicking an inbox notification still opens the inbox")
    func inboxNotificationClickUnchanged() async throws {
        let item = AppFixtures.prItem(number: 7)
        let h = harness(store: MemoryTaskStore(items: [item]))
        await h.coordinator.loadPersistedItems()

        h.system.onNotificationSelectedItem?(item.id)

        #expect(h.coordinator.selectedTab == .inbox)
        #expect(h.coordinator.requestedDetailItemID == item.id)
    }

    @Test("Merged or closed PRs move to Done and leave the My PRs list; clearing Done removes them too")
    func archiveAndClear() async throws {
        let open = AppFixtures.authoredPR()
        let h = harness(store: MemoryTaskStore(authored: [open]), fetcher: ScriptedAuthoredFetcher([
            .success(AuthoredPRFetchResult(viewerLogin: "me", finalStates: ["acme/web#512": .merged])),
        ]))
        await h.coordinator.loadPersistedItems()

        await h.coordinator.syncNow(manual: true)

        #expect(h.coordinator.myPRSections.isEmpty)
        let done = try #require(h.coordinator.completedAuthoredPullRequests.first)
        #expect(done.id == "acme/web#512")
        #expect(done.state == .merged)
        #expect(h.system.myPRNotifications.isEmpty)

        h.coordinator.clearCompletedItems()
        #expect(h.coordinator.completedAuthoredPullRequests.isEmpty)
        #expect(h.coordinator.authoredPullRequests.isEmpty)
        #expect(await eventually { await h.store.authored.isEmpty })
    }

    @Test("Saved PRs are restored on launch, unread state included")
    func restoresOnLaunch() async throws {
        let unread = AppFixtures.authoredPR(reviews: [Self.bob], known: [Self.bob.reviewKey], unread: [Self.bob.reviewKey])
        let h = harness(store: MemoryTaskStore(authored: [unread, AppFixtures.authoredPR(repository: "acme/api", number: 498)]))

        await h.coordinator.loadPersistedItems()

        #expect(Set(h.coordinator.authoredPullRequests.map(\.id)) == ["acme/web#512", "acme/api#498"])
        #expect(h.coordinator.myPRUnreadCount == 1)
    }

    @Test("A failed check keeps what is already shown")
    func failureKeepsData() async throws {
        struct Boom: Error {}
        let pr = AppFixtures.authoredPR(reviews: [Self.alice], known: [Self.alice.reviewKey])
        let fetcher = ScriptedAuthoredFetcher([.failure(Boom())])
        let h = harness(store: MemoryTaskStore(authored: [pr]), fetcher: fetcher)
        await h.coordinator.loadPersistedItems()

        await h.coordinator.syncNow(manual: true)

        #expect(h.fetcher.fetchCount == 1)
        #expect(h.coordinator.authoredPullRequests == [pr])
        #expect(await h.store.authored["acme/web#512"] == pr)
    }

    @Test("Tracking turned off: no GitHub calls for my PRs, nothing listed, no badge")
    func trackingOff() async throws {
        var settings = AppSettings()
        settings.myPRs.isEnabled = false
        let unread = AppFixtures.authoredPR(reviews: [Self.bob], known: [Self.bob.reviewKey], unread: [Self.bob.reviewKey])
        let h = harness(settings: settings, store: MemoryTaskStore(authored: [unread]))
        await h.coordinator.loadPersistedItems()

        await h.coordinator.syncNow(manual: true)
        await h.coordinator.popoverDidOpen()

        #expect(h.fetcher.fetchCount == 0)
        #expect(h.coordinator.myPRSections.isEmpty)
        #expect(h.coordinator.myPRUnreadCount == 0)
    }

    @Test("Repository scope filters the list and the badge; the picker offers every repo seen so far")
    func repositoryScope() async throws {
        var settings = AppSettings()
        settings.myPRs.limitToRepositories = true
        settings.myPRs.repositories = ["acme/api"]
        let unreadWeb = AppFixtures.authoredPR(reviews: [Self.bob], known: [Self.bob.reviewKey], unread: [Self.bob.reviewKey])
        let api = AppFixtures.authoredPR(repository: "acme/api", number: 498)
        let h = harness(settings: settings, store: MemoryTaskStore(authored: [unreadWeb, api]))
        await h.coordinator.loadPersistedItems()

        #expect(h.coordinator.myPRSections.flatMap(\.pullRequests).map(\.id) == ["acme/api#498"])
        #expect(h.coordinator.myPRUnreadCount == 0)
        #expect(h.coordinator.myPRRepositoryOptions == ["acme/api", "acme/web"])
    }

    @Test("No tracker available (e.g. GitHub connector not set up): nothing happens and nothing crashes")
    func noFetcher() async throws {
        let system = RecordingSystemIntegration()
        var factory = FakeConnectorFactory()
        factory.authored = nil
        let c = AppCoordinator(
            autoStart: false,
            settingsStore: InMemorySettingsStore(),
            detector: StaticEnvironment(),
            taskStore: MemoryTaskStore(),
            connectorFactory: factory,
            ariesBackend: .offlineForTesting,
            systemIntegration: system,
            clock: MutableClock()
        )

        await c.syncNow(manual: true)

        #expect(c.authoredPullRequests.isEmpty)
        #expect(c.myPRSections.isEmpty)
    }
}

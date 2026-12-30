import Foundation
import Testing
@testable import CollabDockApp
@testable import CollabDockCore

/// SPEC（实现前为红）：点击 CollabDock 的通知要弹出菜单栏面板并定位到对应卡片。
///
/// 真实问题：CollabDock 是菜单栏应用（LSUIElement），没有普通窗口。点击通知时只调用了 `NSApp.activate` 并在内部选中卡片，
/// 面板没有打开，用户看起来「点了没反应」。通知上的动作按钮（打开 Lody / 停止 / 在 GitHub 打开）各自直接执行，不弹面板。
@MainActor
@Suite("SPEC — clicking a notification opens the menu-bar panel at that card", .serialized)
struct NotificationOpensPanelSpecTests {
    private struct Harness {
        let system: RecordingSystemIntegration
        let coordinator: AppCoordinator

        @MainActor
        init() {
            system = RecordingSystemIntegration()
            coordinator = AppCoordinator(
                autoStart: false,
                settingsStore: InMemorySettingsStore(),
                detector: StaticEnvironment(),
                taskStore: MemoryTaskStore(),
                connectorFactory: FakeConnectorFactory(),
                backendFactory: QueueBackendFactory([ScriptedBackend()]),
                ariesBackend: .offlineForTesting,
                systemIntegration: system,
                clock: FixedClock()
            )
        }
    }

    @Test("An inbox notification opens the panel on the inbox at that card")
    func inboxNotificationOpensPanel() {
        let h = Harness()
        let item = AppFixtures.prItem(number: 7, sha: "abc1234", status: .draftReady)
        h.coordinator.items = [item]
        h.coordinator.selectedTab = .myPRs

        h.system.onNotificationSelectedItem?(item.id)

        #expect(h.system.panelOpenRequests == 1)
        #expect(h.coordinator.selectedTab == .inbox)
        #expect(h.coordinator.requestedDetailItemID == item.id)
    }

    @Test("A My PRs notification opens the panel on My PRs at that pull request")
    func myPRNotificationOpensPanel() {
        let h = Harness()
        let pr = AppFixtures.authoredPR(repository: "acme/web", number: 512)
        h.coordinator.authoredPullRequests = [pr]

        h.system.onNotificationSelectedItem?(pr.id)

        #expect(h.system.panelOpenRequests == 1)
        #expect(h.coordinator.selectedTab == .myPRs)
        #expect(h.coordinator.requestedMyPRDetailID == pr.id)
    }

    @Test("A notification for a card that no longer exists still opens the panel, without a dangling detail request")
    func staleNotificationOpensPanelOnly() {
        let h = Harness()

        h.system.onNotificationSelectedItem?("github:acme/web#999:reviewRequested:fff9999")

        #expect(h.system.panelOpenRequests == 1)
        #expect(h.coordinator.requestedDetailItemID == nil)
        #expect(h.coordinator.requestedMyPRDetailID == nil)
    }

    @Test("Notification action buttons act directly and do not open the panel")
    func actionButtonsDoNotOpenPanel() {
        let h = Harness()
        var item = AppFixtures.prItem(number: 7, sha: "abc1234", status: .draftReady)
        item.sessionHandle = AgentSessionHandle(engine: .lody, sessionID: "lody-sess-1", workspacePath: "/tmp/collabdock-app-test-wt", launchMode: .nativeBackgroundSession)
        item.remoteSessionStatus = .completed
        h.coordinator.items = [item]

        h.system.onNotificationAction?(item.id, .openLody)

        #expect(h.system.panelOpenRequests == 0)
        #expect(h.system.handoffs == ["lody-sess-1"])
    }
}

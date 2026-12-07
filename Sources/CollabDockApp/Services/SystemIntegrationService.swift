import AppKit
import Foundation
import ServiceManagement
import UserNotifications
import CollabDockCore

/// 「已自动开始」通知支持的交互按钮（关联 PR #22）
public enum NotificationAction: String, CaseIterable, Hashable, Sendable {
    case openLody
    case stop
}

/// macOS 系统集成能力协议（通知、开机自启、界面语言覆盖与打开 Lody 会话），用于 `AppCoordinator` 依赖注入与单测隔离
@MainActor
public protocol SystemIntegrating: AnyObject {
    var onNotificationSelectedItem: ((String) -> Void)? { get set }
    var onNotificationAction: ((String, NotificationAction) -> Void)? { get set }
    func configureNotificationsIfAvailable()
    func postIncomingTaskNotification(for item: CollaborationItem, enabled: Bool)
    func postCompletionNotification(for item: CollaborationItem, summary: String, enabled: Bool)
    func postAutoStartNotification(for item: CollaborationItem, enabled: Bool)
    func postAutoStartFailureNotification(for item: CollaborationItem, message: String, enabled: Bool)
    func postMyPRReviewNotification(for pullRequest: AuthoredPullRequest, event: MyPRReviewEvent, enabled: Bool)
    func openExternalURL(_ url: URL)
    func setLaunchAtLogin(_ enabled: Bool) -> String?
    func applyInterfaceLanguage(_ appleLanguages: [String]?)
    func relaunchApplication()
    func openSessionHandoff(handle: AgentSessionHandle, lodyWorkspace: String?)
}

public extension SystemIntegrating {
    func relaunchApplication() {}
}

/// macOS 原生系统集成服务：UNUserNotificationCenter 通知、SMAppService 开机自启、一键接管会话与打开本地报告（关联 REQ-004, REQ-010, TASK-010, TASK-015）
@MainActor
public final class SystemIntegrationService: NSObject, UNUserNotificationCenterDelegate, SystemIntegrating {
    public static let shared = SystemIntegrationService()

    private static let autoStartCategoryID = "COLLABDOCK_AUTO_START"
    private static let openLodyActionID = "COLLABDOCK_OPEN_LODY"
    private static let stopReviewActionID = "COLLABDOCK_STOP_REVIEW"
    private static let myPRCategoryID = "COLLABDOCK_MY_PR_REVIEW"
    private static let viewMyPRActionID = "COLLABDOCK_VIEW_MY_PR"
    private static let openMyPRGitHubActionID = "COLLABDOCK_OPEN_MY_PR_GITHUB"

    public var onNotificationSelectedItem: ((String) -> Void)?
    public var onNotificationAction: ((String, NotificationAction) -> Void)?

    private var isRunningInsideAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private override init() {
        super.init()
    }

    public func configureNotificationsIfAvailable() {
        guard isRunningInsideAppBundle else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let openAction = UNNotificationAction(
            identifier: Self.openLodyActionID,
            title: L("Open Lody"),
            options: [.foreground]
        )
        let stopAction = UNNotificationAction(
            identifier: Self.stopReviewActionID,
            title: L("Stop"),
            options: [.destructive]
        )
        let autoStartCategory = UNNotificationCategory(
            identifier: Self.autoStartCategoryID,
            actions: [openAction, stopAction],
            intentIdentifiers: [],
            options: []
        )
        let viewMyPRAction = UNNotificationAction(
            identifier: Self.viewMyPRActionID,
            title: L("View"),
            options: [.foreground]
        )
        let openMyPRGitHubAction = UNNotificationAction(
            identifier: Self.openMyPRGitHubActionID,
            title: L("Open in GitHub"),
            options: [.foreground]
        )
        let myPRCategory = UNNotificationCategory(
            identifier: Self.myPRCategoryID,
            actions: [viewMyPRAction, openMyPRGitHubAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([autoStartCategory, myPRCategory])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    public func postIncomingTaskNotification(for item: CollaborationItem, enabled: Bool) {
        guard enabled, isRunningInsideAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(item.platform.displayName) · \(item.triggerKind.badgeText)"
        content.subtitle = "\(item.displayContextTag) (@\(item.triggeredBy))"
        content.body = item.triggerBody ?? item.title
        content.sound = .default
        content.userInfo = ["itemID": item.id]

        let request = UNNotificationRequest(
            identifier: "incoming-\(item.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func postCompletionNotification(for item: CollaborationItem, summary: String, enabled: Bool) {
        guard enabled, isRunningInsideAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = L("CollabDock · Review Finished")
        content.subtitle = "\(item.platform.displayName) · \(item.displayContextTag)"
        content.body = String(summary.prefix(140))
        content.sound = .default
        content.userInfo = ["itemID": item.id]

        let request = UNNotificationRequest(
            identifier: "done-\(item.id)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func postAutoStartNotification(for item: CollaborationItem, enabled: Bool) {
        guard enabled, isRunningInsideAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = L("CollabDock · Auto-Started Review")
        content.subtitle = "\(item.platform.displayName) · \(item.displayContextTag)"
        content.body = item.title
        content.sound = .default
        content.categoryIdentifier = Self.autoStartCategoryID
        content.userInfo = ["itemID": item.id]

        let request = UNNotificationRequest(
            identifier: "autostart-\(item.id)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func postAutoStartFailureNotification(for item: CollaborationItem, message: String, enabled: Bool) {
        guard enabled, isRunningInsideAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = L("CollabDock · Auto-Start Failed")
        content.subtitle = "\(item.platform.displayName) · \(item.displayContextTag)"
        content.body = String(message.prefix(140))
        content.sound = .default
        content.userInfo = ["itemID": item.id]

        let request = UNNotificationRequest(
            identifier: "autostart-fail-\(item.id)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func postMyPRReviewNotification(for pullRequest: AuthoredPullRequest, event: MyPRReviewEvent, enabled: Bool) {
        guard enabled, isRunningInsideAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = event.notificationTitle(in: CoreL10n.currentLanguage)
        content.body = event.notificationBody
        content.sound = .default
        content.categoryIdentifier = Self.myPRCategoryID
        content.userInfo = [
            "itemID": pullRequest.id,
            "externalURL": pullRequest.url.absoluteString
        ]

        let request = UNNotificationRequest(
            identifier: "mypr-\(pullRequest.id)-\(event.reviewer.lowercased())-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func openExternalURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    // MARK: - UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let itemID = response.notification.request.content.userInfo["itemID"] as? String
        let externalURLString = response.notification.request.content.userInfo["externalURL"] as? String
        let actionID = response.actionIdentifier
        await MainActor.run {
            guard let itemID else { return }
            switch actionID {
            case Self.openLodyActionID:
                self.onNotificationAction?(itemID, .openLody)
            case Self.stopReviewActionID:
                self.onNotificationAction?(itemID, .stop)
            case Self.openMyPRGitHubActionID:
                self.onNotificationSelectedItem?(itemID)
                if let urlString = externalURLString, let url = URL(string: urlString) {
                    self.openExternalURL(url)
                }
            default:
                NSApp.activate(ignoringOtherApps: true)
                self.onNotificationSelectedItem?(itemID)
            }
        }
    }

    // MARK: - 开机自启（SMAppService）

    public func setLaunchAtLogin(_ enabled: Bool) -> String? {
        guard isRunningInsideAppBundle else {
            return L("Launch at login requires running from the packaged CollabDock.app")
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return L("Failed to configure launch at login: %@", error.localizedDescription)
        }
    }

    // MARK: - 界面语言覆盖（App 级 AppleLanguages，重启后生效）

    public func applyInterfaceLanguage(_ appleLanguages: [String]?) {
        if let langs = appleLanguages, !langs.isEmpty {
            UserDefaults.standard.set(langs, forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
        UserDefaults.standard.synchronize()
    }

    public func relaunchApplication() {
        guard isRunningInsideAppBundle else { return }
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - 一键打开 Lody 会话（Lody Deep Link）

    public func openSessionHandoff(handle: AgentSessionHandle, lodyWorkspace: String?) {
        guard handle.engine == .lody else { return }
        let lodyBackend = LodyBackend(config: LodyConfig(workspace: lodyWorkspace ?? ""))
        if let deepLink = lodyBackend.sessionDeepLink(for: handle) {
            NSWorkspace.shared.open(deepLink)
            return
        }
        let command = lodyBackend.resumeShellCommand(for: handle)
        let escapedForAppleScript = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = """
        tell application "Terminal"
            activate
            do script "\(escapedForAppleScript)"
        end tell
        """

        if let appleScript = NSAppleScript(source: scriptSource) {
            var errorInfo: NSDictionary?
            appleScript.executeAndReturnError(&errorInfo)
            if errorInfo == nil {
                return
            }
        }

        // 若系统未授 Automation 权限，兜底复制命令到剪贴板并拉起终端
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.openApplication(at: terminalURL, configuration: NSWorkspace.OpenConfiguration())
    }
}

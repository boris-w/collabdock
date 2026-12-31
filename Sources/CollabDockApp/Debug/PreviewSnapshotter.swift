#if DEBUG
import AppKit
import SwiftUI
import CollabDockCore

@MainActor
public enum PreviewSnapshotter {
    public static func runIfRequested() {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--snapshot-dir"), idx + 1 < args.count else {
            return
        }
        let outDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let langArg: String? = {
            if let lIdx = args.firstIndex(of: "--snapshot-lang"), lIdx + 1 < args.count {
                return args[lIdx + 1].lowercased()
            }
            return nil
        }()

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        switch langArg {
        case "en":
            CoreL10n.overrideLanguage = .en
            renderAll(to: outDir, language: .en)
        case "zh-hans", "zh":
            CoreL10n.overrideLanguage = .zhHans
            renderAll(to: outDir, language: .zhHans)
        case "system":
            CoreL10n.overrideLanguage = nil
            renderAll(to: outDir, language: CoreL10n.currentLanguage)
        default:
            CoreL10n.overrideLanguage = .zhHans
            renderAll(to: outDir, language: .zhHans)

            let enDir = outDir.appendingPathComponent("en", isDirectory: true)
            try? FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
            CoreL10n.overrideLanguage = .en
            renderAll(to: enDir, language: .en)
        }
        CoreL10n.overrideLanguage = nil
        exit(0)
    }

    private static func renderAll(to dir: URL, language: ResolvedLanguage) {
        let isZH = (language == .zhHans)

        let inboxLight = AppCoordinator(previewMode: true)
        render(
            view: MenuBarContentView(coordinator: inboxLight),
            scheme: .light,
            height: 416,
            language: language,
            to: dir.appendingPathComponent("inbox-light.png")
        )

        let inboxDark = AppCoordinator(previewMode: true)
        render(
            view: MenuBarContentView(coordinator: inboxDark),
            scheme: .dark,
            height: 416,
            language: language,
            to: dir.appendingPathComponent("inbox-dark.png")
        )

        let ghDetailLight = AppCoordinator(previewMode: true)
        render(
            view: MenuBarContentView(coordinator: ghDetailLight, initialDetailItemID: "demo-gh-482"),
            scheme: .light,
            height: CDTheme.detailHeight,
            language: language,
            to: dir.appendingPathComponent("detail-github-light.png")
        )

        let feishuDetailDark = AppCoordinator(previewMode: true)
        feishuDetailDark.settings.defaultEngine = .lody
        feishuDetailDark.settings.lodyConfig.defaultAgentConfig = "lody-antigravity"
        feishuDetailDark.setPreferredLodyModel("gemini-4-neon", forAgentConfig: "lody-antigravity")
        render(
            view: MenuBarContentView(coordinator: feishuDetailDark, initialDetailItemID: "demo-feishu-oncall"),
            scheme: .dark,
            height: CDTheme.detailHeight,
            language: language,
            to: dir.appendingPathComponent("detail-lody-dark.png")
        )

        // 复审模式确认画布预览（默认 agent 为 Claude Code，续聊第 1 轮 Antigravity · Gemini 4 Neon 会话）
        let reReviewCoord = AppCoordinator(previewMode: true)
        reReviewCoord.settings.defaultEngine = .lody
        reReviewCoord.settings.lodyConfig.defaultAgentConfig = "lody-claude"
        reReviewCoord.setPreferredLodyModel("opus", forAgentConfig: "lody-claude")
        reReviewCoord.setPreferredLodyModel("gemini-4-neon", forAgentConfig: "lody-antigravity")
        if let idx = reReviewCoord.items.firstIndex(where: { $0.id == "demo-gh-482" }) {
            reReviewCoord.items[idx].previousReview = PreviousReviewContext(
                previousItemID: "demo-gh-482-r1",
                reviewedHeadSHA: "99aabb1",
                reviewedAt: Date().addingTimeInterval(-3600),
                engine: .lody,
                model: "gemini-4-neon",
                sessionID: "11111111-2222-4333-8444-555555555555",
                summarySnippet: isZH ? "发现 1 处并发刷新竞态" : "Found 1 concurrent refresh race condition",
                reviewRound: 1,
                lodyAgentConfig: "lody-antigravity"
            )
            reReviewCoord.items[idx].reviewRound = 2
        }
        render(
            view: MenuBarContentView(coordinator: reReviewCoord, initialDetailItemID: "demo-gh-482"),
            scheme: .dark,
            height: CDTheme.detailHeight,
            language: language,
            to: dir.appendingPathComponent("detail-rereview-lody-dark.png")
        )

        let settingsCoord = AppCoordinator(previewMode: true)
        settingsCoord.settings.defaultEngine = .lody
        settingsCoord.settings.lodyConfig.defaultAgentConfig = "lody-antigravity"
        settingsCoord.setPreferredLodyModel("gemini-4-neon", forAgentConfig: "lody-antigravity")
        renderWindow(
            view: SettingsView(coordinator: settingsCoord, initialTab: .engines),
            scheme: .light,
            width: 684,
            height: 600,
            language: language,
            to: dir.appendingPathComponent("settings-lody-engines-light.png")
        )

        // 本地 Aries 审查确认卡片与设置预览（全脱敏示例，含模型动态 Effort 档位）
        let ariesDetailCoord = AppCoordinator(previewMode: true)
        ariesDetailCoord.settings.defaultEngine = .aries
        ariesDetailCoord.settings.ariesProvider = "codex"
        ariesDetailCoord.settings.ariesModel = "gpt-5.4"
        ariesDetailCoord.settings.ariesEffort = "ultra"
        if !isZH {
            ariesDetailCoord.settings.presets = [
                TaskPreset(
                    id: "code-review-general",
                    name: "Review this PR",
                    category: .codeReview
                )
            ]
        }
        render(
            view: MenuBarContentView(coordinator: ariesDetailCoord, initialDetailItemID: "demo-gh-482"),
            scheme: .light,
            height: CDTheme.detailHeight,
            language: language,
            to: dir.appendingPathComponent("detail-aries-light.png")
        )

        // Keep the original Aries card and let defaultPlan select continuation for an updated PR.
        if let idx = ariesDetailCoord.items.firstIndex(where: { $0.id == "demo-gh-482" }) {
            ariesDetailCoord.items[idx].previousReview = PreviousReviewContext(
                previousItemID: "demo-gh-482-r1",
                reviewedHeadSHA: String(repeating: "9a8b7c6d", count: 5),
                reviewedAt: Date().addingTimeInterval(-3600),
                engine: .aries,
                model: "gpt-5.4",
                sessionID: "11111111-2222-4333-8444-555555555555"
            )
            ariesDetailCoord.items[idx].reviewRound = 2
            render(
                view: MenuBarContentView(
                    coordinator: ariesDetailCoord,
                    initialDetailItemID: "demo-gh-482",
                    initialShowPromptPreview: true
                ),
                scheme: .light,
                height: CDTheme.detailHeight + 104,
                language: language,
                to: dir.appendingPathComponent("detail-aries-resume-light.png")
            )
        }

        let ariesSettingsCoord = AppCoordinator(previewMode: true)
        ariesSettingsCoord.settings.defaultEngine = .aries
        ariesSettingsCoord.settings.ariesProvider = "codex"
        ariesSettingsCoord.settings.ariesModel = "gpt-5.4"
        ariesSettingsCoord.settings.ariesEffort = "high"
        renderWindow(
            view: SettingsView(coordinator: ariesSettingsCoord, initialTab: .engines),
            scheme: .light,
            width: 684,
            height: 620,
            language: language,
            to: dir.appendingPathComponent("settings-aries-light.png")
        )

        renderWindow(
            view: SettingsView(coordinator: settingsCoord, initialTab: .workspaces),
            scheme: .light,
            width: 684,
            height: 560,
            language: language,
            to: dir.appendingPathComponent("settings-workspaces-light.png")
        )

        let promptsCoord = AppCoordinator(previewMode: true)
        if !isZH {
            promptsCoord.settings.presets = [
                TaskPreset(
                    id: "code-review-general",
                    name: "Review this PR",
                    category: .codeReview
                )
            ]
        }
        renderWindow(
            view: SettingsView(coordinator: promptsCoord, initialTab: .teamAndGeneral),
            scheme: .light,
            width: 684,
            height: 580,
            language: language,
            to: dir.appendingPathComponent("settings-prompts-light.png")
        )

        // PR #21：设置页自动开始审查 + 👀 标记开关、收件箱自动开始卡片与底栏暂停条、详情页自动开始横条
        let autoStartSettingsCoord = AppCoordinator(previewMode: true)
        autoStartSettingsCoord.settings.defaultEngine = .lody
        autoStartSettingsCoord.settings.lodyConfig.defaultAgentConfig = "lody-claude"
        autoStartSettingsCoord.setPreferredLodyModel("opus", forAgentConfig: "lody-claude")
        autoStartSettingsCoord.settings.autoStart = AutoStartSettings(
            isEnabled: true,
            triggerKinds: [.reviewRequested, .mention],
            repositoryAllowlist: ["acme/web-*", "acme/backend"],
            continueReReviews: true,
            notifyOnStart: true,
            isPaused: false
        )
        autoStartSettingsCoord.settings.markReviewStartWithReaction = true
        renderWindow(
            view: SettingsView(coordinator: autoStartSettingsCoord, initialTab: .triggerRules),
            scheme: .light,
            width: 684,
            height: 580,
            language: language,
            to: dir.appendingPathComponent("settings-rules-autostart-light.png")
        )

        let autoStartInboxCoord = AppCoordinator(previewMode: true)
        autoStartInboxCoord.settings.defaultEngine = .lody
        autoStartInboxCoord.settings.lodyConfig.defaultAgentConfig = "lody-claude"
        autoStartInboxCoord.setPreferredLodyModel("opus", forAgentConfig: "lody-claude")
        if !isZH {
            autoStartInboxCoord.settings.presets = [
                TaskPreset(id: "code-review-general", name: "Review this PR", category: .codeReview)
            ]
        }
        autoStartInboxCoord.settings.autoStart.isEnabled = true
        autoStartInboxCoord.settings.autoStart.isPaused = false
        let fixedSessionTime = Date(timeIntervalSince1970: 1_800_022_800)
        autoStartInboxCoord.items = [
            CollaborationItem(
                id: "sc-auto-running",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/backend",
                externalRef: "#512",
                title: "feat(auth): rotate signing keys with grace window",
                url: URL(string: "https://github.com/acme/backend/pull/512")!,
                author: "alice",
                triggeredBy: "alice",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/backend", number: 512, baseRef: "main", headRef: "feat/key-rotation", headSHA: "a1b2c3d", additions: 124, deletions: 18, changedFiles: 5)),
                status: .draftReady,
                sessionID: "11111111-2222-4333-8444-555555555555",
                sessionHandle: AgentSessionHandle(
                    engine: .lody,
                    sessionID: "11111111-2222-4333-8444-555555555555",
                    workspacePath: "/Users/dev/code/backend",
                    launchMode: .nativeBackgroundSession,
                    createdAt: fixedSessionTime
                ),
                executionOutput: .structuredReply(StructuredReplyResult(
                    summary: isZH ? "Opus 5.5 正在后台审查中 · 已用上下文 86.2K" : "Opus 5.5 reviewing in background · Context 86.2K",
                    replyMarkdown: ""
                )),
                remoteSessionStatus: .running,
                wasAutoStarted: true
            ),
            CollaborationItem(
                id: "sc-auto-failed",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/web-console",
                externalRef: "#209",
                title: "fix(table): guard null comparator on empty columns",
                url: URL(string: "https://github.com/acme/web-console/pull/209")!,
                author: "bob",
                triggeredBy: "bob",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/web-console", number: 209, baseRef: "main", headRef: "fix/sort", headSHA: "f00ba12", additions: 34, deletions: 9, changedFiles: 2)),
                status: .failed,
                errorMessage: isZH ? "Lody CLI 登录态已过期，请先运行 `npx lody login`" : "Lody CLI login expired. Please run `npx lody login`.",
                wasAutoStarted: true
            )
        ]
        render(
            view: MenuBarContentView(coordinator: autoStartInboxCoord),
            scheme: .light,
            height: 416,
            language: language,
            to: dir.appendingPathComponent("showcase-autostart-inbox-light.png")
        )

        render(
            view: MenuBarContentView(
                coordinator: autoStartInboxCoord,
                initialDetailItemID: "sc-auto-running"
            ),
            scheme: .dark,
            height: CDTheme.detailHeight,
            language: language,
            to: dir.appendingPathComponent("showcase-autostart-detail-dark.png")
        )

        let detailPreviewCoord = AppCoordinator(previewMode: true)
        detailPreviewCoord.settings.defaultEngine = .lody
        detailPreviewCoord.settings.lodyConfig.defaultAgentConfig = "lody-claude"
        detailPreviewCoord.setPreferredLodyModel("opus", forAgentConfig: "lody-claude")
        if !isZH {
            detailPreviewCoord.settings.presets = [
                TaskPreset(
                    id: "code-review-general",
                    name: "Review this PR",
                    category: .codeReview
                )
            ]
        }
        render(
            view: MenuBarContentView(
                coordinator: detailPreviewCoord,
                initialDetailItemID: "demo-gh-482",
                initialShowPromptPreview: true
            ),
            scheme: .dark,
            height: CDTheme.detailHeight + 104,
            language: language,
            to: dir.appendingPathComponent("detail-prompt-preview-dark.png")
        )

        let statsPopoverDark = AppCoordinator(previewMode: true)
        render(
            view: MenuBarContentView(coordinator: statsPopoverDark, initialShowStats: true),
            scheme: .dark,
            height: 524,
            language: language,
            to: dir.appendingPathComponent("stats-popover-dark.png")
        )

        renderWindow(
            view: SettingsView(coordinator: settingsCoord, initialTab: .stats),
            scheme: .light,
            width: 704,
            height: 600,
            language: language,
            to: dir.appendingPathComponent("settings-stats-light.png")
        )

        // ITER-015：精简空态收件箱 & 已完成归档页预览
        let emptyInboxCoord = AppCoordinator(previewMode: true)
        emptyInboxCoord.items.removeAll()
        render(
            view: MenuBarContentView(coordinator: emptyInboxCoord),
            scheme: .light,
            height: 360,
            language: language,
            to: dir.appendingPathComponent("inbox-empty-light.png")
        )

        let completedCoord = AppCoordinator(previewMode: true)
        if let firstID = completedCoord.items.first?.id {
            completedCoord.markItemCompleted(id: firstID)
        }
        if let lastID = completedCoord.items.last?.id {
            completedCoord.markItemCompleted(id: lastID)
        }
        completedCoord.selectedTab = .completed
        render(
            view: MenuBarContentView(coordinator: completedCoord),
            scheme: .light,
            height: 360,
            language: language,
            to: dir.appendingPathComponent("completed-light.png")
        )

        // PR #31：「我的 PR」标签页、详情页与设置分组预览
        let myPRListCoord = AppCoordinator(previewMode: true)
        myPRListCoord.selectedTab = .myPRs
        render(
            view: MenuBarContentView(coordinator: myPRListCoord),
            scheme: .light,
            height: 484,
            language: language,
            to: dir.appendingPathComponent("my-prs-list-light.png")
        )

        let myPRDetailCoord = AppCoordinator(previewMode: true)
        myPRDetailCoord.selectedTab = .myPRs
        render(
            view: MenuBarContentView(coordinator: myPRDetailCoord, initialMyPRDetailID: "acme/web#512"),
            scheme: .dark,
            height: 472,
            language: language,
            to: dir.appendingPathComponent("my-prs-detail-dark.png")
        )

        let myPRSettingsCoord = AppCoordinator(previewMode: true)
        myPRSettingsCoord.settings.myPRs.limitToRepositories = true
        myPRSettingsCoord.settings.myPRs.repositories = ["acme/web", "acme/api"]
        renderWindow(
            view: MyPRSettingsFormPreview(coordinator: myPRSettingsCoord),
            scheme: .light,
            width: 560,
            height: 430,
            language: language,
            to: dir.appendingPathComponent("settings-my-prs-light.png")
        )

        renderMenuBarIconsSheet(to: dir.appendingPathComponent("menubar-icons-peekcat.png"), language: language)
        renderInboxShowcase(to: dir, language: language)
    }

    /// 生成覆盖收件箱全部类型与状态的 8 张完整视觉测试截图
    private static func renderInboxShowcase(to dir: URL, language: ResolvedLanguage) {
        let isZH = (language == .zhHans)
        let previewEnv = EnvironmentSnapshot(
            resolvedPATH: "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            git: CLIProbeStatus(name: "git", isInstalled: true, executablePath: "/usr/bin/git", version: "2.48"),
            gh: CLIProbeStatus(name: "gh", isInstalled: true, executablePath: "/opt/homebrew/bin/gh", version: "2.65"),
            engines: [
                .lody: CLIProbeStatus(name: "lody", isInstalled: true, executablePath: "/opt/homebrew/bin/lody", version: "0.9")
            ],
            githubAuth: GitHubAuthSnapshot(
                isAuthenticated: true,
                username: "alex-dev",
                displayName: "Alex",
                avatarURL: nil,
                tokenSource: .ghCLI,
                scopes: ["repo", "notifications"],
                hasNotificationsScope: true
            ),
            discoveredModels: [:]
        )

        func makeBaseCoord() -> AppCoordinator {
            let c = AppCoordinator(previewMode: true)
            c.environment = previewEnv
            // README 演示以 Lody（选择 Claude Code / Antigravity / Codex Agent）为主
            c.settings.defaultEngine = .lody
            c.settings.lodyConfig.defaultAgentConfig = "lody-claude"
            c.setPreferredLodyModel("opus", forAgentConfig: "lody-claude")
            c.setPreferredLodyModel("gemini-4-neon", forAgentConfig: "lody-antigravity")
            if !isZH {
                c.settings.presets = [
                    TaskPreset(
                        id: "code-review-general",
                        name: "Review this PR",
                        category: .codeReview
                    )
                ]
            }
            return c
        }

        // 1. 空态收件箱（亮色）
        let s1 = makeBaseCoord()
        s1.items.removeAll()
        render(
            view: MenuBarContentView(coordinator: s1),
            scheme: .light,
            height: 350,
            language: language,
            to: dir.appendingPathComponent("showcase-01-empty-light.png")
        )

        // 2. 待确认多平台列表（含 @mention、review_requested、第 2 轮复审徽章、飞书群聊话题）
        let s2 = makeBaseCoord()
        s2.items.removeAll { $0.status != .pendingConfirmation }
        if let idx = s2.items.firstIndex(where: { $0.id == "demo-gh-482" }) {
            s2.items[idx].previousReview = PreviousReviewContext(
                previousItemID: "demo-gh-482-r1",
                reviewedHeadSHA: "99aabb1",
                reviewedAt: Date().addingTimeInterval(-3600),
                engine: .lody,
                sessionID: "ses_r1",
                summarySnippet: isZH ? "发现 1 处并发竞态" : "Found 1 concurrency race condition",
                reviewRound: 1
            )
            s2.items[idx].reviewRound = 2
        }
        render(
            view: MenuBarContentView(coordinator: s2),
            scheme: .light,
            height: 390,
            language: language,
            to: dir.appendingPathComponent("showcase-02-pending-multiplatform-light.png")
        )

        // 3. 正在派发 + Lody 后台「审查中」+ 执行失败（暗色）
        let s3 = makeBaseCoord()
        s3.items = [
            CollaborationItem(
                id: "sc-running-local",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/web",
                externalRef: "#4812",
                title: "perf(query): batch formula dependency lookups",
                url: URL(string: "https://github.com/acme/web/pull/4812")!,
                author: "alice",
                triggeredBy: "alice",
                triggerKind: .mention,
                payload: .codeChange(CodeChangePayload(repository: "acme/web", number: 4812, baseRef: "develop", headRef: "perf/formula", headSHA: "aa11", additions: 210, deletions: 45, changedFiles: 7)),
                status: .running,
                progressMessage: isZH
                    ? "正在派发 Lody 后台会话（Claude Code · Opus 5.5）..."
                    : "Dispatching Lody background session (Claude Code · Opus 5.5)..."
            ),
            CollaborationItem(
                id: "sc-failed",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/infra",
                externalRef: "#1024",
                title: "chore(helm): tighten gateway rate-limit burst",
                url: URL(string: "https://github.com/acme/infra/pull/1024")!,
                author: "ops-bot",
                triggeredBy: "bob",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/infra", number: 1024, baseRef: "main", headRef: "chore/helm", headSHA: "bb22", additions: 18, deletions: 4, changedFiles: 2)),
                status: .failed,
                errorMessage: isZH
                    ? "本地项目缺少目标分支引用，请确认 git fetch 可用或先切换为「直用主目录」重试。"
                    : "Target branch ref not found in the local project. Check git fetch or switch to \"Main Dir\" and retry."
            ),
            CollaborationItem(
                id: "sc-lody-running",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/web",
                externalRef: "#4800",
                title: "fix(trust-safety): page chat moderation by cursor and drop the config hint",
                url: URL(string: "https://github.com/acme/web/pull/4800")!,
                author: "carol",
                triggeredBy: "carol",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/web", number: 4800, baseRef: "develop", headRef: "fix/chat-moderation-followups", headSHA: "0762c65", additions: 534, deletions: 204, changedFiles: 28)),
                status: .draftReady,
                sessionID: "sess-demo-1",
                sessionHandle: AgentSessionHandle(engine: .lody, sessionID: "sess-demo-1", workspacePath: "/Users/dev/code/web", launchMode: .nativeBackgroundSession),
                executionOutput: .structuredReply(StructuredReplyResult(
                    summary: isZH
                        ? "Gemini 4 Neon 正在后台审查中 · 已用上下文 156.0K"
                        : "Gemini 4 Neon reviewing in background · Context 156.0K",
                    replyMarkdown: ""
                )),
                remoteSessionStatus: .running
            )
        ]
        render(
            view: MenuBarContentView(coordinator: s3),
            scheme: .dark,
            height: 486,
            language: language,
            to: dir.appendingPathComponent("showcase-03-running-lody-failed-dark.png")
        )

        // 4. Lody 后台会话全状态：审查中 + 审查完成 + 已提 Request Changes「待修复」（亮色）
        let s4 = makeBaseCoord()
        s4.items = [
            CollaborationItem(
                id: "sc-lody-active",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/sync-engine",
                externalRef: "#305",
                title: "perf(queue): batch webhook flush with backpressure cap",
                url: URL(string: "https://github.com/acme/sync-engine/pull/305")!,
                author: "charlie",
                triggeredBy: "charlie",
                triggerKind: .mention,
                payload: .codeChange(CodeChangePayload(repository: "acme/sync-engine", number: 305, baseRef: "main", headRef: "perf/batch", headSHA: "c0ffee1", additions: 148, deletions: 39, changedFiles: 5)),
                status: .draftReady,
                sessionID: "sess-demo-0",
                sessionHandle: AgentSessionHandle(engine: .lody, sessionID: "sess-demo-0", workspacePath: "/Users/dev/code/sync-engine", launchMode: .nativeBackgroundSession),
                executionOutput: .structuredReply(StructuredReplyResult(
                    summary: isZH
                        ? "Opus 5.5 正在后台审查中 · 已用上下文 112.4K"
                        : "Opus 5.5 reviewing in background · Context 112.4K",
                    replyMarkdown: ""
                )),
                remoteSessionStatus: .running
            ),
            CollaborationItem(
                id: "sc-lody-done",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/cli",
                externalRef: "#1",
                title: "fix(cli): compare an unrecorded base against the remote default branch",
                url: URL(string: "https://github.com/acme/cli/pull/1")!,
                author: "alex-dev",
                triggeredBy: "alex-dev",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/cli", number: 1, baseRef: "main", headRef: "fix/base", headSHA: "1234", additions: 88, deletions: 12, changedFiles: 4)),
                status: .draftReady,
                sessionID: "sess-demo-2",
                sessionHandle: AgentSessionHandle(engine: .lody, sessionID: "sess-demo-2", workspacePath: "/Users/dev/code/cli", launchMode: .nativeBackgroundSession),
                executionOutput: .structuredReply(StructuredReplyResult(
                    summary: isZH
                        ? "Gemini 4 Neon 已完成审查 · 耗时 4m 35s · 上下文 84.9K"
                        : "Gemini 4 Neon finished review · Duration 4m 35s · Context 84.9K",
                    replyMarkdown: ""
                )),
                remoteSessionStatus: .completed
            ),
            CollaborationItem(
                id: "sc-lody-changes-req",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/web",
                externalRef: "#4800",
                title: "fix(trust-safety): page chat moderation by cursor and drop the config hint",
                url: URL(string: "https://github.com/acme/web/pull/4800")!,
                author: "carol",
                triggeredBy: "carol",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/web", number: 4800, baseRef: "develop", headRef: "fix/chat-moderation-followups", headSHA: "0762c65", additions: 534, deletions: 204, changedFiles: 28)),
                status: .draftReady,
                sessionID: "sess-demo-1",
                sessionHandle: AgentSessionHandle(engine: .lody, sessionID: "sess-demo-1", workspacePath: "/Users/dev/code/web", launchMode: .nativeBackgroundSession),
                executionOutput: .structuredReply(StructuredReplyResult(
                    summary: isZH
                        ? "Gemini 4 Neon 已完成审查 · 耗时 3m 12s · 上下文 188.6K"
                        : "Gemini 4 Neon finished review · Duration 3m 12s · Context 188.6K",
                    replyMarkdown: ""
                )),
                remoteSessionStatus: .completed,
                gitHubReviewVerdict: "CHANGES_REQUESTED"
            )
        ]
        render(
            view: MenuBarContentView(coordinator: s4),
            scheme: .light,
            height: 540,
            language: language,
            to: dir.appendingPathComponent("showcase-04-drafts-and-waitfix-light.png")
        )

        // 5. 展开「+ 导入 PR 链接」与暂停状态（暗色）
        let s5 = makeBaseCoord()
        s5.items.removeAll { $0.status != .pendingConfirmation }
        s5.isPaused = true
        render(
            view: MenuBarContentView(coordinator: s5, initialShowImportBar: true),
            scheme: .dark,
            height: 416,
            language: language,
            to: dir.appendingPathComponent("showcase-05-import-bar-paused-dark.png")
        )

        // 6. 「已完成」归档页全类型（已 Approve / 已合并 / 已关闭 / 手动完成 / 已忽略）
        let s6 = makeBaseCoord()
        s6.items = [
            CollaborationItem(
                id: "sc-done-superseded",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/backend",
                externalRef: "#482",
                title: "feat: cursor pagination with keyset index",
                url: URL(string: "https://github.com/acme/backend/pull/482")!,
                author: "carol",
                triggeredBy: "carol",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/backend", number: 482, baseRef: "develop", headRef: "feat/pagination", headSHA: "a0", additions: 88, deletions: 14, changedFiles: 4)),
                status: .completed,
                reviewRound: 1,
                completionReason: .superseded
            ),
            CollaborationItem(
                id: "sc-done-approved",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/web",
                externalRef: "#4790",
                title: "perf(record): optimize text date formatting and wide-row copies",
                url: URL(string: "https://github.com/acme/web/pull/4790")!,
                author: "alice",
                triggeredBy: "alice",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/web", number: 4790, baseRef: "develop", headRef: "perf/date", headSHA: "a1", additions: 40, deletions: 12, changedFiles: 3)),
                status: .completed,
                completionReason: .prApproved
            ),
            CollaborationItem(
                id: "sc-done-merged",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/web",
                externalRef: "#4778",
                title: "fix(oauth): make revoke endpoint idempotent under retry",
                url: URL(string: "https://github.com/acme/web/pull/4778")!,
                author: "bob",
                triggeredBy: "bob",
                triggerKind: .reviewRequested,
                payload: .codeChange(CodeChangePayload(repository: "acme/web", number: 4778, baseRef: "develop", headRef: "fix/oauth", headSHA: "a2", additions: 22, deletions: 6, changedFiles: 2)),
                status: .completed,
                completionReason: .prMerged
            ),
            CollaborationItem(
                id: "sc-done-closed",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/infra",
                externalRef: "#988",
                title: "chore(ci): experimental cache shard split",
                url: URL(string: "https://github.com/acme/infra/pull/988")!,
                author: "charlie",
                triggeredBy: "charlie",
                triggerKind: .mention,
                payload: .codeChange(CodeChangePayload(repository: "acme/infra", number: 988, baseRef: "main", headRef: "chore/ci", headSHA: "a3", additions: 15, deletions: 15, changedFiles: 1)),
                status: .completed,
                completionReason: .prClosed
            ),
            CollaborationItem(
                id: "sc-done-manual",
                platform: .feishu,
                itemKind: .conversation,
                scope: isZH ? "#支付值班群" : "#payments-oncall",
                externalRef: isZH ? "话题" : "Thread",
                title: isZH ? "线上回调偶发 504，疑似重试队列堆积" : "Intermittent 504 on production callbacks, suspected retry queue backlog",
                url: URL(string: "https://open.feishu.cn/")!,
                author: "diana",
                triggeredBy: "diana",
                triggerKind: .mention,
                payload: .conversation(ConversationPayload(channelName: isZH ? "#支付值班群" : "#payments-oncall", threadID: "om_1", recentSnippets: [], linkedRepository: "acme/backend")),
                status: .completed,
                completionReason: .manual
            ),
            CollaborationItem(
                id: "sc-done-dismissed",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/docs",
                externalRef: "#88",
                title: "docs: fix typo in changelog",
                url: URL(string: "https://github.com/acme/docs/pull/88")!,
                author: "evan",
                triggeredBy: "evan",
                triggerKind: .mention,
                payload: .codeChange(CodeChangePayload(repository: "acme/docs", number: 88, baseRef: "main", headRef: "docs/typo", headSHA: "a4", additions: 1, deletions: 1, changedFiles: 1)),
                status: .dismissed
            )
        ]
        s6.selectedTab = .completed
        render(
            view: MenuBarContentView(coordinator: s6),
            scheme: .light,
            height: 390,
            language: language,
            to: dir.appendingPathComponent("showcase-06-completed-all-reasons-light.png")
        )

        // 7. 点进 PR 的确认卡片（Lody：Lody Agent / 模型 / 强度 / 模板 / 目录）
        let s7 = makeBaseCoord()
        render(
            view: MenuBarContentView(coordinator: s7, initialDetailItemID: "demo-gh-482"),
            scheme: .dark,
            height: CDTheme.detailHeight,
            language: language,
            to: dir.appendingPathComponent("showcase-07-detail-confirm-dark.png")
        )

        // 8. 点进「第 2 轮复审」确认卡片（默认 agent 为 Claude Code，上一轮用 Antigravity · Gemini 4 Neon 审查，本轮续聊沿用原 agent 与模型）
        let s8 = makeBaseCoord()
        if let idx = s8.items.firstIndex(where: { $0.id == "demo-gh-482" }) {
            s8.items[idx].previousReview = PreviousReviewContext(
                previousItemID: "demo-gh-482-r1",
                reviewedHeadSHA: "99aabb1",
                reviewedAt: Date().addingTimeInterval(-3600),
                engine: .lody,
                model: "gemini-4-neon",
                sessionID: "11111111-2222-4333-8444-555555555555",
                summarySnippet: isZH ? "发现 1 处并发刷新竞态" : "Found 1 concurrent refresh race condition",
                reviewRound: 1,
                lodyAgentConfig: "lody-antigravity"
            )
            s8.items[idx].reviewRound = 2
        }
        render(
            view: MenuBarContentView(coordinator: s8, initialDetailItemID: "demo-gh-482"),
            scheme: .dark,
            height: CDTheme.detailHeight,
            language: language,
            to: dir.appendingPathComponent("showcase-08-detail-rereview-dark.png")
        )
    }

    private static func renderMenuBarIconsSheet(to url: URL, language: ResolvedLanguage) {
        let isZH = (language == .zhHans)
        let states: [(label: String, isPaused: Bool, running: Int, pending: Int, draft: Int, myPRUnread: Int, err: Bool, blink: Bool, iconState: PeekCatMenuBarState)] = [
            (isZH ? "空闲" : "Idle", false, 0, 0, 0, 0, false, false, .idle),
            (isZH ? "待确认 3" : "Pending 3", false, 0, 3, 0, 0, false, false, .pending),
            (isZH ? "执行中 1" : "Running 1", false, 1, 0, 0, 0, false, false, .running(blinking: false)),
            (isZH ? "执行眨眼" : "Blinking", false, 1, 0, 0, 0, false, true, .running(blinking: true)),
            (isZH ? "审查完成" : "Reviewed", false, 0, 0, 1, 0, false, false, .draftReady),
            (isZH ? "我的 PR 未读" : "My PRs", false, 0, 0, 0, 1, false, false, .idle),
            (isZH ? "已暂停" : "Paused", true, 0, 0, 0, 0, false, false, .paused),
            (isZH ? "异常" : "Error", false, 0, 0, 0, 0, true, false, .error)
        ]

        let sheet = VStack(alignment: .leading, spacing: 18) {
            Text(isZH ? "CollabDock · 猫坞 PeekCat 歪头招手猫 菜单栏实渲染验真" : "CollabDock · PeekCat Menu Bar Icon States")
                .font(.system(size: 14, weight: .semibold))

            // 1. 浅色 macOS 菜单栏 1:1 实测
            VStack(alignment: .leading, spacing: 6) {
                Text(isZH ? "浅色菜单栏（18×18pt 真实尺寸）" : "Light Menu Bar (18×18pt actual size)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 18) {
                    ForEach(states, id: \.label) { s in
                        VStack(spacing: 5) {
                            MenuBarStatusLabel(
                                isPaused: s.isPaused,
                                runningCount: s.running,
                                pendingCount: s.pending,
                                draftReadyCount: s.draft,
                                hasSyncError: s.err,
                                isBlinking: s.blink,
                                myPRUnreadCount: s.myPRUnread
                            )
                            .foregroundStyle(Color(white: 0.1))
                            Text(s.label)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // 2. 深色 macOS 菜单栏 1:1 实测
            VStack(alignment: .leading, spacing: 6) {
                Text(isZH ? "深色菜单栏（18×18pt 真实尺寸）" : "Dark Menu Bar (18×18pt actual size)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 18) {
                    ForEach(states, id: \.label) { s in
                        VStack(spacing: 5) {
                            MenuBarStatusLabel(
                                isPaused: s.isPaused,
                                runningCount: s.running,
                                pendingCount: s.pending,
                                draftReadyCount: s.draft,
                                hasSyncError: s.err,
                                isBlinking: s.blink,
                                myPRUnreadCount: s.myPRUnread
                            )
                            .foregroundStyle(Color(white: 0.95))
                            Text(s.label)
                                .font(.system(size: 10))
                                .foregroundStyle(Color(white: 0.68))
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(red: 0.11, green: 0.12, blue: 0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // 3. 3x 放大细节验真（54×54pt）
            VStack(alignment: .leading, spacing: 6) {
                Text(isZH ? "3× 放大细节验真（检查歪头角度、招手爪、镂空眼睛与角标）" : "3× Zoomed Detail (54×54pt)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    ForEach(states, id: \.label) { s in
                        VStack(spacing: 6) {
                            Image(nsImage: PeekCatMenuBarRenderer.renderImage(
                                state: s.iconState,
                                hasUnreadDot: s.myPRUnread > 0,
                                pointSize: 54,
                                pixelScale: 2,
                                asTemplate: false,
                                tintColor: NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.15, alpha: 1)
                            ))
                            Text(s.label)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 68)
                        .padding(.vertical, 8)
                        .background(Color(white: 0.96), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
        .padding(20)

        renderWindow(view: sheet, scheme: .light, width: 710, height: 350, language: language, to: url)
    }

    private static func renderWindow<V: View>(
        view: V,
        scheme: ColorScheme,
        width: CGFloat,
        height: CGFloat,
        language: ResolvedLanguage,
        to url: URL
    ) {
        let size = NSSize(width: width, height: height)
        let wrapped = view
            .frame(width: width, height: height)
            .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
            .environment(\.colorScheme, scheme)
            .environment(\.locale, Locale(identifier: language.lprojCode))
        let hosting = NSHostingView(rootView: wrapped)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.appearance = hosting.appearance
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return }
        try? pngData.write(to: url)
    }

    private static func render<V: View>(
        view: V,
        scheme: ColorScheme,
        height: CGFloat,
        language: ResolvedLanguage,
        to url: URL
    ) {
        let backdrop = scheme == .dark
            ? Color(red: 0.11, green: 0.11, blue: 0.125)
            : Color(red: 0.945, green: 0.945, blue: 0.96)

        let wrapped = view
            .frame(width: CDTheme.popoverWidth, height: height)
            .background(backdrop)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 0.75)
            )
            .padding(16)
            .background(scheme == .dark ? Color(white: 0.06) : Color(white: 0.86))
            .environment(\.colorScheme, scheme)
            .environment(\.locale, Locale(identifier: language.lprojCode))

        let size = NSSize(width: CDTheme.popoverWidth + 32, height: height + 32)
        let hosting = NSHostingView(rootView: wrapped)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = hosting.appearance
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return }
        try? pngData.write(to: url)
    }
}
#endif

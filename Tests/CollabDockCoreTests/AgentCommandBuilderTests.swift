import Foundation
import Testing
@testable import CollabDockCore

@Suite("AgentCommandBuilder Multi-Platform Tests [REQ-007][REQ-008][ADR-005]")
struct AgentCommandBuilderTests {
    let builder = AgentCommandBuilder()
    let workspace = URL(fileURLWithPath: "/tmp/collabdock/worktree-482")

    @Test("Builds Lody session create command with workspace, agent-config, model, mode, effort, repo, npx -y fallback, and deep link [REQ-014][ADR-007]")
    func lodyCommandAndDeepLink() {
        let lodyCfg = LodyConfig(
            workspace: "my-team",
            defaultAgentConfig: "claude",
            preferNPXFallback: true,
            useLodyWorktree: true
        )
        let agyAgentOption = LodyAgentConfigOption(
            id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            name: "Antigravity",
            agentType: "antigravity",
            models: [ModelOption(id: "gemini-4-neon", displayName: "Gemini 4 Neon")],
            effortOptionKey: "thought_level",
            reasoningEffortValues: ["low", "medium", "high", "xhigh"],
            readOnlyModeID: "plan"
        )
        let plan = ExecutionPlan(
            engine: .lody,
            model: "gemini-4-neon",
            lodyAgentConfig: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            effort: .high,
            launchMode: .nativeBackgroundSession
        )

        let directSpec = builder.buildBackgroundDispatchCommand(
            plan: plan,
            prompt: "Review PR #482",
            workspaceURL: workspace,
            lodyConfig: lodyCfg,
            lodyAgentConfigOption: agyAgentOption,
            repositoryFullName: "acme/backend",
            lodyUseNPXFallback: false
        )
        #expect(directSpec.executable == "lody")
        #expect(directSpec.arguments.prefix(3) == ["session", "create", "--json"])
        #expect(directSpec.arguments.contains("--workspace"))
        #expect(directSpec.arguments.contains("my-team"))
        #expect(directSpec.arguments.contains("--agent-config"))
        #expect(directSpec.arguments.contains("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"))
        #expect(directSpec.arguments.contains("--model"))
        #expect(directSpec.arguments.contains("gemini-4-neon"))
        // 未明确选择模式 → 不传 --mode，由 Lody 按 agent 自己的默认模式运行（不再回退到只读 / plan，见 LodyModeSpecTests）
        #expect(!directSpec.arguments.contains("--mode"))
        #expect(directSpec.arguments.contains("--config-option"))
        #expect(directSpec.arguments.contains("thought_level=high"))
        #expect(directSpec.arguments.contains("--repo"))
        #expect(directSpec.arguments.contains("acme/backend"))

        let npxSpec = builder.buildBackgroundDispatchCommand(
            plan: plan,
            prompt: "Review PR #482",
            workspaceURL: workspace,
            lodyConfig: lodyCfg,
            lodyAgentConfigOption: agyAgentOption,
            lodyWorkspaceTarget: .localProject(idOrPath: "local-proj-1", useWorktree: true, branch: "feat/x"),
            sessionTitle: "[CollabDock] acme/backend #482",
            repositoryFullName: "acme/backend",
            lodyUseNPXFallback: true
        )
        #expect(npxSpec.executable == "npx")
        #expect(npxSpec.arguments.prefix(5) == ["-y", "lody@latest", "session", "create", "--json"])
        #expect(npxSpec.arguments.contains("--local-project"))
        #expect(npxSpec.arguments.contains("local-proj-1"))
        #expect(npxSpec.arguments.contains("--worktree"))
        #expect(npxSpec.arguments.contains("--branch"))
        #expect(npxSpec.arguments.contains("feat/x"))
        #expect(npxSpec.arguments.contains("--title"))
        #expect(!npxSpec.arguments.contains("--repo"))

        // 当用户主动切为「直用主目录（useWorktree = false）」时，不传 --worktree 与 --branch，避免切换当前分支
        let directDirSpec = builder.buildBackgroundDispatchCommand(
            plan: plan,
            prompt: "Review PR #482",
            workspaceURL: workspace,
            lodyConfig: lodyCfg,
            lodyAgentConfigOption: agyAgentOption,
            lodyWorkspaceTarget: .localProject(idOrPath: "local-proj-1", useWorktree: false, branch: "feat/x"),
            lodyUseNPXFallback: true
        )
        #expect(directDirSpec.arguments.contains("--local-project"))
        #expect(!directDirSpec.arguments.contains("--worktree"))
        #expect(!directDirSpec.arguments.contains("--branch"))

        let lodyBackend = LodyBackend(config: LodyConfig(workspace: "ws_01"))
        let lodyHandle = AgentSessionHandle(
            engine: .lody,
            sessionID: "ses_abc",
            workspacePath: "/tmp/wt",
            launchMode: .nativeBackgroundSession
        )
        let deepLink = lodyBackend.sessionDeepLink(for: lodyHandle)
        #expect(deepLink?.absoluteString == "lody://session/ses_abc?workspace=ws_01")
        #expect(
            lodyBackend.resumeShellCommand(for: lodyHandle)
            == "open 'lody://session/ses_abc?workspace=ws_01'"
        )
    }

    @Test("Builds the Lody session chat command for re-reviews; the chat message is just the follow-up template [TASK-015][ITER-013]")
    func followUpReReviewContinuationAndIncrementalPrompt() {
        let prevLody = PreviousReviewContext(
            previousItemID: "gh:acme/backend#482:r1",
            reviewedHeadSHA: "1111111aaaaaaa",
            reviewedAt: Date(),
            engine: .lody,
            sessionID: "ses_round1_abc",
            summarySnippet: "发现 1 处并发竞争",
            reviewRound: 1
        )
        let agyAgentOption = LodyAgentConfigOption(
            id: "cfg-agy",
            name: "Antigravity",
            agentType: "antigravity",
            effortOptionKey: "thought_level",
            reasoningEffortValues: ["low", "medium", "high", "xhigh"],
            readOnlyModeID: "plan"
        )
        let lodyPlan = ExecutionPlan(
            engine: .lody,
            model: "gemini-4-neon",
            lodyAgentConfig: "cfg-agy",
            effort: .high,
            launchMode: .nativeBackgroundSession,
            continuityMode: .continueSessionIncremental,
            previousReview: prevLody
        )

        let chatSpec = builder.buildBackgroundDispatchCommand(
            plan: lodyPlan,
            prompt: "Follow-up prompt",
            workspaceURL: workspace,
            lodyConfig: LodyConfig(workspace: "ws-1"),
            lodyAgentConfigOption: agyAgentOption,
            lodyUseNPXFallback: true
        )
        #expect(chatSpec.executable == "npx")
        #expect(chatSpec.arguments.prefix(5) == ["-y", "lody@latest", "session", "chat", "--json"])
        #expect(chatSpec.arguments.contains("ses_round1_abc"))
        #expect(chatSpec.arguments.contains("--model"))
        #expect(chatSpec.arguments.contains("gemini-4-neon"))
        // 未明确选择模式 → 续聊同样不传 --mode（不再回退到只读 / plan，见 LodyModeSpecTests）
        #expect(!chatSpec.arguments.contains("--mode"))
        #expect(!chatSpec.arguments.contains("--worktree"))

        // 续聊消息只是复审模板 + PR 链接：不带提交范围、提交记录、拉取 / 对比命令或 force-push 提示（见 UserPromptTemplateSpecTests）
        let prItem = CollaborationItem(
            id: "pr-re-1",
            platform: .github,
            itemKind: .pullRequest,
            scope: "acme/backend",
            externalRef: "#482",
            title: "feat: cache",
            url: URL(string: "https://github.com/acme/backend/pull/482")!,
            author: "alice",
            triggeredBy: "alice",
            triggerKind: .reviewRequested,
            payload: .codeChange(
                CodeChangePayload(repository: "acme/backend", number: 482, baseRef: "main", headRef: "feat/cache", headSHA: "2222222bbbbbbb", additions: 10, deletions: 2, changedFiles: 1)
            ),
            previousReview: prevLody,
            reviewRound: 2
        )
        let followUpPrompt = builder.buildPrompt(
            item: prItem,
            preset: TaskPreset.defaults[0],
            extraInstructions: "",
            previousReview: prevLody,
            continuityMode: .continueSessionIncremental,
            language: .zhHans
        )
        #expect(followUpPrompt == "PR 已经更新，请继续审查：https://github.com/acme/backend/pull/482")
    }

    @Test("Lody auto-falls back to npx -y lody even on cold start or legacy preferNPXFallback=false [REQ-014]")
    func lodyBinaryResolutionAndLegacySettingsFallback() {
        // 1. 冷启动尚未探测完成（probedPath == nil），无全局 lody 但有 npx -> 自动回退到 npx
        let coldStartNPX = AgentSessionRunner.resolveExecutionBinary(
            engine: .lody,
            probedPath: nil,
            resolvedPATH: "/opt/homebrew/bin:/usr/local/bin",
            fileExists: { $0 == "/opt/homebrew/bin/npx" }
        )
        #expect(coldStartNPX.executablePath == "/opt/homebrew/bin/npx")
        #expect(coldStartNPX.usesNPXFallback == true)

        // 2. 同时存在全局 lody 与 npx -> 优先全局 lody，无需走 npx
        let directGlobal = AgentSessionRunner.resolveExecutionBinary(
            engine: .lody,
            probedPath: nil,
            resolvedPATH: "/opt/homebrew/bin:/usr/local/bin",
            fileExists: { $0 == "/opt/homebrew/bin/lody" || $0 == "/opt/homebrew/bin/npx" }
        )
        #expect(directGlobal.executablePath == "/opt/homebrew/bin/lody")
        #expect(directGlobal.usesNPXFallback == false)

        // 3. 即使旧 settings.json 存有 preferNPXFallback = false，传入绝对路径 npx 仍正确组装 `npx -y lody`
        let legacyConfig = LodyConfig(preferNPXFallback: false)
        let plan = ExecutionPlan(engine: .lody, model: "gemini-4-neon", effort: .high, launchMode: .nativeBackgroundSession)
        let spec = builder.buildBackgroundDispatchCommand(
            plan: plan,
            prompt: "Review PR #4800",
            workspaceURL: workspace,
            lodyConfig: legacyConfig,
            lodyUseNPXFallback: coldStartNPX.usesNPXFallback,
            executableOverride: coldStartNPX.executablePath
        )
        #expect(spec.executable == "/opt/homebrew/bin/npx")
        #expect(spec.arguments.prefix(5) == ["-y", "lody@latest", "session", "create", "--json"])

        // 4. Lody --json 报错打在 stdout、stderr 为空时，正确提取真实错误并给出登录引导
        let authErr = AgentSessionRunner.extractFailureMessage(
            stderr: "",
            stdout: #"{"ok":false,"error":"CLI token is invalid or expired. Run `lody login` again."}"#,
            engine: .lody
        )
        #expect(authErr.contains("lody@latest login"))
        #expect(authErr.contains("CLI token is invalid or expired"))

        let branchErr = AgentSessionRunner.extractFailureMessage(
            stderr: "",
            stdout: #"{"ok":false,"error":"Local project branch not found: fix/foo"}"#,
            engine: .lody
        )
        #expect(branchErr.contains(CoreL10n.currentLanguage == .zhHans ? "缺少目标分支" : "Target branch ref not found"))

        // 5. Lody 侧边栏精简标题格式 + 远端会话实时状态解析（running / idle / error）
        let prItem = CollaborationItem(
            id: "pr-4800",
            platform: .github,
            itemKind: .pullRequest,
            scope: "acme/web",
            externalRef: "#4800",
            title: "fix(chat): moderation follow-ups",
            url: URL(string: "https://github.com/acme/web/pull/4800")!,
            author: "carol",
            triggeredBy: "carol",
            triggerKind: .reviewRequested,
            payload: .codeChange(
                CodeChangePayload(repository: "acme/web", number: 4800, baseRef: "develop", headRef: "fix/m", headSHA: "abc", additions: 10, deletions: 2, changedFiles: 1)
            )
        )
        #expect(
            AgentSessionRunner.formatLodySessionTitle(item: prItem, hasDedicatedProject: true)
            == "CR #4800 fix(chat): moderation follow-ups"
        )
        #expect(
            AgentSessionRunner.formatLodySessionTitle(item: prItem, hasDedicatedProject: false)
            == "CR web #4800 fix(chat): moderation follow-ups"
        )

        let runningJSON = #"{"ok":true,"session":{"id":"sess-demo-1","status":{"type":"running"},"contextWindowUsage":{"used":155979},"lastModel":{"modelId":"gemini-4-neon","name":"Gemini 4 Neon"}}}"#
        let runningSnap = EnvironmentDetector.parseLodySessionShowOutput(runningJSON)
        #expect(runningSnap?.isRunning == true)
        #expect(runningSnap?.isSettledIdle == false)
        #expect(runningSnap?.contextUsedTokens == 155_979)

        let errorJSON = #"{"ok":true,"session":{"id":"sess-demo-1","status":{"type":"error"},"contextWindowUsage":{"used":1000}}}"#
        let errorSnap = EnvironmentDetector.parseLodySessionShowOutput(errorJSON)
        #expect(errorSnap?.isError == true)
        #expect(errorSnap?.isRunning == false)
    }

    @Test("Passes the user-selected Lody mode and parses real Lody modes [ITER-016]")
    func selectableLodyMode() throws {
        // 1. 解析真实 Lody agent-config list 中的 modes
        let catalogJSON = """
        {
          "workspaceId": "ws-1",
          "items": [
            {
              "id": "cfg-agy",
              "name": "Antigravity",
              "agentType": "antigravity",
              "runConfig": {
                "modes": [
                  {"id": "default", "name": "Default"},
                  {"id": "accept-edits", "name": "Accept edits"},
                  {"id": "auto", "name": "Auto"},
                  {"id": "plan", "name": "Plan"}
                ]
              }
            }
          ]
        }
        """
        let catalog = EnvironmentDetector.parseLodyAgentConfigsOutput(catalogJSON)
        let agyCfg = try #require(catalog?.agentConfigs.first)
        #expect(agyCfg.modes.map(\.id) == ["default", "accept-edits", "auto", "plan"])
        #expect(agyCfg.readOnlyModeID == "plan")

        // 2. 用户在 Lody 选择 auto 模式 -> 透传 `--mode auto`（覆盖默认 plan）
        let lodyPlan = ExecutionPlan(engine: .lody, model: "gemini-4-neon", lodyAgentConfig: "cfg-agy", effort: .high, mode: "auto", launchMode: .nativeBackgroundSession)
        let lodySpec = builder.buildBackgroundDispatchCommand(
            plan: lodyPlan,
            prompt: "Review",
            workspaceURL: workspace,
            lodyAgentConfigOption: agyCfg
        )
        let modeIdx = try #require(lodySpec.arguments.firstIndex(of: "--mode"))
        #expect(lodySpec.arguments[modeIdx + 1] == "auto")

        // 3. AppSettings 持久化与回读 lodyConfig.defaultModeByAgentConfig
        var settings = AppSettings()
        settings.lodyConfig.defaultModeByAgentConfig["cfg-agy"] = "accept-edits"
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        #expect(decoded.lodyConfig.defaultModeByAgentConfig["cfg-agy"] == "accept-edits")

        // 4. GitHub 账号别名与头像解析
        let ghProfileJSON = #"{"login":"boris-w","name":"Boris","avatar_url":"https://avatars.githubusercontent.com/u/37397984?v=4"}"#
        let parsedProfile = EnvironmentDetector.parseGitHubUserProfile(ghProfileJSON)
        #expect(parsedProfile?.login == "boris-w")
        #expect(parsedProfile?.displayName == "Boris")
        #expect(parsedProfile?.avatarURL == "https://avatars.githubusercontent.com/u/37397984?v=4")
    }
}

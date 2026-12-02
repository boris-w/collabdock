import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：CollabDock 派发的 Lody 会话标题带一个可自定义的前缀（默认 🐱），
/// 在 Lody 侧边栏里一眼和普通会话区分开。前缀在「设置 → Lody」里改；留空表示不加前缀。
/// 前缀会去掉首尾空白和控制字符（含换行），最多 8 个字符，避免挤掉侧边栏里本就会被截断的标题。
@Suite("SPEC — Lody session titles carry a customizable prefix (default 🐱)")
struct LodySessionTitleSpecTests {
    private func pr(title: String = "ci: run the postgres tests in parallel", number: Int = 4862) -> CollaborationItem {
        CollaborationItem(
            id: "github:acme/web#\(number):reviewRequested:abc1234",
            platform: .github,
            itemKind: .pullRequest,
            scope: "acme/web",
            externalRef: "#\(number)",
            title: title,
            url: URL(string: "https://github.com/acme/web/pull/\(number)")!,
            author: "alice",
            triggeredBy: "alice",
            triggerKind: .reviewRequested,
            payload: .codeChange(CodeChangePayload(
                repository: "acme/web", number: number, baseRef: "main", headRef: "feat/x",
                headSHA: "abc1234", additions: 1, deletions: 0, changedFiles: 1
            ))
        )
    }

    // MARK: setting

    @Test("The default prefix is 🐱; settings saved before this feature load with 🐱")
    func defaultPrefix() throws {
        #expect(LodyConfig.defaultSessionTitlePrefix == "🐱")
        #expect(LodyConfig().sessionTitlePrefix == "🐱")
        let legacy = try JSONDecoder().decode(LodyConfig.self, from: Data(#"{"workspace":"ws-1"}"#.utf8))
        #expect(legacy.sessionTitlePrefix == "🐱")
        #expect(legacy.workspace == "ws-1")
    }

    @Test("A custom prefix and an intentionally empty prefix both survive a save / load round trip")
    func roundTrip() throws {
        for prefix in ["🤖", ""] {
            var config = LodyConfig()
            config.sessionTitlePrefix = prefix
            let decoded = try JSONDecoder().decode(LodyConfig.self, from: JSONEncoder().encode(config))
            #expect(decoded.sessionTitlePrefix == prefix, "prefix \(prefix.debugDescription)")
        }
    }

    // MARK: titles

    @Test("PR sessions: prefix, then the PR number and title (repo name only outside the repo's own project)")
    func prTitles() {
        #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: true) == "🐱 #4862 ci: run the postgres tests in parallel")
        #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: false) == "🐱 web #4862 ci: run the postgres tests in parallel")
        #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: true, prefix: "🔍") == "🔍 #4862 ci: run the postgres tests in parallel")
        #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: false, prefix: "CR") == "CR web #4862 ci: run the postgres tests in parallel")
    }

    @Test("An empty or blank prefix means no prefix at all (no leading space)")
    func emptyPrefix() {
        for prefix in ["", "   ", "\n"] {
            #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: true, prefix: prefix) == "#4862 ci: run the postgres tests in parallel", "prefix \(prefix.debugDescription)")
            #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: false, prefix: prefix) == "web #4862 ci: run the postgres tests in parallel")
        }
    }

    @Test("The prefix is cleaned: trimmed, control characters and line breaks removed, at most 8 characters")
    func prefixIsCleaned() {
        #expect(LodyConfig.sanitizedSessionTitlePrefix("  🤖  ") == "🤖")
        #expect(LodyConfig.sanitizedSessionTitlePrefix("A\nB\tC") == "ABC")
        #expect(LodyConfig.sanitizedSessionTitlePrefix("ABCDEFGHIJKL") == "ABCDEFGH")
        #expect(LodyConfig.sanitizedSessionTitlePrefix("👩‍💻🐱🔍") == "👩‍💻🐱🔍", "emoji count as single characters")
        #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: true, prefix: " Review\nNow ") == "ReviewNo #4862 ci: run the postgres tests in parallel")
    }

    @Test("The PR title itself is trimmed")
    func titleTrimmed() {
        let title = AgentSessionRunner.formatLodySessionTitle(item: pr(title: "  feat(ai): migrate the summarizer  "), hasDedicatedProject: true)
        #expect(title == "🐱 #4862 feat(ai): migrate the summarizer")
    }

    @Test("The Lody backend titles sessions with the configured prefix")
    func backendUsesConfiguredPrefix() {
        var config = LodyConfig()
        config.sessionTitlePrefix = "🤖"
        #expect(LodyBackend(config: config).formatSessionTitle(for: pr(), hasDedicatedProject: true) == "🤖 #4862 ci: run the postgres tests in parallel")
        config.sessionTitlePrefix = ""
        #expect(LodyBackend(config: config).formatSessionTitle(for: pr(), hasDedicatedProject: true) == "#4862 ci: run the postgres tests in parallel")
    }
}

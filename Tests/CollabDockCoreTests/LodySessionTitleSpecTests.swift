import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：CollabDock 派发的 Lody 会话标题以 🔍 开头，在 Lody 侧边栏里一眼和普通会话区分开。
/// 🔍 取代原来的「CR」（不额外占宽度，侧边栏标题会被截断）。不用 👀：GitHub 上的 👀 表示「正在审」、审完会撤掉，
/// 侧边栏图标是常驻的，用同一个会混淆。
@Suite("SPEC — Lody session titles start with 🔍")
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

    @Test("PR sessions: 🔍, then the PR number and title (repo name only when the session isn't in the repo's own project)")
    func prTitles() {
        #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: true) == "🔍 #4862 ci: run the postgres tests in parallel")
        #expect(AgentSessionRunner.formatLodySessionTitle(item: pr(), hasDedicatedProject: false) == "🔍 web #4862 ci: run the postgres tests in parallel")
    }

    @Test("The old CR prefix is gone and the title is trimmed")
    func noCRPrefix() {
        let title = AgentSessionRunner.formatLodySessionTitle(item: pr(title: "  feat(ai): migrate the summarizer  "), hasDedicatedProject: true)
        #expect(title == "🔍 #4862 feat(ai): migrate the summarizer")
        #expect(!title.hasPrefix("CR"))
    }
}

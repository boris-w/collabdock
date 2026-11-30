import Foundation
import Testing

/// SPEC（实现前为红）：只保留 Lody 之后（#14），CollabDock 不再生成任何草稿，界面文案不能再说「草稿就绪」。
/// 真实复现：Lody 审完时的系统通知标题仍是「CollabDock · 草稿已就绪」。
/// 例外：GitHub 的 Draft PR（「忽略 Draft PR / 草稿项」）说的是 GitHub 草稿 PR，保留。
@Suite("SPEC — no user-facing text talks about CollabDock drafts any more")
struct NoDraftWordingSpecTests {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// 指 GitHub 草稿 PR 的条目
    static func isAboutGitHubDraftPRs(_ key: String) -> Bool {
        key.range(of: "Draft PR", options: .caseInsensitive) != nil
    }

    @Test("Catalog entries used by the app never mention drafts (except GitHub draft PRs)")
    func noDraftWording() throws {
        var problems: [String] = []
        for relative in ["Sources/CollabDockApp/Resources/Localizable.xcstrings", "Sources/CollabDockCore/Resources/Localizable.xcstrings"] {
            let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(relative))
            let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = root["strings"] as? [String: Any] ?? [:]
            for (key, rawBody) in strings where !Self.isAboutGitHubDraftPRs(key) {
                let body = rawBody as? [String: Any] ?? [:]
                let zh = ((body["localizations"] as? [String: Any])?["zh-Hans"] as? [String: Any])
                    .flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String } ?? ""
                let en = ((body["localizations"] as? [String: Any])?["en"] as? [String: Any])
                    .flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String } ?? key
                if zh.contains("草稿") || en.range(of: "draft", options: .caseInsensitive) != nil {
                    problems.append("\(relative.split(separator: "/")[1]): \"\(key)\" → \(zh)")
                }
            }
        }
        #expect(problems.isEmpty, "\(problems.sorted().joined(separator: "\n"))")
    }

    @Test("Self-check: GitHub draft-PR wording is allowed")
    func selfCheck() {
        #expect(Self.isAboutGitHubDraftPRs("Ignore Draft PRs / draft items"))
        #expect(!Self.isAboutGitHubDraftPRs("CollabDock · Draft Ready"))
    }
}

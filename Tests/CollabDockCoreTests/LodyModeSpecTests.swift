import Foundation
import Testing
@testable import CollabDockCore

/// SPEC（实现前为红）：Lody 会话模式默认「跟随 Agent 默认」，绝不偷偷用 Plan / 只读模式（Core：命令构造）。
///
/// 只读优先时代遗留的回退：`plan.mode` 为空且 `sandboxPolicy == .readOnly`（`ExecutionPlan` 永远是 `.readOnly`）时，
/// 命令会带上 agent 的 `readOnlyModeID`（通常是 `plan`）。Plan 模式下 agent 无法在 PR 上发 review，用户平时用的是 Auto。
/// 新规则：`plan.mode` 为 nil / 空 / `__agent_default__` 时一律不传 `--mode`，由 Lody 按 agent 配置自己的默认模式运行；
/// 只有用户明确选了模式才传。
@Suite("SPEC — Lody mode follows the agent's own default unless explicitly chosen (command builder)")
struct LodyModeSpecTests {
    private let builder = AgentCommandBuilder()
    private let workspace = URL(fileURLWithPath: "/tmp/collabdock-mode-spec")

    /// 目录里声明了只读模式的 agent（旧逻辑会把它当默认）
    private let agyWithReadOnly = LodyAgentConfigOption(
        id: "cfg-agy",
        name: "Antigravity",
        agentType: "antigravity",
        modes: [
            AgentModeOption(id: "default", displayName: "Default"),
            AgentModeOption(id: "accept-edits", displayName: "Accept edits"),
            AgentModeOption(id: "auto", displayName: "Auto"),
            AgentModeOption(id: "plan", displayName: "Plan")
        ],
        readOnlyModeID: "plan"
    )

    private func previous() -> PreviousReviewContext {
        PreviousReviewContext(
            previousItemID: "github:acme/backend#7:reviewRequested:aaaaaaa",
            reviewedHeadSHA: "aaaaaaa",
            reviewedAt: Date(timeIntervalSince1970: 1_800_000_000),
            engine: .lody,
            sessionID: "lody-sess-1",
            reviewRound: 1,
            lodyAgentConfig: "cfg-agy"
        )
    }

    private func createSpec(mode: String?) -> AgentCommandSpec {
        builder.buildBackgroundDispatchCommand(
            plan: ExecutionPlan(engine: .lody, model: "gemini-4-neon", lodyAgentConfig: "cfg-agy", mode: mode),
            prompt: "Review",
            workspaceURL: workspace,
            lodyAgentConfigOption: agyWithReadOnly
        )
    }

    private func chatSpec(mode: String?) -> AgentCommandSpec {
        builder.buildBackgroundDispatchCommand(
            plan: ExecutionPlan(
                engine: .lody, model: "gemini-4-neon", lodyAgentConfig: "cfg-agy", mode: mode,
                continuityMode: .continueSessionIncremental, previousReview: previous()
            ),
            prompt: "Follow-up",
            workspaceURL: workspace,
            lodyAgentConfigOption: agyWithReadOnly
        )
    }

    @Test("No explicit mode → no --mode on session create, even though the agent declares a read-only mode",
          arguments: [nil, "", "   ", "__agent_default__"] as [String?])
    func createWithoutExplicitMode(mode: String?) {
        let spec = createSpec(mode: mode)
        #expect(Array(spec.arguments.prefix(2)) == ["session", "create"])
        #expect(!spec.arguments.contains("--mode"), "\(spec.arguments)")
        #expect(!spec.arguments.contains("plan"))
    }

    @Test("No explicit mode → no --mode on session chat (continued re-review) either",
          arguments: [nil, "", "__agent_default__"] as [String?])
    func chatWithoutExplicitMode(mode: String?) {
        let spec = chatSpec(mode: mode)
        #expect(Array(spec.arguments.prefix(2)) == ["session", "chat"])
        #expect(!spec.arguments.contains("--mode"), "\(spec.arguments)")
    }

    @Test("An explicit mode is passed as is, on create and on chat", arguments: ["auto", "plan", "accept-edits"])
    func explicitModeIsPassed(mode: String) throws {
        for spec in [createSpec(mode: mode), chatSpec(mode: mode)] {
            let idx = try #require(spec.arguments.firstIndex(of: "--mode"), "\(spec.arguments)")
            #expect(spec.arguments[idx + 1] == mode)
            #expect(spec.arguments.filter { $0 == "--mode" }.count == 1)
        }
    }
}

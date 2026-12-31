import Foundation
import Testing
@testable import CollabDockCore

@Suite("Aries continuation preview")
struct AriesContinuationPromptTests {
    private let builder = AgentCommandBuilder()
    private let old = String(repeating: "b", count: 40)
    private let new = String(repeating: "a", count: 40)

    private func prior(_ sha: String, engine: AgentEngine = .aries) -> PreviousReviewContext {
        PreviousReviewContext(previousItemID: "before", reviewedHeadSHA: sha, reviewedAt: Date(),
                              engine: engine, sessionID: "review-1", summarySnippet: "unrelated previous text")
    }

    @Test func acceptsOnlyFullGitObjectIDsForAries() {
        for size in [40, 64] {
            let item = Fixtures.prItem(headSHA: String(repeating: "A", count: size))
            #expect(prior(String(repeating: "b", count: size)).canContinue(on: .aries, for: item))
        }
        for value in ["", "abcd123", "stale", String(repeating: "z", count: 40), old + "\nother"] {
            #expect(!prior(value).canContinue(on: .aries, for: Fixtures.prItem(headSHA: new)))
            #expect(!prior(old).canContinue(on: .aries, for: Fixtures.prItem(headSHA: value)))
        }
    }

    @Test func bilingualFollowUpPrompt() {
        let item = Fixtures.prItem(headSHA: new)
        var preset = TaskPreset.defaults[0]
        preset.followUpPromptInstructions = "Recheck {{repo}} #{{number}}"
        let plan = ExecutionPlan(engine: .aries, continuityMode: .continueSessionIncremental,
                                 previousReview: prior(old), extraInstructions: "Check prior findings")
        let zh = builder.buildPrompt(item: item, preset: preset, plan: plan, language: .zhHans)
        let en = builder.buildPrompt(item: item, preset: preset, plan: plan, language: .en)
        #expect(zh != en)
        for text in [zh, en] {
            #expect(text.contains("Recheck acme/backend #1"))
            #expect(text.contains("Check prior findings"))
            #expect(text.contains(old) && text.contains(new))
            #expect(text.contains("HEAD"))
            #expect(!text.contains("unrelated previous text"))
        }
    }

    @Test("Only an Aries continuation gets extra Git instructions")
    func preserveOtherTemplates() {
        let item = Fixtures.prItem(headSHA: new)
        let preset = TaskPreset.defaults[0]
        for engine in [AgentEngine.aries, .lody] {
            for mode in ReviewContinuityMode.allCases {
                if engine == .aries && mode == .continueSessionIncremental { continue }
                let plan = ExecutionPlan(engine: engine, continuityMode: mode,
                                         previousReview: prior(old, engine: engine), extraInstructions: "Review")
                let expected = builder.buildPrompt(item: item, preset: preset, extraInstructions: "Review",
                    previousReview: plan.previousReview, continuityMode: mode, language: .en)
                #expect(builder.buildPrompt(item: item, preset: preset, plan: plan, language: .en) == expected)
            }
        }
    }
}

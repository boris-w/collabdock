import CryptoKit
import Foundation

/// Execution backend that dispatches GitHub PR reviews to the local Aries desktop service.
///
/// Safety and lifecycle guarantees:
/// - Requires an existing local Git checkout for the GitHub PR; never clones silently and never falls back to Lody.
/// - Fetches `+refs/pull/<N>/head:refs/collabdock/pr-<N>` and verifies the exact `headSHA` without modifying the user's current branch or working tree.
/// - Defaults to Aries native isolated worktrees (`source.kind == "worktree"`, `baseBranch == headSHA`); Aries owns worktree lifecycle and cleanup.
/// - Never requests elevated/bypass permission modes; omits `modeId` so Aries applies the provider's default permission policy and surfaces waiting-for-permission states.
/// - Continues an existing Aries session only when engine == `.aries`, commit SHA matches, the session is idle (not archived, no pending permissions), and (in worktree mode) the worktree HEAD still matches `headSHA`.
public struct AriesBackend: ReviewBackend, SessionCancelling {
    public let kind: ExecutionBackendKind = .aries
    public let client: AriesClient
    private let runner: any ProcessRunner

    public init(
        client: AriesClient = AriesClient(),
        runner: any ProcessRunner = DefaultProcessRunner()
    ) {
        self.client = client
        self.runner = runner
    }

    public func prepareWorkspace(
        for request: WorkspacePreparationRequest,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> PreparedWorkspaceContext {
        guard request.item.platform == .github,
              case .codeChange(let code) = request.item.payload,
              code.number > 0,
              Self.isSafeRefName(code.baseRef),
              Self.isValidHexSHA(code.headSHA) else {
            throw AriesError.invalidCheckout
        }

        guard let root = Self.resolveLocalCheckoutPath(for: request, repository: code.repository) else {
            throw AriesError.invalidCheckout
        }

        let gitPath = request.environment?.git.executablePath ?? "/usr/bin/git"
        var env = AgentSessionRunner.sanitizedEnvironment(from: request.environment)
        env["GIT_TERMINAL_PROMPT"] = "0"

        onProgress(CoreL10n.string("Fetching PR commit in local repository..."))
        let prRef = "refs/collabdock/pr-\(code.number)"
        let fetchResult = await runner.run(
            executablePath: gitPath,
            arguments: [
                "-C", root,
                "fetch", "--no-tags", "--no-write-fetch-head",
                "origin",
                "+refs/pull/\(code.number)/head:\(prRef)",
                "+refs/heads/\(code.baseRef):refs/remotes/origin/\(code.baseRef)"
            ],
            environment: env,
            timeoutSeconds: 45
        )
        guard fetchResult.succeeded else {
            let rawDetail = Self.briefGitError(stderr: fetchResult.stderr, stdout: fetchResult.stdout)
            let safeDetail = Self.sanitizeGitDiagnostic(rawDetail)
            if Self.looksLikeDNSFailure(rawDetail) {
                throw WorkspaceError.fetchFailed(
                    CoreL10n.format("DNS resolution failed while fetching PR branch. Check network/VPN and retry. (%@)", safeDetail)
                )
            }
            throw WorkspaceError.fetchFailed(safeDetail.isEmpty ? CoreL10n.string("git fetch failed") : safeDetail)
        }

        let revResult = await runner.run(
            executablePath: gitPath,
            arguments: ["-C", root, "rev-parse", "--verify", "\(prRef)^{commit}"],
            environment: env,
            timeoutSeconds: 10
        )
        let fetchedSHA = revResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard revResult.succeeded,
              !fetchedSHA.isEmpty,
              fetchedSHA.caseInsensitiveCompare(code.headSHA) == .orderedSame else {
            throw AriesError.staleHead
        }

        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        return PreparedWorkspaceContext(
            workspaceURL: rootURL,
            baseRepositoryURL: rootURL,
            isTemporaryWorktree: false
        )
    }

    public func execute(
        _ request: AgentRunRequest,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> AgentRunResult {
        if request.cancellationToken.isCancelled {
            throw AgentRunnerError.cancelled
        }

        guard request.item.platform == .github,
              case .codeChange(let code) = request.item.payload,
              Self.isValidHexSHA(code.headSHA) else {
            throw AriesError.invalidCheckout
        }

        let prompt = AgentCommandBuilder().buildPrompt(
            item: request.item,
            preset: request.preset,
            extraInstructions: request.plan.extraInstructions,
            previousReview: request.plan.previousReview,
            continuityMode: request.plan.continuityMode
        )

        let canContinue = request.plan.continuityMode == .continueSessionIncremental
            && (request.plan.previousReview?.canContinue(on: .aries, for: request.item) ?? false)

        if canContinue {
            guard let previousSessionID = request.plan.previousReview?.sessionID?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !previousSessionID.isEmpty else {
                throw AriesError.rejected
            }

            let agent = try await client.fetchAgent(previousSessionID)
            guard agent.isSettledIdle, !agent.archived else {
                throw AriesError.rejected
            }

            if request.plan.useIsolatedWorktree {
                guard let agentCWD = agent.cwd, !agentCWD.isEmpty else {
                    throw AriesError.staleHead
                }
                let gitPath = request.environment?.git.executablePath ?? "/usr/bin/git"
                var env = AgentSessionRunner.sanitizedEnvironment(from: request.environment)
                env["GIT_TERMINAL_PROMPT"] = "0"
                let headResult = await runner.run(
                    executablePath: gitPath,
                    arguments: ["-C", agentCWD, "rev-parse", "--verify", "HEAD^{commit}"],
                    environment: env,
                    timeoutSeconds: 10
                )
                let headCommit = headResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                guard headResult.succeeded,
                      !headCommit.isEmpty,
                      headCommit.caseInsensitiveCompare(code.headSHA) == .orderedSame else {
                    throw AriesError.staleHead
                }
            }

            if request.cancellationToken.isCancelled {
                throw AgentRunnerError.cancelled
            }

            onProgress(CoreL10n.string("Sending follow-up message to Aries session..."))
            try await client.sendMessage(agentID: previousSessionID, text: prompt)

            if request.cancellationToken.isCancelled {
                try? await client.cancel(previousSessionID)
                throw AgentRunnerError.cancelled
            }

            let handle = AgentSessionHandle(
                engine: .aries,
                sessionID: previousSessionID,
                workspacePath: agent.cwd ?? request.workspace.workspaceURL.path,
                launchMode: .nativeBackgroundSession
            )
            return AgentRunResult(
                output: nil,
                sessionHandle: handle,
                rawOutputText: "",
                wasBackgroundDispatched: true
            )
        }

        // Fresh Aries session: validate ready providers & model strictly (never silently fall back to Lody)
        let providers = try await client.providers()
        guard !providers.isEmpty else {
            throw AriesError.noProvider
        }

        let selectedProvider: AriesProvider
        if let requested = request.plan.ariesProvider?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requested.isEmpty {
            guard let matched = providers.first(where: { $0.id.caseInsensitiveCompare(requested) == .orderedSame }) else {
                throw AriesError.noProvider
            }
            selectedProvider = matched
        } else if let codex = providers.first(where: { $0.id.caseInsensitiveCompare("codex") == .orderedSame }) {
            selectedProvider = codex
        } else {
            selectedProvider = providers[0]
        }

        let requestedModel = request.plan.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel: String?
        if requestedModel.isEmpty || requestedModel.lowercased() == "default" {
            resolvedModel = nil
        } else {
            // An explicit pinned model must exist in the provider's live selectable catalog (even if that catalog is empty).
            guard selectedProvider.models.contains(where: { $0.id == requestedModel }) else {
                throw AriesError.noProvider
            }
            resolvedModel = requestedModel
        }

        let root = request.workspace.workspaceURL.path
        let source: [String: String]
        if request.plan.useIsolatedWorktree {
            source = [
                "kind": "worktree",
                "action": "branch-off",
                "cwd": root,
                "baseBranch": code.headSHA
            ]
        } else {
            source = [
                "kind": "directory",
                "path": root
            ]
        }

        if request.cancellationToken.isCancelled {
            throw AgentRunnerError.cancelled
        }

        let idempotencyKey = Self.deterministicIdempotencyKey(
            itemID: request.item.id,
            reviewRound: request.item.reviewRound,
            headSHA: code.headSHA,
            provider: selectedProvider.id,
            model: resolvedModel ?? "default",
            useIsolatedWorktree: request.plan.useIsolatedWorktree,
            continuityMode: request.plan.continuityMode,
            prompt: prompt
        )

        onProgress(CoreL10n.string("Creating Aries review session..."))
        let created = try await client.createWorkspace(
            source: source,
            provider: selectedProvider.id,
            model: resolvedModel,
            initialPrompt: prompt,
            idempotencyKey: idempotencyKey
        )

        if request.cancellationToken.isCancelled {
            try? await client.cancel(created.id)
            throw AgentRunnerError.cancelled
        }

        let handle = AgentSessionHandle(
            engine: .aries,
            sessionID: created.id,
            workspacePath: created.cwd.isEmpty ? root : created.cwd,
            launchMode: .nativeBackgroundSession
        )
        return AgentRunResult(
            output: nil,
            sessionHandle: handle,
            rawOutputText: "",
            wasBackgroundDispatched: true
        )
    }

    public func cancelSession(_ handle: AgentSessionHandle, environment: EnvironmentSnapshot?) async throws {
        guard handle.engine == .aries else { return }
        let sid = handle.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { return }
        try await client.cancel(sid)
    }

    // MARK: - Helpers

    private static func resolveLocalCheckoutPath(
        for request: WorkspacePreparationRequest,
        repository: String
    ) -> String? {
        if let overridePath = request.plan.targetDirectoryOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty {
            return (overridePath as NSString).expandingTildeInPath
        }
        if let preferred = request.preferredLocalPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty {
            return (preferred as NSString).expandingTildeInPath
        }
        if !request.searchRoots.isEmpty {
            let scanned = RepoScanner().scanRepositories(in: request.searchRoots)
            if let matched = scanned[repository.lowercased()] {
                return matched.path
            }
        }
        return nil
    }

    private static func isSafeRefName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.contains(".."),
              !trimmed.contains(where: { $0.isWhitespace }) else {
            return false
        }
        return true
    }

    private static func isValidHexSHA(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        return raw.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x46, 0x61...0x66:
                return true
            default:
                return false
            }
        }
    }

    private static let urlUserInfoRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s@'"]+)@"#,
            options: []
        )
    }()

    /// Strip embedded `user[:pass]@` credentials from remote URLs in git stderr/stdout before surfacing or persisting.
    static func sanitizeGitDiagnostic(_ raw: String) -> String {
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return urlUserInfoRegex.stringByReplacingMatches(
            in: raw,
            options: [],
            range: range,
            withTemplate: "$1"
        )
    }

    private static func deterministicIdempotencyKey(
        itemID: String,
        reviewRound: Int,
        headSHA: String,
        provider: String,
        model: String,
        useIsolatedWorktree: Bool,
        continuityMode: ReviewContinuityMode,
        prompt: String
    ) -> String {
        let payload = [
            "collabdock-aries-v1",
            itemID,
            String(reviewRound),
            headSHA.lowercased(),
            provider.lowercased(),
            model,
            useIsolatedWorktree ? "worktree" : "directory",
            continuityMode.rawValue,
            prompt
        ].joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(payload.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "collabdock-\(hex.prefix(32))"
    }

    private static func briefGitError(stderr: String, stdout: String) -> String {
        let candidate = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = candidate.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : candidate
        return String(text.prefix(240))
    }

    private static func looksLikeDNSFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("could not resolve host")
            || lower.contains("nodename nor servname")
            || lower.contains("name or service not known")
            || lower.contains("temporary failure in name resolution")
    }
}

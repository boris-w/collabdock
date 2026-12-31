import Foundation

/// Execution backend that dispatches GitHub PR reviews to the local Aries desktop service.
///
/// Safety and lifecycle guarantees:
/// - Requires an existing local Git checkout for the GitHub PR; never clones silently and never falls back to Lody.
/// - Fetches `+refs/pull/<N>/head:refs/collabdock/pr-<N>` and verifies the exact `headSHA` without modifying the user's current branch or working tree.
/// - Defaults to Aries native isolated worktrees (`source.kind == "worktree"`, `baseBranch == headSHA`); Aries owns worktree lifecycle and cleanup.
/// - Never requests elevated/bypass permission modes; omits `modeId` so Aries applies the provider's default permission policy and surfaces waiting-for-permission states.
/// - Only a manually confirmed follow-up can restore its archived session or start a new turn after cancellation. Never moves HEAD.
public struct AriesBackend: ReviewBackend, SessionCancelling {
    public let kind: ExecutionBackendKind = .aries
    public let client: AriesClient
    private let runner: any ProcessRunner
    private let pendingCreations = PendingCreationStore()
    private var sessionTitlePrefix = LodyConfig.defaultSessionTitlePrefix
    private var confirmedSessionID: String?

    private struct CreationFingerprint: Hashable, Sendable {
        let itemID: String
        let reviewRound: Int
        let headSHA: String
        let rootPath: String
        let provider: String
        let model: String
        let thinkingOptionID: String
        let useIsolatedWorktree: Bool
        let continuityMode: ReviewContinuityMode
        let prompt: String
    }

    /// Scopes idempotency keys strictly to a single uncertain (timed-out) creation attempt,
    /// isolated by a per-item monotonic generation so late callbacks from stopped/stale runs
    /// can never restore their retry key or erase a newer attempt's key.
    private final class PendingCreationStore: @unchecked Sendable {
        private let lock = NSLock()
        private var generationsByItemID: [String: UInt64] = [:]
        private var entriesByItemID: [String: (fingerprint: CreationFingerprint, key: String)] = [:]

        func begin(for fingerprint: CreationFingerprint) -> (key: String, generation: UInt64) {
            lock.withLock {
                let nextGen = (generationsByItemID[fingerprint.itemID] ?? 0) &+ 1
                generationsByItemID[fingerprint.itemID] = nextGen
                if let existing = entriesByItemID[fingerprint.itemID],
                   existing.fingerprint == fingerprint {
                    return (existing.key, nextGen)
                }
                _ = entriesByItemID.removeValue(forKey: fingerprint.itemID)
                return (UUID().uuidString, nextGen)
            }
        }

        func rememberTimedOut(key: String, for fingerprint: CreationFingerprint, generation: UInt64) {
            lock.withLock {
                guard generationsByItemID[fingerprint.itemID] == generation else { return }
                entriesByItemID[fingerprint.itemID] = (fingerprint, key)
            }
        }

        func completeSuccess(itemID: String, generation: UInt64) {
            lock.withLock {
                guard generationsByItemID[itemID] == generation else { return }
                _ = entriesByItemID.removeValue(forKey: itemID)
            }
        }

        func clear(itemID: String) {
            lock.withLock {
                generationsByItemID[itemID] = (generationsByItemID[itemID] ?? 0) &+ 1
                _ = entriesByItemID.removeValue(forKey: itemID)
            }
        }
    }

    public init(
        client: AriesClient = AriesClient(),
        runner: any ProcessRunner = DefaultProcessRunner()
    ) {
        self.client = client
        self.runner = runner
    }

    /// Keep confirmation local to one dispatch while sharing the creation retry store.
    package func forDispatch(sessionTitlePrefix: String, confirmedSessionID: String?) -> Self {
        var copy = self
        copy.sessionTitlePrefix = sessionTitlePrefix
        copy.confirmedSessionID = confirmedSessionID
        return copy
    }

    public func prepareWorkspace(
        for request: WorkspacePreparationRequest,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> PreparedWorkspaceContext {
        guard request.item.platform == .github,
              case .codeChange(let code) = request.item.payload,
              code.number > 0,
              Self.isSafeRefName(code.baseRef),
              CodeChangePayload.validatedHexSHA(code.headSHA) != nil else {
            throw AriesError.invalidCheckout
        }

        guard let root = Self.resolveLocalCheckoutPath(for: request, repository: code.repository) else {
            throw AriesError.invalidCheckout
        }

        onProgress(CoreL10n.string("Fetching PR commit in local repository..."))
        let fetchResult = await runGit(
            in: root,
            environment: request.environment,
            arguments: [
                "fetch", "--no-tags", "--no-write-fetch-head",
                "origin",
                "+refs/pull/\(code.number)/head:\(code.ariesReviewRef)",
                "+refs/heads/\(code.baseRef):refs/remotes/origin/\(code.baseRef)"
            ],
            timeoutSeconds: 45
        )
        guard fetchResult.succeeded else {
            let fullRaw = Self.rawGitError(stderr: fetchResult.stderr, stdout: fetchResult.stdout)
            // Always redact embedded credentials from the FULL diagnostic BEFORE applying display truncation.
            let safeDetail = String(Self.sanitizeGitDiagnostic(fullRaw).prefix(240))
            if Self.looksLikeDNSFailure(fullRaw) {
                throw WorkspaceError.fetchFailed(
                    CoreL10n.format("DNS resolution failed while fetching PR branch. Check network/VPN and retry. (%@)", safeDetail)
                )
            }
            throw WorkspaceError.fetchFailed(safeDetail.isEmpty ? CoreL10n.string("git fetch failed") : safeDetail)
        }

        try await verifyReviewTarget(code, in: root, environment: request.environment)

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
              CodeChangePayload.validatedHexSHA(code.headSHA) != nil else {
            throw AriesError.invalidCheckout
        }

        let prompt = AgentCommandBuilder().buildPrompt(
            item: request.item,
            preset: request.preset,
            plan: request.plan
        )

        if request.plan.continuityMode == .continueSessionIncremental,
           let previous = request.plan.previousReview,
           previous.canContinue(on: .aries, for: request.item),
           let previousSessionID = previous.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let agentCWD = try await prepareFollowUp(
                sessionID: previousSessionID,
                code: code,
                sameCommit: previous.reviewedHeadSHA.caseInsensitiveCompare(code.headSHA) == .orderedSame,
                request: request,
                onProgress: onProgress
            )

            onProgress(CoreL10n.string("Sending follow-up message to Aries session..."))
            if request.cancellationToken.isCancelled || Task.isCancelled {
                throw AgentRunnerError.cancelled
            }
            try await client.sendMessage(agentID: previousSessionID, text: prompt)

            if request.cancellationToken.isCancelled {
                try? await client.cancel(previousSessionID)
                throw AgentRunnerError.cancelled
            }

            let handle = AgentSessionHandle(
                engine: .aries,
                sessionID: previousSessionID,
                workspacePath: agentCWD,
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

        let requestedEffort = request.plan.ariesEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedThinkingOptionID: String?
        if let requestedEffort, !requestedEffort.isEmpty {
            // Validate strictly against the target model's live thinkingOptions (or explicit isDefault model when following default).
            // Never fall back or borrow thinking options from another model.
            let targetModelKey = resolvedModel ?? "default"
            let validThinkingOptions = selectedProvider.thinkingOptions(for: targetModelKey)
            guard validThinkingOptions.contains(where: { $0.id == requestedEffort }) else {
                throw AriesError.noProvider
            }
            resolvedThinkingOptionID = requestedEffort
        } else {
            resolvedThinkingOptionID = nil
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

        let fingerprint = CreationFingerprint(
            itemID: request.item.id,
            reviewRound: request.item.reviewRound,
            headSHA: code.headSHA.lowercased(),
            rootPath: URL(fileURLWithPath: root).standardizedFileURL.path,
            provider: selectedProvider.id.lowercased(),
            model: resolvedModel ?? "default",
            thinkingOptionID: resolvedThinkingOptionID ?? "",
            useIsolatedWorktree: request.plan.useIsolatedWorktree,
            continuityMode: request.plan.continuityMode,
            prompt: prompt
        )
        let attempt = pendingCreations.begin(for: fingerprint)

        onProgress(CoreL10n.string("Creating Aries review session..."))
        let created: AriesClient.CreatedAgent
        do {
            created = try await client.createWorkspace(
                source: source,
                provider: selectedProvider.id,
                model: resolvedModel,
                thinkingOptionID: resolvedThinkingOptionID,
                initialPrompt: prompt,
                idempotencyKey: attempt.key
            )
            pendingCreations.completeSuccess(itemID: request.item.id, generation: attempt.generation)
        } catch let error as AriesError where error == .timedOut {
            if !request.cancellationToken.isCancelled {
                pendingCreations.rememberTimedOut(
                    key: attempt.key,
                    for: fingerprint,
                    generation: attempt.generation
                )
            }
            throw error
        }

        // An idempotent retry can return an agent the user has already named.
        // Dispatch succeeded, so a rename failure must never trigger a creation retry.
        if !created.hasCustomTitle && !request.cancellationToken.isCancelled {
            let title = AgentSessionRunner.formatLodySessionTitle(
                item: request.item,
                hasDedicatedProject: true,
                prefix: sessionTitlePrefix
            )
            try? await client.renameAgent(agentID: created.id, name: String(title.prefix(120)))
        }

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

    /// Clear any pending timed-out creation key for an item when the user explicitly stops/resets it.
    public func clearPendingCreation(forItemID itemID: String) {
        pendingCreations.clear(itemID: itemID)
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

    /// A canceled last turn still counts as canceled in the monitor. Only a new,
    /// explicit user message may start another turn on the same idle agent.
    private func validateFollowUp(_ agent: AriesClient.AgentInfo) throws {
        if agent.hasPendingPermissions || agent.isWaitingOnWork || agent.status == "running" {
            throw AriesError.sessionBusy
        }
        guard agent.status == "idle" else { throw AriesError.cannotResume }
        if agent.archived && confirmedSessionID != agent.id { throw AriesError.sessionArchived }
        if agent.executionPhase == "canceled" || agent.executionPhase == "cancelled" {
            guard confirmedSessionID == agent.id else { throw AriesError.turnCanceled }
        } else if !agent.isSettledIdle {
            throw AriesError.cannotResume
        }
    }

    private func prepareFollowUp(
        sessionID: String,
        code: CodeChangePayload,
        sameCommit: Bool,
        request: AgentRunRequest,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let agent = try await client.fetchAgent(sessionID)
        try validateFollowUp(agent)
        guard let cwd = agent.cwd else { throw AriesError.staleHead }
        // The isolation preference applies only to new sessions. Check the original
        // directory before restoring, since restoration also activates its ancestors.
        try await verifyReviewTarget(code, in: cwd, environment: request.environment, allowMatchingHEAD: sameCommit)
        guard agent.archived else { return cwd }

        onProgress(CoreL10n.string("Restoring the archived Aries session..."))
        if request.cancellationToken.isCancelled || Task.isCancelled {
            throw AgentRunnerError.cancelled
        }
        let restored: AriesClient.AgentInfo
        do {
            restored = try await client.restoreAgent(sessionID)
        } catch {
            throw AriesError.restoreFailed
        }
        if request.cancellationToken.isCancelled || Task.isCancelled {
            throw AgentRunnerError.cancelled
        }
        guard !restored.archived else { throw AriesError.restoreFailed }
        try validateFollowUp(restored)
        guard restored.cwd == cwd else { throw AriesError.staleHead }
        try await verifyReviewTarget(code, in: cwd, environment: request.environment, allowMatchingHEAD: sameCommit)
        return cwd
    }

    private func runGit(
        in directory: String,
        environment: EnvironmentSnapshot?,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async -> ProcessOutput {
        var env = AgentSessionRunner.sanitizedEnvironment(from: environment)
        env["GIT_TERMINAL_PROMPT"] = "0"
        return await runner.run(
            executablePath: environment?.git.executablePath ?? "/usr/bin/git",
            arguments: ["-C", directory] + arguments,
            environment: env,
            timeoutSeconds: timeoutSeconds
        )
    }

    private func verifyReviewTarget(
        _ code: CodeChangePayload,
        in directory: String,
        environment: EnvironmentSnapshot?,
        allowMatchingHEAD: Bool = false
    ) async throws {
        func matches(_ ref: String) async throws -> Bool {
            let result = await runGit(
                in: directory,
                environment: environment,
                arguments: ["rev-parse", "--verify", "\(ref)^{commit}"],
                timeoutSeconds: 10
            )
            let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.succeeded, !sha.isEmpty else { throw AriesError.staleHead }
            return sha.caseInsensitiveCompare(code.headSHA) == .orderedSame
        }

        // Only a repeat of the same commit can rely on HEAD alone. For a new round
        // at a different commit, even a matching HEAD must not mask a stale PR ref.
        if allowMatchingHEAD, try await matches("HEAD") { return }
        guard try await matches(code.ariesReviewRef) else { throw AriesError.staleHead }
    }

    private static let urlUserInfoRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s@'"]+)@"#,
            options: []
        )
    }()

    /// Strip embedded `user[:pass]@` credentials from remote URLs in git stderr/stdout before truncating, surfacing, or persisting.
    static func sanitizeGitDiagnostic(_ raw: String) -> String {
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return urlUserInfoRegex.stringByReplacingMatches(
            in: raw,
            options: [],
            range: range,
            withTemplate: "$1"
        )
    }

    private static func rawGitError(stderr: String, stdout: String) -> String {
        let candidate = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : candidate
    }

    private static func looksLikeDNSFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("could not resolve host")
            || lower.contains("nodename nor servname")
            || lower.contains("name or service not known")
            || lower.contains("temporary failure in name resolution")
    }
}

private extension CodeChangePayload {
    var ariesReviewRef: String { "refs/collabdock/pr-\(number)" }
}

import Foundation

/// Core 层审查执行管线输入请求（Lody-only）
public struct ReviewExecutionRequest: Sendable {
    public let item: CollaborationItem
    public let plan: ExecutionPlan
    public let preset: TaskPreset
    public let ticket: ExecutionRunTicket
    public let searchRoots: [String]
    public let preferredLocalPath: String?
    public let environment: EnvironmentSnapshot?
    public let lodyAgentDisplayName: String?
    /// 派发成功后是否在 PR / 触发评论上添加 👀 表情（ADR-009）
    public let addStartReaction: Bool

    public init(
        item: CollaborationItem,
        plan: ExecutionPlan,
        preset: TaskPreset,
        ticket: ExecutionRunTicket,
        searchRoots: [String] = [],
        preferredLocalPath: String? = nil,
        environment: EnvironmentSnapshot? = nil,
        lodyAgentDisplayName: String? = nil,
        addStartReaction: Bool = false
    ) {
        self.item = item
        self.plan = plan
        self.preset = preset
        self.ticket = ticket
        self.searchRoots = searchRoots
        self.preferredLocalPath = preferredLocalPath
        self.environment = environment
        self.lodyAgentDisplayName = lodyAgentDisplayName
        self.addStartReaction = addStartReaction
    }
}

/// 审查管线流式进度事件（携带 `runID` 供 UI 侧结合 `ExecutionRunRegistry` 校验防串台）
public struct ReviewExecutionProgress: Equatable, Sendable {
    public let itemID: String
    public let runID: UUID
    public let status: CollaborationTaskStatus
    public let message: String

    public init(
        itemID: String,
        runID: UUID,
        status: CollaborationTaskStatus,
        message: String
    ) {
        self.itemID = itemID
        self.runID = runID
        self.status = status
        self.message = message
    }
}

/// 审查管线终态输出（当前只剩 Lody 后台会话派发与用户中止）
public enum ReviewExecutionOutcome: Sendable {
    /// 已派发至 Lody 持久后台会话
    case backgroundDispatched(
        item: CollaborationItem,
        handle: AgentSessionHandle?,
        continuedExistingSession: Bool,
        usageRuns: [ReviewUsageRun]
    )
    /// 经由 `ExecutionRunTicket` 中止（不写入失败状态）
    case cancelled(itemID: String, runID: UUID)
}

/// Core 层审查执行编排服务（零 SwiftUI/AppKit 依赖，支持 Lody 与本地 Aries）：
/// 串联「准备工作区上下文 → 派发后台会话 → 记账 → 持久化」，全程以 `ExecutionRunTicket` 控制取消。
/// 约束：所有 `TaskStore` 写入失败（`upsertItem` / `upsertUsageRun`）必须抛出 `PersistenceError`，严禁 `try?` 静默吞错。
public struct ReviewExecutionService: Sendable {
    public let backend: any ReviewBackend
    public let store: any TaskStore
    public let clock: any ClockProviding
    public let reactor: (any PullRequestReacting)?

    public init(
        backend: any ReviewBackend = LodyBackend(),
        store: any TaskStore,
        clock: any ClockProviding = SystemClock(),
        reactor: (any PullRequestReacting)? = nil
    ) {
        self.backend = backend
        self.store = store
        self.clock = clock
        self.reactor = reactor
    }

    /// 执行完整审查流水线：
    /// 1. 规整执行计划（按选定后端绑定到 Lody 或 Aries 后台会话；外来引擎计划在 Lody 后端重置 model 为 `"default"`；外来上一轮会话降级为 `.freshSessionIncremental`）
    /// 2. `backend.prepareWorkspace` 准备上下文与本地仓库引用
    /// 3. `backend.execute` 派发至后台会话（使用 `ticket.primary`）
    /// 4. 记录 `ReviewUsageRun` 至 `store`（失败抛出 `PersistenceError`）
    /// 5. 持久化被跟踪的卡片状态并返回 `.backgroundDispatched`；任意阶段取消即返回 `.cancelled`
    public func execute(
        _ request: ReviewExecutionRequest,
        onProgress: @escaping @Sendable (ReviewExecutionProgress) -> Void = { _ in }
    ) async throws -> ReviewExecutionOutcome {
        let ticket = request.ticket
        let item = request.item
        var plan = request.plan

        switch backend.kind {
        case .aries:
            guard plan.engine == .aries else {
                throw AriesError.rejected
            }
            plan.lodyAgentConfig = nil
        case .lody:
            // Explicit Aries plans must never silently fall back to Lody.
            if plan.engine == .aries {
                throw AriesError.unavailable
            }
            if plan.engine != .lody {
                plan.engine = .lody
                plan.model = "default"
            }
        }
        plan.launchMode = .nativeBackgroundSession

        let canContinuePrevious = plan.previousReview?.canContinue(on: plan.engine, for: item) ?? false
        if plan.continuityMode == .continueSessionIncremental && !canContinuePrevious {
            plan.continuityMode = .freshSessionIncremental
        }
        let isResumingSameSession = (plan.continuityMode == .continueSessionIncremental && canContinuePrevious)

        let emit: @Sendable (CollaborationTaskStatus, String) -> Void = { status, message in
            guard !ticket.isCancelled else { return }
            onProgress(
                ReviewExecutionProgress(
                    itemID: item.id,
                    runID: ticket.runID,
                    status: status,
                    message: message
                )
            )
        }

        if ticket.isCancelled {
            return .cancelled(itemID: item.id, runID: ticket.runID)
        }

        // 1. 准备 Lody 工作区上下文
        emit(.preparing, CoreL10n.string("Preparing isolated context..."))
        let prepRequest = WorkspacePreparationRequest(
            item: item,
            plan: plan,
            searchRoots: request.searchRoots,
            preferredLocalPath: request.preferredLocalPath,
            environment: request.environment
        )

        let preparedContext: PreparedWorkspaceContext
        do {
            preparedContext = try await backend.prepareWorkspace(for: prepRequest) { line in
                emit(.preparing, line)
            }
        } catch {
            if ticket.isCancelled {
                return .cancelled(itemID: item.id, runID: ticket.runID)
            }
            try await persistFailedItem(item, error: error)
            throw error
        }

        if ticket.isCancelled {
            return .cancelled(itemID: item.id, runID: ticket.runID)
        }

        // 2. 派发后台会话
        let dispatchMessage: String
        if isResumingSameSession {
            dispatchMessage = plan.engine == .aries
                ? CoreL10n.format("Sending round %lld follow-up review to the existing Aries session...", item.reviewRound)
                : CoreL10n.format("Sending round %lld follow-up review to the existing Lody session...", item.reviewRound)
        } else {
            dispatchMessage = CoreL10n.format("Starting %@ (%@)...", plan.engine.displayName, plan.model)
        }
        emit(.running, dispatchMessage)

        let runRequest = AgentRunRequest(
            item: item,
            plan: plan,
            preset: request.preset,
            workspace: preparedContext,
            environment: request.environment,
            cancellationToken: ticket.primary
        )

        let runResult: AgentRunResult
        do {
            runResult = try await backend.execute(runRequest) { line in
                emit(.running, line)
            }
        } catch {
            if ticket.isCancelled {
                return .cancelled(itemID: item.id, runID: ticket.runID)
            }
            try await persistFailedItem(item, error: error)
            throw error
        }

        if ticket.isCancelled {
            return .cancelled(itemID: item.id, runID: ticket.runID)
        }

        // 3. 记录用量并落盘
        let fellBackToNewSession = runResult.fellBackToNewSession
        let continuedExistingSession = isResumingSameSession && !fellBackToNewSession
        var recordedPlan = plan
        if fellBackToNewSession {
            recordedPlan.continuityMode = .freshSessionIncremental
        }

        let runRecord = makeUsageRun(
            request: request,
            plan: recordedPlan,
            result: runResult,
            continuedExistingSession: continuedExistingSession
        )
        try await persist(.upsertUsageRun) { try await store.upsertUsageRun(runRecord) }
        let usageRuns = [runRecord]

        var dispatched = item
        dispatched.status = .draftReady
        dispatched.progressMessage = nil
        dispatched.errorMessage = nil
        dispatched.sessionHandle = runResult.sessionHandle
        dispatched.sessionID = runResult.sessionHandle?.sessionID
        dispatched.remoteSessionStatus = .running
        dispatched.dispatchedLodyAgentConfig = (plan.engine == .lody)
            ? Self.normalizedDispatchedValue(plan.lodyAgentConfig)
            : nil
        dispatched.dispatchedModel = Self.normalizedDispatchedValue(plan.model)

        let summaryText: String
        if plan.engine == .aries {
            if continuedExistingSession {
                summaryText = CoreL10n.format("Sent round %lld follow-up review to the existing Aries session; analyzing in background...", item.reviewRound)
            } else {
                summaryText = CoreL10n.string("Aries is reviewing in the background. Click \"Open Aries\" anytime to view live progress.")
            }
        } else if fellBackToNewSession {
            summaryText = CoreL10n.string("The previous Lody session could not be restored; started a new Lody session.")
        } else if continuedExistingSession {
            summaryText = CoreL10n.format("Sent round %lld incremental re-review to the existing Lody session; analyzing in background...", item.reviewRound)
        } else {
            summaryText = CoreL10n.string("Lody is reviewing in the background. Click \"Open Lody\" anytime to view live progress.")
        }
        dispatched.executionOutput = .structuredReply(
            StructuredReplyResult(summary: summaryText, replyMarkdown: "")
        )

        try await persist(.upsertItem) { try await store.upsertItem(dispatched) }
        if request.addStartReaction, let reactor {
            // ADR-009 / ADR-010：加 👀 失败静默忽略，绝不影响已落盘的审查结果；成功则记住记录并写库以便后续精准撤销
            if let record = try? await reactor.addReaction(.eyes, to: dispatched) {
                dispatched.startReaction = record
                try await persist(.upsertItem) { try await store.upsertItem(dispatched) }
            }
        }
        return .backgroundDispatched(
            item: dispatched,
            handle: runResult.sessionHandle,
            continuedExistingSession: continuedExistingSession,
            usageRuns: usageRuns
        )
    }

    private func makeUsageRun(
        request: ReviewExecutionRequest,
        plan: ExecutionPlan,
        result: AgentRunResult,
        continuedExistingSession: Bool
    ) -> ReviewUsageRun {
        let now = clock.now
        let effectiveUsage = result.usage ?? AgentUsageMetrics(
            durationSeconds: result.durationSeconds,
            metricKind: .pendingSync
        )
        let recordedAriesEffort: String? = (plan.engine == .aries && !continuedExistingSession)
            ? Self.normalizedEffortValue(plan.ariesEffort)
            : nil
        return ReviewUsageRun(
            itemID: request.item.id,
            platform: request.item.platform,
            scope: request.item.scope,
            externalRef: request.item.externalRef,
            title: request.item.title,
            reviewRound: request.item.reviewRound,
            continuityMode: plan.continuityMode,
            engine: plan.engine,
            lodyAgentName: plan.engine == .lody ? request.lodyAgentDisplayName : nil,
            model: plan.model,
            effort: plan.effort,
            ariesEffort: recordedAriesEffort,
            sessionID: result.sessionHandle?.sessionID,
            isCouncilSecondary: false,
            usage: effectiveUsage,
            succeeded: true,
            createdAt: now,
            syncedAt: effectiveUsage.metricKind == .exact ? now : nil
        )
    }

    private static func normalizedEffortValue(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizedDispatchedValue(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "default" else {
            return nil
        }
        return trimmed
    }

    private func persistFailedItem(_ item: CollaborationItem, error: any Error) async throws {
        var failed = item
        failed.status = .failed
        failed.progressMessage = nil
        failed.errorMessage = error.localizedDescription
        try await persist(.upsertItem) {
            try await store.upsertItem(failed)
        }
    }

    private func persist<T>(
        _ operation: PersistenceOperation,
        _ body: () async throws -> T
    ) async throws -> T {
        do {
            return try await body()
        } catch let err as PersistenceError {
            throw err
        } catch {
            throw PersistenceError(operation: operation, underlying: error)
        }
    }
}

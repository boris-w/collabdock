import AppKit
import Foundation
import Observation
import CollabDockCore

public struct LocalRepoCandidate: Identifiable, Hashable, Sendable {
    public let path: String
    public let displayName: String
    public let repositoryFullName: String?
    public let lodyLocalProjectID: String?
    public let sourceLabel: String

    public var id: String { path }

    public init(
        path: String,
        displayName: String,
        repositoryFullName: String?,
        lodyLocalProjectID: String?,
        sourceLabel: String
    ) {
        self.path = path
        self.displayName = displayName
        self.repositoryFullName = repositoryFullName
        self.lodyLocalProjectID = lodyLocalProjectID
        self.sourceLabel = sourceLabel
    }
}

@MainActor
@Observable
public final class AppCoordinator {
    public var settings: AppSettings {
        didSet {
            if oldValue.myPRs != settings.myPRs {
                recomputeMyPRDerivedState()
            }
            let oldLodyWS = oldValue.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            let newLodyWS = settings.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            if oldLodyWS != newLodyWS {
                reconcileLodyCatalogForWorkspaceChange(from: oldLodyWS, to: newLodyWS)
            }
            guard !isPreviewMode else { return }
            persistSettings()
            if oldValue.launchAtLogin != settings.launchAtLogin {
                lastSystemNotice = systemIntegration.setLaunchAtLogin(settings.launchAtLogin)
            }
            if oldValue.appLanguage != settings.appLanguage {
                systemIntegration.applyInterfaceLanguage(settings.appLanguage.appleLanguagesOverride)
                needsRestartForLanguageChange = true
            }
            if oldValue.workspaceSearchRoots != settings.workspaceSearchRoots {
                refreshDiscoveredLocalRepos()
            }
            if oldValue.developerModeEnabled && !settings.developerModeEnabled {
                clearDemoItems()
                clearDemoUsageRuns()
            }
        }
    }
    public var items: [CollaborationItem] {
        didSet {
            recomputeItemDerivedState()
            guard !isPreviewMode else { return }
            syncRunningBlinkLoop()
        }
    }
    public var isMenuBarBlinking: Bool = false
    public var environment: EnvironmentSnapshot?
    public var isDetectingEnvironment: Bool = false
    public var isSyncing: Bool = false
    public var isPaused: Bool = false
    public var lastSyncAt: Date?
    public var lastSyncDiagnostic: String?
    public var lastSyncError: String?
    public var lastSystemNotice: String?
    public var needsRestartForLanguageChange: Bool = false
    public var latestRateLimit: RateLimitSnapshot?
    public var lastSyncWas304: Bool = false
    public var rateLimitedUntil: Date?
    public var effectivePollIntervalSeconds: Int = 60
    public var selectedTab: PopoverTab = .inbox
    public var selectedPlatformFilter: PlatformKind? = nil
    public var requestedDetailItemID: String? = nil
    public var requestedMyPRDetailID: String? = nil
    public var requestedSettingsTab: SettingsView.SettingsTab? = nil
    public var authoredPullRequests: [AuthoredPullRequest] = [] {
        didSet {
            recomputeMyPRDerivedState()
        }
    }
    private var cachedMyPRSections: [MyPRSection] = []
    private var cachedMyPRUnreadCount: Int = 0
    private var cachedCompletedAuthoredPullRequests: [AuthoredPullRequest] = []
    private var cachedMyPRRepositoryOptions: [String] = []
    private var cachedInboxItems: [CollaborationItem] = []
    private var cachedCompletedItems: [CollaborationItem] = []
    private var cachedActivePlatformsInInbox: [PlatformKind] = []
    private var cachedPendingConfirmationCount: Int = 0
    private var cachedRunningCount: Int = 0
    private var cachedDraftReadyCount: Int = 0
    public var availableModelsByEngine: [AgentEngine: [ModelOption]]
    public var lodyCatalog: LodyCatalogSnapshot?
    public var isRefreshingLodyCatalog: Bool = false
    public var ariesProviders: [AriesProvider] = []
    public var ariesError: String? = nil
    public var isCheckingAries: Bool = false
    public var discoveredLocalRepos: [LocalRepoCandidate] = []
    public var usageRuns: [ReviewUsageRun] = []
    public var isSyncingLodyUsage: Bool = false
    /// 内存中缓存已加载的 GitHub 头像，避免菜单栏弹窗反复开关时重新拉图闪烁
    public var githubAvatarImage: NSImage? = nil
    private var loadedAvatarURLString: String? = nil

    private let isPreviewMode: Bool
    private let autoStart: Bool
    private let settingsStore: any SettingsStoring
    private let detector: any EnvironmentDetecting
    private let connectorFactory: any ConnectorFactory
    private let backendFactory: any ExecutionBackendFactory
    private let ariesBackend: AriesBackend
    private let systemIntegration: any SystemIntegrating
    private let clock: any ClockProviding
    private let ruleEngine = TriggerRuleEngine()
    private var taskStore: (any TaskStore)?
    private var lifecycleTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var blinkTask: Task<Void, Never>?
    private var lodyMonitorTasks: [String: Task<Void, Never>] = [:]
    private var runRegistry = ExecutionRunRegistry()
    private var syncState = InboxSyncState()
    private(set) var refreshingPRIDs: Set<String> = []
    private var isReconcilingPRStates: Bool = false
    private var lastMyPRSyncAt: Date? = nil
    private var isSyncingMyPRs: Bool = false
    private var pendingLodyCatalogRefresh: Bool = false
    /// 正在发 DELETE 撤销中的 👀 键（`itemID|reactionID`），防止并发状态对齐重复发起删除
    private var inFlightReactionRemovalKeys: Set<String> = []
    /// 连续自动开始失败时的最近一次错误文案（相同错误连续出现只通知一次，中间成功过则重置）
    private var lastAutoStartFailureMessage: String? = nil

    public enum PopoverTab: String, CaseIterable, Identifiable {
        case inbox = "inbox"
        case myPRs = "myPRs"
        case completed = "completed"

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .inbox: return L("Inbox")
            case .myPRs: return L("My PRs")
            case .completed: return L("Done")
            }
        }
    }

    public func relaunchApp() {
        systemIntegration.relaunchApplication()
    }

    public init(
        previewMode: Bool = false,
        autoStart: Bool = true,
        settingsStore: any SettingsStoring = SettingsStore(),
        detector: any EnvironmentDetecting = EnvironmentDetector(),
        taskStore: (any TaskStore)? = nil,
        makeDefaultTaskStore: () throws -> any TaskStore = { try SQLiteTaskStore() },
        connectorFactory: (any ConnectorFactory)? = nil,
        backendFactory: any ExecutionBackendFactory = DefaultExecutionBackendFactory(),
        ariesBackend: AriesBackend = AriesBackend(),
        systemIntegration: (any SystemIntegrating)? = nil,
        clock: any ClockProviding = SystemClock()
    ) {
        self.isPreviewMode = previewMode
        self.autoStart = autoStart
        self.settingsStore = settingsStore
        self.detector = detector
        self.connectorFactory = connectorFactory ?? DefaultConnectorFactory(detector: detector)
        self.backendFactory = backendFactory
        self.ariesBackend = ariesBackend
        self.systemIntegration = systemIntegration ?? SystemIntegrationService.shared
        self.clock = clock
        self.availableModelsByEngine = Dictionary(
            uniqueKeysWithValues: AgentEngine.allCases.map { ($0, $0.defaultModels) }
        )

        if previewMode {
            self.settings = AppSettings()
            self.lodyCatalog = Self.makePreviewLodyCatalog()
            self.ariesProviders = Self.makePreviewAriesProviders()
            self.items = Self.makePreviewItems()
            self.authoredPullRequests = Self.makePreviewAuthoredPullRequests()
            self.usageRuns = Self.makePreviewUsageRuns()
            self.lastSyncAt = clock.now
            recomputeItemDerivedState()
            recomputeMyPRDerivedState()
            refreshDiscoveredLocalRepos()
        } else {
            let loadedSettings = settingsStore.load()
            self.settings = loadedSettings
            let loadedCatalog = settingsStore.loadLodyCatalogCache()
            let configuredWS = loadedSettings.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            if let loadedCatalog, !configuredWS.isEmpty, !loadedCatalog.matchesWorkspace(selector: configuredWS) {
                self.lodyCatalog = loadedCatalog.clearedForWorkspaceSwitch(to: configuredWS)
            } else {
                self.lodyCatalog = loadedCatalog
            }
            let initialInterval = max(60, loadedSettings.pollIntervalSeconds)
            self.effectivePollIntervalSeconds = initialInterval
            self.items = []
            self.syncState.effectivePollIntervalSeconds = initialInterval
            recomputeItemDerivedState()
            recomputeMyPRDerivedState()
            if let injectedStore = taskStore {
                self.taskStore = injectedStore
            } else {
                do {
                    self.taskStore = try makeDefaultTaskStore()
                } catch {
                    self.taskStore = nil
                    self.lastSystemNotice = L("Failed to open local database (data will not persist for this run): %@", error.localizedDescription)
                }
            }
            if autoStart {
                refreshDiscoveredLocalRepos()
            }
            self.systemIntegration.configureNotificationsIfAvailable()
            self.systemIntegration.onNotificationSelectedItem = { [weak self] itemID in
                guard let self else { return }
                if self.authoredPullRequests.contains(where: { $0.id == itemID }) {
                    self.requestedDetailItemID = nil
                    self.openMyPRDetail(id: itemID)
                } else if self.items.contains(where: { $0.id == itemID && $0.status.isInboxActive }) {
                    self.requestedMyPRDetailID = nil
                    self.selectedTab = .inbox
                    self.requestedDetailItemID = itemID
                } else {
                    self.requestedDetailItemID = nil
                    self.requestedMyPRDetailID = nil
                }
                self.systemIntegration.showMenuBarPanel()
            }
            if let service = self.systemIntegration as? SystemIntegrationService {
                service.onNotificationMarkRead = { [weak self] itemID in
                    self?.markMyPRRead(id: itemID)
                }
            }
            self.systemIntegration.onNotificationAction = { [weak self] itemID, action in
                guard let self else { return }
                switch action {
                case .stop:
                    self.cancelRunningItem(id: itemID)
                case .openLody:
                    if let item = self.items.first(where: { $0.id == itemID }) {
                        self.openHandoff(for: item)
                    }
                }
            }
            if autoStart {
                startLifecycle()
            }
        }
    }

    public func startLifecycle() {
        lifecycleTask?.cancel()
        lifecycleTask = Task {
            await loadPersistedItems()
            await refreshEnvironment()
            resumeActiveLodyMonitors()
            await syncNow()
            startPollingLoop()
        }
    }

    public func stopLifecycle() {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        pollingTask?.cancel()
        pollingTask = nil
        blinkTask?.cancel()
        blinkTask = nil
        isMenuBarBlinking = false
        for task in lodyMonitorTasks.values {
            task.cancel()
        }
        lodyMonitorTasks.removeAll()
    }

    public func loadPersistedItems() async {
        guard let store = taskStore else { return }
        do {
            let persisted = try await store.loadAllItems()
            // 若上次退出时有任务停留在 running/preparing，恢复为可重新确认状态
            self.items = persisted.map { item in
                var copy = item
                if copy.status == .preparing || copy.status == .running || copy.status == .publishing {
                    copy.status = .pendingConfirmation
                    copy.progressMessage = nil
                }
                return copy
            }
        } catch {
            reportPersistenceFailure(error, operation: .loadAllItems)
        }
        do {
            self.usageRuns = try await store.loadAllUsageRuns()
        } catch {
            reportPersistenceFailure(error, operation: .loadAllUsageRuns)
        }
        do {
            self.authoredPullRequests = try await store.loadAllAuthoredPullRequests()
        } catch {
            reportPersistenceFailure(error, operation: .loadAllAuthoredPullRequests)
        }
    }

    private func reportPersistenceFailure(_ error: any Error, operation: PersistenceOperation) {
        if let persistenceError = error as? PersistenceError {
            lastSystemNotice = persistenceError.localizedDescription
        } else {
            lastSystemNotice = PersistenceError(operation: operation, underlying: error).localizedDescription
        }
    }

    private func persistItem(_ item: CollaborationItem) async {
        guard let store = taskStore else { return }
        do {
            try await store.upsertItem(item)
        } catch {
            reportPersistenceFailure(error, operation: .upsertItem)
        }
    }

    private func deletePersistedItem(id: String) async {
        guard let store = taskStore else { return }
        do {
            try await store.deleteItem(id: id)
        } catch {
            reportPersistenceFailure(error, operation: .deleteItem)
        }
    }

    private func persistUsageRun(_ run: ReviewUsageRun) async {
        guard let store = taskStore else { return }
        do {
            try await store.upsertUsageRun(run)
        } catch {
            reportPersistenceFailure(error, operation: .upsertUsageRun)
        }
    }

    private func persistAuthoredPullRequest(_ pullRequest: AuthoredPullRequest) async {
        guard let store = taskStore else { return }
        do {
            try await store.upsertAuthoredPullRequest(pullRequest)
        } catch {
            reportPersistenceFailure(error, operation: .upsertAuthoredPullRequest)
        }
    }

    private func deletePersistedAuthoredPullRequest(id: String) async {
        guard let store = taskStore else { return }
        do {
            try await store.deleteAuthoredPullRequest(id: id)
        } catch {
            reportPersistenceFailure(error, operation: .deleteAuthoredPullRequest)
        }
    }

    // MARK: - 「我的 PR」状态与交互（第一期只做感知，关联 PR #31）

    public var myPRSections: [MyPRSection] {
        cachedMyPRSections
    }

    public var myPRUnreadCount: Int {
        cachedMyPRUnreadCount
    }

    public var completedAuthoredPullRequests: [AuthoredPullRequest] {
        cachedCompletedAuthoredPullRequests
    }

    public var myPRRepositoryOptions: [String] {
        cachedMyPRRepositoryOptions
    }

    private func recomputeMyPRDerivedState() {
        let myPRSettings = settings.myPRs
        let nextSections = MyPRGrouping.sections(authoredPullRequests, settings: myPRSettings)
        let nextUnreadCount: Int
        if myPRSettings.isEnabled {
            nextUnreadCount = nextSections.reduce(0) { partial, section in
                partial + section.pullRequests.reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
            }
        } else {
            nextUnreadCount = 0
        }
        let nextCompleted = authoredPullRequests
            .filter { $0.archivedAt != nil || $0.state != .open }
            .sorted { lhs, rhs in
                let d1 = lhs.archivedAt ?? .distantPast
                let d2 = rhs.archivedAt ?? .distantPast
                if d1 != d2 { return d1 > d2 }
                return lhs.updatedAt > rhs.updatedAt
            }
        var seenRepos: [String: String] = [:]
        for pr in authoredPullRequests {
            let trimmed = pr.repository.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seenRepos[key] == nil {
                seenRepos[key] = trimmed
            }
        }
        for repo in myPRSettings.repositories {
            let trimmed = repo.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seenRepos[key] == nil {
                seenRepos[key] = trimmed
            }
        }
        let nextRepoOptions = seenRepos.values.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }

        if cachedMyPRSections != nextSections { cachedMyPRSections = nextSections }
        if cachedMyPRUnreadCount != nextUnreadCount { cachedMyPRUnreadCount = nextUnreadCount }
        if cachedCompletedAuthoredPullRequests != nextCompleted { cachedCompletedAuthoredPullRequests = nextCompleted }
        if cachedMyPRRepositoryOptions != nextRepoOptions { cachedMyPRRepositoryOptions = nextRepoOptions }
    }

    public func markMyPRRead(id: String) {
        guard let idx = authoredPullRequests.firstIndex(where: { $0.id == id }) else { return }
        guard authoredPullRequests[idx].isUnread else { return }
        authoredPullRequests[idx].markRead()
        let updated = authoredPullRequests[idx]
        if !isPreviewMode {
            Task {
                await self.persistAuthoredPullRequest(updated)
            }
        }
    }

    public func openMyPRDetail(id: String) {
        markMyPRRead(id: id)
        selectedTab = .myPRs
        requestedMyPRDetailID = id
    }

    public func openMyPRInGitHub(id: String) {
        markMyPRRead(id: id)
        guard let pr = authoredPullRequests.first(where: { $0.id == id }) else { return }
        systemIntegration.openExternalURL(pr.url)
    }

    public func deleteAuthoredPullRequest(id: String) {
        authoredPullRequests.removeAll { $0.id == id }
        if !isPreviewMode {
            Task {
                await self.deletePersistedAuthoredPullRequest(id: id)
            }
        }
    }

    // MARK: - 用量统计采集与 Lody 异步回补（关联 ITER-014）

    func usageReport(for range: UsageTimeRange) -> UsageSummaryReport {
        UsageAggregator.aggregate(runs: usageRuns, range: range)
    }

    func recordUsageRun(
        item: CollaborationItem,
        plan: ExecutionPlan,
        engine: AgentEngine,
        model: String,
        effort: ReasoningEffort,
        sessionID: String?,
        usage: AgentUsageMetrics?,
        durationSeconds: Double,
        isCouncilSecondary: Bool = false,
        succeeded: Bool = true
    ) {
        let lodyAgentName: String? = (engine == .lody)
            ? lodyAgentConfigDisplayName(for: plan.lodyAgentConfig ?? settings.lodyConfig.defaultAgentConfig)
            : nil
        let effectiveUsage = usage ?? AgentUsageMetrics(
            durationSeconds: durationSeconds,
            metricKind: (engine == .lody || engine == .aries) ? .pendingSync : .exact
        )
        let recordedAriesEffort: String? = (engine == .aries)
            ? Self.normalizedEffort(plan.ariesEffort)
            : nil
        let run = ReviewUsageRun(
            itemID: item.id,
            platform: item.platform,
            scope: item.scope,
            externalRef: item.externalRef,
            title: item.title,
            reviewRound: item.reviewRound,
            continuityMode: plan.continuityMode,
            engine: engine,
            lodyAgentName: lodyAgentName,
            model: model,
            effort: effort,
            ariesEffort: recordedAriesEffort,
            sessionID: sessionID,
            isCouncilSecondary: isCouncilSecondary,
            usage: effectiveUsage,
            succeeded: succeeded,
            createdAt: clock.now,
            syncedAt: effectiveUsage.metricKind == .exact ? clock.now : nil
        )
        usageRuns.insert(run, at: 0)
        if !isPreviewMode && !item.id.hasPrefix("demo-") {
            Task { await self.persistUsageRun(run) }
        }
    }

    public func syncPendingLodyUsage() async {
        guard !isPreviewMode, !isSyncingLodyUsage else { return }

        let lodyProbe = environment?.engines[.lody]
        let lodyReady = lodyProbe?.isInstalled == true
        let candidates = usageRuns
            .filter { run in
                guard !run.id.hasPrefix("demo-usage-"),
                      run.syncedAt == nil,
                      run.sessionID?.isEmpty == false else {
                    return false
                }
                if run.engine == .lody { return lodyReady }
                return run.engine == .aries
            }
            .sorted { $0.createdAt < $1.createdAt }
            .prefix(10)
        guard !candidates.isEmpty else { return }

        isSyncingLodyUsage = true
        defer { isSyncingLodyUsage = false }

        let ws = settings.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPATH = environment?.resolvedPATH

        for run in candidates {
            guard let sid = run.sessionID else { continue }
            let snap: EnvironmentDetector.LodySessionUsageSnapshot?
            if run.engine == .aries {
                snap = try? await ariesBackend.client.snapshot(sid)
            } else if let lodyProbe, lodyReady {
                snap = await detector.fetchLodySessionUsage(
                    lodyProbe: lodyProbe,
                    sessionID: sid,
                    workspace: ws.isEmpty ? nil : ws,
                    resolvedPATH: resolvedPATH
                )
            } else {
                snap = nil
            }
            if let snap, let idx = usageRuns.firstIndex(where: { $0.id == run.id }) {
                await applyLodySnapshot(snap, toRunAt: idx)
            }
        }
    }

    private func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                var sleepSecs = max(60, max(self.settings.pollIntervalSeconds, self.effectivePollIntervalSeconds))
                if let until = self.rateLimitedUntil {
                    let wait = Int(ceil(until.timeIntervalSince(self.clock.now)))
                    if wait > sleepSecs {
                        sleepSecs = wait
                    }
                }
                try? await Task.sleep(for: .seconds(sleepSecs))
                if Task.isCancelled { return }
                if !self.isPaused {
                    await self.syncNow(manual: false)
                }
            }
        }
    }

    // MARK: - Computed State

    public var activePlatformsInInbox: [PlatformKind] {
        cachedActivePlatformsInInbox
    }

    public var inboxItems: [CollaborationItem] {
        cachedInboxItems
    }

    public var filteredInboxItems: [CollaborationItem] {
        guard let filter = selectedPlatformFilter else { return cachedInboxItems }
        return cachedInboxItems.filter { $0.platform == filter }
    }

    public var completedItems: [CollaborationItem] {
        cachedCompletedItems
    }

    public var pendingConfirmationCount: Int {
        cachedPendingConfirmationCount
    }

    public var runningCount: Int {
        cachedRunningCount
    }

    public var draftReadyCount: Int {
        cachedDraftReadyCount
    }

    private func recomputeItemDerivedState() {
        var nextInbox: [CollaborationItem] = []
        var nextCompleted: [CollaborationItem] = []
        var seenPlatforms: Set<PlatformKind> = []
        var nextPlatforms: [PlatformKind] = []
        var nextPending = 0
        var nextRunning = 0
        var nextDraftReady = 0

        for item in items {
            if item.status.isInboxActive {
                nextInbox.append(item)
                if seenPlatforms.insert(item.platform).inserted {
                    nextPlatforms.append(item.platform)
                }
            } else if item.completionReason != .superseded {
                nextCompleted.append(item)
            }
            switch item.status {
            case .pendingConfirmation:
                nextPending += 1
            case .preparing, .running, .publishing:
                nextRunning += 1
            case .draftReady:
                if item.remoteSessionStatus == .running {
                    nextRunning += 1
                } else {
                    nextDraftReady += 1
                }
            case .completed, .failed, .dismissed:
                break
            }
        }

        if cachedInboxItems != nextInbox { cachedInboxItems = nextInbox }
        if cachedCompletedItems != nextCompleted { cachedCompletedItems = nextCompleted }
        if cachedActivePlatformsInInbox != nextPlatforms { cachedActivePlatformsInInbox = nextPlatforms }
        if cachedPendingConfirmationCount != nextPending { cachedPendingConfirmationCount = nextPending }
        if cachedRunningCount != nextRunning { cachedRunningCount = nextRunning }
        if cachedDraftReadyCount != nextDraftReady { cachedDraftReadyCount = nextDraftReady }
    }

    private func syncRunningBlinkLoop() {
        guard autoStart else { return }
        let shouldBlink = runningCount > 0
        if shouldBlink {
            guard blinkTask == nil else { return }
            blinkTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(2500))
                    guard !Task.isCancelled, let self, self.runningCount > 0 else { break }
                    self.isMenuBarBlinking = true
                    try? await Task.sleep(for: .milliseconds(160))
                    guard !Task.isCancelled else { break }
                    self.isMenuBarBlinking = false
                }
                self?.isMenuBarBlinking = false
                self?.blinkTask = nil
            }
        } else {
            blinkTask?.cancel()
            blinkTask = nil
            if isMenuBarBlinking {
                isMenuBarBlinking = false
            }
        }
    }

    var hasDemoItems: Bool {
        items.contains { $0.id.hasPrefix("demo-") }
    }

    var hasDemoUsageRuns: Bool {
        usageRuns.contains { $0.id.hasPrefix("demo-usage-") }
    }

    var resolvedGitHubUsername: String {
        if let configured = settings.connectors.first(where: { $0.platform == .github })?.accountHandle,
           !configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return configured.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return environment?.githubAuth.username ?? ""
    }

    /// GitHub 展示别名（如 `Alex`）；若与 login 相同或未设置则返回 nil
    var resolvedGitHubDisplayName: String? {
        guard let name = environment?.githubAuth.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return nil
        }
        if name.lowercased() == resolvedGitHubUsername.lowercased() {
            return nil
        }
        return name
    }

    var resolvedGitHubAvatarURL: URL? {
        if let raw = environment?.githubAuth.avatarURL, !raw.isEmpty, let url = URL(string: raw) {
            return url
        }
        let user = resolvedGitHubUsername
        if !user.isEmpty {
            return URL(string: "https://github.com/\(user).png?size=80")
        }
        return nil
    }

    func loadGitHubAvatarIfNeeded() {
        guard !isPreviewMode, let url = resolvedGitHubAvatarURL else { return }
        let key = url.absoluteString
        guard loadedAvatarURLString != key || githubAvatarImage == nil else { return }
        loadedAvatarURLString = key
        Task { [weak self] in
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let img = NSImage(data: data) {
                self?.githubAvatarImage = img
            }
        }
    }

    func isEngineInstalled(_ engine: AgentEngine) -> Bool {
        guard let environment else { return true }
        return environment.isEngineReady(engine)
    }

    // MARK: - Environment & Live GitHub Sync

    public func refreshEnvironment() async {
        guard !isDetectingEnvironment else { return }
        isDetectingEnvironment = true
        defer { isDetectingEnvironment = false }

        let snapshot = await detector.detectAll(customPaths: settings.customExecutablePaths)
        self.environment = snapshot

        if let detectedUser = snapshot.githubAuth.username,
           let idx = settings.connectors.firstIndex(where: { $0.platform == .github }),
           settings.connectors[idx].accountHandle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settings.connectors[idx].accountHandle = detectedUser
        }
        loadGitHubAvatarIfNeeded()

        // Lody 目录与本地 Aries 就绪 provider 独立异步探测，不阻塞首屏 GitHub / 本地 CLI 状态就绪
        if snapshot.engines[.lody]?.isInstalled == true {
            Task { [weak self] in
                await self?.refreshLodyCatalog()
            }
        }
        if !isPreviewMode {
            Task { [weak self] in
                await self?.refreshAriesProviders()
            }
        }
    }

    // MARK: - 本地 Aries 服务就绪 Provider 与动态模型目录

    public func refreshAriesProviders() async {
        guard !isPreviewMode, !isCheckingAries else { return }
        isCheckingAries = true
        defer { isCheckingAries = false }

        do {
            let providers = try await ariesBackend.client.providers()
            self.ariesProviders = providers
            self.ariesError = providers.isEmpty ? AriesError.noProvider.localizedDescription : nil
        } catch {
            self.ariesProviders = []
            self.ariesError = error.localizedDescription
        }
    }

    public func resolvedAriesProviderID(_ raw: String? = nil) -> String {
        let preferred = (raw ?? settings.ariesProvider).trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty {
            if let matched = ariesProviders.first(where: { $0.id.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return matched.id
            }
            // Never silently substitute another provider when the user explicitly configured one.
            return preferred
        }
        if let codex = ariesProviders.first(where: { $0.id.caseInsensitiveCompare("codex") == .orderedSame }) {
            return codex.id
        }
        return ariesProviders.first?.id ?? "codex"
    }

    public func ariesThinkingOptions(provider providerID: String, model modelID: String) -> [AriesThinkingOption] {
        let trimmedProvider = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedProvider.isEmpty,
              let matched = ariesProviders.first(where: { $0.id.caseInsensitiveCompare(trimmedProvider) == .orderedSame }) else {
            return []
        }
        return matched.thinkingOptions(for: modelID)
    }

    public func ariesDefaultThinkingOptionLabel(provider providerID: String, model modelID: String) -> String? {
        let trimmedProvider = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedProvider.isEmpty,
              let matched = ariesProviders.first(where: { $0.id.caseInsensitiveCompare(trimmedProvider) == .orderedSame }),
              let defaultID = matched.defaultThinkingOptionID(for: modelID) else {
            return nil
        }
        return matched.thinkingOptions(for: modelID).first(where: { $0.id == defaultID })?.label ?? defaultID
    }

    public func ariesThinkingOptionDisplayName(
        provider providerID: String,
        model modelID: String,
        effort effortID: String?
    ) -> String {
        guard let trimmed = effortID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            if let defaultLabel = ariesDefaultThinkingOptionLabel(provider: providerID, model: modelID) {
                return L("Follow Default (%@)", defaultLabel)
            }
            return L("Follow Aries Default")
        }
        if let matched = ariesThinkingOptions(provider: providerID, model: modelID).first(where: { $0.id == trimmed }) {
            return matched.label
        }
        if !ariesProviders.isEmpty {
            return L("%@ (Unavailable)", trimmed)
        }
        return trimmed
    }

    public func isAriesSelectionAvailable(
        provider providerID: String,
        model modelID: String,
        effort effortID: String? = nil
    ) -> Bool {
        let trimmedProvider = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedProvider.isEmpty,
              let matched = ariesProviders.first(where: { $0.id.caseInsensitiveCompare(trimmedProvider) == .orderedSame }) else {
            return false
        }
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelValid = trimmedModel.isEmpty
            || trimmedModel.lowercased() == "default"
            || matched.models.contains(where: { $0.id == trimmedModel })
        guard modelValid else { return false }

        if let trimmedEffort = effortID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedEffort.isEmpty {
            let targetModelKey = (trimmedModel.isEmpty || trimmedModel.lowercased() == "default") ? "default" : trimmedModel
            return matched.thinkingOptions(for: targetModelKey).contains(where: { $0.id == trimmedEffort })
        }
        return true
    }

    public func isAriesEffortOnlyUnavailable(
        provider providerID: String,
        model modelID: String,
        effort effortID: String?
    ) -> Bool {
        guard let trimmedEffort = effortID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedEffort.isEmpty else {
            return false
        }
        return isAriesSelectionAvailable(provider: providerID, model: modelID, effort: nil)
            && !isAriesSelectionAvailable(provider: providerID, model: modelID, effort: trimmedEffort)
    }

    public func ariesProviderDisplayName(for providerID: String) -> String {
        let trimmed = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Codex" }
        if let matched = ariesProviders.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return matched.name
        }
        return trimmed
    }

    public func modelsForAries(provider providerID: String) -> [ModelOption] {
        let defaultOption = ModelOption(id: "default", displayName: L("Follow Default Model"))
        let trimmed = providerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let matched = ariesProviders.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return [defaultOption]
        }
        var seen: Set<String> = ["default"]
        var result: [ModelOption] = [defaultOption]
        for model in matched.models where seen.insert(model.id).inserted {
            result.append(model)
        }
        return result
    }

    public func openAriesApp() {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.aries.app") {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        if let url = URL(string: "aries://") {
            NSWorkspace.shared.open(url)
        }
    }

    private func reconcileLodyCatalogForWorkspaceChange(from oldWorkspace: String, to newWorkspace: String) {
        guard let current = lodyCatalog else { return }
        if !newWorkspace.isEmpty {
            if !current.matchesWorkspace(selector: newWorkspace) {
                self.lodyCatalog = current.clearedForWorkspaceSwitch(to: newWorkspace)
            }
        } else if !oldWorkspace.isEmpty {
            if current.workspaces.count == 1, let only = current.workspaces.first,
               current.matchesWorkspace(selector: only.id) { return }
            // 跟随默认工作区时，重启无法再从设置推断原来的显式选择。
            let cleared = current.clearedForWorkspaceSwitch(to: nil)
            self.lodyCatalog = cleared
            if !isPreviewMode { settingsStore.saveLodyCatalogCache(cleared) }
        }
    }

    public func refreshLodyCatalog() async {
        guard !isPreviewMode else { return }
        if isRefreshingLodyCatalog {
            pendingLodyCatalogRefresh = true
            return
        }
        guard let lodyProbe = environment?.engines[.lody], lodyProbe.isInstalled else { return }
        isRefreshingLodyCatalog = true
        defer { isRefreshingLodyCatalog = false }

        repeat {
            pendingLodyCatalogRefresh = false
            let requestedWS = settings.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            let catalog = await detector.fetchLodyCatalog(
                lodyProbe: lodyProbe,
                workspace: requestedWS.isEmpty ? nil : requestedWS,
                resolvedPATH: environment?.resolvedPATH
            )

            let activeWS = settings.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            if activeWS != requestedWS {
                // 刷新期间用户切换了目标工作区：忽略旧工作区结果并按新工作区重拉，绝不串用旧目录
                pendingLodyCatalogRefresh = true
                continue
            }

            guard let catalog else { continue }
            // 插件可能返回了别的工作区的结果。确认冲突时跳过整个快照，避免迁移到错误的 Agent。
            let knownWorkspaces = lodyCatalog?.workspaces ?? []
            if !requestedWS.isEmpty, catalog.workspaceID != nil,
               !catalog.matchesWorkspace(selector: requestedWS, knownWorkspaces: knownWorkspaces),
               (catalog.workspaces + knownWorkspaces).contains(where: { $0.matches(selector: requestedWS) }) {
                continue
            }

            let merged = LodyCatalogSnapshot.mergingRefresh(
                previous: self.lodyCatalog,
                incoming: catalog,
                requestedWorkspace: requestedWS.isEmpty ? nil : requestedWS
            )
            self.lodyCatalog = merged
            settingsStore.saveLodyCatalogCache(merged)
            refreshDiscoveredLocalRepos()

            // 仅在本次刷新实际拿到非空 Agent 列表时才做旧版别名迁移；局部失败或空结果绝不改写用户偏好
            if !catalog.agentConfigs.isEmpty {
                let currentSelector = settings.lodyConfig.defaultAgentConfig
                if currentSelector != "default",
                   let matched = merged.matchAgentConfig(selector: currentSelector),
                   matched.id != currentSelector {
                    if let savedModel = settings.lodyConfig.defaultModelByAgentConfig[currentSelector],
                       settings.lodyConfig.defaultModelByAgentConfig[matched.id] == nil {
                        settings.lodyConfig.defaultModelByAgentConfig[matched.id] = savedModel
                    }
                    if let savedMode = settings.lodyConfig.defaultModeByAgentConfig[currentSelector],
                       settings.lodyConfig.defaultModeByAgentConfig[matched.id] == nil {
                        settings.lodyConfig.defaultModeByAgentConfig[matched.id] = savedMode
                    }
                    settings.lodyConfig.defaultAgentConfig = matched.id
                }
            }
        } while pendingLodyCatalogRefresh
    }

    // MARK: - 仓库 -> 本地目录映射与发现（ITER-012）

    func refreshDiscoveredLocalRepos() {
        var result: [LocalRepoCandidate] = []
        var seenPaths: Set<String> = []

        if let projects = lodyCatalog?.localProjects {
            for proj in projects {
                let normalized = URL(fileURLWithPath: (proj.rootPath as NSString).expandingTildeInPath).standardizedFileURL.path
                guard !seenPaths.contains(normalized) else { continue }
                seenPaths.insert(normalized)
                result.append(
                    LocalRepoCandidate(
                        path: normalized,
                        displayName: proj.name,
                        repositoryFullName: proj.repositoryFullName?.lowercased(),
                        lodyLocalProjectID: proj.id,
                        sourceLabel: L("From Lody")
                    )
                )
            }
        }

        if !isPreviewMode {
            let scanned = RepoScanner().scanRepositories(in: settings.workspaceSearchRoots)
            for (repoName, url) in scanned.sorted(by: { $0.key < $1.key }) {
                let normalized = url.standardizedFileURL.path
                guard !seenPaths.contains(normalized) else { continue }
                seenPaths.insert(normalized)
                result.append(
                    LocalRepoCandidate(
                        path: normalized,
                        displayName: url.lastPathComponent,
                        repositoryFullName: repoName.lowercased(),
                        lodyLocalProjectID: nil,
                        sourceLabel: L("Workspace scan")
                    )
                )
            }
        }

        self.discoveredLocalRepos = result
    }

    struct RepositoryMappingRow: Identifiable, Hashable {
        let repository: String
        let resolvedPath: String?
        let isOverridden: Bool
        let candidates: [LocalRepoCandidate]

        var id: String { repository }
    }

    var knownRepositoryMappings: [RepositoryMappingRow] {
        var allRepos: Set<String> = Set(settings.repositoryDirectoryOverrides.keys.map { $0.lowercased() })
        for item in discoveredLocalRepos {
            if let repo = item.repositoryFullName, !repo.isEmpty {
                allRepos.insert(repo.lowercased())
            }
        }
        return allRepos.sorted().map { repo in
            let matches = localRepoCandidates(forRepository: repo)
            let overridePath = settings.repositoryDirectoryOverrides[repo]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isOverridden = (overridePath?.isEmpty == false)
            let resolved = isOverridden ? overridePath : matches.first?.path
            return RepositoryMappingRow(
                repository: repo,
                resolvedPath: resolved,
                isOverridden: isOverridden,
                candidates: matches
            )
        }
    }

    func localRepoCandidates(forRepository repo: String?) -> [LocalRepoCandidate] {
        guard let raw = repo?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return discoveredLocalRepos
        }
        let target = raw.lowercased()
        let shortName = target.split(separator: "/").last.map(String.init) ?? target
        let exact = discoveredLocalRepos.filter { $0.repositoryFullName?.lowercased() == target }
        if !exact.isEmpty {
            return exact
        }
        return discoveredLocalRepos.filter { $0.displayName.lowercased() == shortName }
    }

    func resolvedDirectoryInfo(
        forRepository repo: String?,
        override: String? = nil
    ) -> (path: String?, displayName: String, lodyProjectID: String?) {
        let explicit = override?.trimmingCharacters(in: .whitespacesAndNewlines)
        let repoKey = repo?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pinned = repoKey.flatMap { settings.repositoryDirectoryOverrides[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }

        let chosenPath: String?
        if let explicit, !explicit.isEmpty {
            chosenPath = explicit
        } else if let pinned, !pinned.isEmpty {
            chosenPath = pinned
        } else {
            chosenPath = localRepoCandidates(forRepository: repo).first?.path
        }

        guard let chosenPath else {
            return (nil, L("Auto shallow clone"), nil)
        }
        let normalized = URL(fileURLWithPath: (chosenPath as NSString).expandingTildeInPath).standardizedFileURL.path
        if let matched = discoveredLocalRepos.first(where: { $0.path == normalized }) {
            return (normalized, matched.displayName, matched.lodyLocalProjectID)
        }
        let folderName = URL(fileURLWithPath: normalized).lastPathComponent
        return (normalized, folderName.isEmpty ? normalized : folderName, nil)
    }

    func setRepositoryDirectoryOverride(repository: String, path: String?) {
        let key = repository.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
            settings.repositoryDirectoryOverrides[key] = normalized
        } else {
            settings.repositoryDirectoryOverrides.removeValue(forKey: key)
        }
    }

    // MARK: - Lody.ai Agent Config & Model Resolution (ITER-009)

    var lodyAgentConfigOptions: [LodyAgentConfigOption] {
        if let discovered = lodyCatalog?.agentConfigs, !discovered.isEmpty {
            return discovered
        }
        return LodyAgentConfigOption.fallbackPresets
    }

    func lodyAgentConfigDisplayName(for selector: String) -> String {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "default" {
            return L("Workspace Default Agent")
        }
        if let matched = lodyCatalog?.matchAgentConfig(selector: trimmed) {
            return matched.name
        }
        if let preset = LodyAgentConfigOption.fallbackPresets.first(where: {
            $0.id.lowercased() == trimmed.lowercased() || $0.name.lowercased() == trimmed.lowercased()
        }) {
            return preset.name
        }
        return trimmed
    }

    func modelsForLody(agentConfig selector: String) -> [ModelOption] {
        LodyCatalogSnapshot.resolveModels(
            forAgentConfig: selector,
            catalog: lodyCatalog,
            fallbackByEngine: availableModelsByEngine
        )
    }

    func preferredLodyModel(forAgentConfig selector: String) -> String {
        let options = modelsForLody(agentConfig: selector)
        let normalizedKey = lodyCatalog?.matchAgentConfig(selector: selector)?.id ?? selector
        if let saved = settings.lodyConfig.defaultModelByAgentConfig[normalizedKey]
            ?? settings.lodyConfig.defaultModelByAgentConfig[selector],
           options.contains(where: { $0.id == saved }) {
            return saved
        }
        return options.first?.id ?? "default"
    }

    func setPreferredLodyModel(_ modelID: String, forAgentConfig selector: String) {
        let normalizedKey = lodyCatalog?.matchAgentConfig(selector: selector)?.id ?? selector
        settings.lodyConfig.defaultModelByAgentConfig[normalizedKey] = modelID
    }

    func modesForLody(agentConfig selector: String) -> [AgentModeOption] {
        LodyCatalogSnapshot.resolveModes(forAgentConfig: selector, catalog: lodyCatalog)
    }

    /// 返回某个 Lody Agent 的可选模式列表：第一项恒为「跟随 Agent 默认」（`__agent_default__`），后接该 agent 目录中的模式（去重）。
    public func lodyModeOptions(forAgentConfig selector: String) -> [AgentModeOption] {
        let defaultOption = AgentModeOption(
            id: "__agent_default__",
            displayName: L("Follow Agent Default")
        )
        let catalogModes = modesForLody(agentConfig: selector)
        var seen: Set<String> = [defaultOption.id]
        var result: [AgentModeOption] = [defaultOption]
        for mode in catalogModes where seen.insert(mode.id).inserted {
            result.append(mode)
        }
        return result
    }

    /// 返回指定执行计划对应的 Lody 模式可选项：续聊原会话用上一轮 agent，新会话用 `plan.lodyAgentConfig ?? 默认 agent`。
    public func lodyModeOptions(for plan: ExecutionPlan) -> [AgentModeOption] {
        let isContinuingSameLody = plan.continuityMode == .continueSessionIncremental
            && plan.previousReview?.engine == .lody
            && plan.previousReview?.canContinueSameSession == true
        let effectiveAgent: String
        if isContinuingSameLody {
            if let explicit = Self.nonDefaultSelector(plan.lodyAgentConfig) {
                effectiveAgent = explicit
            } else if let prev = plan.previousReview,
                      let resolved = resolvedContinuedSessionTarget(for: prev).agentConfig {
                effectiveAgent = resolved
            } else {
                effectiveAgent = "default"
            }
        } else {
            effectiveAgent = plan.lodyAgentConfig ?? settings.lodyConfig.defaultAgentConfig
        }
        return lodyModeOptions(forAgentConfig: effectiveAgent)
    }

    public func preferredLodyMode(forAgentConfig selector: String) -> String {
        let options = modesForLody(agentConfig: selector)
        let matched = lodyCatalog?.matchAgentConfig(selector: selector)
        let normalizedKey = matched?.id ?? selector
        if let saved = settings.lodyConfig.defaultModeByAgentConfig[normalizedKey]
            ?? settings.lodyConfig.defaultModeByAgentConfig[selector],
           saved == "__agent_default__" || options.contains(where: { $0.id == saved }) {
            return saved
        }
        return "__agent_default__"
    }

    func setPreferredLodyMode(_ modeID: String, forAgentConfig selector: String) {
        let normalizedKey = lodyCatalog?.matchAgentConfig(selector: selector)?.id ?? selector
        settings.lodyConfig.defaultModeByAgentConfig[normalizedKey] = modeID
    }

    var resolvedLodyWorkspaceForDeepLink: String {
        let configured = settings.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty {
            return configured
        }
        return lodyCatalog?.workspaceID ?? ""
    }

    /// 菜单栏弹窗打开时触发：距上次 Search 对齐超过 60 秒则自动执行一次带对齐的同步（仍遵守限流退避），并同步「我的 PR」与 PR 状态对齐
    public func popoverDidOpen() async {
        guard !isPreviewMode else { return }
        let now = clock.now
        let needsSearchSync = syncState.lastReconcileAt == nil
            || now.timeIntervalSince(syncState.lastReconcileAt!) >= 60
        if needsSearchSync {
            await performSync(manual: false, reconcileIntervalSeconds: 60)
        } else {
            await reconcileInboxGitHubPRStates(force: false)
            await syncMyPRsIfNeeded(force: false, minIntervalSeconds: 60)
        }
    }

    public func syncNow(manual: Bool = false) async {
        await performSync(manual: manual, reconcileIntervalSeconds: 180)
    }

    private func performSync(manual: Bool, reconcileIntervalSeconds: TimeInterval) async {
        guard !isPreviewMode, !isSyncing else { return }
        guard settings.connectors.contains(where: { $0.platform == .github && $0.isEnabled }) else {
            return
        }
        guard let store = taskStore else {
            lastSyncError = L("Local database unavailable; cannot sync inbox")
            return
        }

        isSyncing = true
        if lastSyncError != nil {
            lastSyncError = nil
        }
        defer {
            isSyncing = false
            lastSyncAt = clock.now
        }

        // Set isSyncing before the first suspension, including the manual auth check.
        if manual && environment?.githubAuth.hasNotificationsScope == false {
            await refreshEnvironment()
        }

        let rules = settings.effectiveRules(for: .github)
        let connectorContext = ConnectorBuildContext(
            platform: .github,
            rules: rules,
            environment: environment
        )
        guard let source = connectorFactory.makeSource(context: connectorContext) else {
            return
        }

        let syncService = InboxSyncService(
            source: source,
            prStatusQuery: connectorFactory.makePRStatusQuery(context: connectorContext),
            prFetcher: connectorFactory.makePRFetcher(context: connectorContext),
            store: store,
            ruleEngine: ruleEngine,
            clock: clock
        )

        do {
            let result = try await syncService.sync(
                InboxSyncRequest(
                    manual: manual,
                    existingItems: items,
                    rules: rules,
                    currentHandle: resolvedGitHubUsername,
                    autoCompleteApprovedOrClosedPRs: false,
                    previousState: syncState,
                    reconcileIntervalSeconds: reconcileIntervalSeconds
                ),
                updatePendingPR: { original, refreshed in
                    try await self.applyPRRefresh(original: original, refreshed: refreshed, store: store)
                }
            )
            syncState = result.state
            if rateLimitedUntil != result.state.rateLimitedUntil {
                rateLimitedUntil = result.state.rateLimitedUntil
            }
            if effectivePollIntervalSeconds != result.state.effectivePollIntervalSeconds {
                effectivePollIntervalSeconds = result.state.effectivePollIntervalSeconds
            }

            if result.backoff.wasSkippedDueToBackoff {
                return
            }
            if result.backoff.isRateLimited {
                if lastSyncError != result.backoff.errorMessage {
                    lastSyncError = result.backoff.errorMessage
                }
                return
            }

            if lastSyncWas304 != result.wasNotModified {
                lastSyncWas304 = result.wasNotModified
            }
            if let rl = result.rateLimit, latestRateLimit != rl {
                latestRateLimit = rl
            }
            if lastSyncDiagnostic != result.diagnosticMessage {
                lastSyncDiagnostic = result.diagnosticMessage
            }

            for superseded in result.supersededItems {
                if let idx = items.firstIndex(where: { $0.id == superseded.id }),
                   items[idx] != superseded {
                    items[idx] = superseded
                }
            }
            var newlyInsertedItems: [CollaborationItem] = []
            for newItem in result.newItems.reversed() {
                if !items.contains(where: { $0.id == newItem.id }) {
                    items.insert(newItem, at: 0)
                    newlyInsertedItems.append(newItem)
                }
            }

            var autoStartedIDs: Set<String> = []
            for candidate in newlyInsertedItems.reversed() {
                guard AutoStartPolicy.shouldAutoStart(candidate, settings: settings.autoStart) else {
                    continue
                }
                autoStartedIDs.insert(candidate.id)
                let plan = defaultPlan(for: candidate)
                confirmAndRun(itemID: candidate.id, plan: plan, autoStarted: true)
            }

            for notification in result.notifications {
                switch notification {
                case .incomingTask(let item):
                    if autoStartedIDs.contains(item.id) {
                        continue
                    }
                    systemIntegration.postIncomingTaskNotification(
                        for: item,
                        enabled: settings.notificationsEnabled
                    )
                }
            }
            for update in result.prStateUpdates {
                guard let idx = items.firstIndex(where: { $0.id == update.itemID }) else { continue }
                if update.completionReason != nil {
                    lodyMonitorTasks[update.itemID]?.cancel()
                    lodyMonitorTasks.removeValue(forKey: update.itemID)
                }
                var updated = items[idx]
                PRStateReconciler.apply(update, to: &updated)
                if items[idx] != updated {
                    items[idx] = updated
                }
                if update.completionReason != nil, updated.startReaction != nil {
                    await removeStartReactionIfNeeded(for: updated)
                }
            }
            await reconcileInboxGitHubPRStates(force: manual)
            await syncMyPRsIfNeeded(force: manual, minIntervalSeconds: reconcileIntervalSeconds)
        } catch let persistenceError as PersistenceError {
            reportPersistenceFailure(persistenceError, operation: persistenceError.operation)
            let msg = persistenceError.localizedDescription
            if lastSyncError != msg {
                lastSyncError = msg
            }
        } catch {
            let msg = error.localizedDescription
            if lastSyncError != msg {
                lastSyncError = msg
            }
        }
    }

    /// 同步「我的 PR」状态与新 review 感知（手动必查；自动首轮必查、之后至少间隔 180s；弹窗打开超过 60s 查一次）
    private func syncMyPRsIfNeeded(force: Bool, minIntervalSeconds: TimeInterval) async {
        guard !isPreviewMode,
              !isSyncingMyPRs,
              settings.myPRs.isEnabled,
              settings.connectors.contains(where: { $0.platform == .github && $0.isEnabled }),
              let store = taskStore else {
            return
        }
        let now = clock.now
        if !force, let last = lastMyPRSyncAt, now.timeIntervalSince(last) < minIntervalSeconds {
            return
        }
        let connectorContext = ConnectorBuildContext(
            platform: .github,
            rules: settings.effectiveRules(for: .github),
            environment: environment
        )
        guard let fetcher = connectorFactory.makeAuthoredPRFetcher(context: connectorContext) else {
            return
        }

        isSyncingMyPRs = true
        defer {
            isSyncingMyPRs = false
            lastMyPRSyncAt = clock.now
        }

        let service = MyPRSyncService(fetcher: fetcher, store: store, clock: clock)
        let knownViewer = resolvedGitHubUsername.isEmpty ? nil : resolvedGitHubUsername
        do {
            let result = try await service.sync(
                existing: authoredPullRequests,
                settings: settings.myPRs,
                viewerLogin: knownViewer
            )
            if authoredPullRequests != result.pullRequests {
                authoredPullRequests = result.pullRequests
            }
            for event in result.events {
                if let pr = authoredPullRequests.first(where: { $0.id == event.pullRequestID }) {
                    systemIntegration.postMyPRReviewNotification(
                        for: pr,
                        event: event,
                        enabled: settings.notificationsEnabled
                    )
                }
            }
        } catch let persistenceError as PersistenceError {
            reportPersistenceFailure(persistenceError, operation: persistenceError.operation)
        } catch {
            // 抓取失败保持已有数据不变，不影响收件箱与已展示内容
        }
    }

    /// GraphQL 单次批量对齐收件箱中活跃 GitHub PR 的远端状态（Approve / Merged / Closed 自动归档；Request Changes 保留跟进；本人回应或归档后撤掉 👀，关联 ITER-017, ADR-010）
    public func reconcileInboxGitHubPRStates(force: Bool = false) async {
        guard !isPreviewMode,
              !isReconcilingPRStates,
              settings.connectors.contains(where: { $0.platform == .github && $0.isEnabled }) else {
            return
        }

        if !force, let last = syncState.lastPRStateReconcileAt, clock.now.timeIntervalSince(last) < 25 {
            return
        }

        isReconcilingPRStates = true
        defer {
            isReconcilingPRStates = false
        }

        // 每一轮状态同步先重试已归档（或已停止回到待确认）卡片上残留的 👀 记录，没有其他查询目标时也要执行
        await retryResidualStartReactionRemovals()

        guard settings.autoCompleteApprovedOrClosedPRs else {
            return
        }

        // 收件箱中跳过正在执行本地进程或 Lody 仍在审查中的条目，且收件箱空时 0 API 消耗
        let targets = PRStateReconciler.targets(in: items)
        guard !targets.isEmpty else { return }

        let connectorContext = ConnectorBuildContext(
            platform: .github,
            rules: settings.effectiveRules(for: .github),
            environment: environment
        )
        guard let statusQuery = connectorFactory.makePRStatusQuery(context: connectorContext) else {
            return
        }

        defer {
            syncState.lastPRStateReconcileAt = clock.now
        }

        let result: PRStatusBatchResult
        do {
            result = try await statusQuery.fetchPRStatusSnapshots(targets: targets)
        } catch {
            lastSyncError = error.localizedDescription
            return
        }
        let viewer = result.viewerLogin ?? resolvedGitHubUsername
        guard !result.snapshots.isEmpty else { return }

        // await 之后基于当前最新 items 计算更新，按 itemID 同步回写（循环内不 await，避免下标错位）
        let updates = PRStateReconciler.updates(
            for: items,
            snapshots: result.snapshots,
            viewerLogin: viewer
        )
        let responseRemovalIDs = PRStateReconciler.startReactionRemovals(
            for: items,
            snapshots: result.snapshots,
            viewerLogin: viewer
        )

        var itemsToPersist: [CollaborationItem] = []
        itemsToPersist.reserveCapacity(updates.count)
        var reactionRemovalIDSet: Set<String> = []
        var itemsForReactionRemoval: [CollaborationItem] = []

        for update in updates {
            guard let idx = items.firstIndex(where: { $0.id == update.itemID }) else { continue }
            if update.completionReason != nil {
                lodyMonitorTasks[update.itemID]?.cancel()
                lodyMonitorTasks.removeValue(forKey: update.itemID)
            }
            var updated = items[idx]
            PRStateReconciler.apply(update, to: &updated)
            if items[idx] != updated {
                items[idx] = updated
            }
            itemsToPersist.append(updated)
            if update.completionReason != nil,
               updated.startReaction != nil,
               reactionRemovalIDSet.insert(updated.id).inserted {
                itemsForReactionRemoval.append(updated)
            }
        }

        for itemID in responseRemovalIDs {
            guard reactionRemovalIDSet.insert(itemID).inserted,
                  let item = items.first(where: { $0.id == itemID }),
                  item.startReaction != nil else {
                continue
            }
            itemsForReactionRemoval.append(item)
        }

        for updated in itemsToPersist {
            await persistItem(updated)
        }

        for item in itemsForReactionRemoval {
            await removeStartReactionIfNeeded(for: item)
        }
    }

    // MARK: - Execution Plan & Real End-to-End Execution (M3 / TASK-015)

    /// 检索同平台、同仓库、同 PR 编号的最近一次已完成/草稿就绪的审查记录，自动挂载复审记忆上下文
    public func findPreviousReview(for item: CollaborationItem) -> PreviousReviewContext? {
        InboxSyncService.findPreviousReview(
            for: item,
            in: items,
            defaultEngine: settings.defaultEngine
        )
    }

    func presets(for item: CollaborationItem) -> [TaskPreset] {
        switch item.payload {
        case .codeChange:
            let preferred = settings.presets.filter { $0.category == .codeReview }
            return preferred.isEmpty ? settings.presets : preferred
        case .issueTicket, .conversation:
            let preferred = settings.presets.filter { $0.category != .codeReview }
            return preferred.isEmpty ? settings.presets : preferred
        }
    }

    public func defaultPlan(
        for item: CollaborationItem,
        engine override: AgentEngine? = nil
    ) -> ExecutionPlan {
        let isGitHubPR: Bool = {
            guard item.platform == .github, case .codeChange = item.payload else { return false }
            return true
        }()
        let targetEngine: AgentEngine
        if let override {
            targetEngine = (override == .aries) ? .aries : .lody
        } else if settings.defaultEngine == .aries && isGitHubPR {
            targetEngine = .aries
        } else {
            targetEngine = .lody
        }

        let prev = item.previousReview
        let continuityMode: ReviewContinuityMode
        if let prev {
            continuityMode = prev.canContinue(on: targetEngine, for: item)
                ? .continueSessionIncremental
                : .freshSessionIncremental
        } else {
            continuityMode = .freshSessionFull
        }

        let candidates = presets(for: item)
        let presetID: String
        if let hint = item.suggestedPresetID,
           let matched = settings.presets.first(where: { $0.id == hint || $0.id.contains(hint) }) {
            presetID = matched.id
        } else {
            presetID = candidates.first?.id ?? settings.presets.first?.id ?? "code-review-general"
        }

        if targetEngine == .aries {
            let providerID = resolvedAriesProviderID(settings.ariesProvider)
            let model: String
            let effortOverride: String?
            if continuityMode == .continueSessionIncremental, let prev {
                model = Self.nonDefaultSelector(prev.model) ?? "default"
                effortOverride = nil
            } else {
                let preferredModel = settings.ariesModel.trimmingCharacters(in: .whitespacesAndNewlines)
                model = preferredModel.isEmpty ? "default" : preferredModel
                effortOverride = Self.normalizedEffort(settings.ariesEffort)
            }
            return ExecutionPlan(
                engine: .aries,
                model: model,
                lodyAgentConfig: nil,
                effort: settings.defaultEffort,
                mode: nil,
                presetID: presetID,
                launchMode: .nativeBackgroundSession,
                sandboxPolicy: .readOnly,
                targetDirectoryOverride: nil,
                useIsolatedWorktree: settings.ariesWorktree,
                continuityMode: continuityMode,
                previousReview: prev,
                extraInstructions: "",
                ariesProvider: providerID,
                ariesEffort: effortOverride
            )
        }

        let lodyAgent: String?
        let model: String
        let mode: String?

        if continuityMode == .continueSessionIncremental, let prev {
            let continued = resolvedContinuedSessionTarget(for: prev)
            lodyAgent = continued.agentConfig
            model = continued.model
            mode = continued.agentConfig.map { preferredLodyMode(forAgentConfig: $0) } ?? "__agent_default__"
        } else {
            let defaultAgent = settings.lodyConfig.defaultAgentConfig
            lodyAgent = defaultAgent
            if let suggested = item.suggestedModel, !suggested.isEmpty {
                model = suggested
            } else {
                model = preferredLodyModel(forAgentConfig: defaultAgent)
            }
            mode = preferredLodyMode(forAgentConfig: defaultAgent)
        }

        return ExecutionPlan(
            engine: .lody,
            model: model,
            lodyAgentConfig: lodyAgent,
            effort: settings.defaultEffort,
            mode: mode,
            presetID: presetID,
            launchMode: .nativeBackgroundSession,
            sandboxPolicy: .readOnly,
            targetDirectoryOverride: nil,
            useIsolatedWorktree: settings.lodyConfig.useLodyWorktree,
            continuityMode: continuityMode,
            previousReview: prev,
            extraInstructions: ""
        )
    }

    /// 续聊原 Lody 会话时解析上一轮的 agent 与模型：
    /// - 优先使用上一轮记录的 `lodyAgentConfig` 与 `model`；
    /// - 旧数据未记录时按 `previousItemID` 从用量账本反查 `lodyAgentName`（忽略大小写匹配当前 Lody 目录）与模型（按 ID 或显示名匹配）；
    /// - 模型不在该 agent 的可选列表内，或无法确定 agent 时，模型一律返回 `"default"`（不传 `--model`），且绝不回退到默认 agent。
    private func resolvedContinuedSessionTarget(for prev: PreviousReviewContext) -> (agentConfig: String?, model: String) {
        let recordedAgent = Self.nonDefaultSelector(prev.lodyAgentConfig)
        let recordedModel = Self.nonDefaultSelector(prev.model)

        let resolvedAgent: String?
        let candidateModel: String?

        if let recordedAgent {
            resolvedAgent = recordedAgent
            candidateModel = recordedModel
        } else {
            let ledgerRun = usageRuns.first(where: { $0.itemID == prev.previousItemID && $0.engine == .lody })
                ?? usageRuns.first(where: { $0.itemID == prev.previousItemID })
            if let agentName = ledgerRun?.lodyAgentName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !agentName.isEmpty,
               let matchedAgent = lodyAgentConfigOptions.first(where: { $0.name.lowercased() == agentName.lowercased() }) {
                resolvedAgent = matchedAgent.id
                candidateModel = recordedModel ?? Self.nonDefaultSelector(ledgerRun?.model)
            } else {
                return (agentConfig: nil, model: "default")
            }
        }

        guard let agentSelector = resolvedAgent else {
            return (agentConfig: nil, model: "default")
        }
        guard let rawModel = candidateModel else {
            return (agentConfig: agentSelector, model: "default")
        }

        let options = modelsForLody(agentConfig: agentSelector).filter { $0.id != "default" }
        let loweredModel = rawModel.lowercased()
        if let byID = options.first(where: { $0.id == rawModel || $0.id.lowercased() == loweredModel }) {
            return (agentConfig: agentSelector, model: byID.id)
        }
        if let byDisplayName = options.first(where: { $0.displayName.lowercased() == loweredModel }) {
            return (agentConfig: agentSelector, model: byDisplayName.id)
        }
        return (agentConfig: agentSelector, model: "default")
    }

    private static func normalizedEffort(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func nonDefaultSelector(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "default" else {
            return nil
        }
        return trimmed
    }

    public func togglePause() {
        isPaused.toggle()
    }

    public func refreshNow() {
        if isPreviewMode {
            lastSyncAt = clock.now
            return
        }
        Task {
            await syncNow(manual: true)
        }
    }

    public func dismissItem(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].status = .dismissed
        items[idx].progressMessage = nil
        let updated = items[idx]
        if !isPreviewMode && !updated.id.hasPrefix("demo-") {
            Task {
                await self.persistItem(updated)
                await self.removeStartReactionIfNeeded(for: updated)
            }
        }
    }

    /// 邮件式归档：标为已完成（移入「已完成」分栏，保留记录与会话入口）
    public func markItemCompleted(id: String) {
        lodyMonitorTasks[id]?.cancel()
        lodyMonitorTasks.removeValue(forKey: id)
        runRegistry.cancel(itemID: id)
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].status = .completed
        items[idx].completionReason = .manual
        items[idx].progressMessage = nil
        items[idx].errorMessage = nil
        if items[idx].remoteSessionStatus == .running || items[idx].remoteSessionStatus == .waitingPermission {
            items[idx].remoteSessionStatus = .completed
        }
        let updated = items[idx]
        if !isPreviewMode && !updated.id.hasPrefix("demo-") {
            Task {
                await self.persistItem(updated)
                await self.removeStartReactionIfNeeded(for: updated)
            }
        }
    }

    /// 彻底删除单条列表记录（同步移除 SQLite collaboration_items，但保留 seen_events 去重记录与 review_usage_runs 用量账本）
    public func deleteItem(id: String) {
        let itemToDelete = items.first(where: { $0.id == id })
        lodyMonitorTasks[id]?.cancel()
        lodyMonitorTasks.removeValue(forKey: id)
        runRegistry.cancel(itemID: id)
        items.removeAll { $0.id == id }
        if !isPreviewMode && !id.hasPrefix("demo-") {
            Task {
                await self.deletePersistedItem(id: id)
                if let itemToDelete {
                    await self.removeStartReactionIfNeeded(for: itemToDelete)
                }
            }
        }
    }

    /// 一键清空「已完成」列表（含已归档的「我的 PR」，不删除任何用量统计记录）
    public func clearCompletedItems() {
        let toDelete = items.filter { !$0.status.isInboxActive }
        let archivedAuthored = authoredPullRequests.filter { $0.archivedAt != nil || $0.state != .open }
        guard !toDelete.isEmpty || !archivedAuthored.isEmpty else { return }
        if !toDelete.isEmpty {
            items.removeAll { !$0.status.isInboxActive }
        }
        if !archivedAuthored.isEmpty {
            let archivedIDs = Set(archivedAuthored.map(\.id))
            authoredPullRequests.removeAll { archivedIDs.contains($0.id) }
        }
        if !isPreviewMode {
            let persistentItems = toDelete.filter { !$0.id.hasPrefix("demo-") }
            let persistentAuthored = archivedAuthored.filter { !$0.id.hasPrefix("demo-") }
            Task {
                for item in persistentItems {
                    await self.deletePersistedItem(id: item.id)
                    await self.removeStartReactionIfNeeded(for: item)
                }
                for pr in persistentAuthored {
                    await self.deletePersistedAuthoredPullRequest(id: pr.id)
                }
            }
        }
    }

    /// A poll or retry can finish after a user starts, completes or removes the original card.
    /// Check both before submitting the write and after the store returns to the main actor.
    private func applyPRRefresh(
        original: CollaborationItem, refreshed: CollaborationItem, store: any TaskStore
    ) async throws -> Bool {
        guard items.contains(original) else { return false }
        do {
            try await store.upsertItem(refreshed)
        } catch {
            throw PersistenceError(operation: .upsertItem, underlying: error)
        }
        guard let idx = items.firstIndex(of: original) else { return false }
        items[idx] = refreshed
        return true
    }

    @discardableResult
    public func retryFailedItem(id: String) -> Task<Void, Never>? {
        guard let idx = items.firstIndex(where: { $0.id == id && $0.status == .failed }) else { return nil }
        let original = items[idx]
        guard original.needsPRRefresh else {
            items[idx].status = .pendingConfirmation
            items[idx].errorMessage = nil
            items[idx].progressMessage = nil
            selectedTab = .inbox
            requestedDetailItemID = id
            return nil
        }

        guard !isPreviewMode, !id.hasPrefix("demo-") else { return nil }
        guard let store = taskStore else {
            let message = L("Local database unavailable; cannot run review")
            lastSystemNotice = message
            items[idx].recordPRRefreshFailure(message)
            return nil
        }
        guard refreshingPRIDs.insert(id).inserted else { return nil }
        return Task {
            defer { refreshingPRIDs.remove(id) }
            guard items.contains(original) else { return }
            do {
                let context = ConnectorBuildContext(
                    platform: .github, rules: settings.effectiveRules(for: .github), environment: environment
                )
                guard let code = original.gitHubPR,
                      let fetcher = connectorFactory.makePRFetcher(context: context),
                      fetcher.platform == .github else { throw GitHubConnectorError.invalidResponse }
                let latest = try await fetcher.fetchPullRequest(reference: "\(code.repository)#\(code.number)")
                guard let refreshed = original.refreshingPR(from: latest) else {
                    throw GitHubConnectorError.invalidResponse
                }
                guard try await applyPRRefresh(original: original, refreshed: refreshed, store: store) else { return }
                selectedTab = .inbox
                requestedDetailItemID = id
            } catch {
                guard let index = items.firstIndex(of: original) else { return }
                let message = L("Could not refresh the PR. %@", error.localizedDescription)
                lastSystemNotice = message
                items[index].recordPRRefreshFailure(message)
            }
        }
    }

    public func openHandoff(for item: CollaborationItem) {
        guard let handle = item.sessionHandle,
              handle.engine == .lody || handle.engine == .aries else { return }
        systemIntegration.openSessionHandoff(
            handle: handle,
            lodyWorkspace: handle.engine == .lody ? resolvedLodyWorkspaceForDeepLink : nil
        )
    }

    public func importPullRequest(reference: String) async -> Result<CollaborationItem, Error> {
        guard !isPreviewMode else {
            return .failure(NSError(domain: "CollabDock", code: 1, userInfo: [NSLocalizedDescriptionKey: L("Cannot fetch PR over network in preview mode")]))
        }
        guard let store = taskStore else {
            let err = NSError(domain: "CollabDock", code: 2, userInfo: [NSLocalizedDescriptionKey: L("Local database unavailable; cannot import PR")])
            return .failure(err)
        }
        let connectorContext = ConnectorBuildContext(
            platform: .github,
            rules: settings.effectiveRules(for: .github),
            environment: environment
        )
        let source = connectorFactory.makeSource(context: connectorContext) ?? NullCollaborationSource(platform: .github)
        let fetcher = connectorFactory.makePRFetcher(context: connectorContext)
        let syncService = InboxSyncService(
            source: source,
            prFetcher: fetcher,
            store: store,
            ruleEngine: ruleEngine,
            clock: clock
        )
        do {
            let importResult = try await syncService.importPullRequestResult(reference: reference, existingItems: items)
            let item = importResult.item
            for superseded in importResult.supersededItems {
                if let idx = items.firstIndex(where: { $0.id == superseded.id }) {
                    items[idx] = superseded
                }
                if superseded.startReaction != nil {
                    await removeStartReactionIfNeeded(for: superseded)
                }
            }
            if let existingIdx = items.firstIndex(where: { $0.id == item.id }) {
                items[existingIdx] = item
            } else {
                items.insert(item, at: 0)
            }
            selectedTab = .inbox
            requestedDetailItemID = item.id
            return .success(item)
        } catch let persistenceError as PersistenceError {
            reportPersistenceFailure(persistenceError, operation: persistenceError.operation)
            return .failure(persistenceError)
        } catch {
            return .failure(error)
        }
    }

    func loadDemoItems() {
        let demos = Self.makePreviewItems()
        for demo in demos.reversed() {
            if !items.contains(where: { $0.id == demo.id }) {
                items.insert(demo, at: 0)
            }
        }
    }

    func clearDemoItems() {
        items.removeAll { $0.id.hasPrefix("demo-") }
    }

    /// 仅开发者模式可用：向内存注入示例统计数据预览图表与导出（绝不写入本地 SQLite 账本）
    func loadDemoUsageRuns() {
        let demos = Self.makePreviewUsageRuns()
        for demo in demos.reversed() {
            if !usageRuns.contains(where: { $0.id == demo.id }) {
                usageRuns.insert(demo, at: 0)
            }
        }
        usageRuns.sort { $0.createdAt > $1.createdAt }
    }

    func clearDemoUsageRuns() {
        usageRuns.removeAll { $0.id.hasPrefix("demo-usage-") }
    }

    func setDeveloperMode(_ enabled: Bool) {
        settings.developerModeEnabled = enabled
        if !enabled {
            clearDemoItems()
            clearDemoUsageRuns()
        }
    }

    func exportTeamPresetJSON(teamName: String) -> String? {
        guard let data = try? settingsStore.exportTeamPresetData(teamName: teamName, from: settings) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func importTeamPresetJSON(_ jsonString: String) -> Result<String, Error> {
        do {
            guard let data = jsonString.data(using: .utf8) else {
                return .failure(NSError(domain: "CollabDock", code: 1, userInfo: [NSLocalizedDescriptionKey: L("Invalid UTF-8 text")]))
            }
            let preset = try settingsStore.decodeTeamPreset(from: data)
            settings.applyTeamPreset(preset)
            return .success(L("Merged team \"%@\" settings (kept your personal model and path preferences)", preset.teamName))
        } catch {
            return .failure(error)
        }
    }

    /// 切换「自动开始审查」暂停/恢复状态（暂停期间进来的请求留在待确认，恢复后不补派）
    public func toggleAutoStartPause() {
        settings.autoStart.isPaused.toggle()
    }

    /// 设置页只读摘要：展示自动开始审查时采用的默认审查工具、Agent/Provider 与模型
    public var autoStartDefaultSummary: String {
        if settings.defaultEngine == .aries {
            let providerID = resolvedAriesProviderID(settings.ariesProvider)
            let providerLabel = ariesProviderDisplayName(for: providerID)
            let modelID = settings.ariesModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelLabel: String
            if modelID.isEmpty || modelID == "default" {
                modelLabel = L("Default Model")
            } else {
                modelLabel = modelsForAries(provider: providerID)
                    .first(where: { $0.id == modelID })?
                    .displayName ?? modelID
            }
            if let savedEffort = settings.ariesEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
               !savedEffort.isEmpty {
                let effortLabel = ariesThinkingOptions(provider: providerID, model: modelID)
                    .first(where: { $0.id == savedEffort })?.label ?? savedEffort
                return "Aries · \(providerLabel) · \(modelLabel) · \(effortLabel)"
            }
            return "Aries · \(providerLabel) · \(modelLabel)"
        }
        let agentConfig = settings.lodyConfig.defaultAgentConfig
        let agentLabel = lodyAgentConfigDisplayName(for: agentConfig)
        let modelID = preferredLodyModel(forAgentConfig: agentConfig)
        let modelLabel: String
        if modelID.isEmpty || modelID == "default" {
            modelLabel = L("Default Model")
        } else {
            modelLabel = modelsForLody(agentConfig: agentConfig)
                .first(where: { $0.id == modelID })?
                .displayName ?? modelID
        }
        return "\(agentLabel) · \(modelLabel)"
    }

    /// 审查执行管线（支持 Lody 与本地 Aries）：工作区路由 → 派发后台会话 → 记账 → 加 👀 → 实时追踪状态与上下文用量
    @discardableResult
    public func confirmAndRun(itemID: String, plan: ExecutionPlan, autoStarted: Bool = false) -> Task<Void, Never>? {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return nil }

        var effectivePlan = plan
        let isAries = (effectivePlan.engine == .aries)
        let wasDirectEnginePlan = !isAries && effectivePlan.engine != .lody
        if wasDirectEnginePlan {
            effectivePlan.engine = .lody
            effectivePlan.model = "default"
        }
        effectivePlan.launchMode = .nativeBackgroundSession

        let isContinuingSameLody = !isAries
            && effectivePlan.continuityMode == .continueSessionIncremental
            && effectivePlan.previousReview?.engine == .lody
            && effectivePlan.previousReview?.canContinueSameSession == true

        let activeLodyCfg: String
        if isAries {
            effectivePlan.lodyAgentConfig = nil
            effectivePlan.mode = nil
            if effectivePlan.ariesProvider?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                effectivePlan.ariesProvider = resolvedAriesProviderID(settings.ariesProvider)
            }
            activeLodyCfg = ""
        } else if isContinuingSameLody {
            // 续聊同一个 Lody 会话不能换成默认 agent；未知 agent 保持 nil，绝不回填默认 agent
            activeLodyCfg = effectivePlan.lodyAgentConfig ?? ""
        } else {
            let resolved = effectivePlan.lodyAgentConfig ?? settings.lodyConfig.defaultAgentConfig
            activeLodyCfg = resolved
            effectivePlan.lodyAgentConfig = resolved
        }

        if !autoStarted && !isAries {
            if settings.defaultEngine != .aries {
                settings.defaultEngine = .lody
            }
            if !isContinuingSameLody {
                settings.lodyConfig.defaultAgentConfig = activeLodyCfg
                if !wasDirectEnginePlan {
                    setPreferredLodyModel(effectivePlan.model, forAgentConfig: activeLodyCfg)
                    if let chosenMode = effectivePlan.mode, !chosenMode.isEmpty {
                        setPreferredLodyMode(chosenMode, forAgentConfig: activeLodyCfg)
                    }
                }
            }
            settings.defaultEffort = effectivePlan.effort
        }

        items[idx].wasAutoStarted = autoStarted
        let targetItem = items[idx]
        items[idx].status = .preparing
        items[idx].errorMessage = nil
        items[idx].progressMessage = CoreL10n.string("Preparing isolated context...")

        let ticket = runRegistry.begin(itemID: itemID)

        // 演示条目仍走安全模拟，防止向虚构仓库 `acme/backend` 发起真实 git clone / Lody / Aries 派发
        if isPreviewMode || targetItem.id.hasPrefix("demo-") {
            return runDemoSimulation(ticket: ticket, targetItem: targetItem, plan: effectivePlan)
        }

        let preset = settings.presets.first(where: { $0.id == effectivePlan.presetID })
            ?? TaskPreset.defaults[0]
        let searchRoots = settings.workspaceSearchRoots
        let lodyConfig = settings.lodyConfig
        let lodyCatalogSnapshot = lodyCatalog
        let notifyEnabled = settings.notificationsEnabled
        let notifyAutoStart = settings.autoStart.notifyOnStart
        let addReaction = settings.markReviewStartWithReaction
        let connectorRules = settings.effectiveRules(for: targetItem.platform)
        let lodyAgentDisplayName: String? = {
            if isAries { return nil }
            if isContinuingSameLody {
                guard let selector = Self.nonDefaultSelector(activeLodyCfg) else { return nil }
                return lodyAgentConfigDisplayName(for: selector)
            }
            return lodyAgentConfigDisplayName(for: activeLodyCfg)
        }()

        let repoNameForResolve = targetItem.payload.linkedRepository
        if !isAries, let repoNameForResolve, let explicitDir = effectivePlan.targetDirectoryOverride, !explicitDir.isEmpty {
            setRepositoryDirectoryOverride(repository: repoNameForResolve, path: explicitDir)
        }
        let resolvedDirInfo = resolvedDirectoryInfo(
            forRepository: repoNameForResolve,
            override: effectivePlan.targetDirectoryOverride
        )

        guard let store = taskStore else {
            runRegistry.finish(ticket)
            if let updatedIdx = items.firstIndex(where: { $0.id == itemID }) {
                let errMsg = L("Local database unavailable; cannot run review")
                items[updatedIdx].status = .failed
                items[updatedIdx].progressMessage = nil
                items[updatedIdx].errorMessage = errMsg
                if autoStarted {
                    notifyAutoStartFailureIfNeeded(for: items[updatedIdx], message: errMsg, enabled: notifyEnabled)
                }
            }
            return nil
        }

        let runPlan = effectivePlan
        // Bind permission to the original session selected on this confirmation card.
        // Never persist it or pass it to automatic reviews, previews, or status polling.
        let confirmedAriesSessionID: String? = {
            guard !autoStarted, isAries, targetItem.status == .pendingConfirmation,
                  runPlan.continuityMode == .continueSessionIncremental,
                  let previous = targetItem.previousReview, previous == runPlan.previousReview,
                  previous.canContinue(on: .aries, for: targetItem) else { return nil }
            return previous.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        return Task {
            defer {
                self.runRegistry.finish(ticket)
            }

            do {
                // 冷启动竞态防护：若刚启动 App 就立即发起审查，先补齐本机 PATH 与 CLI 探测
                if self.environment == nil {
                    await self.refreshEnvironment()
                }
                guard self.runRegistry.isCurrent(ticket), !ticket.isCancelled else {
                    if self.runRegistry.isCurrent(ticket) {
                        restorePendingOnCancel(itemID: itemID)
                    }
                    return
                }
                let envSnapshot = self.environment

                let selectedBackend: any ReviewBackend = isAries
                    ? self.ariesBackend.forDispatch(
                        sessionTitlePrefix: lodyConfig.sessionTitlePrefix,
                        confirmedSessionID: confirmedAriesSessionID
                    )
                    : self.backendFactory.makeLodyBackend(
                        config: lodyConfig,
                        catalog: lodyCatalogSnapshot
                    )
                let connectorContext = ConnectorBuildContext(
                    platform: targetItem.platform,
                    rules: connectorRules,
                    environment: envSnapshot
                )
                let reactor = self.connectorFactory.makePRReactor(context: connectorContext)
                let executionService = ReviewExecutionService(
                    backend: selectedBackend,
                    store: store,
                    clock: self.clock,
                    reactor: reactor
                )
                let executionRequest = ReviewExecutionRequest(
                    item: targetItem,
                    plan: runPlan,
                    preset: preset,
                    ticket: ticket,
                    searchRoots: searchRoots,
                    preferredLocalPath: resolvedDirInfo.path,
                    environment: envSnapshot,
                    lodyAgentDisplayName: lodyAgentDisplayName,
                    addStartReaction: addReaction
                )

                let outcome = try await executionService.execute(executionRequest) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.updateProgress(for: ticket, status: progress.status, message: progress.message)
                    }
                }

                guard self.runRegistry.isCurrent(ticket) else {
                    if case .backgroundDispatched(let dispatched, _, _, _) = outcome,
                       dispatched.startReaction != nil {
                        await self.removeStartReactionIfNeeded(for: dispatched)
                    }
                    return
                }

                switch outcome {
                case .cancelled:
                    restorePendingOnCancel(itemID: itemID)

                case .backgroundDispatched(let dispatched, let handle, _, let recordedRuns):
                    for run in recordedRuns.reversed() {
                        usageRuns.insert(run, at: 0)
                    }
                    if autoStarted {
                        self.lastAutoStartFailureMessage = nil
                        self.systemIntegration.postAutoStartNotification(
                            for: dispatched,
                            enabled: notifyEnabled && notifyAutoStart
                        )
                    }
                    if let updatedIdx = items.firstIndex(where: { $0.id == itemID }) {
                        items[updatedIdx] = dispatched
                    }
                    selectedTab = .inbox

                    if let handle, !handle.sessionID.isEmpty {
                        startMonitoringLodySession(
                            itemID: itemID,
                            engine: handle.engine,
                            sessionID: handle.sessionID,
                            notifyEnabled: notifyEnabled
                        )
                    }
                }
            } catch {
                guard self.runRegistry.isCurrent(ticket) else {
                    return
                }
                if ticket.isCancelled {
                    restorePendingOnCancel(itemID: itemID)
                    return
                }
                if let persistenceError = error as? PersistenceError {
                    reportPersistenceFailure(persistenceError, operation: persistenceError.operation)
                }
                if let updatedIdx = items.firstIndex(where: { $0.id == itemID }) {
                    let errMsg = error.localizedDescription
                    items[updatedIdx].recordDispatchFailure(error)
                    selectedTab = .inbox
                    if autoStarted {
                        notifyAutoStartFailureIfNeeded(for: items[updatedIdx], message: errMsg, enabled: notifyEnabled)
                    }
                }
            }
        }
    }

    private func notifyAutoStartFailureIfNeeded(for item: CollaborationItem, message: String, enabled: Bool) {
        guard lastAutoStartFailureMessage != message else { return }
        lastAutoStartFailureMessage = message
        systemIntegration.postAutoStartFailureNotification(for: item, message: message, enabled: enabled)
    }

    private static func isStoppableItem(_ item: CollaborationItem) -> Bool {
        switch item.status {
        case .preparing, .running, .publishing:
            return true
        case .draftReady:
            switch item.remoteSessionStatus {
            case .running, .waitingPermission, nil:
                return true
            case .completed, .failed:
                return false
            }
        case .pendingConfirmation, .completed, .failed, .dismissed:
            return false
        }
    }

    public func cancelRunningItem(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let itemBeforeCancel = items[idx]
        // Guard against stale Stop notifications: never erase finished reviews or reopen archived cards.
        guard Self.isStoppableItem(itemBeforeCancel) else { return }

        lodyMonitorTasks[id]?.cancel()
        lodyMonitorTasks.removeValue(forKey: id)
        runRegistry.cancel(itemID: id)
        ariesBackend.clearPendingCreation(forItemID: id)

        items[idx].status = .pendingConfirmation
        items[idx].progressMessage = nil
        items[idx].errorMessage = nil
        items[idx].remoteSessionStatus = nil
        items[idx].sessionHandle = nil
        items[idx].sessionID = nil
        items[idx].executionOutput = nil
        items[idx].wasAutoStarted = false
        let updated = items[idx]
        if !isPreviewMode && !id.hasPrefix("demo-") {
            Task {
                await self.persistItem(updated)
                if itemBeforeCancel.startReaction != nil {
                    await self.removeStartReactionIfNeeded(for: itemBeforeCancel)
                }
            }
        }
        cancelRemoteLodyTurnIfNeeded(for: itemBeforeCancel)
    }

    /// 停止自动开始的审查并切回「待确认」卡片，便于更换 Lody Agent / 模型 / 模板后重新派发
    public func stopAndReconfigureItem(id: String) {
        let itemBeforeCancel = items.first(where: { $0.id == id })
        lodyMonitorTasks[id]?.cancel()
        lodyMonitorTasks.removeValue(forKey: id)
        runRegistry.cancel(itemID: id)
        ariesBackend.clearPendingCreation(forItemID: id)
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].status = .pendingConfirmation
        items[idx].progressMessage = nil
        items[idx].errorMessage = nil
        items[idx].remoteSessionStatus = nil
        items[idx].sessionHandle = nil
        items[idx].sessionID = nil
        items[idx].executionOutput = nil
        items[idx].wasAutoStarted = false
        let updated = items[idx]
        if !isPreviewMode && !id.hasPrefix("demo-") {
            Task {
                await self.persistItem(updated)
                await self.removeStartReactionIfNeeded(for: updated)
            }
        }
        if let itemBeforeCancel {
            cancelRemoteLodyTurnIfNeeded(for: itemBeforeCancel)
        }
    }

    private func retryResidualStartReactionRemovals() async {
        let candidates = items.filter { item in
            !item.id.hasPrefix("demo-")
                && item.startReaction != nil
                && (!item.status.isInboxActive || item.status == .pendingConfirmation)
        }
        for candidate in candidates {
            await removeStartReactionIfNeeded(for: candidate)
        }
    }

    private func removeStartReactionIfNeeded(for item: CollaborationItem) async {
        guard !isPreviewMode,
              !item.id.hasPrefix("demo-"),
              let record = item.startReaction else {
            return
        }
        let flightKey = "\(item.id)|\(record.reactionID)"
        guard inFlightReactionRemovalKeys.insert(flightKey).inserted else {
            return
        }
        defer {
            inFlightReactionRemovalKeys.remove(flightKey)
        }

        // 若同 PR 已有更新的活跃审查卡片持有同一 reaction（如复审 200 复用），仅清理旧卡片记录，不删除新轮次的 👀
        let ownedByAnotherActiveItem = items.contains { other in
            other.id != item.id
                && other.status.isInboxActive
                && other.status != .pendingConfirmation
                && other.startReaction?.reactionID == record.reactionID
                && other.startReaction?.collectionURL == record.collectionURL
        }
        if ownedByAnotherActiveItem {
            await clearStartReactionRecord(record, forItemID: item.id)
            return
        }

        let connectorContext = ConnectorBuildContext(
            platform: item.platform,
            rules: settings.effectiveRules(for: item.platform),
            environment: environment
        )
        guard let reactor = connectorFactory.makePRReactor(context: connectorContext) else {
            return
        }

        let outcome = await reactor.removeReaction(record, for: item)
        if outcome.clearsRecord {
            await clearStartReactionRecord(record, forItemID: item.id)
        }
    }

    private func clearStartReactionRecord(_ record: StartReactionRecord, forItemID itemID: String) async {
        guard let idx = items.firstIndex(where: { $0.id == itemID }),
              items[idx].startReaction == record else {
            return
        }
        items[idx].startReaction = nil
        let updated = items[idx]
        await persistItem(updated)
    }

    private func activeLodyHandleToCancel(for item: CollaborationItem) -> AgentSessionHandle? {
        guard let handle = item.sessionHandle,
              handle.engine == .lody || handle.engine == .aries,
              !handle.sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        switch item.remoteSessionStatus {
        case .running, .waitingPermission, nil:
            return handle
        case .completed, .failed:
            return nil
        }
    }

    private func cancelRemoteLodyTurnIfNeeded(for item: CollaborationItem) {
        guard let handle = activeLodyHandleToCancel(for: item) else { return }
        let lodyConfig = settings.lodyConfig
        let envSnapshot = environment
        if handle.engine == .aries {
            let backend = ariesBackend
            Task {
                do {
                    try await backend.cancelSession(handle, environment: envSnapshot)
                } catch {
                    self.lastSystemNotice = L("Failed to cancel Aries session: %@", error.localizedDescription)
                }
            }
            return
        }
        let canceller = backendFactory.makeSessionCanceller(config: lodyConfig)
        Task {
            do {
                try await canceller.cancelSession(handle, environment: envSnapshot)
            } catch {
                self.lastSystemNotice = L("Failed to cancel Lody session: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - Helpers

    private func updateProgress(
        for ticket: ExecutionRunTicket,
        status: CollaborationTaskStatus,
        message: String
    ) {
        guard runRegistry.isCurrent(ticket), !ticket.isCancelled else { return }
        updateProgress(itemID: ticket.itemID, status: status, message: message)
    }

    private func updateProgress(itemID: String, status: CollaborationTaskStatus, message: String) {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return }
        guard items[idx].status != status || items[idx].progressMessage != message else { return }
        var updated = items[idx]
        updated.status = status
        updated.progressMessage = message
        items[idx] = updated
    }

    private func restorePendingOnCancel(itemID: String) {
        guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return }
        guard items[idx].status != .pendingConfirmation || items[idx].progressMessage != nil else { return }
        var updated = items[idx]
        updated.status = .pendingConfirmation
        updated.progressMessage = nil
        items[idx] = updated
    }

    /// 启动时恢复仍在运行中或等待授权的后台会话状态监听（支持 Lody 与 Aries，兼顾升级前未记录 remoteSessionStatus 的进行中卡片）
    private func resumeActiveLodyMonitors() {
        guard !isPreviewMode else { return }
        for item in items where item.status == .draftReady {
            guard let engine = item.sessionHandle?.engine,
                  engine == .lody || engine == .aries else { continue }
            guard let sid = item.sessionHandle?.sessionID ?? item.sessionID, !sid.isEmpty else { continue }
            if item.remoteSessionStatus == nil
                || item.remoteSessionStatus == .running
                || item.remoteSessionStatus == .waitingPermission {
                startMonitoringLodySession(
                    itemID: item.id,
                    engine: engine,
                    sessionID: sid,
                    notifyEnabled: settings.notificationsEnabled
                )
            }
        }
    }

    /// 轻量后台轮询远端会话状态（Lody CLI / Aries 本地服务）：实时更新「审查中 / 等待授权 / 审查完成 / 异常」并回补用量账本
    private func startMonitoringLodySession(
        itemID: String,
        engine: AgentEngine = .lody,
        sessionID: String,
        notifyEnabled: Bool
    ) {
        guard !isPreviewMode, !itemID.hasPrefix("demo-") else { return }
        lodyMonitorTasks[itemID]?.cancel()

        let task = Task { [weak self] in
            defer {
                self?.lodyMonitorTasks.removeValue(forKey: itemID)
            }
            for attempt in 0..<150 {
                if attempt > 0 {
                    try? await Task.sleep(for: .seconds(8))
                }
                guard !Task.isCancelled, let self else { return }
                guard let currentIdx = self.items.firstIndex(where: { $0.id == itemID }),
                      self.items[currentIdx].status == .draftReady else {
                    return
                }

                let snap: EnvironmentDetector.LodySessionUsageSnapshot?
                if engine == .aries {
                    snap = try? await self.ariesBackend.client.snapshot(sessionID)
                } else {
                    guard let lodyProbe = self.environment?.engines[.lody], lodyProbe.isInstalled else {
                        continue
                    }
                    let ws = self.settings.lodyConfig.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
                    snap = await self.detector.fetchLodySessionUsage(
                        lodyProbe: lodyProbe,
                        sessionID: sessionID,
                        workspace: ws.isEmpty ? nil : ws,
                        resolvedPATH: self.environment?.resolvedPATH
                    )
                }
                guard let snap else {
                    continue
                }

                guard !Task.isCancelled,
                      let idx = self.items.firstIndex(where: { $0.id == itemID }),
                      self.items[idx].status == .draftReady else {
                    return
                }

                let defaultToolLabel = (engine == .aries) ? "Aries" : "Lody"
                let modelLabel = snap.modelName ?? snap.modelID ?? defaultToolLabel
                if snap.isError || snap.statusType == "canceled" {
                    var updated = self.items[idx]
                    updated.remoteSessionStatus = .failed
                    let errorSummary: String
                    if engine == .aries {
                        errorSummary = (snap.statusType == "canceled")
                            ? L("Aries review session was canceled. Click \"Open Aries\" to inspect.")
                            : L("Aries background session encountered an error. Click \"Open Aries\" to inspect.")
                    } else {
                        errorSummary = L("Lody background session encountered an error. Click \"Open Lody\" to inspect.")
                    }
                    updated.executionOutput = .structuredReply(
                        StructuredReplyResult(summary: errorSummary, replyMarkdown: "")
                    )
                    if self.items[idx] != updated {
                        self.items[idx] = updated
                    }
                    await self.persistItem(updated)
                    return
                }

                if snap.isSettledIdle {
                    let dispatchedAt = self.matchingLodyUsageRunIndex(itemID: itemID, sessionID: sessionID)
                        .map { self.usageRuns[$0].createdAt }
                    let roundDuration = dispatchedAt.flatMap { snap.roundDurationSeconds(since: $0) }
                        ?? (dispatchedAt == nil ? snap.durationSeconds : nil)
                    var parts: [String] = [L("%@ finished review", modelLabel)]
                    if let dur = roundDuration, dur > 0 {
                        parts.append(L("Duration %@", UsageAggregator.formatDuration(dur)))
                    }
                    if snap.contextUsedTokens > 0 {
                        parts.append(L("Context %@", UsageAggregator.formatCompactTokens(snap.contextUsedTokens)))
                    }
                    let summary = parts.joined(separator: " · ")
                    var updated = self.items[idx]
                    updated.remoteSessionStatus = .completed
                    updated.executionOutput = .structuredReply(
                        StructuredReplyResult(summary: summary, replyMarkdown: "")
                    )
                    if self.items[idx] != updated {
                        self.items[idx] = updated
                    }
                    await self.persistItem(updated)
                    await self.applyLodySnapshotToUsageLedger(itemID: itemID, sessionID: sessionID, snapshot: snap)
                    self.systemIntegration.postCompletionNotification(
                        for: updated,
                        summary: summary,
                        enabled: notifyEnabled
                    )
                    return
                }

                if snap.statusType == "waiting" {
                    let waitSummary = (engine == .aries)
                        ? L("%@ is waiting for permission in Aries. Click \"Open Aries\" to respond.", modelLabel)
                        : L("%@ is waiting for permission. Click \"Open Lody\" to respond.", modelLabel)
                    let nextOutput: ExecutionOutput = .structuredReply(
                        StructuredReplyResult(summary: waitSummary, replyMarkdown: "")
                    )
                    if self.items[idx].remoteSessionStatus != .waitingPermission
                        || self.items[idx].executionOutput != nextOutput {
                        var updated = self.items[idx]
                        updated.remoteSessionStatus = .waitingPermission
                        updated.executionOutput = nextOutput
                        self.items[idx] = updated
                        await self.persistItem(updated)
                    }
                    continue
                }

                // 仍在运行中：仅在状态或实时摘要文本发生变化时才写回，避免每 8 秒无变化也触发全列表重绘
                let liveSummary: String
                if snap.contextUsedTokens > 0 {
                    liveSummary = L("%@ reviewing in background · Context %@", modelLabel, UsageAggregator.formatCompactTokens(snap.contextUsedTokens))
                } else if engine == .aries {
                    liveSummary = L("%@ reviewing in background. Click \"Open Aries\" to view live progress.", modelLabel)
                } else {
                    liveSummary = L("%@ reviewing in background. Click \"Open Lody\" to view live progress.", modelLabel)
                }
                let nextOutput: ExecutionOutput = .structuredReply(
                    StructuredReplyResult(summary: liveSummary, replyMarkdown: "")
                )
                if self.items[idx].remoteSessionStatus != .running || self.items[idx].executionOutput != nextOutput {
                    var updated = self.items[idx]
                    updated.remoteSessionStatus = .running
                    updated.executionOutput = nextOutput
                    self.items[idx] = updated
                }
            }
        }
        lodyMonitorTasks[itemID] = task
    }

    private func matchingLodyUsageRunIndex(itemID: String, sessionID: String) -> Int? {
        if let exact = usageRuns.firstIndex(where: {
            $0.itemID == itemID && $0.sessionID == sessionID && !$0.id.hasPrefix("demo-usage-")
        }) {
            return exact
        }
        return usageRuns.firstIndex(where: {
            $0.sessionID == sessionID && !$0.id.hasPrefix("demo-usage-")
        })
    }

    private func applyLodySnapshotToUsageLedger(
        itemID: String,
        sessionID: String,
        snapshot snap: EnvironmentDetector.LodySessionUsageSnapshot
    ) async {
        guard let runIdx = matchingLodyUsageRunIndex(itemID: itemID, sessionID: sessionID) else {
            return
        }
        await applyLodySnapshot(snap, toRunAt: runIdx)
    }

    /// 统一的 Lody 快照落账逻辑（供 `syncPendingLodyUsage` 与实时监控共用）：
    /// - 耗时按本轮派发时间（`updated.createdAt`）计算
    /// - 续聊轮次仅记相对同会话更早且已同步轮次的新增上下文（若发生上下文压缩则回退记录当前上下文，绝不记负数）
    private func applyLodySnapshot(
        _ snap: EnvironmentDetector.LodySessionUsageSnapshot,
        toRunAt runIdx: Int
    ) async {
        var updated = usageRuns[runIdx]
        if let modelName = snap.modelName, !modelName.isEmpty {
            updated.model = modelName
        } else if let modelID = snap.modelID, !modelID.isEmpty {
            updated.model = modelID
        }
        let roundDuration = snap.roundDurationSeconds(since: updated.createdAt)
        if snap.contextUsedTokens > 0 {
            let roundContextTokens = effectiveLodyRoundContextTokens(
                for: updated,
                snapshotContextTokens: snap.contextUsedTokens
            )
            updated.usage = AgentUsageMetrics(
                totalTokens: roundContextTokens,
                durationSeconds: roundDuration ?? updated.usage.durationSeconds,
                metricKind: .contextWindow
            )
            updated.estimatedCostUSD = UsageCostEstimator.estimateUSD(
                model: snap.modelID ?? updated.model,
                engine: updated.engine,
                usage: updated.usage
            )
        }
        if snap.isSettledIdle && snap.contextUsedTokens > 0 {
            updated.syncedAt = clock.now
        }
        if usageRuns[runIdx] != updated {
            usageRuns[runIdx] = updated
            await persistUsageRun(updated)
        }
    }

    private func effectiveLodyRoundContextTokens(
        for run: ReviewUsageRun,
        snapshotContextTokens: Int
    ) -> Int {
        guard snapshotContextTokens > 0,
              let sessionID = run.sessionID, !sessionID.isEmpty else {
            return max(0, snapshotContextTokens)
        }
        let priorSyncedTokens = usageRuns
            .filter { other in
                other.id != run.id
                    && !other.id.hasPrefix("demo-usage-")
                    && other.engine == run.engine
                    && other.sessionID == sessionID
                    && other.syncedAt != nil
                    && other.createdAt < run.createdAt
            }
            .reduce(0) { $0 + $1.usage.totalTokens }
        guard priorSyncedTokens > 0 else {
            return snapshotContextTokens
        }
        let delta = snapshotContextTokens - priorSyncedTokens
        return delta >= 0 ? delta : snapshotContextTokens
    }

    private func runDemoSimulation(ticket: ExecutionRunTicket, targetItem: CollaborationItem, plan: ExecutionPlan) -> Task<Void, Never> {
        let itemID = ticket.itemID
        let isAries = (plan.engine == .aries)
        let label = isAries
            ? ariesProviderDisplayName(for: plan.ariesProvider ?? settings.ariesProvider)
            : lodyAgentConfigDisplayName(for: plan.lodyAgentConfig ?? settings.lodyConfig.defaultAgentConfig)
        let progressText = isAries
            ? L("[Demo] Dispatching to Aries (%@)...", label)
            : L("[Demo] Dispatching to Lody (%@)...", label)
        updateProgress(for: ticket, status: .running, message: progressText)
        return Task {
            defer {
                self.runRegistry.finish(ticket)
            }
            try? await Task.sleep(for: .seconds(1.2))
            guard self.runRegistry.isCurrent(ticket), !ticket.isCancelled,
                  let idx = items.firstIndex(where: { $0.id == itemID }),
                  items[idx].status == .running else { return }
            items[idx].status = .draftReady
            items[idx].progressMessage = nil
            items[idx].remoteSessionStatus = .completed
            items[idx].sessionHandle = AgentSessionHandle(
                engine: isAries ? .aries : .lody,
                sessionID: isAries ? "demo-aries-001" : "demo-session-001",
                workspacePath: FileManager.default.homeDirectoryForCurrentUser.path,
                launchMode: .nativeBackgroundSession
            )
            let summaryText = isAries
                ? L("[Demo] Real GitHub PRs will dispatch a local Aries review session (%@) and track its progress and usage.", label)
                : L("[Demo] Real GitHub PRs will dispatch a Lody background session (%@) and track its progress and usage.", label)
            items[idx].executionOutput = .structuredReply(
                StructuredReplyResult(summary: summaryText, replyMarkdown: "")
            )
            selectedTab = .inbox
        }
    }

    private static func makePreviewAriesProviders() -> [AriesProvider] {
        let codexPrimaryOptions: [AriesThinkingOption] = [
            AriesThinkingOption(id: "low", label: "Low"),
            AriesThinkingOption(id: "medium", label: "Medium"),
            AriesThinkingOption(id: "high", label: "High"),
            AriesThinkingOption(id: "xhigh", label: "XHigh"),
            AriesThinkingOption(id: "max", label: "Max"),
            AriesThinkingOption(id: "ultra", label: "Ultra")
        ]
        let codexStandardOptions: [AriesThinkingOption] = [
            AriesThinkingOption(id: "low", label: "Low"),
            AriesThinkingOption(id: "medium", label: "Medium"),
            AriesThinkingOption(id: "high", label: "High")
        ]
        let claudeOptions: [AriesThinkingOption] = [
            AriesThinkingOption(id: "low", label: "Low"),
            AriesThinkingOption(id: "medium", label: "Medium"),
            AriesThinkingOption(id: "high", label: "High"),
            AriesThinkingOption(id: "max", label: "Max")
        ]
        return [
            AriesProvider(
                id: "codex",
                name: "Codex",
                signedIn: true,
                models: [
                    ModelOption(id: "gpt-5.4", displayName: "GPT-5.4"),
                    ModelOption(id: "gpt-5.3-codex", displayName: "GPT-5.3 Codex")
                ],
                modelCatalog: [
                    AriesModelInfo(
                        id: "gpt-5.4",
                        displayName: "GPT-5.4",
                        isDefault: true,
                        defaultThinkingOptionID: "high",
                        thinkingOptions: codexPrimaryOptions
                    ),
                    AriesModelInfo(
                        id: "gpt-5.3-codex",
                        displayName: "GPT-5.3 Codex",
                        isDefault: false,
                        defaultThinkingOptionID: "medium",
                        thinkingOptions: codexStandardOptions
                    )
                ]
            ),
            AriesProvider(
                id: "claude",
                name: "Claude Code",
                signedIn: true,
                models: [
                    ModelOption(id: "claude-opus-4-6", displayName: "Claude Opus 4.6"),
                    ModelOption(id: "claude-sonnet-4-6", displayName: "Claude Sonnet 4.6")
                ],
                modelCatalog: [
                    AriesModelInfo(
                        id: "claude-opus-4-6",
                        displayName: "Claude Opus 4.6",
                        isDefault: true,
                        defaultThinkingOptionID: "high",
                        thinkingOptions: claudeOptions
                    ),
                    AriesModelInfo(
                        id: "claude-sonnet-4-6",
                        displayName: "Claude Sonnet 4.6",
                        isDefault: false,
                        defaultThinkingOptionID: "medium",
                        thinkingOptions: claudeOptions
                    )
                ]
            )
        ]
    }

    private func persistSettings() {
        let snapshot = settings
        try? settingsStore.save(snapshot)
    }

    private static func makePreviewLodyCatalog() -> LodyCatalogSnapshot {
        LodyCatalogSnapshot(
            workspaceID: "preview-ws",
            workspaces: [
                LodyWorkspaceOption(id: "preview-ws", name: "dev's workspace", slug: "dev")
            ],
            agentConfigs: [
                LodyAgentConfigOption(
                    id: "lody-antigravity",
                    name: "Antigravity",
                    agentType: "antigravity",
                    models: [
                        ModelOption(id: "gemini-4-neon", displayName: "Gemini 4 Neon"),
                        ModelOption(id: "gemini-4-carbon", displayName: "Gemini 4 Carbon"),
                        ModelOption(id: "claude-opus-5-5", displayName: "Claude Opus 5.5")
                    ],
                    effortOptionKey: "thought_level",
                    reasoningEffortValues: ["low", "medium", "high", "xhigh"],
                    readOnlyModeID: "plan"
                ),
                LodyAgentConfigOption(
                    id: "lody-claude",
                    name: "Claude Code",
                    agentType: "claude",
                    models: [
                        ModelOption(id: "default", displayName: "Default (recommended)"),
                        ModelOption(id: "opus", displayName: "Opus 5.5"),
                        ModelOption(id: "sonnet", displayName: "Sonnet 5.5")
                    ],
                    effortOptionKey: "effort",
                    reasoningEffortValues: ["low", "medium", "high", "xhigh", "max"],
                    readOnlyModeID: "plan"
                ),
                LodyAgentConfigOption(
                    id: "lody-codex",
                    name: "Codex",
                    agentType: "codex",
                    models: [
                        ModelOption(id: "gpt-6.2-sol", displayName: "6.2 Sol"),
                        ModelOption(id: "gpt-6.2-astra", displayName: "6.2 Astra")
                    ],
                    effortOptionKey: "reasoning_effort",
                    reasoningEffortValues: ["low", "medium", "high", "xhigh", "max"],
                    readOnlyModeID: "read-only"
                )
            ],
            localProjects: [
                LodyLocalProjectOption(
                    id: "preview-proj-backend",
                    name: "backend",
                    rootPath: "/Users/dev/code/backend",
                    repositoryFullName: "acme/backend"
                ),
                LodyLocalProjectOption(
                    id: "preview-proj-web",
                    name: "web",
                    rootPath: "/Users/dev/code/web",
                    repositoryFullName: "acme/web"
                ),
                LodyLocalProjectOption(
                    id: "preview-proj-web-2",
                    name: "web-2",
                    rootPath: "/Users/dev/code/web-2",
                    repositoryFullName: "acme/web"
                )
            ]
        )
    }

    private static func makePreviewUsageRuns() -> [ReviewUsageRun] {
        let now = Date()
        let cal = Calendar.current
        func daysAgo(_ d: Int, hours: Int = 2) -> Date {
            cal.date(byAdding: .hour, value: -(d * 24 + hours), to: now) ?? now
        }
        return [
            ReviewUsageRun(
                id: "demo-usage-1",
                itemID: "demo-gh-482",
                platform: .github,
                scope: "acme/web",
                externalRef: "#4790",
                title: "perf(record): optimize text date formatting and wide-row copies",
                reviewRound: 2,
                continuityMode: .continueSessionIncremental,
                engine: .lody,
                lodyAgentName: "Antigravity",
                model: "Gemini 4 Neon",
                effort: .high,
                sessionID: "ses_demo_1",
                usage: AgentUsageMetrics(totalTokens: 96_400, durationSeconds: 38, metricKind: .contextWindow),
                createdAt: daysAgo(0, hours: 1),
                syncedAt: now
            ),
            ReviewUsageRun(
                id: "demo-usage-2",
                itemID: "demo-gh-2735",
                platform: .github,
                scope: "acme/web",
                externalRef: "#2735",
                title: "fix(workspace): organize shared projects under their team",
                reviewRound: 1,
                engine: .lody,
                lodyAgentName: "Claude Code",
                model: "Opus 5.5",
                effort: .high,
                sessionID: "ses_demo_2",
                usage: AgentUsageMetrics(totalTokens: 133_400, durationSeconds: 31, metricKind: .contextWindow),
                createdAt: daysAgo(1, hours: 3),
                syncedAt: now
            ),
            ReviewUsageRun(
                id: "demo-usage-3",
                itemID: "demo-lody-1",
                platform: .github,
                scope: "acme/cli",
                externalRef: "#1",
                title: "fix(cli): compare an unrecorded base against the remote default branch",
                reviewRound: 1,
                engine: .lody,
                lodyAgentName: "Antigravity",
                model: "Gemini 4 Neon",
                effort: .medium,
                sessionID: "11111111-2222-4333-8444-555555555555",
                usage: AgentUsageMetrics(totalTokens: 84_855, durationSeconds: 42, metricKind: .contextWindow),
                createdAt: daysAgo(1, hours: 6),
                syncedAt: now
            ),
            ReviewUsageRun(
                id: "demo-usage-4",
                itemID: "demo-gh-305",
                platform: .github,
                scope: "acme/infra",
                externalRef: "#990",
                title: "feat(envoy-gateway): staging admin domain restriction",
                reviewRound: 1,
                engine: .lody,
                lodyAgentName: "Antigravity",
                model: "Gemini 3.8 Flash",
                effort: .low,
                sessionID: "ses_demo_4",
                usage: AgentUsageMetrics(totalTokens: 33_450, durationSeconds: 14, metricKind: .contextWindow),
                createdAt: daysAgo(2, hours: 2),
                syncedAt: now
            ),
            ReviewUsageRun(
                id: "demo-usage-5",
                itemID: "demo-gh-4729",
                platform: .github,
                scope: "acme/web",
                externalRef: "#4729",
                title: "feat(app): cap app preview sandboxes per space",
                reviewRound: 1,
                engine: .lody,
                lodyAgentName: "Codex",
                model: "6.2 Sol",
                effort: .high,
                sessionID: "ses_demo_5",
                usage: AgentUsageMetrics(totalTokens: 119_200, durationSeconds: 29, metricKind: .contextWindow),
                createdAt: daysAgo(4, hours: 4),
                syncedAt: now
            )
        ]
    }

    private static func makePreviewItems() -> [CollaborationItem] {
        [
            CollaborationItem(
                id: "demo-gh-482",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/backend",
                externalRef: "#482",
                title: "feat(auth): migrate JWT verification to JWKS cache",
                url: URL(string: "https://github.com/acme/backend/pull/482")!,
                author: "alice",
                triggeredBy: "alice",
                triggerKind: .mention,
                triggerBody: L("@dev please review the auth boundaries and cache invalidation --focus security"),
                payload: .codeChange(
                    CodeChangePayload(
                        repository: "acme/backend",
                        number: 482,
                        baseRef: "main",
                        headRef: "feat/jwks-cache",
                        headSHA: String(repeating: "a1b2c3d4", count: 5),
                        additions: 312,
                        deletions: 48,
                        changedFiles: 9
                    )
                ),
                suggestedPresetID: "code-review-security"
            ),
            CollaborationItem(
                id: "demo-gh-191",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/web-console",
                externalRef: "#191",
                title: "fix(table): preserve column widths on workspace switch",
                url: URL(string: "https://github.com/acme/web-console/pull/191")!,
                author: "bob",
                triggeredBy: "bob",
                triggerKind: .reviewRequested,
                triggerBody: nil,
                payload: .codeChange(
                    CodeChangePayload(
                        repository: "acme/web-console",
                        number: 191,
                        baseRef: "main",
                        headRef: "fix/column-widths",
                        headSHA: "f9e8d7c",
                        additions: 64,
                        deletions: 21,
                        changedFiles: 3
                    )
                )
            ),
            CollaborationItem(
                id: "demo-feishu-oncall",
                platform: .feishu,
                itemKind: .conversation,
                scope: L("#payments-oncall"),
                externalRef: L("Thread"),
                title: L("Intermittent 504 on production callbacks, suspected retry queue backlog"),
                url: URL(string: "https://open.feishu.cn/")!,
                author: "diana",
                triggeredBy: "diana",
                triggerKind: .mention,
                triggerBody: L("@dev please check if webhook callback timeouts are looping on retries"),
                payload: .conversation(
                    ConversationPayload(
                        channelName: L("#payments-oncall"),
                        threadID: "om_991827",
                        recentSnippets: [
                            L("p99 rose to 8.2s over the last 10 minutes"),
                            L("Logs point to webhook_dispatcher.go")
                        ],
                        linkedRepository: "acme/backend"
                    )
                ),
                suggestedPresetID: "triage-root-cause"
            ),
            CollaborationItem(
                id: "demo-gh-305",
                platform: .github,
                itemKind: .pullRequest,
                scope: "acme/sync-engine",
                externalRef: "#305",
                title: "perf(queue): batch webhook flush with backpressure cap",
                url: URL(string: "https://github.com/acme/sync-engine/pull/305")!,
                author: "charlie",
                triggeredBy: "charlie",
                triggerKind: .mention,
                triggerBody: L("@dev please review the batch backpressure logic"),
                payload: .codeChange(
                    CodeChangePayload(
                        repository: "acme/sync-engine",
                        number: 305,
                        baseRef: "main",
                        headRef: "perf/batch-flush",
                        headSHA: "c0ffee1",
                        additions: 148,
                        deletions: 39,
                        changedFiles: 5
                    )
                ),
                status: .draftReady,
                progressMessage: L("Lody review complete · 54s · 142K ctx"),
                sessionID: "ses_demo_305",
                sessionHandle: AgentSessionHandle(
                    engine: .lody,
                    sessionID: "ses_demo_305",
                    workspacePath: "/Users/dev/code/sync-engine",
                    launchMode: .nativeBackgroundSession
                ),
                remoteSessionStatus: .completed
            )
        ]
    }

    static func makePreviewAuthoredPullRequests() -> [AuthoredPullRequest] {
        let base = Date(timeIntervalSince1970: 1_800_027_000)
        let bobCR = AuthoredReview(
            login: "bob",
            isBot: false,
            state: .changesRequested,
            submittedAt: base.addingTimeInterval(-600),
            bodyExcerpt: L("Two billing calculations miss timezone boundaries across month end")
        )
        let aliceApproved = AuthoredReview(
            login: "alice",
            isBot: false,
            state: .approved,
            submittedAt: base.addingTimeInterval(-1200),
            bodyExcerpt: nil
        )
        let carolCommented = AuthoredReview(
            login: "carol",
            isBot: false,
            state: .commented,
            submittedAt: base.addingTimeInterval(-2400),
            bodyExcerpt: L("Should we invalidate the secondary cache key too?")
        )
        let aliceApproved2 = AuthoredReview(
            login: "alice",
            isBot: false,
            state: .approved,
            submittedAt: base.addingTimeInterval(-3600),
            bodyExcerpt: nil
        )
        let daveApproved = AuthoredReview(
            login: "dave",
            isBot: false,
            state: .approved,
            submittedAt: base.addingTimeInterval(-3000),
            bodyExcerpt: nil
        )

        return [
            AuthoredPullRequest(
                repository: "acme/web",
                number: 512,
                title: "feat(billing): add usage-based plans",
                url: URL(string: "https://github.com/acme/web/pull/512")!,
                isDraft: false,
                state: .open,
                reviewDecision: "CHANGES_REQUESTED",
                reviews: [aliceApproved, bobCR],
                pendingReviewers: ["carol"],
                commentCount: 6,
                unresolvedThreadCount: 3,
                updatedAt: "2026-12-07T07:42:00Z",
                knownReviewKeys: [aliceApproved.reviewKey, bobCR.reviewKey],
                unreadReviewKeys: [bobCR.reviewKey]
            ),
            AuthoredPullRequest(
                repository: "acme/api",
                number: 498,
                title: "fix(cache): invalidate on key rotation",
                url: URL(string: "https://github.com/acme/api/pull/498")!,
                isDraft: false,
                state: .open,
                reviewDecision: nil,
                reviews: [carolCommented],
                pendingReviewers: ["carol", "dave"],
                commentCount: 2,
                unresolvedThreadCount: 1,
                updatedAt: "2026-12-07T07:10:00Z",
                knownReviewKeys: [carolCommented.reviewKey]
            ),
            AuthoredPullRequest(
                repository: "acme/web",
                number: 520,
                title: "chore(ci): cache SwiftPM build artifacts",
                url: URL(string: "https://github.com/acme/web/pull/520")!,
                isDraft: true,
                state: .open,
                reviewDecision: nil,
                reviews: [],
                pendingReviewers: [],
                commentCount: 0,
                unresolvedThreadCount: 0,
                updatedAt: "2026-12-07T06:30:00Z"
            ),
            AuthoredPullRequest(
                repository: "acme/web",
                number: 509,
                title: "docs: describe the auto-start setting",
                url: URL(string: "https://github.com/acme/web/pull/509")!,
                isDraft: false,
                state: .open,
                reviewDecision: "APPROVED",
                reviews: [aliceApproved2, daveApproved],
                pendingReviewers: [],
                commentCount: 2,
                unresolvedThreadCount: 0,
                updatedAt: "2026-12-07T05:50:00Z",
                knownReviewKeys: [aliceApproved2.reviewKey, daveApproved.reviewKey]
            ),
            AuthoredPullRequest(
                repository: "acme/api",
                number: 487,
                title: "fix(auth): refresh tokens before expiry",
                url: URL(string: "https://github.com/acme/api/pull/487")!,
                isDraft: false,
                state: .merged,
                reviewDecision: "APPROVED",
                reviews: [aliceApproved2],
                pendingReviewers: [],
                commentCount: 1,
                unresolvedThreadCount: 0,
                updatedAt: "2026-12-06T18:00:00Z",
                knownReviewKeys: [aliceApproved2.reviewKey],
                archivedAt: base.addingTimeInterval(-7200)
            )
        ]
    }
}

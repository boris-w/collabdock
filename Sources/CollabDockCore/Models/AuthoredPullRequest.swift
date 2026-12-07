import Foundation

/// 「我的 PR」远端生命周期状态
public enum AuthoredPRState: String, Codable, Hashable, Sendable {
    case open
    case merged
    case closed
}

/// 「我的 PR」单条已提交 review 的结论类型（对应 GitHub review state，不含 PENDING）
public enum AuthoredReviewState: String, Codable, CaseIterable, Hashable, Sendable {
    case approved
    case changesRequested
    case commented
    case dismissed
}

/// 单条已提交的 review 记录（由 GitHub GraphQL 拉取并排除本人与 PENDING）
public struct AuthoredReview: Codable, Hashable, Sendable {
    public let login: String
    public let isBot: Bool
    public let state: AuthoredReviewState
    public let submittedAt: Date
    public let bodyExcerpt: String?

    public init(
        login: String,
        isBot: Bool = false,
        state: AuthoredReviewState,
        submittedAt: Date,
        bodyExcerpt: String? = nil
    ) {
        self.login = login
        self.isBot = isBot
        self.state = state
        self.submittedAt = submittedAt
        self.bodyExcerpt = bodyExcerpt
    }

    /// 唯一标识一次 review 提交（登录名忽略大小写 + 提交时间戳毫秒）
    public var reviewKey: String {
        let normalizedLogin = login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let epochMillis = Int64((submittedAt.timeIntervalSince1970 * 1000).rounded())
        return "\(normalizedLogin)|\(epochMillis)"
    }
}

/// 「我的 PR」标签页分组（固定顺序：要求修改 → 等待 review → 已通过）
public enum MyPRGroup: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case changesRequested
    case awaitingReview
    case approved

    public var id: String { rawValue }
}

/// 我发起的 Pull Request（第一期只做感知：列表、分组、未读与通知）
public struct AuthoredPullRequest: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let repository: String
    public let number: Int
    public var title: String
    public var url: URL
    public var isDraft: Bool
    public var state: AuthoredPRState
    public var reviewDecision: String?
    /// 最近提交的所有 review（按 GitHub 返回顺序保存；已排除本人与 PENDING）
    public var reviews: [AuthoredReview]
    public var pendingReviewers: [String]
    public var commentCount: Int
    public var unresolvedThreadCount: Int
    public var updatedAt: String
    public var knownReviewKeys: Set<String>
    public var unreadReviewKeys: Set<String>
    public var archivedAt: Date?

    public static func makeID(repository: String, number: Int) -> String {
        "\(repository)#\(number)"
    }

    public init(
        repository: String,
        number: Int,
        title: String,
        url: URL,
        isDraft: Bool = false,
        state: AuthoredPRState = .open,
        reviewDecision: String? = nil,
        reviews: [AuthoredReview] = [],
        pendingReviewers: [String] = [],
        commentCount: Int = 0,
        unresolvedThreadCount: Int = 0,
        updatedAt: String = "",
        knownReviewKeys: Set<String> = [],
        unreadReviewKeys: Set<String> = [],
        archivedAt: Date? = nil
    ) {
        self.id = Self.makeID(repository: repository, number: number)
        self.repository = repository
        self.number = number
        self.title = title
        self.url = url
        self.isDraft = isDraft
        self.state = state
        self.reviewDecision = reviewDecision
        self.reviews = reviews
        self.pendingReviewers = pendingReviewers
        self.commentCount = commentCount
        self.unresolvedThreadCount = unresolvedThreadCount
        self.updatedAt = updatedAt
        self.knownReviewKeys = knownReviewKeys
        self.unreadReviewKeys = unreadReviewKeys
        self.archivedAt = archivedAt
    }

    public var isUnread: Bool {
        !unreadReviewKeys.isEmpty
    }

    public mutating func markRead() {
        unreadReviewKeys.removeAll()
    }

    /// 卡片上每个 reviewer 的有效结论（遵循 GitHub 语义）：
    /// - 存在 APPROVED / CHANGES_REQUESTED 时取最近一次表态，否则取最近一次 COMMENTED；
    /// - DISMISSED 不计入，只有 dismissed 的 reviewer 不出现；
    /// - 按该 reviewer 最近一次有效（非 dismissed）review 时间倒序排列，最新活动在前。
    public var reviewers: [AuthoredReview] {
        guard !reviews.isEmpty else { return [] }

        struct Bucket {
            var latestActivityAt: Date
            var latestActivityIndex: Int
            var latestOpinionated: (review: AuthoredReview, index: Int)?
            var latestComment: (review: AuthoredReview, index: Int)?
        }

        var buckets: [String: Bucket] = [:]
        buckets.reserveCapacity(reviews.count)

        for (idx, review) in reviews.enumerated() {
            guard review.state != .dismissed else { continue }
            let key = review.login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }

            var bucket = buckets[key] ?? Bucket(
                latestActivityAt: review.submittedAt,
                latestActivityIndex: idx,
                latestOpinionated: nil,
                latestComment: nil
            )

            if review.submittedAt > bucket.latestActivityAt
                || (review.submittedAt == bucket.latestActivityAt && idx > bucket.latestActivityIndex) {
                bucket.latestActivityAt = review.submittedAt
                bucket.latestActivityIndex = idx
            }

            switch review.state {
            case .approved, .changesRequested:
                if let current = bucket.latestOpinionated {
                    if review.submittedAt > current.review.submittedAt
                        || (review.submittedAt == current.review.submittedAt && idx > current.index) {
                        bucket.latestOpinionated = (review, idx)
                    }
                } else {
                    bucket.latestOpinionated = (review, idx)
                }
            case .commented:
                if let current = bucket.latestComment {
                    if review.submittedAt > current.review.submittedAt
                        || (review.submittedAt == current.review.submittedAt && idx > current.index) {
                        bucket.latestComment = (review, idx)
                    }
                } else {
                    bucket.latestComment = (review, idx)
                }
            case .dismissed:
                break
            }

            buckets[key] = bucket
        }

        return buckets.values
            .compactMap { bucket -> (review: AuthoredReview, activityAt: Date, activityIndex: Int)? in
                guard let chosen = bucket.latestOpinionated?.review ?? bucket.latestComment?.review else {
                    return nil
                }
                return (chosen, bucket.latestActivityAt, bucket.latestActivityIndex)
            }
            .sorted { lhs, rhs in
                if lhs.activityAt != rhs.activityAt {
                    return lhs.activityAt > rhs.activityAt
                }
                return lhs.activityIndex > rhs.activityIndex
            }
            .map(\.review)
    }

    /// 复用已算好的 `reviewers` 判定卡片分组，避免视图层重复聚合。
    public func group(using resolvedReviewers: [AuthoredReview]) -> MyPRGroup {
        let normalizedDecision = reviewDecision?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if normalizedDecision == "CHANGES_REQUESTED"
            || resolvedReviewers.contains(where: { $0.state == .changesRequested }) {
            return .changesRequested
        }
        if normalizedDecision == "APPROVED" {
            return .approved
        }
        return .awaitingReview
    }

    /// 卡片分组：
    /// - `changesRequested`：`reviewDecision == "CHANGES_REQUESTED"` 或任一 reviewer 的卡片结论为 `.changesRequested`；
    /// - `approved`：`reviewDecision == "APPROVED"`；
    /// - `awaitingReview`：其余情况。
    public var group: MyPRGroup {
        let normalizedDecision = reviewDecision?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if normalizedDecision == "CHANGES_REQUESTED" {
            return .changesRequested
        }
        if reviews.contains(where: { $0.state == .changesRequested }),
           reviewers.contains(where: { $0.state == .changesRequested }) {
            return .changesRequested
        }
        if normalizedDecision == "APPROVED" {
            return .approved
        }
        return .awaitingReview
    }
}

/// 「我的 PR」分组展示结构
public struct MyPRSection: Equatable, Hashable, Identifiable, Sendable {
    public let group: MyPRGroup
    public let pullRequests: [AuthoredPullRequest]

    public var id: MyPRGroup { group }

    public init(group: MyPRGroup, pullRequests: [AuthoredPullRequest]) {
        self.group = group
        self.pullRequests = pullRequests
    }
}

/// 按固定分组与更新时间排序组装「我的 PR」列表
public enum MyPRGrouping {
    private static let formatterLock = NSLock()
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt
    }()
    private nonisolated(unsafe) static let fractionalISOFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    public static func sections(
        _ pullRequests: [AuthoredPullRequest],
        settings: MyPRSettings
    ) -> [MyPRSection] {
        guard settings.isEnabled else { return [] }
        let eligible = pullRequests.filter { pr in
            pr.state == .open
                && pr.archivedAt == nil
                && settings.includes(repository: pr.repository)
        }
        var byGroup: [MyPRGroup: [AuthoredPullRequest]] = [:]
        for pr in eligible {
            byGroup[pr.group, default: []].append(pr)
        }
        return MyPRGroup.allCases.compactMap { group in
            guard let list = byGroup[group], !list.isEmpty else { return nil }
            let sorted: [AuthoredPullRequest]
            if list.count <= 1 {
                sorted = list
            } else if list.allSatisfy({ isCanonicalUTCISO8601($0.updatedAt) }) {
                sorted = list.sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt {
                        return lhs.updatedAt > rhs.updatedAt
                    }
                    return lhs.id < rhs.id
                }
            } else {
                let keyed = list.map { (pr: $0, date: parseISO8601($0.updatedAt)) }
                sorted = keyed.sorted { lhs, rhs in
                    if lhs.pr.updatedAt != rhs.pr.updatedAt {
                        if let d1 = lhs.date, let d2 = rhs.date, d1 != d2 {
                            return d1 > d2
                        }
                        return lhs.pr.updatedAt > rhs.pr.updatedAt
                    }
                    return lhs.pr.id < rhs.pr.id
                }.map(\.pr)
            }
            return MyPRSection(group: group, pullRequests: sorted)
        }
    }

    /// 标准 20 字符 UTC ISO-8601（如 `2026-12-07T07:42:00Z`）字典序与时间序完全等价，可直接比较，避免分配/加锁解析器。
    private static func isCanonicalUTCISO8601(_ raw: String) -> Bool {
        let utf8 = raw.utf8
        guard utf8.count == 20 else { return false }
        var iter = utf8.makeIterator()
        @inline(__always)
        func isDigit(_ b: UInt8?) -> Bool {
            guard let b else { return false }
            return b >= 0x30 && b <= 0x39
        }
        return isDigit(iter.next()) && isDigit(iter.next()) && isDigit(iter.next()) && isDigit(iter.next())
            && iter.next() == 0x2D
            && isDigit(iter.next()) && isDigit(iter.next())
            && iter.next() == 0x2D
            && isDigit(iter.next()) && isDigit(iter.next())
            && iter.next() == 0x54
            && isDigit(iter.next()) && isDigit(iter.next())
            && iter.next() == 0x3A
            && isDigit(iter.next()) && isDigit(iter.next())
            && iter.next() == 0x3A
            && isDigit(iter.next()) && isDigit(iter.next())
            && iter.next() == 0x5A
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return formatterLock.withLock {
            if let date = isoFormatter.date(from: raw) {
                return date
            }
            return fractionalISOFormatter.date(from: raw)
        }
    }
}

/// 单条「有人 review 了你的 PR」通知事件
public struct MyPRReviewEvent: Equatable, Hashable, Sendable {
    public let pullRequestID: String
    public let repository: String
    public let number: Int
    public let title: String
    public let reviewer: String
    public let state: AuthoredReviewState
    public let excerpt: String?

    public init(
        pullRequestID: String,
        repository: String,
        number: Int,
        title: String,
        reviewer: String,
        state: AuthoredReviewState,
        excerpt: String? = nil
    ) {
        self.pullRequestID = pullRequestID
        self.repository = repository
        self.number = number
        self.title = title
        self.reviewer = reviewer
        self.state = state
        self.excerpt = excerpt
    }

    public func notificationTitle(in language: ResolvedLanguage = CoreL10n.currentLanguage) -> String {
        switch state {
        case .changesRequested:
            return CoreL10n.format("%@ requested changes on your PR", language: language, reviewer)
        case .approved:
            return CoreL10n.format("%@ approved your PR", language: language, reviewer)
        case .commented:
            return CoreL10n.format("%@ commented on your PR", language: language, reviewer)
        case .dismissed:
            return CoreL10n.format("%@ updated a review on your PR", language: language, reviewer)
        }
    }

    public var notificationBody: String {
        let header = "\(repository) #\(number) · \(title)"
        if let trimmed = excerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return "\(header)\n\(trimmed)"
        }
        return header
    }
}

/// 单条 PR 合并结果：最新持久化状态 + 本轮应发出的通知事件
public struct MyPRMergeResult: Equatable, Sendable {
    public let pullRequest: AuthoredPullRequest
    public let events: [MyPRReviewEvent]

    public init(pullRequest: AuthoredPullRequest, events: [MyPRReviewEvent]) {
        self.pullRequest = pullRequest
        self.events = events
    }
}

/// 「我的 PR」新 review 检测与未读状态合并器（遵循 GitHub review 语义）
public enum MyPRActivityDetector {
    public static func merge(
        previous: AuthoredPullRequest?,
        current: AuthoredPullRequest,
        settings: MyPRSettings,
        viewerLogin: String?
    ) -> MyPRMergeResult {
        var merged = current
        let currentKeys = Set(current.reviews.map(\.reviewKey))

        guard let previous else {
            merged.knownReviewKeys = currentKeys
            merged.unreadReviewKeys = []
            return MyPRMergeResult(pullRequest: merged, events: [])
        }

        merged.knownReviewKeys = previous.knownReviewKeys.union(currentKeys)
        merged.unreadReviewKeys = previous.unreadReviewKeys

        guard settings.includes(repository: current.repository) else {
            return MyPRMergeResult(pullRequest: merged, events: [])
        }

        let allowedKinds = Set(settings.notifyOn)
        let viewerLower = viewerLogin?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // 按 reviewer 收集本轮新出现且通过过滤条件的候选 review（先剔除用户关掉的类型，再在剩余里择优）
        struct Candidate {
            let review: AuthoredReview
            let index: Int
        }
        var candidatesByReviewer: [String: [Candidate]] = [:]
        var reviewerOrder: [String] = []

        for (idx, review) in current.reviews.enumerated() {
            guard !previous.knownReviewKeys.contains(review.reviewKey) else { continue }
            guard review.state != .dismissed else { continue }
            guard allowedKinds.contains(review.state) else { continue }
            let loginLower = review.login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !loginLower.isEmpty else { continue }
            if let viewerLower, !viewerLower.isEmpty, loginLower == viewerLower {
                continue
            }
            if settings.ignoreBots && review.isBot {
                continue
            }
            if candidatesByReviewer[loginLower] == nil {
                reviewerOrder.append(loginLower)
            }
            candidatesByReviewer[loginLower, default: []].append(Candidate(review: review, index: idx))
        }

        var events: [MyPRReviewEvent] = []
        for reviewerKey in reviewerOrder {
            guard let candidates = candidatesByReviewer[reviewerKey], !candidates.isEmpty else { continue }
            let opinionated = candidates.filter {
                $0.review.state == .approved || $0.review.state == .changesRequested
            }
            let pool = opinionated.isEmpty ? candidates : opinionated
            guard let winner = pool.max(by: { lhs, rhs in
                if lhs.review.submittedAt != rhs.review.submittedAt {
                    return lhs.review.submittedAt < rhs.review.submittedAt
                }
                return lhs.index < rhs.index
            })?.review else {
                continue
            }

            merged.unreadReviewKeys.insert(winner.reviewKey)
            events.append(
                MyPRReviewEvent(
                    pullRequestID: merged.id,
                    repository: merged.repository,
                    number: merged.number,
                    title: merged.title,
                    reviewer: winner.login,
                    state: winner.state,
                    excerpt: winner.bodyExcerpt
                )
            )
        }

        return MyPRMergeResult(pullRequest: merged, events: events)
    }
}

// MARK: - 「我的 PR」远端只读抓取契约

public struct AuthoredPRFetchRequest: Equatable, Hashable, Sendable {
    public let knownFingerprints: [String: String]
    public let trackedOpenIDs: [String]

    public init(
        knownFingerprints: [String: String] = [:],
        trackedOpenIDs: [String] = []
    ) {
        self.knownFingerprints = knownFingerprints
        self.trackedOpenIDs = trackedOpenIDs
    }
}

public struct AuthoredPRFetchResult: Equatable, Sendable {
    public let viewerLogin: String?
    public let refreshed: [AuthoredPullRequest]
    public let unchangedOpenIDs: [String]
    public let finalStates: [String: AuthoredPRState]

    public init(
        viewerLogin: String? = nil,
        refreshed: [AuthoredPullRequest] = [],
        unchangedOpenIDs: [String] = [],
        finalStates: [String: AuthoredPRState] = [:]
    ) {
        self.viewerLogin = viewerLogin
        self.refreshed = refreshed
        self.unchangedOpenIDs = unchangedOpenIDs
        self.finalStates = finalStates
    }
}

/// 只读拉取当前用户发起的 PR 状态与 review 历史的连接器能力
public protocol AuthoredPullRequestFetching: Sendable {
    func fetchAuthoredPullRequests(_ request: AuthoredPRFetchRequest) async throws -> AuthoredPRFetchResult
}

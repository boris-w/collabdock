import Foundation

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPTransport: HTTPTransport {
    public init() {}

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubConnectorError.invalidResponse
        }
        return (data, http)
    }
}

public protocol GitHubTokenProvider: Sendable {
    func fetchToken() async -> String?
}

public struct DefaultGitHubTokenProvider: GitHubTokenProvider {
    private let detector: any EnvironmentDetecting
    private let ghExecutablePath: String?
    private let manualPAT: String?

    public init(
        detector: any EnvironmentDetecting = EnvironmentDetector(),
        ghExecutablePath: String? = nil,
        manualPAT: String? = nil
    ) {
        self.detector = detector
        self.ghExecutablePath = ghExecutablePath
        self.manualPAT = manualPAT
    }

    public func fetchToken() async -> String? {
        await detector.resolveGitHubToken(ghExecutablePath: ghExecutablePath, manualPAT: manualPAT)
    }
}

public enum GitHubConnectorError: Error, LocalizedError, Equatable {
    case missingToken
    case invalidResponse
    case unauthorized
    case rateLimited(retryAfterSeconds: Int)
    case httpError(statusCode: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .missingToken:
            return CoreL10n.string("No GitHub credentials detected. Run `gh auth login` or enter a PAT in Settings.")
        case .invalidResponse:
            return CoreL10n.string("GitHub returned an invalid HTTP response")
        case .unauthorized:
            return CoreL10n.string("GitHub token authentication failed or expired. Please run `gh auth login` again.")
        case .rateLimited(let retryAfter):
            return CoreL10n.format("GitHub API rate limit reached; backing off for %lld seconds", retryAfter)
        case .httpError(let code, let msg):
            return CoreL10n.format("GitHub API error (HTTP %lld): %@", code, msg)
        }
    }
}

/// GitHub 协作连接器：支持 Notifications 304 零配额快速通道 + updated_at 指纹跳过 + 限流退避 + 开始审查 👀 表情 + 「我的 PR」只读感知（关联 REQ-001, REQ-002, ADR-002, ADR-005, ADR-009, PR #31）
public struct GitHubConnector: CodeReviewConnector, PullRequestReacting, AuthoredPullRequestFetching {
    public let platform: PlatformKind = .github
    public let capabilities: ConnectorCapabilities = ConnectorCatalog.capabilities(for: .github)

    private let transport: any HTTPTransport
    private let tokenProvider: any GitHubTokenProvider
    private let baseURL: URL
    private let includeReviewRequestedSearch: Bool
    private let includeMentionsSearchFallback: Bool
    private let knownNotificationsScope: Bool?
    private let reconcileReviewRequestedNow: Bool
    private let knownPRUpdatedAt: [String: String]

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        tokenProvider: any GitHubTokenProvider = DefaultGitHubTokenProvider(),
        baseURL: URL = URL(string: "https://api.github.com")!,
        includeReviewRequestedSearch: Bool = true,
        includeMentionsSearchFallback: Bool = true,
        knownNotificationsScope: Bool? = nil,
        reconcileReviewRequestedNow: Bool = true,
        knownPRUpdatedAt: [String: String] = [:]
    ) {
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.baseURL = baseURL
        self.includeReviewRequestedSearch = includeReviewRequestedSearch
        self.includeMentionsSearchFallback = includeMentionsSearchFallback
        self.knownNotificationsScope = knownNotificationsScope
        self.reconcileReviewRequestedNow = reconcileReviewRequestedNow
        self.knownPRUpdatedAt = knownPRUpdatedAt
    }

    public func poll(cursor: SyncCursor?) async throws -> PollBatch {
        try await poll(
            PollRequest(
                cursor: cursor,
                reconcileNow: reconcileReviewRequestedNow,
                knownFingerprints: knownPRUpdatedAt
            )
        )
    }

    public func poll(_ request: PollRequest) async throws -> PollBatch {
        guard let token = await tokenProvider.fetchToken(), !token.isEmpty else {
            throw GitHubConnectorError.missingToken
        }

        var candidatesByKey: [String: PolledCollaborationCandidate] = [:]
        var nextCursor = request.cursor
        var pollInterval: Int?
        var diagnostic: String?
        var wasNotModified = false
        var notificationsForbidden = false
        var latestRateLimit: RateLimitSnapshot?
        var updatedFingerprints = request.knownFingerprints

        // 1. 优先尝试 Notifications API 条件轮询（304 不计入 Primary Rate Limit）
        //    若已通过 gh auth status 明确得知缺少 notifications scope，跳过必然 403 的撞墙请求
        if knownNotificationsScope == false {
            notificationsForbidden = true
            pollInterval = 180
            diagnostic = CoreL10n.string("Your gh token lacks the notifications scope (run `gh auth refresh -s notifications` to unlock 304 zero-quota polling); automatically fell back to Search API every 180s")
        } else {
            let notifURL = baseURL.appendingPathComponent("notifications")
            var notifReq = makeRequest(url: notifURL, token: token)
            if let since = request.cursor?.value, !since.isEmpty {
                notifReq.setValue(since, forHTTPHeaderField: "If-Modified-Since")
            }

            let (notifData, notifResp) = try await transport.data(for: notifReq)
            if let rl = Self.parseRateLimit(from: notifResp) {
                latestRateLimit = rl
            }
            if let rawInterval = notifResp.value(forHTTPHeaderField: "X-Poll-Interval"),
               let parsed = Int(rawInterval) {
                pollInterval = max(60, parsed)
            }
            if let lastModified = notifResp.value(forHTTPHeaderField: "Last-Modified"), !lastModified.isEmpty {
                nextCursor = SyncCursor(value: lastModified)
            }

            if let retryAfter = Self.detectRateLimitBackoff(response: notifResp, rateLimit: latestRateLimit) {
                throw GitHubConnectorError.rateLimited(retryAfterSeconds: retryAfter)
            }

            switch notifResp.statusCode {
            case 304:
                wasNotModified = true
            case 200:
                let threads = (try? JSONDecoder().decode([GHNotificationThread].self, from: notifData)) ?? []
                for thread in threads where thread.subject.type == "PullRequest" {
                    guard let triggerKind = mapNotificationReason(thread.reason) else { continue }
                    if let candidate = await hydrateFromNotificationThread(
                        thread,
                        triggerKind: triggerKind,
                        viewerLogin: request.viewerLogin,
                        token: token
                    ) {
                        candidatesByKey[candidate.dedupeKey] = candidate
                    }
                }
            case 401:
                throw GitHubConnectorError.unauthorized
            case 403:
                notificationsForbidden = true
                pollInterval = max(pollInterval ?? 180, 180)
                diagnostic = CoreL10n.string("Your gh token lacks the notifications scope (run `gh auth refresh -s notifications` to unlock 304 zero-quota polling); automatically fell back to Search API every 180s")
            default:
                throw GitHubConnectorError.httpError(
                    statusCode: notifResp.statusCode,
                    message: String(data: notifData, encoding: .utf8) ?? ""
                )
            }
        }

        // 2. 304 零配额快速通道：无新通知且未到低频对齐周期时，跳过 Search 请求，实现真正 0 消耗
        let shouldRunReviewSearch = includeReviewRequestedSearch && (notificationsForbidden || request.reconcileNow)
        if shouldRunReviewSearch {
            let (reviewCandidates, searchRL) = try await searchOpenPRs(
                query: "is:pr is:open review-requested:@me",
                triggerKind: .reviewRequested,
                fetchLatestComment: false,
                viewerLogin: request.viewerLogin,
                token: token,
                fingerprints: &updatedFingerprints
            )
            if let searchRL, latestRateLimit == nil {
                latestRateLimit = searchRL
            }
            for candidate in reviewCandidates {
                if candidatesByKey[candidate.dedupeKey] == nil {
                    candidatesByKey[candidate.dedupeKey] = candidate
                }
            }
        }

        // 3. 缺少 notifications scope 或低频对齐周期时拉取 mentions:@me（通知走邮件返回 200 空列表时仍可兜底发现，配合 updated_at 指纹跳过无变化 PR）
        let shouldRunMentionsSearch = includeMentionsSearchFallback && (notificationsForbidden || request.reconcileNow)
        if shouldRunMentionsSearch {
            let (mentionCandidates, searchRL) = try await searchOpenPRs(
                query: "is:pr is:open mentions:@me",
                triggerKind: .mention,
                fetchLatestComment: true,
                viewerLogin: request.viewerLogin,
                token: token,
                fingerprints: &updatedFingerprints
            )
            if let searchRL, latestRateLimit == nil {
                latestRateLimit = searchRL
            }
            for candidate in mentionCandidates {
                if candidatesByKey[candidate.dedupeKey] == nil {
                    candidatesByKey[candidate.dedupeKey] = candidate
                }
            }
        }

        let sorted = candidatesByKey.values.sorted { $0.item.createdAt > $1.item.createdAt }
        return PollBatch(
            candidates: sorted,
            nextCursor: nextCursor,
            suggestedPollIntervalSeconds: pollInterval,
            diagnosticMessage: diagnostic,
            wasNotModified: wasNotModified && sorted.isEmpty,
            rateLimit: latestRateLimit,
            updatedPRFingerprints: updatedFingerprints
        )
    }

    /// 解析 `https://github.com/owner/repo/pull/123` 或 `owner/repo#123`
    public static func parsePullRequestReference(_ input: String) -> (repository: String, number: Int)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = try? NSRegularExpression(pattern: #"github\.com/([A-Za-z0-9_.\-]+/[A-Za-z0-9_.\-]+)/pull/(\d+)"#, options: [.caseInsensitive]) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, range: range),
               let repoRange = Range(match.range(at: 1), in: trimmed),
               let numRange = Range(match.range(at: 2), in: trimmed),
               let number = Int(trimmed[numRange]) {
                return (String(trimmed[repoRange]), number)
            }
        }
        if let regex = try? NSRegularExpression(pattern: #"^([A-Za-z0-9_.\-]+/[A-Za-z0-9_.\-]+)#(\d+)$"#) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, range: range),
               let repoRange = Range(match.range(at: 1), in: trimmed),
               let numRange = Range(match.range(at: 2), in: trimmed),
               let number = Int(trimmed[numRange]) {
                return (String(trimmed[repoRange]), number)
            }
        }
        return nil
    }

    /// 按 PR 链接或 `owner/repo#123` 直接拉取真实 GitHub PR（便于手动导入审查与端到端实跑）
    public func fetchPullRequest(reference: String) async throws -> CollaborationItem {
        guard let parsed = Self.parsePullRequestReference(reference) else {
            throw GitHubConnectorError.httpError(
                statusCode: 400,
                message: CoreL10n.string("Please enter a valid GitHub PR URL or owner/repo#number")
            )
        }
        guard let token = await tokenProvider.fetchToken(), !token.isEmpty else {
            throw GitHubConnectorError.missingToken
        }
        let prURL = baseURL.appendingPathComponent("repos/\(parsed.repository)/pulls/\(parsed.number)")
        guard let pr = await fetchPRDetail(url: prURL, token: token) else {
            throw GitHubConnectorError.httpError(
                statusCode: 404,
                message: CoreL10n.format("Could not load %@#%lld. Check repository permissions and PR number.", parsed.repository, parsed.number)
            )
        }
        let dedupeKey = "github:\(parsed.repository)#\(pr.number):manual:\(pr.head.sha.prefix(7))"
        return makeCandidate(
            dedupeKey: dedupeKey,
            repo: parsed.repository,
            pr: pr,
            triggerKind: .reviewRequested,
            actor: pr.user.login,
            commentBody: nil
        ).item
    }

    /// 开始审查时在 PR 或触发评论上添加 👀 表情并返回记录（ADR-009 / ADR-010）
    public func addReaction(_ content: GitHubReactionContent, to item: CollaborationItem) async throws -> StartReactionRecord {
        guard let token = await tokenProvider.fetchToken(), !token.isEmpty else {
            throw GitHubConnectorError.missingToken
        }
        guard let endpoint = GitHubReactionTarget.endpoint(for: item, apiBaseURL: baseURL) else {
            throw GitHubConnectorError.invalidResponse
        }
        var req = makeRequest(url: endpoint, token: token)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["content": content.rawValue])

        let (data, resp) = try await transport.data(for: req)
        if resp.statusCode == 200 || resp.statusCode == 201 {
            guard let decoded = try? JSONDecoder().decode(GHReactionResponse.self, from: data),
                  decoded.id > 0 else {
                throw GitHubConnectorError.invalidResponse
            }
            // 200（已存在）也用本次本地时间，避免上一轮的 review 误撤本轮 👀
            return StartReactionRecord(
                collectionURL: endpoint,
                reactionID: decoded.id,
                addedAt: Date()
            )
        }
        if resp.statusCode == 401 {
            throw GitHubConnectorError.unauthorized
        }
        throw GitHubConnectorError.httpError(
            statusCode: resp.statusCode,
            message: String(data: data, encoding: .utf8) ?? ""
        )
    }

    /// 撤掉 CollabDock 自己添加的 👀 表情（ADR-010：先重校验记录地址，不可信绝不发请求）
    public func removeReaction(_ record: StartReactionRecord, for item: CollaborationItem) async -> ReactionRemovalOutcome {
        guard GitHubReactionTarget.isTrustedRecord(record, for: item, apiBaseURL: baseURL) else {
            return .invalidRecord
        }
        guard let token = await tokenProvider.fetchToken(), !token.isEmpty else {
            return .retryLater
        }
        let deleteURL = record.collectionURL.appendingPathComponent(String(record.reactionID))
        var req = makeRequest(url: deleteURL, token: token)
        req.httpMethod = "DELETE"

        let resp: HTTPURLResponse
        do {
            (_, resp) = try await transport.data(for: req)
        } catch {
            return .retryLater
        }

        switch resp.statusCode {
        case 200, 204:
            return .removed
        case 404:
            return .alreadyGone
        case 401, 403:
            return .rejected
        default:
            return .retryLater
        }
    }

    // MARK: - Private Hydration Helpers

    private func hydrateFromNotificationThread(
        _ thread: GHNotificationThread,
        triggerKind: TriggerKind,
        viewerLogin: String?,
        token: String
    ) async -> PolledCollaborationCandidate? {
        guard let subjectURLStr = thread.subject.url,
              let prAPIURL = URL(string: subjectURLStr) else {
            return nil
        }
        guard let pr = await fetchPRDetail(url: prAPIURL, token: token) else {
            return nil
        }

        let repo = thread.repository.fullName
        var commentBody: String?
        var triggerCommentAPIURL: URL?
        var actor = pr.user.login
        var revisionKey: String
        var viewerIsReviewer = false

        if triggerKind == .reviewRequested {
            // Re-request review 以 pr.head.sha 为去重基线，并在本人提交过 review 后再次被请求时追加请求时间（与 Search 通道保持一致）
            revisionKey = await resolveReviewRequestedRevisionKey(
                repo: repo,
                number: pr.number,
                headSHA: pr.head.sha,
                viewerLogin: viewerLogin,
                token: token
            )
        } else {
            revisionKey = thread.updatedAt
            if let latestCommentStr = thread.subject.latestCommentURL,
               let commentURL = URL(string: latestCommentStr),
               latestCommentStr != subjectURLStr,
               let comment = await fetchSingleComment(url: commentURL, token: token) {
                commentBody = comment.body
                triggerCommentAPIURL = commentURL
                actor = comment.user.login
                revisionKey = "c\(comment.id)"
            }
            if triggerKind == .mention || triggerKind == .threadReply {
                viewerIsReviewer = await resolveViewerIsReviewer(
                    repo: repo,
                    pr: pr,
                    viewerLogin: viewerLogin,
                    token: token
                )
            }
        }

        let dedupeKey = "github:\(repo)#\(pr.number):\(triggerKind.rawValue):\(revisionKey)"
        return makeCandidate(
            dedupeKey: dedupeKey,
            repo: repo,
            pr: pr,
            triggerKind: triggerKind,
            actor: actor,
            commentBody: commentBody,
            triggerCommentAPIURL: triggerCommentAPIURL,
            viewerIsReviewer: viewerIsReviewer
        )
    }

    private func searchOpenPRs(
        query: String,
        triggerKind: TriggerKind,
        fetchLatestComment: Bool,
        viewerLogin: String?,
        token: String,
        fingerprints: inout [String: String]
    ) async throws -> ([PolledCollaborationCandidate], RateLimitSnapshot?) {
        var comps = URLComponents(url: baseURL.appendingPathComponent("search/issues"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "order", value: "desc"),
            URLQueryItem(name: "per_page", value: "10")
        ]
        guard let url = comps?.url else { return ([], nil) }

        let req = makeRequest(url: url, token: token)
        let (data, resp) = try await transport.data(for: req)
        let rl = Self.parseRateLimit(from: resp)

        if let retryAfter = Self.detectRateLimitBackoff(response: resp, rateLimit: rl) {
            throw GitHubConnectorError.rateLimited(retryAfterSeconds: retryAfter)
        }
        if resp.statusCode == 401 {
            throw GitHubConnectorError.unauthorized
        }
        guard resp.statusCode == 200 else {
            return ([], rl)
        }

        let searchResp = (try? JSONDecoder().decode(GHSearchResponse.self, from: data)) ?? GHSearchResponse(items: [])
        var results: [PolledCollaborationCandidate] = []

        for issue in searchResp.items {
            guard let prAPIURLStr = issue.pullRequest?.url,
                  let prAPIURL = URL(string: prAPIURLStr),
                  let repo = Self.extractRepoFullName(fromRepositoryURL: issue.repositoryURL) else {
                continue
            }

            // updated_at 指纹命中：PR 毫无变化时跳过 /pulls 与 /comments 水合，节省 95%+ 配额
            let fpKey = "\(repo)#\(issue.number):\(triggerKind.rawValue)"
            if let updatedAt = issue.updatedAt, !updatedAt.isEmpty, fingerprints[fpKey] == updatedAt {
                continue
            }

            guard let pr = await fetchPRDetail(url: prAPIURL, token: token) else {
                continue
            }

            if let updatedAt = issue.updatedAt ?? pr.updatedAt {
                fingerprints[fpKey] = updatedAt
            }

            var commentBody: String?
            var triggerCommentAPIURL: URL?
            var actor = pr.user.login
            var revisionKey = pr.head.sha
            var viewerIsReviewer = false

            if fetchLatestComment, let commentsURLStr = issue.commentsURL, let commentsURL = URL(string: commentsURLStr) {
                if let latest = await fetchLatestIssueComment(url: commentsURL, token: token) {
                    commentBody = latest.body
                    triggerCommentAPIURL = baseURL.appendingPathComponent("repos/\(repo)/issues/comments/\(latest.id)")
                    actor = latest.user.login
                    revisionKey = "c\(latest.id)"
                } else if let prBody = issue.body, !prBody.isEmpty {
                    commentBody = prBody
                    revisionKey = "prbody-\(pr.head.sha)"
                }
            } else if triggerKind == .reviewRequested {
                revisionKey = await resolveReviewRequestedRevisionKey(
                    repo: repo,
                    number: pr.number,
                    headSHA: pr.head.sha,
                    viewerLogin: viewerLogin,
                    token: token
                )
            }

            if triggerKind == .mention || triggerKind == .threadReply {
                viewerIsReviewer = await resolveViewerIsReviewer(
                    repo: repo,
                    pr: pr,
                    viewerLogin: viewerLogin,
                    token: token
                )
            }

            let dedupeKey = "github:\(repo)#\(pr.number):\(triggerKind.rawValue):\(revisionKey)"
            results.append(
                makeCandidate(
                    dedupeKey: dedupeKey,
                    repo: repo,
                    pr: pr,
                    triggerKind: triggerKind,
                    actor: actor,
                    commentBody: commentBody,
                    triggerCommentAPIURL: triggerCommentAPIURL,
                    viewerIsReviewer: viewerIsReviewer
                )
            )
        }
        return (results, rl)
    }

    private func resolveReviewRequestedRevisionKey(
        repo: String,
        number: Int,
        headSHA: String,
        viewerLogin: String?,
        token: String
    ) async -> String {
        guard let viewer = viewerLogin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !viewer.isEmpty else {
            return headSHA
        }
        guard let events = await fetchIssueTimeline(repo: repo, number: number, token: token),
              let reRequestAt = Self.reRequestTimestampAfterLatestReview(in: events, viewerLogin: viewer) else {
            return headSHA
        }
        return "\(headSHA)@\(reRequestAt)"
    }

    private static func reRequestTimestampAfterLatestReview(
        in events: [GHTimelineEvent],
        viewerLogin: String
    ) -> String? {
        let target = viewerLogin.lowercased()
        var latestReviewDate: Date?

        for event in events where event.event?.lowercased() == "reviewed" {
            guard event.user?.login?.lowercased() == target else { continue }
            if event.state?.lowercased() == "pending" { continue }
            guard let submittedStr = event.submittedAt ?? event.createdAt,
                  let submittedDate = parseISO8601(submittedStr) else {
                continue
            }
            if latestReviewDate == nil || submittedDate > latestReviewDate! {
                latestReviewDate = submittedDate
            }
        }

        guard let latestReviewDate else { return nil }

        var latestReRequest: (date: Date, raw: String)?
        for event in events where event.event?.lowercased() == "review_requested" {
            guard event.requestedReviewer?.login?.lowercased() == target else { continue }
            guard let raw = event.createdAt,
                  let date = parseISO8601(raw),
                  date > latestReviewDate else {
                continue
            }
            if latestReRequest == nil || date > latestReRequest!.date {
                latestReRequest = (date, raw)
            }
        }

        return latestReRequest?.raw
    }

    /// 判定当前用户是否为该 PR 的 reviewer（仍在 `requested_reviewers` 中，或已在 timeline 提交过非 pending 的 review）
    private func resolveViewerIsReviewer(
        repo: String,
        pr: GHPullRequestDetail,
        viewerLogin: String?,
        token: String
    ) async -> Bool {
        guard let viewer = viewerLogin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !viewer.isEmpty else {
            return false
        }
        let target = viewer.lowercased()
        if let requested = pr.requestedReviewers,
           requested.contains(where: { $0.login?.lowercased() == target }) {
            return true
        }
        guard let events = await fetchIssueTimeline(repo: repo, number: pr.number, token: token) else {
            return false
        }
        return Self.hasSubmittedReview(in: events, viewerLogin: viewer)
    }

    private static func hasSubmittedReview(
        in events: [GHTimelineEvent],
        viewerLogin: String
    ) -> Bool {
        let target = viewerLogin.lowercased()
        return events.contains { event in
            guard event.event?.lowercased() == "reviewed",
                  event.user?.login?.lowercased() == target else {
                return false
            }
            return event.state?.lowercased() != "pending"
        }
    }

    private func makeCandidate(
        dedupeKey: String,
        repo: String,
        pr: GHPullRequestDetail,
        triggerKind: TriggerKind,
        actor: String,
        commentBody: String?,
        triggerCommentAPIURL: URL? = nil,
        viewerIsReviewer: Bool = false
    ) -> PolledCollaborationCandidate {
        let prURL = URL(string: pr.htmlURL) ?? URL(string: "https://github.com/\(repo)/pull/\(pr.number)")!
        let createdAt = Self.parseISO8601(pr.updatedAt ?? pr.createdAt) ?? Date()

        let event = IncomingCollaborationEvent(
            platform: .github,
            scope: repo,
            externalRef: "#\(pr.number)",
            triggerKind: triggerKind,
            actor: actor,
            isDraftItem: pr.draft ?? false,
            body: commentBody,
            viewerIsReviewer: viewerIsReviewer
        )

        let item = CollaborationItem(
            id: dedupeKey,
            platform: .github,
            itemKind: .pullRequest,
            scope: repo,
            externalRef: "#\(pr.number)",
            title: pr.title,
            url: prURL,
            author: pr.user.login,
            triggeredBy: actor,
            triggerKind: triggerKind,
            triggerBody: commentBody,
            payload: .codeChange(
                CodeChangePayload(
                    repository: repo,
                    number: pr.number,
                    baseRef: pr.base.ref,
                    headRef: pr.head.ref,
                    headSHA: pr.head.sha,
                    additions: pr.additions ?? 0,
                    deletions: pr.deletions ?? 0,
                    changedFiles: pr.changedFiles ?? 0,
                    isDraft: pr.draft ?? false
                )
            ),
            createdAt: createdAt,
            triggerCommentAPIURL: triggerCommentAPIURL
        )

        return PolledCollaborationCandidate(dedupeKey: dedupeKey, event: event, item: item)
    }

    private func fetchPRDetail(url: URL, token: String) async -> GHPullRequestDetail? {
        let req = makeRequest(url: url, token: token)
        guard let (data, resp) = try? await transport.data(for: req), resp.statusCode == 200 else {
            return nil
        }
        return try? JSONDecoder().decode(GHPullRequestDetail.self, from: data)
    }

    private func fetchSingleComment(url: URL, token: String) async -> GHComment? {
        let req = makeRequest(url: url, token: token)
        guard let (data, resp) = try? await transport.data(for: req), resp.statusCode == 200 else {
            return nil
        }
        return try? JSONDecoder().decode(GHComment.self, from: data)
    }

    private func fetchLatestIssueComment(url: URL, token: String) async -> GHComment? {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "per_page", value: "20")
        ]
        guard let finalURL = comps?.url else { return nil }
        let req = makeRequest(url: finalURL, token: token)
        guard let (data, resp) = try? await transport.data(for: req), resp.statusCode == 200 else {
            return nil
        }
        let comments = (try? JSONDecoder().decode([GHComment].self, from: data)) ?? []
        return comments.last
    }

    private func fetchIssueTimeline(repo: String, number: Int, token: String) async -> [GHTimelineEvent]? {
        let base = baseURL.appendingPathComponent("repos/\(repo)/issues/\(number)/timeline")
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "per_page", value: "100")
        ]
        guard let finalURL = comps?.url else { return nil }
        let req = makeRequest(url: finalURL, token: token)
        guard let (data, resp) = try? await transport.data(for: req), resp.statusCode == 200 else {
            return nil
        }
        return try? JSONDecoder().decode([GHTimelineEvent].self, from: data)
    }

    private func makeRequest(url: URL, token: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("CollabDock/0.1", forHTTPHeaderField: "User-Agent")
        return req
    }

    private func mapNotificationReason(_ reason: String) -> TriggerKind? {
        switch reason {
        case "mention": return .mention
        case "review_requested": return .reviewRequested
        case "team_mention": return .teamMention
        case "assign": return .assigned
        default: return nil
        }
    }

    public static func extractRepoFullName(fromRepositoryURL urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 3, parts[0] == "repos" else { return nil }
        return "\(parts[1])/\(parts[2])"
    }

    public static func parseRateLimit(from response: HTTPURLResponse) -> RateLimitSnapshot? {
        guard let limitStr = response.value(forHTTPHeaderField: "X-RateLimit-Limit"),
              let remStr = response.value(forHTTPHeaderField: "X-RateLimit-Remaining"),
              let limit = Int(limitStr),
              let remaining = Int(remStr) else {
            return nil
        }
        let resetDate: Date?
        if let resetStr = response.value(forHTTPHeaderField: "X-RateLimit-Reset"),
           let epoch = TimeInterval(resetStr) {
            resetDate = Date(timeIntervalSince1970: epoch)
        } else {
            resetDate = nil
        }
        return RateLimitSnapshot(limit: limit, remaining: remaining, resetAt: resetDate)
    }

    public static func detectRateLimitBackoff(
        response: HTTPURLResponse,
        rateLimit: RateLimitSnapshot?,
        now: Date = Date()
    ) -> Int? {
        guard response.statusCode == 429 || response.statusCode == 403 else { return nil }
        if let retryHeader = response.value(forHTTPHeaderField: "Retry-After"),
           let secs = Int(retryHeader), secs > 0 {
            return secs
        }
        if response.statusCode == 429 {
            return 120
        }
        if let rateLimit, rateLimit.remaining == 0 {
            if let resetAt = rateLimit.resetAt {
                return max(60, Int(ceil(resetAt.timeIntervalSince(now))))
            }
            return 300
        }
        return nil
    }

    private static func parseISO8601(_ str: String?) -> Date? {
        guard let str else { return nil }
        let formatter = ISO8601DateFormatter()
        if let d = formatter.date(from: str) {
            return d
        }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: str)
    }

    // MARK: - GraphQL 批量同步活跃 PR 状态（Approve / Merged / Closed 自动归档，Request Changes 保留跟进，关联 ITER-017）

    public struct PRRemoteReviewEntry: Equatable, Sendable {
        public let state: String
        public let authorLogin: String
        public let submittedAt: Date?
        public let commitOID: String?

        public init(state: String, authorLogin: String, submittedAt: Date?, commitOID: String?) {
            self.state = state
            self.authorLogin = authorLogin
            self.submittedAt = submittedAt
            self.commitOID = commitOID
        }
    }

    public struct PRRemoteCommentEntry: Equatable, Sendable {
        public let authorLogin: String
        public let createdAt: Date?

        public init(authorLogin: String, createdAt: Date?) {
            self.authorLogin = authorLogin
            self.createdAt = createdAt
        }
    }

    public struct PRRemoteStatusSnapshot: Equatable, Sendable {
        public let repository: String
        public let number: Int
        public let state: String
        public let merged: Bool
        public let headRefOID: String?
        public let reviews: [PRRemoteReviewEntry]
        public let comments: [PRRemoteCommentEntry]

        public init(
            repository: String,
            number: Int,
            state: String,
            merged: Bool,
            headRefOID: String?,
            reviews: [PRRemoteReviewEntry],
            comments: [PRRemoteCommentEntry] = []
        ) {
            self.repository = repository
            self.number = number
            self.state = state
            self.merged = merged
            self.headRefOID = headRefOID
            self.reviews = reviews
            self.comments = comments
        }
    }

    public struct PRSyncEvaluation: Equatable, Sendable {
        public let completionReason: TaskCompletionReason?
        public let latestViewerVerdict: String?

        public init(completionReason: TaskCompletionReason?, latestViewerVerdict: String?) {
            self.completionReason = completionReason
            self.latestViewerVerdict = latestViewerVerdict
        }
    }

    /// 一次 GraphQL 请求批量查询收件箱中全部活跃 GitHub PR 的合并/关闭状态与本人最新 Review 结论（收件箱为空时零请求）
    public func fetchPRStatusSnapshots(
        targets: [PRStateReconciler.Target]
    ) async throws -> PRStatusBatchResult {
        guard !targets.isEmpty,
              let token = await tokenProvider.fetchToken(),
              !token.isEmpty else {
            return PRStatusBatchResult()
        }

        // 去重并做严格的 owner/name 白名单校验
        var uniqueTargets: [(key: String, owner: String, name: String, number: Int, repository: String)] = []
        var seen: Set<String> = []
        let validSegment = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        for t in targets {
            let parts = t.repository.split(separator: "/").map(String.init)
            guard parts.count == 2,
                  parts[0].unicodeScalars.allSatisfy({ validSegment.contains($0) }),
                  parts[1].unicodeScalars.allSatisfy({ validSegment.contains($0) }),
                  t.number > 0 else {
                continue
            }
            let normalizedRepo = "\(parts[0])/\(parts[1])"
            let key = PRStateReconciler.key(repository: normalizedRepo, number: t.number)
            if seen.insert(key).inserted {
                uniqueTargets.append((key, parts[0], parts[1], t.number, normalizedRepo))
            }
        }
        guard !uniqueTargets.isEmpty else { return PRStatusBatchResult() }

        var queryFields: [String] = ["viewer { login }"]
        for (idx, t) in uniqueTargets.prefix(25).enumerated() {
            queryFields.append("""
            pr\(idx): repository(owner: "\(t.owner)", name: "\(t.name)") {
              pullRequest(number: \(t.number)) {
                state
                merged
                headRefOid
                reviews(last: 20) {
                  nodes {
                    state
                    submittedAt
                    author { login }
                    commit { oid }
                  }
                }
                comments(last: 20) {
                  nodes {
                    author { login }
                    createdAt
                  }
                }
              }
            }
            """)
        }

        let query = "query {\n" + queryFields.joined(separator: "\n") + "\n}"
        let graphqlURL = baseURL.appendingPathComponent("graphql")
        var req = makeRequest(url: graphqlURL, token: token)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["query": query]) else {
            return PRStatusBatchResult()
        }
        req.httpBody = body

        guard let (data, resp) = try? await transport.data(for: req),
              (200...299).contains(resp.statusCode) else {
            return PRStatusBatchResult()
        }
        let parsed = Self.parseGraphQLPRStatusResponse(
            data: data,
            targets: uniqueTargets.prefix(25).map { (key: $0.key, repository: $0.repository, number: $0.number) }
        )
        return PRStatusBatchResult(viewerLogin: parsed.viewerLogin, snapshots: parsed.snapshots)
    }

    public static func parseGraphQLPRStatusResponse(
        data: Data,
        targets: [(key: String, repository: String, number: Int)]
    ) -> (viewerLogin: String?, snapshots: [String: PRRemoteStatusSnapshot]) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dataObj = root["data"] as? [String: Any] else {
            return (nil, [:])
        }
        let viewerLogin = (dataObj["viewer"] as? [String: Any])?["login"] as? String
        var snapshots: [String: PRRemoteStatusSnapshot] = [:]

        for (idx, target) in targets.enumerated() {
            guard let repoObj = dataObj["pr\(idx)"] as? [String: Any],
                  let prObj = repoObj["pullRequest"] as? [String: Any] else {
                continue
            }
            let state = (prObj["state"] as? String ?? "OPEN").uppercased()
            let merged = (prObj["merged"] as? Bool) ?? (state == "MERGED")
            let headRefOID = prObj["headRefOid"] as? String

            let reviewNodes = ((prObj["reviews"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
            let reviews: [PRRemoteReviewEntry] = reviewNodes.compactMap { node in
                guard let rState = node["state"] as? String,
                      let authorLogin = (node["author"] as? [String: Any])?["login"] as? String else {
                    return nil
                }
                let submitted = parseISO8601(node["submittedAt"] as? String)
                let oid = (node["commit"] as? [String: Any])?["oid"] as? String
                return PRRemoteReviewEntry(
                    state: rState.uppercased(),
                    authorLogin: authorLogin,
                    submittedAt: submitted,
                    commitOID: oid
                )
            }

            let commentNodes = ((prObj["comments"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
            let comments: [PRRemoteCommentEntry] = commentNodes.compactMap { node in
                guard let authorLogin = (node["author"] as? [String: Any])?["login"] as? String else {
                    return nil
                }
                let createdAt = parseISO8601(node["createdAt"] as? String)
                return PRRemoteCommentEntry(authorLogin: authorLogin, createdAt: createdAt)
            }

            snapshots[target.key] = PRRemoteStatusSnapshot(
                repository: target.repository,
                number: target.number,
                state: state,
                merged: merged,
                headRefOID: headRefOID,
                reviews: reviews,
                comments: comments
            )
        }
        return (viewerLogin, snapshots)
    }

    /// 精确判定 PR 是否应自动归档：仅 `APPROVED`（对应本轮 commit 或入箱后提交）与 `MERGED / CLOSED` 自动归档；`CHANGES_REQUESTED` 保留在收件箱继续跟进
    public static func evaluatePRAutoCompletion(
        item: CollaborationItem,
        snapshot: PRRemoteStatusSnapshot,
        viewerLogin: String
    ) -> PRSyncEvaluation {
        if snapshot.merged || snapshot.state == "MERGED" {
            return PRSyncEvaluation(completionReason: .prMerged, latestViewerVerdict: "MERGED")
        }
        if snapshot.state == "CLOSED" {
            return PRSyncEvaluation(completionReason: .prClosed, latestViewerVerdict: "CLOSED")
        }

        let targetLogin = viewerLogin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !targetLogin.isEmpty else {
            return PRSyncEvaluation(completionReason: nil, latestViewerVerdict: nil)
        }

        // 仅取当前用户已提交的决定性结论（忽略 PENDING 草稿与普通 COMMENTED，保留 DISMISSED 以防旧批准被驳回后误判）
        let decisiveStates: Set<String> = ["APPROVED", "CHANGES_REQUESTED", "DISMISSED"]
        let myReviews = snapshot.reviews
            .filter { $0.authorLogin.lowercased() == targetLogin && decisiveStates.contains($0.state) }
            .sorted { ($0.submittedAt ?? .distantPast) < ($1.submittedAt ?? .distantPast) }

        guard let latest = myReviews.last else {
            return PRSyncEvaluation(completionReason: nil, latestViewerVerdict: nil)
        }

        let itemHeadSHA: String? = {
            if case .codeChange(let code) = item.payload {
                return code.headSHA.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }()

        // 同提交复审（本轮 headSHA 与上一轮已审查 SHA 相同）：不可按 commit OID 匹配，否则会继承上一轮在同 SHA 上留下的旧 verdict
        let isSameCommitFollowUp: Bool = {
            guard let prev = item.previousReview else { return false }
            let prevSHA = prev.reviewedHeadSHA.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prevSHA.isEmpty, let sha = itemHeadSHA, !sha.isEmpty else { return false }
            return prevSHA.lowercased() == sha.lowercased()
        }()

        // 防多轮复审误杀：
        // - 同提交复审：仅接受晚于上一轮审查且不早于本轮入箱时间的新 review
        // - 其余情况：命中当前轮次 commit 或提交时间不早于本轮入箱时间
        let matchesCurrentRound: Bool = {
            if isSameCommitFollowUp {
                guard let submitted = latest.submittedAt else { return false }
                if let prevReviewedAt = item.previousReview?.reviewedAt, submitted <= prevReviewedAt {
                    return false
                }
                return submitted >= item.createdAt
            }
            if let sha = itemHeadSHA, !sha.isEmpty, let oid = latest.commitOID, oid.lowercased() == sha.lowercased() {
                return true
            }
            if let liveHead = snapshot.headRefOID, !liveHead.isEmpty, let oid = latest.commitOID,
               oid.lowercased() == liveHead.lowercased(),
               (itemHeadSHA?.isEmpty ?? true) || itemHeadSHA?.lowercased() == liveHead.lowercased() {
                return true
            }
            if let submitted = latest.submittedAt, submitted >= item.createdAt.addingTimeInterval(-60) {
                return true
            }
            return false
        }()

        guard matchesCurrentRound else {
            return PRSyncEvaluation(completionReason: nil, latestViewerVerdict: nil)
        }

        if latest.state == "APPROVED" {
            return PRSyncEvaluation(completionReason: .prApproved, latestViewerVerdict: "APPROVED")
        }
        if latest.state == "CHANGES_REQUESTED" {
            // Request Changes 不自动完成，保留在收件箱继续跟进
            return PRSyncEvaluation(completionReason: nil, latestViewerVerdict: "CHANGES_REQUESTED")
        }
        return PRSyncEvaluation(completionReason: nil, latestViewerVerdict: nil)
    }

    // MARK: - 「我的 PR」只读搜索 + 批量 GraphQL 详情拉取（关联 PR #31）

    /// 搜索当前用户发起且仍开启的 PR（包含 Draft）
    public static let authoredOpenPRsSearchQuery = "is:pr is:open author:@me"

    private static let validRepoSegmentChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
    )

    private static func isValidRepoSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty, segment != ".", segment != ".." else { return false }
        return segment.unicodeScalars.allSatisfy { validRepoSegmentChars.contains($0) }
    }

    private static func validatedOwnerAndName(fromRepositoryURL urlString: String) -> (owner: String, name: String)? {
        guard let url = URL(string: urlString) else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 3, parts[0] == "repos" else { return nil }
        let owner = parts[1]
        let name = parts[2]
        guard isValidRepoSegment(owner), isValidRepoSegment(name) else { return nil }
        return (owner, name)
    }

    private static func validatedTarget(fromAuthoredID id: String) -> (owner: String, name: String, number: Int, repository: String)? {
        let hashParts = id.split(separator: "#", omittingEmptySubsequences: false)
        guard hashParts.count == 2,
              let number = Int(hashParts[1]),
              number > 0 else {
            return nil
        }
        let repoParts = hashParts[0].split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard repoParts.count == 2,
              isValidRepoSegment(repoParts[0]),
              isValidRepoSegment(repoParts[1]) else {
            return nil
        }
        return (repoParts[0], repoParts[1], number, "\(repoParts[0])/\(repoParts[1])")
    }

    /// 只读拉取当前用户发起的 PR：先 `GET /search/issues`，跳过 `updated_at` 未变的 PR，再以每批最多 25 条调用 `POST /graphql`
    public func fetchAuthoredPullRequests(
        _ request: AuthoredPRFetchRequest
    ) async throws -> AuthoredPRFetchResult {
        guard let token = await tokenProvider.fetchToken(), !token.isEmpty else {
            throw GitHubConnectorError.missingToken
        }

        var comps = URLComponents(url: baseURL.appendingPathComponent("search/issues"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "q", value: Self.authoredOpenPRsSearchQuery),
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "order", value: "desc"),
            URLQueryItem(name: "per_page", value: "50")
        ]
        guard let searchURL = comps?.url else {
            throw GitHubConnectorError.invalidResponse
        }

        let searchReq = makeRequest(url: searchURL, token: token)
        let (searchData, searchResp) = try await transport.data(for: searchReq)
        let searchRL = Self.parseRateLimit(from: searchResp)
        if let retryAfter = Self.detectRateLimitBackoff(response: searchResp, rateLimit: searchRL) {
            throw GitHubConnectorError.rateLimited(retryAfterSeconds: retryAfter)
        }
        if searchResp.statusCode == 401 {
            throw GitHubConnectorError.unauthorized
        }
        guard (200...299).contains(searchResp.statusCode) else {
            throw GitHubConnectorError.httpError(
                statusCode: searchResp.statusCode,
                message: String(data: searchData, encoding: .utf8) ?? ""
            )
        }
        guard let searchDecoded = try? JSONDecoder().decode(GHSearchResponse.self, from: searchData) else {
            throw GitHubConnectorError.invalidResponse
        }

        struct GraphQLTarget {
            let key: String
            let owner: String
            let name: String
            let number: Int
            let repository: String
        }

        var seenInSearch: Set<String> = []
        var searchFingerprints: [String: String] = [:]
        var unchangedOpenIDs: [String] = []
        var graphQLTargets: [GraphQLTarget] = []
        var queuedTargetKeys: Set<String> = []

        for issue in searchDecoded.items {
            guard issue.number > 0,
                  let (owner, name) = Self.validatedOwnerAndName(fromRepositoryURL: issue.repositoryURL) else {
                continue
            }
            let repo = "\(owner)/\(name)"
            let id = AuthoredPullRequest.makeID(repository: repo, number: issue.number)
            seenInSearch.insert(id)
            if let updatedAt = issue.updatedAt, !updatedAt.isEmpty {
                searchFingerprints[id] = updatedAt
                if request.knownFingerprints[id] == updatedAt {
                    unchangedOpenIDs.append(id)
                    continue
                }
            }
            if queuedTargetKeys.insert(id).inserted {
                graphQLTargets.append(GraphQLTarget(key: id, owner: owner, name: name, number: issue.number, repository: repo))
            }
        }

        for trackedID in request.trackedOpenIDs where !seenInSearch.contains(trackedID) {
            guard let parsed = Self.validatedTarget(fromAuthoredID: trackedID) else { continue }
            let id = AuthoredPullRequest.makeID(repository: parsed.repository, number: parsed.number)
            if queuedTargetKeys.insert(id).inserted {
                graphQLTargets.append(GraphQLTarget(
                    key: id,
                    owner: parsed.owner,
                    name: parsed.name,
                    number: parsed.number,
                    repository: parsed.repository
                ))
            }
        }

        guard !graphQLTargets.isEmpty else {
            return AuthoredPRFetchResult(
                viewerLogin: nil,
                refreshed: [],
                unchangedOpenIDs: unchangedOpenIDs,
                finalStates: [:]
            )
        }

        let graphqlURL = baseURL.appendingPathComponent("graphql")
        let batchSize = 25
        var viewerLogin: String?
        var refreshed: [AuthoredPullRequest] = []
        var finalStates: [String: AuthoredPRState] = [:]

        for start in stride(from: 0, to: graphQLTargets.count, by: batchSize) {
            let end = min(start + batchSize, graphQLTargets.count)
            let chunk = Array(graphQLTargets[start..<end])

            var queryFields: [String] = ["viewer { login }"]
            for (idx, target) in chunk.enumerated() {
                queryFields.append("""
                pr\(idx): repository(owner: "\(target.owner)", name: "\(target.name)") {
                  pullRequest(number: \(target.number)) {
                    title
                    url
                    state
                    isDraft
                    updatedAt
                    reviewDecision
                    reviews(last: 50) {
                      nodes {
                        state
                        submittedAt
                        body
                        author {
                          __typename
                          login
                        }
                      }
                    }
                    reviewRequests(first: 20) {
                      nodes {
                        requestedReviewer {
                          __typename
                          ... on User { login }
                          ... on Team { name }
                        }
                      }
                    }
                    comments {
                      totalCount
                    }
                    reviewThreads(first: 100) {
                      totalCount
                      nodes {
                        isResolved
                      }
                    }
                  }
                }
                """)
            }

            let query = "query {\n" + queryFields.joined(separator: "\n") + "\n}"
            var req = makeRequest(url: graphqlURL, token: token)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query])

            let (data, resp) = try await transport.data(for: req)
            let rl = Self.parseRateLimit(from: resp)
            if let retryAfter = Self.detectRateLimitBackoff(response: resp, rateLimit: rl) {
                throw GitHubConnectorError.rateLimited(retryAfterSeconds: retryAfter)
            }
            if resp.statusCode == 401 {
                throw GitHubConnectorError.unauthorized
            }
            guard (200...299).contains(resp.statusCode) else {
                throw GitHubConnectorError.httpError(
                    statusCode: resp.statusCode,
                    message: String(data: data, encoding: .utf8) ?? ""
                )
            }
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  root["data"] is [String: Any] else {
                throw GitHubConnectorError.invalidResponse
            }

            let targetTuples = chunk.map { (key: $0.key, repository: $0.repository, number: $0.number) }
            let parsed = Self.parseAuthoredPRDetails(
                data: data,
                targets: targetTuples,
                fingerprints: searchFingerprints
            )
            if viewerLogin == nil {
                viewerLogin = parsed.viewerLogin
            }
            for target in chunk {
                guard let pr = parsed.pullRequests[target.key] else { continue }
                if pr.state == .open {
                    refreshed.append(pr)
                } else {
                    finalStates[pr.id] = pr.state
                }
            }
        }

        return AuthoredPRFetchResult(
            viewerLogin: viewerLogin,
            refreshed: refreshed,
            unchangedOpenIDs: unchangedOpenIDs,
            finalStates: finalStates
        )
    }

    /// 解析批量 GraphQL 返回的「我的 PR」详情：保留最近全部有效 review（由旧到新，排除本人与 PENDING），标记机器人、待审人与讨论计数
    public static func parseAuthoredPRDetails(
        data: Data,
        targets: [(key: String, repository: String, number: Int)],
        fingerprints: [String: String] = [:]
    ) -> (viewerLogin: String?, pullRequests: [String: AuthoredPullRequest]) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dataObj = root["data"] as? [String: Any] else {
            return (nil, [:])
        }
        let viewerLogin = (dataObj["viewer"] as? [String: Any])?["login"] as? String
        let viewerLower = viewerLogin?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var pullRequests: [String: AuthoredPullRequest] = [:]

        for (idx, target) in targets.enumerated() {
            guard let repoObj = dataObj["pr\(idx)"] as? [String: Any],
                  let prObj = repoObj["pullRequest"] as? [String: Any] else {
                continue
            }

            let title = (prObj["title"] as? String) ?? ""
            let fallbackURL = URL(string: "https://github.com/\(target.repository)/pull/\(target.number)")!
            let url = (prObj["url"] as? String).flatMap(URL.init(string:)) ?? fallbackURL

            let rawState = ((prObj["state"] as? String) ?? "OPEN").uppercased()
            let state: AuthoredPRState = switch rawState {
            case "MERGED": .merged
            case "CLOSED": .closed
            default: .open
            }

            let isDraft = (prObj["isDraft"] as? Bool) ?? false
            let reviewDecision: String? = {
                guard let raw = prObj["reviewDecision"] as? String else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }()

            let updatedAt: String = {
                if let fp = fingerprints[target.key], !fp.isEmpty {
                    return fp
                }
                return (prObj["updatedAt"] as? String) ?? ""
            }()

            let reviewNodes = ((prObj["reviews"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
            var reviews: [AuthoredReview] = []
            for node in reviewNodes {
                guard let stateStr = (node["state"] as? String)?.uppercased(),
                      stateStr != "PENDING" else {
                    continue
                }
                let reviewState: AuthoredReviewState
                switch stateStr {
                case "APPROVED": reviewState = .approved
                case "CHANGES_REQUESTED": reviewState = .changesRequested
                case "COMMENTED": reviewState = .commented
                case "DISMISSED": reviewState = .dismissed
                default: continue
                }

                guard let author = node["author"] as? [String: Any],
                      let login = author["login"] as? String,
                      !login.isEmpty else {
                    continue
                }
                if let viewerLower, !viewerLower.isEmpty, login.lowercased() == viewerLower {
                    continue
                }
                guard let submittedAt = parseISO8601(node["submittedAt"] as? String) else {
                    continue
                }
                let typeName = (author["__typename"] as? String) ?? ""
                let isBot = (typeName == "Bot") || login.lowercased().hasSuffix("[bot]")
                let excerpt = extractReviewExcerpt(from: node["body"] as? String)

                reviews.append(AuthoredReview(
                    login: login,
                    isBot: isBot,
                    state: reviewState,
                    submittedAt: submittedAt,
                    bodyExcerpt: excerpt
                ))
            }

            let reqNodes = ((prObj["reviewRequests"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
            var pendingReviewers: [String] = []
            var seenPending: Set<String> = []
            for node in reqNodes {
                guard let requested = node["requestedReviewer"] as? [String: Any] else { continue }
                let displayName = (requested["login"] as? String) ?? (requested["name"] as? String)
                guard let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else {
                    continue
                }
                if seenPending.insert(name.lowercased()).inserted {
                    pendingReviewers.append(name)
                }
            }

            let issueComments = ((prObj["comments"] as? [String: Any])?["totalCount"] as? NSNumber)?.intValue ?? 0
            let reviewThreadsObj = prObj["reviewThreads"] as? [String: Any]
            let reviewThreadTotal = (reviewThreadsObj?["totalCount"] as? NSNumber)?.intValue ?? 0
            let commentCount = issueComments + reviewThreadTotal

            let threadNodes = (reviewThreadsObj?["nodes"] as? [[String: Any]]) ?? []
            let unresolvedThreadCount = threadNodes.reduce(into: 0) { count, node in
                if (node["isResolved"] as? Bool) == false {
                    count += 1
                }
            }

            pullRequests[target.key] = AuthoredPullRequest(
                repository: target.repository,
                number: target.number,
                title: title,
                url: url,
                isDraft: isDraft,
                state: state,
                reviewDecision: reviewDecision,
                reviews: reviews,
                pendingReviewers: pendingReviewers,
                commentCount: commentCount,
                unresolvedThreadCount: unresolvedThreadCount,
                updatedAt: updatedAt
            )
        }

        return (viewerLogin, pullRequests)
    }

    private static func extractReviewExcerpt(from rawBody: String?) -> String? {
        guard let rawBody else { return nil }
        for rawLine in rawBody.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.count > 120 {
                return String(trimmed.prefix(120)) + "…"
            }
            return trimmed
        }
        return nil
    }
}

// MARK: - GitHub REST API DTOs

private struct GHNotificationThread: Decodable {
    let id: String
    let reason: String
    let updatedAt: String
    let subject: Subject
    let repository: Repository

    enum CodingKeys: String, CodingKey {
        case id, reason, subject, repository
        case updatedAt = "updated_at"
    }

    struct Subject: Decodable {
        let title: String
        let url: String?
        let latestCommentURL: String?
        let type: String

        enum CodingKeys: String, CodingKey {
            case title, url, type
            case latestCommentURL = "latest_comment_url"
        }
    }

    struct Repository: Decodable {
        let fullName: String
        enum CodingKeys: String, CodingKey {
            case fullName = "full_name"
        }
    }
}

private struct GHSearchResponse: Decodable {
    let items: [GHSearchIssueItem]
}

private struct GHSearchIssueItem: Decodable {
    let number: Int
    let title: String
    let body: String?
    let updatedAt: String?
    let repositoryURL: String
    let commentsURL: String?
    let pullRequest: PullRequestLinks?

    enum CodingKeys: String, CodingKey {
        case number, title, body
        case updatedAt = "updated_at"
        case repositoryURL = "repository_url"
        case commentsURL = "comments_url"
        case pullRequest = "pull_request"
    }

    struct PullRequestLinks: Decodable {
        let url: String?
    }
}

private struct GHPullRequestDetail: Decodable {
    let number: Int
    let title: String
    let htmlURL: String
    let draft: Bool?
    let additions: Int?
    let deletions: Int?
    let changedFiles: Int?
    let createdAt: String?
    let updatedAt: String?
    let user: GHUser
    let requestedReviewers: [GHOptionalUser]?
    let base: GHRef
    let head: GHRef

    enum CodingKeys: String, CodingKey {
        case number, title, draft, additions, deletions, user, base, head
        case htmlURL = "html_url"
        case changedFiles = "changed_files"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case requestedReviewers = "requested_reviewers"
    }
}

private struct GHUser: Decodable {
    let login: String
}

private struct GHRef: Decodable {
    let ref: String
    let sha: String
}

private struct GHComment: Decodable {
    let id: Int
    let body: String
    let user: GHUser
}

private struct GHReactionResponse: Decodable {
    let id: Int
}

private struct GHOptionalUser: Decodable {
    let login: String?
}

private struct GHTimelineEvent: Decodable {
    let event: String?
    let createdAt: String?
    let submittedAt: String?
    let state: String?
    let user: GHOptionalUser?
    let requestedReviewer: GHOptionalUser?

    enum CodingKeys: String, CodingKey {
        case event, state, user
        case createdAt = "created_at"
        case submittedAt = "submitted_at"
        case requestedReviewer = "requested_reviewer"
    }
}

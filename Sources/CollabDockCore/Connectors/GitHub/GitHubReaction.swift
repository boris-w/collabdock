import Foundation

/// GitHub 表情反应内容（ADR-009 / ADR-010：CollabDock 仅使用 `eyes` 👀 表示「审查进行中」）
public enum GitHubReactionContent: String, Codable, Hashable, Sendable {
    case eyes
}

/// CollabDock 为单次审查添加的 👀 反应记录（ADR-010：仅撤掉自己加的那个，以本地添加时间为分界）
public struct StartReactionRecord: Codable, Hashable, Sendable {
    public let collectionURL: URL
    public let reactionID: Int
    public let addedAt: Date

    public init(collectionURL: URL, reactionID: Int, addedAt: Date) {
        self.collectionURL = collectionURL
        self.reactionID = reactionID
        self.addedAt = addedAt
    }
}

/// 撤掉 👀 表情反应的执行结果（仅临时失败保留记录待后续重试）
public enum ReactionRemovalOutcome: Equatable, Hashable, Sendable {
    case removed
    case alreadyGone
    case rejected
    case invalidRecord
    case retryLater

    /// 是否应清掉本地保存的 `StartReactionRecord`（仅 `.retryLater` 保留以便下轮同步重试）
    public var clearsRecord: Bool {
        switch self {
        case .removed, .alreadyGone, .rejected, .invalidRecord:
            return true
        case .retryLater:
            return false
        }
    }
}

/// 开始审查时添加 👀、审查结束/停止/回应落库后撤掉自己所加 👀 的协议（ADR-009 / ADR-010）
public protocol PullRequestReacting: Sendable {
    func addReaction(_ content: GitHubReactionContent, to item: CollaborationItem) async throws -> StartReactionRecord
    func removeReaction(_ record: StartReactionRecord, for item: CollaborationItem) async -> ReactionRemovalOutcome
}

/// 严格校验并生成 GitHub Reaction 写入端点：绝不把 token 发往非配置 API 主机或异常路径（ADR-009 / ADR-010）
public enum GitHubReactionTarget {
    public static func endpoint(
        for item: CollaborationItem,
        apiBaseURL: URL
    ) -> URL? {
        guard item.platform == .github,
              case .codeChange(let code) = item.payload else {
            return nil
        }

        if let commentURL = item.triggerCommentAPIURL,
           isTrustedCommentURL(commentURL, repository: code.repository, apiBaseURL: apiBaseURL) {
            return commentURL.appendingPathComponent("reactions")
        }

        return apiBaseURL.appendingPathComponent("repos/\(code.repository)/issues/\(code.number)/reactions")
    }

    /// 删除前重校验持久化记录：同 scheme / host（大小写不敏感）/ port、无 userinfo / query / fragment / `%`、
    /// `reactionID > 0`，且路径严格为该 PR 或其仓库下评论的 `reactions` 集合（ADR-010 安全防线）
    public static func isTrustedRecord(
        _ record: StartReactionRecord,
        for item: CollaborationItem,
        apiBaseURL: URL
    ) -> Bool {
        guard record.reactionID > 0,
              item.platform == .github,
              case .codeChange(let code) = item.payload,
              code.number > 0,
              let tail = validatedTailSegments(
                  of: record.collectionURL,
                  repository: code.repository,
                  apiBaseURL: apiBaseURL
              ) else {
            return false
        }

        // 1. `<api>/repos/<owner>/<repo>/issues/<number>/reactions`
        if tail.count == 6,
           tail[3] == "issues",
           tail[4] == String(code.number),
           tail[5] == "reactions" {
            return true
        }

        // 2. `<api>/repos/<owner>/<repo>/(issues|pulls)/comments/<digits>/reactions`
        if tail.count == 7,
           (tail[3] == "issues" || tail[3] == "pulls"),
           tail[4] == "comments",
           isASCIIDigits(tail[5]),
           tail[6] == "reactions" {
            return true
        }

        return false
    }

    private static func isTrustedCommentURL(
        _ commentURL: URL,
        repository: String,
        apiBaseURL: URL
    ) -> Bool {
        guard let tail = validatedTailSegments(
            of: commentURL,
            repository: repository,
            apiBaseURL: apiBaseURL
        ) else {
            return false
        }
        return tail.count == 6
            && (tail[3] == "issues" || tail[3] == "pulls")
            && tail[4] == "comments"
            && isASCIIDigits(tail[5])
    }

    /// 校验同源、无 userinfo/query/fragment/`%`、无空段或 `.`/`..`、前缀匹配 `apiBaseURL` 路径以及 `repos/<owner>/<repo>`，
    /// 通过后返回从 `repos` 开始的尾部路径段。
    private static func validatedTailSegments(
        of url: URL,
        repository: String,
        apiBaseURL: URL
    ) -> [String]? {
        guard let targetComp = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let baseComp = URLComponents(url: apiBaseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }

        // 1. 协议、主机（大小写不敏感）与端口必须完全一致
        guard let tScheme = targetComp.scheme?.lowercased(),
              let bScheme = baseComp.scheme?.lowercased(),
              tScheme == bScheme,
              let tHost = targetComp.host?.lowercased(),
              let bHost = baseComp.host?.lowercased(),
              !tHost.isEmpty,
              tHost == bHost,
              targetComp.port == baseComp.port else {
            return nil
        }

        // 2. 禁止 userinfo、query、fragment
        guard targetComp.user == nil,
              targetComp.password == nil,
              targetComp.query == nil,
              targetComp.fragment == nil else {
            return nil
        }

        // 3. 原始未归一化路径不能含 `%`、空段、`.` 或 `..`
        let rawPath = targetComp.percentEncodedPath
        guard rawPath.hasPrefix("/"), !rawPath.contains("%") else {
            return nil
        }
        let pathParts = rawPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard pathParts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        let segments = pathParts.map(String.init)

        let baseSegments = baseComp.percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        let repoParts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard repoParts.count == 2,
              !repoParts[0].isEmpty,
              !repoParts[1].isEmpty else {
            return nil
        }

        guard segments.count >= baseSegments.count + 3 else {
            return nil
        }
        if !baseSegments.isEmpty && Array(segments.prefix(baseSegments.count)) != baseSegments {
            return nil
        }

        let tail = Array(segments.dropFirst(baseSegments.count))
        guard tail[0] == "repos",
              tail[1].lowercased() == repoParts[0].lowercased(),
              tail[2].lowercased() == repoParts[1].lowercased() else {
            return nil
        }

        return tail
    }

    private static func isASCIIDigits(_ segment: String) -> Bool {
        !segment.isEmpty && segment.unicodeScalars.allSatisfy { (0x30...0x39).contains($0.value) }
    }
}

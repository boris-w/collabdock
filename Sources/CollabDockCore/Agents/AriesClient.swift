import Foundation

/// Errors raised when talking to the local Aries desktop service (protocol v1)
public enum AriesError: Error, LocalizedError, Equatable, Sendable {
    case unavailable
    case invalidResponse
    case rejected
    case sessionBusy
    case sessionArchived
    case turnCanceled
    case cannotResume
    case restoreFailed
    case noProvider
    case invalidCheckout
    case staleHead
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return CoreL10n.string("Local Aries service is unavailable. Open Aries desktop and try again.")
        case .invalidResponse:
            return CoreL10n.string("Received an unexpected response from the local Aries service.")
        case .rejected:
            return CoreL10n.string("The local Aries service rejected this request. Check whether the session is still running or archived.")
        case .sessionBusy:
            return CoreL10n.string("The original Aries session is busy or waiting for approval. Check it in Aries and retry when idle.")
        case .sessionArchived:
            return CoreL10n.string("The original Aries session is archived. Click Retry, then Continue Aries Session to restore it.")
        case .turnCanceled:
            return CoreL10n.string("The last Aries turn was canceled. Click Retry, then Continue Aries Session to start another turn.")
        case .cannotResume:
            return CoreL10n.string("The original session cannot accept a follow-up. Check it in Aries or start a new session.")
        case .restoreFailed:
            return CoreL10n.string("Could not verify that Aries restored the original session. Check the session in Aries before retrying.")
        case .noProvider:
            return CoreL10n.string("No ready provider or matching model is available in Aries. Sign in to a provider in Aries and refresh.")
        case .invalidCheckout:
            return CoreL10n.string("Aries requires a local Git checkout for this GitHub PR. Choose a local folder or configure repository mapping first.")
        case .staleHead:
            return CoreL10n.string("Could not verify the PR commit. Check the repository and session directory. Click Retry to refresh the PR before confirming.")
        case .timedOut:
            return CoreL10n.string("Timed out waiting for the local Aries service. If Aries is still creating the worktree, retrying reuses the same request without creating a duplicate session.")
        }
    }
}

/// Abstract local RPC transport to the Aries desktop service (injectable for unit and app tests)
public protocol AriesTransport: Sendable {
    func request(_ body: Data) async throws -> Data
}

/// Loopback WebSocket v1 transport using `~/.aries/service/aries.pid` and `~/.aries/service/local-credential`
public struct LocalAriesTransport: AriesTransport {
    private let serviceDirectoryURL: URL
    private let timeoutSeconds: TimeInterval

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.serviceDirectoryURL = home
            .appendingPathComponent(".aries", isDirectory: true)
            .appendingPathComponent("service", isDirectory: true)
        self.timeoutSeconds = 40
    }

    init(serviceDirectoryURL: URL, timeoutSeconds: TimeInterval = 40) {
        self.serviceDirectoryURL = serviceDirectoryURL
        self.timeoutSeconds = timeoutSeconds
    }

    private static func requestTimeout(for messageType: String?, defaultTimeout: TimeInterval) -> TimeInterval {
        if messageType == "workspace.create.request" {
            return max(defaultTimeout, 120)
        }
        if messageType == "update_agent_request" {
            // A cosmetic rename must not hold up tracking a running review.
            return min(2, max(1, defaultTimeout))
        }
        return max(1, defaultTimeout)
    }

    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var timedOut = false
        func markTimedOut() { lock.withLock { timedOut = true } }
        var isTimedOut: Bool { lock.withLock { timedOut } }
    }

    /// Strictly validate that the Aries service listen address is `127.0.0.1:<1..65535>` and construct `ws://127.0.0.1:<port>/ws`.
    public static func endpoint(_ address: String) throws -> URL {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("@"),
              !trimmed.contains("/"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              !trimmed.contains(where: { $0.isWhitespace }) else {
            throw AriesError.unavailable
        }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0] == "127.0.0.1",
              !parts[1].isEmpty,
              parts[1].unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
              let port = Int(parts[1]),
              (1...65535).contains(port),
              let url = URL(string: "ws://127.0.0.1:\(port)/ws"),
              url.scheme == "ws",
              url.host == "127.0.0.1",
              url.port == port,
              url.path == "/ws" else {
            throw AriesError.unavailable
        }
        return url
    }

    /// Filter a single WebSocket JSON text frame for the response matching `requestId == id`.
    /// Returns `nil` for unrelated broadcast/event frames, throws on `hello.rejected` or RPC errors.
    public static func payload(_ text: String, id: String) throws -> Data? {
        guard let data = text.data(using: .utf8),
              let frame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AriesError.invalidResponse
        }
        if (frame["type"] as? String) == "hello.rejected" {
            throw AriesError.unavailable
        }
        guard let message = frame["message"] as? [String: Any],
              let payload = message["payload"] as? [String: Any],
              (payload["requestId"] as? String) == id else {
            return nil
        }
        if (message["type"] as? String) == "rpc_error" {
            throw AriesError.rejected
        }
        if payload["error"] is String {
            throw AriesError.rejected
        }
        if (payload["status"] as? String) == "agent_create_failed" {
            throw AriesError.rejected
        }
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    public func request(_ body: Data) async throws -> Data {
        let pidFileURL = serviceDirectoryURL.appendingPathComponent("aries.pid")
        let credentialURL = serviceDirectoryURL.appendingPathComponent("local-credential")

        guard let pidData = try? Data(contentsOf: pidFileURL),
              let pidObject = (try? JSONSerialization.jsonObject(with: pidData)) as? [String: Any],
              let listen = pidObject["listen"] as? String else {
            throw AriesError.unavailable
        }
        let wsURL = try Self.endpoint(listen)

        guard let rawCredential = try? String(contentsOf: credentialURL, encoding: .utf8) else {
            throw AriesError.unavailable
        }
        let token = rawCredential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw AriesError.unavailable
        }

        guard var messageObject = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw AriesError.invalidResponse
        }
        let requestID = UUID().uuidString
        messageObject["requestId"] = requestID

        let helloFrame: [String: Any] = [
            "type": "hello",
            "protocolVersion": 1,
            "auth": [
                "kind": "localCredential",
                "token": token
            ]
        ]
        let sessionFrame: [String: Any] = [
            "type": "session",
            "message": messageObject
        ]

        let helloText = try Self.serializeText(helloFrame)
        let sessionText = try Self.serializeText(sessionFrame)

        let effectiveTimeout = Self.requestTimeout(
            for: messageObject["type"] as? String,
            defaultTimeout: timeoutSeconds
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = effectiveTimeout
        config.timeoutIntervalForResource = effectiveTimeout
        let session = URLSession(configuration: config)
        let socket = session.webSocketTask(with: wsURL)
        socket.maximumMessageSize = 8 * 1024 * 1024
        socket.resume()

        let timeoutFlag = TimeoutFlag()
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(effectiveTimeout * 1_000_000_000))
            timeoutFlag.markTimedOut()
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            timeoutTask.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        return try await withTaskCancellationHandler {
            do {
                try await socket.send(.string(helloText))
                try await socket.send(.string(sessionText))
            } catch {
                throw timeoutFlag.isTimedOut ? AriesError.timedOut : AriesError.unavailable
            }

            while true {
                try Task.checkCancellation()
                let received: URLSessionWebSocketTask.Message
                do {
                    received = try await socket.receive()
                } catch {
                    throw timeoutFlag.isTimedOut ? AriesError.timedOut : AriesError.unavailable
                }
                let text: String
                switch received {
                case .string(let s):
                    text = s
                case .data(let d):
                    guard let s = String(data: d, encoding: .utf8) else { continue }
                    text = s
                @unknown default:
                    continue
                }
                if let matched = try Self.payload(text, id: requestID) {
                    return matched
                }
            }
        } onCancel: {
            socket.cancel(with: .normalClosure, reason: nil)
        }
    }

    private static func serializeText(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let text = String(data: data, encoding: .utf8) else {
            throw AriesError.invalidResponse
        }
        return text
    }
}

/// Single model-specific thinking / reasoning effort option returned by Aries `get_providers_snapshot_request`
public struct AriesThinkingOption: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

/// Model-level capability metadata from Aries `get_providers_snapshot_request`
public struct AriesModelInfo: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let displayName: String
    public let isDefault: Bool
    public let defaultThinkingOptionID: String?
    public let thinkingOptions: [AriesThinkingOption]

    public init(
        id: String,
        displayName: String,
        isDefault: Bool = false,
        defaultThinkingOptionID: String? = nil,
        thinkingOptions: [AriesThinkingOption] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.isDefault = isDefault
        self.defaultThinkingOptionID = defaultThinkingOptionID
        self.thinkingOptions = thinkingOptions
    }
}

/// Ready provider entry returned by Aries `get_providers_snapshot_request`
public struct AriesProvider: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let signedIn: Bool
    public let models: [ModelOption]
    public let modelCatalog: [AriesModelInfo]

    public init(
        id: String,
        name: String,
        signedIn: Bool,
        models: [ModelOption] = [],
        modelCatalog: [AriesModelInfo] = []
    ) {
        self.id = id
        self.name = name
        self.signedIn = signedIn
        self.models = models
        self.modelCatalog = modelCatalog
    }

    /// Resolve model metadata for an explicit model ID, or the explicitly flagged `isDefault` model when `modelID` is empty / `"default"`.
    public func modelInfo(for modelID: String) -> AriesModelInfo? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "default" {
            return modelCatalog.first(where: { $0.isDefault })
        }
        return modelCatalog.first(where: { $0.id == trimmed })
    }

    public func thinkingOptions(for modelID: String) -> [AriesThinkingOption] {
        modelInfo(for: modelID)?.thinkingOptions ?? []
    }

    public func defaultThinkingOptionID(for modelID: String) -> String? {
        modelInfo(for: modelID)?.defaultThinkingOptionID
    }
}

/// Typed client for the local Aries service protocol v1
public struct AriesClient: Sendable {
    public let transport: any AriesTransport

    public init(transport: any AriesTransport = LocalAriesTransport()) {
        self.transport = transport
    }

    /// Build a safe `aries://agent/<id>` deep link, rejecting path traversal, query strings, fragments, or slashes.
    public static func link(_ id: String) -> URL? {
        guard !id.isEmpty,
              id != ".",
              id != "..",
              !id.contains(".."),
              id.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.value {
                  case 0x30...0x39, // 0-9
                       0x41...0x5A, // A-Z
                       0x61...0x7A, // a-z
                       0x2D,        // -
                       0x2E,        // .
                       0x5F:        // _
                      return true
                  default:
                      return false
                  }
              }) else {
            return nil
        }
        return URL(string: "aries://agent/\(id)")
    }

    /// Fetch ready and enabled providers with their selectable models from the local Aries service.
    public func providers() async throws -> [AriesProvider] {
        let response = try await send(["type": "get_providers_snapshot_request"])
        guard let entries = response["entries"] as? [[String: Any]] else {
            throw AriesError.invalidResponse
        }
        var result: [AriesProvider] = []
        var seenProviderIDs: Set<String> = []
        for entry in entries {
            guard (entry["status"] as? String)?.lowercased() == "ready" else { continue }
            if let enabled = entry["enabled"] as? Bool, !enabled { continue }
            guard let rawID = (entry["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty,
                  seenProviderIDs.insert(rawID).inserted else {
                continue
            }
            let rawLabel = (entry["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (rawLabel?.isEmpty == false) ? rawLabel! : rawID
            let signedIn = (entry["signedIn"] as? Bool) ?? false

            var models: [ModelOption] = []
            var modelCatalog: [AriesModelInfo] = []
            var seenModelIDs: Set<String> = []
            if let rawModels = entry["models"] as? [[String: Any]] {
                for item in rawModels {
                    if let selectable = item["isSelectable"] as? Bool, !selectable { continue }
                    guard let modelID = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !modelID.isEmpty,
                          seenModelIDs.insert(modelID).inserted else {
                        continue
                    }
                    let modelLabel = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayModelName = (modelLabel?.isEmpty == false) ? modelLabel! : modelID
                    let isDefault = (item["isDefault"] as? Bool) ?? false
                    let rawDefaultThinking = (item["defaultThinkingOptionId"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let defaultThinkingID = (rawDefaultThinking?.isEmpty == false) ? rawDefaultThinking : nil

                    var thinkingOptions: [AriesThinkingOption] = []
                    var seenThinkingIDs: Set<String> = []
                    if let rawThinking = item["thinkingOptions"] as? [[String: Any]] {
                        for opt in rawThinking {
                            guard let optID = (opt["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !optID.isEmpty,
                                  seenThinkingIDs.insert(optID).inserted else {
                                continue
                            }
                            let rawOptLabel = (opt["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            let optLabel = (rawOptLabel?.isEmpty == false) ? rawOptLabel! : optID
                            thinkingOptions.append(AriesThinkingOption(id: optID, label: optLabel))
                        }
                    }

                    models.append(ModelOption(id: modelID, displayName: displayModelName))
                    modelCatalog.append(
                        AriesModelInfo(
                            id: modelID,
                            displayName: displayModelName,
                            isDefault: isDefault,
                            defaultThinkingOptionID: defaultThinkingID,
                            thinkingOptions: thinkingOptions
                        )
                    )
                }
            }
            result.append(
                AriesProvider(
                    id: rawID,
                    name: displayName,
                    signedIn: signedIn,
                    models: models,
                    modelCatalog: modelCatalog
                )
            )
        }
        return result
    }

    struct AgentInfo: Equatable, Sendable {
        let id: String
        let cwd: String?
        let status: String
        let executionPhase: String?
        let waitingOnWorkers: Int
        let pendingInboxCount: Int
        let provider: String?
        let model: String?
        let archived: Bool
        let hasPendingPermissions: Bool
        let contextUsedTokens: Int
        let updatedAt: Date?

        /// Whether this agent has any active or waiting child/inbox/turn work that makes it NOT settled idle.
        var isWaitingOnWork: Bool {
            if waitingOnWorkers > 0 || pendingInboxCount > 0 {
                return true
            }
            switch executionPhase {
            case "planned", "starting", "running", "waiting", "recovering":
                return true
            default:
                return false
            }
        }

        var isCanceledOrInterrupted: Bool {
            executionPhase == "canceled" || executionPhase == "cancelled" || executionPhase == "interrupted"
        }

        var isFailed: Bool {
            status == "error" || status == "failed" || executionPhase == "failed"
        }

        /// True only when the agent is genuinely idle with no pending permissions, no active child workers, and not failed/canceled.
        var isSettledIdle: Bool {
            guard status == "idle",
                  !hasPendingPermissions,
                  !isFailed,
                  !isCanceledOrInterrupted,
                  !isWaitingOnWork else {
                return false
            }
            if let phase = executionPhase {
                return phase == "idle" || phase == "completed"
            }
            return true
        }
    }

    func fetchAgent(_ id: String) async throws -> AgentInfo {
        let response = try await send([
            "type": "fetch_agent_request",
            "agentId": id
        ])
        return try parseAgent(response, expectedID: id)
    }

    func restoreAgent(_ id: String) async throws -> AgentInfo {
        let response = try await send([
            "type": "refresh_agent_request",
            "agentId": id,
            "restore": true
        ])
        return try parseAgent(response, expectedID: id)
    }

    private func parseAgent(_ response: [String: Any], expectedID id: String) throws -> AgentInfo {
        guard let agent = response["agent"] as? [String: Any],
              let returnedID = agent["id"] as? String,
              returnedID == id else {
            throw AriesError.invalidResponse
        }
        let rawStatus = (agent["status"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let status = (rawStatus?.isEmpty == false) ? rawStatus! : "running"
        let executionObject = agent["execution"] as? [String: Any]
        let rawPhase = (executionObject?["phase"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let executionPhase = (rawPhase?.isEmpty == false) ? rawPhase : nil
        let waitingOnWorkers = max(0, Self.parseInt(agent["waitingOnWorkers"]) ?? 0)
        let pendingInboxCount = max(0, Self.parseInt(agent["pendingInboxCount"]) ?? 0)
        let cwd = (agent["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = (agent["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawModel = (agent["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (rawModel?.isEmpty == false) ? rawModel : nil
        let pendingPermissions = (agent["pendingPermissions"] as? [Any]) ?? []
        let hasPendingPermissions = !pendingPermissions.isEmpty
        let archivedBool = (agent["archived"] as? Bool) ?? false
        let archivedAtPresent: Bool = {
            if let str = agent["archivedAt"] as? String, !str.isEmpty { return true }
            if agent["archivedAt"] is NSNumber { return true }
            return false
        }()
        let lastUsage = agent["lastUsage"] as? [String: Any]
        let contextTokens = Self.parseInt(lastUsage?["contextWindowUsedTokens"]) ?? 0
        let updatedAt = Self.parseDate(agent["updatedAt"])

        return AgentInfo(
            id: returnedID,
            cwd: (cwd?.isEmpty == false) ? cwd : nil,
            status: status,
            executionPhase: executionPhase,
            waitingOnWorkers: waitingOnWorkers,
            pendingInboxCount: pendingInboxCount,
            provider: (provider?.isEmpty == false) ? provider : nil,
            model: model,
            archived: archivedBool || archivedAtPresent,
            hasPendingPermissions: hasPendingPermissions,
            contextUsedTokens: max(0, contextTokens),
            updatedAt: updatedAt
        )
    }

    /// Fetch live status and context usage snapshot for an Aries agent session.
    public func snapshot(_ id: String) async throws -> EnvironmentDetector.LodySessionUsageSnapshot {
        let info = try await fetchAgent(id)
        let effectiveStatus: String
        if info.hasPendingPermissions {
            effectiveStatus = "waiting"
        } else if info.isFailed {
            effectiveStatus = "error"
        } else if info.isCanceledOrInterrupted {
            effectiveStatus = "canceled"
        } else if info.isWaitingOnWork {
            // Waiting for child workers or pending inbox deliveries is active work, not a human permission prompt.
            effectiveStatus = "running"
        } else if info.isSettledIdle {
            effectiveStatus = "idle"
        } else {
            effectiveStatus = info.status
        }
        return EnvironmentDetector.LodySessionUsageSnapshot(
            sessionID: info.id,
            statusType: effectiveStatus,
            isSettledIdle: info.isSettledIdle,
            contextUsedTokens: info.contextUsedTokens,
            modelID: info.model,
            modelName: info.model,
            lastMessageAt: info.updatedAt
        )
    }

    /// Cancel an active turn on an Aries agent session.
    public func cancel(_ id: String) async throws {
        _ = try await send([
            "type": "cancel_agent_request",
            "agentId": id
        ])
    }

    struct CreatedAgent: Sendable {
        let id: String
        let cwd: String
        let hasCustomTitle: Bool
    }

    /// Create a new Aries workspace + agent session with an initial prompt and caller-supplied idempotency key.
    func createWorkspace(
        source: [String: String],
        provider: String,
        model: String?,
        thinkingOptionID: String? = nil,
        initialPrompt: String,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> CreatedAgent {
        var config: [String: String] = ["provider": provider]
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty,
           model.lowercased() != "default" {
            config["model"] = model
        }
        if let thinking = thinkingOptionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !thinking.isEmpty {
            config["thinkingOptionId"] = thinking
        }
        let body: [String: Any] = [
            "type": "workspace.create.request",
            "idempotencyKey": idempotencyKey,
            "source": source,
            "agent": [
                "config": config,
                "initialPrompt": initialPrompt
            ]
        ]
        let response = try await send(body)
        guard let agent = response["agent"] as? [String: Any],
              let agentID = (agent["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentID.isEmpty else {
            throw AriesError.invalidResponse
        }
        let cwd = (agent["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let labels = agent["labels"] as? [String: Any]
        let hasCustomTitle = (agent["titleCustom"] as? Bool) == true || (labels?["aries.named"] as? String) == "1"
        return CreatedAgent(id: agentID, cwd: cwd, hasCustomTitle: hasCustomTitle)
    }

    func renameAgent(agentID: String, name: String) async throws {
        _ = try await send([
            "type": "update_agent_request",
            "agentId": agentID,
            "name": name,
            "labels": ["aries.named": "1"]
        ])
    }

    /// Send a follow-up message to an existing idle Aries agent session.
    func sendMessage(agentID: String, text: String) async throws {
        _ = try await send([
            "type": "send_agent_message_request",
            "agentId": agentID,
            "text": text
        ])
    }

    // MARK: - Helpers

    private func send(_ message: [String: Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: message, options: [])
        let data = try await transport.request(body)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AriesError.invalidResponse
        }
        return object
    }

    private static func parseInt(_ value: Any?) -> Int? {
        if let intValue = value as? Int {
            return intValue
        }
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let string = value as? String {
            return Int(string)
        }
        return nil
    }

    private final class DateParserBox: @unchecked Sendable {
        private let lock = NSLock()
        private let isoFractional: ISO8601DateFormatter
        private let isoBasic: ISO8601DateFormatter

        init() {
            let f1 = ISO8601DateFormatter()
            f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.isoFractional = f1

            let f2 = ISO8601DateFormatter()
            f2.formatOptions = [.withInternetDateTime]
            self.isoBasic = f2
        }

        func parse(_ text: String) -> Date? {
            lock.withLock {
                isoFractional.date(from: text) ?? isoBasic.date(from: text)
            }
        }
    }

    private static let dateParser = DateParserBox()

    private static func parseDate(_ value: Any?) -> Date? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return dateParser.parse(trimmed)
        }
        if let number = value as? NSNumber {
            let raw = number.doubleValue
            guard raw > 0 else { return nil }
            // Aries epoch timestamps may be in milliseconds (> 1e12) or seconds
            return Date(timeIntervalSince1970: raw > 1_000_000_000_000 ? raw / 1000.0 : raw)
        }
        return nil
    }
}

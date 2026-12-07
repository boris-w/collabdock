import Foundation

/// 「我的 PR」单次同步结果
public struct MyPRSyncResult: Equatable, Sendable {
    public let pullRequests: [AuthoredPullRequest]
    public let events: [MyPRReviewEvent]
    public let newlyArchivedIDs: [String]
    public let viewerLogin: String?

    public init(
        pullRequests: [AuthoredPullRequest],
        events: [MyPRReviewEvent] = [],
        newlyArchivedIDs: [String] = [],
        viewerLogin: String? = nil
    ) {
        self.pullRequests = pullRequests
        self.events = events
        self.newlyArchivedIDs = newlyArchivedIDs
        self.viewerLogin = viewerLogin
    }
}

/// Core 层「我的 PR」同步编排服务：只跟踪开着且未归档的 PR，增量合并 review 状态，归档已合并/关闭的 PR，仅写回变化项。
public struct MyPRSyncService: Sendable {
    public let fetcher: any AuthoredPullRequestFetching
    public let store: any TaskStore
    public let clock: any ClockProviding

    public init(
        fetcher: any AuthoredPullRequestFetching,
        store: any TaskStore,
        clock: any ClockProviding = SystemClock()
    ) {
        self.fetcher = fetcher
        self.store = store
        self.clock = clock
    }

    public func sync(
        existing: [AuthoredPullRequest],
        settings: MyPRSettings,
        viewerLogin: String?
    ) async throws -> MyPRSyncResult {
        let trackedOpen = existing.filter { $0.state == .open && $0.archivedAt == nil }
        var knownFingerprints: [String: String] = [:]
        for pr in trackedOpen where !pr.updatedAt.isEmpty {
            knownFingerprints[pr.id] = pr.updatedAt
        }
        let trackedOpenIDs = trackedOpen.map(\.id)

        let fetchRequest = AuthoredPRFetchRequest(
            knownFingerprints: knownFingerprints,
            trackedOpenIDs: trackedOpenIDs
        )
        let fetched = try await fetcher.fetchAuthoredPullRequests(fetchRequest)
        let effectiveViewer = fetched.viewerLogin ?? viewerLogin

        var byID: [String: AuthoredPullRequest] = [:]
        var orderedIDs: [String] = []
        for pr in existing {
            if byID[pr.id] == nil {
                orderedIDs.append(pr.id)
            }
            byID[pr.id] = pr
        }

        var changedIDs: [String] = []
        var changedIDSet: Set<String> = []
        func markChanged(_ id: String) {
            if changedIDSet.insert(id).inserted {
                changedIDs.append(id)
            }
        }

        var events: [MyPRReviewEvent] = []
        var newlyArchivedIDs: [String] = []

        for current in fetched.refreshed {
            let previous = byID[current.id]
            if current.state == .merged || current.state == .closed {
                var archived = previous ?? current
                archived.title = current.title
                archived.url = current.url
                archived.state = current.state
                archived.updatedAt = current.updatedAt
                if archived.archivedAt == nil {
                    archived.archivedAt = clock.now
                    newlyArchivedIDs.append(archived.id)
                }
                if byID[archived.id] == nil {
                    orderedIDs.append(archived.id)
                }
                if previous != archived {
                    byID[archived.id] = archived
                    markChanged(archived.id)
                }
                continue
            }

            let merged = MyPRActivityDetector.merge(
                previous: previous,
                current: current,
                settings: settings,
                viewerLogin: effectiveViewer
            )
            events.append(contentsOf: merged.events)
            if byID[merged.pullRequest.id] == nil {
                orderedIDs.append(merged.pullRequest.id)
            }
            if previous != merged.pullRequest {
                byID[merged.pullRequest.id] = merged.pullRequest
                markChanged(merged.pullRequest.id)
            }
        }

        for (id, finalState) in fetched.finalStates where finalState == .merged || finalState == .closed {
            guard var pr = byID[id], pr.archivedAt == nil else { continue }
            pr.state = finalState
            pr.archivedAt = clock.now
            byID[id] = pr
            newlyArchivedIDs.append(id)
            markChanged(id)
        }

        for id in changedIDs {
            guard let pr = byID[id] else { continue }
            do {
                try await store.upsertAuthoredPullRequest(pr)
            } catch let err as PersistenceError {
                throw err
            } catch {
                throw PersistenceError(operation: .upsertAuthoredPullRequest, underlying: error)
            }
        }

        return MyPRSyncResult(
            pullRequests: orderedIDs.compactMap { byID[$0] },
            events: events,
            newlyArchivedIDs: newlyArchivedIDs,
            viewerLogin: effectiveViewer
        )
    }
}

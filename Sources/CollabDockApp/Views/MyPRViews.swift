import SwiftUI
import CollabDockCore

// MARK: - 「我的 PR」标签页列表（按 要求修改 → 等待 review → 已通过 分组）

struct MyPRListView: View {
    @Bindable var coordinator: AppCoordinator
    let onOpenDetail: (AuthoredPullRequest) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if !coordinator.settings.myPRs.isEnabled {
            emptyState(
                icon: "eye.slash",
                title: L("My PRs Tracking Paused"),
                subtitle: L("Turn on My PRs in Settings to see open PRs you authored and receive notifications when someone reviews them."),
                showSettingsAction: true
            )
        } else {
            let sections = coordinator.myPRSections
            if sections.isEmpty {
                emptyState(
                    icon: "checkmark.seal",
                    title: L("No Open PRs"),
                    subtitle: L("Open pull requests you authored on GitHub will appear here with live reviewer status."),
                    showSettingsAction: false
                )
            } else {
                ForEach(sections) { section in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 5) {
                            Text(Self.groupTitle(section.group))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text("\(section.pullRequests.count)")
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)

                        CDInsetCard {
                            VStack(spacing: 0) {
                                ForEach(Array(section.pullRequests.enumerated()), id: \.element.id) { index, pr in
                                    MyPRRowView(
                                        pr: pr,
                                        group: section.group,
                                        onSelect: { onOpenDetail(pr) },
                                        onMarkRead: { coordinator.markMyPRRead(id: pr.id) },
                                        onOpenGitHub: { coordinator.openMyPRInGitHub(id: pr.id) }
                                    )
                                    if index < section.pullRequests.count - 1 {
                                        CDHairlineDivider(leadingInset: 48)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func emptyState(icon: String, title: String, subtitle: String, showSettingsAction: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
            if showSettingsAction {
                CDPillButton(title: L("Open Settings"), systemImage: "gearshape", action: onOpenSettings)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 64)
    }

    static func groupTitle(_ group: MyPRGroup) -> String {
        switch group {
        case .changesRequested: return L("Changes Requested")
        case .awaitingReview: return L("Awaiting Review")
        case .approved: return L("Approved")
        }
    }
}

// MARK: - 单条「我的 PR」卡片行

private struct MyPRRowView: View {
    let pr: AuthoredPullRequest
    let group: MyPRGroup
    let onSelect: () -> Void
    let onMarkRead: () -> Void
    let onOpenGitHub: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var isHovering = false

    private var iconSpec: (symbol: String, color: Color) {
        switch group {
        case .changesRequested:
            return ("arrow.triangle.2.circlepath", CDTheme.statusAmber)
        case .approved:
            return ("checkmark", CDTheme.statusGreen)
        case .awaitingReview:
            if pr.isDraft {
                return ("pencil", .secondary)
            }
            return ("hourglass", PlatformKind.github.accentColor)
        }
    }

    /// 第二行主状态标签（突出当前最重要的结论）
    private func primaryTag(reviewers: [AuthoredReview]) -> (text: String, color: Color, showDot: Bool)? {
        let changesReviewers = reviewers.filter { $0.state == .changesRequested }
        if let first = changesReviewers.first {
            let label = changesReviewers.count == 1
                ? L("%@ requested changes", first.login)
                : L("%lld requested changes", changesReviewers.count)
            return (label, CDTheme.statusAmber, true)
        }
        if group == .approved {
            let approvedReviewers = reviewers.filter { $0.state == .approved }
            if approvedReviewers.count == 1, let first = approvedReviewers.first {
                return (L("%@ approved", first.login), CDTheme.statusGreen, false)
            }
            let count = max(1, approvedReviewers.count)
            return (L("%lld approved", count), CDTheme.statusGreen, false)
        }
        if let latest = reviewers.first {
            switch latest.state {
            case .approved:
                return (L("%@ approved", latest.login), CDTheme.statusGreen, false)
            case .commented:
                let prefix = latest.isBot ? "🤖 " : "💬 "
                return ("\(prefix)\(L("%@ commented", latest.login))", .secondary, false)
            case .changesRequested:
                return (L("%@ requested changes", latest.login), CDTheme.statusAmber, true)
            case .dismissed:
                return nil
            }
        }
        return nil
    }

    /// 第三行汇总：其余 reviewer 结论、仍在等谁、讨论与未解决数
    private func secondarySummaryLine(reviewers: [AuthoredReview]) -> String {
        var parts: [String] = []
        let changesReviewers = reviewers.filter { $0.state == .changesRequested }

        let secondaryReviewers: [AuthoredReview]
        if !changesReviewers.isEmpty {
            let shownLogins = Set(changesReviewers.prefix(1).map { $0.login.lowercased() })
            secondaryReviewers = reviewers.filter { !shownLogins.contains($0.login.lowercased()) }
        } else if group == .approved {
            secondaryReviewers = reviewers.filter { $0.state != .approved }
        } else {
            secondaryReviewers = Array(reviewers.dropFirst())
        }

        for r in secondaryReviewers.prefix(2) {
            let botTag = r.isBot ? " [Bot]" : ""
            switch r.state {
            case .approved:
                parts.append("✅ \(L("%@ approved", r.login))\(botTag)")
            case .changesRequested:
                parts.append("🔄 \(L("%@ requested changes", r.login))\(botTag)")
            case .commented:
                parts.append("💬 \(L("%@ commented", r.login))\(botTag)")
            case .dismissed:
                break
            }
        }

        if !pr.pendingReviewers.isEmpty {
            let names = pr.pendingReviewers.prefix(2).joined(separator: ", ")
            let suffix = pr.pendingReviewers.count > 2 ? " +\(pr.pendingReviewers.count - 2)" : ""
            parts.append("⏳ \(L("Waiting on %@", names + suffix))")
        }

        if pr.commentCount > 0 {
            if pr.unresolvedThreadCount > 0 {
                parts.append("💬 \(L("%1$lld comments, %2$lld unresolved", pr.commentCount, pr.unresolvedThreadCount))")
            } else {
                parts.append("💬 \(L("%lld comments", pr.commentCount))")
            }
        }

        if parts.isEmpty {
            if group == .approved {
                return L("Ready to merge")
            }
            return L("No reviews yet")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let reviewers = pr.reviewers
        let icon = iconSpec
        let tag = primaryTag(reviewers: reviewers)
        let summaryLine = secondarySummaryLine(reviewers: reviewers)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(icon.color)
                .frame(width: 28, height: 28)
                .background(icon.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3.5) {
                Text(pr.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Text("\(pr.repository) #\(pr.number)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let tag {
                        HStack(spacing: 3.5) {
                            if tag.showDot {
                                Circle()
                                    .fill(tag.color)
                                    .frame(width: 5, height: 5)
                            }
                            Text(tag.text)
                                .font(.system(size: 9.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(tag.color)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(tag.color.opacity(0.13), in: Capsule())
                        .fixedSize()
                    }

                    if pr.isDraft {
                        Text("Draft")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(CDTheme.subtleSurface(for: scheme), in: Capsule())
                            .fixedSize()
                    }

                    if pr.isUnread {
                        Text(L("New"))
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(PlatformKind.github.accentColor)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(PlatformKind.github.accentColor.opacity(0.14), in: Capsule())
                            .fixedSize()
                    }
                }

                Text(summaryLine)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            if isHovering {
                HStack(spacing: 2) {
                    if pr.isUnread {
                        CDHoverIconButton(systemImage: "checkmark", helpText: L("Mark as Read"), action: onMarkRead)
                    }
                    CDHoverIconButton(systemImage: "arrow.up.right", helpText: L("Open in GitHub"), action: onOpenGitHub)
                }
                .transition(.opacity)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.quaternary)
                    .padding(.top, 8)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9.5)
        .background(isHovering ? CDTheme.cardHoverBackground(for: scheme) : .clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }
}

// MARK: - 「我的 PR」详情页（只做感知：每个 reviewer 一行 + 标为已读 / 在 GitHub 打开）

struct MyPRDetailView: View {
    let pr: AuthoredPullRequest
    @Bindable var coordinator: AppCoordinator
    let onBack: () -> Void

    @Environment(\.colorScheme) private var scheme

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    var body: some View {
        VStack(spacing: 0) {
            navBar
            CDHairlineDivider(leadingInset: 0)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    headerBlock
                    reviewersCard
                    discussionCard
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollIndicators(.hidden)

            CDHairlineDivider(leadingInset: 0)
            bottomBar
        }
        .frame(width: CDTheme.popoverWidth, height: 472)
    }

    private var navBar: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                    Text(L("My PRs"))
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .buttonStyle(CDPlainButtonStyle())

            Spacer()

            HStack(spacing: 5) {
                Image(systemName: PlatformKind.github.symbolName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PlatformKind.github.accentColor)
                Text("\(pr.repository) #\(pr.number)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            CDHoverIconButton(
                systemImage: "arrow.up.right.square",
                helpText: L("Open in GitHub")
            ) {
                coordinator.openMyPRInGitHub(id: pr.id)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var headerBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pr.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(3)

            HStack(spacing: 6) {
                Text(L("Authored by you"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(PlatformKind.github.accentColor)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(PlatformKind.github.accentColor.opacity(0.13), in: Capsule())

                if pr.isDraft {
                    Text("Draft")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(CDTheme.subtleSurface(for: scheme), in: Capsule())
                }

                if pr.state == .merged {
                    Text(L("Merged"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PlatformKind.github.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PlatformKind.github.accentColor.opacity(0.13), in: Capsule())
                } else if pr.state == .closed {
                    Text(L("Closed"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(CDTheme.subtleSurface(for: scheme), in: Capsule())
                }

                Spacer()
            }
        }
    }

    private var reviewersCard: some View {
        let activeReviewers = pr.reviewers
        let pending = pr.pendingReviewers
        return VStack(alignment: .leading, spacing: 6) {
            Text(L("Reviewers"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)

            CDInsetCard {
                VStack(spacing: 0) {
                    if activeReviewers.isEmpty && pending.isEmpty {
                        HStack {
                            Text(L("No reviews yet"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    } else {
                        ForEach(Array(activeReviewers.enumerated()), id: \.offset) { idx, reviewer in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(reviewer.login)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if reviewer.isBot {
                                        Text(L("Bot"))
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 4.5)
                                            .padding(.vertical, 1)
                                            .background(CDTheme.subtleSurface(for: scheme), in: Capsule())
                                    }
                                    Spacer()
                                    reviewStateBadge(reviewer.state)
                                    Text(Self.timeFormatter.string(from: reviewer.submittedAt))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                                if let excerpt = reviewer.bodyExcerpt, !excerpt.isEmpty {
                                    Text(excerpt)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .lineLimit(3)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8.5)

                            if idx < activeReviewers.count - 1 || !pending.isEmpty {
                                CDHairlineDivider()
                            }
                        }

                        ForEach(Array(pending.enumerated()), id: \.offset) { idx, pendingName in
                            HStack(spacing: 6) {
                                Text(pendingName)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text("⏳ \(L("Pending review"))")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(CDTheme.subtleSurface(for: scheme), in: Capsule())
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8.5)

                            if idx < pending.count - 1 {
                                CDHairlineDivider()
                            }
                        }
                    }
                }
            }
        }
    }

    private func reviewStateBadge(_ state: AuthoredReviewState) -> some View {
        let spec: (text: String, color: Color) = switch state {
        case .approved: (L("Approved"), CDTheme.statusGreen)
        case .changesRequested: (L("Changes Requested"), CDTheme.statusAmber)
        case .commented: (L("Commented"), .secondary)
        case .dismissed: (L("Dismissed"), .secondary)
        }
        return Text(spec.text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(spec.color)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(spec.color.opacity(0.14), in: Capsule())
    }

    private var discussionCard: some View {
        CDInsetCard {
            VStack(spacing: 0) {
                HStack {
                    Text(L("Discussions"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(discussionSummary)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8.5)

                CDHairlineDivider()

                HStack {
                    Text(L("Status"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(MyPRListView.groupTitle(pr.group))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8.5)
            }
        }
    }

    private var discussionSummary: String {
        if pr.commentCount == 0 {
            return L("No discussions yet")
        }
        if pr.unresolvedThreadCount > 0 {
            return L("%1$lld comments, %2$lld unresolved", pr.commentCount, pr.unresolvedThreadCount)
        }
        return L("%lld comments", pr.commentCount)
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Button {
                coordinator.markMyPRRead(id: pr.id)
            } label: {
                Text(L("Mark as Read"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(pr.isUnread ? .primary : .tertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .buttonStyle(CDPlainButtonStyle())
            .disabled(!pr.isUnread)

            Spacer()

            CDPrimaryActionButton(
                title: L("Open in GitHub"),
                systemImage: "arrow.up.right"
            ) {
                coordinator.openMyPRInGitHub(id: pr.id)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - 「已完成」归档行：已合并 / 已关闭的「我的 PR」

struct CompletedAuthoredPRRowView: View {
    let pr: AuthoredPullRequest
    let onOpenGitHub: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var isHovering = false

    private var statusTagText: String {
        switch pr.state {
        case .merged: return L("My PR · Merged")
        case .closed: return L("My PR · Closed")
        case .open: return L("My PR")
        }
    }

    private var statusIcon: (name: String, color: Color) {
        switch pr.state {
        case .merged:
            return ("arrow.triangle.merge", PlatformKind.github.accentColor)
        case .closed, .open:
            return ("xmark.circle.fill", .secondary.opacity(0.7))
        }
    }

    var body: some View {
        let icon = statusIcon
        HStack(spacing: 9) {
            Image(systemName: icon.name)
                .font(.system(size: 13))
                .foregroundStyle(icon.color)

            VStack(alignment: .leading, spacing: 3) {
                Text(pr.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text("\(pr.repository) #\(pr.number)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Text(statusTagText)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(PlatformKind.github.accentColor)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(PlatformKind.github.accentColor.opacity(0.13), in: Capsule())
                        .fixedSize()
                }
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                if isHovering {
                    CDHoverIconButton(systemImage: "arrow.up.right", helpText: L("Open in browser"), action: onOpenGitHub)
                }
                CDHoverIconButton(systemImage: "trash", helpText: L("Delete entry"), action: onDelete)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .background(isHovering ? CDTheme.cardHoverBackground(for: scheme) : .clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpenGitHub)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
    }
}

// MARK: - 设置分组：我的 PR

struct MyPRSettingsSectionView: View {
    @Bindable var coordinator: AppCoordinator

    private func notifyKindBinding(for kind: AuthoredReviewState) -> Binding<Bool> {
        let order: [AuthoredReviewState] = [.approved, .changesRequested, .commented]
        return Binding(
            get: { coordinator.settings.myPRs.notifyOn.contains(kind) },
            set: { enabled in
                var set = Set(coordinator.settings.myPRs.notifyOn)
                if enabled {
                    set.insert(kind)
                } else {
                    set.remove(kind)
                }
                coordinator.settings.myPRs.notifyOn = order.filter { set.contains($0) }
            }
        )
    }

    private func repositorySelectionBinding(for repository: String) -> Binding<Bool> {
        let target = repository.lowercased()
        return Binding(
            get: {
                coordinator.settings.myPRs.repositories.contains { $0.lowercased() == target }
            },
            set: { selected in
                var list = coordinator.settings.myPRs.repositories.filter { $0.lowercased() != target }
                if selected {
                    list.append(repository)
                    list.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                }
                coordinator.settings.myPRs.repositories = list
            }
        )
    }

    private func openCount(for repository: String) -> Int {
        let target = repository.lowercased()
        return coordinator.authoredPullRequests.filter {
            $0.state == .open && $0.archivedAt == nil && $0.repository.lowercased() == target
        }.count
    }

    var body: some View {
        Section(L("My PRs")) {
            Toggle(L("Track pull requests I authored"), isOn: $coordinator.settings.myPRs.isEnabled)
            Text(L("List your open PRs in the My PRs tab and notify when someone submits a review."))
                .font(.caption)
                .foregroundStyle(.secondary)

            if coordinator.settings.myPRs.isEnabled {
                HStack(alignment: .center, spacing: 12) {
                    Text(L("Notify on reviews"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    HStack(spacing: 14) {
                        Toggle(L("Approved"), isOn: notifyKindBinding(for: .approved))
                            .toggleStyle(.checkbox)
                        Toggle(L("Changes Requested"), isOn: notifyKindBinding(for: .changesRequested))
                            .toggleStyle(.checkbox)
                        Toggle(L("Commented"), isOn: notifyKindBinding(for: .commented))
                            .toggleStyle(.checkbox)
                    }
                }

                Toggle(L("Ignore bot accounts in My PRs"), isOn: $coordinator.settings.myPRs.ignoreBots)
                Text(L("Bots such as CI or AI review accounts still appear on cards, but will not send notifications."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker(L("Repositories"), selection: $coordinator.settings.myPRs.limitToRepositories) {
                    Text(L("All repositories")).tag(false)
                    Text(L("Only these repositories")).tag(true)
                }
                .pickerStyle(.segmented)

                if coordinator.settings.myPRs.limitToRepositories {
                    let options = coordinator.myPRRepositoryOptions
                    if options.isEmpty {
                        Text(L("Repositories from your authored PRs will appear here after the next sync."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(options, id: \.self) { repo in
                                let count = openCount(for: repo)
                                HStack(spacing: 8) {
                                    Toggle(isOn: repositorySelectionBinding(for: repo)) {
                                        HStack(spacing: 6) {
                                            Text(repo)
                                                .font(.callout.monospaced())
                                            if count > 0 {
                                                Text(L("%lld open", count))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .toggleStyle(.checkbox)
                                    Spacer()
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }
}

/// 独立表单视图（用于预览快照直接渲染「设置 · 我的 PR」完整分组）
struct MyPRSettingsFormPreview: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        Form {
            MyPRSettingsSectionView(coordinator: coordinator)
        }
        .formStyle(.grouped)
    }
}

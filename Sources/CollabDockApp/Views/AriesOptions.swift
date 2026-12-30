import AppKit
import SwiftUI
import CollabDockCore

/// Compact single-row two-tool switcher (`Lody` | `Aries`) for GitHub PR confirmation cards.
struct ReviewToolPicker: View {
    let selectedEngine: AgentEngine
    let onSelect: (AgentEngine) -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) {
            Text(L("Review Tool"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 2) {
                ForEach(AgentEngine.selectableEngines) { engine in
                    let isSelected = selectedEngine == engine
                    Button {
                        onSelect(engine)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: engine.symbolName)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isSelected ? engine.brandAccent : .secondary)
                            Text(engine.shortName)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? CDTheme.selectedTileFill(for: scheme) : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isSelected ? CDTheme.selectedTileBorder(for: scheme) : .clear,
                                    lineWidth: 0.6
                                )
                        )
                    }
                    .buttonStyle(CDPlainButtonStyle())
                }
            }
            .padding(2)
            .background(
                CDTheme.subtleSurface(for: scheme),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
    }
}

/// Settings section for configuring the local Aries desktop review tool.
struct AriesSettingsSection: View {
    @Bindable var coordinator: AppCoordinator

    private var selectedProviderBinding: Binding<String> {
        Binding(
            get: { coordinator.resolvedAriesProviderID(coordinator.settings.ariesProvider) },
            set: { nextProvider in
                coordinator.settings.ariesProvider = nextProvider
                let validModels = coordinator.modelsForAries(provider: nextProvider)
                if !validModels.contains(where: { $0.id == coordinator.settings.ariesModel }) {
                    coordinator.settings.ariesModel = "default"
                }
                clearIncompatibleEffort(provider: nextProvider, model: coordinator.settings.ariesModel)
            }
        )
    }

    private var availableModels: [ModelOption] {
        coordinator.modelsForAries(provider: selectedProviderBinding.wrappedValue)
    }

    private var selectedModelBinding: Binding<String> {
        Binding(
            get: {
                let current = coordinator.settings.ariesModel.trimmingCharacters(in: .whitespacesAndNewlines)
                return current.isEmpty ? "default" : current
            },
            set: { nextModel in
                coordinator.settings.ariesModel = nextModel
                clearIncompatibleEffort(provider: selectedProviderBinding.wrappedValue, model: nextModel)
            }
        )
    }

    private var availableThinkingOptions: [AriesThinkingOption] {
        coordinator.ariesThinkingOptions(
            provider: selectedProviderBinding.wrappedValue,
            model: selectedModelBinding.wrappedValue
        )
    }

    private var selectedEffortBinding: Binding<String> {
        Binding(
            get: {
                coordinator.settings.ariesEffort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            },
            set: { nextEffort in
                let trimmed = nextEffort.trimmingCharacters(in: .whitespacesAndNewlines)
                coordinator.settings.ariesEffort = trimmed.isEmpty ? nil : trimmed
            }
        )
    }

    private var followDefaultEffortLabel: String {
        if let defaultLabel = coordinator.ariesDefaultThinkingOptionLabel(
            provider: selectedProviderBinding.wrappedValue,
            model: selectedModelBinding.wrappedValue
        ) {
            return L("Follow Default (%@)", defaultLabel)
        }
        return L("Follow Aries Default")
    }

    private func clearIncompatibleEffort(provider: String, model: String) {
        guard let currentEffort = coordinator.settings.ariesEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
              !currentEffort.isEmpty else {
            return
        }
        let validOptions = coordinator.ariesThinkingOptions(provider: provider, model: model)
        if !validOptions.contains(where: { $0.id == currentEffort }) {
            coordinator.settings.ariesEffort = nil
        }
    }

    var body: some View {
        Section(L("Local Aries Review")) {
            HStack(spacing: 10) {
                if coordinator.isCheckingAries {
                    ProgressView().controlSize(.small)
                    Text(L("Checking local Aries service..."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !coordinator.ariesProviders.isEmpty {
                    Circle()
                        .fill(CDTheme.statusGreen)
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Connected to local Aries"))
                            .font(.subheadline.weight(.medium))
                        Text(L("%lld ready providers available", coordinator.ariesProviders.count))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Circle()
                        .fill(CDTheme.statusAmber)
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Aries service unavailable"))
                            .font(.subheadline.weight(.medium))
                        Text(coordinator.ariesError ?? AriesError.unavailable.localizedDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                Spacer()

                if coordinator.ariesProviders.isEmpty && !coordinator.isCheckingAries {
                    Button(L("Open Aries")) {
                        coordinator.openAriesApp()
                    }
                    .controlSize(.small)
                }

                Button(coordinator.isCheckingAries ? L("Checking...") : L("Refresh Aries")) {
                    Task { await coordinator.refreshAriesProviders() }
                }
                .controlSize(.small)
                .disabled(coordinator.isCheckingAries)
            }

            if !coordinator.ariesProviders.isEmpty {
                let currentProvider = selectedProviderBinding.wrappedValue
                let hasCurrentProvider = coordinator.ariesProviders.contains {
                    $0.id.caseInsensitiveCompare(currentProvider) == .orderedSame
                }
                Picker(L("Default Provider"), selection: selectedProviderBinding) {
                    if !hasCurrentProvider {
                        Text(L("%@ (Unavailable)", currentProvider)).tag(currentProvider)
                        Divider()
                    }
                    ForEach(coordinator.ariesProviders) { provider in
                        let label = provider.signedIn
                            ? provider.name
                            : L("%@ (Not signed in)", provider.name)
                        Text(label).tag(provider.id)
                    }
                }
            } else {
                HStack {
                    Text(L("Default Provider"))
                    Spacer()
                    Text(coordinator.ariesProviderDisplayName(for: coordinator.settings.ariesProvider))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            let currentModel = selectedModelBinding.wrappedValue
            let hasCurrentModel = availableModels.contains { $0.id == currentModel }
            Picker(L("Default Model"), selection: selectedModelBinding) {
                if !hasCurrentModel {
                    Text(L("%@ (Unavailable)", currentModel)).tag(currentModel)
                    Divider()
                }
                ForEach(availableModels) { option in
                    Text(option.displayName).tag(option.id)
                }
            }

            let currentEffort = selectedEffortBinding.wrappedValue
            let hasCurrentEffort = currentEffort.isEmpty || availableThinkingOptions.contains { $0.id == currentEffort }
            let effortIsStale = !currentEffort.isEmpty && !coordinator.ariesProviders.isEmpty && !hasCurrentEffort
            if !availableThinkingOptions.isEmpty || !currentEffort.isEmpty {
                Picker(L("Default Reasoning Effort"), selection: selectedEffortBinding) {
                    if !hasCurrentEffort {
                        Text(
                            coordinator.ariesProviders.isEmpty
                                ? currentEffort
                                : L("%@ (Unavailable)", currentEffort)
                        ).tag(currentEffort)
                        Divider()
                    }
                    Text(followDefaultEffortLabel).tag("")
                    if !availableThinkingOptions.isEmpty {
                        Divider()
                        ForEach(availableThinkingOptions) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                }

                if effortIsStale {
                    HStack(spacing: 8) {
                        Text(L("Saved effort \"%@\" is not offered by this model. Reset to Follow Default or choose a supported option.", currentEffort))
                            .font(.caption)
                            .foregroundStyle(CDTheme.statusAmber)
                        Spacer()
                        Button(L("Use Aries Default")) {
                            coordinator.settings.ariesEffort = nil
                        }
                        .controlSize(.small)
                    }
                }
            }

            Toggle(
                L("Use Aries isolated worktree by default (recommended; leaves your current branch untouched)"),
                isOn: $coordinator.settings.ariesWorktree
            )

            Text(L("Aries checks out the verified PR commit in its own isolated worktree and manages cleanup when sessions are archived. CollabDock never bypasses Aries permission prompts; sessions requiring approval show Needs Permission."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Inline status banner shown on the confirmation card when Aries cannot run because no local repository checkout is mapped.
struct AriesMissingDirectoryBanner: View {
    let repository: String?
    let onChooseFolder: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(CDTheme.statusAmber)
                    .padding(.top, 1)
                Text(
                    repository.map {
                        L("Aries requires a local Git checkout for %@. Choose a folder below or bind it in Settings → Workspace.", $0)
                    } ?? L("Aries requires a local Git checkout for this PR. Choose a folder below or bind it in Settings → Workspace.")
                )
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                CDPillButton(title: L("Choose Folder..."), systemImage: "folder") {
                    onChooseFolder()
                }
                Spacer()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            CDTheme.statusAmber.opacity(scheme == .dark ? 0.12 : 0.09),
            in: RoundedRectangle(cornerRadius: CDTheme.innerCornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CDTheme.innerCornerRadius, style: .continuous)
                .strokeBorder(CDTheme.statusAmber.opacity(0.32), lineWidth: 0.7)
        )
    }
}

/// Inline status banner shown on the confirmation card when the local Aries service, provider, model, or effort is unavailable.
struct AriesUnavailableBanner: View {
    let message: String
    let isChecking: Bool
    var recoveryActionTitle: String? = nil
    var onRecoveryAction: (() -> Void)? = nil
    let onOpenAries: () -> Void
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 6) {
                if isChecking {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(.top, 2)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(CDTheme.statusAmber)
                        .padding(.top, 1)
                }
                Text(isChecking ? L("Checking local Aries service...") : message)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !isChecking {
                HStack(spacing: 6) {
                    if let recoveryActionTitle, let onRecoveryAction {
                        CDPillButton(title: recoveryActionTitle, systemImage: "arrow.uturn.backward") {
                            onRecoveryAction()
                        }
                    } else {
                        CDPillButton(title: L("Open Aries"), systemImage: "sparkles") {
                            onOpenAries()
                        }
                    }
                    CDPillButton(title: L("Retry"), systemImage: "arrow.clockwise") {
                        onRetry()
                    }
                    Spacer()
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            CDTheme.statusAmber.opacity(scheme == .dark ? 0.12 : 0.09),
            in: RoundedRectangle(cornerRadius: CDTheme.innerCornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CDTheme.innerCornerRadius, style: .continuous)
                .strokeBorder(CDTheme.statusAmber.opacity(0.32), lineWidth: 0.7)
        )
    }
}

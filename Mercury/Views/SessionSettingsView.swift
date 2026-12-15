import ChatCore
import MercuryKit
import SwiftUI

/// Per-chat settings, as Desktop's model, reasoning and approval menus offer
/// them (hermes v0.23): the model and reasoning effort apply to this chat
/// only, YOLO to this chat only, and the approval mode to the whole profile.
struct SessionSettingsView: View {
    @Bindable var controller: ChatController
    @Environment(\.dismiss) private var dismiss

    @State private var approvalMode: ApprovalMode?
    @State private var error: String?
    @State private var busy = false
    @State private var accountUsageShown = false
    @State private var worktreeRows: [WorktreeRow] = []
    @State private var subagentRoster: SubagentRoster?

    private var store: TranscriptStore { controller.store }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        ModelPickerView(controller: controller)
                    } label: {
                        LabeledContent("Model") {
                            Text(store.model ?? "Default")
                                .lineLimit(1)
                        }
                    }
                    Picker("Reasoning", selection: reasoningBinding) {
                        Text("Default").tag(String?.none)
                        ForEach(ReasoningLevels.all, id: \.self) { level in
                            Text(level.capitalized).tag(String?.some(level))
                        }
                    }
                } header: {
                    Text("This chat")
                } footer: {
                    Text("Changes apply to this chat only. During a turn they take effect on the next one.")
                }

                Section {
                    Toggle("Auto-approve commands (YOLO)", isOn: yoloBinding)
                    Picker("Approval mode", selection: approvalBinding) {
                        Text("Ask every time").tag(ApprovalMode?.some(.manual))
                        Text("Smart").tag(ApprovalMode?.some(.smart))
                        Text("Never ask").tag(ApprovalMode?.some(.off))
                        if approvalMode == nil {
                            Text("Unknown").tag(ApprovalMode?.none)
                        }
                    }
                } header: {
                    Text("Approvals")
                } footer: {
                    Text(
                        "YOLO skips approvals in this chat only. Approval mode is the profile's default for every chat\(store.profileName.map { " in \($0)" } ?? "")."
                    )
                }

                if controller.sessionTools.isAvailable(.accountUsage) {
                    Section {
                        Button("Account usage") { accountUsageShown = true }
                    }
                }

                if !worktreeRows.isEmpty {
                    Section("Worktrees") {
                        ForEach(worktreeRows) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.folder)
                                Text("\(row.branch) · \(row.lanes)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(row.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }

                if controller.sessionTools.isAvailable(.subagents), let roster = subagentRoster, !roster.isEmpty {
                    Section {
                        NavigationLink {
                            SubagentsView(controller: controller)
                        } label: {
                            LabeledContent("Subagents") { Text(SubagentRows.summary(roster)) }
                        }
                    }
                }

                if controller.sessionTools.isAvailable(.checkpoints) {
                    Section {
                        NavigationLink("Checkpoints") { CheckpointsView(controller: controller) }
                    }
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(busy)
            .sheet(isPresented: $accountUsageShown) { AccountUsageSheet(controller: controller) }
            .navigationTitle("Session Settings")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                approvalMode = await controller.loadApprovalMode()
                    ?? store.approvalMode.flatMap(ApprovalMode.init(rawValue:))
            }
            // hermes ≥ v1.0.4 re-sends session.info with `approval_mode` when
            // the profile's mode changes anywhere (Desktop, `hermes config
            // set`, a hand edit): follow it while the sheet is open.
            .onChange(of: store.approvalMode) { _, raw in
                if let mode = raw.flatMap(ApprovalMode.init(rawValue:)) { approvalMode = mode }
            }
            // Keyed by the runtime and the gating: a sheet opened before
            // the resume finished loads once the session is open.
            .task(id: "\(controller.runtimeID ?? "")|\(controller.sessionTools.isAvailable(.worktrees))") {
                let worktrees = await controller.loadWorktrees()
                guard !Task.isCancelled else { return }
                worktreeRows = WorktreeRows.rows(worktrees)
            }
            .task(id: "\(controller.runtimeID ?? "")|\(controller.sessionTools.isAvailable(.subagents))") {
                guard controller.sessionTools.isAvailable(.subagents) else {
                    subagentRoster = nil
                    return
                }
                // Polled while the sheet's root is on screen, so a child that
                // starts (or the last one ending) shows without reopening. A
                // failed poll keeps the last roster rather than flicker.
                while !Task.isCancelled {
                    if let roster = try? await controller.loadSubagents() {
                        guard !Task.isCancelled else { return }
                        subagentRoster = roster
                    }
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 420, minHeight: 380)
        #endif
    }

    private var reasoningBinding: Binding<String?> {
        Binding(
            get: { store.reasoningEffort.flatMap { ReasoningLevels.all.contains($0) ? $0 : nil } },
            set: { level in
                guard let level else { return }
                run { await controller.setReasoning(level) }
            })
    }

    private var yoloBinding: Binding<Bool> {
        Binding(
            get: { store.yolo ?? false },
            set: { enabled in run { await controller.setYolo(enabled) } })
    }

    private var approvalBinding: Binding<ApprovalMode?> {
        Binding(
            get: { approvalMode },
            set: { mode in
                guard let mode else { return }
                let previous = approvalMode
                approvalMode = mode
                run {
                    let failure = await controller.setApprovalMode(mode)
                    if failure != nil { approvalMode = previous }
                    return failure
                }
            })
    }

    /// One write at a time; the server's `session.info` repaints the values.
    private func run(_ write: @escaping @MainActor () async -> String?) {
        busy = true
        error = nil
        Task {
            error = await write()
            busy = false
        }
    }
}

/// Providers and their models, from `model.options`.
private struct ModelPickerView: View {
    @Bindable var controller: ChatController
    @Environment(\.dismiss) private var dismiss

    @State private var options: ModelOptions?
    @State private var loadError: String?
    @State private var switchError: String?
    @State private var confirming: (model: String, provider: String, message: String)?
    @State private var showAll: Set<String> = []
    /// Providers whose models are shown. Starts with the one holding the
    /// current model, so a long catalogue opens as a short list of headers.
    @State private var expanded: Set<String> = []
    @State private var switching = false

    var body: some View {
        List {
            if let switchError {
                Text(switchError).foregroundStyle(.red)
            }
            if let options {
                ForEach(options.providers) { provider in
                    Section {
                        if expanded.contains(provider.slug) {
                            ForEach(visibleModels(provider), id: \.self) { model in
                                Button {
                                    pick(model, provider: provider.slug)
                                } label: {
                                    HStack {
                                        Text(model)
                                            .foregroundStyle(provider.authenticated ? .primary : .secondary)
                                        Spacer()
                                        if isCurrent(model, provider: provider) {
                                            Image(systemName: "checkmark").foregroundStyle(.tint)
                                        }
                                    }
                                }
                                .disabled(!provider.authenticated || switching)
                            }
                            if hiddenCount(provider) > 0 {
                                Button("Show all \(provider.models.count) models") {
                                    showAll.insert(provider.slug)
                                }
                            }
                        }
                    } header: {
                        ProviderHeader(
                            name: provider.name,
                            count: provider.models.count,
                            isExpanded: expanded.contains(provider.slug),
                            caption: controller.sessionTools.isAuthority
                                ? UsageCaption.make(usage: provider.usage, limit: provider.limit) : nil
                        ) {
                            withAnimation {
                                if expanded.contains(provider.slug) {
                                    expanded.remove(provider.slug)
                                } else {
                                    expanded.insert(provider.slug)
                                }
                            }
                        }
                    } footer: {
                        if !provider.authenticated {
                            Text("Not signed in on the server.")
                        } else if let warning = provider.warning {
                            Text(warning)
                        }
                    }
                }
            } else if let loadError {
                Text(loadError).foregroundStyle(.red)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Model")
        .task {
            do {
                let loaded = try await controller.loadModelOptions()
                expanded = initiallyExpanded(loaded)
                options = loaded
            } catch {
                loadError = (error as? HermesError)?.errorDescription ?? error.localizedDescription
                return
            }
            // The server refreshes plan usage in the background after this
            // call; read it once more while the picker is still open. The
            // task (and the sleep) is cancelled when the picker closes.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let refreshed = try? await controller.loadModelOptions() else { return }
            options = refreshed
        }
        .alert(
            "Switch to a more expensive model?",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { pending in
            Button("Switch") { pick(pending.model, provider: pending.provider, confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.message)
        }
    }

    /// The provider of the current model; failing that the first one the
    /// server is signed in to.
    private func initiallyExpanded(_ options: ModelOptions) -> Set<String> {
        if let current = options.providers.first(where: { provider in
            provider.models.contains { isCurrent($0, provider: provider, in: options) }
        }) {
            return [current.slug]
        }
        if let first = options.providers.first(where: \.authenticated) ?? options.providers.first {
            return [first.slug]
        }
        return []
    }

    private func isCurrent(
        _ model: String, provider: ModelOptions.Provider, in options: ModelOptions
    ) -> Bool {
        let current = controller.store.model ?? options.currentModel
        let currentProvider = controller.store.provider ?? options.currentProvider
        return model == current && (currentProvider == nil || currentProvider == provider.slug)
    }

    private func isCurrent(_ model: String, provider: ModelOptions.Provider) -> Bool {
        options.map { isCurrent(model, provider: provider, in: $0) } ?? false
    }

    /// The provider's featured short list first, like Desktop; every model
    /// once the user asks, and always the current one.
    private func visibleModels(_ provider: ModelOptions.Provider) -> [String] {
        guard !showAll.contains(provider.slug), !provider.featuredModels.isEmpty else {
            return provider.models
        }
        var models = provider.featuredModels
        if let current = controller.store.model, provider.models.contains(current),
            !models.contains(current)
        {
            models.insert(current, at: 0)
        }
        return models
    }

    private func hiddenCount(_ provider: ModelOptions.Provider) -> Int {
        provider.models.count - visibleModels(provider).count
    }

    private func pick(_ model: String, provider: String, confirmed: Bool = false) {
        switching = true
        switchError = nil
        Task {
            switch await controller.switchModel(model, provider: provider, confirmed: confirmed) {
            case .switched:
                switching = false
                dismiss()
            case .needsConfirmation(let message):
                switching = false
                confirming = (model, provider, message)
            case .failed(let message):
                switching = false
                switchError = message
            }
        }
    }
}

/// A provider's section header that folds its model list away.
private struct ProviderHeader: View {
    let name: String
    let count: Int
    let isExpanded: Bool
    var caption: UsageCaption? = nil
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(name)
                    Spacer()
                    if !isExpanded {
                        Text("\(count)")
                            .monospacedDigit()
                    }
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                if let caption {
                    Text(caption.text)
                        .font(.caption)
                        .foregroundStyle(caption.tone == .warning ? Color.orange : Color.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(name)
        .accessibilityValue(
            [isExpanded ? "Expanded" : "Collapsed, \(count) models", caption?.text].compactMap { $0 }
                .joined(separator: ", "))
        .accessibilityHint(isExpanded ? "Hides its models" : "Shows its models")
    }
}

/// `session.account_usage`: the provider's plan-usage report, line by line.
private struct AccountUsageSheet: View {
    let controller: ChatController
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String]?
    @State private var loadError: String?
    @State private var loading = false

    private var hasContent: Bool {
        lines?.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
    }

    var body: some View {
        NavigationStack {
            Group {
                if let loadError {
                    VStack(spacing: 12) {
                        Text(loadError)
                            .multilineTextAlignment(.center)
                        Button("Retry") { Task { await load() } }
                    }
                    .padding()
                } else if let lines, hasContent {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .textSelection(.enabled)
                        .padding()
                    }
                } else if lines != nil {
                    Text("This provider doesn't report plan usage.")
                        .foregroundStyle(.secondary)
                        .padding()
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Account usage")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await load() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(loading)
                }
            }
            .task { await load() }
        }
        #if os(macOS)
            .frame(minWidth: 420, minHeight: 320)
        #endif
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            lines = try await controller.loadAccountUsage().lines
            loadError = nil
        } catch {
            loadError = (error as? HermesError)?.errorDescription ?? error.localizedDescription
        }
    }
}

import ChatCore
import MercuryKit
import SwiftUI

/// A bot's routines: the cron jobs in its profile's store. Lists them with
/// pause and delete; a row opens its details, runs and editor.
struct RoutinesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let title: String

    @State private var store: RoutineStore?
    @State private var deleteTarget: CronJob?
    @State private var creating = false
    private let profile: String

    init(profile: String, title: String) {
        self.profile = profile
        self.title = title
    }

    var body: some View {
        NavigationStack {
            Group {
                if let store { list(store) } else { ProgressView() }
            }
            .navigationTitle("\(title)'s Routines")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                if let store, store.canManage {
                    ToolbarItem(placement: .primaryAction) {
                        Button { creating = true } label: { Label("New Routine", systemImage: "plus") }
                    }
                }
            }
            .navigationDestination(for: String.self) { jobID in
                if let store { RoutineDetailView(store: store, jobID: jobID, close: { dismiss() }) }
            }
        }
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 460)
        #endif
        // cron.changed fires on every store mutation (including our own
        // toggles) and on job fires, so a refetch keeps next-run/status live.
        .task(id: model.cronEpoch) {
            let store = store ?? RoutineStore(profile: profile) { [model] in model.connection }
            self.store = store
            await store.load()
        }
        .task(id: store?.anyRunning) { await store?.followRuns() }
        .sheet(isPresented: $creating) {
            if let store { RoutineEditor(store: store, job: nil) }
        }
    }

    private func list(_ store: RoutineStore) -> some View {
        List {
            if let errorMessage = store.errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            ForEach(store.jobs) { job in
                if store.canManage {
                    NavigationLink(value: job.jobID) { row(job, store) }
                } else {
                    row(job, store)
                }
            }
            if store.jobs.isEmpty && !store.loading && store.errorMessage == nil {
                ContentUnavailableView(
                    "No routines",
                    systemImage: "clock.badge.questionmark",
                    description: Text(
                        store.canManage
                            ? "Tap + to add one, or ask \(title): “every morning, summarize my inbox”."
                            : "Ask \(title) to set one up: “every morning, summarize my inbox”."
                    ))
            }
        }
        .overlay { if store.loading && store.jobs.isEmpty { ProgressView() } }
        .refreshable { await store.load() }
        .confirmationDialog(
            "Delete “\(deleteTarget?.displayName ?? "this routine")”? It stops running permanently.",
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Routine", role: .destructive) {
                if let target = deleteTarget { Task { await store.remove(target) } }
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        }
    }

    private func row(_ job: CronJob, _ store: RoutineStore) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(job.displayName).lineLimit(1)
                Text(job.scheduleWords).font(.caption).foregroundStyle(.secondary)
                status(job, store).font(.caption).foregroundStyle(.secondary)
                if let error = job.lastFireError, !error.isEmpty {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer()
            Toggle(
                "Enabled",
                isOn: Binding(
                    get: { job.enabled },
                    set: { enabled in Task { await store.setEnabled(job, enabled) } })
            )
            .labelsHidden()
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { deleteTarget = job } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .contextMenu {
            Button(role: .destructive) { deleteTarget = job } label: {
                Label("Delete…", systemImage: "trash")
            }
        }
    }

    @ViewBuilder private func status(_ job: CronJob, _ store: RoutineStore) -> some View {
        if store.isRunning(job) {
            Label("Running now", systemImage: "circle.dotted").foregroundStyle(.tint)
        } else {
            HStack(spacing: 6) {
                if !job.enabled {
                    Text(job.state == "completed" ? "Finished" : "Paused")
                } else if let next = job.nextRunAt {
                    Text("Next \(next, format: .relative(presentation: .named))")
                }
                if job.lastRunFailed { Text("Last run failed").foregroundStyle(.red) }
            }
        }
    }
}

extension CronJob {
    /// The schedule in words where they fit, else as stored.
    var scheduleWords: String { RoutineSchedule(scheduleSpec, text: self.schedule).summary() }

    var lastRunFailed: Bool { lastStatus == "error" || lastStatus == "failed" }
}

// MARK: - Details

/// One routine: run it, see its past runs, edit it.
private struct RoutineDetailView: View {
    @Environment(WindowNavigation.self) private var navigation
    let store: RoutineStore
    let jobID: String
    /// Closes the whole sheet, so an opened run is visible behind it.
    let close: () -> Void

    @State private var runs: [CronRun]?
    @State private var runsError: String?
    @State private var limit = Self.pageSize
    @State private var editing = false
    @State private var confirmingResume = false
    @State private var expanded: Set<String> = []

    private static let pageSize = 20
    /// The server returns no more than this.
    private static let maxRuns = 100

    /// What a new or finished run changes.
    private struct RunsKey: Equatable {
        var running: Bool
        var lastRunAt: Date?
        var limit: Int
    }

    var body: some View {
        if let job = store.job(jobID) {
            content(job)
        } else {
            ContentUnavailableView("This routine was deleted", systemImage: "trash")
        }
    }

    private func content(_ job: CronJob) -> some View {
        List {
            if let errorMessage = store.errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            Section {
                LabeledContent("When", value: job.scheduleWords)
                if job.enabled, let next = job.nextRunAt {
                    LabeledContent("Next run") {
                        Text(next, format: .dateTime.weekday().month().day().hour().minute())
                    }
                } else if !job.enabled {
                    LabeledContent("Next run", value: job.state == "completed" ? "Finished" : "Paused")
                }
                LabeledContent(
                    "Results go to",
                    value: RoutineDestinations.label(job.deliver ?? "local", profile: store.profile))
                if job.lastRunFailed, let error = job.lastError, !error.isEmpty {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                if let error = job.lastDeliveryError, !error.isEmpty {
                    Text("Not delivered: \(error)").font(.caption).foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            Section { runButton(job) }
            if job.isScriptOnly {
                Section("What it does") { Text("Runs a script on the server, without the bot.") }
            } else if let prompt = job.prompt, !prompt.isEmpty {
                Section("What it does") { Text(prompt).textSelection(.enabled) }
            }
            Section("Past runs") { runRows(job) }
        }
        .navigationTitle(job.displayName)
        #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button("Edit") { editing = true } }
        }
        .sheet(isPresented: $editing) { RoutineEditor(store: store, job: job) }
        .refreshable {
            await store.load()
            await loadRuns(job)
        }
        .task(
            id: RunsKey(running: store.isRunning(job), lastRunAt: job.lastRunAt, limit: limit)
        ) { await loadRuns(job) }
        .confirmationDialog(
            "“\(job.displayName)” is paused. Running it also turns its schedule back on.",
            isPresented: $confirmingResume, titleVisibility: .visible
        ) {
            Button("Run and Turn On") { start(job) }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private func runButton(_ job: CronJob) -> some View {
        if store.isStopping(job) {
            Label("Stopping…", systemImage: "stop.circle").foregroundStyle(.secondary)
        } else if store.isRunning(job) {
            HStack {
                ProgressView().controlSize(.small)
                Text("Running now")
                Spacer()
                Button("Stop", role: .destructive) { Task { await store.stop(job) } }
                    .buttonStyle(.borderless)
                    // Nothing to stop until the server has the run.
                    .disabled(!job.isRunning)
            }
        } else {
            Button {
                if job.enabled { start(job) } else { confirmingResume = true }
            } label: {
                Label("Run Now", systemImage: "play.fill")
            }
            .disabled(!job.enabled && job.state == "completed")
        }
    }

    /// Unstructured: leaving this screen must not cancel the request.
    private func start(_ job: CronJob) { Task { await store.run(job) } }

    @ViewBuilder private func runRows(_ job: CronJob) -> some View {
        if let runsError { Text(runsError).font(.caption).foregroundStyle(.red) }
        if let runs {
            if runs.isEmpty { Text("It hasn't run yet.").foregroundStyle(.secondary) }
            ForEach(runs) { run in
                Button { open(run, of: job) } label: { runRow(run) }
                    .buttonStyle(.plain)
            }
            if runs.count >= limit, limit < Self.maxRuns {
                Button("Show More") { limit = min(limit + Self.pageSize, Self.maxRuns) }
            }
        } else if runsError == nil {
            ProgressView()
        }
    }

    private func runRow(_ run: CronRun) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if let started = run.startedAt {
                    Text(started, format: .dateTime.month().day().hour().minute())
                }
                Spacer()
                if let outcome = run.outcome {
                    Text(outcome.label).font(.caption).foregroundStyle(outcome.color)
                }
                if run.sessionID != nil {
                    Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            if let detail = run.reason ?? run.preview, !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(expanded.contains(run.id) ? nil : 2)
            }
        }
        .contentShape(Rectangle())
        .accessibilityHint(run.sessionID == nil ? "" : "Opens the run's chat")
    }

    /// A run with a chat opens it; a script's output just unfolds.
    private func open(_ run: CronRun, of job: CronJob) {
        if let session = store.session(for: run, of: job) {
            navigation.route = .session(session)
            close()
        } else if expanded.remove(run.id) == nil {
            expanded.insert(run.id)
        }
    }

    private func loadRuns(_ job: CronJob) async {
        do {
            runs = try await store.runs(of: job, limit: limit)
            runsError = nil
        } catch {
            if !RoutineStore.isCancellation(error) { runsError = error.localizedDescription }
        }
    }
}

extension CronRun.Outcome {
    fileprivate var label: String {
        switch self {
        case .running: "Running"
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .notDelivered: "Not delivered"
        case .stopped: "Stopped"
        case .missed: "Missed"
        }
    }

    fileprivate var color: Color {
        switch self {
        case .running: .accentColor
        case .succeeded, .stopped: .secondary
        case .failed: .red
        case .notDelivered, .missed: .orange
        }
    }
}

// MARK: - Editor

/// Create a routine (`job` nil) or edit one.
private struct RoutineEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let store: RoutineStore

    @State private var draft: RoutineDraft
    @State private var targets: [CronDeliveryTarget] = []
    @State private var saving = false
    @State private var errorMessage: String?
    private let job: CronJob?

    init(store: RoutineStore, job: CronJob?) {
        self.store = store
        self.job = job
        _draft = State(initialValue: job.map { RoutineDraft($0) } ?? RoutineDraft(deliver: "local"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(job == nil ? "Name (optional)" : "Name", text: $draft.name)
                }
                if job?.isScriptOnly != true {
                    Section("What should it do?") {
                        TextField(
                            "Summarize my unread email", text: $draft.prompt, axis: .vertical
                        )
                        .lineLimit(3...12)
                    }
                }
                scheduleSection
                Section {
                    Picker("Send results to", selection: $draft.deliver) {
                        ForEach(destinations) { choice in
                            Text(choice.isReady ? choice.label : "\(choice.label) (not set up)")
                                .tag(choice.id)
                        }
                    }
                } footer: {
                    Text(destinationHint)
                }
                if let errorMessage {
                    Section { Text(errorMessage).font(.caption).foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle(job == nil ? "New Routine" : "Edit Routine")
            #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(job == nil ? "Create" : "Save") { Task { await save() } }
                        .disabled(saving || draft.problem != nil || (job != nil && !draft.hasChanges))
                }
            }
            .interactiveDismissDisabled(saving)
        }
        #if os(macOS)
            .frame(minWidth: 440, minHeight: 460)
        #endif
        .task {
            // Hermes files a routine set up in an app to the Inbox by default.
            if job == nil, model.inboxAvailable { draft.deliver = "inbox" }
            targets = await store.deliveryTargets()
        }
    }

    private var scheduleSection: some View {
        Section {
            Picker("Repeat", selection: $draft.schedule.frequency) {
                ForEach(RoutineSchedule.Frequency.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            switch draft.schedule.frequency {
            case .once:
                DatePicker("When", selection: $draft.schedule.moment)
            case .hourly:
                EmptyView()
            case .daily, .weekdays:
                time
            case .weekly:
                Picker("Day", selection: $draft.schedule.weekday) {
                    ForEach(0..<7, id: \.self) { Text(RoutineSchedule.weekdayName($0)).tag($0) }
                }
                time
            case .monthly:
                Picker("Day of the month", selection: $draft.schedule.monthday) {
                    ForEach(1...31, id: \.self) { Text("\($0)").tag($0) }
                }
                time
            case .custom:
                TextField("every 2 hours", text: $draft.schedule.custom)
                    .autocorrectionDisabled()
                    #if !os(macOS)
                        .textInputAutocapitalization(.never)
                    #endif
            }
        } header: {
            Text("When")
        } footer: {
            Text(scheduleHint)
        }
    }

    private var time: some View {
        DatePicker("Time", selection: $draft.schedule.moment, displayedComponents: .hourAndMinute)
    }

    private var scheduleHint: String {
        let clock = "Times are in \(job?.timezone ?? "the server's time zone")."
        switch draft.schedule.frequency {
        case .custom:
            return "Such as “every 2h”, “every monday 9am”, or a cron expression. \(clock)"
        case .hourly:
            return "Runs at the start of every hour."
        case .monthly where draft.schedule.monthday > 28:
            return "Months without a day \(draft.schedule.monthday) are skipped. \(clock)"
        default:
            return clock
        }
    }

    private var destinations: [RoutineDestinations.Choice] {
        RoutineDestinations.choices(
            targets: targets, profile: store.profile,
            // A script writes no chat to file in the Inbox.
            inbox: model.inboxAvailable && job?.isScriptOnly != true, current: draft.deliver)
    }

    private var destinationHint: String {
        if destinations.first(where: { $0.id == draft.deliver })?.isReady == false {
            return "This app has no home channel on the server yet, so results wouldn't arrive."
        }
        return "Every result is also kept under Past runs."
    }

    private func save() async {
        saving = true
        errorMessage = nil
        defer { saving = false }
        do {
            try await store.save(draft)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension RoutineSchedule.Frequency {
    fileprivate var label: String {
        switch self {
        case .once: "Once"
        case .hourly: "Every hour"
        case .daily: "Every day"
        case .weekdays: "Weekdays"
        case .weekly: "Every week"
        case .monthly: "Every month"
        case .custom: "Custom"
        }
    }
}

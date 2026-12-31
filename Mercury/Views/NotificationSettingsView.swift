#if os(iOS)
    import ChatCore
    import MercuryKit
    import SwiftUI

    /// Mercury Push for the connected server: master switch, per-profile
    /// switches, per-kind preferences, and a test notification.
    struct NotificationSettingsView: View {
        @Environment(AppModel.self) private var model
        @Environment(\.dismiss) private var dismiss
        @State private var inFlight = 0
        @State private var testResult: String?

        private var serverKey: String? { model.endpoint?.key }
        private var profileNames: [String] { model.profiles.map(\.name) }

        var body: some View {
            NavigationStack {
                Form {
                    if let rest = model.connection?.rest, let key = serverKey {
                        let choice = model.push.settings(for: key)
                        Section {
                            Toggle("Notifications", isOn: Binding(
                                get: { choice.enabled },
                                set: { on in run { on
                                    ? await model.push.enable(server: rest, profiles: profileNames)
                                    : await model.push.disable(server: rest, profiles: profileNames) } }))
                            if !choice.pendingRevocations.isEmpty {
                                Text("Removal pending for \(choice.pendingRevocations.keys.sorted().joined(separator: ", ")). Notifications may still arrive until the server confirms.")
                                    .font(.callout).foregroundStyle(.orange)
                                Button("Retry removal") {
                                    run { await model.push.sync(server: rest, profiles: profileNames) }
                                }
                            }
                            let denied = model.push.authorization == .denied
                            if denied {
                                Text(PushCoordinator.deniedMessage).font(.callout).foregroundStyle(.orange)
                                Button("Open Settings") { model.push.openSystemSettings() }
                            }
                            if let error = model.push.enableError, !(denied && error == PushCoordinator.deniedMessage) {
                                Text(error).font(.callout).foregroundStyle(.orange)
                            }
                            if let error = model.push.tokenError, error != model.push.enableError {
                                Text(error).font(.callout).foregroundStyle(.orange)
                            }
                        } header: {
                            Text(model.endpoint.map(model.serverName) ?? "")
                        } footer: {
                            Text("Notifications are delivered through the Mercury Push relay. Neither the relay nor Apple can read your conversations: commands and replies are encrypted for this device, and the rest is short generic text.")
                        }
                        .disabled(inFlight > 0)

                        if choice.enabled {
                            Section("Profiles") {
                                ForEach(profileNames, id: \.self) { name in
                                    VStack(alignment: .leading) {
                                        Toggle(name, isOn: Binding(
                                            get: { !choice.disabledProfiles.contains(name) },
                                            set: { on in run { await model.push.setProfile(
                                                name, enabled: on, server: rest, profiles: profileNames) } }))
                                        statusText(model.push.profileStatus[name])
                                    }
                                }
                            }
                            .disabled(inFlight > 0)
                            // Support is learned from a paired device; say nothing until one is paired.
                            if model.push.supportsSessionScope || model.push.profileStatus.values.contains(.paired) {
                                Section {
                                    if model.push.supportsSessionScope {
                                        Picker("Sessions that notify me", selection: Binding(
                                            get: { choice.sessionScope },
                                            set: { scope in run {
                                                await model.push.setSessionScope(scope, server: rest)
                                                // Clears an earlier scope's error once this one is in place.
                                                await model.syncPush()
                                            } })
                                        ) {
                                            Text("All sessions").tag(PushSessionScope.all)
                                            Text("Only this device's").tag(PushSessionScope.owned)
                                            Text("This device's, and others when I'm away").tag(PushSessionScope.ownedOrAway)
                                        }
                                        .pickerStyle(.inline)
                                        .labelsHidden()
                                    } else {
                                        Text("Update Mercury Push on the server to v0.2.0 or later to limit notifications to sessions from this device.")
                                            .font(.callout).foregroundStyle(.secondary)
                                    }
                                } header: {
                                    Text("Sessions")
                                } footer: {
                                    if model.push.supportsSessionScope {
                                        Text("Only this device's: sessions you start or send a message in from this device. Away means no computer with Hermes Desktop, its web app or Mercury Chat open has been used in the last 5 minutes. Mercury Chat on a Mac counts only while it's the active app. This choice doesn't affect cron and test notifications.")
                                    }
                                }
                                .disabled(inFlight > 0)
                            }
                            if !model.push.previewSupportedProfiles.isEmpty
                                || model.push.profileStatus.values.contains(.paired)
                            {
                                Section {
                                    if model.push.previewSupportedProfiles.isEmpty {
                                        Text("Update Mercury Push on the server to v0.3.0 or later to see commands and replies in notifications and answer from there.")
                                            .font(.callout).foregroundStyle(.secondary)
                                    } else {
                                        Toggle("Show commands and replies", isOn: Binding(
                                            get: { choice.showsPreviews },
                                            set: { on in run { await model.push.setShowsPreviews(
                                                on, server: rest, profiles: profileNames) } }))
                                    }
                                } header: {
                                    Text("Previews")
                                } footer: {
                                    if !model.push.previewSupportedProfiles.isEmpty {
                                        Text("Touch and hold a notification to approve or deny a command, or to answer a reply. Your device must be unlocked. To hide the text on the Lock Screen, use Show Previews in the Settings app.")
                                    }
                                }
                                .disabled(inFlight > 0)
                            }
                            Section("Notify me about") {
                                preferenceToggle("Approvals", \.approval, choice, rest)
                                preferenceToggle("Questions and password prompts", \.inputNeeded, choice, rest)
                                preferenceToggle("Responses", \.responseReady, choice, rest)
                                preferenceToggle("Failed turns", \.turnFailed, choice, rest)
                                preferenceToggle("Delegated tasks", \.taskDone, choice, rest)
                                preferenceToggle("Cron", \.cron, choice, rest)
                            }
                            .disabled(inFlight > 0)
                            Section {
                                Button("Send test notification") {
                                    run { testResult = await model.push.sendTest(server: rest) ?? "Sent." }
                                }
                                if let testResult { Text(testResult).font(.callout).foregroundStyle(.secondary) }
                            }
                            .disabled(inFlight > 0)
                        }
                        liveActivitySection(choice, key)
                        Section {
                            Link("Privacy Policy", destination: MercuryLinks.privacyPolicy)
                        }
                    } else {
                        Text("Connect to a server to set up notifications.")
                    }
                }
                .navigationTitle("Notifications")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                .task {
                    await model.push.refreshAuthorization()
                    await model.syncPush()
                }
            }
        }

        /// Shown with notifications off too: the app updates its activities itself while it runs.
        private func liveActivitySection(_ choice: ServerPushSettings, _ key: String) -> some View {
            Section {
                Toggle("Show running turns", isOn: Binding(
                    get: { choice.showsLiveActivities },
                    set: { model.push.setLiveActivities($0, serverKey: key) }))
                if choice.showsLiveActivities {
                    Toggle("Show chat titles", isOn: Binding(
                        get: { choice.liveActivityTitles },
                        set: { model.push.setLiveActivityTitles($0, serverKey: key) }))
                    if !choice.enabled {
                        Text("Turn on notifications to keep them up to date while Mercury Chat is closed.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if model.push.liveActivityProfiles.isEmpty,
                        model.push.profileStatus.values.contains(.paired)
                    {
                        Text("Update Mercury Push on the server to v0.4.0 or later to keep them up to date while Mercury Chat is closed.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Live Activities")
            } footer: {
                Text("A turn you start here shows its progress on the Lock Screen and in the Dynamic Island. The push relay and Apple can read these updates: whether Hermes is working, waiting for you or done, and when the turn began. Titles stay on this device, but anyone who sees your Lock Screen can read them.")
            }
        }

        private func run(_ work: @escaping @MainActor () async -> Void) {
            inFlight += 1
            Task {
                await work()
                inFlight -= 1
            }
        }

        @ViewBuilder private func statusText(_ status: ProfilePushStatus?) -> some View {
            switch status {
            case .paired?: Text("Paired").font(.caption).foregroundStyle(.secondary)
            case .pairing?: Text("Pairing…").font(.caption).foregroundStyle(.secondary)
            case .error(let message)?: Text(message).font(.caption).foregroundStyle(.red)
            case .off?: Text("Off").font(.caption).foregroundStyle(.secondary)
            case nil: EmptyView()
            }
        }

        private func preferenceToggle(
            _ title: String, _ keyPath: WritableKeyPath<PushPreferences, Bool>,
            _ choice: ServerPushSettings, _ rest: HermesRESTClient
        ) -> some View {
            Toggle(title, isOn: Binding(
                get: { choice.preferences[keyPath: keyPath] },
                set: { on in
                    var updated = choice.preferences
                    updated[keyPath: keyPath] = on
                    run { await model.push.setPreferences(updated, server: rest) }
                }))
        }
    }
#endif

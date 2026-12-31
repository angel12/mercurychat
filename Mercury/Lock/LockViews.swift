import SwiftUI

/// What covers a window: the app's name in the app switcher, and the way back
/// in while it's locked.
struct LockScreenView: View {
    let lock: AppLock

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.padding()
            #if os(macOS)
                // A small sheet or alert.
                if lock.isLocked { button.padding(8) }
                Color.clear
            #else
                ScrollView { content.padding() }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(visionOS)
            .glassBackgroundEffect()
        #endif
    }

    private var content: some View {
        VStack(spacing: 16) {
            Image("MercuryIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 80, height: 80)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)
            Text(lock.isLocked ? "Mercury Chat is locked" : "Mercury Chat")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if lock.isLocked {
                if let problem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                button
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
    }

    private var problem: String? {
        switch lock.unlockProblem {
        case .noPasscode:
            "App Lock can't work because \(LockCopy.noPasscode). To lock Mercury Chat again, \(LockCopy.setPasscode), then turn App Lock back on."
        case .failed: LockCopy.failed
        case nil: nil
        }
    }

    @ViewBuilder private var button: some View {
        Group {
            if lock.unlockProblem == .noPasscode {
                Button("Turn Off App Lock and Open") { Task { await lock.openWithoutPasscode() } }
            } else {
                Button {
                    Task { await lock.unlock() }
                } label: {
                    Label("Unlock with \(lock.method.name)", systemImage: lock.method.systemImage)
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .disabled(lock.isAuthenticating)
    }
}

/// The App Lock section of the settings.
struct AppLockSection: View {
    let lock: AppLock

    var body: some View {
        Section {
            Toggle("Require \(lock.method.name)", isOn: Binding(
                get: { lock.isEnabled },
                set: { on in Task { await lock.setEnabled(on) } }))
                .disabled(lock.isAuthenticating)
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.orange)
            }
            if lock.isEnabled {
                Picker("Lock", selection: Binding(get: { lock.delay }, set: { lock.setDelay($0) })) {
                    ForEach(AppLock.Delay.allCases) { Text($0.title).tag($0) }
                }
            }
            #if os(macOS)
                Text(LockCopy.explanation).font(.caption).foregroundStyle(.secondary)
            #endif
        } header: {
            Text("App Lock")
        } footer: {
            #if !os(macOS)
                Text(LockCopy.explanation)
            #endif
        }
        .onDisappear { lock.clearSettingsProblem() }
    }

    private var problem: String? {
        switch lock.settingsProblem {
        case .noPasscode:
            "App Lock needs a \(LockCopy.passcode), and \(LockCopy.noPasscode). First, \(LockCopy.setPasscode)."
        case .failed: LockCopy.failed
        case nil: nil
        }
    }
}

#if !os(macOS)
    /// macOS has this in Settings › General.
    struct AppLockSettingsView: View {
        @Environment(\.dismiss) private var dismiss
        let lock: AppLock

        var body: some View {
            NavigationStack {
                Form { AppLockSection(lock: lock) }
                    .navigationTitle("App Lock")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            }
        }
    }
#endif

private enum LockCopy {
    static let failed = "That didn't work. Try again."

    #if os(macOS)
        static let passcode = "password"
        static let noPasscode = "your Mac account has no password"
        static let setPasscode = "set one in System Settings"
        static let explanation =
            "Locks when you switch to another app, after the time you choose, and whenever Mercury Chat opens. Your Mac password always works too. Voice conversations keep going while it's locked."
    #else
        static let passcode = "passcode"
        static let noPasscode = "this device has no passcode"
        static let setPasscode = "set one in the Settings app"
        #if os(iOS)
            static let explanation =
                "Locks when you leave Mercury Chat, after the time you choose, and whenever it starts. Your device passcode always works too. Notifications and voice conversations keep going while it's locked: notifications can still show commands and replies, and be answered from an unlocked device. To hide that text, use Notifications in Mercury Chat."
        #else
            static let explanation =
                "Locks when you leave Mercury Chat, after the time you choose, and whenever it starts. Your device passcode always works too. Voice conversations keep going while it's locked."
        #endif
    #endif
}

extension DeviceAuthenticationMethod {
    var name: String {
        switch self {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .passcode:
            #if os(macOS)
                "Password"
            #else
                "Passcode"
            #endif
        }
    }

    var systemImage: String {
        switch self {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .passcode: "lock.open"
        }
    }
}

extension AppLock.Delay {
    var title: String {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "After 1 minute"
        case .fiveMinutes: "After 5 minutes"
        case .fifteenMinutes: "After 15 minutes"
        }
    }
}

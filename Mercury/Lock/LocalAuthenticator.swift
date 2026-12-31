import LocalAuthentication

@MainActor
final class LocalAuthenticator: DeviceAuthenticator {
    var method: DeviceAuthenticationMethod {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            return .passcode
        }
        return switch context.biometryType {
        case .faceID: .faceID
        case .touchID: .touchID
        case .opticID: .opticID
        default: .passcode
        }
    }

    /// `deviceOwnerAuthentication` falls back to the device passcode (the
    /// account password on a Mac), so failed biometrics never lock anyone out.
    /// A new context each time: a used one answers without asking again.
    func authenticate(for purpose: DeviceAuthenticationPurpose) async -> DeviceAuthenticationOutcome {
        let context = LAContext()
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: Self.reason(for: purpose)) {
                success, error in
                continuation.resume(returning: success ? .success : Self.outcome(of: error))
            }
        }
    }

    nonisolated private static func outcome(of error: (any Error)?) -> DeviceAuthenticationOutcome {
        switch (error as? LAError)?.code {
        case .passcodeNotSet: .noPasscode
        case .userCancel, .systemCancel, .appCancel: .cancelled
        default: .failed
        }
    }

    private static func reason(for purpose: DeviceAuthenticationPurpose) -> String {
        #if os(macOS)
            // Shown as "Mercury Chat is trying to …".
            switch purpose {
            case .unlock: "unlock your chats"
            case .turnOn: "turn on App Lock"
            case .turnOff: "turn off App Lock"
            }
        #else
            switch purpose {
            case .unlock: "Unlock Mercury Chat"
            case .turnOn: "Turn on App Lock"
            case .turnOff: "Turn off App Lock"
            }
        #endif
    }
}

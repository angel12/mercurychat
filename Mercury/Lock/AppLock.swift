import Foundation
import Observation

/// Checks that the person here is the device's owner: Face ID, Touch ID or
/// Optic ID, else the passcode (LocalAuthentication in the app, a fake in tests).
@MainActor protocol DeviceAuthenticator: AnyObject {
    /// What the system will ask for.
    var method: DeviceAuthenticationMethod { get }
    func authenticate(for purpose: DeviceAuthenticationPurpose) async -> DeviceAuthenticationOutcome
}

enum DeviceAuthenticationMethod: Equatable { case faceID, touchID, opticID, passcode }
enum DeviceAuthenticationPurpose: Equatable { case unlock, turnOn, turnOff }
enum DeviceAuthenticationOutcome: Equatable {
    case success
    /// By the user or the system.
    case cancelled
    /// The device has no passcode, so nobody can be checked.
    case noPasscode
    case failed
}

/// App Lock: decides when Mercury is locked and which windows are covered. It
/// guards the screen only; connections, drafts, push and calls never ask it.
///
/// The platform reports what the app is doing (`LockCovers`) and covers its
/// windows on `onChange`.
@MainActor @Observable
final class AppLock {
    enum Delay: Int, CaseIterable, Identifiable {
        case immediately = 0
        case oneMinute = 60
        case fiveMinutes = 300
        case fifteenMinutes = 900

        var id: Int { rawValue }
        var duration: Duration { .seconds(rawValue) }
    }

    enum Presence { case active, inactive, background }
    enum Problem: Equatable { case noPasscode, failed }

    static let enabledKey = "appLockEnabled"
    static let delayKey = "appLockDelay"
    /// The system's prompt can itself take the app out of the foreground, and
    /// its end can be reported before the return. Only a longer absence counts.
    static let promptGrace: Duration = .seconds(5)

    private(set) var isEnabled: Bool { didSet { if isEnabled != oldValue { onChange?() } } }
    private(set) var delay: Delay
    private(set) var isAuthenticating = false
    /// Why the last try didn't unlock. A cancelled one needs no words.
    private(set) var unlockProblem: Problem?
    /// Why the lock couldn't be turned on or off.
    private(set) var settingsProblem: Problem?

    private var locked: Bool { didSet { if locked != oldValue { onChange?() } } }
    private var awaySince: ContinuousClock.Instant?
    @ObservationIgnored private var awayLimit: Duration = .zero
    /// One prompt each time the user comes back: a cancelled one isn't repeated.
    @ObservationIgnored private var promptsOnReturn = true
    @ObservationIgnored private var leftDuringPrompt = false
    @ObservationIgnored private var grace = AppLock.promptGrace
    /// When the app went to the background with a prompt still up.
    @ObservationIgnored private var leftPromptAt: ContinuousClock.Instant?
    /// The scene is inactive because of our own prompt, not the app switcher.
    @ObservationIgnored private var inactiveFromPrompt = false {
        didSet { if inactiveFromPrompt != oldValue { onChange?() } }
    }
    /// Where the user asked to go while locked; the latest wins. Leaving again
    /// drops it: a voice Shortcut must not open the microphone hours later.
    @ObservationIgnored private var waiting: (@MainActor () -> Void)?

    /// Called at once, not on the next view update: a window must be covered
    /// before the system takes its picture.
    @ObservationIgnored var onChange: (() -> Void)?
    /// The app was left, and locks after this long. For windows that stay on
    /// screen then (macOS), which need `checkTime()` once it has passed.
    @ObservationIgnored var onAway: ((Duration) -> Void)?

    @ObservationIgnored private let authenticator: any DeviceAuthenticator
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    /// `now` must keep counting while the device sleeps and ignore changes to
    /// the date and time, as `ContinuousClock` does.
    init(
        authenticator: any DeviceAuthenticator, defaults: UserDefaults = .standard,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.authenticator = authenticator
        self.defaults = defaults
        self.now = now
        let enabled = defaults.bool(forKey: Self.enabledKey)
        isEnabled = enabled
        locked = enabled
        delay = Delay(rawValue: defaults.integer(forKey: Self.delayKey)) ?? .immediately
    }

    var method: DeviceAuthenticationMethod { authenticator.method }

    /// True as soon as the time is up, even before anything has checked it.
    var isLocked: Bool { locked || timeIsUp }

    func covers(_ presence: Presence) -> Bool {
        guard isEnabled else { return false }
        if isLocked { return true }
        return switch presence {
        case .active: false
        case .inactive: !inactiveFromPrompt
        case .background: true
        }
    }

    // MARK: What the app is doing

    /// Something is in front of a window: the app switcher, or our own prompt.
    func becameInactive() {
        if isAuthenticating { inactiveFromPrompt = true }
    }

    /// The user left the app. `inBackground` when it can't just be behind the
    /// prompt: unless that ends in success, there is no grace.
    func left(inBackground: Bool = false) {
        guard !isAuthenticating else {
            leftDuringPrompt = true
            if inBackground {
                grace = .zero
                leftPromptAt = leftPromptAt ?? now()
            }
            return
        }
        waiting = nil
        guard isEnabled, awaySince == nil else { return }
        inactiveFromPrompt = false
        promptsOnReturn = true
        startAway(since: now(), limit: delay.duration)
    }

    /// The app is about to be on screen again.
    func returned() {
        // iOS can start the app before the first unlock after a restart, when
        // its settings can't be read yet and look off.
        if !isEnabled, defaults.bool(forKey: Self.enabledKey) {
            delay = Delay(rawValue: defaults.integer(forKey: Self.delayKey)) ?? .immediately
            locked = true
            isEnabled = true
        }
        checkTime()
        awaySince = nil
        leftDuringPrompt = false
        // Back before the prompt has ended: if it ends in success, that opens the app.
        if isEnabled, let leftPromptAt, now() - leftPromptAt >= delay.duration {
            promptsOnReturn = true
            locked = true
        }
        leftPromptAt = nil
    }

    /// The app is in front and can show a prompt.
    func becameActive() async {
        returned()
        inactiveFromPrompt = false
        guard locked, promptsOnReturn, !isAuthenticating else { return }
        await unlock()
    }

    func checkTime() {
        guard timeIsUp else { return }
        promptsOnReturn = true
        if !locked { unlockProblem = nil }
        locked = true
    }

    private var timeIsUp: Bool {
        guard isEnabled, let awaySince else { return false }
        return now() - awaySince >= awayLimit
    }

    private func startAway(since: ContinuousClock.Instant, limit: Duration) {
        awaySince = since
        awayLimit = limit
        checkTime()
        if !locked { onAway?(limit) }
    }

    // MARK: Unlocking

    func unlock() async {
        guard isLocked, !isAuthenticating else { return }
        unlockProblem = nil
        switch await authenticate(for: .unlock) {
        case .success: open()
        case .cancelled: break
        case .noPasscode: unlockProblem = .noPasscode
        case .failed: unlockProblem = .failed
        }
        promptEnded()
    }

    /// The passcode was removed, so nothing can unlock the app. The user, told
    /// so, turns the lock off to go on. One set since is asked for instead.
    func openWithoutPasscode() async {
        guard isLocked, unlockProblem == .noPasscode, !isAuthenticating else { return }
        switch await authenticate(for: .unlock) {
        case .success: open()
        case .noPasscode: turnOff()
        case .cancelled, .failed: unlockProblem = nil
        }
        promptEnded()
    }

    /// Do this now, or once the user has unlocked the app.
    func whenUnlocked(_ action: @escaping @MainActor () -> Void) {
        if isLocked { waiting = action } else { action() }
    }

    private func open() {
        awaySince = nil
        unlockProblem = nil
        locked = false
        let action = waiting
        waiting = nil
        action?()
    }

    private func authenticate(for purpose: DeviceAuthenticationPurpose) async -> DeviceAuthenticationOutcome {
        promptsOnReturn = false
        isAuthenticating = true
        grace = Self.promptGrace
        leftPromptAt = nil
        let outcome = await authenticator.authenticate(for: purpose)
        isAuthenticating = false
        // The app switcher cancels the prompt, and would then show an open app.
        if outcome != .success {
            inactiveFromPrompt = false
        } else {
            grace = Self.promptGrace
            leftPromptAt = nil
        }
        return outcome
    }

    /// Still away: the prompt may be about to hand the app back, or the user
    /// really left while it was up.
    private func promptEnded() {
        // iOS can suspend the app before the prompt's end is reported: the
        // time away counts from when the user left.
        let since = leftPromptAt ?? now()
        leftPromptAt = nil
        guard leftDuringPrompt else { return }
        leftDuringPrompt = false
        waiting = nil
        guard isEnabled else { return }
        startAway(since: since, limit: max(delay.duration, grace))
    }

    // MARK: Settings

    func setEnabled(_ enabled: Bool) async {
        guard enabled != isEnabled, !isLocked, !isAuthenticating else { return }
        settingsProblem = nil
        switch (await authenticate(for: enabled ? .turnOn : .turnOff), enabled) {
        case (.success, true):
            defaults.set(true, forKey: Self.enabledKey)
            isEnabled = true
        // Without a passcode the lock guards nothing, and nobody could turn it off.
        case (.success, false), (.noPasscode, false): turnOff()
        case (.noPasscode, true): settingsProblem = .noPasscode
        case (.failed, _): settingsProblem = .failed
        case (.cancelled, _): break
        }
        promptEnded()
    }

    func setDelay(_ delay: Delay) {
        self.delay = delay
        defaults.set(delay.rawValue, forKey: Self.delayKey)
    }

    func clearSettingsProblem() { settingsProblem = nil }

    private func turnOff() {
        defaults.set(false, forKey: Self.enabledKey)
        open()
        isEnabled = false
    }
}

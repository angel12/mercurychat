import Foundation
import MercuryKit
import Testing

@MainActor
final class FakeAuthenticator: DeviceAuthenticator {
    var method = DeviceAuthenticationMethod.faceID
    var outcome = DeviceAuthenticationOutcome.success
    private(set) var asked: [DeviceAuthenticationPurpose] = []
    /// What happens while the prompt is up.
    var duringPrompt: (@MainActor () async -> Void)?

    func authenticate(for purpose: DeviceAuthenticationPurpose) async -> DeviceAuthenticationOutcome {
        asked.append(purpose)
        await duringPrompt?()
        return outcome
    }
}

/// When Mercury locks, what it covers, and what waits for the unlock.
@MainActor
@Suite("App Lock")
struct AppLockTests {
    @MainActor
    private final class Rig {
        let authenticator = FakeAuthenticator()
        let suite = "app-lock-\(UUID().uuidString)"
        let defaults: UserDefaults
        var time = ContinuousClock.now
        private(set) var lock: AppLock!

        init(enabled: Bool = true, delay: AppLock.Delay = .immediately) {
            defaults = UserDefaults(suiteName: suite)!
            defaults.set(enabled, forKey: AppLock.enabledKey)
            defaults.set(delay.rawValue, forKey: AppLock.delayKey)
            relaunch()
        }

        func relaunch() {
            lock = AppLock(authenticator: authenticator, defaults: defaults, now: { [unowned self] in time })
        }

        func cleanUp() { defaults.removePersistentDomain(forName: suite) }
        func pass(_ seconds: Int) { time = time.advanced(by: .seconds(seconds)) }
    }

    private func unlocked(delay: AppLock.Delay = .immediately) async -> Rig {
        let rig = Rig(delay: delay)
        await rig.lock.becameActive()
        #expect(!rig.lock.isLocked)
        return rig
    }

    // MARK: Turning it on and off

    @Test func offByDefaultAndNeverCoversOrAsks() async {
        let rig = Rig(enabled: false)
        defer { rig.cleanUp() }
        rig.lock.left()
        rig.pass(10_000)
        await rig.lock.becameActive()
        #expect(!rig.lock.isEnabled && !rig.lock.isLocked)
        #expect(!rig.lock.covers(.background))
        #expect(rig.authenticator.asked.isEmpty)
    }

    @Test func turningItOnAndOffAsksFirstAndIsRemembered() async {
        let rig = Rig(enabled: false)
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .cancelled
        await rig.lock.setEnabled(true)
        #expect(!rig.lock.isEnabled)
        rig.authenticator.outcome = .success
        await rig.lock.setEnabled(true)
        #expect(rig.lock.isEnabled && !rig.lock.isLocked)
        rig.lock.setDelay(.fiveMinutes)

        rig.relaunch()
        #expect(rig.lock.isEnabled && rig.lock.isLocked && rig.lock.delay == .fiveMinutes)
        await rig.lock.unlock()
        rig.authenticator.outcome = .cancelled
        await rig.lock.setEnabled(false)
        #expect(rig.lock.isEnabled)
        rig.authenticator.outcome = .success
        await rig.lock.setEnabled(false)
        #expect(!rig.lock.isEnabled)
        #expect(rig.authenticator.asked == [.turnOn, .turnOn, .unlock, .turnOff, .turnOff])
        rig.relaunch()
        #expect(!rig.lock.isLocked)
    }

    @Test func itCannotBeTurnedOnWithoutAPasscode() async {
        let rig = Rig(enabled: false)
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .noPasscode
        await rig.lock.setEnabled(true)
        #expect(!rig.lock.isEnabled)
        #expect(rig.lock.settingsProblem == .noPasscode)
    }

    @Test func itCannotBeTurnedOffWhileLocked() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        await rig.lock.setEnabled(false)
        #expect(rig.lock.isEnabled && rig.authenticator.asked.isEmpty)
    }

    // MARK: The passcode is removed later

    @Test func aRemovedPasscodeIsExplainedThenTurnsTheLockOff() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .noPasscode
        await rig.lock.becameActive()
        #expect(rig.lock.isLocked && rig.lock.isEnabled)
        #expect(rig.lock.unlockProblem == .noPasscode)
        await rig.lock.openWithoutPasscode()
        #expect(!rig.lock.isLocked && !rig.lock.isEnabled)
        #expect(!rig.defaults.bool(forKey: AppLock.enabledKey))
    }

    @Test func aPasscodeSetAgainIsAskedForInsteadOfTurningTheLockOff() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .noPasscode
        await rig.lock.becameActive()
        rig.authenticator.outcome = .cancelled
        await rig.lock.openWithoutPasscode()
        #expect(rig.lock.isLocked && rig.lock.isEnabled && rig.lock.unlockProblem == nil)
    }

    @Test func openingWithoutAPasscodeNeedsThatProblem() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .noPasscode
        await rig.lock.openWithoutPasscode()
        #expect(rig.lock.isLocked && rig.lock.isEnabled)
    }

    // MARK: Time away

    @Test func immediatelyLocksOnLeaving() async {
        let rig = await unlocked()
        defer { rig.cleanUp() }
        rig.lock.left()
        #expect(rig.lock.isLocked)
    }

    @Test(arguments: [AppLock.Delay.oneMinute, .fiveMinutes, .fifteenMinutes])
    func aDelayLocksOnlyOnceItHasPassed(_ delay: AppLock.Delay) async {
        let rig = await unlocked(delay: delay)
        defer { rig.cleanUp() }
        rig.lock.left()
        rig.pass(delay.rawValue - 1)
        #expect(!rig.lock.isLocked)
        await rig.lock.becameActive()
        #expect(!rig.lock.isLocked)
        // Time in the app doesn't count, and each absence starts again.
        rig.pass(delay.rawValue)
        rig.lock.left()
        rig.pass(delay.rawValue - 1)
        #expect(!rig.lock.isLocked)
        rig.pass(1)
        // Before anything has checked, too.
        #expect(rig.lock.isLocked)
        rig.lock.returned()
        #expect(rig.lock.isLocked)
        #expect(rig.authenticator.asked == [.unlock])
    }

    @Test func leavingTwiceKeepsTheFirstTime() async {
        let rig = await unlocked(delay: .oneMinute)
        defer { rig.cleanUp() }
        rig.lock.left()
        rig.pass(40)
        rig.lock.left()
        rig.pass(20)
        #expect(rig.lock.isLocked)
    }

    @Test func windowsLeftOnScreenAreToldWhenToCheck() async {
        let rig = await unlocked(delay: .oneMinute)
        defer { rig.cleanUp() }
        var limits: [Duration] = []
        var changes = 0
        rig.lock.onAway = { limits.append($0) }
        rig.lock.onChange = { changes += 1 }
        rig.lock.left()
        #expect(limits == [.seconds(60)])
        rig.lock.checkTime()
        #expect(changes == 0)
        rig.pass(60)
        rig.lock.checkTime()
        #expect(changes == 1 && rig.lock.isLocked)
    }

    @Test func settingsUnreadableAtLaunchLockOnceTheyCanBeRead() async {
        let rig = Rig(enabled: false)
        defer { rig.cleanUp() }
        rig.defaults.set(true, forKey: AppLock.enabledKey)
        #expect(!rig.lock.isLocked)
        rig.lock.returned()
        #expect(rig.lock.isLocked)
    }

    // MARK: The prompt

    @Test func aColdLaunchAsksOnceAndACancelIsNotRepeated() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        #expect(rig.lock.isLocked)
        rig.authenticator.outcome = .cancelled
        await rig.lock.becameActive()
        // The prompt going away makes the app active again.
        await rig.lock.becameActive()
        await rig.lock.becameActive()
        #expect(rig.authenticator.asked == [.unlock])
        #expect(rig.lock.isLocked && rig.lock.unlockProblem == nil)
        // The Unlock button still works, and coming back asks again.
        await rig.lock.unlock()
        #expect(rig.authenticator.asked.count == 2)
        rig.lock.left()
        await rig.lock.becameActive()
        #expect(rig.authenticator.asked.count == 3)
    }

    @Test func aFailureSaysSo() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .failed
        await rig.lock.becameActive()
        #expect(rig.lock.isLocked && rig.lock.unlockProblem == .failed)
    }

    @Test func onlyOnePromptAtATime() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        rig.authenticator.duringPrompt = { [unowned rig] in
            await rig.lock.unlock()
            await rig.lock.becameActive()
            await rig.lock.setEnabled(false)
        }
        await rig.lock.becameActive()
        #expect(rig.authenticator.asked == [.unlock])
        #expect(!rig.lock.isLocked)
    }

    @Test func aPromptThatTakesTheAppOutOfFrontDoesNotLockItAgain() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        rig.authenticator.duringPrompt = { [unowned rig] in rig.lock.left() }
        await rig.lock.becameActive()
        #expect(!rig.lock.isLocked)
        rig.pass(2)
        await rig.lock.becameActive()
        rig.pass(100)
        #expect(!rig.lock.isLocked)
        #expect(rig.authenticator.asked == [.unlock])
    }

    @Test func leavingForGoodDuringThePromptStillLocks() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        rig.authenticator.duringPrompt = { [unowned rig] in rig.lock.left() }
        await rig.lock.becameActive()
        rig.pass(5)
        #expect(rig.lock.isLocked)
        rig.authenticator.duringPrompt = nil
        await rig.lock.becameActive()
        #expect(rig.authenticator.asked == [.unlock, .unlock])
    }

    @Test(arguments: [false, true])
    func leavingInsteadOfTurningItOffLocksAtOnce(backBeforeItEnds: Bool) async {
        let rig = await unlocked()
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .cancelled
        rig.authenticator.duringPrompt = { [unowned rig] in
            rig.lock.left(inBackground: true)
            if backBeforeItEnds { rig.lock.returned() }
        }
        await rig.lock.setEnabled(false)
        #expect(rig.lock.isLocked)
        // A prompt that put the app in the background itself still counts.
        await rig.lock.unlock()
        rig.authenticator.outcome = .success
        await rig.lock.unlock()
        await rig.lock.setEnabled(false)
        #expect(!rig.lock.isLocked && !rig.lock.isEnabled)
    }

    @Test func timeAwayCountsFromLeavingThePromptNotFromItsEnd() async {
        let rig = await unlocked(delay: .oneMinute)
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .cancelled
        rig.authenticator.duringPrompt = { [unowned rig] in
            rig.lock.left(inBackground: true)
            rig.pass(59)
        }
        await rig.lock.setEnabled(false)
        #expect(!rig.lock.isLocked)
        rig.pass(1)
        #expect(rig.lock.isLocked)
    }

    @Test func leavingWhileTurningItOnStillLocks() async {
        let rig = Rig(enabled: false)
        defer { rig.cleanUp() }
        rig.authenticator.duringPrompt = { [unowned rig] in rig.lock.left() }
        await rig.lock.setEnabled(true)
        #expect(!rig.lock.isLocked)
        rig.pass(5)
        #expect(rig.lock.isLocked)
    }

    // MARK: Covering windows

    @Test func anUnlockedAppIsCoveredOnlyWhenNotInFront() async {
        let rig = await unlocked(delay: .fiveMinutes)
        defer { rig.cleanUp() }
        #expect(!rig.lock.covers(.active))
        #expect(rig.lock.covers(.inactive) && rig.lock.covers(.background))
        rig.lock.left()
        #expect(!rig.lock.covers(.active) && rig.lock.covers(.background))
        rig.pass(300)
        #expect(rig.lock.covers(.active))
    }

    @Test func ourOwnPromptDoesNotCoverAnOpenApp() async {
        let rig = await unlocked(delay: .fiveMinutes)
        defer { rig.cleanUp() }
        rig.authenticator.outcome = .cancelled
        rig.authenticator.duringPrompt = { [unowned rig] in
            rig.lock.becameInactive()
            #expect(!rig.lock.covers(.inactive))
            #expect(rig.lock.covers(.background))
        }
        await rig.lock.setEnabled(false)
        // The app switcher cancels the prompt and leaves the app inactive.
        #expect(rig.lock.covers(.inactive))
        await rig.lock.becameActive()
        // The app switcher, this time.
        rig.lock.becameInactive()
        #expect(rig.lock.covers(.inactive))
    }

    @Test func coversAreUpdatedBeforeLeavingReturns() async {
        let rig = await unlocked()
        defer { rig.cleanUp() }
        var covered: [Bool] = []
        rig.lock.onChange = { [unowned rig] in covered.append(rig.lock.covers(.active)) }
        rig.lock.left()
        #expect(covered == [true])
        await rig.lock.unlock()
        #expect(covered == [true, false])
    }

    // MARK: What waits

    @Test func theLatestDestinationWaitsForTheUnlock() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        var opened: [String] = []
        rig.lock.whenUnlocked { opened.append("first") }
        rig.lock.whenUnlocked { opened.append("second") }
        rig.authenticator.outcome = .cancelled
        await rig.lock.unlock()
        #expect(opened.isEmpty)
        rig.authenticator.outcome = .success
        await rig.lock.unlock()
        #expect(opened == ["second"])
        rig.lock.whenUnlocked { opened.append("now") }
        #expect(opened == ["second", "now"])
        rig.lock.left()
        await rig.lock.unlock()
        #expect(opened.count == 2)
    }

    @Test(arguments: [false, true])
    func leavingAgainDropsWhatWaited(duringPrompt: Bool) async {
        let rig = Rig()
        defer { rig.cleanUp() }
        var opened = false
        rig.lock.whenUnlocked { opened = true }
        rig.authenticator.outcome = .cancelled
        if duringPrompt { rig.authenticator.duringPrompt = { [unowned rig] in rig.lock.left() } }
        await rig.lock.becameActive()
        if !duringPrompt { rig.lock.left() }
        rig.pass(3600)
        rig.authenticator.duringPrompt = nil
        rig.authenticator.outcome = .success
        await rig.lock.becameActive()
        #expect(!rig.lock.isLocked && !opened)
    }

    @Test func aModelWithoutALockIsNeverLocked() {
        let model = AppModel(tokenStore: KeychainTokenStore(service: "com.mercury.tokens.tests"))
        var ran = false
        model.whenUnlocked { ran = true }
        #expect(ran && !model.isLocked)
    }
}

/// An `AppLock` that is on, for tests of what the app does behind it.
@MainActor
func makeAppLock() -> AppLock {
    let suite = "app-lock-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.set(true, forKey: AppLock.enabledKey)
    defer { defaults.removePersistentDomain(forName: suite) }
    return AppLock(authenticator: FakeAuthenticator(), defaults: defaults)
}

import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac from idling while the user's input goes to the PC. Captured input is consumed,
/// so without this macOS counts the whole session as idle and starts its screen saver, then
/// sleeps the display. For input that actually went out, at most once per `interval`, it:
///
/// - holds a PreventUserIdleDisplaySleep assertion (what video playback and `caffeinate -d`
///   hold), which keeps both the screen saver and display sleep off. Each renewal times out
///   after the user's own screen saver delay, so a Mac left alone on the PC still starts its
///   screen saver that long after the last input, as it would locally;
/// - declares user activity with a fresh assertion each time, so display sleep also counts
///   from the last input. (Re-declaring with an existing assertion only updates it: on hardware
///   one declaration at the start of an 18-minute session was all macOS registered.)
///
/// Both are released when capture ends. Not thread-safe; DirectInputController calls it from
/// its own queue.
final class UserActivity {
    static let interval: TimeInterval = 30
    /// When the Mac has no screen saver delay set (never): hold off display sleep this long.
    static let fallbackHold: TimeInterval = 600

    struct System {
        /// Declares user activity, creating a new assertion; returns its id (0 on failure).
        var declare: () -> IOPMAssertionID
        /// Creates or re-arms the display assertion with `timeout`; returns the id in force.
        var hold: (_ current: IOPMAssertionID, _ timeout: TimeInterval) -> IOPMAssertionID
        var release: (IOPMAssertionID) -> Void
        /// The user's screen saver delay in seconds, 0 for never.
        var screenSaverDelay: () -> TimeInterval
    }

    private let now: () -> TimeInterval
    private let system: System
    private var lastDeclared: TimeInterval?
    private var activity: IOPMAssertionID = 0
    private var display: IOPMAssertionID = 0

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, system: System = .macOS) {
        self.now = now
        self.system = system
    }

    /// Input just went to the PC.
    func note() {
        let time = now()
        if let lastDeclared, time - lastDeclared < Self.interval { return }
        lastDeclared = time
        if activity != 0 { system.release(activity) }
        activity = system.declare()
        let delay = system.screenSaverDelay()
        display = system.hold(display, delay > 0 ? delay : Self.fallbackHold)
    }

    /// Capture ended: the Mac's own input counts again.
    func end() {
        for id in [activity, display] where id != 0 {
            system.release(id)
        }
        activity = 0
        display = 0
        lastDeclared = nil
    }
}

extension UserActivity.System {
    static var macOS: UserActivity.System {
        UserActivity.System(
            declare: {
                var id: IOPMAssertionID = 0
                let result = IOPMAssertionDeclareUserActivity("DeusKVM: controlling the PC" as CFString, kIOPMUserActiveLocal, &id)
                return result == kIOReturnSuccess ? id : 0
            },
            hold: { current, timeout in
                // Setting the timeout restarts it; an assertion that already timed out is gone, so the
                // update fails and a new one is created.
                if current != 0,
                   IOPMAssertionSetProperty(current, kIOPMAssertionTimeoutKey as CFString, timeout as CFNumber) == kIOReturnSuccess
                {
                    return current
                }
                let properties: [String: Any] = [
                    kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleDisplaySleep,
                    kIOPMAssertionNameKey: "DeusKVM: controlling the PC",
                    kIOPMAssertionLevelKey: kIOPMAssertionLevelOn,
                    kIOPMAssertionTimeoutKey: timeout,
                    kIOPMAssertionTimeoutActionKey: kIOPMAssertionTimeoutActionRelease
                ]
                var id: IOPMAssertionID = 0
                return IOPMAssertionCreateWithProperties(properties as CFDictionary, &id) == kIOReturnSuccess ? id : 0
            },
            release: { IOPMAssertionRelease($0) },
            screenSaverDelay: {
                let value = CFPreferencesCopyValue(
                    "idleTime" as CFString, "com.apple.screensaver" as CFString,
                    kCFPreferencesCurrentUser, kCFPreferencesCurrentHost
                )
                return (value as? NSNumber)?.doubleValue ?? UserActivity.fallbackHold
            }
        )
    }
}

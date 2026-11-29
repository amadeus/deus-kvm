import Foundation
import IOKit.pwr_mgt

/// Tells macOS the user is active while their input goes to the PC. Captured input is consumed,
/// so without this the Mac counts the whole session as idle and starts its screen saver, dims or
/// sleeps its display, and may lock, while the user is busy on the PC. Declared only for input
/// that actually went out, at most once per `interval`: leaving the PC alone lets the Mac idle
/// (and lock) as usual. Not thread-safe; DirectInputController calls it from its own queue.
final class UserActivity {
    /// Well inside the shortest screen saver and display sleep settings (1 minute).
    static let interval: TimeInterval = 30

    private let now: () -> TimeInterval
    private let declare: (inout IOPMAssertionID) -> Void
    private let release: (IOPMAssertionID) -> Void
    private var lastDeclared: TimeInterval?
    /// Reused on each declaration, released when capture ends.
    private var assertion: IOPMAssertionID = 0

    init(
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        declare: @escaping (inout IOPMAssertionID) -> Void = UserActivity.declareToSystem,
        release: @escaping (IOPMAssertionID) -> Void = { IOPMAssertionRelease($0) }
    ) {
        self.now = now
        self.declare = declare
        self.release = release
    }

    /// Input just went to the PC.
    func note() {
        let time = now()
        if let lastDeclared, time - lastDeclared < Self.interval { return }
        lastDeclared = time
        declare(&assertion)
    }

    /// Capture ended: the Mac's own input counts again.
    func end() {
        if assertion != 0 { release(assertion) }
        assertion = 0
        lastDeclared = nil
    }

    static func declareToSystem(_ assertion: inout IOPMAssertionID) {
        if IOPMAssertionDeclareUserActivity("DeusKVM: controlling the PC" as CFString, kIOPMUserActiveLocal, &assertion) !=
            kIOReturnSuccess
        {
            assertion = 0
        }
    }
}

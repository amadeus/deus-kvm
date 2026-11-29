import IOKit.pwr_mgt
import XCTest

extension UserActivity {
    /// For tests: tells macOS nothing.
    static func inert() -> UserActivity {
        UserActivity(system: .init(declare: { 0 }, hold: { _, _ in 0 }, release: { _ in }, screenSaverDelay: { 0 }))
    }
}

/// A fake clock and a record of what would have reached macOS.
final class ActivityRecorder {
    var time: TimeInterval = 1000
    var delay: TimeInterval = 600
    var declared: [IOPMAssertionID] = []
    var holds: [(current: IOPMAssertionID, timeout: TimeInterval)] = []
    var released: [IOPMAssertionID] = []
    private var nextID: IOPMAssertionID = 100

    lazy var activity = UserActivity(now: { self.time }, system: .init(
        declare: { self.nextID += 1; self.declared.append(self.nextID); return self.nextID },
        hold: { current, timeout in self.holds.append((current, timeout)); return current == 0 ? 50 : current },
        release: { self.released.append($0) },
        screenSaverDelay: { self.delay }
    ))
}

final class UserActivityTests: XCTestCase {
    func testDeclaresAtOnceThenAtMostOncePerInterval() {
        let recorder = ActivityRecorder()
        recorder.activity.note()
        XCTAssertEqual(recorder.declared.count, 1, "the first input counts immediately")
        recorder.time += 10
        recorder.activity.note()
        recorder.time += 19
        recorder.activity.note()
        XCTAssertEqual(recorder.declared.count, 1, "input within the interval is free")
        recorder.time += 1
        recorder.activity.note()
        XCTAssertEqual(recorder.declared.count, 2, "and counts again once the interval has passed")
    }

    func testEachDeclarationIsAFreshAssertion() {
        // Re-declaring with an existing assertion only updated it, and macOS ignored it.
        let recorder = ActivityRecorder()
        recorder.activity.note()
        recorder.time += UserActivity.interval
        recorder.activity.note()
        XCTAssertEqual(recorder.declared, [101, 102])
        XCTAssertEqual(recorder.released, [101], "the previous declaration is released first")
    }

    func testTheDisplayHoldLastsTheScreenSaverDelayAndIsRenewed() {
        let recorder = ActivityRecorder()
        recorder.activity.note()
        recorder.time += UserActivity.interval
        recorder.activity.note()
        XCTAssertEqual(recorder.holds.map(\.current), [0, 50], "created once, then re-armed")
        XCTAssertEqual(recorder.holds.map(\.timeout), [600, 600])
        recorder.delay = 0 // screen saver set to never
        recorder.time += UserActivity.interval
        recorder.activity.note()
        XCTAssertEqual(recorder.holds.last?.timeout, UserActivity.fallbackHold)
    }

    func testNoInputTellsMacOSNothing() {
        let recorder = ActivityRecorder()
        recorder.time += 600
        XCTAssertTrue(recorder.declared.isEmpty && recorder.holds.isEmpty)
    }

    func testEndingReleasesBothAndTheNextSessionCountsAtOnce() {
        let recorder = ActivityRecorder()
        recorder.activity.note()
        recorder.activity.end()
        XCTAssertEqual(Set(recorder.released), [101, 50])
        recorder.activity.end()
        XCTAssertEqual(recorder.released.count, 2, "nothing left to release")
        recorder.time += 1
        recorder.activity.note()
        XCTAssertEqual(recorder.declared.count, 2)
        XCTAssertEqual(recorder.holds.last?.current, 0, "a new display hold for the new session")
    }

    func testOnlyInputThatGoesToThePCCounts() {
        let recorder = ActivityRecorder()
        let input = InputRecorder()
        let controller = DirectInputController(activity: recorder.activity)
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        XCTAssertTrue(recorder.declared.isEmpty, "not capturing: nothing goes out")
        controller.start(input.sink)
        input.pointerReady = false
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        XCTAssertTrue(recorder.declared.isEmpty, "dropped while the stream cannot carry it")
        input.pointerReady = true
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        controller.handle(DirectInputEvent(kind: .keyDown(.a), modifiers: []))
        XCTAssertEqual(recorder.declared.count, 1)
        controller.stop()
        XCTAssertEqual(Set(recorder.released), [101, 50], "back on the Mac: its own idle timing applies again")
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        XCTAssertEqual(recorder.declared.count, 1)
    }
}

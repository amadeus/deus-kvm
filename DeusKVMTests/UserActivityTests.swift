import IOKit.pwr_mgt
import XCTest

extension UserActivity {
    /// For tests: declares nothing to macOS.
    static func inert() -> UserActivity {
        UserActivity(declare: { _ in }, release: { _ in })
    }
}

/// A fake clock and record of what would have reached macOS.
final class ActivityRecorder {
    var time: TimeInterval = 1000
    var declared = 0
    var released: [IOPMAssertionID] = []

    lazy var activity = UserActivity(
        now: { self.time },
        declare: { assertion in self.declared += 1; if assertion == 0 { assertion = 7 } },
        release: { self.released.append($0) }
    )
}

final class UserActivityTests: XCTestCase {
    func testDeclaresAtOnceThenAtMostOncePerInterval() {
        let recorder = ActivityRecorder()
        recorder.activity.note()
        XCTAssertEqual(recorder.declared, 1, "the first input declares activity immediately")
        recorder.time += 10
        recorder.activity.note()
        recorder.time += 19
        recorder.activity.note()
        XCTAssertEqual(recorder.declared, 1, "input within the interval is free")
        recorder.time += 1
        recorder.activity.note()
        XCTAssertEqual(recorder.declared, 2, "and declares again once the interval has passed")
    }

    func testNoInputDeclaresNothing() {
        let recorder = ActivityRecorder()
        recorder.time += 600
        XCTAssertEqual(recorder.declared, 0)
    }

    func testEndingReleasesTheAssertionAndTheNextSessionDeclaresAtOnce() {
        let recorder = ActivityRecorder()
        recorder.activity.note()
        recorder.activity.end()
        XCTAssertEqual(recorder.released, [7])
        recorder.activity.end()
        XCTAssertEqual(recorder.released, [7], "nothing left to release")
        recorder.time += 1
        recorder.activity.note()
        XCTAssertEqual(recorder.declared, 2)
    }

    func testOnlyInputThatGoesToThePCCounts() {
        let recorder = ActivityRecorder()
        let input = InputRecorder()
        let controller = DirectInputController(activity: recorder.activity)
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        XCTAssertEqual(recorder.declared, 0, "not capturing: nothing goes out")
        controller.start(input.sink)
        input.pointerReady = false
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        XCTAssertEqual(recorder.declared, 0, "dropped while the stream cannot carry it")
        input.pointerReady = true
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        controller.handle(DirectInputEvent(kind: .keyDown(.a), modifiers: []))
        XCTAssertEqual(recorder.declared, 1)
        recorder.time += UserActivity.interval
        controller.handle(DirectInputEvent(kind: .keyUp(.a), modifiers: []))
        XCTAssertEqual(recorder.declared, 2)
        controller.stop()
        XCTAssertEqual(recorder.released, [7], "back on the Mac: its own input counts again")
        controller.handle(DirectInputEvent(kind: .motion(4, 0), modifiers: []))
        XCTAssertEqual(recorder.declared, 2)
    }
}

import CoreGraphics
import XCTest

@MainActor
final class ScrollPreferenceTests: XCTestCase {
    func testContinuousTailAtQuarterSpeedAndLegacyFallback() throws {
        let suite = "DeusKVMTests.Scroll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0.25, forKey: AppSettings.scrollSpeedKey)
        defaults.set(true, forKey: AppSettings.invertVerticalScrollKey)
        let recorder = InputRecorder()
        var sink = recorder.sink
        sink.preciseScroll = true
        let controller = DirectInputController(defaults: defaults, activity: .inert())
        controller.start(sink)
        defer { controller.stop() }

        func swipe(_ points: Int32) throws {
            let event = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: points, wheel2: -points, wheel3: 0
            ))
            try controller.handle(XCTUnwrap(DirectInputEvent(type: .scrollWheel, event: event)))
        }

        for points: Int32 in [10, 5, 2, 1] {
            try swipe(points)
        }
        XCTAssertEqual(recorder.events, [
            .preciseScroll(wheel: -30, pan: 30), .preciseScroll(wheel: -15, pan: 15),
            .preciseScroll(wheel: -6, pan: 6), .preciseScroll(wheel: -3, pan: 3)
        ])

        controller.start(recorder.sink)
        recorder.events.removeAll()
        for _ in 0 ..< 4 {
            try swipe(10)
        }
        XCTAssertEqual(recorder.events, [.scroll(wheel: -1, pan: 1)])
    }

    func testAxesInvertIndependentlyAndChangesApplyDuringCapture() throws {
        let suite = "DeusKVMTests.Scroll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = InputRecorder()
        let controller = DirectInputController(defaults: defaults, activity: .inert())
        controller.start(recorder.sink)
        defer { controller.stop() }

        func scroll(expectedWheel: Int8, expectedPan: Int8) {
            recorder.events.removeAll()
            controller.handle(DirectInputEvent(kind: .scroll(wheel: 127, pan: -127), modifiers: []))
            XCTAssertEqual(recorder.events, [.scroll(wheel: expectedWheel, pan: expectedPan)])
        }

        scroll(expectedWheel: 127, expectedPan: -127)
        defaults.set(true, forKey: AppSettings.invertVerticalScrollKey)
        scroll(expectedWheel: -127, expectedPan: -127)
        defaults.set(true, forKey: AppSettings.invertHorizontalScrollKey)
        scroll(expectedWheel: -127, expectedPan: 127)
        defaults.set(false, forKey: AppSettings.invertVerticalScrollKey)
        scroll(expectedWheel: 127, expectedPan: 127)
        defaults.set(false, forKey: AppSettings.invertHorizontalScrollKey)
        scroll(expectedWheel: 127, expectedPan: -127)
    }
}

import CoreGraphics
import XCTest

@MainActor
final class ScrollPreferenceTests: XCTestCase {
    func testTouchpadRequiresNegotiation() throws {
        let old = Data(#"{"v":1,"role":"pc","name":"PC"}"#.utf8)
        var hello = try JSONDecoder().decode(CompanionHello.self, from: old)
        XCTAssertEqual(hello.scrollSupport, .steps)
        hello.preciseScroll = 1
        XCTAssertEqual(hello.scrollSupport, .precise)
        hello.touchpadScroll = 1
        XCTAssertEqual(hello.scrollSupport, .touchpad)
        hello.displayScroll = 2
        XCTAssertEqual(hello.scrollSupport, .touchpad)
        hello.displayScroll = 1
        XCTAssertEqual(hello.scrollSupport, .adaptive)
        hello.touchpadScroll = 2
        XCTAssertEqual(hello.scrollSupport, .precise)
        hello.preciseScroll = nil
        XCTAssertEqual(hello.scrollSupport, .steps)
    }

    func testGestureRoutingAndLiveWheelFallback() throws {
        let suite = "DeusKVMTests.Scroll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0.5, forKey: AppSettings.scrollSpeedKey)
        defaults.set(true, forKey: AppSettings.invertHorizontalScrollKey)
        let recorder = InputRecorder()
        var sink = recorder.sink
        sink.scrollSupport = .touchpad
        let controller = DirectInputController(defaults: defaults, activity: .inert())
        controller.start(sink)
        defer { controller.stop() }

        func sample(phase: Int64 = 2, momentum: Int64 = 0, modifiers: KeyboardModifiers = []) throws {
            let event = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -10, wheel2: 5, wheel3: 0
            ))
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            let input = try XCTUnwrap(DirectInputEvent(type: .scrollWheel, event: event))
            controller.handle(DirectInputEvent(kind: input.kind, modifiers: modifiers))
        }

        try sample()
        try sample(phase: 0, momentum: 2)
        try sample(phase: 0)
        try sample(modifiers: .leftCtrl)
        defaults.set(false, forKey: AppSettings.touchpadScrollKey)
        try sample()
        defaults.set(true, forKey: AppSettings.touchpadScrollKey)
        defaults.set(false, forKey: AppSettings.matchScrollKey)
        try sample()
        controller.handle(DirectInputEvent(kind: .scroll(wheel: -2, pan: 2), modifiers: []))
        let gesture = NetworkInputEvent.preciseScroll(wheel: -6, pan: 3, delivery: .touchpad)
        let wheel = NetworkInputEvent.preciseScroll(wheel: -6, pan: 3)
        XCTAssertEqual(recorder.events, [
            gesture, gesture, wheel, wheel, wheel, .preciseScroll(wheel: -60, pan: 30), .scroll(wheel: -1, pan: -1)
        ])
        var stream = InputStreamState()
        XCTAssertEqual(stream.immediate(gesture, now: 1).map(\.first), [ScrollDelivery.touchpad.rawValue])

        sink.scrollSupport = .adaptive
        controller.start(sink)
        recorder.events.removeAll()
        defaults.set(true, forKey: AppSettings.matchScrollKey)
        try sample()
        defaults.set(false, forKey: AppSettings.touchpadScrollKey)
        try sample()
        try sample(phase: 0, momentum: 2)
        try sample(phase: 0)
        try sample(modifiers: .leftCtrl)
        defaults.set(false, forKey: AppSettings.matchScrollKey)
        try sample()
        let adaptiveWheel = NetworkInputEvent.preciseScroll(wheel: -6, pan: 3, delivery: .pointWheel)
        XCTAssertEqual(recorder.events, [
            gesture, adaptiveWheel, adaptiveWheel, wheel, wheel, .preciseScroll(wheel: -60, pan: 30)
        ])
        XCTAssertEqual(stream.immediate(adaptiveWheel, now: 2).map(\.first), [ScrollDelivery.pointWheel.rawValue])
    }

    func testContinuousTailAtQuarterSpeedAndLegacyFallback() throws {
        let suite = "DeusKVMTests.Scroll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0.25, forKey: AppSettings.scrollSpeedKey)
        defaults.set(true, forKey: AppSettings.invertVerticalScrollKey)
        let recorder = InputRecorder()
        var sink = recorder.sink
        sink.scrollSupport = .precise
        let controller = DirectInputController(defaults: defaults, activity: .inert())
        controller.start(sink)
        defer { controller.stop() }

        func swipe(_ points: Int32) throws {
            let event = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: points, wheel2: -points, wheel3: 0
            ))
            try controller.handle(XCTUnwrap(DirectInputEvent(type: .scrollWheel, event: event)))
        }

        try swipe(100)
        XCTAssertEqual(recorder.events, [.preciseScroll(wheel: -30, pan: 30)])
        recorder.events.removeAll()
        defaults.set(false, forKey: AppSettings.matchScrollKey)
        for points: Int32 in [10, 5, 2, 1] {
            try swipe(points)
        }
        XCTAssertEqual(recorder.events, [
            .preciseScroll(wheel: -30, pan: 30), .preciseScroll(wheel: -15, pan: 15),
            .preciseScroll(wheel: -6, pan: 6), .preciseScroll(wheel: -3, pan: 3)
        ])

        defaults.set(true, forKey: AppSettings.matchScrollKey)
        controller.start(recorder.sink)
        recorder.events.removeAll()
        for _ in 0 ..< 4 {
            try swipe(10)
        }
        XCTAssertEqual(recorder.events, [.scroll(wheel: -1, pan: 1)])
    }

    func testNativePointsPreserveMomentumAndLeaveDiscreteWheelsAlone() throws {
        let suite = "DeusKVMTests.Scroll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = InputRecorder()
        var sink = recorder.sink
        sink.scrollSupport = .precise
        let controller = DirectInputController(defaults: defaults, activity: .inert())
        controller.start(sink)
        defer { controller.stop() }

        for points: Int32 in [50, 25, 15, 9, 1] {
            let event = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: points, wheel2: points, wheel3: 0
            ))
            if points < 50 { event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2) }
            try controller.handle(XCTUnwrap(DirectInputEvent(type: .scrollWheel, event: event)))
        }
        XCTAssertEqual(recorder.events, [60, 30, 18, 11, 1].map { .preciseScroll(wheel: $0, pan: -$0) })
        recorder.events.removeAll()
        let tail = DirectInputEvent.ContinuousScroll(points: (5, 0), lines: nil)
        controller.handle(DirectInputEvent(kind: .scroll(wheel: 0, pan: 0, precise: tail), modifiers: []))
        controller.handle(DirectInputEvent(kind: .scroll(wheel: 1, pan: -1), modifiers: []))
        XCTAssertEqual(recorder.events, [.preciseScroll(wheel: 6, pan: 0), .scroll(wheel: 1, pan: -1)])
    }

    func testTapThreadReadsMomentumWithZeroLineFields() async {
        let captured = await Task.detached { () -> DirectInputEvent? in
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 1, wheel2: -2, wheel3: 0
            ) else { return nil }
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: 0)
            event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
            event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
            // Setting the whole-line fields on a synthetic event also clears its points.
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: 1)
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: -2)
            return DirectInputEvent(type: .scrollWheel, event: event)
        }.value
        guard case let .scroll(_, _, precise?) = captured?.kind else {
            return XCTFail("Lost the momentum tail")
        }
        XCTAssertNil(precise.lines)
        XCTAssertEqual(precise.points.wheel, 1)
        XCTAssertEqual(precise.points.pan, 2)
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

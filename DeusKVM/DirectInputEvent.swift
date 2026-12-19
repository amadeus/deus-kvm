import AppKit
import Foundation

struct DirectInputEvent: Sendable {
    typealias ScrollDelta = (wheel: Double, pan: Double)

    struct ContinuousScroll: Sendable {
        let points: ScrollDelta
        let lines: ScrollDelta?
        var isGesture = false
    }

    enum Kind: Sendable {
        case keyDown(Keycode)
        case keyUp(Keycode)
        case flagsChanged(capsLock: Bool)
        case consumer(ConsumerKey, down: Bool)
        /// Pointer deltas as macOS reported them (the stream carries them unclamped).
        case motion(Int32, Int32)
        case button(MouseButtons, Bool)
        case scroll(wheel: Int8, pan: Int8, precise: ContinuousScroll? = nil)
    }

    let kind: Kind
    let modifiers: KeyboardModifiers

    init(kind: Kind, modifiers: KeyboardModifiers) {
        self.kind = kind
        self.modifiers = modifiers
    }

    /// Motion and scroll hold no state on the host, so losing one cannot leave anything pressed.
    var isRelative: Bool {
        switch kind {
        case .motion, .scroll: true
        default: false
        }
    }

    /// Pointer motion and buttons, the bulk of captured input.
    var isPointer: Bool {
        switch kind {
        case .motion, .button: true
        default: false
        }
    }

    init?(type: CGEventType, event: CGEvent) {
        let flags = event.flags
        modifiers = KeyboardModifiers(eventFlags: flags)

        switch type {
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return nil
            }
            guard let key = Keycode(
                macVirtualKey: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
                keyboardType: UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeyboardType))
            )
            else { return nil }
            kind = .keyDown(key)
        case .keyUp:
            guard let key = Keycode(
                macVirtualKey: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
                keyboardType: UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeyboardType))
            )
            else { return nil }
            kind = .keyUp(key)
        case .flagsChanged:
            kind = .flagsChanged(capsLock: flags.contains(.maskAlphaShift))
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = Int32(clamping: event.getIntegerValueField(.mouseEventDeltaX))
            let dy = Int32(clamping: event.getIntegerValueField(.mouseEventDeltaY))
            guard dx != 0 || dy != 0 else { return nil }
            kind = .motion(dx, dy)
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            guard let button = Self.mouseButton(for: type, event: event) else { return nil }
            kind = .button(button.0, button.1)
        case .scrollWheel:
            guard let scroll = Self.scrollKind(event) else { return nil }
            kind = scroll
        default:
            guard let media = MediaKeyEvent(type: type, event: event) else { return nil }
            kind = .consumer(media.key, down: media.isDown)
        }
    }

    private static func scrollKind(_ event: CGEvent) -> Kind? {
        let wheel = clampInt8(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        // Quartz's horizontal direction is opposite HID AC Pan / Windows.
        // Clamp before negating so extreme source values cannot overflow.
        let pan = -clampInt8(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        var precise: ContinuousScroll?
        if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
            // AppKit can report point movement even when both Quartz line fields are zero.
            // Copy only the deltas on the tap thread. Momentum arrives as its own events.
            let points: ScrollDelta = autoreleasepool {
                if let native = NSEvent(cgEvent: event), native.hasPreciseScrollingDeltas {
                    return (native.scrollingDeltaY, -native.scrollingDeltaX)
                }
                return (
                    Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)),
                    -Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
                )
            }
            let y = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
            let x = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
            let lines: ScrollDelta? = y != 0 || x != 0 ? (y, -x) : nil
            if points.wheel == 0, points.pan == 0, lines == nil, wheel == 0, pan == 0 { return nil }
            let gesture = event.getIntegerValueField(.scrollWheelEventScrollPhase) != 0
                || event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
            precise = ContinuousScroll(points: points, lines: lines, isGesture: gesture)
        }
        guard wheel != 0 || pan != 0 || precise != nil else { return nil }
        return .scroll(wheel: wheel, pan: pan, precise: precise)
    }

    private static func clampInt8(_ value: Int64) -> Int8 {
        Int8(max(-127, min(127, Int(value))))
    }

    private static func mouseButton(for type: CGEventType, event: CGEvent) -> (MouseButtons, Bool)? {
        switch type {
        case .leftMouseDown: (.left, true)
        case .leftMouseUp: (.left, false)
        case .rightMouseDown: (.right, true)
        case .rightMouseUp: (.right, false)
        case .otherMouseDown, .otherMouseUp:
            switch event.getIntegerValueField(.mouseEventButtonNumber) {
            case 2: (.middle, type == .otherMouseDown)
            case 3: (.back, type == .otherMouseDown)
            case 4: (.forward, type == .otherMouseDown)
            default: nil
            }
        default: nil
        }
    }
}

import AppKit
import CoreGraphics
import Foundation

/// Turns captured input into input-stream events; during capture it runs on the input queue.
/// During a temporary block, never rely on a future keystroke to end a remote hold.
final class DirectInputController {
    private(set) var isCapturing = false

    private let defaults: UserDefaults
    private let activity: UserActivity
    private var sink: InputSink?
    private var pressedKeys: Set<Keycode> = []
    private var modifiers: KeyboardModifiers = []
    private var capsLock = false
    private var pressedConsumerKeys: [ConsumerKey] = []
    private var scroll = ScrollAccumulator()
    /// Buttons pressed over the stream, released there when capture stops.
    private var sentButtons: MouseButtons = []
    private var keyboardSent = KeyboardReport.zero
    private var consumerSent = ConsumerKey.none

    init(defaults: UserDefaults = .standard, activity: UserActivity = UserActivity()) {
        self.defaults = defaults
        self.activity = activity
    }

    /// Retains the stream for this session; tap and cursor lifetime belong to the coordinator.
    func start(_ sink: InputSink) {
        stop()
        self.sink = sink
        capsLock = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        scroll.reset()
        isCapturing = true
    }

    func stop() {
        if isCapturing { sink?.send(.reset) }
        pressedKeys.removeAll()
        pressedConsumerKeys.removeAll()
        modifiers = []
        sentButtons = []
        keyboardSent = .zero
        consumerSent = .none
        sink = nil
        isCapturing = false
        activity.end()
    }

    func handle(_ event: DirectInputEvent) {
        guard isCapturing else { return }

        modifiers = event.modifiers

        switch event.kind {
        case let .keyDown(key):
            pressedKeys.insert(key)
            sendKeyboard()
        case let .keyUp(key):
            pressedKeys.remove(key)
            sendKeyboard()
        case let .flagsChanged(currentCapsLock):
            if capsLock != currentCapsLock {
                capsLock = currentCapsLock
                // Caps Lock arrives as a latched flag, not an ordinary down/up pair.
                // Forward each latch transition as one physical press and release.
                pressedKeys.insert(.capsLock)
                sendKeyboard()
                pressedKeys.remove(.capsLock)
            }
            sendKeyboard()
        case let .consumer(key, down):
            let previous = pressedConsumerKeys.last
            pressedConsumerKeys.removeAll { $0 == key }
            if down { pressedConsumerKeys.append(key) }
            let current = pressedConsumerKeys.last
            if previous != current { sendConsumer(current ?? .none) }
        case let .motion(dx, dy):
            if sink?.pointerReady() == true { forward(.motion(dx, dy)) }
        case let .button(button, isDown):
            self.button(button, isDown)
        case let .scroll(wheel, pan, precise):
            sendScroll(wheel: wheel, pan: pan, precise: precise)
        }
    }

    private func sendScroll(wheel: Int8, pan: Int8, precise: DirectInputEvent.ContinuousScroll?) {
        guard let sink, sink.keysReady() else { return }
        // Read on each scroll so settings changes apply during capture too.
        let speed = defaults.object(forKey: AppSettings.scrollSpeedKey) as? Double ?? ScrollAccumulator.defaultSpeed
        let invertWheel = defaults.bool(forKey: AppSettings.invertVerticalScrollKey)
        let invertPan = defaults.bool(forKey: AppSettings.invertHorizontalScrollKey)
        let match = defaults.object(forKey: AppSettings.matchScrollKey) as? Bool ?? true
        if let precise, sink.scrollSupport != .steps, let delta = match ? precise.points : precise.lines {
            let scaled = match
                ? scroll.points(wheel: delta.wheel, pan: delta.pan, by: speed)
                : scroll.precise(wheel: delta.wheel, pan: delta.pan, by: speed)
            guard scaled.wheel != 0 || scaled.pan != 0 else { return }
            let vertical = invertWheel ? -scaled.wheel : scaled.wheel
            let horizontal = invertPan ? -scaled.pan : scaled.pan
            let delivery = match && precise.isGesture ? gestureDelivery(sink.scrollSupport) : .wheel
            forward(.preciseScroll(wheel: vertical, pan: horizontal, delivery: delivery))
            return
        }
        let scaled = scroll.scale(wheel: wheel, pan: pan, by: speed)
        // Source deltas are clamped to -127...127, so negation is safe.
        let vertical = invertWheel ? -scaled.wheel : scaled.wheel
        let horizontal = invertPan ? -scaled.pan : scaled.pan
        guard vertical != 0 || horizontal != 0 else { return }
        forward(.scroll(wheel: vertical, pan: horizontal))
    }

    private func gestureDelivery(_ support: ScrollSupport) -> ScrollDelivery {
        // Wheel shortcuts and drags keep their original units even on an adaptive peer.
        guard modifiers.isEmpty, sentButtons.isEmpty, support == .touchpad || support == .adaptive else { return .wheel }
        if defaults.object(forKey: AppSettings.touchpadScrollKey) as? Bool ?? true { return .touchpad }
        return support == .adaptive ? .pointWheel : .wheel
    }

    /// A release follows its press even if the stream has since stalled (the stream drops it
    /// while down, and the PC releases everything when the stream ends).
    private func button(_ button: MouseButtons, _ isDown: Bool) {
        if isDown, sink?.pointerReady() == true {
            sentButtons.insert(button)
            forward(.button(button, true))
        } else if !isDown, sentButtons.contains(button) {
            sentButtons.remove(button)
            if sink?.pointerReady() == true { forward(.button(button, false)) } else { clearBlockedInput() }
        }
    }

    /// Input for the PC; it also keeps the Mac from counting the session as idle.
    private func forward(_ event: NetworkInputEvent) {
        sink?.send(event)
        activity.note()
    }

    private func sendKeyboard() {
        // QMK KC_MENU is Keyboard Menu (0x76), not KC_APP (0x65). Windows
        // supports the latter as its context-menu key. Keep physical identities
        // in pressedKeys so releasing either source cannot release the other.
        let keys = Set(pressedKeys.map { $0 == .menu ? .application : $0 })
        guard sink?.keysReady() == true else {
            if !keyboardSent.modifiers.isSubset(of: modifiers) || !keys.isSuperset(of: keyboardSent.keys) {
                clearBlockedInput()
            }
            return
        }
        keyboardSent = KeyboardReport(modifiers: modifiers, keys: keys.sorted { $0.rawValue < $1.rawValue })
        forward(.keyboard(keyboardSent))
    }

    private func sendConsumer(_ key: ConsumerKey) {
        guard sink?.keysReady() == true else {
            if consumerSent != .none, consumerSent != key { clearBlockedInput() }
            return
        }
        consumerSent = key
        forward(.consumer(key))
    }

    /// A reset is capture-scoped, cannot take ownership and can be processed even while
    /// native injection is unavailable. Never replay a blocked press onto another desktop.
    private func clearBlockedInput() {
        forward(.reset)
        keyboardSent = .zero
        consumerSent = .none
        sentButtons = []
    }
}

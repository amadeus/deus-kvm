import Foundation

/// All three carry signed wheel units. Only the last two describe Mac point distances.
enum ScrollDelivery: UInt8, Sendable {
    case wheel = 8
    case touchpad = 9
    case pointWheel = 10
}

/// Input sent on the local-network stream: pointer motion and buttons, the whole keyboard
/// state, the held media key and scroll steps.
enum NetworkInputEvent: Sendable, Equatable {
    case motion(Int32, Int32)
    case button(MouseButtons, Bool)
    case keyboard(KeyboardReport)
    case consumer(ConsumerKey)
    /// Already scaled and inverted; HID orientation (wheel up and pan right are positive).
    case scroll(wheel: Int8, pan: Int8)
    /// Signed Windows wheel units (120 per notch), negotiated via HELLO.
    case preciseScroll(wheel: Int16, pan: Int16, delivery: ScrollDelivery = .wheel)
    /// Synthetic capture cleanup; never acquires Windows control.
    case reset
}

/// What the PC needs to connect to the Mac's input listener: the same shape as the file
/// network offer, sent over the companion control link as `inputOffer`.
struct InputNetworkOffer: Codable, Sendable, Equatable {
    let hosts: [String]
    let port: UInt16
    let key: String
}

/// What the stream can do right now.
enum NetworkCarrier: Sendable, Equatable {
    /// No connection: input cannot reach the PC (capture waits for the stream).
    case down
    /// Connected and the PC injects: pointer events go over the network.
    case up
    /// Connected but the PC cannot inject (a UAC prompt or the lock screen holds the secure
    /// desktop without the SYSTEM relay): input is dropped until it can again.
    case unavailable
}

/// The PC's acknowledgement: everything up to `sequence` arrived at `received` on its clock,
/// whether it could inject at that moment, and possibly an edge-return request.
struct InputAck: Sendable, Equatable {
    let sequence: UInt32
    let received: UInt32
    let blocked: Bool
    var leave: InputLeave?
    /// Sent after its record's read (the PC paces routine acknowledgements): not a round trip.
    var deferred = false
    var capture: UInt64 = 0
    var ownership: UInt64 = 0
    var owns = false
}

/// An edge-return request carried on an acknowledgement: the same fields as the control
/// link's leave message, so both paths reach the same checks.
struct InputLeave: Sendable, Equatable {
    let switchID: UInt8
    let edge: UInt8
    let fraction: UInt16
    var capture: UInt64 = 0
    var ownership: UInt64 = 0
}

/// The wire records of the input stream. Little-endian; each Mac to
/// PC record is sealed with AES-GCM and prefixed by its sealed length in one byte; the PC answers
/// with sealed 12-byte acknowledgements (cumulative): routine ones at most every
/// `InputStreamState.ackInterval`, news at once. Their flags: bit 0 the PC cannot inject; bit 1 an
/// edge-return request, with the edge in bits 2-3, the switch id in 8-15 and the fraction along
/// the edge in 16-31; bit 4 deferred (sent later than its record's read).
enum InputRecord {
    static let motion: UInt8 = 1
    static let button: UInt8 = 2
    static let ping: UInt8 = 3
    static let keyboard: UInt8 = 4
    static let consumer: UInt8 = 5
    static let scroll: UInt8 = 6
    /// Keys a keyboard record can carry; the network has no six-key rollover limit.
    static let maxKeys = 32
    static let reset: UInt8 = 7
    static let ackLength = 28
    static let ackBlockedFlag: UInt32 = 1
    static let ackLeaveFlag: UInt32 = 2
    static let ackDeferredFlag: UInt32 = 16
    /// A sealed acknowledgement: the record plus the 16-byte tag.
    static let sealedAckLength = ackLength + 16

    static func motion(sequence: UInt32, captured: UInt32, dx: Int32, dy: Int32) -> Data {
        var data = Data([motion])
        data += u32(sequence) + u32(captured)
        data += i16(dx) + i16(dy)
        return data
    }

    static func button(sequence: UInt32, captured: UInt32, button: MouseButtons, down: Bool) -> Data {
        var data = Data([Self.button])
        data += u32(sequence) + u32(captured)
        data += Data([buttonCode(button), down ? 1 : 0])
        return data
    }

    static func ping(sequence: UInt32, captured: UInt32) -> Data {
        Data([ping]) + u32(sequence) + u32(captured)
    }

    /// The whole keyboard state: modifier bits, then every held usage (page 7) in order.
    static func keyboard(sequence: UInt32, captured: UInt32, report: KeyboardReport) -> Data {
        let keys = report.keys.prefix(maxKeys).map(\.rawValue)
        return Data([keyboard]) + u32(sequence) + u32(captured) + Data([report.modifiers.rawValue, UInt8(keys.count)] + keys)
    }

    /// The one consumer usage (page 12) held now, 0 for none.
    static func consumer(sequence: UInt32, captured: UInt32, key: ConsumerKey) -> Data {
        Data([consumer]) + u32(sequence) + u32(captured) + Data([UInt8(key.rawValue & 0xFF), UInt8(key.rawValue >> 8)])
    }

    static func scroll(sequence: UInt32, captured: UInt32, wheel: Int8, pan: Int8) -> Data {
        Data([scroll]) + u32(sequence) + u32(captured) + Data([UInt8(bitPattern: wheel), UInt8(bitPattern: pan)])
    }

    static func preciseScroll(sequence: UInt32, captured: UInt32, wheel: Int16, pan: Int16, delivery: ScrollDelivery) -> Data {
        Data([delivery.rawValue]) + u32(sequence) + u32(captured) + i16(Int32(wheel)) + i16(Int32(pan))
    }

    static func scoped(_ record: Data, capture: UInt64) -> Data {
        guard record.count >= 9 else { return Data() }
        let token: UInt64 = record.first == ping ? 0 : capture
        return record.prefix(9) + CompanionProtocol.u64(token) + record.dropFirst(9)
    }

    static func ack(_ data: Data) -> InputAck? {
        guard data.count == ackLength else { return nil }
        let flags = read32(data, 8)
        guard flags & 32 == 0 || (CompanionProtocol.read64(data, 12) != 0 && CompanionProtocol.read64(data, 20) != 0) else { return nil }
        let leave = flags & ackLeaveFlag == 0 ? nil :
            InputLeave(
                switchID: UInt8(truncatingIfNeeded: flags >> 8),
                edge: UInt8((flags >> 2) & 3),
                fraction: UInt16(flags >> 16),
                capture: CompanionProtocol.read64(data, 12),
                ownership: CompanionProtocol.read64(data, 20)
            )
        return InputAck(
            sequence: read32(data, 0), received: read32(data, 4), blocked: flags & ackBlockedFlag != 0,
            leave: flags & 32 != 0 ? leave : nil, deferred: flags & ackDeferredFlag != 0,
            capture: CompanionProtocol.read64(data, 12), ownership: CompanionProtocol.read64(data, 20), owns: flags & 32 != 0
        )
    }

    /// The companion advertises buttons beyond the original three via HELLO.
    static func buttonCode(_ button: MouseButtons) -> UInt8 {
        if button.contains(.left) { return 1 }
        if button.contains(.right) { return 2 }
        if button.contains(.back) { return 4 }
        if button.contains(.forward) { return 5 }
        return 3
    }

    /// Uptime in 100 µs ticks, wrapping at 32 bits (about 119 hours).
    static func clock(uptime: TimeInterval) -> UInt32 {
        UInt32(truncatingIfNeeded: Int64((uptime * 10000).rounded(.down)))
    }

    private static func u32(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)])
    }

    private static func i16(_ value: Int32) -> Data {
        let clamped = UInt16(bitPattern: Int16(clamping: value))
        return Data([UInt8(clamped & 0xFF), UInt8(clamped >> 8)])
    }

    private static func read32(_ data: Data, _ offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base]) | UInt32(data[base + 1]) << 8 | UInt32(data[base + 2]) << 16 | UInt32(data[base + 3]) << 24
    }
}

/// One connection's flow control and counters. Motion is sent as it comes while the PC keeps
/// up; once the oldest unacknowledged record is older than `maxLag` (the PC is behind), motion
/// accumulates into one pending delta that leaves with the next acknowledgement. Buttons
/// always go out at once, after any pending motion, so nothing a button depends on is
/// reordered. Without an acknowledgement for `stallAfter` the stream is stalled and the caller
/// closes it. The PC's receive clock in each acknowledgement, against the capture clock the
/// record carried, gives the one-way jitter of delivery (clock offsets cancel).
struct InputStreamState: Sendable, Equatable {
    /// How long the PC may hold a routine acknowledgement (its `AckPacer`).
    static let ackInterval: TimeInterval = 0.016
    /// The PC is behind once a record waits this long: 40 ms beyond the pacing.
    static let maxLag: TimeInterval = 0.04 + ackInterval
    static let maxInflight = 256
    static let stallAfter: TimeInterval = 1
    static let pingAfter: TimeInterval = 1
    /// Motion gaps longer than this are a lifted finger, not delivery jitter.
    static let strokeGap: TimeInterval = 0.1

    private(set) var lastSent: UInt32 = 0
    private(set) var lastAcked: UInt32 = 0
    private var pendingX: Int32 = 0
    private var pendingY: Int32 = 0
    private var hasPending = false
    private var sentAt: [UInt32: TimeInterval] = [:]
    private var lastAckAt: TimeInterval?
    private var lastSendAt: TimeInterval?
    private var lastMotionAt: TimeInterval?
    private(set) var frames = 0
    private(set) var buttons = 0
    private(set) var keys = 0
    private(set) var scrolls = 0
    private(set) var coalesced = 0
    private(set) var stalls = 0
    private var rttSum = 0.0
    private var rttCount = 0
    private var rttMax = 0.0
    private var gapMax = 0.0
    private var deliveryMin: Int32?
    private var deliveryMax: Int32?

    var inflight: Int {
        Int(lastSent &- lastAcked)
    }

    /// The PC has not kept up: hold motion until it acknowledges.
    func behind(now: TimeInterval) -> Bool {
        inflight >= Self.maxInflight || sentAt.values.min().map { now - $0 > Self.maxLag } ?? false
    }

    /// The record to send now, or nothing if it was folded into the pending delta.
    mutating func motion(dx: Int32, dy: Int32, now: TimeInterval) -> Data? {
        if let last = lastMotionAt, now - last <= Self.strokeGap { gapMax = max(gapMax, (now - last) * 1000) }
        lastMotionAt = now
        guard !hasPending, !behind(now: now) else {
            pendingX &+= dx; pendingY &+= dy; hasPending = true; coalesced += 1
            return nil
        }
        frames += 1
        return next(now: now) { InputRecord.motion(sequence: $0, captured: $1, dx: dx, dy: dy) }
    }

    /// Any pending motion first, then the button; never deferred.
    mutating func button(_ button: MouseButtons, down: Bool, now: TimeInterval) -> [Data] {
        var records: [Data] = []
        if let pending = flushPending(now: now) { records.append(pending) }
        buttons += 1
        records.append(next(now: now) { InputRecord.button(sequence: $0, captured: $1, button: button, down: down) })
        return records
    }

    /// Keyboard, media-key and scroll records: like buttons, after any pending motion and never
    /// deferred. Keys and media keys are state (the last one wins on the PC); scroll steps are
    /// few and each one counts.
    mutating func immediate(_ event: NetworkInputEvent, now: TimeInterval) -> [Data] {
        let build: (UInt32, UInt32) -> Data
        switch event {
        case let .keyboard(report):
            keys += 1
            build = { InputRecord.keyboard(sequence: $0, captured: $1, report: report) }
        case let .consumer(key):
            keys += 1
            build = { InputRecord.consumer(sequence: $0, captured: $1, key: key) }
        case let .scroll(wheel, pan):
            scrolls += 1
            build = { InputRecord.scroll(sequence: $0, captured: $1, wheel: wheel, pan: pan) }
        case let .preciseScroll(wheel, pan, delivery):
            scrolls += 1
            build = { InputRecord.preciseScroll(sequence: $0, captured: $1, wheel: wheel, pan: pan, delivery: delivery) }
        case .reset:
            build = { Data([InputRecord.reset]) + CompanionProtocol.u32($0) + CompanionProtocol.u32($1) }
        case let .motion(dx, dy):
            return motion(dx: dx, dy: dy, now: now).map { [$0] } ?? []
        case let .button(button, down):
            return self.button(button, down: down, now: now)
        }
        var records: [Data] = []
        if let pending = flushPending(now: now) { records.append(pending) }
        records.append(next(now: now, build))
        return records
    }

    /// The PC acknowledged everything up to `sequence`, received at `received` on its clock:
    /// the pending delta goes out if the PC has caught up. A deferred acknowledgement left later
    /// than the read, so it counts for delivery jitter but not for the round trip.
    mutating func acked(_ sequence: UInt32, received: UInt32 = 0, deferred: Bool = false, now: TimeInterval) -> Data? {
        let ahead = sequence &- lastAcked
        guard ahead > 0, ahead <= lastSent &- lastAcked else { return nil }
        lastAcked = sequence
        lastAckAt = now
        if let sent = sentAt.removeValue(forKey: sequence) {
            if !deferred {
                let rtt = (now - sent) * 1000
                rttSum += rtt; rttCount += 1; rttMax = max(rttMax, rtt)
            }
            // Clock offset plus one-way latency, in 100 µs; its spread is the delivery jitter.
            let delivery = Int32(bitPattern: received &- InputRecord.clock(uptime: sent))
            deliveryMin = min(deliveryMin ?? delivery, delivery)
            deliveryMax = max(deliveryMax ?? delivery, delivery)
        }
        sentAt = sentAt.filter { $0.key &- sequence <= UInt32(Self.maxInflight) }
        guard hasPending, !behind(now: now) else { return nil }
        return flushPending(now: now)
    }

    /// True once records have waited longer than `stallAfter` without an acknowledgement.
    func stalled(now: TimeInterval) -> Bool {
        guard inflight > 0, let sent = sentAt.values.min() else { return false }
        return now - sent > Self.stallAfter
    }

    /// When the acknowledgement thread must look without one arriving: the oldest unacknowledged
    /// record's stall deadline, else the next ping. Event-driven instead of a periodic timer.
    func nextCheck(now: TimeInterval) -> TimeInterval {
        if inflight > 0, let sent = sentAt.values.min() { return sent + Self.stallAfter }
        return (lastSendAt ?? now) + Self.pingAfter
    }

    /// A ping to keep the stream measured while the pointer rests.
    mutating func ping(now: TimeInterval) -> Data? {
        guard inflight == 0, now - (lastSendAt ?? -.infinity) >= Self.pingAfter else { return nil }
        return next(now: now) { InputRecord.ping(sequence: $0, captured: $1) }
    }

    mutating func noteStall() {
        stalls += 1
    }

    var summary: String {
        let rttAverage = rttCount == 0 ? 0 : rttSum / Double(rttCount)
        let jitter = deliveryMin.flatMap { low in deliveryMax.map { Double($0 - low) / 10 } } ?? 0
        return "frames=\(frames) buttons=\(buttons) keys=\(keys) scrolls=\(scrolls) coalesced=\(coalesced) stalls=\(stalls) " +
            "rttAvgMs=\(String(format: "%.1f", rttAverage)) rttMaxMs=\(String(format: "%.1f", rttMax)) " +
            "jitterMs=\(String(format: "%.1f", jitter)) gapMaxMs=\(String(format: "%.1f", gapMax)) inflight=\(inflight)"
    }

    private mutating func flushPending(now: TimeInterval) -> Data? {
        guard hasPending else { return nil }
        let (dx, dy) = (pendingX, pendingY)
        pendingX = 0; pendingY = 0; hasPending = false
        frames += 1
        return next(now: now) { InputRecord.motion(sequence: $0, captured: $1, dx: dx, dy: dy) }
    }

    private mutating func next(now: TimeInterval, _ build: (UInt32, UInt32) -> Data) -> Data {
        lastSent &+= 1
        sentAt[lastSent] = now
        lastSendAt = now
        return build(lastSent, InputRecord.clock(uptime: now))
    }
}

/// Sealing advances an implicit counter. Even a partially sent frame must finish
/// before the next one, across capture changes on the same connection.
struct InputFrameBuffer {
    private var pending = Data()
    var isEmpty: Bool {
        pending.isEmpty
    }

    mutating func enqueue(_ frame: Data) -> Bool {
        guard frame.count <= 256 * 1024 - pending.count else { return false }
        if pending.isEmpty { pending = frame } else { pending.append(frame) }
        return true
    }

    /// Zero means wait for writability. A negative result ends this connection.
    mutating func flush(_ send: (Data) -> Int) -> Bool {
        while !pending.isEmpty {
            let count = send(pending)
            guard count >= 0, count <= pending.count else { return false }
            if count == 0 { break }
            if count == pending.count { pending = Data() } else { pending.removeFirst(count) }
        }
        return true
    }
}

import Foundation

/// Preserve fractional movement independently for trackpads and discrete wheels.
struct ScrollAccumulator {
    /// The slider scales the chosen conversion, including the momentum tail.
    static let minimum = 0.25
    static let maximum = 3.0
    static let defaultSpeed = 1.0

    private var verticalRemainder = 0.0
    private var horizontalRemainder = 0.0

    // Keep sub-unit carry separate from discrete wheels, which can interleave with momentum.
    private var pointWheelUnits = 0.0
    private var pointPanUnits = 0.0
    private var wheelUnits = 0.0
    private var panUnits = 0.0

    mutating func reset() {
        self = Self()
    }

    /// At the default Windows setting of three lines per notch, Chromium requests
    /// about 100 pixels per notch. This is a starting scale, not an OS-wide unit.
    mutating func points(wheel: Double, pan: Double, by speed: Double) -> (wheel: Int16, pan: Int16) {
        let units = 120.0 / 100 * min(max(speed, Self.minimum), Self.maximum)
        return (Self.delta(wheel, units, &pointWheelUnits), Self.delta(pan, units, &pointPanUnits))
    }

    /// Previous conversion for fractional lines, at one notch per line.
    mutating func precise(wheel: Double, pan: Double, by speed: Double) -> (wheel: Int16, pan: Int16) {
        let units = 120 * min(max(speed, Self.minimum), Self.maximum)
        return (Self.delta(wheel, units, &wheelUnits), Self.delta(pan, units, &panUnits))
    }

    private static func delta(_ distance: Double, _ units: Double, _ remainder: inout Double) -> Int16 {
        guard distance != 0 else { return 0 }
        let scaled = distance * units + remainder
        guard scaled.isFinite else { return 0 }
        let rounded = scaled.rounded()
        remainder = scaled - rounded
        return Int16(max(-32767, min(32767, rounded)))
    }

    /// The scaled whole steps to send; fractions carry to the next call.
    mutating func scale(wheel: Int8, pan: Int8, by speed: Double) -> (wheel: Int8, pan: Int8) {
        let clamped = min(max(speed, Self.minimum), Self.maximum)
        return (step(Int(wheel), &verticalRemainder, clamped), step(Int(pan), &horizontalRemainder, clamped))
    }

    private func step(_ delta: Int, _ remainder: inout Double, _ speed: Double) -> Int8 {
        guard delta != 0 else { return 0 }
        let scaled = Double(delta) * speed + remainder
        let whole = scaled.rounded(.towardZero)
        remainder = scaled - whole
        return Int8(min(127, max(-127, Int(whole))))
    }
}

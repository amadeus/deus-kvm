namespace DeusKVM.Companion.Core;

/// <summary>Match physical scroll travel across displays. The Mac has already applied the speed slider.</summary>
public sealed class ScrollMotion
{
    private double wheelCarry, panCarry;
    private PointerDisplay? previous;
    public double Gain { get; private set; } = 1;

    public void Reset()
    {
        wheelCarry = panCarry = 0;
        previous = null;
        Gain = 1;
    }

    public void Update(InputEvent record, PointerDisplay? display, double? macPointsPerInch)
    {
        if (!record.IsPointScroll || macPointsPerInch is not (>= 20 and <= 600) ||
            display?.ScrollUnitsPerInch is not double units)
        {
            Reset();
            return;
        }
        var ratio = units / macPointsPerInch.Value;
        if (ratio is not (>= 0.1 and <= 10)) { Reset(); return; }
        if (display != previous || Gain != ratio) wheelCarry = panCarry = 0;
        previous = display;
        Gain = ratio;
    }

    // Keep full precision through the touchpad speed curve. The Mac has already
    // applied per-axis inversion, so only reconcile the two Windows preferences.
    public (double Wheel, double Pan) ForTouchpad(InputEvent record, ScrollDirections directions)
    {
        var signedGain = directions.WheelReversed == directions.TouchpadReversed ? Gain : -Gain;
        return (record.Wheel * signedGain, record.Pan * signedGain);
    }

    // Quantize only on wheel delivery. If Windows rejects the gesture, use
    // the original wheel signs and apply the same gain exactly once.
    public (int Wheel, int Pan) ForWheel(InputEvent record) =>
        (Step(record.Wheel, ref wheelCarry), Step(record.Pan, ref panCarry));

    private int Step(int delta, ref double carry)
    {
        if (delta == 0) return 0;
        var scaled = delta * Gain + carry;
        var step = Math.Round(scaled, MidpointRounding.AwayFromZero);
        carry = scaled - step;
        return RuntimeCompat.Clamp((int)step, short.MinValue, short.MaxValue);
    }
}

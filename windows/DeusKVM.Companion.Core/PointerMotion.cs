namespace DeusKVM.Companion.Core;

// Panel size comes from the display, never from the Windows text/UI scaling setting.
public sealed record PointerDisplay(MonitorInfo Monitor, int LongSideMm)
{
    public static int PanelSize(byte[]? edid)
    {
        if (edid is not { Length: >= 128 } || edid[0] != 0 || edid[7] != 0 ||
            edid[21] == 0 || edid[22] == 0) return 0; // EDID 1.4 can encode aspect ratio instead
        for (var i = 1; i <= 6; i++) if (edid[i] != 255) return 0;
        var sum = 0;
        for (var i = 0; i < 128; i++) sum += edid[i];
        return sum % 256 == 0 ? Math.Max(edid[21], edid[22]) * 10 : 0;
    }

    private double? PixelsPerInch
    {
        get
        {
            var ppi = LongSideMm > 0 ? Math.Max(Monitor.W, Monitor.H) * 25.4 / LongSideMm : 0;
            return ppi is >= 20 and <= 1000 ? ppi : null;
        }
    }

    // Pans move content in logical units. Windows draws Dpi / 96 physical
    // pixels per unit, so account for this once when matching physical travel.
    public double? ScrollUnitsPerInch => Monitor.Dpi > 0 ? PixelsPerInch * 96 / Monitor.Dpi : null;

    // Pixels per thousand Quartz points. Fall back to a Windows logical unit per
    // point only when the monitor doesn't provide usable physical dimensions.
    public int Gain(double? macPointsPerInch)
    {
        if (macPointsPerInch is not (>= 20 and <= 600)) return 0;
        var ratio = PixelsPerInch / macPointsPerInch.Value ?? (Monitor.Dpi > 0 ? Monitor.Dpi / 96.0 : 1);
        return ratio is >= 0.1 and <= 10 ? (int)Math.Round(ratio * 1000) : 0;
    }
}

public readonly record struct PointerTarget(int X, int Y, int NormalX, int NormalY, int Gain);

/// <summary>Integrate relative Mac steps against the actual cursor on a Windows virtual desktop.</summary>
public sealed class PointerMotion
{
    private readonly PointerDisplay[] displays;
    public int Left { get; }
    public int Top { get; }
    public int Right { get; }
    public int Bottom { get; }
    private int carryX, carryY, lastX, lastY;
    private PointerDisplay? previous;

    public PointerMotion(PointerDisplay[] displays)
    {
        this.displays = displays;
        if (displays.Length == 0) return;
        Left = displays.Min(d => d.Monitor.X);
        Top = displays.Min(d => d.Monitor.Y);
        Right = displays.Max(d => d.Monitor.X + d.Monitor.W);
        Bottom = displays.Max(d => d.Monitor.Y + d.Monitor.H);
    }

    public void Reset()
    {
        carryX = carryY = 0;
        previous = null;
    }

    public PointerDisplay? At(int x, int y)
    {
        foreach (var display in displays)
            if (display.Monitor.Contains(x, y)) return display;
        return null;
    }

    public PointerTarget? Move(int x, int y, int dx, int dy, double? macPointsPerInch)
    {
        var display = At(x, y);
        if (display is null || Right - Left is <= 0 or > 65536 || Bottom - Top is <= 0 or > 65536) return null;
        var gain = display.Gain(macPointsPerInch);
        if (gain == 0) return null;
        if (previous != display || x != lastX || y != lastY) Reset();
        previous = display;
        lastX = Step(x, dx, gain, Left, Right, ref carryX);
        lastY = Step(y, dy, gain, Top, Bottom, ref carryY);
        if (At(lastX, lastY) is null)
        {
            // Don't aim into an empty corner of a staggered monitor layout.
            var m = display.Monitor;
            lastX = RuntimeCompat.Clamp(lastX, m.X, m.X + m.W - 1);
            lastY = RuntimeCompat.Clamp(lastY, m.Y, m.Y + m.H - 1);
            Reset();
        }
        return new(lastX, lastY, Normalize(lastX - Left, Right - Left), Normalize(lastY - Top, Bottom - Top), gain);
    }

    private static int Step(int current, int delta, int gain, int min, int end, ref int carry)
    {
        var scaled = (long)delta * gain + carry;
        // Ties toward positive infinity keep carry in [-500, 499] so an idle axis stays still.
        var step = (scaled + (scaled < 0 ? -499 : 500)) / 1000;
        var next = current + step;
        carry = (int)(scaled - step * 1000);
        // Discard outward overshoot but retain subpixel motion away from an edge.
        if (next < min || (next == min && carry < 0)) { carry = 0; return min; }
        if (next >= end || (next == end - 1 && carry > 0)) { carry = 0; return end - 1; }
        return (int)next;
    }

    // Center of the pixel's interval on the 16-bit SendInput grid.
    public static int Normalize(int pixel, int size) => (int)(((long)pixel * 65536 + 32768 + (size - 1L) / 2) / size);
}

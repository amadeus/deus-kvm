namespace DeusKVM.Companion;

internal interface ITouchpadDevice
{
    int LastError { get; }
    bool Begin(int size);
    bool Move(int x, int y);
    void Close(bool release);
}

/// <summary>
/// Translate one stream of scaled Mac scroll points, including its momentum, into
/// parallel two-finger motion. A false result asks the caller to deliver this delta
/// as a wheel event. All calls are serialized by the session's input gate.
/// </summary>
internal sealed class TouchpadScroll(ITouchpadDevice device)
{
    // Coordinates are hundredths of a millimetre. Leave room for both contacts
    // and long coasts. Recenter between gestures or when a contact nears an edge.
    internal const int Size = 60000, IdleMs = 90;
    private const int Margin = 1200;
    private const double WheelUnitsPerPoint = 120.0 / 100;
    private const double ReferenceSpeedPointsPerSecond = 125;
    private const double InitialTravel = 305;
    private const int MissingApi = 127, InvalidParameter = 87;
    private double x, y;
    private uint previous;
    private long lastMove, retryAt;
    private int lastError;
    public bool Active { get; private set; }
    public int Errors { get; private set; }
    public int Moves { get; private set; }
    public int Fallbacks { get; private set; }

    public bool TryMove(double wheel, double pan, uint captured, long now)
    {
        if (wheel == 0 && pan == 0) return true;
        if (Active && now - lastMove >= IdleMs) End();
        if (now < retryAt) { Fallbacks++; return false; }
        try
        {
            // Source clock ticks are 100 µs. Avoid amplifying network jitter or
            // treating a pause in a very slow swipe as a sustained high speed.
            var ticks = unchecked(captured - previous);
            var seconds = Active && ticks is >= 40 and <= 400 ? ticks / 10000.0 : 0.015;
            double dx = -pan / WheelUnitsPerPoint, dy = wheel / WheelUnitsPerPoint;
            var points = Math.Sqrt(dx * dx + dy * dy);
            var scale = UnitsPerPoint(points / seconds);
            if (Active && !Fits(x + dx * scale, y + dy * scale))
            {
                End();
                if (now < retryAt) { Fallbacks++; return false; }
            }
            if (!Active)
            {
                x = y = Size / 2;
                // Maingear consumed about 3 mm before recognizing a two-finger pan.
                // Clear that threshold on slow starts. Keep the measured 1.8 mm
                // lead on faster swipes. Neither changes the rest of the gesture.
                scale = Math.Max(InitialTravel, points * scale + 180) / points;
                if (!Fits(x + dx * scale, y + dy * scale)) return Fail(now, InvalidParameter);
                if (!device.Begin(Size)) return Fail(now, device.LastError);
                Active = true;
            }
            x += dx * scale;
            y += dy * scale;
            if (!device.Move((int)Math.Round(x), (int)Math.Round(y))) return Fail(now, device.LastError);
            lastMove = now;
            previous = captured;
            Moves++;
            return true;
        }
        catch (EntryPointNotFoundException)
        {
            return Fail(now, MissingApi);
        }
    }

    // Invert the observed speed-dependent travel of Windows two-finger pans.
    // Slow, medium and fast pans on Maingear took about 20, 13 and 8 units/point.
    private static double UnitsPerPoint(double pointsPerSecond) =>
        Math.Max(5.6, Math.Min(20, 20 * Math.Pow(pointsPerSecond / ReferenceSpeedPointsPerSecond, -0.37)));

    private static bool Fits(double x, double y) =>
        x is >= Margin and <= Size - Margin && y is >= Margin and <= Size - Margin;

    private bool Fail(long now, int error)
    {
        device.Close(false);
        Active = false;
        lastError = error;
        retryAt = error == MissingApi ? long.MaxValue : now + 1000;
        Errors++; Fallbacks++;
        return false;
    }

    public int Remaining(long now) => Active ? (int)Math.Max(0, IdleMs - (now - lastMove)) : 0;

    public void End(bool release = true)
    {
        if (!Active) return;
        Active = false;
        try { device.Close(release); }
        catch (EntryPointNotFoundException) { lastError = MissingApi; retryAt = long.MaxValue; Errors++; }
    }

    public string TakeSummary()
    {
        var line = $"touchpad={Moves} padFallback={Fallbacks} padErrors={Errors} padLastError={lastError}";
        Moves = Fallbacks = Errors = 0;
        return line;
    }
}

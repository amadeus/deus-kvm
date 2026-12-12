namespace DeusKVM.Companion.Core;

/// <summary>Track button identities, since X1 and X2 share flags and differ only in mouseData.</summary>
public sealed class MouseButtonState
{
    public const byte Count = 5;
    private readonly bool[] held = new bool[Count + 1];

    public bool Apply(byte button, bool down, Func<uint, int, bool> inject)
    {
        (uint press, uint release, int data) = button switch
        {
            1 => (0x0002u, 0x0004u, 0),
            2 => (0x0008u, 0x0010u, 0),
            3 => (0x0020u, 0x0040u, 0),
            4 => (0x0080u, 0x0100u, 1),
            5 => (0x0080u, 0x0100u, 2),
            _ => throw new ArgumentOutOfRangeException(nameof(button))
        };
        var ok = inject(down ? press : release, data);
        if (ok || down) held[button] = down;
        return ok;
    }

    public bool ReleaseAll(Func<uint, int, bool> inject)
    {
        var ok = true;
        for (byte button = 1; button <= Count; button++)
            if (held[button]) ok &= Apply(button, false, inject);
        return ok;
    }
}

using System.Diagnostics;
using System.Runtime.InteropServices;

namespace DeusKVM.Companion;

// Gesture-only prevents a short scroll from becoming a click or moving the cursor.
// The companion ships x64. The offsets below are for winuser.h's POINTER_TYPE_INFO
// union with POINTER_INFO at offset 8 and ptHimetricLocation at offset 48.
internal sealed class SyntheticTouchpad : ITouchpadDevice
{
    private const uint Touchpad = 5, NoFeedback = 3, PhysicalSize = 1, GestureOnly = 2;
    private const uint InRangeAndContact = 0x0006, Confidence = 0x4000, Down = 0x10000, Update = 0x20000, Up = 0x40000;
    private const uint StopInertia = 9;

    [StructLayout(LayoutKind.Sequential)]
    private struct Device
    {
        public uint Type, Count, Feedback;
        public IntPtr Monitor;
        public uint Width, Height, Options;
    }

    [StructLayout(LayoutKind.Explicit, Size = 152)]
    private struct Contact
    {
        [FieldOffset(0)] public uint Type;
        [FieldOffset(8)] public uint PointerType;
        [FieldOffset(12)] public uint Id;
        [FieldOffset(20)] public uint Flags;
        [FieldOffset(48)] public int X;
        [FieldOffset(52)] public int Y;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr CreateSyntheticPointerDevice2(ref Device device);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool InjectSyntheticPointerInput(IntPtr device, [In] Contact[] frame, uint count);
    [DllImport("user32.dll")]
    private static extern bool InjectTouchpadAction(IntPtr device, uint action);
    [DllImport("user32.dll")]
    private static extern void DestroySyntheticPointerDevice(IntPtr device);

    private IntPtr handle;
    private readonly Contact[] frame = new Contact[2];
    public int LastError => Marshal.GetLastWin32Error();

    public bool Begin(int size)
    {
        var options = new Device
        {
            Type = Touchpad, Count = 2, Feedback = NoFeedback, Width = (uint)size, Height = (uint)size,
            Options = PhysicalSize | GestureOnly
        };
        handle = CreateSyntheticPointerDevice2(ref options);
        return handle != IntPtr.Zero && Send(Down | InRangeAndContact | Confidence, size / 2, size / 2);
    }

    public bool Move(int x, int y) => Send(Update | InRangeAndContact | Confidence, x, y);

    public void Close(bool release)
    {
        if (handle == IntPtr.Zero) return;
        try
        {
            if (!release) return;
            int x = frame[0].X + Spacing, y = frame[0].Y;
            // Mac momentum already ran through Move. End at rest to avoid a second fling.
            if (Move(x, y) && Send(Up, x, y)) InjectTouchpadAction(handle, StopInertia);
        }
        finally
        {
            DestroySyntheticPointerDevice(handle);
            handle = IntPtr.Zero;
        }
    }

    private const int Spacing = 1000; // Contacts stay 20 mm apart throughout a two-finger translation.
    private bool Send(uint flags, int x, int y)
    {
        for (int index = 0; index < frame.Length; index++)
            frame[index] = new Contact
            {
                Type = Touchpad, PointerType = Touchpad, Id = (uint)(index + 1), Flags = flags,
                X = x + (index == 0 ? -Spacing : Spacing), Y = y
            };
        if (InjectSyntheticPointerInput(handle, frame, 2)) return true;
        if (Marshal.GetLastWin32Error() != 21) return false; // ERROR_NOT_READY
        // DOWN and the first UPDATE can land in the same 100 µs timestamp bucket.
        var start = Stopwatch.GetTimestamp();
        while (Stopwatch.GetTimestamp() - start < Stopwatch.Frequency / 8000) Thread.SpinWait(8);
        return InjectSyntheticPointerInput(handle, frame, 2);
    }
}

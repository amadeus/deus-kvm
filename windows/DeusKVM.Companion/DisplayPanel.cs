using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace DeusKVM.Companion;

internal static class DisplayPanel
{
    // EDD_GET_DEVICE_INTERFACE_NAME returns the monitor interface for this GDI display.
    // Match the exact PnP instance so unplugged panels and identical models cannot swap.
    public static PointerDisplay Read(MonitorInfo monitor)
    {
        try
        {
            var device = new DisplayDevice { Size = Marshal.SizeOf<DisplayDevice>() };
            if (EnumDisplayDevices(monitor.Id, 0, ref device, 1) && device.DeviceId is { } path)
            {
                var parts = path.Split('#');
                if (parts.Length == 4 && parts[0].Equals(@"\\?\DISPLAY", StringComparison.OrdinalIgnoreCase) &&
                    !parts[1].Contains('\\') && !parts[2].Contains('\\'))
                {
                    using var key = Registry.LocalMachine.OpenSubKey(
                        $@"SYSTEM\CurrentControlSet\Enum\DISPLAY\{parts[1]}\{parts[2]}\Device Parameters");
                    return new(monitor, PointerDisplay.PanelSize(key?.GetValue("EDID") as byte[]));
                }
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { }
        return new(monitor, 0);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DisplayDevice
    {
        public int Size;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceId;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Key;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "EnumDisplayDevicesW", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EnumDisplayDevices(string device, uint index, ref DisplayDevice result, uint flags);
}

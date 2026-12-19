using Microsoft.Win32;

namespace DeusKVM.Companion;

internal static class WindowsScrollSettings
{
    // The service runs as SYSTEM. The existing user helper's SID identifies
    // the signed-in console user's hive, including after fast user switching.
    public static ScrollDirections? Read(string? userSid)
    {
        if (userSid is null) return null;
        try
        {
            using var profile = Registry.Users.OpenSubKey(userSid);
            if (profile is null) return null;
            using var mouse = profile.OpenSubKey(@"Control Panel\Mouse");
            using var pad = profile.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad");
            // Missing direction values are Windows defaults. If the profile is
            // inaccessible, leave gestures disabled until the next refresh.
            return new ScrollDirections(mouse?.GetValue("ReverseMouseWheelDirection") is 1,
                pad?.GetValue("ScrollDirection") is 1);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            return null;
        }
    }
}

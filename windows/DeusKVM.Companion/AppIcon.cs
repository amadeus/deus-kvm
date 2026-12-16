namespace DeusKVM.Companion;

internal static class AppIcon
{
    // Shared for the UI process lifetime, like SystemIcons.Application.
    public static Icon Image { get; } = Load("AppIcon.ico", Size.Empty);
    public static Icon Tray { get; } = Load("TrayIcon.ico", SystemInformation.SmallIconSize);

    private static Icon Load(string name, Size size)
    {
        using var stream = typeof(AppIcon).Assembly.GetManifestResourceStream(typeof(AppIcon), name)
            ?? throw new InvalidOperationException($"Missing icon resource: {name}");
        using var icon = new Icon(stream, size);
        return (Icon)icon.Clone();
    }
}

using System.Text.Json;
using DeusKVM.Companion.Core;
using Xunit;

namespace DeusKVM.Companion.Tests;

public sealed class ScrollMotionTests
{
    private static readonly PointerDisplay Panel = new(new("pc", 0, 0, 2000, 1200, 120, true), 508);
    private static readonly InputEvent Swipe = new(InputRecord.TouchpadScroll, 1, 200, Wheel: 1, Pan: -1);

    [Theory]
    [InlineData(3840, 2160, 96, 700, 1.284214)]
    [InlineData(3840, 2160, 120, 700, 1.027371)]
    [InlineData(2160, 3840, 144, 700, 0.856143)]
    [InlineData(2560, 1440, 96, 700, 0.856143)]
    [InlineData(1920, 1080, 192, 700, 0.321054)]
    [InlineData(1920, 1080, 192, 350, 0.642107)]
    public void LogicalTravelTracksResolutionRotationPanelAndEffectiveDpi(int w, int h, int dpi, int mm, double expected)
    {
        var motion = new ScrollMotion();
        var display = new PointerDisplay(Panel.Monitor with { W = w, H = h, Dpi = dpi }, mm);
        const double mac = 2560 * 25.4 / 599.3;
        motion.Update(Swipe, display, mac);
        Assert.InRange(Math.Abs(expected - motion.Gain), 0, 0.000001);
        // An inch worth of Mac points should draw an inch of content on the target.
        var physicalPixels = mac * motion.Gain * dpi / 96;
        Assert.Equal(25.4, physicalPixels * mm / Math.Max(w, h), 9);
        motion.Update(Swipe, display, mac / 2);
        Assert.InRange(Math.Abs(2 * expected - motion.Gain), 0, 0.000002);
    }

    [Fact]
    public void NewAndOldMacsCanUseRelativePointersWithoutLosingTheirScrollSemantics()
    {
        var json = new JsonSerializerOptions(JsonSerializerDefaults.Web);
        var old = JsonSerializer.Deserialize<EdgeConfiguration>("""{"edge":1,"monitor":"pc","macPointsPerInch":95}""", json)!;
        var next = JsonSerializer.Deserialize<EdgeConfiguration>("""{"edge":1,"monitor":"pc","scrollPointsPerInch":100}""", json)!;
        var wire = JsonSerializer.Serialize(new DesktopMessage("config", Config: next));
        var config = JsonSerializer.Deserialize<DesktopMessage>(wire)!.Config!;
        var motion = new ScrollMotion();
        Assert.Null(config.MacPointsPerInch);
        motion.Update(Swipe, Panel, config.ScrollPointsPerInch);
        Assert.Equal(0.8, motion.Gain, 9);
        motion.Update(Swipe, Panel, old.ScrollPointsPerInch);
        Assert.Equal(1, motion.Gain);
    }

    [Fact]
    public void MonitorUnderCursorWinsAndStaleCarryIsDiscarded()
    {
        var left = new PointerDisplay(Panel.Monitor with { Id = "left", X = -2000, Dpi = 192, Primary = false }, 508);
        var layout = new PointerMotion([left, Panel]);
        var motion = new ScrollMotion();
        motion.Update(Swipe, layout.At(-1, 0), 100);
        Assert.Equal(0.5, motion.Gain);
        Assert.Equal((1, -1), motion.ForWheel(Swipe));
        motion.Update(Swipe, layout.At(0, 0), 100);
        Assert.Equal(0.8, motion.Gain, 9);
        Assert.Equal((1, -1), motion.ForWheel(Swipe));
        motion.Update(Swipe, layout.At(0, -1), 100);
        Assert.Equal(1, motion.Gain);
        motion.Update(Swipe, left, 100);
        Assert.Equal((1, -1), motion.ForWheel(Swipe));
        motion.Reset();
        motion.Update(Swipe, left, 100);
        Assert.Equal((1, -1), motion.ForWheel(Swipe));
    }

    [Theory]
    [InlineData(InputRecord.TouchpadScroll)]
    [InlineData(InputRecord.PointScroll)]
    public void FailureFallbackAndPointWheelKeepBothAxesAndSubunitMomentum(byte type)
    {
        var motion = new ScrollMotion();
        var total = 0;
        foreach (var direction in new[] { 1, -1 })
        for (var i = 0; i < 100; i++)
        {
            var input = Swipe with { Type = type, Wheel = direction, Pan = -direction };
            motion.Update(input, Panel, 100);
            var step = motion.ForWheel(input);
            Assert.Equal(-step.Wheel, step.Pan);
            total += step.Wheel;
            Assert.Equal((0, 0), motion.ForWheel(input with { Wheel = 0, Pan = 0 }));
            if (i == 99) Assert.Equal(direction == 1 ? 80 : 0, total);
        }
    }

    [Fact]
    public void UnknownGeometryShortcutsAndLineOrDiscreteWheelsKeepTheirOriginalUnits()
    {
        var motion = new ScrollMotion();
        foreach (var density in new double?[] { null, double.NaN, 0, double.PositiveInfinity, 601 })
        {
            motion.Update(Swipe, Panel, density);
            Assert.Equal(1, motion.Gain);
        }
        foreach (var panel in new[] { null, Panel with { LongSideMm = 0 }, Panel with { Monitor = Panel.Monitor with { Dpi = 0 } } })
        {
            motion.Update(Swipe, panel, 100);
            Assert.Equal(1, motion.Gain);
        }
        foreach (var type in new[] { InputRecord.Scroll, InputRecord.PreciseScroll })
        {
            motion.Update(Swipe, Panel, 100);
            var wheel = Swipe with { Type = type, Wheel = -120, Pan = 240 };
            motion.Update(wheel, Panel, 100);
            Assert.Equal((-120, 240), motion.ForWheel(wheel));
        }
        motion.Update(Swipe, Panel, 40);
        Assert.Equal((32767, -32768), motion.ForWheel(Swipe with { Wheel = 25000, Pan = -25000 }));
    }
}

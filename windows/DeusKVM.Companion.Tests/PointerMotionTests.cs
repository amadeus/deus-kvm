using System.Text.Json;
using DeusKVM.Companion.Core;
using Xunit;

namespace DeusKVM.Companion.Tests;

public sealed class PointerMotionTests
{
    private const double Mac = 2560 * 25.4 / 599.3;
    private static readonly MonitorInfo Main = new("pc", 0, 0, 3840, 2160, 144, true);
    private static PointerMotion Desktop() => new([new(Main, 700)]);

    [Theory]
    [InlineData(3840, 2160, 96, 1284)]
    [InlineData(3840, 2160, 144, 1284)]
    [InlineData(2160, 3840, 192, 1284)]
    [InlineData(2560, 1440, 120, 856)]
    [InlineData(1920, 1080, 144, 642)]
    public void ResolutionAndRotationUsePanelSizeWithoutStackingUiScaling(int w, int h, int dpi, int expected)
    {
        var display = new PointerDisplay(Main with { W = w, H = h, Dpi = dpi }, 700);
        Assert.Equal(expected, display.Gain(Mac));
        Assert.Equal(expected * 2, display.Gain(Mac / 2));
    }

    [Fact]
    public void MacConfigFlowsThroughDesktopPipeAndLegacyInputStaysRelative()
    {
        var json = new JsonSerializerOptions(JsonSerializerDefaults.Web);
        var old = JsonSerializer.Deserialize<EdgeConfiguration>("""{"edge":1,"monitor":"pc"}""", json)!;
        var next = JsonSerializer.Deserialize<EdgeConfiguration>("""{"edge":1,"monitor":"pc","macPointsPerInch":108.5}""", json)!;
        var handoff = new CompanionHandoff();
        Assert.True(handoff.Configure(old));
        Assert.True(handoff.Configure(next));
        var wire = JsonSerializer.Serialize(new DesktopMessage("config", Config: next));
        var config = JsonSerializer.Deserialize<DesktopMessage>(wire)!.Config!;
        Assert.Equal(1284, new PointerDisplay(Main, 700).Gain(config.MacPointsPerInch));
        Assert.True(handoff.Configure(old));
        Assert.Null(Desktop().Move(100, 100, 4, 2, old.MacPointsPerInch));
        Assert.Null(Desktop().Move(100, 100, 4, 2, double.NaN));
    }

    [Fact]
    public void PanelMetadataMustBeValidOrUseEffectiveDpi()
    {
        var data = new byte[128];
        for (var i = 1; i <= 6; i++) data[i] = 255;
        data[21] = 70; data[22] = 40;
        data[127] = unchecked((byte)-data.Sum(v => (int)v));
        Assert.Equal(700, PointerDisplay.PanelSize(data));
        data[42]++;
        Assert.Equal(0, PointerDisplay.PanelSize(data));
        data[21] = 0; data[127] += 69;
        Assert.Equal(0, PointerDisplay.PanelSize(data));
        Assert.Equal(0, PointerDisplay.PanelSize(null));
        Assert.Equal(0, PointerDisplay.PanelSize([1, 2]));
        Assert.Equal(1500, new PointerDisplay(Main, 0).Gain(Mac));
        Assert.Equal(1000, new PointerDisplay(Main with { Dpi = 0 }, 0).Gain(Mac));
    }

    [Theory]
    [InlineData(700, 1284)]
    [InlineData(0, 1500)]
    [InlineData(1400, 642)]
    public void SlowAndFastStrokesPreserveDistanceAndReverse(int mm, int gain)
    {
        var motion = new PointerMotion([new(Main, mm)]);
        var point = (X: 1920, Y: 1080);
        int total = 0;
        foreach (var speed in new[] { 1, 2, 7, 21, 3, 1, -1, -3, -21, -7, -2, -1 })
        for (var i = 0; i < 16; i++)
        {
            total += speed;
            var step = motion.Move(point.X, point.Y, speed, -speed, Mac)!.Value;
            point = (step.X, step.Y);
            Assert.InRange(Math.Abs(point.X - 1920 - total * gain / 1000.0), 0, 0.500001);
            Assert.InRange(Math.Abs(point.Y - 1080 + total * gain / 1000.0), 0, 0.500001);
        }
        Assert.Equal((1920, 1080), point);
    }

    [Fact]
    public void MonitorCrossingUsesVirtualOriginAndChangesGainOnArrival()
    {
        var left = new MonitorInfo("left", -1920, -200, 1920, 1080, 96, false);
        var motion = new PointerMotion([new(Main, 700), new(left, 700)]);
        var step = motion.Move(-1, 100, 10, 0, Mac)!.Value;
        Assert.Equal(5, step.X);
        Assert.Equal(1925, step.NormalX * 5760 / 65536);
        Assert.Equal(300, step.NormalY * 2360 / 65536);
        Assert.Equal(18, motion.Move(step.X, step.Y, 10, 0, Mac)!.Value.X);
        Assert.Equal(0, motion.Move(1, 1600, -10, 0, Mac)!.Value.X);
        Assert.Null(motion.Move(-1, 1600, 10, 0, Mac));
    }

    [Fact]
    public void StationaryAxisCannotOscillateAtHalfPixel()
    {
        var motion = new PointerMotion([new(Main, 0)]);
        var first = motion.Move(100, 100, -1, 1, Mac)!.Value;
        var next = motion.Move(first.X, first.Y, 0, 1, Mac)!.Value;
        Assert.Equal((first.X, 103), (next.X, next.Y));
    }

    [Fact]
    public void ResetAndPhysicalMouseDiscardOldRemainders()
    {
        var motion = Desktop();
        Assert.Equal(101, motion.Move(100, 100, 1, 0, Mac)!.Value.X);
        Assert.Equal(201, motion.Move(200, 100, 1, 0, Mac)!.Value.X);
        motion.Reset();
        Assert.Equal(202, motion.Move(201, 100, 1, 0, Mac)!.Value.X);
    }

    [Fact]
    public void OvershootIsDiscardedButSlowMovementCanLeaveAnEdge()
    {
        var motion = Desktop();
        var end = motion.Move(20, 20, int.MaxValue, int.MinValue, Mac)!.Value;
        Assert.Equal((3839, 0), (end.X, end.Y));
        var back = motion.Move(3839, 0, -1, 1, Mac)!.Value;
        Assert.Equal((3838, 1), (back.X, back.Y));
        var small = new PointerMotion([new(Main with { W = 1280, H = 720 }, 700)]);
        Assert.Equal(0, small.Move(0, 0, 1, 0, Mac)!.Value.X);
        Assert.Equal(1, small.Move(0, 0, 1, 0, Mac)!.Value.X);
    }

    [Theory]
    [InlineData(3840)]
    [InlineData(2160)]
    [InlineData(5760)]
    [InlineData(65536)]
    [InlineData(50001)]
    public void EveryPixelRoundTrips(int size)
    {
        for (int i = 0; i < size; i++)
            Assert.Equal(i, (int)((long)PointerMotion.Normalize(i, size) * size / 65536));
    }
}

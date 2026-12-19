using DeusKVM.Companion.Core;
using Xunit;

namespace DeusKVM.Companion.Tests;

public sealed class TouchpadScrollTests
{
    private sealed class Device : ITouchpadDevice
    {
        public int LastError => 5;
        public int Starts;
        public List<(int X, int Y)> Frames { get; } = [];
        public List<bool> Closes { get; } = [];
        public bool Unsupported, RejectBegin, RejectMove;

        public bool Begin(int size)
        {
            Starts++;
            if (Unsupported) throw new EntryPointNotFoundException();
            Assert.Equal(TouchpadScroll.Size, size);
            return !RejectBegin;
        }
        public bool Move(int x, int y) { Frames.Add((x, y)); return !RejectMove; }
        public void Close(bool release) => Closes.Add(release);
    }

    [Fact]
    public async Task DirectionSettingsAndLossOfUserProfileReachTheAgent()
    {
        using var stream = new MemoryStream();
        var settings = new ScrollDirections(true, false);
        await DesktopPipe.Write(stream, new DesktopMessage("scroll-directions", Directions: settings), CancellationToken.None);
        await DesktopPipe.Write(stream, new DesktopMessage("scroll-directions"), CancellationToken.None);
        stream.Position = 0;
        Assert.Equal(settings, (await DesktopPipe.Read(stream, CancellationToken.None)).Directions);
        Assert.Null((await DesktopPipe.Read(stream, CancellationToken.None)).Directions);
    }

    [Theory]
    [InlineData(false, false, 1)]
    [InlineData(false, true, -1)]
    [InlineData(true, false, -1)]
    [InlineData(true, true, 1)]
    public void NativePansMatchWheelDirectionAcrossBothWindowsSettings(bool mouse, bool pad, int sign)
    {
        var directions = new ScrollDirections(mouse, pad);
        var motion = new ScrollMotion();
        var device = new Device();
        var scroll = new TouchpadScroll(device);
        var record = new InputEvent(InputRecord.TouchpadScroll, 1, 150, Wheel: 12, Pan: -7);
        var (wheel, pan) = motion.ForTouchpad(record, directions);
        Assert.Equal((12d * sign, -7d * sign), (wheel, pan));
        Assert.True(scroll.TryMove(wheel, pan, record.Captured, 15));
        var first = Assert.Single(device.Frames);
        Assert.Equal(sign, Math.Sign(first.X - TouchpadScroll.Size / 2));
        Assert.Equal(sign, Math.Sign(first.Y - TouchpadScroll.Size / 2));

        var reversed = record with { Wheel = -12, Pan = 7 };
        (wheel, pan) = motion.ForTouchpad(reversed, directions);
        Assert.True(scroll.TryMove(wheel, pan, 300, 30));
        Assert.Equal(-sign, Math.Sign(device.Frames[1].X - first.X));
        Assert.Equal(-sign, Math.Sign(device.Frames[1].Y - first.Y));
        // A rejected gesture must still have the original wheel payload.
        device.RejectMove = true;
        Assert.False(scroll.TryMove(wheel, pan, 450, 45));
        Assert.Equal((-12, 7), (reversed.Wheel, reversed.Pan));
        Assert.Equal((-32768d * sign, 0d), motion.ForTouchpad(record with { Wheel = short.MinValue, Pan = 0 }, directions));
    }

    [Fact]
    public void FractionalGestureTravelReachesTheCurveAndAFailedMoveFallsBackOnce()
    {
        var panel = new PointerDisplay(new("pc", 0, 0, 2000, 1200, 192, true), 508);
        var record = new InputEvent(InputRecord.TouchpadScroll, 1, 100, Wheel: 1, Pan: 0);
        var motion = new ScrollMotion();
        var directions = new ScrollDirections(true, false);
        var device = new Device();
        var pad = new TouchpadScroll(device);
        motion.Update(record, panel, 100);
        var (wheel, pan) = motion.ForTouchpad(record, directions);
        Assert.Equal((-0.5, 0d), (wheel, pan));
        Assert.True(pad.TryMove(wheel, pan, 100, 0));
        Assert.True(pad.TryMove(wheel, pan, 250, 15));
        Assert.InRange(device.Frames[0].Y - device.Frames[1].Y, 8, 9);
        device.RejectMove = true;
        var next = record with { Wheel = 12, Pan = -8 };
        (wheel, pan) = motion.ForTouchpad(next, directions);
        Assert.False(pad.TryMove(wheel, pan, 400, 30));
        Assert.Equal((6, -4), motion.ForWheel(next));
    }

    [Fact]
    public void OneGesturePreservesBothAxesAndReversalsAndEndsAtRest()
    {
        var device = new Device();
        var scroll = new TouchpadScroll(device);
        const int center = TouchpadScroll.Size / 2;
        Assert.True(scroll.TryMove(12, 0, 100, 0));
        var first = Assert.Single(device.Frames);
        Assert.Equal(center, first.X);
        Assert.True(first.Y > center);
        Assert.True(scroll.TryMove(0, 12, 250, 15));
        Assert.True(device.Frames[1].X < center);
        Assert.Equal(first.Y, device.Frames[1].Y);
        Assert.True(scroll.TryMove(0, -12, 400, 30));
        Assert.Equal(first, device.Frames[2]);
        Assert.Equal(1, device.Starts);
        Assert.Equal(3, scroll.Moves);
        Assert.True(scroll.Remaining(TouchpadScroll.IdleMs) > 0);
        Assert.Equal(0, scroll.Remaining(30 + TouchpadScroll.IdleMs));
        scroll.End();
        scroll.End();
        Assert.True(Assert.Single(device.Closes));
        Assert.False(scroll.Active);
    }

    [Fact]
    public void SlowStartsClearTheMeasuredThresholdOnlyOnce()
    {
        var device = new Device();
        var scroll = new TouchpadScroll(device);
        Assert.True(scroll.TryMove(1, 0, 0, 0));
        Assert.True(scroll.TryMove(1, 0, 150, 15));
        Assert.InRange(device.Frames[0].Y - TouchpadScroll.Size / 2, 301, 310);
        Assert.InRange(device.Frames[1].Y - device.Frames[0].Y, 16, 17);
        Assert.True(scroll.TryMove(-1, 0, 300, 30));
        Assert.Equal(device.Frames[0], device.Frames[2]);
    }

    [Fact]
    public void FreshAndIdleGesturesRecenterAndDesktopChangesDestroyContacts()
    {
        var device = new Device();
        var scroll = new TouchpadScroll(device);
        Assert.True(scroll.TryMove(1, 0, 0, 0));
        Assert.True(scroll.TryMove(1, 0, 2000, 200));
        Assert.Equal(2, device.Starts);
        Assert.Equal(device.Frames[0], device.Frames[1]);
        scroll.End(release: false);
        Assert.Equal(new[] { true, false }, device.Closes);
    }

    [Fact]
    public void SourceTimingSurvivesClockWrapAndBurstyDelivery()
    {
        var device = new Device();
        var scroll = new TouchpadScroll(device);
        Assert.True(scroll.TryMove(-6, 0, uint.MaxValue - 49, 0));
        Assert.True(scroll.TryMove(-6, 0, 50, 0));
        Assert.True(scroll.TryMove(-6, 0, 150, 60));
        var frames = device.Frames;
        Assert.InRange(Math.Abs(frames[0].Y - frames[1].Y - (frames[1].Y - frames[2].Y)), 0, 1);
        Assert.True(frames[2].Y < frames[1].Y);
    }

    [Fact]
    public void MissingApiStaysOnWheelsWithoutRepeatedExceptions()
    {
        var device = new Device { Unsupported = true };
        var scroll = new TouchpadScroll(device);
        Assert.False(scroll.TryMove(12, 12, 0, 1));
        Assert.False(scroll.TryMove(12, 12, 0, 10001));
        Assert.False(scroll.Active);
        Assert.Equal(1, device.Starts);
        Assert.Equal(2, scroll.Fallbacks);
        Assert.Equal(1, scroll.Errors);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void DeniedDeviceOrFrameFallsBackUntilRetry(bool begin)
    {
        var device = new Device { RejectBegin = begin, RejectMove = !begin };
        var scroll = new TouchpadScroll(device);
        Assert.False(scroll.TryMove(6, 0, 100, 1));
        Assert.False(scroll.Active);
        Assert.False(Assert.Single(device.Closes));
        Assert.Equal(0, scroll.Moves);
        device.RejectBegin = device.RejectMove = false;
        Assert.False(scroll.TryMove(6, 0, 200, 11));
        Assert.True(scroll.TryMove(6, 0, 20000, 2000));
        Assert.True(scroll.Active);
        Assert.Equal(2, device.Starts);
    }

    [Fact]
    public void LongCoastRepositionsWithoutLeavingDeviceOrReplayingAnExtremeRecord()
    {
        var device = new Device();
        var scroll = new TouchpadScroll(device);
        for (uint i = 0; i < 500; i++) Assert.True(scroll.TryMove(90, 0, i * 150, i * 15));
        Assert.True(device.Starts > 1);
        Assert.Equal(500, device.Frames.Count);
        Assert.All(device.Frames, frame => Assert.InRange(frame.Y, 0, TouchpadScroll.Size));
        Assert.False(scroll.TryMove(short.MinValue, short.MaxValue, 1, 7600));
        Assert.False(scroll.Active);
        Assert.Equal(500, device.Frames.Count);
    }
}

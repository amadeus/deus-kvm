using DeusKVM.Companion.Core;
using Xunit;

namespace DeusKVM.Companion.Tests;

public sealed class DesktopInputReadinessTests
{
    private static readonly InputDesktopAccess LockedDefault = new(true, true, false, SessionLockState.Locked);
    private static readonly InputDesktopAccess UnlockedDefault = new(true, true, false, SessionLockState.Unlocked);
    private static readonly InputDesktopAccess Winlogon = new(true, false, true, SessionLockState.Unknown);

    private static InputAdmission Input(byte type, long generation = 10, byte modifiers = 0) =>
        new(InputDisposition.Forward, new InputEvent(type, 1, 0, Dx: 1), false, generation, modifiers);

    [Fact]
    public void EntryAndContinuousMotionDoNotWaitForClipboardOrFillTheQueue()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0; var moves = 0;
        state.Begin(1, 10, () => acknowledged++);
        Assert.False(state.Complete(1, 10, UnlockedDefault, () => true));
        Assert.Equal(1, acknowledged);
        Assert.True(state.PointerReady);
        Assert.False(state.Ready);
        for (var i = 0; i < 1000; i++)
            Assert.True(state.SubmitInput(1, Input(InputRecord.Motion), UnlockedDefault, _ => moves++));
        Assert.Equal(1000, moves);
        Assert.Equal(0, state.Count);
        Assert.False(state.Complete(1, 10, UnlockedDefault, () => true));
        Assert.True(state.ClipboardInstalled(1, 10));
        Assert.True(state.Complete(1, 10, UnlockedDefault, () => true));
        Assert.Equal(1, acknowledged);
        Assert.Equal(1000, moves);
    }

    [Theory]
    [InlineData(InputRecord.Keyboard, 0)]
    [InlineData(InputRecord.Button, 0)]
    [InlineData(InputRecord.Consumer, 0)]
    [InlineData(InputRecord.Scroll, 0)]
    [InlineData(InputRecord.TouchpadScroll, 0)]
    [InlineData(InputRecord.PointScroll, 0)]
    [InlineData(InputRecord.Motion, 1)]
    public void MotionCannotOvertakeClipboardDependentInput(byte type, byte modifiers)
    {
        var state = new DesktopInputReadiness(); var order = new List<int>();
        state.Begin(1, 10, () => order.Add(1));
        Assert.False(state.Complete(1, 10, UnlockedDefault, () => true));
        Assert.True(state.SubmitInput(1, Input(type, modifiers: modifiers), UnlockedDefault, _ => order.Add(2)));
        Assert.True(state.SubmitInput(1, Input(InputRecord.Motion), UnlockedDefault, _ => order.Add(3)));
        Assert.Equal(new[] { 1 }, order);
        Assert.True(state.ClipboardInstalled(1, 10));
        Assert.True(state.Complete(1, 10, UnlockedDefault, () => true));
        Assert.Equal(new[] { 1, 2, 3 }, order);
    }

    [Fact]
    public void PendingDragCoalescesOnlyAdjacentMotionAndPreservesBothAxes()
    {
        var state = new DesktopInputReadiness(); var events = new List<InputEvent>();
        state.Begin(1, 10, () => { });
        Assert.False(state.Complete(1, 10, UnlockedDefault, () => true));
        void Queue(InputEvent record) => Assert.True(state.SubmitInput(1, Input(record.Type) with { Record = record },
            UnlockedDefault, next => events.Add(next.Record)));
        var button = new InputEvent(InputRecord.Button, 1, 0, Button: 1, Down: true);
        var motion = new InputEvent(InputRecord.Motion, 2, 0, Dx: 2, Dy: -3);
        Queue(button);
        for (var i = 0; i < 1000; i++) Queue(motion);
        Queue(button with { Down = false });
        Queue(motion);
        Assert.Equal(4, state.Count);
        Assert.Empty(events);
        Assert.True(state.ClipboardInstalled(1, 10));
        Assert.True(state.Complete(1, 10, UnlockedDefault, () => true));
        Assert.Equal(new[] { button, motion with { Dx = 2000, Dy = -3000 }, button with { Down = false }, motion }, events);
    }

    [Fact]
    public void DiscardAndTakeoverCannotAppendToOldMotion()
    {
        var state = new DesktopInputReadiness(); var moves = 0;
        state.Begin(1, 10);
        Assert.True(state.SubmitInput(1, Input(InputRecord.Motion), default, _ => Assert.Fail()));
        state.DiscardPending();
        Assert.True(state.SubmitInput(1, Input(InputRecord.Motion), default, _ => Assert.Fail()));
        Assert.Equal(1, state.Count);
        state.Begin(2, 11);
        Assert.True(state.SubmitInput(2, Input(InputRecord.Motion, 11), default, next => moves += next.Record.Dx));
        Assert.True(state.Complete(2, 11, Winlogon, () => true));
        Assert.Equal(1, moves);
    }

    [Fact]
    public void EarlyPlacementRequiresReleaseAndRevalidationAndCannotOutliveCapture()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0;
        state.Begin(1, 10, () => acknowledged++);
        Assert.False(state.Complete(1, 10, UnlockedDefault, () => false));
        Assert.False(state.Complete(1, 10, UnlockedDefault, () => true, () => false));
        Assert.False(state.PointerReady);
        Assert.Equal(0, acknowledged);
        Assert.False(state.Complete(1, 10, UnlockedDefault, () => true));
        Assert.Equal(1, acknowledged);
        var motion = Input(InputRecord.Motion);
        Assert.False(state.SubmitInput(2, motion, UnlockedDefault, _ => Assert.Fail()));
        Assert.False(state.SubmitInput(1, Input(InputRecord.Motion, 9), UnlockedDefault, _ => Assert.Fail()));
        Assert.True(state.SubmitInput(1, motion, default, _ => Assert.Fail()));
        state.Cancel();
        Assert.False(state.PointerReady);
        state.Begin(2, 11, () => acknowledged++);
        Assert.False(state.ClipboardInstalled(1, 10));
        Assert.False(state.Complete(2, 11, UnlockedDefault, () => true));
        Assert.Equal(2, acknowledged);
        state.Renew(2, 12);
        Assert.False(state.PointerReady);
        Assert.False(state.Complete(2, 12, UnlockedDefault, () => true));
        Assert.True(state.ClipboardInstalled(2, 12));
        Assert.True(state.Complete(2, 12, UnlockedDefault, () => true));
        Assert.Equal(2, acknowledged);
    }

    [Fact]
    public void LockedDefaultPlacesAndAcknowledgesWithoutClipboard()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0;
        state.Begin(1, 10, () => acknowledged++);
        Assert.True(state.Complete(1, 10, LockedDefault, () => true));
        Assert.True(state.ReadyWithoutClipboard);
        Assert.Equal(1, acknowledged);
        Assert.True(state.Complete(1, 10, LockedDefault, () => true));
        Assert.Equal(1, acknowledged);
    }

    [Fact]
    public void UnavailableAttachmentRetriesIntoWinlogonWithoutLosingEntry()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0;
        state.Begin(1, 10, () => acknowledged++);
        Assert.False(state.Complete(1, 10, default, () => throw new InvalidOperationException()));
        Assert.Equal(1, state.Count);
        Assert.True(state.Complete(1, 10, Winlogon, () => true));
        Assert.Equal(1, acknowledged);
    }

    [Fact]
    public void UnlockRequiresFreshClipboardBeforeInputOrRepeat()
    {
        var state = new DesktopInputReadiness(); var inputs = 0;
        state.Begin(1, 10);
        Assert.True(state.ClipboardInstalled(1, 10));
        Assert.True(state.Complete(1, 10, LockedDefault, () => true));
        Assert.True(state.NeedsRenewal(UnlockedDefault));
        state.Renew(1, 11);
        state.Submit(1, 11, () => inputs++);
        Assert.False(state.ClipboardInstalled(1, 10));
        Assert.False(state.Complete(1, 11, UnlockedDefault, () => true));
        Assert.False(state.Ready);
        Assert.Equal(0, inputs);
        Assert.True(state.ClipboardInstalled(1, 11));
        Assert.True(state.Complete(1, 11, UnlockedDefault, () => true));
        Assert.Equal(1, inputs);
    }

    [Fact]
    public void ClipboardHelperRestartPreservesOnlyUnacknowledgedEntry()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0; var paste = 0;
        state.Begin(1, 10, () => acknowledged++);
        state.Submit(1, 10, () => paste++);
        state.Renew(1, 11);
        Assert.Equal(1, state.Count);
        Assert.False(state.ClipboardInstalled(1, 10));
        Assert.True(state.ClipboardInstalled(1, 11));
        Assert.True(state.Complete(1, 11, UnlockedDefault, () => true));
        Assert.Equal(1, acknowledged); Assert.Equal(0, paste);
        state.Renew(1, 12);
        Assert.True(state.Complete(1, 12, Winlogon, () => true));
        Assert.Equal(1, acknowledged);
    }

    [Fact]
    public void TakeoverExitAndResetDoNotReviveCancelledEntry()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0;
        state.Begin(1, 10, () => acknowledged++);
        state.Begin(2, 11);
        Assert.False(state.Complete(1, 10, Winlogon, () => true));
        state.Renew(2, 12);
        Assert.True(state.Complete(2, 12, Winlogon, () => true));
        state.Begin(1, 13, () => acknowledged++); state.Cancel(); state.Renew(1, 14);
        Assert.True(state.Complete(1, 14, Winlogon, () => true));
        state.Begin(1, 15, () => acknowledged++); state.DiscardPending(); state.Renew(1, 16);
        Assert.True(state.Complete(1, 16, Winlogon, () => true));
        Assert.Equal(0, acknowledged);
    }

    [Fact]
    public void UnknownSessionAndOtherDesktopDoNotGrantBypass()
    {
        var state = new DesktopInputReadiness(); state.Begin(1, 10); state.ClipboardInstalled(1, 10);
        Assert.False(state.Complete(1, 10, new(true, true, false, SessionLockState.Unknown), () => true));
        Assert.False(state.Complete(1, 10, new(true, false, false, SessionLockState.Unlocked), () => true));
        Assert.True(state.Complete(1, 10, UnlockedDefault, () => true));
    }

    [Fact]
    public void AttachmentFailureDuringDrainRetriesEntryOnce()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0;
        state.Begin(1, 10, () => acknowledged++);
        Assert.False(state.Complete(1, 10, Winlogon, () => true, () => false));
        Assert.False(state.Ready); Assert.Equal(1, state.Count);
        Assert.True(state.Complete(1, 10, Winlogon, () => true, () => true));
        Assert.Equal(1, acknowledged);
    }

    [Fact]
    public void UnlockBetweenQueuedActionsStopsOldDrain()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0; var paste = 0;
        state.Begin(1, 10, () => acknowledged++); state.Submit(1, 10, () => paste++);
        var checkedActions = 0;
        Assert.False(state.Complete(1, 10, LockedDefault, () => true, () =>
        {
            if (++checkedActions == 1) return true;
            Assert.True(state.NeedsRenewal(UnlockedDefault));
            state.Renew(1, 11); return false;
        }));
        Assert.Equal(1, acknowledged); Assert.Equal(0, paste);
        Assert.False(state.Ready); Assert.Equal(11, state.Generation);
    }

    [Fact]
    public void FailedEntryAfterSecureGrantStillRequiresFreshClipboardOnUnlock()
    {
        var state = new DesktopInputReadiness(); var acknowledged = 0;
        state.Begin(1, 10, () => acknowledged++); state.ClipboardInstalled(1, 10);
        Assert.False(state.Complete(1, 10, LockedDefault, () => true, () => false));
        Assert.False(state.Ready);
        Assert.True(state.NeedsRenewal(UnlockedDefault));
        state.Renew(1, 11);
        Assert.False(state.ClipboardInstalled(1, 10));
        Assert.False(state.Complete(1, 11, UnlockedDefault, () => true));
        Assert.Equal(0, acknowledged);
        state.ClipboardInstalled(1, 11);
        Assert.True(state.Complete(1, 11, UnlockedDefault, () => true));
        Assert.Equal(1, acknowledged);
    }
}

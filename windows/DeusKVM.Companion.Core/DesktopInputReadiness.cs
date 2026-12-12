namespace DeusKVM.Companion.Core;

public enum SessionLockState { Unknown, Locked, Unlocked }
public readonly record struct InputDesktopAccess(bool Attached, bool Default, bool Winlogon, SessionLockState Session)
{
    public bool Secure => Attached && (Winlogon || Session == SessionLockState.Locked);
    public bool Clipboard => Attached && Default && Session == SessionLockState.Unlocked;
}
public enum InputReadinessReason { DesktopUnavailable, SessionUnavailable, ClipboardPending, Secure, Clipboard, ReleasePending }

/// <summary>
/// The input agent's readiness barrier. A secure desktop needs no user clipboard; an unlocked
/// Default desktop allows fresh entry and leading pointer motion while the controller's
/// clipboard is prepared. Everything from the first other input onward waits in order.
/// </summary>
public sealed class DesktopInputReadiness
{
    private readonly OwnershipWork work = new();
    private Action? entry;
    private sealed class Motion(InputAdmission input)
    {
        public InputAdmission Input = input;
        public bool Append(InputEvent next)
        {
            var previous = Input.Record;
            var dx = (long)previous.Dx + next.Dx;
            var dy = (long)previous.Dy + next.Dy;
            if (dx is < int.MinValue or > int.MaxValue || dy is < int.MinValue or > int.MaxValue) return false;
            Input = Input with { Record = next with { Dx = (int)dx, Dy = (int)dy } };
            return true;
        }
    }
    private Motion? tail;
    private bool clipboardInstalled;
    private bool freshEntry;
    public long Source => work.Source;
    public long Generation => work.Generation;
    public int Count => work.Count + (entry is null ? 0 : 1);
    public bool Ready => work.Ready;
    public bool PointerReady => Ready || (freshEntry && Count == 0 && Reason == InputReadinessReason.ClipboardPending);
    public bool ReadyWithoutClipboard { get; private set; }
    public InputReadinessReason Reason { get; private set; } = InputReadinessReason.DesktopUnavailable;
    public bool Current(long source, long generation) => work.Current(source, generation);

    public void Begin(long source, long generation, Action? placement = null)
    {
        work.Begin(source, generation); clipboardInstalled = ReadyWithoutClipboard = false;
        Reason = InputReadinessReason.DesktopUnavailable;
        tail = null; entry = placement;
        freshEntry = placement is not null;
    }
    public void Renew(long source, long generation)
    {
        // Recovery and unlock still require the full grant, even if placement needs a retry.
        Begin(source, generation, Source == source ? entry : null);
        freshEntry = false;
    }
    public bool ClipboardInstalled(long source, long generation)
    {
        if (!Current(source, generation)) return false;
        clipboardInstalled = true;
        return true;
    }
    public bool Submit(long source, long generation, Action action)
    {
        tail = null;
        return work.Submit(source, generation, action);
    }

    public bool SubmitInput(long source, InputAdmission input, InputDesktopAccess access, Action<InputAdmission> deliver)
    {
        if (!Current(source, input.Generation)) return false;
        var motion = input.Record.IsMotion && input.RestoreModifiers == 0;
        if (Ready || (motion && PointerReady && access.Clipboard))
        {
            deliver(input);
            return true;
        }
        // During a drag, a high-polling mouse can fill the entire queue before the
        // clipboard arrives. Only combine contiguous deltas behind the same barrier.
        if (!motion) return Submit(source, input.Generation, () => deliver(input));
        if (tail is not null && tail.Append(input.Record)) return true;
        var batch = new Motion(input);
        if (!work.Submit(source, input.Generation, () => deliver(batch.Input))) return false;
        tail = batch;
        return true;
    }

    /// <summary>Called before native input, and when the attached desktop changes.</summary>
    public bool NeedsRenewal(InputDesktopAccess access)
    {
        if (access.Secure) { if (Ready) ReadyWithoutClipboard = true; return false; }
        // A failed native callback can make the queue pending again after a secure grant. Its
        // unlock obligation still exists, even though the entry has not been acknowledged yet.
        return access.Attached && ReadyWithoutClipboard;
    }

    public bool Complete(long source, long generation, InputDesktopAccess access, Func<bool> prepare, Func<bool>? beforeAction = null)
    {
        if (!Current(source, generation)) return false;
        if (Ready) return true;
        Reason = !access.Attached ? InputReadinessReason.DesktopUnavailable
            : access.Secure ? InputReadinessReason.Secure
            : !access.Clipboard ? InputReadinessReason.SessionUnavailable
            : !clipboardInstalled ? InputReadinessReason.ClipboardPending : InputReadinessReason.Clipboard;
        if (Reason == InputReadinessReason.ClipboardPending)
        {
            if (!freshEntry || entry is null) return false;
        }
        else if (Reason is not (InputReadinessReason.Secure or InputReadinessReason.Clipboard)) return false;
        if (!prepare()) { Reason = InputReadinessReason.ReleasePending; return false; }
        ReadyWithoutClipboard = Reason == InputReadinessReason.Secure;
        if (entry is not null)
        {
            if (beforeAction is not null && !beforeAction()) return false;
            if (!Current(source, generation) || entry is not { } place) return false;
            entry = null;
            place();
        }
        if (Reason == InputReadinessReason.ClipboardPending) return false;
        tail = null;
        return work.Complete(source, generation, beforeAction);
    }

    public void DiscardPending() { tail = null; entry = null; freshEntry = false; work.DiscardPending(); }
    public void Cancel() { tail = null; entry = null; freshEntry = clipboardInstalled = ReadyWithoutClipboard = false; work.Cancel(); }
}

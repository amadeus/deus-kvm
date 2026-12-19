using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Threading.Channels;
using DeusKVM.Companion.Core;
using Microsoft.Win32.SafeHandles;

namespace DeusKVM.Companion;

/// <summary>
/// The service's single SYSTEM agent in the console session. Every enabled Mac has a stream;
/// one arbitration gate orders ownership, held-input release, clipboard readiness and injection.
/// The window thread owns surfaces; windowless input/desktop threads attach to the active desktop.
/// </summary>
internal sealed class SessionAgent : ApplicationContext
{
    private sealed class Source(long id, long stream)
    {
        public long Id { get; } = id;
        public long Stream { get; } = stream;
        public EdgeConfiguration? Config { get; set; }
        public byte? Switch { get; set; }
        public ulong Capture { get; set; }
        public NetworkInputClient? Network { get; set; }
        public InputOfferState Offers { get; } = new();
        public string NetworkStatus { get; set; } = "no offer";
        public InputDeliveryHealth Delivery { get; } = new();
    }
    private readonly NamedPipeClientStream pipe;
    private readonly CancellationTokenSource shutdown = new();
    private readonly Channel<DesktopMessage> output = Channel.CreateBounded<DesktopMessage>(256);
    private readonly System.Windows.Forms.Timer timer = new() { Interval = 1000 };
    private readonly System.Threading.Timer watchdog;
    private readonly System.Threading.Timer scrollIdle;
    private readonly TouchpadScroll touchpad = new(new SyntheticTouchpad());
    private readonly ScrollMotion scroll = new();
    private ScrollDirections? directions;
    private readonly RawWindow window;
    private readonly CursorHider cursor = new();
    private readonly InputDesktopThread desktopOps = new();
    private readonly int parent;
    private SynchronizationContext? context;
    private readonly object gate = new();
    private readonly Dictionary<long, Source> sources = [];
    private InputOwnership ownership = new();
    private readonly DesktopInputReadiness work = new();
    private readonly KeyboardState keyboard = new();
    private readonly ConsumerState media = new();
    private readonly KeyRepeater repeater;
    private readonly MouseButtonState buttons = new();
    private PointerMotion pointer = new([]);
    private PointerDisplay[] panels = [];
    private long nextPanelCheck;
    private int pointerGain, absoluteMoves, targetMisses;
    private double lastScrollGain;
    private int repeatSerial;
    private bool releasePending, started, seeded;
    private long pendingSince;
    private SessionLockState sessionLock;
    private bool sessionNotifications;
    private string? lastReadiness;
    private MonitorInfo[] monitors = [];
    private byte blind = 4;
    private readonly DiagnosticHistory history = new();
    private long lastLeave, firstLeave, lastLeaveGeneration;
    private long deliveringSince, lastHealth, lastRejection;
    private readonly InputArrivalStats arrivals = new();
    private readonly LatencySamples latency = new();
    private int selectedMotion, otherMotion, heldMotion, clippedMotion, leaveRequests, rejectedLeaves;
    private readonly List<KeyAction> owedReleases = [];

    public SessionAgent(string name, int parent)
    {
        this.parent = parent;
        watchdog = new System.Threading.Timer(_ => CheckDelivery(), null, 1000, 1000);
        scrollIdle = new System.Threading.Timer(_ =>
        {
            lock (gate) if (touchpad.Active) OnDesktop(EndIdleScroll);
        }, null, Timeout.Infinite, Timeout.Infinite);
        pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous);
        repeater = new KeyRepeater(Repeat);
        window = new RawWindow(this);
        timer.Tick += (_, _) => Refresh();
        Application.Idle += Start;
    }
    private async void Start(object? sender, EventArgs args)
    {
        if (started) return;
        started = true; Application.Idle -= Start;
        try
        {
            await pipe.ConnectAsync(10000, shutdown.Token);
            if (!GetNamedPipeServerProcessId(pipe.SafePipeHandle, out var pid) || pid != parent)
                throw new InvalidDataException("Unexpected agent pipe server");
            var post = context = SynchronizationContext.Current ?? new WindowsFormsSynchronizationContext();
            sessionNotifications = WTSRegisterSessionNotification(window.Handle, 0);
            if (!DesktopNative.RegisterRawInputDevices([new() { Page = 1, Usage = 2, Flags = 0x2100, Target = window.Handle }],
                1, (uint)Marshal.SizeOf<DesktopNative.RawDevice>())) throw new Win32Exception(Marshal.GetLastWin32Error());
            Refresh(); timer.Start();
            await Task.Run(() => DesktopPipe.Pump(pipe, output.Reader, message => post.Post(_ => Handle(message), null), shutdown.Token)).ConfigureAwait(false);
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or Win32Exception or System.Text.Json.JsonException) { }
        finally { Environment.Exit(0); }
    }
    private void Send(DesktopMessage message)
    {
        if (!output.Writer.TryWrite(message)) pipe.Dispose();
    }
    private void OnDesktop(Action action)
    {
        desktopOps.Post(() =>
        {
            lock (gate)
            {
                Interlocked.Exchange(ref deliveringSince, RuntimeCompat.TickCount64);
                try { action(); }
                finally { Interlocked.Exchange(ref deliveringSince, 0); }
            }
        });
    }
    private void Note(string line) => context?.Post(_ => history.Add(line), null);
    private bool Current(Source source) => sources.TryGetValue(source.Id, out var current) && ReferenceEquals(source, current);
    private Source? Owner => ownership.Owner is { } id ? sources.GetValueOrDefault(id) : null;

    // Independent of the window loop: a control callback may itself be waiting for the input gate.
    private void CheckDelivery()
    {
        var since = Interlocked.Read(ref deliveringSince);
        if (since == 0 || RuntimeCompat.TickCount64 - since <= 5000) return;
        EdgeDiagnostics.Write("session agent: input delivery stuck for 5 s; restarting");
        Environment.Exit(3);
    }

    private void Refresh()
    {
        // Only the window thread refreshes displays. Never read panel metadata under
        // the input lock. Recheck periodically for panel swaps with identical bounds.
        var next = DesktopNative.Monitors();
        var changed = next.Length > 0 && !next.SequenceEqual(monitors);
        var snapshot = next.Length > 0 && (changed || RuntimeCompat.TickCount64 >= nextPanelCheck)
            ? next.Select(DisplayPanel.Read).ToArray() : null;
        if (!Monitor.TryEnter(gate)) return;
        try
        {
            var desktop = DesktopNative.DesktopState();
            sessionLock = SessionLock.Read(ProcessIdentity.Session);
            // Also recover if the bounded desktop queue was full at idle timeout.
            if (touchpad.Active && touchpad.Remaining(RuntimeCompat.TickCount64) == 0) OnDesktop(EndIdleScroll);
            blind = desktop.Blind;
            if (snapshot is not null)
            {
                nextPanelCheck = RuntimeCompat.TickCount64 + 30000;
                if (!snapshot.SequenceEqual(panels))
                {
                    panels = snapshot;
                    pointer = new PointerMotion(panels);
                    scroll.Reset();
                    var layout = string.Join(", ", panels.Select(p => $"{p.Monitor.W}x{p.Monitor.H} dpi={p.Monitor.Dpi} panelMm={p.LongSideMm}"));
                    ThreadPool.QueueUserWorkItem(_ => EdgeDiagnostics.Write($"pointer displays: {layout}"));
                }
            }
            if (changed)
            {
                monitors = next;
                Send(new DesktopMessage("screens", Monitors: monitors));
            }
            if (Owner is { } selected && ownership.IsRemote(selected.Id, selected.Stream))
            {
                if (!work.Ready && pendingSince != 0 && RuntimeCompat.TickCount64 - pendingSince > 5000)
                    FailSource(selected, $"Input preparation timed out ({work.Reason}, session={sessionLock})");
                else ScheduleReadiness(selected.Id, ownership.Generation);
            }
            if (RuntimeCompat.TickCount64 - lastHealth >= 10000)
            {
                lastHealth = RuntimeCompat.TickCount64;
                if (arrivals.Received > 0 || leaveRequests + rejectedLeaves > 0)
                {
                    var line = $"input 10s: sources={sources.Count} owner={ownership.Owner} {arrivals.Summary} latency=[{latency.Take()}] " +
                        $"pointerGain={pointerGain} absolute={absoluteMoves} misses={targetMisses} " +
                        $"scrollGain={lastScrollGain:F4} {touchpad.TakeSummary()} " +
                        $"edge selected={selectedMotion} other={otherMotion} held={heldMotion} clipped={clippedMotion} leave={leaveRequests} rejected={rejectedLeaves}";
                    history.Add(line); ThreadPool.QueueUserWorkItem(_ => EdgeDiagnostics.Write(line));
                    lastScrollGain = 0;
                    arrivals.Reset(); absoluteMoves = targetMisses = 0; selectedMotion = otherMotion = heldMotion = clippedMotion = leaveRequests = rejectedLeaves = 0;
                }
            }
            if (blind != 0) cursor.Reveal(); else cursor.Follow(desktop.Desktop);
            Send(new DesktopMessage("state", Blind: desktop.Blind, Desktop: desktop.Desktop, MousePresent: true,
                Detail: desktop.Blind == 0 ? "Windows edge return ready" : "Input desktop unavailable; use the Mac hotkey"));
        }
        finally { Monitor.Exit(gate); }
    }

    private void Handle(DesktopMessage message)
    {
        lock (gate)
        {
            if (message.Kind == "generation")
            {
                if (!seeded) { ownership = new InputOwnership(message.Ownership); seeded = true; }
                return;
            }
            if (!seeded) return;
            if (message.Kind == "scroll-directions")
            {
                directions = message.Directions;
                var detail = directions is { } current
                    ? $"scroll reversal: wheel={current.WheelReversed} touchpad={current.TouchpadReversed}"
                    : "scroll direction unavailable, using wheels";
                ThreadPool.QueueUserWorkItem(_ => EdgeDiagnostics.Write(detail));
                return;
            }
            if (message.Kind == "source")
            {
                if (sources.TryGetValue(message.Source, out var old) && old.Stream == message.Stream) return;
                if (old is not null) Remove(old);
                sources[message.Source] = new Source(message.Source, message.Stream);
                ownership.Connect(message.Source, message.Stream);
                return;
            }
            if (message.Kind == "clipboard-ready")
            {
                if (message.Ok && work.ClipboardInstalled(message.Source, message.Ownership))
                    ScheduleReadiness(message.Source, message.Ownership);
                return;
            }
            if (message.Kind == "clipboard-lost")
            {
                if (Owner is { } selected && ownership.IsRemote(selected.Id, selected.Stream))
                { ownership.Renew(); BeginOwner(selected, renew: true); }
                return;
            }
            if (!sources.TryGetValue(message.Source, out var source) || source.Stream != message.Stream) return;
            switch (message.Kind)
            {
                case "remove": Remove(source); break;
                case "config":
                    if (Owner == source && source.Config != message.Config) { pointer.Reset(); scroll.Reset(); }
                    source.Config = message.Config is { Edge: < 4 } ? message.Config : null;
                    break;
                case "input-offer": StartNetwork(source, message.Report); break;
                case "enter":
                    if (source.Config?.Edge != message.Edge || message.Capture == 0) { Ack(source, message, false); break; }
                    source.Switch = message.SwitchId; source.Capture = message.Capture;
                    ownership.Enter(source.Id, source.Stream, message.SwitchId, message.Capture);
                    BeginOwner(source, () => Place(source, message));
                    break;
                case "resume":
                    if (source.Config?.Edge != message.Edge || message.Capture == 0) break;
                    if (ownership.Resume(source.Id, source.Stream, message.SwitchId, message.Capture))
                    { source.Switch = message.SwitchId; source.Capture = message.Capture; }
                    break;
                case "exit":
                    var wasOwner = ownership.Owner == source.Id;
                    if (!ownership.Exit(source.Id, source.Stream, message.SwitchId, message.Capture)) break;
                    source.Switch = null; source.Capture = 0;
                    if (wasOwner)
                    {
                        work.Cancel(); pendingSince = 0; releasePending = true; repeater.Stop();
                        var exitGeneration = ownership.Generation;
                        OnDesktop(() => { lock (gate) { if (ownership.Generation == exitGeneration && InputDesktop.Attach()) ReleaseHeld(); } });
                        if (blind == 0) cursor.Hide(userHides: message.Ok);
                    }
                    break;
                case "report-request":
                    Send(new DesktopMessage("report", Epoch: message.Epoch, Source: source.Id, Stream: source.Stream,
                        Report: $"session agent: sources={sources.Count} owner={ownership.Owner} generation={ownership.Generation} pending={work.Count}\n" + string.Join("\n", history.Lines())));
                    break;
            }
        }
    }

    private void BeginOwner(Source source, Action? placement = null, bool renew = false)
    {
        pointer.Reset();
        if (renew) work.Renew(source.Id, ownership.Generation);
        else work.Begin(source.Id, ownership.Generation, placement);
        releasePending = true; repeater.Stop();
        pendingSince = RuntimeCompat.TickCount64; lastLeave = 0;
        foreach (var item in sources.Values)
            item.Network?.SetOwner(item.Capture, ownership.Generation, item.Id == source.Id);
        Send(new DesktopMessage("ownership", Source: source.Id, Stream: source.Stream, Ownership: ownership.Generation, Capture: source.Capture));
        var generation = ownership.Generation;
        // Release the previous controller promptly; clipboard fetches never keep its keys held.
        OnDesktop(() => { lock (gate) { if (ownership.Generation == generation && InputDesktop.Attach()) ReleaseHeld(); } });
        ScheduleReadiness(source.Id, generation);
        context?.Post(_ => cursor.Reveal(), null);
    }
    private void EndOwner()
    {
        work.Begin(0, ownership.Generation); pendingSince = 0; releasePending = true; repeater.Stop();
        var generation = ownership.Generation;
        foreach (var item in sources.Values) item.Network?.SetOwner(item.Capture, generation, false);
        Send(new DesktopMessage("ownership", Ownership: generation));
        OnDesktop(() => { lock (gate) { if (ownership.Generation == generation && InputDesktop.Attach()) ReleaseHeld(); } });
    }
    private void ScheduleReadiness(long source, long generation) => OnDesktop(() => Complete(source, generation));

    private InputDesktopAccess ReadAccess(bool refreshSession = false)
    {
        var attached = InputDesktop.Attach();
        var desktop = attached ? InputDesktop.Current : null;
        var isDefault = string.Equals(desktop, "Default", StringComparison.OrdinalIgnoreCase);
        if (refreshSession || !work.PointerReady || work.ReadyWithoutClipboard || !isDefault || sessionLock != SessionLockState.Unlocked)
            sessionLock = SessionLock.Read(ProcessIdentity.Session);
        return new InputDesktopAccess(attached, isDefault,
            string.Equals(desktop, "Winlogon", StringComparison.OrdinalIgnoreCase), sessionLock);
    }

    // Rechecked for every queued action and key repeat, not only the stream's first input.
    private bool ReadyForInput(Source source, InputDesktopAccess access)
    {
        if (!access.Attached) return false;
        if (work.NeedsRenewal(access))
        { ownership.Renew(); BeginOwner(source, renew: true); return false; }
        return access.Clipboard || access.Secure;
    }

    private void Complete(long source, long generation)
    {
        lock (gate)
        {
            if (!work.Current(source, generation) || Owner is not { } selected || selected.Id != source ||
                !ownership.IsRemote(source, selected.Stream)) return;
            var access = ReadAccess(refreshSession: true);
            if (work.NeedsRenewal(access))
            { ownership.Renew(); BeginOwner(selected, renew: true); return; }
            if (work.Complete(source, generation, access, () => !releasePending || ReleaseHeld(),
                () => ReadyForInput(selected, ReadAccess(refreshSession: true)))) pendingSince = 0;
            var detail = $"readiness source={source} generation={generation} capture={selected.Capture} " +
                $"desktop={(access.Attached ? InputDesktop.Current : "unavailable")} session={access.Session} reason={work.Reason} " +
                $"pointerReady={work.PointerReady} ready={work.Ready} pending={work.Count}";
            if (lastReadiness != detail)
            { lastReadiness = detail; Note(detail); ThreadPool.QueueUserWorkItem(_ => EdgeDiagnostics.Write(detail)); }
        }
    }
    private void Place(Source source, DesktopMessage message)
    {
        if (!Current(source) || ownership.Owner != source.Id || source.Capture != message.Capture) return;
        var monitor = monitors.FirstOrDefault(item => item.Id == source.Config?.Monitor);
        if (monitor is null) { Ack(source, message, false); return; }
        var point = message.Center ? monitor.Center : monitor.Entry(message.Edge, message.Fraction);
        var position = new DesktopNative.Point();
        var ok = DesktopNative.SetCursorPos(point.X, point.Y) && DesktopNative.GetCursorPos(out position) &&
            Math.Abs(point.X - position.X) <= 1 && Math.Abs(point.Y - position.Y) <= 1;
        Ack(source, message, ok, position);
    }
    private void Ack(Source source, DesktopMessage message, bool ok, DesktopNative.Point position = default) =>
        Send(new DesktopMessage("ack", SwitchId: message.SwitchId, Capture: message.Capture, Ok: ok,
            X: position.X, Y: position.Y, Blind: ok ? blind : (byte)4, Source: source.Id, Stream: source.Stream, Ownership: ownership.Generation));

    private void StartNetwork(Source source, string? json)
    {
        FileNetworkOffer? offer = null;
        try { if (json is not null) offer = System.Text.Json.JsonSerializer.Deserialize<FileNetworkOffer>(json, FileClipboardOffer.WireJson); }
        catch (System.Text.Json.JsonException) { }
        if (offer is not { Valid: true } || context is not { } post) return;
        var change = source.Offers.Receive(offer, source.Switch is not null);
        if (change == InputOfferChange.Unchanged) return;
        if (change == InputOfferChange.Reconnect)
        {
            FailSource(source, "Input listener changed during capture; reconnecting for a fresh local session");
            return;
        }
        StopNetwork(source);
        NetworkInputClient? client = null;
        client = new NetworkInputClient(offer, record =>
        {
            lock (gate)
            {
                if (!Current(source) || !ReferenceEquals(source.Network, client)) return false;
                Interlocked.Exchange(ref deliveringSince, RuntimeCompat.TickCount64);
                try { return Deliver(source, record); }
                finally { Interlocked.Exchange(ref deliveringSince, 0); }
            }
        },
            text => post.Post(_ =>
            {
                lock (gate)
                {
                    if (!Current(source) || !ReferenceEquals(source.Network, client)) return;
                    source.NetworkStatus = text;
                    if (text.StartsWith("closed", StringComparison.Ordinal)) FailSource(source, "Input stream disconnected");
                }
            }, null));
        source.Network = client;
    }
    private void StopNetwork(Source source)
    {
        source.Network?.Dispose(); source.Network = null;
    }
    private void Remove(Source source)
    {
        StopNetwork(source);
        var wasOwner = ownership.Owner == source.Id;
        ownership.Disconnect(source.Id, source.Stream); sources.Remove(source.Id);
        if (wasOwner) EndOwner();
    }
    private void FailSource(Source source, string reason)
    {
        var detail = $"input failed source={source.Id} generation={ownership.Generation} capture={source.Capture}: {reason}";
        Note(detail); ThreadPool.QueueUserWorkItem(_ => EdgeDiagnostics.Write(detail));
        Send(new DesktopMessage("input-failed", Source: source.Id, Stream: source.Stream, Detail: reason));
        Remove(source);
    }

    // Called on an attached stream thread with gate held; control/ready callbacks use the same gate.
    private bool Deliver(Source source, InputEvent record)
    {
        // Cleanup is a protocol operation even when the native desktop is unavailable.
        // Remember it now, stop repeat immediately and retry on idle heartbeats.
        var attached = InputDesktop.Attach();
        if (record.Type == InputRecord.Ping)
        {
            if (!attached || (releasePending && !ReleaseHeld())) return false;
            return source.Delivery.Probe();
        }
        if (!attached && record.Type != InputRecord.Reset)
        {
            if (ownership.Owner == source.Id && record.Capture == source.Capture)
            { releasePending = true; repeater.Stop(); }
            return false;
        }
        arrivals.Observe(DesktopNative.Milliseconds());
        var admission = ownership.Observe(source.Id, source.Stream, record);
        if (admission.OwnershipChanged) BeginOwner(source);
        if (admission.Disposition == InputDisposition.Reset)
        {
            // Clear queued presses/placement from before cleanup. EXIT still owns mode changes.
            pointer.Reset(); work.DiscardPending(); repeater.Stop(); releasePending = true;
            return attached && ReleaseHeld();
        }
        if (admission.Disposition != InputDisposition.Forward) { arrivals.Discarded++; return true; }
        // Revoke a lock-screen readiness grant before the first input reaches the unlocked desktop.
        var access = ReadAccess();
        if (!ReadyForInput(source, access))
        {
            if (work.Ready) { releasePending = true; repeater.Stop(); return false; }
            // Unlock can renew the generation during the access check.
            admission = admission with { Generation = ownership.Generation };
        }
        if (!work.SubmitInput(source.Id, admission, access,
            next => source.Delivery.Observe(Inject(source, next.Record, next.RestoreModifiers))))
        { FailSource(source, "Input preparation queue exceeded its limit"); return false; }
        return source.Delivery.Healthy;
    }
    private bool Inject(Source source, InputEvent record, byte restoreModifiers)
    {
        var arrived = Stopwatch.GetTimestamp();
        if (releasePending && !ReleaseHeld()) { arrivals.Discarded++; return false; }
        if (touchpad.Active && (record.IsKeyboard || record.IsButton || restoreModifiers != 0)) EndScroll();
        var ok = true;
        if (restoreModifiers != 0)
            ok &= ApplyKeys(keyboard.Apply(restoreModifiers, []));
        if (record.IsKeyboard) { ok &= ApplyKeys(keyboard.Apply(record.Modifiers, record.Keys ?? [])); ArmRepeat(); }
        else if (record.IsConsumer) ok &= ApplyKeys(media.Apply(record.Usage));
        else if (record.IsScroll) ok &= InjectScroll(record, source.Config?.ScrollPointsPerInch);
        else if (record.IsButton)
        {
            ok &= buttons.Apply(record.Button, record.Down, DesktopNative.InjectButton);
        }
        else if (record.IsMotion)
        {
            ok &= InjectMotion(source.Config?.MacPointsPerInch, record.Dx, record.Dy, out var target);
            if (ok) ObserveMotion(source, record.Dx, record.Dy, target);
        }
        if (ok) arrivals.Injected++;
        else { arrivals.Discarded++; releasePending = true; repeater.Stop(); }
        latency.Add(LatencySamples.Micros(Stopwatch.GetTimestamp() - arrived));
        return ok;
    }
    private bool ApplyKeys(IEnumerable<KeyAction> actions)
    {
        var ok = true;
        foreach (var action in actions)
        {
            if (action.Kind == KeyActionKind.Sas && Owner is { } source)
                Send(new DesktopMessage("sas", Source: source.Id, Stream: source.Stream, Ownership: ownership.Generation));
            else if (action.Kind != KeyActionKind.Sas && !DesktopNative.InjectKey(action.Key, action.Kind == KeyActionKind.Release))
            {
                // Apply already removed this key from its held set. Retain the failed up.
                if (action.Kind == KeyActionKind.Release) owedReleases.Add(action);
                ok = false;
            }
        }
        return ok;
    }
    private bool ReleaseHeld()
    {
        EndScroll();
        scroll.Reset();
        owedReleases.AddRange(keyboard.ReleaseAll()); owedReleases.AddRange(media.ReleaseAll());
        ArmRepeat();
        var retry = owedReleases.ToArray(); owedReleases.Clear();
        var ok = ApplyKeys(retry);
        ok &= buttons.ReleaseAll(DesktopNative.InjectButton);
        releasePending = !ok;
        return ok;
    }
    private bool CanUseTouchpad => sessionLock == SessionLockState.Unlocked &&
        string.Equals(InputDesktop.Current, "Default", StringComparison.OrdinalIgnoreCase);

    private bool InjectScroll(InputEvent record, double? density)
    {
        var display = record.IsPointScroll && density.HasValue && DesktopNative.GetCursorPos(out var point)
            ? pointer.At(point.X, point.Y) : null;
        scroll.Update(record, display, density);
        if (record.IsPointScroll) lastScrollGain = scroll.Gain;
        if (record.Type == InputRecord.TouchpadScroll && directions is { } current && CanUseTouchpad && !keyboard.AnyHeld &&
            DesktopNative.GetAsyncKeyState(0x11) >= 0 && DesktopNative.GetAsyncKeyState(0x10) >= 0)
        {
            var active = touchpad.Active;
            var (wheel, pan) = scroll.ForTouchpad(record, current);
            if (touchpad.TryMove(wheel, pan, record.Captured, RuntimeCompat.TickCount64))
            {
                if (!active) scrollIdle.Change(TouchpadScroll.IdleMs, Timeout.Infinite);
                return true;
            }
        }
        EndScroll();
        var fallback = scroll.ForWheel(record);
        return DesktopNative.InjectWheel(fallback.Wheel, fallback.Pan);
    }

    private void EndIdleScroll()
    {
        if (!touchpad.Active) return;
        var delay = touchpad.Remaining(RuntimeCompat.TickCount64);
        if (delay > 0) scrollIdle.Change(delay, Timeout.Infinite);
        else touchpad.End(InputDesktop.Attach() && CanUseTouchpad);
    }

    private void EndScroll()
    {
        if (!touchpad.Active) return;
        scrollIdle.Change(Timeout.Infinite, Timeout.Infinite);
        touchpad.End(CanUseTouchpad);
    }

    private void ArmRepeat()
    {
        if (keyboard.RepeatSerial == repeatSerial) return;
        repeatSerial = keyboard.RepeatSerial;
        if (keyboard.Repeating is not { } key) { repeater.Stop(); return; }
        var (delay, period) = DesktopNative.KeyRepeat();
        repeater.Start(key, repeatSerial, delay, period);
    }
    private void Repeat(KeyStroke key, int serial)
    {
        lock (gate)
        {
            if (!work.Ready || releasePending || serial != repeatSerial || keyboard.Repeating != key || Owner is not { } source) return;
            Interlocked.Exchange(ref deliveringSince, RuntimeCompat.TickCount64);
            try
            {
                if (!ReadyForInput(source, ReadAccess())) return;
                var ok = DesktopNative.InjectKey(key, false);
                source.Delivery.Observe(ok);
                if (!ok) { releasePending = true; repeater.Stop(); }
            }
            finally { Interlocked.Exchange(ref deliveringSince, 0); }
        }
    }
    private bool InjectMotion(double? density, int dx, int dy, out PointerTarget? target)
    {
        target = null;
        // Keep relative input on secure desktops, in confined apps, and when a
        // display change has made the cached virtual bounds unsafe to use.
        if (density.HasValue && sessionLock == SessionLockState.Unlocked &&
            string.Equals(InputDesktop.Current, "Default", StringComparison.OrdinalIgnoreCase) &&
            DesktopNative.GetClipCursor(out var clip) && clip.Left == pointer.Left && clip.Top == pointer.Top &&
            clip.Right == pointer.Right && clip.Bottom == pointer.Bottom &&
            DesktopNative.GetCursorPos(out var point))
            target = pointer.Move(point.X, point.Y, dx, dy, density);
        if (target is not { } next)
        {
            pointer.Reset();
            pointerGain = 0;
            return DesktopNative.InjectMouse(dx, dy, DesktopNative.MouseMove);
        }
        pointerGain = next.Gain;
        var ok = DesktopNative.InjectMouse(next.NormalX, next.NormalY,
            DesktopNative.MouseMove | DesktopNative.MouseAbsolute | DesktopNative.MouseVirtualDesk);
        if (ok) absoluteMoves++;
        else pointer.Reset();
        return ok;
    }

    private void ObserveMotion(Source source, int dx, int dy, PointerTarget? target)
    {
        if (source.Switch is not { } id || source.Config is not { } config || blind != 0 || !DesktopNative.GetCursorPos(out var point)) return;
        if (target is { } expected && (point.X != expected.X || point.Y != expected.Y)) targetMisses++;
        var monitor = monitors.FirstOrDefault(item => item.Id == config.Monitor);
        if (monitor is null) return;
        selectedMotion++;
        var held = new[] { 1, 2, 4, 5, 6 }.Any(key => DesktopNative.GetAsyncKeyState(key) < 0);
        var clipped = !DesktopNative.GetClipCursor(out var clip) || clip.Left > monitor.X || clip.Top > monitor.Y ||
            clip.Right < monitor.X + monitor.W || clip.Bottom < monitor.Y + monitor.H;
        if (held) heldMotion++; if (clipped) clippedMotion++;
        if (!EdgeDetector.Observe(monitor, monitors, config, point.X, point.Y, dx, dy, held, clipped)) return;
        var verdict = EdgeDetector.Confirm(monitor, DesktopNative.MonitorAt(point.X, point.Y), monitors, config, point.X, point.Y, dx, dy);
        if (verdict != EdgeVerdict.Leave)
        {
            rejectedLeaves++;
            if (RuntimeCompat.TickCount64 - lastRejection > 1000)
            {
                lastRejection = RuntimeCompat.TickCount64;
                var line = $"leave rejected: {verdict} source={source.Id} capture={source.Capture} desktop={InputDesktop.Current} raw={dx},{dy} point={point.X},{point.Y}";
                Note(line); ThreadPool.QueueUserWorkItem(_ => EdgeDiagnostics.Write(line));
                context?.Post(_ => Refresh(), null);
            }
            return;
        }
        leaveRequests++;
        var now = RuntimeCompat.TickCount64;
        if (lastLeaveGeneration != ownership.Generation)
        { lastLeaveGeneration = ownership.Generation; firstLeave = now; lastLeave = long.MinValue / 2; }
        var fraction = monitor.Fraction(config.Edge, point.X, point.Y);
        var viaStream = source.Network?.Leave(InputRecord.LeaveFlags(id, config.Edge, fraction)) == true;
        if (viaStream && now - firstLeave < 150 || now - lastLeave < 100) return;
        lastLeave = now;
        Send(new DesktopMessage("leave", Source: source.Id, Stream: source.Stream, Ownership: ownership.Generation,
            Capture: source.Capture, SwitchId: id, Edge: config.Edge, Fraction: fraction));
    }

    private void RawInput(IntPtr handle)
    {
        if (!cursor.Hidden) return;
        var headerSize = (uint)(8 + IntPtr.Size * 2); uint size = 0;
        if (DesktopNative.GetRawInputData(handle, 0x10000003, IntPtr.Zero, ref size, headerSize) == uint.MaxValue || size < headerSize + 24 || size > 4096) return;
        var buffer = Marshal.AllocHGlobal((int)size);
        try
        {
            if (DesktopNative.GetRawInputData(handle, 0x10000003, buffer, ref size, headerSize) != size || Marshal.ReadInt32(buffer) != 0) return;
            var mouse = buffer + (int)headerSize;
            if (Marshal.ReadInt32(mouse, 20) == unchecked((int)DesktopNative.InjectTag)) return;
            if (Marshal.ReadInt32(mouse, 12) != 0 || Marshal.ReadInt32(mouse, 16) != 0 || Marshal.ReadInt16(mouse, 4) != 0) { otherMotion++; cursor.Reveal(); }
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }
    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            Application.Idle -= Start; watchdog.Dispose();
            if (sessionNotifications) WTSUnRegisterSessionNotification(window.Handle);
            lock (gate)
            {
                foreach (var source in sources.Values) StopNetwork(source);
                touchpad.End(false);
                scrollIdle.Dispose();
            }
            OnDesktop(() => { lock (gate) if (InputDesktop.Attach()) ReleaseHeld(); });
            desktopOps.Dispose(); repeater.Dispose(); cursor.Dispose();
            shutdown.Cancel(); timer.Dispose(); pipe.Dispose(); window.DestroyHandle(); shutdown.Dispose();
        }
        base.Dispose(disposing);
    }
    private sealed class RawWindow : NativeWindow
    {
        private readonly SessionAgent owner;
        public RawWindow(SessionAgent owner) { this.owner = owner; CreateHandle(new CreateParams { Caption = "DeusKVM session agent", Parent = new IntPtr(-3) }); }
        protected override void WndProc(ref System.Windows.Forms.Message message)
        {
            if (message.Msg == 0x007E) owner.nextPanelCheck = 0; // WM_DISPLAYCHANGE
            if (message.Msg == 0xFF) owner.RawInput(message.LParam);
            else if (message.Msg == 0x02B1) owner.Refresh();
            base.WndProc(ref message);
        }
    }
    [DllImport("wtsapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSRegisterSessionNotification(IntPtr window, uint flags);
    [DllImport("wtsapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSUnRegisterSessionNotification(IntPtr window);
    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);
}

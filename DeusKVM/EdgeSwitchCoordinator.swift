import AppKit
import Carbon
import Combine

@MainActor
final class EdgeSwitchCoordinator: ObservableObject {
    private lazy var clipboard = MacClipboardSync(service: link.companion)
    private let link: PCLink
    private let cursor = CursorConcealer()
    private let diagnostics: CaptureDiagnostics
    /// Remote input goes from the tap thread straight to the input queue; only crossings,
    /// returns and tap lifecycle events come here.
    private lazy var tap = InputTap(
        output: { [weak self] event in self?._receive(event) },
        forward: { [input = link.input] in
            input.input($1, generation: $0, capturedAt: $2)
        },
        stats: diagnostics.tapStats
    )
    private lazy var networkPointer = NetworkPointer()
    @Published private(set) var networkPointerState = "off"
    private var timer: Timer?
    private var companionDeadlineTimer: Timer?
    private var started = false
    private var observers: [NSObjectProtocol] = []
    private var subscriptions = Set<AnyCancellable>()
    private var tapReady = false
    private var tapStarting = false
    private var currentTarget: UUID?
    private var captureTarget: UUID?
    private var restoringPreferences = true
    private var switchID: UInt8 = 0
    private var captureToken: UInt64 = 0
    private let pendingEntry = CaptureEntryWait()
    private var companionCapture = false
    private var lastReturnRejection: TimeInterval = 0
    @Published private(set) var reportingProblem = false
    @Published private(set) var pcMonitors: [PCMonitor] = []
    /// The full sentence (controls window, diagnostics) and its short form for the menu bar.
    @Published private(set) var companionStatus = StatusText.companionOffline.detail
    @Published private(set) var companionLabel = StatusText.companionOffline.label
    /// Settings bindings (the corner slider especially) can repeat unchanged values; only
    /// real changes save, and resend CONFIG when the edge, display or pointer calibration changes.
    @Published var pcMonitorID = "" {
        didSet { if pcMonitorID != oldValue { _save(configuresCompanion: true) } }
    }

    @Published private(set) var isEnabled = true
    @Published private(set) var connectionState = StatusBarConnectionState.searching
    @Published private(set) var isRemote = false
    @Published private(set) var targetAvailable = false
    @Published private(set) var keyboardMonitoringReady = false
    @Published private(set) var permissionGranted = false
    @Published private(set) var secureInput = false
    /// The app macOS holds responsible for Secure Input, so the menu can name what to close.
    @Published private(set) var secureInputHolder: String?
    @Published private(set) var displays: [EdgeDisplay] = []
    @Published private(set) var lastError: String?
    @Published private(set) var canSwitch = false
    @Published private(set) var captureBlocker: String?
    private var captureBlockerText: StatusText?
    @Published var edgeEnabled = AppSettings.defaultEdgeSwitchEnabled {
        didSet { if edgeEnabled != oldValue { _save() } }
    }

    @Published var displayID = "" {
        didSet { if displayID != oldValue { _save(configuresCompanion: true) } }
    }

    @Published var matchPointer = true {
        didSet { if matchPointer != oldValue { _save(configuresCompanion: true) } }
    }

    @Published var edge: DisplayEdge = .right {
        didSet { if edge != oldValue { _save(configuresCompanion: true) } }
    }

    @Published var cornerSize = AppSettings.defaultCornerSize {
        didSet { if cornerSize != oldValue { _save() } }
    }

    var recordingShortcut = false {
        didSet { _configure() }
    }

    @Published var locked = false {
        didSet { _configure() }
    }

    @Published var shortcut = ToggleShortcut() {
        didSet { if shortcut != oldValue { _save() } }
    }

    init(link: PCLink) {
        self.link = link
        diagnostics = CaptureDiagnostics(stats: link.input.stats)
        let defaults = UserDefaults.standard
        isEnabled = defaults.object(forKey: AppSettings.enabledKey) as? Bool ?? true
        connectionState = isEnabled ? .unavailable : .disabled
        edgeEnabled = defaults.object(forKey: AppSettings.edgeSwitchEnabledKey) as? Bool ?? AppSettings.defaultEdgeSwitchEnabled
        matchPointer = defaults.object(forKey: AppSettings.matchPointerKey) as? Bool ?? true
        displayID = defaults.string(forKey: AppSettings.edgeDisplayUUIDKey) ?? ""
        edge = DisplayEdge(rawValue: defaults.string(forKey: AppSettings.edgeSideKey) ?? "") ?? .right
        cornerSize = defaults.object(forKey: AppSettings.cornerSizePxKey) as? Double ?? AppSettings.defaultCornerSize
        shortcut = ToggleShortcut(
            keyCode: UInt16(clamping: defaults.object(forKey: AppSettings.toggleKeyCodeKey) as? Int ?? 53),
            modifiers: UInt64(defaults
                .object(forKey: AppSettings.toggleModifiersKey) as? Int ?? Int(CGEventFlags.maskSecondaryFn.rawValue)),
            enabled: defaults.object(forKey: AppSettings.toggleHotkeyEnabledKey) as? Bool ?? true
        )
        pcMonitorID = defaults.string(forKey: "pcMonitorID") ?? ""
        restoringPreferences = false
    }

    func start() {
        guard !started else { return }
        started = true
        diagnostics.started(enabled: isEnabled)
        wireDiagnostics()
        networkPointer.note = { [weak self] in self?.diagnostics.note($0) }
        // Capture needs the stream: every change can open or close the switch.
        networkPointer.onStateChange = { [weak self] in self?.networkPointerState = $0; self?._refresh() }
        link.note = { [weak self] in self?.diagnostics.note($0) }
        // The stream belongs to the capture target, so its requests go through the same checks.
        networkPointer.onLeave = { [weak self] leave in
            guard let self, let target = captureTarget, leave.capture == captureToken else { return }
            _returnFromPC(target: target, switchID: leave.switchID, edge: leave.edge, fraction: leave.fraction, via: "network")
        }
        link.companion.onEntryAck = { [weak self] target, capture, ok in
            guard let self, isRemote, target == captureTarget, capture == captureToken,
                  let generation = pendingEntry.consume(capture: capture), tap.isCurrent(generation) else { return }
            guard ok else { return returnLocal(reason: "Windows entry was not ready") }
            let precise = link.companion.supportsPreciseScroll(target)
            link.input.startInput(generation: generation, capture: capture, network: networkPointer.server, preciseScroll: precise)
        }
        link.companion.onReady = { [weak self] _ in self?._configureCompanion(); self?._refresh() }
        link.companion.onActivity = { [weak self] id in
            guard let self, started, isEnabled, id == currentTarget else { return }
            let recovering = companionDeadlineTimer == nil
            companionDeadlineTimer?.invalidate(); companionDeadlineTimer = nil
            if recovering { _refresh() } else { scheduleChecks() }
        }
        link.companion.onSelection = { [weak self] in self?._refresh() }
        link.companion.onIncompatible = { [weak self] message in self?.lastError = message }
        link.companion.onLeave = { [weak self] target, switchID, edge, fraction, capture in
            guard let self, captureToken == capture else { return }
            _returnFromPC(target: target, switchID: switchID, edge: edge, fraction: fraction, via: "control link")
        }
        _refreshDisplays()
        link.onTargetWillChange = { [weak self] in
            self?.returnLocal(reason: "input target changed")
            self?.clipboard.update(target: nil, remote: false, enabled: false, available: false)
        }
        link.setEnabled(isEnabled)
        link.$hostPolicy.combineLatest(link.$listening)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?._refresh() }
            }.store(in: &subscriptions)
        link.companion.objectWillChange
            .sink { [weak self] in
                DispatchQueue.main.async { self?._refresh() }
            }.store(in: &subscriptions)
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.returnLocal()
                self?._refreshDisplays()
                self?._refresh()
            }
        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.returnLocal(); self?.diagnostics.system(name) }
            })
        }
        for name in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.didActivateApplicationNotification
        ] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.diagnostics.system(name); self?._refresh() }
            })
        }
        for name in [NSApplication.didBecomeActiveNotification, UserDefaults.didChangeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?._refresh() }
            })
        }
        _refresh()
    }

    func stop() {
        started = false
        returnLocal()
        link.companion.setAvailability(enabled: false, allowed: link.hostPolicy.allowed)
        clipboard.stop()
        timer?.invalidate()
        timer = nil
        companionDeadlineTimer?.invalidate(); companionDeadlineTimer = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        observers.removeAll(); subscriptions.removeAll()
        tap.stop()
        tapReady = false
        tapStarting = false
        diagnostics.stopping()
    }

    func setEnabled(_ value: Bool) {
        guard value != isEnabled else { return }
        if !value { returnLocal(reason: "DeusKVM disabled") }
        isEnabled = value
        diagnostics.note(value ? "DeusKVM enabled" : "DeusKVM disabled")
        UserDefaults.standard.set(value, forKey: AppSettings.enabledKey)
        if !value {
            tap.stop(); tapReady = false; tapStarting = false; keyboardMonitoringReady = false
        }
        link.setEnabled(value)
        _refresh()
    }

    func toggle() {
        guard isEnabled else { return }
        guard permissionGranted else { AccessibilityPermission.request(); return }
        _refresh()
        guard isRemote || canSwitch else { lastError = captureBlocker; return }
        tap.requestToggle()
    }

    func returnLocal(reason: String = "local request") {
        _returnLocal(at: nil, reason: reason)
    }

    private func _returnLocal(at point: CGPoint?, reason: String) {
        let wasRemote = isRemote
        let startedAt = ProcessInfo.processInfo.systemUptime
        // End the session first: the tap forwards straight to the input queue, and nothing
        // captured for this session may follow EXIT there.
        tap.forceLocal()
        if isRemote, let target = captureTarget {
            link.companion.send(.exit, payload: Data([switchID]) + CompanionProtocol.u64(captureToken), to: target)
        }
        companionCapture = false
        pendingEntry.cancel()
        cursor.restore(at: point)
        if wasRemote { tap.observeReturn(since: startedAt) }
        link.input.stopInput()
        if wasRemote { isRemote = false; networkPointer.logSession() }
        captureTarget = nil
        refreshClipboard()
        scheduleChecks()
        if wasRemote {
            let duration = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            diagnostics.ended("return: \(reason) localRestoreMs=\(duration)")
        }
    }

    private var geometry: EdgeGeometry? {
        guard let display = displays.first(where: { $0.id == displayID }) else { return nil }
        return EdgeGeometry(
            bounds: display.bounds, edge: edge, otherDisplays: displays.filter { $0.id != displayID }.map(\.bounds),
            cornerSize: max(0, cornerSize)
        )
    }

    private func _refreshDisplays() {
        let next = NSScreen.screens.compactMap(EdgeDisplay.init)
        let previous = displays.first { $0.id == displayID }
        if next != displays { displays = next }
        if !displays.contains(where: { $0.id == displayID }), let fallback = displays.first {
            displayID = fallback.id
        } else if previous != displays.first(where: { $0.id == displayID }) {
            _configureCompanion()
        }
        _configure()
    }

    private func _refresh() {
        guard started else { return }
        defer { scheduleChecks() }
        let permission = AccessibilityPermission.isTrusted
        let secure = IsSecureEventInputEnabled()
        if permissionGranted != permission { permissionGranted = permission }
        if secureInput != secure { secureInputChanged(to: secure) }
        let nextTarget = isEnabled && link.listening ? link.hostPolicy.target : nil
        if nextTarget != currentTarget {
            companionDeadlineTimer?.invalidate(); companionDeadlineTimer = nil
            currentTarget = nextTarget
        }
        let available = currentTarget != nil
        if targetAvailable != available { targetAvailable = available }
        refreshCaptureReadiness()
        if isEnabled { _refreshCompanion() } else { setCompanionStatus(.disabled) }
        networkPointer.refresh(enabled: isEnabled, target: currentTarget, companion: link.companion)
        _refreshConnectionState()
        refreshClipboard()
        if isRemote, !canSwitch || captureTarget != currentTarget {
            returnLocal(
                reason: "capture lost: AX=\(permissionGranted) secure=\(secureInput) target=\(captureTarget == currentTarget)"
            )
        }
        recordDiagnostics()
        if isEnabled, permissionGranted, !tapReady, !tapStarting {
            tapStarting = tap.start()
        }
        _configure()
    }

    private func refreshClipboard() {
        clipboard.update(
            target: canSwitch ? link.hostPolicy.target : nil,
            remote: isRemote,
            enabled: UserDefaults.standard.object(forKey: AppSettings.clipboardEnabledKey) as? Bool ?? true,
            available: !secureInput
        )
    }

    private func _configure() {
        tap.configure(TapConfiguration(
            targetAvailable: canSwitch,
            edgeEnabled: edgeEnabled && !locked && !recordingShortcut,
            geometry: geometry,
            shortcut: recordingShortcut ? ToggleShortcut(enabled: false) : shortcut
        ))
    }

    private func _save(configuresCompanion: Bool = false) {
        guard !restoringPreferences else { return }
        if isRemote { returnLocal() }
        let defaults = UserDefaults.standard
        defaults.set(pcMonitorID, forKey: "pcMonitorID")
        if configuresCompanion { _configureCompanion() }
        defaults.set(edgeEnabled, forKey: AppSettings.edgeSwitchEnabledKey)
        defaults.set(matchPointer, forKey: AppSettings.matchPointerKey)
        defaults.set(displayID, forKey: AppSettings.edgeDisplayUUIDKey)
        defaults.set(edge.rawValue, forKey: AppSettings.edgeSideKey)
        defaults.set(cornerSize, forKey: AppSettings.cornerSizePxKey)
        defaults.set(Int(shortcut.keyCode), forKey: AppSettings.toggleKeyCodeKey)
        defaults.set(Int(shortcut.modifiers), forKey: AppSettings.toggleModifiersKey)
        defaults.set(shortcut.enabled, forKey: AppSettings.toggleHotkeyEnabledKey)
        _configure()
    }

    private func _refreshCompanion() {
        let companion = link.companion
        let fresh = currentTarget.flatMap { companion.lastSeen[$0] }.map {
            ProcessInfo.processInfo.systemUptime - $0 < 10
        } ?? false
        let monitors = currentTarget.flatMap { companion.monitors[$0] } ?? []
        if monitors != pcMonitors { pcMonitors = monitors; _configureCompanion() }
        let ready = currentTarget.map { companion.ready.contains($0) } ?? false
        let blind = currentTarget.flatMap { companion.blind[$0] } ?? 4
        setCompanionStatus(captureBlockerText ?? (ready && fresh ? (blind == 0 ? .edgeReady : .hotkeyOnly) : .companionOffline))
        if isRemote, companionCapture, !ready || !fresh {
            returnLocal(reason: ready ? "companion heartbeat expired" : "companion disconnected")
        }
    }

    private func setCompanionStatus(_ status: StatusText) {
        if companionStatus != status.detail { companionStatus = status.detail }
        if companionLabel != status.label { companionLabel = status.label }
    }

    private func _configureCompanion() {
        guard let target = currentTarget, link.companion.allowsControl(target) else { return }
        let companion = link.companion
        let monitors = companion.monitors[target] ?? []
        if let monitor = monitors.first(where: { $0.id == pcMonitorID }) ??
            (pcMonitorID.isEmpty ? monitors.first(where: \.primary) ?? monitors.first : nil)
        {
            let density = matchPointer ? displays.first(where: { $0.id == displayID })?.pointsPerInch : nil
            let config = PCConfiguration(edge: edge.opposite.wireValue, monitor: monitor.id, macPointsPerInch: density)
            companion.sendJSON(config, type: .config, to: target)
        }
        if isRemote, captureTarget == target, companion.supportsResume(target) {
            // Restore capture metadata without taking ownership or replaying placement.
            companionCapture = true
            companion.send(.resume, payload: Data([switchID, edge.opposite.wireValue]) + CompanionProtocol.u64(captureToken), to: target)
        }
    }

    private func _receive(_ event: TapOutput) {
        switch event {
        case let .keyboardMonitoring(token, ready):
            guard isEnabled, tap.isCurrentRun(token) else { return }
            keyboardMonitoringReady = ready
            _refresh()
        case let .installed(token, success):
            guard isEnabled, tap.isCurrentRun(token) else { return }
            tapStarting = false
            tapReady = success
            if success { _refresh() } else {
                lastError = L10n.DirectInput.captureFailedString
                scheduleChecks()
            }
        case let .begin(generation, origin, fromEdge):
            beginCapture(generation: generation, origin: origin, fromEdge: fromEdge)
        case let .end(generation):
            if tap.isCurrent(generation) { returnLocal(reason: "toggle hotkey") }
        case .disabled:
            returnLocal(reason: "event tap disabled")
            tap.reenable()
        case let .note(message):
            diagnostics.note(message)
        }
    }
}

extension EdgeSwitchCoordinator {
    private func beginCapture(generation: Int, origin: CGPoint, fromEdge: Bool) {
        let startedAt = ProcessInfo.processInfo.systemUptime
        _refresh()
        guard tap.isCurrent(generation) else { return }
        guard canSwitch, !IsSecureEventInputEnabled(),
              let geometry else { returnLocal(); return }
        guard cursor.hide(at: geometry.parkingPoint, returningTo: origin) else {
            lastError = L10n.Layout.cursorFailedString
            returnLocal()
            return
        }
        lastError = nil
        captureTarget = currentTarget
        isRemote = true
        scheduleChecks()
        refreshClipboard()
        let setupMs = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        beginDiagnostics(setupMs: setupMs)
        switchID &+= 1
        captureToken &+= 1
        if captureToken == 0 { captureToken = 1 }
        pendingEntry.arm(generation: generation, capture: captureToken) { [weak self] in
            self?.returnLocal(reason: "Windows entry timed out")
        }
        companionCapture = currentTarget.map { link.companion.ready.contains($0) } ?? false
        if let target = currentTarget {
            let fraction = geometry.fraction(at: origin)
            let entry = CompanionEntry.packet(
                id: switchID, edge: edge.opposite.wireValue, fraction: fraction,
                fromEdge: fromEdge, supportsCenter: link.companion.supportsCenter(target), capture: captureToken
            )
            link.companion.send(
                CompanionProtocol.Message(rawValue: entry.type)!, payload: entry.payload, to: target
            )
        }
    }

    private func _refreshConnectionState() {
        let companion = link.companion
        let state = StatusBarConnectionState.resolve(
            enabled: isEnabled, listening: link.listening, secureInput: secureInput,
            link: .init(
                target: link.hostPolicy.target,
                subscribers: companion.subscribedHosts,
                companions: companion.ready, lastSeen: companion.lastSeen,
                captureReady: canSwitch, waiting: currentTarget.map { companion.isWaiting($0) } ?? false
            ), now: ProcessInfo.processInfo.systemUptime
        )
        if connectionState != state { connectionState = state }
        let holder = secureInput ? SecureInputHolder.name() : nil
        if secureInputHolder != holder { secureInputHolder = holder }
    }

    private func scheduleChecks() {
        guard started else { return }
        let interval = CoordinatorSchedule.pollInterval(
            enabled: isEnabled, remote: isRemote, permission: permissionGranted, secure: secureInput, tapReady: tapReady
        )
        if let interval {
            if timer?.timeInterval != interval {
                timer?.invalidate()
                timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?._refresh() }
                }
                timer?.tolerance = interval / 5
            }
        } else { timer?.invalidate(); timer = nil }
        guard companionDeadlineTimer == nil,
              let seen = currentTarget.flatMap({ link.companion.lastSeen[$0] }),
              let deadline = CoordinatorSchedule.linkDeadline(lastSeen: seen, now: ProcessInfo.processInfo.systemUptime)
        else { return }
        companionDeadlineTimer = Timer.scheduledTimer(
            withTimeInterval: max(0.001, deadline - ProcessInfo.processInfo.systemUptime), repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.companionDeadlineTimer = nil
                self?._refresh()
            }
        }
    }

    /// Each refresh: link changes; while remote, a diagnostic ping and the per-second sample.
    private func recordDiagnostics() {
        if isRemote {
            if let captureTarget { link.companion.ping(captureTarget) }
            let companion = link.companion
            diagnostics.sample(parkingPoint: cursor.parkingPoint, blind: companion.blind.values.sorted(), pings: companion.takePings())
        }
        let companion = currentTarget.map { id in
            link.companion.ready.contains(id) && link.companion.lastSeen[id].map {
                ProcessInfo.processInfo.systemUptime - $0 < 10
            } == true
        } ?? false
        diagnostics.link(listening: link.listening, target: targetAvailable, companion: companion)
    }

    /// An edge-return request from the PC, over the input stream (normally) or the control link
    /// (its fallback). Whichever arrives first returns; the rest no longer match and are ignored.
    private func _returnFromPC(target: UUID, switchID: UInt8, edge: UInt8, fraction: UInt16, via: String) {
        guard isRemote, !locked, !recordingShortcut, target == captureTarget, switchID == self.switchID,
              edge == self.edge.opposite.wireValue, let geometry else { return }
        guard tap.acceptCompanionReturn() else {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastReturnRejection >= 1 {
                lastReturnRejection = now
                diagnostics.note("Windows edge deferred: \(tap.returnDiagnostic)")
            }
            return
        }
        _returnLocal(at: geometry.entryPoint(fraction: fraction), reason: "Windows edge via \(via)")
    }

    /// Secure Input hides key releases from the tap; once it ends, held state is re-read.
    private func secureInputChanged(to secure: Bool) {
        if !secure { tap.resyncHeldInput("Secure Input ended") }
        secureInput = secure
    }

    private func wireDiagnostics() {
        link.companion.onReport = { [weak self] _, token, text in self?.diagnostics.receiveWindowsReport(token: token, text: text) }
        observeUnlock()
    }

    /// Unlocking is the usual end of a ⌃⌘Q lock, whose Q release the tap never saw.
    private func observeUnlock() {
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.tap.resyncHeldInput("screen unlocked") }
        })
    }

    private func beginDiagnostics(setupMs: Int) {
        link.companion.cancelPing()
        _ = link.companion.takePings()
        diagnostics.began("remote capture began setupMs=\(setupMs)")
    }

    /// Saves current diagnostics and the Windows report, then returns the report file.
    func reportProblem(completion: @escaping @MainActor @Sendable (URL) -> Void) {
        guard !reportingProblem else { return }
        reportingProblem = true
        let now = ProcessInfo.processInfo.systemUptime
        let companion = link.companion
        let seen = currentTarget.flatMap { companion.lastSeen[$0] }.map { String(Int((now - $0) * 1000)) } ?? "none"
        let ping = companion.pingOutstandingAge(now: now).map { String(Int($0 * 1000)) } ?? "none"
        let state: [String] = [
            "enabled=\(isEnabled)", "remote=\(isRemote)", "connection=\(connectionState)", "canSwitch=\(canSwitch)",
            "secureInput=\(secureInput)", "target=\(currentTarget != nil)", "captureTarget=\(captureTarget != nil)",
            "companionCapture=\(companionCapture)"
        ]
        let linkState: [String] = [
            "status=\(companionStatus)", "ready=\(currentTarget.map { companion.ready.contains($0) } ?? false)",
            "lastSeenAgeMs=\(seen)", "pingOutstandingMs=\(ping)", "blind=\(companion.blind.values.sorted())"
        ]
        let port = link.server.port.map(String.init) ?? "none"
        let listener = "link: listening=\(link.listening) port=\(port) connected=\(companion.subscribedHosts.count) " +
            "ready=\(companion.ready.count) stream=\(networkPointerState)"
        let context: [String] = [
            "=== problem report === \(CaptureDiagnostics.version) uptimeS=\(Int(now))",
            "state: " + state.joined(separator: " "),
            "companion: " + linkState.joined(separator: " "),
            listener
        ]
        diagnostics.writeProblemReport(
            context: context, companion: companion, target: currentTarget
        ) { [weak self] url in
            self?.reportingProblem = false
            completion(url)
        }
    }

    private func refreshCaptureReadiness() {
        let companion = link.companion
        let state = CaptureReadiness(
            enabled: isEnabled, target: targetAvailable, stream: networkPointer.server.carrier != .down,
            accessibility: permissionGranted,
            keyboardMonitoring: keyboardMonitoringReady, tap: tapReady, display: geometry != nil,
            secureInput: secureInput, granted: currentTarget.map { companion.allowsControl($0) } ?? false,
            waiting: currentTarget.map { companion.isWaiting($0) } ?? false
        )
        if canSwitch != state.canSwitch { canSwitch = state.canSwitch }
        if captureBlocker != state.blocker { captureBlocker = state.blocker }
        captureBlockerText = state.block
    }
}

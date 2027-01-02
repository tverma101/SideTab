import Foundation

/// One sample of the host's Night Shift state, as CoreBrightness reports it.
struct NightShiftReading: Equatable {
    /// True while Night Shift is actually warming the display. This is the
    /// status dictionary's `BlueReductionEnabled` value: CoreBrightness flips
    /// it at the native schedule boundary and for a manual toggle.
    let active: Bool
    /// `AutoBlueReductionEnabled`, kept for diagnostics only. It means the
    /// automatic schedule is armed, not that the panel is warm right now;
    /// treating it as the active state keeps the mirror on all day.
    let automaticScheduleEnabled: Bool
    /// Night Shift warmth 0...1 (0 = "Less Warm" end of the slider).
    let strength: Float
    /// Reported color temperature in Kelvin. Diagnostics only.
    let kelvin: Float
}

/// What the tablet's own blue-light filter should show.
struct NightShiftTarget: Equatable {
    var enabled: Bool
    /// Samsung Eye comfort shield level, 0...`maximumLevel`.
    var level: Int

    /// The Eye comfort shield "Color temperature" slider writes 0...10 to
    /// `blue_light_filter_opacity` (measured on SM-X800, One UI / Android 14:
    /// slider far left = 0, far right = 10). Values above 10 are outside the
    /// panel's table, which is why a 0...100 mapping never tracked the Mac.
    static let maximumLevel = 10

    static let off = NightShiftTarget(enabled: false, level: 0)

    /// Night Shift strength 0...1 -> slider level, rounded and clamped.
    /// Non-finite input maps to 0 rather than trapping in `Int(_:)`.
    static func level(forStrength strength: Float) -> Int {
        guard strength.isFinite else { return 0 }
        let unit = min(max(strength, 0), 1)
        return Int((unit * Float(maximumLevel)).rounded())
    }

    /// nil means the host state is unknown. Unknown is deliberately not
    /// mapped to off: the mirror must not take ownership of a tablet before
    /// it has one successful CoreBrightness reading.
    static func target(for reading: NightShiftReading?) -> NightShiftTarget? {
        guard let reading else { return nil }
        guard reading.active else { return .off }
        return NightShiftTarget(enabled: true, level: level(forStrength: reading.strength))
    }
}

/// Reads the host's live Night Shift state through CoreBrightness' private
/// `CBBlueLightClient`, resolved at runtime and never linked. A macOS that
/// renames or removes the API leaves the probe nil, which the monitor reports
/// as unknown instead of guessing an off state.
///
/// Verified on macOS 27.2: `supportsBlueLightReduction` = 1,
/// `getStrength:` = 0.883 and `getCCT:` = 3028 K while Night Shift is on.
@MainActor
final class BlueLightStatusProbe {
    /// Layout of the out-struct, matching the runtime type encoding
    /// `{?=BBBi{?={?=ii}{?=ii}}QB}` (40 bytes; checked with clang's sizeof).
    /// `parseStatusDictionary:intoStruct:` maps byte one from
    /// `AutoBlueReductionEnabled` and byte two from `BlueReductionEnabled`.
    /// The historical header names those bytes `active` and `enabled`, but
    /// byte one is only the armed automatic schedule. Byte two is the live
    /// Night Shift state: verified on macOS 27.2 at a solar boundary, where
    /// byte one stayed 1 all afternoon while byte two changed 0 -> 1 exactly
    /// when CoreBrightness reached sunset.
    private struct CBBlueLightStatus {
        var automaticScheduleEnabled: UInt8 = 0
        var enabled: UInt8 = 0
        var sunSchedulePermitted: UInt8 = 0
        var mode: Int32 = 0
        var fromHour: Int32 = 0
        var fromMinute: Int32 = 0
        var toHour: Int32 = 0
        var toMinute: Int32 = 0
        var disableFlags: UInt64 = 0
        var available: UInt8 = 0
    }

    private typealias BoolFn = @convention(c) (AnyObject, Selector) -> UInt8
    private typealias VoidFn = @convention(c) (AnyObject, Selector) -> Void
    private typealias OutParamFn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer) -> UInt8
    private typealias StatusNotificationBlock = @convention(block) (UnsafeMutableRawPointer?) -> Void
    private typealias BlockFn = @convention(c) (AnyObject, Selector, StatusNotificationBlock?) -> Void

    private let client: NSObject
    private let statusSel = NSSelectorFromString("getBlueLightStatus:")
    private let strengthSel = NSSelectorFromString("getStrength:")
    private let cctSel = NSSelectorFromString("getCCT:")
    private let setNotificationBlockSel = NSSelectorFromString("setStatusNotificationBlock:")
    private let enableNotificationsSel = NSSelectorFromString("enableNotifications")
    private let disableNotificationsSel = NSSelectorFromString("disableNotifications")
    private let statusFn: OutParamFn
    private let strengthFn: OutParamFn?
    private let cctFn: OutParamFn?
    private let setNotificationBlockFn: BlockFn?
    private let enableNotificationsFn: VoidFn?
    private let disableNotificationsFn: VoidFn?
    private var notificationBlock: StatusNotificationBlock?
    private var lastReading: NightShiftReading?

    init?() {
        guard Bundle(path: "/System/Library/PrivateFrameworks/CoreBrightness.framework")?.load() == true,
              let cls = NSClassFromString("CBBlueLightClient") as? NSObject.Type
        else { return nil }

        let supportedSel = NSSelectorFromString("supportsBlueLightReduction")
        guard let supportedImp = (cls as AnyObject).method(for: supportedSel),
              unsafeBitCast(supportedImp, to: BoolFn.self)(cls, supportedSel) != 0
        else { return nil }

        let client = cls.init()
        guard let statusImp = client.method(for: statusSel) else { return nil }
        self.client = client
        statusFn = unsafeBitCast(statusImp, to: OutParamFn.self)
        strengthFn = client.method(for: strengthSel).map { unsafeBitCast($0, to: OutParamFn.self) }
        cctFn = client.method(for: cctSel).map { unsafeBitCast($0, to: OutParamFn.self) }
        setNotificationBlockFn = client.method(for: setNotificationBlockSel).map { unsafeBitCast($0, to: BlockFn.self) }
        enableNotificationsFn = client.method(for: enableNotificationsSel).map { unsafeBitCast($0, to: VoidFn.self) }
        disableNotificationsFn = client.method(for: disableNotificationsSel).map { unsafeBitCast($0, to: VoidFn.self) }
    }

    /// Subscribe to CoreBrightness change callbacks so steady-state mirroring
    /// avoids polling `CBBlueLightClient` with synchronous XPC every 2 s.
    func startNotifications(handler: @escaping () -> Void) -> Bool {
        guard let setNotificationBlockFn, let enableNotificationsFn, disableNotificationsFn != nil else {
            return false
        }
        let block: StatusNotificationBlock = { _ in handler() }
        notificationBlock = block
        setNotificationBlockFn(client, setNotificationBlockSel, block)
        enableNotificationsFn(client, enableNotificationsSel)
        return true
    }

    func stopNotifications() {
        disableNotificationsFn?(client, disableNotificationsSel)
        setNotificationBlockFn?(client, setNotificationBlockSel, nil)
        notificationBlock = nil
        lastReading = nil
    }

    /// The current state, or nil when the runtime refused the status read.
    /// A missing strength selector reads as 0 rather than dropping the sample.
    /// `getCCT:` is diagnostics-only, so skip that synchronous XPC call when
    /// active/schedule/strength match the previous sample (unless kelvin was 0).
    func read() -> NightShiftReading? {
        var status = CBBlueLightStatus()
        let ok = withUnsafeMutablePointer(to: &status) {
            statusFn(client, statusSel, UnsafeMutableRawPointer($0))
        }
        guard ok != 0 else { return nil }
        let active = status.enabled != 0
        let automaticScheduleEnabled = status.automaticScheduleEnabled != 0
        let strength = readFloat(strengthFn, strengthSel)
        let kelvin: Float
        if let last = lastReading,
           last.kelvin != 0,
           last.active == active,
           last.automaticScheduleEnabled == automaticScheduleEnabled,
           last.strength == strength {
            kelvin = last.kelvin
        } else {
            kelvin = readFloat(cctFn, cctSel)
        }
        let reading = NightShiftReading(
            active: active,
            automaticScheduleEnabled: automaticScheduleEnabled,
            strength: strength,
            kelvin: kelvin
        )
        lastReading = reading
        return reading
    }

    private func readFloat(_ fn: OutParamFn?, _ sel: Selector) -> Float {
        guard let fn else { return 0 }
        var value: Float = 0
        _ = withUnsafeMutablePointer(to: &value) { fn(client, sel, UnsafeMutableRawPointer($0)) }
        return value
    }
}

/// Watches Night Shift via CoreBrightness notifications (with a relaxed
/// fallback poll when notifications are available, or ~0.5 Hz polling if not)
/// and reports a new `NightShiftTarget` only when it changes, so dragging the
/// Mac's slider costs a handful of updates.
///
/// ScreenCaptureKit captures before the display's color transforms, so the
/// streamed picture stays neutral while the Mac's panels go warm. The tablet
/// therefore has to warm itself; `NightShiftTabletFilter` does that.
@MainActor
final class NightShiftMonitor {
    /// Slow safety poll while `CBBlueLightClient` notifications are active.
    nonisolated static let notificationFallbackPollS: TimeInterval = 30.0
    /// Coalesce rapid notification bursts (e.g., slider drags) on the main actor.
    nonisolated static let notificationCoalesceS: TimeInterval = 0.05

    var onChange: ((NightShiftTarget) -> Void)?

    private let pollS: TimeInterval
    private let ownedProbe: BlueLightStatusProbe?
    private let probe: () -> NightShiftReading?
    private let registerNotifications: ((@escaping () -> Void) -> (() -> Void)?)?
    private final class StopNotificationsBox: @unchecked Sendable {
        let stop: () -> Void
        init(_ stop: @escaping () -> Void) { self.stop = stop }
    }

    private var timer: Timer?
    private var isStarted = false
    private var startGeneration: UInt64 = 0
    private var stopNotifications: StopNotificationsBox?
    private var pendingNotificationWork: DispatchWorkItem?
    private var lastEmitted: NightShiftTarget?
    private var lastLogged: NightShiftReading?
    private var reportedUnavailable = false
    private(set) var activePollInterval: TimeInterval = 0

    init(
        pollS: TimeInterval = 2.0,
        probe: (() -> NightShiftReading?)? = nil,
        registerNotifications: ((@escaping () -> Void) -> (() -> Void)?)? = nil
    ) {
        self.pollS = pollS
        let localProbe = probe == nil ? BlueLightStatusProbe() : nil
        self.ownedProbe = localProbe
        self.probe = probe ?? { [weak localProbe] in localProbe?.read() }
        if let registerNotifications {
            self.registerNotifications = registerNotifications
        } else if probe == nil {
            self.registerNotifications = { [weak localProbe] handler in
                guard let localProbe,
                      localProbe.startNotifications(handler: handler)
                else { return nil }
                return { [weak localProbe] in localProbe?.stopNotifications() }
            }
        } else {
            self.registerNotifications = nil
        }
    }

    static func effectivePollInterval(requestedPollS: TimeInterval, notificationsActive: Bool) -> TimeInterval {
        notificationsActive ? max(requestedPollS, notificationFallbackPollS) : requestedPollS
    }

    /// Emits the current state immediately, then on every change. The timer
    /// goes on the main run loop in `.common` mode so it keeps firing while a
    /// menu is open.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        startGeneration &+= 1
        let gen = startGeneration
        stopNotifications = registerNotifications? { [weak self] in
            DispatchQueue.main.async {
                self?.scheduleNotificationTick()
            }
        }.map(StopNotificationsBox.init)
        let interval = Self.effectivePollInterval(
            requestedPollS: pollS,
            notificationsActive: stopNotifications != nil
        )
        activePollInterval = interval
        tick()
        // `onChange` inside `tick()` may synchronously call `stop()`; avoid
        // installing a dangling fallback timer in that re-entrant case.
        guard isStarted, startGeneration == gen else { return }
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = interval >= 10.0 ? min(5.0, interval * 0.2) : (interval >= 2.0 ? 0.5 : interval * 0.25)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func scheduleNotificationTick() {
        guard isStarted, pendingNotificationWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingNotificationWork = nil
                guard self.isStarted else { return }
                self.tick()
            }
        }
        pendingNotificationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.notificationCoalesceS, execute: work)
    }

    /// Stops watching and forgets the last value, so the next `start()`
    /// re-emits the current state even if it has not changed.
    func stop() {
        isStarted = false
        startGeneration &+= 1
        pendingNotificationWork?.cancel()
        pendingNotificationWork = nil
        stopNotifications?.stop()
        stopNotifications = nil
        timer?.invalidate()
        timer = nil
        activePollInterval = 0
        lastEmitted = nil
    }

    deinit {
        pendingNotificationWork?.cancel()
        timer?.invalidate()
        if let box = stopNotifications {
            if Thread.isMainThread {
                box.stop()
            } else {
                DispatchQueue.main.async { box.stop() }
            }
        }
    }

    func tick() {
        let reading = probe()
        if let reading, reading != lastLogged {
            lastLogged = reading
            debugLog(String(
                format: "NightShift: active=%d autoSchedule=%d strength=%.3f (~%.0fK)",
                reading.active ? 1 : 0, reading.automaticScheduleEnabled ? 1 : 0,
                reading.strength, reading.kelvin
            ))
        } else if reading == nil, !reportedUnavailable {
            reportedUnavailable = true
            debugLog("NightShift: status unavailable; retaining last known state")
        }

        guard let target = NightShiftTarget.target(for: reading), target != lastEmitted else { return }
        lastEmitted = target
        onChange?(target)
    }

    /// Re-emit the current known target after an adb/control failure. If the
    /// host probe is unavailable there is intentionally nothing to enforce.
    func reconcile() {
        lastEmitted = nil
        tick()
    }
}

/// Ties the Night Shift mirror to the streaming session: the tablet follows
/// the Mac while a client is connected and gets its own Eye comfort settings
/// back afterwards.
///
/// Default on. Opt out with
/// `defaults write com.sidescreen.app SideScreen_exp_nightLight -bool false`.
@MainActor
final class NightShiftMirror {
    nonisolated static let defaultsKey = "SideScreen_exp_nightLight"

    nonisolated static var isEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: defaultsKey) == nil || defaults.bool(forKey: defaultsKey)
    }

    /// A Wi-Fi blip reconnects within a few seconds; waiting this long before
    /// handing the tablet back avoids flashing its filter off and on.
    nonisolated static let releaseGrace: TimeInterval = 10

    private let monitor: NightShiftMonitor
    private let filter: NightShiftTabletFilter
    private let isEnabled: () -> Bool
    private let releaseGrace: TimeInterval
    private var pendingRelease: DispatchWorkItem?
    private var releaseGeneration: UInt64 = 0
    private var restoreRetry: Timer?
    /// Consecutive failed hand-backs in the current retry streak. Drives the
    /// exponential backoff in `restoreRetryDelay(failureCount:)`; reset to 0
    /// by `stopRestoreRetry()` (new session / success) and when a retry finds
    /// no pending restores left.
    private var restoreRetryFailures = 0
    private var restoreRetryGeneration: UInt64 = 0
    private var reconciliationTimer: Timer?
    private var clientIsConnected = false
    private var activeClientGeneration: UInt64?
    private(set) var isMirroring = false

    /// First retry delay when handing back a tablet the last release missed.
    /// Later misses back off exponentially (15 s → 30 s → 60 s → …) to the
    /// `restoreRetryMaxInterval` cap instead of spawning `adb` every 15 s
    /// for as long as a tablet stays unplugged.
    nonisolated static let restoreRetryInterval: TimeInterval = 15

    /// Upper bound for the restore-retry backoff.
    nonisolated static let restoreRetryMaxInterval: TimeInterval = 300

    /// Delay before retry number `failureCount` (0-based) of a hand-back that
    /// keeps missing: 15 s, 30 s, 60 s, 120 s, 240 s, then the 300 s cap.
    nonisolated static func restoreRetryDelay(failureCount: Int) -> TimeInterval {
        let exponent = min(max(failureCount, 0), 10)
        let doubled = restoreRetryInterval * pow(2.0, Double(exponent))
        return min(doubled, restoreRetryMaxInterval)
    }

    /// adb authorization and cold-start failures should heal without waiting
    /// for the next macOS Night Shift transition. Successful mirroring does
    /// not repeat writes; only a failed target is re-emitted on this cadence.
    nonisolated static let reconciliationInterval: TimeInterval = 15

    init(
        monitor: NightShiftMonitor? = nil,
        filter: NightShiftTabletFilter = NightShiftTabletFilter(),
        isEnabled: @escaping () -> Bool = { NightShiftMirror.isEnabled },
        releaseGrace: TimeInterval = NightShiftMirror.releaseGrace
    ) {
        let monitor = monitor ?? NightShiftMonitor()
        self.monitor = monitor
        self.filter = filter
        self.isEnabled = isEnabled
        self.releaseGrace = releaseGrace
        monitor.onChange = { [weak self] target in
            guard let self, self.clientIsConnected else { return }
            self.filter.show(target)
        }
        // A crash or a quit that timed out can leave a tablet overridden.
        // Try immediately from launch, even with the mirror opted out, then
        // keep a slow retry alive until the hand-back succeeds.
        if filter.hasPendingRestores { filter.release() }
        scheduleRestoreRetryIfNeeded()
    }

    func clientConnected(
        connectionMode: ConnectionMode,
        wirelessDeviceModel: String?,
        wirelessClientHost: String?,
        usbVideoPort: Int,
        usbControlPort: Int,
        sessionGeneration: UInt64
    ) {
        clientIsConnected = true
        activeClientGeneration = sessionGeneration
        // Do not cancel a pending grace release. The filter executes it
        // conditionally: it is a no-op for the same physical client, but is
        // still the hand-back path for the tablet a replacement client left
        // behind.
        let scope: NightShiftTabletFilter.ClientScope?
        switch connectionMode {
        case .usb:
            scope = .usb(videoPort: usbVideoPort, controlPort: usbControlPort)
        case .wireless:
            if let wirelessDeviceModel, let wirelessClientHost {
                scope = .wireless(deviceModel: wirelessDeviceModel, clientHost: wirelessClientHost)
            } else {
                scope = nil
            }
        }
        filter.setClientScope(scope)
        guard isEnabled() else { return }
        stopRestoreRetry()
        if !isMirroring {
            isMirroring = true
            debugLog("NightShift: mirroring to tablet Eye comfort shield")
        }
        startReconciliationTimer()
        // Re-emits the current state, so a tablet that was re-plugged or
        // changed by hand while disconnected is brought back in line.
        monitor.stop()
        monitor.start()
    }

    /// Hand the tablet back after the grace period. A reconnect does not
    /// cancel this work: identity-aware release preserves the same physical
    /// tablet's override while still handing back a device left behind by a
    /// replacement client.
    func clientDisconnected(sessionGeneration: UInt64) {
        // StreamingServer advances sessionGeneration on disconnect (G -> G + 1),
        // while callers/tests may also pass the connected generation G directly.
        // Reject generations strictly older than the active client so a late
        // close from an earlier session never tears down its replacement, while
        // real disconnects (G or G + 1) always release cleanly.
        guard let active = activeClientGeneration, sessionGeneration >= active else { return }
        clientIsConnected = false
        activeClientGeneration = nil
        guard isMirroring else { return }
        // A reconnect followed by another disconnect before the first grace
        // timer fires must get a full grace window of its own; otherwise the
        // replacement client's tablet is handed back almost immediately.
        pendingRelease?.cancel()
        releaseGeneration &+= 1
        let generation = releaseGeneration
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.releaseGeneration == generation else { return }
                self.releaseAfterGrace()
            }
        }
        pendingRelease = work
        DispatchQueue.main.asyncAfter(deadline: .now() + releaseGrace, execute: work)
    }

    private func releaseAfterGrace() {
        pendingRelease = nil
        releaseGeneration &+= 1
        if clientIsConnected {
            // The session is still alive for the reconnected/replacement
            // endpoint. Keep monitor/reconciliation running and let the
            // filter decide which physical snapshots are not that client.
            filter.releaseDisconnectedClient()
            scheduleRestoreRetryIfNeeded()
            return
        }
        if isMirroring {
            isMirroring = false
            monitor.stop()
            stopReconciliationTimer()
        }
        // No active endpoint means there is no client identity to preserve;
        // clear the scope before queueing the conditional release so it is a
        // full hand-back.
        filter.setClientScope(nil)
        filter.releaseDisconnectedClient()
        scheduleRestoreRetryIfNeeded()
    }

    /// Server stopped or app quitting: hand the tablet back right away.
    func releaseNow() {
        pendingRelease?.cancel()
        pendingRelease = nil
        releaseGeneration &+= 1
        clientIsConnected = false
        activeClientGeneration = nil
        if isMirroring {
            isMirroring = false
            monitor.stop()
            stopReconciliationTimer()
        }
        // Even when the mirror is already inactive, a stranded snapshot may
        // still be waiting for its first successful hand-back. Stop/Quit is a
        // direct release opportunity, not only a timer retry.
        filter.setClientScope(nil)
        filter.release()
        scheduleRestoreRetryIfNeeded()
    }

    /// The release finds no tablet when the cable is already out, which
    /// would leave the tablet warm until the next session. Keep retrying
    /// while a saved setting is waiting; each try is one `adb devices`.
    /// Misses back off exponentially (see `restoreRetryDelay(failureCount:)`)
    /// and the streak resets on success, on `stopRestoreRetry()` (a new
    /// session taking the tablet over), or when no snapshot remains pending.
    private func scheduleRestoreRetryIfNeeded() {
        guard restoreRetry == nil, filter.hasPendingRestores else { return }
        let generation = restoreRetryGeneration
        let delay = Self.restoreRetryDelay(failureCount: restoreRetryFailures)
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.restoreRetryGeneration == generation else { return }
                self.restoreRetry = nil
                guard !self.isMirroring, self.filter.hasPendingRestores else {
                    self.restoreRetryFailures = 0
                    return
                }
                self.filter.release()
                self.filter.notifyWhenIdle { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.restoreRetryGeneration == generation else { return }
                        guard !self.isMirroring else { return }
                        if self.filter.hasPendingRestores {
                            self.restoreRetryFailures += 1
                            self.scheduleRestoreRetryIfNeeded()
                        } else {
                            self.restoreRetryFailures = 0
                        }
                    }
                }
            }
        }
        t.tolerance = 1.0
        RunLoop.main.add(t, forMode: .common)
        restoreRetry = t
    }

    private func stopRestoreRetry() {
        restoreRetryGeneration &+= 1
        restoreRetry?.invalidate()
        restoreRetry = nil
        restoreRetryFailures = 0
    }

    private func startReconciliationTimer() {
        guard reconciliationTimer == nil else { return }
        let t = Timer(timeInterval: Self.reconciliationInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isMirroring, self.clientIsConnected else { return }
                if self.filter.needsReconciliation { self.monitor.reconcile() }
                // Ownership transfer can leave an unreachable prior tablet
                // pending. Unlike the active tablet's own snapshot, foreign
                // snapshots must keep being handed back during the session.
                if self.filter.hasPendingRestoresOutsideActiveClient {
                    self.filter.releaseDisconnectedClient()
                }
            }
        }
        t.tolerance = 1.0
        RunLoop.main.add(t, forMode: .common)
        reconciliationTimer = t
    }

    private func stopReconciliationTimer() {
        reconciliationTimer?.invalidate()
        reconciliationTimer = nil
    }

    deinit {
        pendingRelease?.cancel()
        restoreRetry?.invalidate()
        reconciliationTimer?.invalidate()
    }

    /// Server teardown has already queued the release. Allow time for the
    /// several adb round trips needed to hand back the panel on a live tablet.
    func finishReleaseForTermination(timeout: TimeInterval = 10) async {
        stopRestoreRetry()
        let finished = await filter.awaitIdle(timeout: timeout)
        if !finished {
            debugLog("NightShift: quit restore timed out; pending settings will be retried at launch")
        }
    }
}

import SwiftUI
import XCTest
@testable import SideScreen

private final class Counter {
    var value = 0
}

extension XCTestCase {
    /// Pump the main run loop so main-queue timers/work items fire.
    @MainActor
    func pumpRunLoop(seconds: TimeInterval) async {
        let exp = expectation(description: "pump \(seconds)")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: seconds + 5)
    }
}

// MARK: - IdleSleepMonitor (event-driven grace timer, no poll tick)

final class IdleSleepMonitorEfficiencyTests: XCTestCase {
    @MainActor
    func testStartArmsGraceTimerWhenNoClientConnected() async {
        let pauses = Counter()
        let monitor = IdleSleepMonitor(
            isClientConnected: { false },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.25
        )
        monitor.start()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 1)
        monitor.stop()
    }

    @MainActor
    func testDisconnectNoteArmsGraceTimer() async {
        let pauses = Counter()
        var connected = true
        let monitor = IdleSleepMonitor(
            isClientConnected: { connected },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.25
        )
        monitor.start()
        connected = false
        monitor.noteClientDisconnected()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 1)
        monitor.stop()
    }

    @MainActor
    func testDoesNotPauseBeforeGraceElapses() async {
        let pauses = Counter()
        let monitor = IdleSleepMonitor(
            isClientConnected: { false },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.5
        )
        monitor.start()
        await pumpRunLoop(seconds: 0.2)
        XCTAssertEqual(pauses.value, 0)
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 1)
        monitor.stop()
    }

    @MainActor
    func testNoteClientConnectedCancelsPendingPause() async {
        let pauses = Counter()
        var connected = true
        let monitor = IdleSleepMonitor(
            isClientConnected: { connected },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.25
        )
        monitor.start()
        connected = false
        monitor.noteClientDisconnected()
        connected = true
        monitor.noteClientConnected()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 0)
        monitor.stop()
    }

    @MainActor
    func testNoDuplicatePauseWhileAlreadyPaused() async {
        let pauses = Counter()
        var connected = true
        let monitor = IdleSleepMonitor(
            isClientConnected: { connected },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.25
        )
        monitor.start()
        connected = false
        monitor.noteClientDisconnected()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 1)
        // Repeated disconnect reports while paused must not re-arm or re-pause.
        monitor.noteClientDisconnected()
        monitor.noteClientDisconnected()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 1)
        monitor.stop()
    }

    @MainActor
    func testStopCancelsPendingPause() async {
        let pauses = Counter()
        let monitor = IdleSleepMonitor(
            isClientConnected: { false },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.25
        )
        monitor.start()
        monitor.stop()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 0)
    }

    @MainActor
    func testConnectedAtStartNeverPauses() async {
        let pauses = Counter()
        let monitor = IdleSleepMonitor(
            isClientConnected: { true },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.25
        )
        monitor.start()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 0)
        monitor.stop()
    }

    @MainActor
    func testSecondDisconnectAfterReconnectPausesAgain() async {
        let pauses = Counter()
        var connected = true
        let monitor = IdleSleepMonitor(
            isClientConnected: { connected },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.25
        )
        monitor.start()
        connected = false
        monitor.noteClientDisconnected()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 1)
        connected = true
        monitor.noteClientConnected()
        connected = false
        monitor.noteClientDisconnected()
        await pumpRunLoop(seconds: 0.6)
        XCTAssertEqual(pauses.value, 2)
        monitor.stop()
    }

    @MainActor
    func testDroppingMonitorBeforeGraceDoesNotPause() async {
        let pauses = Counter()
        var monitor: IdleSleepMonitor? = IdleSleepMonitor(
            isClientConnected: { false },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.15
        )
        monitor?.start()
        monitor = nil
        await pumpRunLoop(seconds: 0.3)
        XCTAssertEqual(pauses.value, 0)
    }

    @MainActor
    func testDisconnectWhileStoppedDoesNotSeedStaleIdleTimestamp() async {
        let pauses = Counter()
        var connected = true
        let monitor = IdleSleepMonitor(
            isClientConnected: { connected },
            pause: { pauses.value += 1 },
            resume: {},
            graceSecs: 0.5
        )
        // Disconnect reported while stopped must be ignored so a later
        // real disconnect still gets its full grace window.
        monitor.noteClientDisconnected()
        monitor.start()
        connected = false
        monitor.noteClientDisconnected()
        await pumpRunLoop(seconds: 0.2)
        XCTAssertEqual(pauses.value, 0)
        await pumpRunLoop(seconds: 0.5)
        XCTAssertEqual(pauses.value, 1)
        monitor.stop()
    }
}

// MARK: - NightShift backoff + restore-off poll budget

final class NightShiftBackoffTests: XCTestCase {
    func testRestoreRetryDelayBacksOffExponentiallyToCap() {
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: 0), 15, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: 1), 30, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: 2), 60, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: 3), 120, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: 4), 240, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: 5), 300, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: 9), 300, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryDelay(failureCount: -3), 15, accuracy: 0.001)
    }

    func testRestoreRetryBaseAndCap() {
        XCTAssertEqual(NightShiftMirror.restoreRetryInterval, 15, accuracy: 0.001)
        XCTAssertEqual(NightShiftMirror.restoreRetryMaxInterval, 300, accuracy: 0.001)
    }

    func testRestoreOffPollKeepsThreeSecondCeilingWithFewerSpawns() {
        XCTAssertEqual(NightShiftTabletFilter.restoreOffPollInterval, 0.25, accuracy: 0.001)
        XCTAssertEqual(NightShiftTabletFilter.restoreOffPollAttempts, 12)
        let ceiling = NightShiftTabletFilter.restoreOffPollInterval
            * Double(NightShiftTabletFilter.restoreOffPollAttempts)
        XCTAssertEqual(ceiling, 3.0, accuracy: 0.001)
    }
}

// MARK: - Subprocess / interface caches

final class SubprocessAndInterfaceCacheTests: XCTestCase {
    func testADBDevicesOutputCacheTTLIsThreeSeconds() {
        XCTAssertEqual(StatusDetector.devicesOutputCacheTTL, 3, accuracy: 0.001)
    }

    func testADBPathCacheTTLIsSixtySeconds() {
        XCTAssertEqual(StatusDetector.adbPathCacheTTL, 60, accuracy: 0.001)
    }

    func testCacheInvalidationIsSafeAndResolutionStillWorks() {
        StatusDetector.invalidateDevicesOutputCache()
        StatusDetector.invalidateADBPathCache()
        let first = StatusDetector.adbExecutablePath()
        let second = StatusDetector.adbExecutablePath()
        XCTAssertEqual(first, second)
    }

    func testLANPreferredHostsCacheTTLIsThreeSeconds() {
        XCTAssertEqual(LANAddressResolver.preferredHostsCacheTTL, 3, accuracy: 0.001)
    }

    func testLANPreferredHostsCacheServesConsistentDuplicatesFreeResults() {
        LANAddressResolver.invalidatePreferredHostsCache()
        let first = LANAddressResolver.preferredHosts()
        let second = LANAddressResolver.preferredHosts()
        XCTAssertEqual(first, second)
        XCTAssertEqual(Set(first).count, first.count)
    }
}

// MARK: - PairedDeviceStore raw-data cache

final class PairedDeviceStoreCacheTests: XCTestCase {
    private var defaults: UserDefaults!
    private var store: PairedDeviceStore!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "PairedDeviceStoreCacheTests")!
        defaults.removePersistentDomain(forName: "PairedDeviceStoreCacheTests")
        store = PairedDeviceStore(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "PairedDeviceStoreCacheTests")
        defaults = nil
        store = nil
        super.tearDown()
    }

    func testLoadReflectsExternalBlobChange() {
        store.upsert(name: "Tablet-A", lastConnected: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(store.all().map(\.name), ["Tablet-A"])

        let external = [PairedDevice(name: "Tablet-B", lastConnected: Date(timeIntervalSince1970: 200))]
        defaults.set(try! JSONEncoder().encode(external), forKey: PairedDeviceStore.userDefaultsKey)
        XCTAssertEqual(store.all().map(\.name), ["Tablet-B"])
    }

    func testRepeatedLoadsAndClearInvalidateCache() {
        store.upsert(name: "Tablet-A", lastConnected: Date(timeIntervalSince1970: 100))
        store.upsert(name: "Tablet-B", lastConnected: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(store.all().map(\.name), ["Tablet-B", "Tablet-A"])
        XCTAssertEqual(store.all().map(\.name), ["Tablet-B", "Tablet-A"])

        store.clear()
        XCTAssertTrue(store.all().isEmpty)

        store.upsert(name: "Tablet-C", lastConnected: Date(timeIntervalSince1970: 300))
        XCTAssertEqual(store.all().map(\.name), ["Tablet-C"])
    }

    func testUndecodableBlobIsNotCachedDestructively() {
        let corrupt = Data("this is not json".utf8)
        defaults.set(corrupt, forKey: PairedDeviceStore.userDefaultsKey)
        XCTAssertTrue(store.all().isEmpty)
        XCTAssertTrue(store.all().isEmpty)
        XCTAssertEqual(defaults.data(forKey: PairedDeviceStore.userDefaultsKey), corrupt)

        let valid = [PairedDevice(name: "Tablet-D", lastConnected: Date(timeIntervalSince1970: 400))]
        defaults.set(try! JSONEncoder().encode(valid), forKey: PairedDeviceStore.userDefaultsKey)
        XCTAssertEqual(store.all().map(\.name), ["Tablet-D"])
    }
}

// MARK: - AsyncDebugLogger stdout gate + pinned formatter

final class AsyncDebugLoggerGateTests: XCTestCase {
    func testDebugBuildsAlwaysMirrorToStdout() {
        XCTAssertTrue(AsyncDebugLogger.shouldWriteToStdout(environment: [:], isDebugBuild: true))
        XCTAssertTrue(AsyncDebugLogger.shouldWriteToStdout(
            environment: ["SIDESCREEN_STDOUT_LOG": "0"], isDebugBuild: true))
    }

    func testReleaseBuildsMirrorOnlyWithOptIn() {
        XCTAssertTrue(AsyncDebugLogger.shouldWriteToStdout(
            environment: ["SIDESCREEN_STDOUT_LOG": "1"], isDebugBuild: false))
        XCTAssertFalse(AsyncDebugLogger.shouldWriteToStdout(environment: [:], isDebugBuild: false))
        XCTAssertFalse(AsyncDebugLogger.shouldWriteToStdout(
            environment: ["SIDESCREEN_STDOUT_LOG": "0"], isDebugBuild: false))
        XCTAssertFalse(AsyncDebugLogger.shouldWriteToStdout(
            environment: ["SIDESCREEN_STDOUT_LOG": "yes"], isDebugBuild: false))
    }

    func testTimestampFormatterIsPinnedToPosixLocaleAndCurrentZone() {
        let formatter = AsyncDebugLogger.timestampFormatter
        XCTAssertEqual(formatter.locale?.identifier, "en_US_POSIX")
        XCTAssertEqual(formatter.timeZone, TimeZone.current)
    }

    func testLoggerCapturesStdoutDecisionAtInit() {
        let logger = AsyncDebugLogger(directoryURL: FileManager.default.temporaryDirectory)
        XCTAssertEqual(logger.writeToStdout, AsyncDebugLogger.isDebugBuild)
        // `swift test` is a DEBUG build, so entries still mirror to stdout here.
        XCTAssertTrue(logger.writeToStdout)
    }
}

// MARK: - NativeBrightnessController debounced persist

final class NativeBrightnessDebounceTests: XCTestCase {
    private func makeSuite() -> UserDefaults {
        let suiteName = "NativeBrightnessDebounceTests"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        return suite
    }

    @MainActor
    func testPersistIsDebouncedButLevelIsImmediate() async {
        let suite = makeSuite()
        defer { suite.removePersistentDomain(forName: "NativeBrightnessDebounceTests") }
        let controller = NativeBrightnessController(defaults: suite)
        XCTAssertEqual(controller.level, 255)
        XCTAssertNil(suite.object(forKey: NativeBrightnessController.defaultsKey))

        controller.setLevel(100)
        XCTAssertEqual(controller.level, 100)
        XCTAssertNil(suite.object(forKey: NativeBrightnessController.defaultsKey))

        await pumpRunLoop(seconds: 0.5)
        XCTAssertEqual(suite.integer(forKey: NativeBrightnessController.defaultsKey), 100)
    }

    func testFlushPersistsSynchronously() {
        let suite = makeSuite()
        defer { suite.removePersistentDomain(forName: "NativeBrightnessDebounceTests") }
        let controller = NativeBrightnessController(defaults: suite)
        controller.setLevel(90)
        XCTAssertNil(suite.object(forKey: NativeBrightnessController.defaultsKey))
        controller.flushPersistedLevel()
        XCTAssertEqual(suite.integer(forKey: NativeBrightnessController.defaultsKey), 90)
    }

    func testSetLevelClampsAndOnlyNotifiesOnChange() {
        let suite = makeSuite()
        defer { suite.removePersistentDomain(forName: "NativeBrightnessDebounceTests") }
        let controller = NativeBrightnessController(defaults: suite)
        var notified: [UInt8] = []
        controller.onBrightness = { notified.append($0) }
        controller.setLevel(255) // already at max: no notify
        XCTAssertTrue(notified.isEmpty)
        XCTAssertEqual(controller.setLevel(3), 8)
        XCTAssertEqual(notified, [8])
        controller.flushPersistedLevel()
    }
}

// MARK: - BrightnessMenuItemView drag throttle

final class BrightnessMenuThrottleTests: XCTestCase {
    @MainActor
    func testContinuousDragSendsAreThrottledAndFlushDeliversLatest() {
        let view = BrightnessMenuItemView(level: 128)
        var received: [UInt8] = []
        view.onChange = { received.append($0) }
        let slider = view.subviews.compactMap { $0 as? NSSlider }.first
        XCTAssertNotNil(slider)
        guard let slider else { return }

        func drag(to value: Double) {
            slider.doubleValue = value
            slider.sendAction(slider.action, to: slider.target)
        }

        drag(to: 200)
        XCTAssertEqual(received, [200])

        // Rapid follow-up ticks are coalesced instead of sent per tick.
        drag(to: 210)
        drag(to: 220)
        drag(to: 230)
        XCTAssertEqual(received, [200])

        view.flushPendingSend()
        XCTAssertEqual(received, [200, 230])

        // A second flush with nothing pending is a no-op.
        view.flushPendingSend()
        XCTAssertEqual(received, [200, 230])
        XCTAssertEqual(BrightnessMenuItemView.sendThrottleSeconds, 0.05, accuracy: 0.001)

        // Removing from window (menu dismiss) flushes a throttled drag value.
        drag(to: 150)
        view.viewDidMoveToWindow()
        XCTAssertEqual(received, [200, 230, 150])
    }

    @MainActor
    func testBrightnessMonitorStartStopAndMinimumIntervalSafety() async {
        let monitor = BrightnessMonitor(prefsPath: "/nonexistent/betterdisplay.plist", pollS: 0)
        monitor.start()
        monitor.start() // idempotent
        await pumpRunLoop(seconds: 0.1)
        monitor.stop()
        monitor.stop() // idempotent
    }
}

// MARK: - SettingsWindowController lazy attach / detach

final class SettingsWindowDetachTests: XCTestCase {
    @MainActor
    func testWindowStartsDeferredWithoutHostingViewThenAttachesAndDetachesOnClose() async {
        let suite = "SettingsWindowDetachTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DisplaySettings(defaults: defaults, keyPrefix: "SideScreenTest_")
        let controller = SettingsWindowController(
            settings: settings,
            runtime: DisplayRuntimeState(),
            performance: DisplayPerformanceState()
        )
        // `NSWindow.contentView` auto-creates a plain view on read, so the
        // meaningful observable is "no SwiftUI hosting view attached".
        XCTAssertFalse(controller.isHostingViewAttached)
        XCTAssertFalse(controller.window?.contentView is NSHostingView<SettingsView>)

        controller.attachHostingViewIfNeeded()
        XCTAssertTrue(controller.window?.contentView is NSHostingView<SettingsView>)
        XCTAssertTrue(controller.isHostingViewAttached)

        var hiddenCount = 0
        controller.onWindowHidden = { hiddenCount += 1 }

        // Temporary order-out (e.g. Cmd-H hide, miniaturize) must NOT detach
        // the hosting view, or restoring the window would show it blank.
        controller.window?.orderOut(nil)
        await pumpRunLoop(seconds: 0.05)
        XCTAssertTrue(controller.isHostingViewAttached)
        XCTAssertEqual(hiddenCount, 0)

        // Real window close defers SwiftUI dismantle to the next main turn.
        if let window = controller.window {
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        }
        // Still attached synchronously during windowWillClose.
        XCTAssertTrue(controller.isHostingViewAttached)
        await pumpRunLoop(seconds: 0.05)
        XCTAssertFalse(controller.window?.contentView is NSHostingView<SettingsView>)
        XCTAssertFalse(controller.isHostingViewAttached)
        XCTAssertEqual(hiddenCount, 1)

        // Idempotent: a second detach is a no-op.
        controller.detachHostingViewIfNeeded()
        XCTAssertEqual(hiddenCount, 1)

        // Reopening rebuilds the hosting view for a clean refresh, and an
        // immediate attach cancels any pending close detach.
        controller.attachHostingViewIfNeeded()
        XCTAssertTrue(controller.window?.contentView is NSHostingView<SettingsView>)
        XCTAssertTrue(controller.isHostingViewAttached)
        if let window = controller.window {
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        }
        controller.attachHostingViewIfNeeded()
        await pumpRunLoop(seconds: 0.05)
        XCTAssertTrue(controller.isHostingViewAttached)
        XCTAssertEqual(hiddenCount, 1)

        controller.detachHostingViewIfNeeded()
        XCTAssertEqual(hiddenCount, 2)
    }

    @MainActor
    func testDeminiaturizeReFiresOnWindowPresentedWhileHostingViewAttached() {
        let suite = "SettingsWindowDeminiaturizeTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DisplaySettings(defaults: defaults, keyPrefix: "SideScreenTest_")
        let controller = SettingsWindowController(
            settings: settings,
            runtime: DisplayRuntimeState(),
            performance: DisplayPerformanceState()
        )
        var presentedCount = 0
        controller.onWindowPresented = { presentedCount += 1 }

        // Before attach, deminiaturize must not claim the window is presented.
        if let window = controller.window {
            controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        }
        XCTAssertEqual(presentedCount, 0)

        controller.attachHostingViewIfNeeded()
        if let window = controller.window {
            controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        }
        XCTAssertEqual(presentedCount, 1)

        controller.detachHostingViewIfNeeded()
    }
}

// MARK: - WirelessSectionModel pairing-token cache

final class WirelessSectionModelTokenCacheTests: XCTestCase {
    @MainActor
    func testQRRefreshLoadsPairingTokenOnceWhenServerStopped() async {
        _ = NSApplication.shared
        let model = WirelessSectionModel()
        let lock = NSLock()
        var loads = 0
        let token = WirelessAuth.generateToken()
        model.loadToken = {
            lock.lock()
            loads += 1
            lock.unlock()
            return token
        }
        let suite = "WirelessSectionModelTokenCacheTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DisplaySettings(defaults: defaults, keyPrefix: "SideScreenTest_")
        settings.connectionMode = .wireless

        // No consent: opening/refreshing the pairing UI cannot read or mint
        // a credential, even when legacy preferences select wireless.
        model.refreshQR(settings: settings)
        await pumpRunLoop(seconds: 0.2)
        XCTAssertEqual(lock.withLock { loads }, 0)
        XCTAssertNil(model.qrImage)

        settings.setUnencryptedWirelessConsent(true)
        model.refreshQR(settings: settings)
        await pumpRunLoop(seconds: 0.2)
        let firstLoads = lock.withLock { loads }
        XCTAssertEqual(firstLoads, 1)

        // A second 5 s QR tick reuses the cached token instead of paying
        // another synchronous Keychain read.
        model.refreshQR(settings: settings)
        await pumpRunLoop(seconds: 0.2)
        let secondLoads = lock.withLock { loads }
        XCTAssertEqual(secondLoads, 1)

        settings.setUnencryptedWirelessConsent(false)
        model.refreshQR(settings: settings)
        XCTAssertNil(model.qrImage)
        await pumpRunLoop(seconds: 0.2)
        XCTAssertEqual(lock.withLock { loads }, 1)
    }
}

// MARK: - AppDelegate status-timer lifecycle, stats rounding, bounds cache

final class AppDelegateTimerLifecycleTests: XCTestCase {
    @MainActor
    func testStatusTimerArmsOnlyWhileRunningOrWindowVisible() {
        let app = AppDelegate()
        XCTAssertNil(app.statusRefreshTimer)

        app.updateStatusRefreshTimer()
        XCTAssertNil(app.statusRefreshTimer)

        app.runtime.isRunning = true
        app.updateStatusRefreshTimer()
        XCTAssertNotNil(app.statusRefreshTimer)
        let armed = app.statusRefreshTimer

        // Idempotent: re-arming keeps the single existing timer.
        app.updateStatusRefreshTimer()
        XCTAssertTrue(app.statusRefreshTimer === armed)

        app.runtime.isRunning = false
        app.updateStatusRefreshTimer()
        XCTAssertNil(app.statusRefreshTimer)
    }

    func testStatusRefreshIntervalPolicy() {
        // Visible settings always use the 2 s checklist cadence.
        XCTAssertEqual(
            AppDelegate.statusRefreshInterval(
                settingsVisible: true, running: false, connectionMode: .usb, repairingReplug: false
            ),
            2
        )
        XCTAssertEqual(
            AppDelegate.statusRefreshInterval(
                settingsVisible: true, running: true, connectionMode: .wireless, repairingReplug: false
            ),
            2
        )
        // Hidden USB running uses the 10 s background cadence, or 2 s during
        // the short post-replug recovery window.
        XCTAssertEqual(
            AppDelegate.statusRefreshInterval(
                settingsVisible: false, running: true, connectionMode: .usb, repairingReplug: false
            ),
            10
        )
        XCTAssertEqual(
            AppDelegate.statusRefreshInterval(
                settingsVisible: false, running: true, connectionMode: .usb, repairingReplug: true
            ),
            2
        )
        // Hidden wireless has no background work; stopped hosts own no timer.
        XCTAssertNil(
            AppDelegate.statusRefreshInterval(
                settingsVisible: false, running: true, connectionMode: .wireless, repairingReplug: false
            )
        )
        XCTAssertNil(
            AppDelegate.statusRefreshInterval(
                settingsVisible: false, running: false, connectionMode: .usb, repairingReplug: false
            )
        )
    }

    @MainActor
    func testHiddenUSBRunningUsesTenSecondTimer() {
        let app = AppDelegate()
        defer { app.stopStatusRefreshTimerIfNeeded() }
        app.settings.connectionMode = .usb
        app.runtime.isRunning = true
        app.updateStatusRefreshTimer()
        XCTAssertEqual(app.statusRefreshTimer?.timeInterval ?? 0, 10, accuracy: 0.001)
    }

    @MainActor
    func testHiddenWirelessRunningOwnsNoStatusTimer() {
        let app = AppDelegate()
        defer { app.stopStatusRefreshTimerIfNeeded() }
        app.settings.connectionMode = .wireless
        app.runtime.isRunning = true
        app.updateStatusRefreshTimer()
        XCTAssertNil(app.statusRefreshTimer)

        // Switching a running hidden USB host to wireless stops its timer.
        app.settings.connectionMode = .usb
        app.updateStatusRefreshTimer()
        XCTAssertNotNil(app.statusRefreshTimer)
        app.settings.connectionMode = .wireless
        app.updateStatusRefreshTimer()
        XCTAssertNil(app.statusRefreshTimer)
    }

    @MainActor
    func testReplugRecoveryUsesTwoSecondTimerAndExpiresBackToTenSeconds() {
        let app = AppDelegate()
        defer { app.stopStatusRefreshTimerIfNeeded() }
        app.settings.connectionMode = .usb
        app.runtime.isRunning = true
        app.updateStatusRefreshTimer()
        XCTAssertEqual(app.statusRefreshTimer?.timeInterval ?? 0, 10, accuracy: 0.001)

        app.usbReplugRecoveryUntil = .now + .seconds(8)
        app.updateStatusRefreshTimer()
        XCTAssertEqual(app.statusRefreshTimer?.timeInterval ?? 0, 2, accuracy: 0.001)

        // An expired recovery window is cleared and returns to 10 s.
        app.usbReplugRecoveryUntil = .now - .seconds(1)
        app.updateStatusRefreshTimer()
        XCTAssertNil(app.usbReplugRecoveryUntil)
        XCTAssertEqual(app.statusRefreshTimer?.timeInterval ?? 0, 10, accuracy: 0.001)
    }

    @MainActor
    func testUSBDisconnectRecoveryArmsTwoSecondTimerForHiddenUSBHostOnly() {
        let app = AppDelegate()
        defer { app.stopStatusRefreshTimerIfNeeded() }
        app.settings.connectionMode = .usb
        app.runtime.isRunning = true
        app.updateStatusRefreshTimer()
        XCTAssertEqual(app.statusRefreshTimer?.timeInterval ?? 0, 10, accuracy: 0.001)

        app.beginUSBDisconnectRecovery(refreshImmediately: false)
        XCTAssertNotNil(app.usbReplugRecoveryUntil)
        XCTAssertEqual(app.statusRefreshTimer?.timeInterval ?? 0, 2, accuracy: 0.001)

        // Wireless mode must ignore USB disconnect recovery and keep zero timer.
        app.usbReplugRecoveryUntil = nil
        app.settings.connectionMode = .wireless
        app.updateStatusRefreshTimer()
        app.beginUSBDisconnectRecovery(refreshImmediately: false)
        XCTAssertNil(app.usbReplugRecoveryUntil)
        XCTAssertNil(app.statusRefreshTimer)
    }

    func testPerformanceRoundingToTenths() {
        XCTAssertEqual(AppDelegate.roundedPerformanceValue(60.04), 60.0, accuracy: 0.0001)
        XCTAssertEqual(AppDelegate.roundedPerformanceValue(60.06), 60.1, accuracy: 0.0001)
        XCTAssertEqual(AppDelegate.roundedPerformanceValue(12.34), 12.3, accuracy: 0.0001)
        XCTAssertEqual(AppDelegate.roundedPerformanceValue(12.36), 12.4, accuracy: 0.0001)
        XCTAssertEqual(AppDelegate.roundedPerformanceValue(0), 0, accuracy: 0.0001)
    }
}

final class DisplayBoundsCacheTests: XCTestCase {
    func testMainDisplayBoundsAreServedAndCachedConsistently() {
        let cache = DisplayBoundsCache()
        let main = CGMainDisplayID()
        let first = cache.bounds(for: main)
        XCTAssertFalse(first.isNull)
        XCTAssertEqual(first, CGDisplayBounds(main))
        XCTAssertEqual(cache.bounds(for: main), first)
        cache.invalidate()
        XCTAssertEqual(cache.bounds(for: main), CGDisplayBounds(main))
    }

    func testUnknownDisplayIDPassesThroughConsistently() {
        // `CGDisplayBounds(0)` resolves to the main display on macOS rather
        // than null; the cache must at least serve it consistently and never
        // diverge from the IPC answer.
        let cache = DisplayBoundsCache()
        XCTAssertEqual(cache.bounds(for: 0), CGDisplayBounds(0))
        XCTAssertEqual(cache.bounds(for: 0), CGDisplayBounds(0))
        cache.invalidate()
        XCTAssertEqual(cache.bounds(for: 0), CGDisplayBounds(0))
    }
}

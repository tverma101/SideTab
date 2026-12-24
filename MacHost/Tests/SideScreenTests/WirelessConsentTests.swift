import XCTest
@testable import SideScreen

final class WirelessConsentTests: XCTestCase {
    @MainActor
    func testLegacyStartupRequiresExplicitConsentAndResetRevokesIt() {
        let suite = "WirelessConsentTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("wireless", forKey: "Test_connectionMode")
        defaults.set("wireless", forKey: "Test_startupMode")
        defaults.set(true, forKey: "Test_autoStartStreamingOnLaunch")

        let settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        XCTAssertEqual(settings.connectionMode, .wireless)
        XCTAssertEqual(settings.startupMode, .wireless)
        XCTAssertTrue(settings.autoStartStreamingOnLaunch)
        XCTAssertFalse(settings.permitsConnection(mode: settings.startupMode.resolved(lastUsed: settings.connectionMode)))
        XCTAssertTrue(settings.permitsConnection(mode: .usb))

        settings.setUnencryptedWirelessConsent(true)
        XCTAssertTrue(settings.permitsConnection(mode: .wireless))
        let restored = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        XCTAssertTrue(restored.permitsConnection(mode: restored.startupMode.resolved(lastUsed: restored.connectionMode)))

        var revocations = 0
        restored.onWirelessConsentRevoked = { revocations += 1 }
        restored.resetToDefaults()
        XCTAssertEqual(revocations, 1)
        XCTAssertEqual(restored.connectionMode, .usb)
        XCTAssertFalse(restored.permitsConnection(mode: .wireless))
        XCTAssertFalse(DisplaySettings(defaults: defaults, keyPrefix: "Test_")
            .allowsUnencryptedWireless)
    }

    @MainActor
    func testWirelessConsentCanBeRevokedWithoutSelectingWirelessAgain() {
        let suite = "WirelessConsentTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")

        XCTAssertFalse(settings.showsWirelessConsentDisclosure)
        settings.connectionMode = .wireless
        XCTAssertTrue(settings.showsWirelessConsentDisclosure)
        settings.setUnencryptedWirelessConsent(true)
        settings.connectionMode = .usb
        settings.startupMode = .usb
        settings.autoStartStreamingOnLaunch = false
        XCTAssertTrue(settings.showsWirelessConsentDisclosure,
                      "The Disable button remains available while using USB")
        settings.setUnencryptedWirelessConsent(false)
        XCTAssertFalse(settings.showsWirelessConsentDisclosure)
        XCTAssertTrue(settings.permitsConnection(mode: .usb))

        settings.startupMode = .wireless
        settings.autoStartStreamingOnLaunch = true
        XCTAssertTrue(settings.showsWirelessConsentDisclosure)
    }

    @MainActor
    func testWirelessStartAndPublicationAreGatedWhileUSBIsNot() throws {
        let suite = "WirelessConsentTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppDelegate()
        app.settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        app.settings.connectionMode = .wireless
        app.settings.onWirelessConsentRevoked = { [weak app] in app?.handleWirelessConsentRevoked() }
        let candidate = StreamingServer(port: 0, controlPort: 0)
        let token = Data(repeating: 0x23, count: 32)

        // Exercise the actual startup latch and server publication, with
        // synthetic credentials and no virtual display or listening sockets.
        XCTAssertNil(app.beginStart())
        XCTAssertFalse(app.publishStreamingServer(candidate, mode: .wireless,
                                                   loadedPairingToken: token,
                                                   loadRevision: app.pairingStartupRevision))
        XCTAssertNil(app.streamingServer)
        XCTAssertNil(candidate.expectedAuthToken)
        // Socket-owner API independently fails closed before networkQueue.
        XCTAssertFalse(candidate.start(wireless: true))

        app.settings.setUnencryptedWirelessConsent(true)
        let (oldAttempt, mode) = try XCTUnwrap(app.beginStart())
        XCTAssertTrue(app.canContinueStart(oldAttempt, mode: mode))
        // The mode selector has changed but its asynchronous observer has not
        // delivered yet. Revocation must cancel the latched wireless attempt.
        app.settings.connectionMode = .usb
        app.settings.setUnencryptedWirelessConsent(false)
        XCTAssertFalse(app.canContinueStart(oldAttempt, mode: mode))
        XCTAssertFalse(app.publishStreamingServer(candidate, mode: .wireless,
                                                   loadedPairingToken: token,
                                                   loadRevision: app.pairingStartupRevision))

        app.settings.connectionMode = .wireless
        app.settings.setUnencryptedWirelessConsent(true)
        XCTAssertFalse(app.canContinueStart(oldAttempt, mode: mode))
        let (newAttempt, newMode) = try XCTUnwrap(app.beginStart())
        XCTAssertTrue(app.canContinueStart(newAttempt, mode: newMode))
        XCTAssertTrue(app.publishStreamingServer(candidate, mode: .wireless,
                                                  loadedPairingToken: token,
                                                  loadRevision: app.pairingStartupRevision))
        XCTAssertEqual(candidate.expectedAuthToken, token)

        app.settings.setUnencryptedWirelessConsent(false)
        XCTAssertNil(app.streamingServer)
        XCTAssertFalse(app.canContinueStart(newAttempt, mode: newMode))
        let usb = AppDelegate()
        usb.settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        usb.settings.connectionMode = .usb
        let (usbAttempt, usbMode) = try XCTUnwrap(usb.beginStart())
        XCTAssertTrue(usb.canContinueStart(usbAttempt, mode: usbMode))
        usb.settings.onWirelessConsentRevoked = { [weak usb] in usb?.handleWirelessConsentRevoked() }
        usb.settings.setUnencryptedWirelessConsent(true)
        usb.settings.setUnencryptedWirelessConsent(false)
        XCTAssertTrue(usb.canContinueStart(usbAttempt, mode: usbMode))
        let usbServer = StreamingServer(port: 0, controlPort: 0)
        XCTAssertTrue(usb.publishStreamingServer(usbServer, mode: .usb,
                                                 loadedPairingToken: token,
                                                 loadRevision: usb.pairingStartupRevision))
        XCTAssertNil(usbServer.expectedAuthToken)
    }

    @MainActor
    func testPairedTabletCannotSwitchAnUnconsentedUSBHost() async throws {
        let suite = "WirelessConsentTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        settings.connectionMode = .usb
        let app = AppDelegate()
        app.settings = settings
        app.pairedDeviceStore = PairedDeviceStore(defaults: defaults)
        app.pairedDeviceStore.upsert(name: "Synthetic Tablet", lastConnected: Date())
        let usb = StreamingServer(port: 0, controlPort: 0)
        XCTAssertTrue(app.publishStreamingServer(usb, mode: .usb,
                                                 loadedPairingToken: nil,
                                                 loadRevision: app.pairingStartupRevision))

        var replies: [Bool] = []
        app.answerWirelessRequest(from: "Synthetic Tablet", server: usb) { replies.append($0) }
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(settings.connectionMode, .usb)
        XCTAssertTrue(app.streamingServer === usb)

        // Consent turns the same request into an accepted switch.
        settings.setUnencryptedWirelessConsent(true)
        app.answerWirelessRequest(from: "Synthetic Tablet", server: usb) { replies.append($0) }
        XCTAssertEqual(replies, [false, true])
        for _ in 0..<50 where settings.connectionMode == .usb {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(settings.connectionMode, .wireless)
    }

    @MainActor
    func testChoosingWirelessModeRequiresConsent() {
        let suite = "WirelessConsentTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppDelegate()
        app.settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        app.settings.connectionMode = .usb
        let usb = StreamingServer(port: 0, controlPort: 0)
        XCTAssertTrue(app.publishStreamingServer(usb, mode: .usb,
                                                 loadedPairingToken: nil,
                                                 loadRevision: app.pairingStartupRevision))

        // Selecting Wireless without consent must not stop a running USB host.
        XCTAssertFalse(app.chooseWirelessMode())
        XCTAssertEqual(app.settings.connectionMode, .usb)
        XCTAssertTrue(app.streamingServer === usb)

        app.settings.setUnencryptedWirelessConsent(true)
        XCTAssertTrue(app.chooseWirelessMode())
        XCTAssertEqual(app.settings.connectionMode, .wireless)
    }
}

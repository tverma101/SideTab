import XCTest
@testable import SideScreen

final class WirelessAuthTests: XCTestCase {
    func testTokenIs32Bytes() {
        let token = WirelessAuth.generateToken()
        XCTAssertEqual(token.count, 32)
    }

    func testTwoTokensDiffer() {
        let a = WirelessAuth.generateToken()
        let b = WirelessAuth.generateToken()
        XCTAssertNotEqual(a, b, "Random token collision is astronomically unlikely")
    }

    func testTokenBytesHaveEntropy() {
        let token = WirelessAuth.generateToken()
        let unique = Set(token)
        XCTAssertGreaterThan(unique.count, 15)
    }

    func testPersistAndLoad() {
        let suite = "WirelessAuthTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let original = WirelessAuth.generateToken()
        WirelessAuth.persist(original, defaults: defaults)
        let loaded = WirelessAuth.load(defaults: defaults)
        XCTAssertEqual(loaded, original)
    }

    func testLoadOrCreateGeneratesIfMissing() {
        let suite = "WirelessAuthTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let first = WirelessAuth.loadOrCreate(defaults: defaults)
        let second = WirelessAuth.loadOrCreate(defaults: defaults)
        XCTAssertEqual(first, second, "loadOrCreate must return the persisted value on second call")
        XCTAssertEqual(first.count, 32)
    }

    func testResetMintsAndPersistsReplacement() throws {
        let suite = "WirelessAuthTests-Reset-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let oldToken = WirelessAuth.loadOrCreate(defaults: defaults)
        let freshToken = try XCTUnwrap(WirelessAuth.reset(defaults: defaults))
        XCTAssertNotEqual(oldToken, freshToken)
        XCTAssertEqual(freshToken.count, 32)
        XCTAssertEqual(WirelessAuth.load(defaults: defaults), freshToken)
        XCTAssertEqual(WirelessAuth.loadOrCreate(defaults: defaults), freshToken)
    }

    func testValidateConstantTime() {
        let token = WirelessAuth.generateToken()
        XCTAssertTrue(WirelessAuth.validate(token, expected: token))
        var bad = token
        bad[0] ^= 0x01
        XCTAssertFalse(WirelessAuth.validate(bad, expected: token))
        XCTAssertFalse(WirelessAuth.validate(Data(repeating: 0, count: 31), expected: token))
    }
}

/// Both the video and control receivers carry one of these attempts across
/// asynchronous fragmented reads. No Keychain or real device is needed.
final class WirelessPairingAuthorizationTests: XCTestCase {
    private let oldToken = Data(repeating: 0x11, count: 32)
    private let newToken = Data(repeating: 0x22, count: 32)

    func testRotationRejectsBothIncompleteHandshakesAndOldReconnects() throws {
        var authorization = WirelessPairingAuthorization()
        authorization.replaceToken(oldToken)
        let videoAttempt = try XCTUnwrap(authorization.begin())
        let controlAttempt = try XCTUnwrap(authorization.begin())
        XCTAssertTrue(authorization.accepts(oldToken, attempt: videoAttempt))
        XCTAssertTrue(authorization.accepts(oldToken, attempt: controlAttempt))

        // Simulate a reset between the prefix/name reads on video and two
        // fragments of the control auth message. Neither may be admitted.
        authorization.replaceToken(newToken)
        for retiredAttempt in [videoAttempt, controlAttempt] {
            XCTAssertFalse(authorization.accepts(oldToken, attempt: retiredAttempt))
            XCTAssertFalse(authorization.accepts(newToken, attempt: retiredAttempt))
        }
        XCTAssertNotEqual(videoAttempt.generation, authorization.generation)

        let freshAttempt = try XCTUnwrap(authorization.begin())
        XCTAssertFalse(authorization.accepts(oldToken, attempt: freshAttempt))
        XCTAssertTrue(authorization.accepts(newToken, attempt: freshAttempt))
        XCTAssertFalse(authorization.accepts(Data(repeating: 0x22, count: 31), attempt: freshAttempt))
    }

    func testStopAndReusingSameCredentialStillRetirePendingAttempts() throws {
        var authorization = WirelessPairingAuthorization()
        authorization.replaceToken(oldToken)
        let beforeStop = try XCTUnwrap(authorization.begin())
        authorization.invalidatePendingAttempts()
        XCTAssertFalse(authorization.accepts(oldToken, attempt: beforeStop))
        XCTAssertEqual(authorization.token, oldToken)

        let beforeDisable = try XCTUnwrap(authorization.begin())
        authorization.replaceToken(nil)
        XCTAssertNil(authorization.begin())
        authorization.replaceToken(oldToken)
        XCTAssertFalse(authorization.accepts(oldToken, attempt: beforeDisable))
        XCTAssertTrue(authorization.accepts(oldToken, attempt: try XCTUnwrap(authorization.begin())))
    }

    func testUnconfiguredOrMalformedTokenCannotBeginAnAttempt() {
        var authorization = WirelessPairingAuthorization()
        XCTAssertNil(authorization.begin())
        authorization.replaceToken(Data(repeating: 0, count: 31))
        XCTAssertNil(authorization.begin())
    }
}

// Exercise the exact MainActor publication/reset methods without starting a
// listener, accessing Keychain or using a real tablet.
final class AppDelegatePairingPublicationTests: XCTestCase {
    @MainActor
    func testResetBetweenStartupLoadAndPublicationWins() {
        let app = AppDelegate()
        let suite = "PairingPublication-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        app.settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        app.settings.setUnencryptedWirelessConsent(true)
        let server = StreamingServer(port: 0, controlPort: 0)
        let oldToken = Data(repeating: 0x31, count: 32)
        let newToken = Data(repeating: 0x32, count: 32)
        let loadRevision = app.pairingStartupRevision

        // The startup loaded oldToken off-main, but hasn't published a server.
        app.adoptPairingToken(newToken)
        XCTAssertNil(app.streamingServer)
        XCTAssertEqual(app.pairingTokenForQR, newToken)

        XCTAssertTrue(app.publishStreamingServer(server, mode: .wireless,
                                                 loadedPairingToken: oldToken,
                                                 loadRevision: loadRevision))
        XCTAssertTrue(app.streamingServer === server)
        XCTAssertEqual(server.expectedAuthToken, newToken)
        XCTAssertEqual(app.pairingTokenForQR, newToken)

        // A subsequent reset while the new server is published but not yet
        // listening must also reach that server before its start method.
        let newerToken = Data(repeating: 0x33, count: 32)
        app.adoptPairingToken(newerToken)
        XCTAssertEqual(server.expectedAuthToken, newerToken)
        XCTAssertEqual(app.pairingTokenForQR, newerToken)
    }

    @MainActor
    func testUSBReplyTokenIsFencedAcrossStartupPublicationAndReset() {
        let app = AppDelegate()
        let usb = StreamingServer(port: 0, controlPort: 0)
        let oldToken = Data(repeating: 0x51, count: 32)
        let newToken = Data(repeating: 0x52, count: 32)
        let loadRevision = app.pairingStartupRevision

        // A reset that landed after the USB start loaded its snapshot wins.
        app.adoptPairingToken(newToken)
        XCTAssertTrue(app.publishStreamingServer(usb, mode: .usb,
                                                 loadedPairingToken: oldToken,
                                                 loadRevision: loadRevision))
        XCTAssertNil(usb.expectedAuthToken)
        XCTAssertEqual(usb.usbModeWirelessToken, newToken)

        // A later reset still revokes the USB-mode reply token.
        let newerToken = Data(repeating: 0x53, count: 32)
        app.adoptPairingToken(newerToken)
        XCTAssertEqual(usb.usbModeWirelessToken, newerToken)
        XCTAssertNil(usb.expectedAuthToken)
    }

    @MainActor
    func testResetWhileUSBPublishedNeverInstallsAPairingCredentialOnUSB() {
        let app = AppDelegate()
        let suite = "PairingPublication-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        app.settings = DisplaySettings(defaults: defaults, keyPrefix: "Test_")
        app.settings.setUnencryptedWirelessConsent(true)
        let usb = StreamingServer(port: 0, controlPort: 0)
        let oldToken = Data(repeating: 0x41, count: 32)
        let newToken = Data(repeating: 0x42, count: 32)

        // A pending wireless startup may have completed the credential load
        // while the previously published listener is still USB.
        let loadRevision = app.pairingStartupRevision
        XCTAssertTrue(app.publishStreamingServer(usb, mode: .usb,
                                                 loadedPairingToken: oldToken,
                                                 loadRevision: loadRevision))
        XCTAssertNil(usb.expectedAuthToken)
        app.adoptPairingToken(newToken)
        XCTAssertNil(usb.expectedAuthToken)
        XCTAssertEqual(app.pairingTokenForQR, newToken)

        let wireless = StreamingServer(port: 0, controlPort: 0)
        XCTAssertTrue(app.publishStreamingServer(wireless, mode: .wireless,
                                                 loadedPairingToken: oldToken,
                                                 loadRevision: loadRevision))
        XCTAssertEqual(wireless.expectedAuthToken, newToken)
        XCTAssertNil(usb.expectedAuthToken)
    }
}

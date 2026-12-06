import XCTest
@testable import SideScreen

/// Every persisted numeric is user-writable through `defaults`, and the
/// settings model is constructed on the main thread while AppDelegate's
/// properties are still being set up. A value the panel cannot represent — or
/// one that traps on conversion — used to kill launch with no window, no menu
/// bar and no dialog.
///
/// Each test runs against an isolated `UserDefaults` suite so running
/// `swift test` never wipes the developer's live SideTab preferences.
final class DisplaySettingsValidationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.sidescreen.tests.DisplaySettings.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testPortAboveUInt16MaxDoesNotTrapLaunch() {
        defaults.set(100_000, forKey: "SideScreen_port")
        let settings = DisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.port, UInt16.max)
    }

    func testNegativePortIsClampedInsteadOfTrapping() {
        defaults.set(-1, forKey: "SideScreen_port")
        let settings = DisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.port, 1)
    }

    func testOutOfDomainBitrateAndRefreshRateAreClampedOnLoad() {
        defaults.set(6000, forKey: "SideScreen_bitrate")
        defaults.set(0, forKey: "SideScreen_refreshRate")
        let settings = DisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.bitrate, 5000)
        XCTAssertTrue(DisplaySettings.refreshRateChoices.contains(settings.refreshRate))
    }

    func testRotationSnapsToAKnownTransformOnLoad() {
        defaults.set(45, forKey: "SideScreen_rotation")
        XCTAssertTrue(DisplaySettings.rotationChoices.contains(DisplaySettings(defaults: defaults).rotation))

        defaults.set(-90, forKey: "SideScreen_rotation")
        XCTAssertEqual(DisplaySettings(defaults: defaults).rotation, 270)
    }

    func testNonNumericValuesFallBackToDefaults() {
        defaults.set("nonsense", forKey: "SideScreen_port")
        defaults.set("nonsense", forKey: "SideScreen_refreshRate")
        let settings = DisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.port, DisplaySettings.defaultPort)
        XCTAssertEqual(settings.refreshRate, DisplaySettings.defaultRefreshRate)
    }

    func testWritesAreValidatedToo() {
        let settings = DisplaySettings(defaults: defaults)
        settings.port = 0
        XCTAssertEqual(settings.port, 1)
        settings.bitrate = -1
        XCTAssertEqual(settings.bitrate, 20)
        settings.refreshRate = 0
        XCTAssertEqual(settings.refreshRate, 30)
        settings.rotation = -90
        XCTAssertEqual(settings.rotation, 270)
        XCTAssertEqual(
            defaults.integer(forKey: "SideScreen_rotation"), 270,
            "the sanitised value must be the one persisted"
        )
    }

    func testSanitizersMatchThePanelDomain() {
        XCTAssertEqual(DisplaySettings.sanitizedPort(70_000), UInt16.max)
        XCTAssertEqual(DisplaySettings.sanitizedPort(0), 1)
        XCTAssertEqual(DisplaySettings.sanitizedPort(-5), 1)
        XCTAssertEqual(DisplaySettings.sanitizedPort(54321), 54321)

        XCTAssertEqual(DisplaySettings.sanitizedBitrate(6000), 5000)
        XCTAssertEqual(DisplaySettings.sanitizedBitrate(19), 20)
        XCTAssertEqual(DisplaySettings.sanitizedBitrate(1000), 1000)

        for raw in [-1, 0, 45, 200, 1000] {
            XCTAssertTrue(
                DisplaySettings.refreshRateChoices.contains(DisplaySettings.sanitizedRefreshRate(raw)),
                "refresh rate \(raw)"
            )
        }
        for raw in [-90, -360, 0, 45, 91, 180, 269, 270, 359, 360, 450, 100_000] {
            XCTAssertTrue(
                DisplaySettings.rotationChoices.contains(DisplaySettings.sanitizedRotation(raw)),
                "rotation \(raw)"
            )
        }
        XCTAssertEqual(DisplaySettings.sanitizedRotation(359), 0)
        XCTAssertEqual(DisplaySettings.sanitizedRotation(360), 0)
        XCTAssertEqual(DisplaySettings.sanitizedRotation(-90), 270)
    }

    func testResetToDefaultsMatchesAFreshInstall() {
        defaults.set(0, forKey: "SideScreen_connectionMode")
        let settings = DisplaySettings(defaults: defaults)
        XCTAssertEqual(settings.refreshRate, DisplaySettings.defaultRefreshRate)
        XCTAssertEqual(settings.bitrate, DisplaySettings.defaultBitrate)
        XCTAssertEqual(settings.quality, DisplaySettings.defaultQuality)
        XCTAssertEqual(settings.port, DisplaySettings.defaultPort)

        settings.refreshRate = 120
        settings.bitrate = 2000
        settings.quality = "max"
        settings.port = 9000
        settings.rotation = 180
        settings.followTabletOrientation = false
        settings.connectionMode = .wireless
        settings.resetToDefaults()

        XCTAssertEqual(settings.refreshRate, DisplaySettings.defaultRefreshRate)
        XCTAssertEqual(settings.bitrate, DisplaySettings.defaultBitrate)
        XCTAssertEqual(settings.quality, DisplaySettings.defaultQuality)
        XCTAssertEqual(settings.port, DisplaySettings.defaultPort)
        XCTAssertEqual(settings.rotation, 0)
        XCTAssertTrue(settings.followTabletOrientation)
        XCTAssertEqual(settings.connectionMode, .usb)
        XCTAssertEqual(defaults.string(forKey: "SideScreen_connectionMode"), "usb")
    }

    func testConnectionAndStartupModesPersistIndependently() {
        let settings = DisplaySettings(defaults: defaults)
        settings.connectionMode = .wireless
        settings.startupMode = .usb
        settings.autoStartStreamingOnLaunch = true

        let reloaded = DisplaySettings(defaults: defaults)
        XCTAssertEqual(reloaded.connectionMode, .wireless)
        XCTAssertEqual(reloaded.startupMode, .usb)
        XCTAssertTrue(reloaded.autoStartStreamingOnLaunch)
    }

    func testTransformSnapshotTracksTheTransform() {
        let settings = DisplaySettings(defaults: defaults)
        settings.followTabletOrientation = false
        XCTAssertEqual(settings.transformSnapshot.rotation, 0)
        settings.rotation = 90
        settings.flipHorizontal = true
        let snapshot = settings.transformSnapshot
        XCTAssertEqual(snapshot.rotation, 90)
        XCTAssertTrue(snapshot.flipHorizontal)
        XCTAssertFalse(snapshot.flipVertical)
        XCTAssertEqual(settings.resolutionSize.width, 876)
        XCTAssertEqual(settings.resolutionSize.height, 1400)
    }

    // MARK: - Follow-tablet orientation

    func testFollowModeIgnoresManualRotationForGeometry() {
        let settings = DisplaySettings(defaults: defaults)
        settings.followTabletOrientation = true
        settings.rotation = 90
        XCTAssertEqual(settings.resolutionSize.width, 1400)
        XCTAssertEqual(settings.resolutionSize.height, 876)
    }

    func testManualModeStillSwapsGeometryForPortraitRotation() {
        let settings = DisplaySettings(defaults: defaults)
        settings.followTabletOrientation = false
        settings.rotation = 90
        XCTAssertEqual(settings.resolutionSize.width, 876)
        XCTAssertEqual(settings.resolutionSize.height, 1400)
        settings.rotation = 0
        XCTAssertEqual(settings.resolutionSize.width, 1400)
        XCTAssertEqual(settings.resolutionSize.height, 876)
    }

    func testFollowModeKeepsTheRenderTransformUnrotated() {
        let settings = DisplaySettings(defaults: defaults)
        settings.rotation = 90
        settings.followTabletOrientation = true
        XCTAssertEqual(settings.transformSnapshot.rotation, 0)
        settings.followTabletOrientation = false
        XCTAssertEqual(settings.transformSnapshot.rotation, 90)
    }

    func testFollowTabletOrientationDefaultsToOnAndPersists() {
        XCTAssertTrue(DisplaySettings(defaults: defaults).followTabletOrientation)

        let settings = DisplaySettings(defaults: defaults)
        settings.followTabletOrientation = false
        XCTAssertFalse(defaults.bool(forKey: "SideScreen_followTabletOrientation"))
        XCTAssertFalse(DisplaySettings(defaults: defaults).followTabletOrientation)
    }

    func testVirtualDisplayModeDimensionsNormalizePortraitAndLandscape() throws {
        // Even if the initial display geometry was created in portrait,
        // requesting landscape always produces long x short and portrait
        // always produces short x long.
        let portraitGeom = try VirtualDisplayLimits.resolve(
            width: 876, height: 1400, refreshRate: 60, hiDPI: true
        )
        let landscape = VirtualDisplayManager.modeDimensions(geometry: portraitGeom, portrait: false)
        XCTAssertEqual(landscape.pointsWide, 1400)
        XCTAssertEqual(landscape.pointsHigh, 876)
        XCTAssertEqual(landscape.pixelsWide, 2800)
        XCTAssertEqual(landscape.pixelsHigh, 1752)

        let portrait = VirtualDisplayManager.modeDimensions(geometry: portraitGeom, portrait: true)
        XCTAssertEqual(portrait.pointsWide, 876)
        XCTAssertEqual(portrait.pointsHigh, 1400)
        XCTAssertEqual(portrait.pixelsWide, 1752)
        XCTAssertEqual(portrait.pixelsHigh, 2800)
    }
}

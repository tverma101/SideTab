import Foundation

enum ADBUSBDeviceStatus: Equatable {
    case notDetected
    case connected(serial: String?)
    case authorizationRequired(serial: String)
    case offline(serial: String)
    /// ADB is installed but the `adb devices` probe itself failed or timed
    /// out. This is a *Mac-side* failure (wedged ADB server, squatted port
    /// 5037) and must not be reported as a missing tablet.
    case serverUnreachable
    /// macOS sees the tablet's debugging interface on the cable, but the ADB
    /// server does not list it. Seen after another tool restarted ADB: the
    /// tablet keeps accepting connections into a tunnel that leads nowhere.
    case attachedButUnlisted

    var readySerial: String? {
        guard case let .connected(serial) = self else { return nil }
        return serial
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var needsAction: Bool {
        switch self {
        case .authorizationRequired(_), .offline(_), .serverUnreachable, .attachedButUnlisted:
            return true
        case .notDetected, .connected(_):
            return false
        }
    }

    var label: String {
        switch self {
        case .notDetected:
            return "Not detected"
        case .connected(nil):
            return "Stream active"
        case .connected(.some):
            return "Detected"
        case .authorizationRequired:
            return "Authorize tablet"
        case .offline:
            return "Tablet offline"
        case .serverUnreachable:
            return "ADB not responding"
        case .attachedButUnlisted:
            return "ADB lost the tablet"
        }
    }

    var hint: String {
        switch self {
        case .notDetected:
            return "No USB device is visible to ADB. Use a data-capable cable, unlock the tablet, and enable USB debugging."
        case .connected(nil):
            return "The tablet is streaming. A live connection alone does not verify the physical USB cable; ADB can also forward over Wi-Fi."
        case .connected(.some):
            return "An authorized Android tablet is visible to ADB. SideTab sets up the USB reverse tunnel automatically."
        case let .authorizationRequired(serial):
            return "ADB sees \(serial), but the tablet has not authorized this Mac. Unlock the tablet and tap Allow USB debugging (choose Always allow if offered)."
        case let .offline(serial):
            return "ADB sees \(serial) as offline. Reconnect the cable, unlock the tablet, and check for a USB debugging prompt."
        case .serverUnreachable:
            return "ADB is installed, but the ADB server on this Mac did not answer. Click Repair USB Bridge — it restarts ADB and re-establishes the reverse tunnel. The tablet is not necessarily at fault."
        case .attachedButUnlisted:
            return "The cable is connected and USB debugging is on, but ADB does not list the tablet. This happens when another tool restarts ADB. Click Repair USB Bridge, or replug the cable."
        }
    }
}

enum StatusDetector {
    static func adbInstalled() -> Bool {
        return adbExecutablePath() != nil
    }

    /// Preserve unauthorized/offline states so the Mac UI can tell the user
    /// why USB reverse forwarding cannot be configured. A probe that ran but
    /// got no answer is reported as `.serverUnreachable` instead of being
    /// collapsed into "no device visible": a wedged ADB server and an
    /// unplugged tablet need different fixes.
    static func usbDeviceStatus() -> ADBUSBDeviceStatus {
        guard !wirelessModeActive else { return .notDetected }
        guard adbExecutablePath() != nil else { return .notDetected }
        guard let output = adbDevicesOutput() else { return .serverUnreachable }
        return refine(
            usbDeviceStatus(from: output),
            debuggingInterfaceAttached: USBPhysicalPresencePolicy.debuggingInterfaceAttached
        )
    }

    /// Only an empty ADB list needs the IOKit lookup; any listed state is
    /// already more specific.
    static func refine(
        _ status: ADBUSBDeviceStatus,
        debuggingInterfaceAttached: () -> Bool
    ) -> ADBUSBDeviceStatus {
        guard status == .notDetected, debuggingInterfaceAttached() else { return status }
        return .attachedButUnlisted
    }

    static func physicalUSBSerialsForPresence() -> [String]? {
        // Presence is a safety probe (it retires a wired client), so it always
        // pays for a fresh `adb devices` instead of the 3 s cached output.
        guard !wirelessModeActive, let output = adbDevicesOutput(allowCached: false) else { return nil }
        return physicalUSBSerialsForPresence(from: output)
    }

    static func physicalUSBClientSerial(videoPort: Int) -> String? {
        guard !wirelessModeActive, let output = adbDevicesOutput(allowCached: false) else { return nil }
        return physicalUSBClientSerial(
            from: output,
            videoPort: videoPort,
            reverseList: { reverseListOutput(serial: $0, allowCached: false) },
            hardwareSerial: { adbHardwareSerial(serial: $0) }
        )
    }

    static func physicalUSBClientSerial(
        from output: String,
        videoPort: Int,
        reverseList: (String) -> String?,
        hardwareSerial: ((String) -> String?)? = nil
    ) -> String? {
        let physical = usbSerials(from: output)
        guard !physical.isEmpty else { return nil }
        var matching: [String] = []
        for row in output.split(whereSeparator: \.isNewline) {
            let fields = row.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[1] == "device" else { continue }
            let serial = String(fields[0])
            guard let mappings = reverseList(serial) else { return nil }
            guard reverseMappingConfigured(in: mappings, port: videoPort) else { continue }
            matching.append(serial)
        }
        guard !matching.isEmpty else { return nil }
        if matching.count == 1 {
            // The Android client can stream with in-band control. Only the video
            // port has to map, and a Wi-Fi ADB owner is not a physical USB client.
            return physical.contains(matching[0]) ? matching[0] : nil
        }
        // A single physical tablet attached over both USB and wireless/mDNS ADB
        // shares one adbd daemon, so every transport reports identical reverse
        // mappings. Collapse to its physical USB serial only if every matching
        // transport probes cleanly and proves the same hardware serial.
        guard let hardwareSerial else { return nil }
        let physicalMatches = matching.filter { physical.contains($0) }
        guard physicalMatches.count == 1 else { return nil }
        var resolvedHardware: String?
        for serial in matching {
            guard let hw = hardwareSerial(serial)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !hw.isEmpty else { return nil }
            if let existing = resolvedHardware, existing != hw {
                return nil
            }
            resolvedHardware = hw
        }
        return physicalMatches[0]
    }

    /// A successful but empty list is evidence; a failed or unrecognized
    /// response is not. Keep physically listed offline/unauthorized devices.
    static func physicalUSBSerialsForPresence(from output: String) -> [String]? {
        guard output.split(whereSeparator: \.isNewline).contains(where: {
            $0.trimmingCharacters(in: .whitespaces) == "List of devices attached"
        }) else { return nil }
        return usbRows(from: output).map(\.serial)
    }

    static func usbDeviceStatus(from output: String) -> ADBUSBDeviceStatus {
        let rows = usbRows(from: output)
        if let ready = rows.first(where: { $0.state == "device" }) {
            return .connected(serial: ready.serial)
        }
        if let unauthorized = rows.first(where: { $0.state == "unauthorized" }) {
            return .authorizationRequired(serial: unauthorized.serial)
        }
        if let offline = rows.first(where: { $0.state == "offline" }) {
            return .offline(serial: offline.serial)
        }
        return .notDetected
    }

    /// `adb devices -l` output, cached briefly under a lock. The status tick
    /// probes every 2 s and the reverse-mapping checks ask back-to-back;
    /// sharing one subprocess across a 3 s window halves the spawns without
    /// making the checklist lie for long. Failures are never cached: a wedged
    /// server must read as unreachable on the very next tick, not for a whole
    /// TTL. Presence/repair callers pass `allowCached: false` for a fresh run.
    static let devicesOutputCacheTTL: TimeInterval = 3
    private static let devicesOutputCacheLock = NSLock()
    private static var cachedDevicesOutput: String?
    private static var lastDevicesOutputCheck: Date = .distantPast

    private static func adbDevicesOutput(allowCached: Bool = true) -> String? {
        if allowCached {
            devicesOutputCacheLock.lock()
            let cached = cachedDevicesOutput
            let fresh = Date().timeIntervalSince(lastDevicesOutputCheck) < devicesOutputCacheTTL
            devicesOutputCacheLock.unlock()
            if fresh, let cached {
                return cached
            }
        }
        guard let adbPath = adbExecutablePath() else { return nil }
        guard let result = ADBCommandRunner.run(adbPath, arguments: ["devices", "-l"]),
              result.succeeded else { return nil }
        devicesOutputCacheLock.lock()
        cachedDevicesOutput = result.output
        lastDevicesOutputCheck = Date()
        devicesOutputCacheLock.unlock()
        return result.output
    }

    static func invalidateDevicesOutputCache() {
        devicesOutputCacheLock.lock()
        cachedDevicesOutput = nil
        lastDevicesOutputCheck = .distantPast
        devicesOutputCacheLock.unlock()
    }

    /// Parse `adb devices -l` and keep only ready transports with a `usb:`
    /// descriptor. Wi-Fi ADB serials such as `192.168.1.130:45809` are
    /// intentionally excluded even though their state is also `device`.
    static func usbSerials(from output: String) -> [String] {
        usbRows(from: output)
            .filter { $0.state == "device" }
            .map { $0.serial }
    }

    private static func usbRows(from output: String) -> [(serial: String, state: String)] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split { $0 == " " || $0 == "\t" }
            guard fields.count >= 3,
                  fields.dropFirst(2).contains(where: { $0.hasPrefix("usb:") }) else {
                return nil
            }
            return (serial: String(fields[0]), state: String(fields[1]))
        }
    }

    /// Parse `adb reverse --list` for `tcp:<port> tcp:<port>`.
    static func reverseMappingConfigured(in output: String, port: Int) -> Bool {
        let expected = "tcp:\(port)"
        return output.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split { $0 == " " || $0 == "\t" }
            return fields.count >= 3 && fields[1] == expected && fields[2] == expected
        }
    }

    /// Check a reverse mapping on one explicitly selected USB device.
    /// The status refresh asks for video and control ports back-to-back; cache
    /// the command output briefly so those two checks share one adb process.
    static func adbReverseConfigured(serial: String, port: Int) -> Bool {
        guard !wirelessModeActive else { return false }
        guard let output = reverseListOutput(serial: serial) else { return false }
        return reverseMappingConfigured(in: output, port: port)
    }

    private static var wirelessModeActive: Bool {
        UserDefaults.standard.string(forKey: "SideScreen_connectionMode") == "wireless"
    }

    private static let cacheLock = NSLock()
    private static var cachedReverseList = ""
    private static var cachedReverseListSerial: String?
    private static var lastReverseListCheck: Date = .distantPast
    private static let reverseListCacheSeconds: TimeInterval = 0.75

    static func invalidateReverseListCache() {
        cacheLock.lock()
        cachedReverseList = ""
        cachedReverseListSerial = nil
        lastReverseListCheck = .distantPast
        cacheLock.unlock()
    }

    private static func adbHardwareSerial(serial: String) -> String? {
        guard let adbPath = adbExecutablePath(),
              let result = ADBCommandRunner.run(
                  adbPath,
                  arguments: ["-s", serial, "shell", "getprop", "ro.serialno"]
              ),
              result.succeeded else { return nil }
        let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func reverseListOutput(serial: String, allowCached: Bool = true) -> String? {
        cacheLock.lock()
        if allowCached, cachedReverseListSerial == serial,
           Date().timeIntervalSince(lastReverseListCheck) < reverseListCacheSeconds {
            let cached = cachedReverseList
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        guard let adbPath = adbExecutablePath() else { return nil }
        guard let result = ADBCommandRunner.run(
            adbPath,
            arguments: ["-s", serial, "reverse", "--list"]
        ), result.succeeded else { return nil }
        let output = result.output

        cacheLock.lock()
        cachedReverseList = output
        cachedReverseListSerial = serial
        lastReverseListCheck = Date()
        cacheLock.unlock()
        return output
    }

    private static var cachedAdbPath: String?
    private static var lastAdbCacheCheck: Date = .distantPast
    private static let adbPathCacheLock = NSLock()
    /// How long a resolved (or missing) adb path is trusted. PATH resolution
    /// runs `which adb` on a miss, so re-resolving every few seconds — as the
    /// old 5 s TTL did on the status tick — kept a subprocess alive for no
    /// benefit: installs/uninstalls are rare, and the manual repair path
    /// invalidates explicitly.
    static let adbPathCacheTTL: TimeInterval = 60

    static func invalidateADBPathCache() {
        adbPathCacheLock.lock()
        cachedAdbPath = nil
        lastAdbCacheCheck = .distantPast
        adbPathCacheLock.unlock()
    }

    /// Resolve the same preferred ADB binary used by the command-line install
    /// helpers. Android Studio's SDK platform-tools win over an older
    /// Homebrew copy so device discovery, install, and reverse forwarding all
    /// share one ADB server/version.
    static func adbExecutablePath() -> String? {
        // Re-resolve after the TTL so install/uninstall is reflected; the
        // manual repair path invalidates immediately.
        let now = Date()
        adbPathCacheLock.lock()
        let cached = cachedAdbPath
        let lastCheck = lastAdbCacheCheck
        adbPathCacheLock.unlock()
        if now.timeIntervalSince(lastCheck) < adbPathCacheTTL {
            return cached
        }
        var candidatePaths: [String] = []
        if let explicit = ProcessInfo.processInfo.environment["SIDESCREEN_ADB"],
           !explicit.isEmpty {
            candidatePaths.append(explicit)
        }
        candidatePaths += [
            "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb"
        ]
        for path in candidatePaths where FileManager.default.isExecutableFile(atPath: path) {
            adbPathCacheLock.lock()
            cachedAdbPath = path
            lastAdbCacheCheck = now
            adbPathCacheLock.unlock()
            return path
        }
        // Fallback: ask `which adb` (covers PATH-installed setups).
        if let result = ADBCommandRunner.run(
            "/usr/bin/which",
            arguments: ["adb"],
            timeout: ADBCommandRunner.shortLookupTimeout
        ), result.succeeded {
            let out = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !out.isEmpty, FileManager.default.isExecutableFile(atPath: out) {
                adbPathCacheLock.lock()
                cachedAdbPath = out
                lastAdbCacheCheck = now
                adbPathCacheLock.unlock()
                return out
            }
        }
        adbPathCacheLock.lock()
        cachedAdbPath = nil
        lastAdbCacheCheck = now
        adbPathCacheLock.unlock()
        return nil
    }
}

// MARK: - Subprocess runner

/// Bounded `adb` (and `which`) invocation.
///
/// Two traps are avoided here, both of which are reachable with a real adb:
/// the pipe is drained WHILE the child runs (reading only after it exits
/// deadlocks once the child outgrows the 64 KB pipe buffer), and the wait has a
/// deadline (adb can block forever — TCP 5037 squatted by another process
/// makes `adb devices` print its header and hang, `adb reverse` blocks on a
/// wedged transport). An adb that never returns used to latch the USB status
/// refresh and the self-healing reverse repair for the life of the process.
enum ADBCommandRunner {
    struct Result {
        let output: String
        let exitCode: Int32
        let timedOut: Bool

        var succeeded: Bool { !timedOut && exitCode == 0 }
    }

    /// Deadline for a real adb call. Long enough for a cold adb-server start on
    /// a busy machine, short enough that the 2 s status tick cannot pile up.
    static let defaultTimeout: TimeInterval = 5
    /// `which` is a local binary lookup: anything slower than this is a wedged
    /// filesystem, not a slow PATH walk.
    static let shortLookupTimeout: TimeInterval = 2
    /// Grace period between SIGTERM and SIGKILL.
    private static let killGrace: TimeInterval = 1
    private static let unreapedExitCode: Int32 = -1

    /// nil when the child could not be spawned at all.
    static func run(
        _ executable: String,
        arguments: [String],
        timeout: TimeInterval = defaultTimeout
    ) -> Result? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Installed before `run()` so a child that exits immediately cannot be
        // missed. `waitUntilExit()` on a dispatch thread is not usable here: it
        // sometimes never returns for a child that has already exited, and each
        // of those strands one of the 64 global-queue threads for good. Once
        // they are gone every global-queue timer in the app is dead.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        let collector = OutputCollector()
        let drained = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                drained.signal()
                return
            }
            collector.append(chunk)
        }
        // A grandchild that inherited the pipe can hold it open past the
        // child's exit. Dropping the handler releases it without parking a
        // thread on an EOF that may never come.
        defer { reader.readabilityHandler = nil }

        do {
            try process.run()
        } catch {
            return nil
        }

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + killGrace) == .timedOut {
                // A reaped pid can already belong to another process.
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                if exited.wait(timeout: .now() + killGrace) == .timedOut, process.isRunning {
                    // Never reaped. `terminationStatus` raises for a process
                    // that has not terminated, so it must not be read here.
                    return Result(output: text(collector.value()), exitCode: unreapedExitCode, timedOut: true)
                }
            }
        }

        _ = drained.wait(timeout: .now() + killGrace)
        return Result(
            output: text(collector.value()),
            exitCode: process.terminationStatus,
            timedOut: timedOut
        )
    }

    private static func text(_ data: Data) -> String {
        return String(data: data, encoding: .utf8) ?? ""
    }

    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            lock.lock()
            data.append(chunk)
            lock.unlock()
        }

        func value() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }
}

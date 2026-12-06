import Foundation

/// BrightnessMonitor — translate BetterDisplay's software-brightness intent for
/// the SideScreen virtual display into BRIGHT commands on the control channel.
///
/// BetterDisplay can only "fabricate" dimming for our virtual display (overlay/
/// color darkening of the streamed pixels). The tablet's OLED panel is the real
/// dimmer; the client applies BRIGHT (type 11) to its actual backlight. This
/// monitor reads the SAME per-display value BetterDisplay persists in
/// ~/Library/Preferences/pro.betterdisplay.BetterDisplay.plist:
///
///     value@softwareBrightness-OverlayController@Display:<N>   (0..1 float)
///
/// The live display is the one whose `name@Display:N` matches "SideScreen" /
/// "BetterCast Display (Android (USB))" AND `connected@Display:N` is true.
/// Display IDs change when the sender restarts (new CGVirtualDisplay) — the
/// monitor re-scans on every plist change, so nothing needs configuring.
///
/// EFFICIENCY: stat-poll 3x/s; parse only when mtime changes (~5ms); the client
/// applies the backlight directly — zero per-frame cost, OLED power saved
/// (fabricated dimming darkens pixels at full backlight: no power saved, and
/// the encoder spends bits on darkening).
///
/// Gate: `defaults write com.sidescreen.app SideScreen_exp_brightness -bool true`
/// Default off — production behavior unchanged when unset.
@MainActor
final class BrightnessMonitor {
    var onBrightness: ((UInt8) -> Void)?

    private let prefsPath: String
    private let pollS: TimeInterval
    private let debounceS: TimeInterval
    private var lastMtime: TimeInterval?
    private var baselineTaken = false
    private var lastValue: Double?
    private var lastSentAt: TimeInterval = 0
    private var timer: Timer?
    private var pendingDebounce: DispatchWorkItem?
    private let displayNames: [String]

    init(
        prefsPath: String = NSHomeDirectory() + "/Library/Preferences/pro.betterdisplay.BetterDisplay.plist",
        pollS: TimeInterval = 0.33,
        debounceS: TimeInterval = 0.10,
        displayNames: [String] = ["SideTab", "SideScreen", "BetterCast Display (Android (USB))"]
    ) {
        self.prefsPath = prefsPath
        self.pollS = pollS
        self.debounceS = debounceS
        self.displayNames = displayNames
    }

    /// The timer is added to the main run loop, and RunLoop is documented as
    /// not thread-safe — adding a timer to another thread's run loop can crash.
    /// Being on the main actor also wakes the loop, so the 3 Hz poll is not
    /// delayed by a main-loop idle period.
    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: pollS, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        debugLog("BrightnessMonitor: watching \(prefsPath) (poll \(pollS)s)")
    }

    /// Also cancels a pending debounced send: without this a slider drag
    /// coalesced just before stop() pushes its value through a stopped server.
    func stop() {
        timer?.invalidate()
        timer = nil
        pendingDebounce?.cancel()
        pendingDebounce = nil
    }

    private func tick() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: prefsPath),
              let mt = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
        else { return }
        if lastMtime == mt { return }
        lastMtime = mt
        guard let dict = parsePrefs() else { return }

        // Highest display id = most recent registration (sender restarts make
        // new IDs; stale entries stay behind with connected=false).
        let candidates = dict.filter { entry in
            guard let name = entry.value["name"] as? String,
                  let connected = entry.value["connected"] as? Bool
            else { return false }
            return connected && displayNames.contains(where: { name.contains($0) })
        }
        guard let did = candidates.keys.max(by: { lhs, rhs in
            let li = Int(lhs) ?? -1
            let ri = Int(rhs) ?? -1
            return li == ri ? lhs < rhs : li < ri
        }) else { return }
        let value = candidates[did]?["value"] as? Double

        if !baselineTaken {
            baselineTaken = true
            if let v = value {
                lastValue = v
                debugLog(String(format: "BrightnessMonitor: Display:%@ baseline v=%.3f (armed)", did, v))
            } else {
                debugLog("BrightnessMonitor: Display:\(did) no value yet (armed)")
            }
            return
        }
        if let v = value, v != lastValue {
            lastValue = v
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastSentAt >= debounceS {
                lastSentAt = now
                send(v, display: did)
            } else {
                // Coalesce slider drags: send the latest on the next tick.
                pendingDebounce?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.pendingDebounce = nil
                        self.lastSentAt = ProcessInfo.processInfo.systemUptime
                        self.send(v, display: did)
                    }
                }
                pendingDebounce = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + (debounceS - (now - lastSentAt)),
                    execute: work
                )
            }
        } else if value == nil && lastValue != nil {
            debugLog("BrightnessMonitor: value key vanished (pruned by BetterDisplay) — re-arming")
            lastValue = nil
        }
    }

    private func send(_ v: Double, display: String) {
        let clamped = max(0.0, min(1.0, v))
        let level = NativeBrightnessController.level(forNormalizedValue: clamped)
        debugLog(String(format: "BrightnessMonitor: Display:%@ v=%.3f -> BRIGHT %d", display, clamped, level))
        onBrightness?(level)
    }

    /// Parse the BetterDisplay prefs plist (binary or XML) into
    /// [displayId: ["name": String, "connected": Bool, "value": Double]].
    static func parsePrefsDictionary(_ root: [String: Any]) -> [String: [String: Any]] {
        let marker = "@Display:"
        var out: [String: [String: Any]] = [:]
        for (key, raw) in root {
            guard let range = key.range(of: marker, options: .backwards) else { continue }
            let prop = String(key[..<range.lowerBound])
            let did = String(key[range.upperBound...])
            guard !did.isEmpty else { continue }
            var entry = out[did] ?? [:]
            if prop == "name", let s = raw as? String {
                entry["name"] = s
            } else if prop == "connected", let b = raw as? Bool {
                entry["connected"] = b
            } else if prop.hasPrefix("value@softwareBrightness-"), let n = raw as? NSNumber {
                entry["value"] = n.doubleValue
            }
            out[did] = entry
        }
        return out
    }

    private func parsePrefs() -> [String: [String: Any]]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: prefsPath)) else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = plist as? [String: Any]
        else { return nil }
        return Self.parsePrefsDictionary(root)
    }
}

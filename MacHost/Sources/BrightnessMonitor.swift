import Darwin
import Foundation
import os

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
/// EFFICIENCY: kernel kqueue vnode watch (parent dir + plist file) with POSIX
/// `stat()` mtime filtering (zero Foundation allocations, zero idle wakeups
/// when brightness is untouched, immediate response on change); falls back to
/// a low-power utility timer only when the parent directory does not yet exist.
///
/// Gate: `defaults write com.sidescreen.app SideScreen_exp_brightness -bool true`
/// Default off — production behavior unchanged when unset.
@MainActor
final class BrightnessMonitor {
    var onBrightness: ((UInt8) -> Void)?

    private struct FileMtime: Equatable {
        let seconds: Int
        let nanoseconds: Int
    }

    private struct WatcherState {
        var active = false
        var generation: UInt64 = 0
        var polledMtime: FileMtime?
        var dirSource: DispatchSourceFileSystemObject?
        var fileSource: DispatchSourceFileSystemObject?
        var fallbackTimer: DispatchSourceTimer?
    }

    private let prefsPath: String
    private let pollS: TimeInterval
    private let debounceS: TimeInterval
    private var lastMtime: FileMtime?
    private var baselineTaken = false
    private var lastValue: Double?
    private var lastSentAt: TimeInterval = 0
    private let watchQueue = DispatchQueue(label: "BrightnessMonitor.watch", qos: .utility)
    private let watcherBox = OSAllocatedUnfairLock(initialState: WatcherState())
    private var runGeneration: UInt64 = 0
    private var pendingDebounce: DispatchWorkItem?
    private let displayNames: [String]

    /// Test observability: true when kernel kqueue vnode monitoring is active
    /// instead of the timer fallback.
    var usesEventDrivenWatchForTesting: Bool {
        watcherBox.withLock { $0.active && $0.dirSource != nil && $0.fallbackTimer == nil }
    }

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

    deinit {
        watcherBox.withLock { state in
            state.active = false
            state.dirSource?.cancel()
            state.dirSource = nil
            state.fileSource?.cancel()
            state.fileSource = nil
            state.fallbackTimer?.cancel()
            state.fallbackTimer = nil
        }
    }

    /// Event-driven kqueue watch on the preferences directory (catches atomic
    /// `cfprefsd` rename replacements) plus the plist file itself (catches
    /// in-place writes). Falls back to a utility-queue stat timer only when the
    /// parent directory cannot be opened yet.
    func start() {
        let startedGen = watcherBox.withLock { state -> UInt64? in
            if state.active { return nil }
            state.active = true
            state.generation &+= 1
            return state.generation
        }
        guard let gen = startedGen else { return }

        runGeneration = gen
        let path = prefsPath
        let dirPath = (path as NSString).deletingLastPathComponent
        let dirFd = open(dirPath, O_EVTONLY)

        if dirFd >= 0 {
            let dirSource = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFd,
                eventMask: [.write, .rename, .delete],
                queue: watchQueue
            )
            dirSource.setCancelHandler {
                close(dirFd)
            }
            dirSource.setEventHandler { [weak self] in
                guard let self else { return }
                self.reattachFileWatchIfNeeded(path: path, generation: gen)
                self.checkFileMtime(path: path, generation: gen)
            }
            let installed = watcherBox.withLock { state -> Bool in
                guard state.active, state.generation == gen else { return false }
                state.dirSource = dirSource
                return true
            }
            guard installed else {
                dirSource.resume()
                dirSource.cancel()
                return
            }
            dirSource.resume()
            watchQueue.async { [weak self] in
                guard let self else { return }
                self.reattachFileWatchIfNeeded(path: path, generation: gen)
                self.checkFileMtime(path: path, generation: gen)
            }
            debugLog("BrightnessMonitor: watching \(prefsPath) (kqueue event-driven)")
            return
        }

        let interval = DispatchTimeInterval.milliseconds(max(50, Int((pollS * 1000).rounded())))
        let source = DispatchSource.makeTimerSource(queue: watchQueue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        source.setEventHandler { [weak self] in
            self?.checkFileMtime(path: path, generation: gen)
        }
        let installed = watcherBox.withLock { state -> Bool in
            guard state.active, state.generation == gen else { return false }
            state.fallbackTimer = source
            return true
        }
        if installed {
            source.resume()
            debugLog("BrightnessMonitor: watching \(prefsPath) (poll fallback \(pollS)s)")
        } else {
            source.resume()
            source.cancel()
        }
    }

    /// Also cancels a pending debounced send: without this a slider drag
    /// coalesced just before stop() pushes its value through a stopped server.
    func stop() {
        let stoppedGen = watcherBox.withLock { state -> UInt64 in
            state.active = false
            state.generation &+= 1
            state.polledMtime = nil
            state.dirSource?.cancel()
            state.dirSource = nil
            state.fileSource?.cancel()
            state.fileSource = nil
            state.fallbackTimer?.cancel()
            state.fallbackTimer = nil
            return state.generation
        }
        runGeneration = stoppedGen
        pendingDebounce?.cancel()
        pendingDebounce = nil
    }

    private nonisolated static func readMtime(atPath path: String) -> FileMtime? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileMtime(
            seconds: Int(info.st_mtimespec.tv_sec),
            nanoseconds: Int(info.st_mtimespec.tv_nsec)
        )
    }

    private nonisolated func checkFileMtime(path: String, generation gen: UInt64) {
        guard let mt = Self.readMtime(atPath: path) else { return }
        let changed = watcherBox.withLock { state -> Bool in
            guard state.active, state.generation == gen else { return false }
            if state.polledMtime == mt { return false }
            state.polledMtime = mt
            return true
        }
        guard changed else { return }
        Task { @MainActor [weak self] in
            guard let self, self.runGeneration == gen,
                  self.watcherBox.withLock({ $0.active && $0.generation == gen }) else { return }
            self.processPrefsChange(mtime: mt)
        }
    }

    private nonisolated func reattachFileWatchIfNeeded(path: String, generation gen: UInt64) {
        let shouldAttach = watcherBox.withLock {
            $0.active && $0.generation == gen && $0.fileSource == nil
        }
        guard shouldAttach else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: watchQueue
        )
        source.setCancelHandler {
            close(fd)
        }
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if let source, !source.data.intersection([.delete, .rename]).isEmpty {
                // Atomic rename replaced the inode; drop this descriptor so
                // the new inode can be watched immediately.
                let stillCurrent = self.watcherBox.withLock { state -> Bool in
                    guard state.active, state.generation == gen else { return false }
                    if state.fileSource === source {
                        state.fileSource = nil
                    }
                    return true
                }
                source.cancel()
                guard stillCurrent else { return }
                self.reattachFileWatchIfNeeded(path: path, generation: gen)
            }
            self.checkFileMtime(path: path, generation: gen)
        }
        let installed = watcherBox.withLock { state -> Bool in
            guard state.active, state.generation == gen, state.fileSource == nil else { return false }
            state.fileSource = source
            return true
        }
        if installed {
            source.resume()
        } else {
            source.resume()
            source.cancel()
        }
    }

    /// Main-actor prefs parse/dispatch for one observed mtime change. The
    /// watch queue already dedupes unchanged mtimes; `lastMtime` is rechecked
    /// here so an out-of-order delivery cannot reprocess a stale change.
    private func processPrefsChange(mtime mt: FileMtime) {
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
        guard v.isFinite else { return }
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

import Foundation

/// Persisted tablet brightness shared by the compact menu-bar control and the
/// streaming connection. The value is retained while the tablet is offline;
/// the active server replays it when the Android client negotiates BRIGHT.
///
/// This controller intentionally has no per-frame work and no global keyboard
/// event tap. Brightness changes are explicit menu interactions, so keeping
/// the hot path to one persisted byte and one control-channel message avoids
/// adding input-monitoring overhead to the streaming app.
///
/// Drag efficiency: `setLevel` updates the in-memory level and notifies the
/// live stream immediately (the slider label stays responsive), but the
/// `UserDefaults` write is debounced — a continuous drag used to rewrite the
/// plist on every tick. `flushPersistedLevel()` writes synchronously for
/// mouse-up / termination paths.
final class NativeBrightnessController {
    static let defaultsKey = "SideScreen_virtualBrightness"
    static let maximumLevel: Int = 255
    static let minimumLevel: Int = 8
    /// Quiet period after the last `setLevel` before the debounced persist.
    static let persistDebounceSeconds: TimeInterval = 0.3

    var onBrightness: ((UInt8) -> Void)?

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var currentLevel: Int
    private var pendingPersist: DispatchWorkItem?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.currentLevel = Self.level(from: defaults)
    }

    deinit {
        pendingPersist?.cancel()
    }

    var level: UInt8 {
        lock.lock()
        defer { lock.unlock() }
        return UInt8(currentLevel)
    }

    static func level(from defaults: UserDefaults) -> Int {
        guard defaults.object(forKey: defaultsKey) != nil else {
            return maximumLevel
        }
        let saved = defaults.integer(forKey: defaultsKey)
        return clampedLevel(saved == 0 ? maximumLevel : saved)
    }

    static var persistedLevel: Int {
        level(from: .standard)
    }

    static func clampedLevel(_ rawLevel: Int) -> Int {
        max(minimumLevel, min(maximumLevel, rawLevel))
    }

    static func normalizedValue(for level: UInt8) -> Double {
        Double(Int(level)) / Double(maximumLevel)
    }

    static func level(forNormalizedValue value: Double) -> UInt8 {
        // Int(_:) traps on NaN/infinity and on finite values outside Int's
        // range; a corrupt or non-finite brightness sample must clamp instead.
        guard value.isFinite else { return UInt8(minimumLevel) }
        let clamped = max(0.0, min(1.0, value))
        let raw = Int((clamped * Double(maximumLevel)).rounded())
        return UInt8(clampedLevel(raw))
    }

    /// Apply a value from the menu bar and notify the active stream. The
    /// UserDefaults write is debounced (see `flushPersistedLevel()`), so a
    /// drag does not rewrite the plist per tick.
    @discardableResult
    func setLevel(_ level: UInt8) -> UInt8 {
        let value = Self.clampedLevel(Int(level))
        let changed: Bool

        lock.lock()
        changed = value != currentLevel
        if changed {
            currentLevel = value
            schedulePersistLocked()
        }
        lock.unlock()

        if changed {
            onBrightness?(UInt8(value))
        }
        return UInt8(value)
    }

    /// Write the current level to UserDefaults now, cancelling any pending
    /// debounced write. Call on slider mouse-up and before termination so
    /// the last drag position is never lost to the debounce window.
    func flushPersistedLevel() {
        lock.lock()
        pendingPersist?.cancel()
        pendingPersist = nil
        defaults.set(currentLevel, forKey: Self.defaultsKey)
        lock.unlock()
    }

    /// Must be called with `lock` held.
    private func schedulePersistLocked() {
        pendingPersist?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pendingPersist = nil
            self.defaults.set(self.currentLevel, forKey: Self.defaultsKey)
            self.lock.unlock()
        }
        pendingPersist = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.persistDebounceSeconds, execute: work)
    }

    /// Replay the persisted value after a new Android client connects.
    func pushCurrent() {
        onBrightness?(level)
    }
}

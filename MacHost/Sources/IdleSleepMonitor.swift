import Foundation

/// IdleSleepMonitor — pause the capture pipeline when no client is connected.
///
/// The sender normally captures + encodes at full rate whether or not a tablet
/// is attached (measured: ~97% CPU with no client, encoding frames into the
/// void). This monitor watches the client-connected flag; once the grace
/// window passes with no client, it pauses SCStream capture so the encoder
/// goes idle. When a client connects, it resumes capture and forces a keyframe;
/// cached-frame replay covers the SCStream restart gap.
///
/// Event-driven: there is no repeating poll timer. A one-shot grace timer is
/// armed by `start()` (when no client is connected yet) and by
/// `noteClientDisconnected()`, and cancelled by `noteClientConnected()`. While
/// a client is connected — and while already paused — the monitor owns no
/// timer at all, so a menu-bar-resident host pays zero idle wakeups for it.
/// The state machine is otherwise unchanged: pause exactly once when the
/// grace window lapses with no client, never while connected.
///
/// Knobs:
///   defaults write com.sidescreen.app SideScreen_exp_idleSleep -bool true
///   defaults write com.sidescreen.app SideScreen_exp_idleSleepSecs -int 15
/// The monitor is enabled by default for both USB and wireless sessions. Set
/// SideScreen_exp_idleSleep to false to disable it.
@MainActor
final class IdleSleepMonitor {
    private let isClientConnected: () -> Bool
    private let pause: () -> Void
    private let resume: () -> Void
    private let graceSecs: Double

    private var graceTimer: Timer?
    private var idleSince: Date?
    private var paused = false
    private var started = false

    init(
        isClientConnected: @escaping () -> Bool,
        pause: @escaping () -> Void,
        resume: @escaping () -> Void,
        graceSecs: Double
    ) {
        self.isClientConnected = isClientConnected
        self.pause = pause
        self.resume = resume
        self.graceSecs = graceSecs
    }

    deinit {
        graceTimer?.invalidate()
    }

    /// Arm the grace window if no client is connected yet. The timer is added
    /// to the main run loop (in `.common` so it fires while a menu is open),
    /// and RunLoop is documented as not thread-safe — adding a timer to
    /// another thread's run loop can crash. Being on the main actor also wakes
    /// the loop, so the grace window is not delayed by a main-loop idle period.
    func start() {
        guard !started else { return }
        started = true
        if isClientConnected() {
            idleSince = nil
            return
        }
        if !paused {
            idleSince = Date()
            armGraceTimer()
        }
    }

    /// The host reports that the client went away. Arm (or, on a repeat
    /// report, keep) the one-shot grace timer; it pauses capture unless a
    /// connect lands first. A monitor that is already paused stays silent —
    /// no timer, no wakeups.
    func noteClientDisconnected() {
        guard started else { return }
        guard !paused else {
            idleSince = nil
            return
        }
        if idleSince == nil {
            idleSince = Date()
        }
        guard graceTimer == nil else { return }
        armGraceTimer()
    }

    /// Notify the monitor immediately when the host already resumed capture on
    /// client connect so a pending grace timer cannot fire a duplicate pause
    /// (and the next pause cannot fire a spurious resume). The host owns the
    /// resume itself, so this only resets monitor state and cancels the timer.
    func noteClientConnected() {
        cancelGraceTimer()
        idleSince = nil
        paused = false
    }

    func stop() {
        started = false
        cancelGraceTimer()
        idleSince = nil
        paused = false
    }

    private func armGraceTimer() {
        cancelGraceTimer()
        guard let idleSince else { return }
        let remaining = graceSecs - Date().timeIntervalSince(idleSince)
        let delay = max(0, remaining)
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.graceTimerFired()
            }
        }
        t.tolerance = min(0.25, max(0.01, graceSecs * 0.05))
        RunLoop.main.add(t, forMode: .common)
        graceTimer = t
    }

    private func cancelGraceTimer() {
        graceTimer?.invalidate()
        graceTimer = nil
    }

    private func graceTimerFired() {
        graceTimer = nil
        guard started else { return }
        if isClientConnected() {
            // A connect landed without cancelling (defensive): drop the idle
            // clock and recover if capture was paused.
            idleSince = nil
            if paused {
                paused = false
                resume()
            }
            return
        }
        guard !paused else { return }
        guard let idleSince else { return }
        if Date().timeIntervalSince(idleSince) < graceSecs {
            // Fired early (clock stepped backwards): re-arm for the remainder.
            armGraceTimer()
            return
        }
        paused = true
        self.idleSince = nil
        pause()
    }
}

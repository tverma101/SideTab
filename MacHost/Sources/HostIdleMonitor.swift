import AppKit
import CoreGraphics

/// Sleep or switching users must not clear an active screen lock.
struct HostIdlePolicy {
    var locked = false
    var sleeping = false
    var sessionInactive = false

    var isIdle: Bool { locked || sleeping || sessionInactive }
}

@MainActor
final class HostIdleMonitor {
    private var policy = HostIdlePolicy()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private(set) var isIdle = false

    func start(onChange: @escaping (Bool) -> Void) {
        guard observers.isEmpty else { return }
        let distributed = DistributedNotificationCenter.default()
        let workspace = NSWorkspace.shared.notificationCenter

        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ update: @escaping (inout HostIdlePolicy) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    update(&self.policy)
                    if self.isIdle != self.policy.isIdle {
                        self.isIdle = self.policy.isIdle
                        onChange(self.isIdle)
                    }
                }
            }
            observers.append((center, token))
        }

        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) {
            // Recheck WindowServer in case a queued notification predates a new lock.
            $0.locked = Self.sessionInfo?["CGSSessionScreenIsLocked"] as? Bool ?? false
        }
        observe(workspace, NSWorkspace.willSleepNotification) { $0.sleeping = true }
        observe(workspace, NSWorkspace.didWakeNotification) {
            $0.sleeping = false
            if Self.sessionInfo?["CGSSessionScreenIsLocked"] as? Bool == true { $0.locked = true }
        }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) {
            $0.sessionInactive = false
            if Self.sessionInfo?["CGSSessionScreenIsLocked"] as? Bool == true { $0.locked = true }
        }

        let info = Self.sessionInfo
        policy.locked = info?["CGSSessionScreenIsLocked"] as? Bool ?? false
        policy.sessionInactive = info?[kCGSessionOnConsoleKey as String] as? Bool == false
        isIdle = policy.isIdle
    }

    func stop() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    private static var sessionInfo: [String: Any]? {
        CGSessionCopyCurrentDictionary() as? [String: Any]
    }
}

import AppKit

enum StandbyCorner: String, CaseIterable {
    case off, topLeft, topRight, bottomLeft, bottomRight

    var title: String {
        switch self {
        case .off: return "Off"
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }

    func contains(_ point: CGPoint, in screen: CGRect) -> Bool {
        let depth: CGFloat = 5
        // AppKit's top edge is reachable and maxX belongs to the next screen.
        guard point.x >= screen.minX, point.x < screen.maxX,
              point.y >= screen.minY, point.y <= screen.maxY else { return false }
        switch self {
        case .off: return false
        case .topLeft: return point.x - screen.minX < depth && screen.maxY - point.y < depth
        case .topRight: return screen.maxX - point.x < depth && screen.maxY - point.y < depth
        case .bottomLeft: return point.x - screen.minX < depth && point.y - screen.minY < depth
        case .bottomRight: return screen.maxX - point.x < depth && point.y - screen.minY < depth
        }
    }
}

enum StandbyCornerVisit {
    case outside, dwelling, handled

    mutating func pointerMoved(inside: Bool) -> Bool {
        if !inside {
            self = .outside
        } else if self == .outside {
            self = .dwelling
            return true
        }
        return false
    }

    mutating func finishDwell(inside: Bool) -> Bool {
        guard self == .dwelling else { return false }
        self = inside ? .handled : .outside
        return inside
    }
}

/// Mouse-only monitors wake on movement. Standby needs no recurring pointer poll.
@MainActor
final class StandbyHotCorner {
    private let onDwell: () -> Void
    private var corner: StandbyCorner = .off
    private var excludedDisplay: CGDirectDisplayID?
    private var visit: StandbyCornerVisit = .outside
    private var monitors: [Any] = []
    private var dwell: Timer?

    init(onDwell: @escaping () -> Void) {
        self.onDwell = onDwell
    }

    func configure(_ corner: StandbyCorner, excluding display: CGDirectDisplayID?) {
        guard self.corner != corner || excludedDisplay != display else { return }
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        self.corner = corner
        excludedDisplay = display
        cancelCurrentVisit()
        guard corner != .off else { return }

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }) {
            monitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.pointerMoved() }
            return event
        }) {
            monitors.append(monitor)
        }
    }

    func cancelCurrentVisit() {
        cancelTimer()
        visit = pointerIsInside ? .handled : .outside
    }

    private var pointerIsInside: Bool {
        guard corner != .off else { return false }
        let point = NSEvent.mouseLocation
        // Choose the display that actually contains the pointer, not merely
        // the first non-tablet screen. Multi-display frames need not share the
        // main display's origin, and a corner on another physical monitor is
        // still a real hot corner.
        for screen in NSScreen.screens {
            if let excludedDisplay {
                let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                if id?.uint32Value == excludedDisplay { continue }
            }
            if screen.frame.contains(point) {
                return corner.contains(point, in: screen.frame)
            }
        }
        return false
    }

    private func pointerMoved() {
        let inside = pointerIsInside
        if !inside {
            cancelTimer()
        } else if NSEvent.pressedMouseButtons != 0 {
            cancelCurrentVisit()
            return
        }
        guard visit.pointerMoved(inside: inside) else { return }
        dwell = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishDwell() }
        }
    }

    private func finishDwell() {
        dwell = nil
        if NSEvent.pressedMouseButtons != 0 {
            cancelCurrentVisit()
            return
        }
        let inside = pointerIsInside
        if visit.finishDwell(inside: inside) { onDwell() }
    }

    private func cancelTimer() {
        dwell?.invalidate()
        dwell = nil
    }
}

import Cocoa

/// Compact AppKit brightness control embedded in the existing status-item
/// menu. It uses the same persisted level and connection callback as the
/// streaming server, so the tablet can be set before it connects.
final class BrightnessMenuItemView: NSView {
    var onChange: ((UInt8) -> Void)?

    /// Minimum spacing between `onChange` sends during a continuous drag
    /// (~20 Hz). The label updates on every tick; only the downstream
    /// persist + control-channel send is throttled, and the final value is
    /// flushed on mouse-up.
    static let sendThrottleSeconds: TimeInterval = 0.05

    private let iconView: NSImageView
    private let titleLabel: NSTextField
    private let slider: NSSlider
    private let valueLabel: NSTextField
    private var lastSentAt: TimeInterval = 0
    private var pendingLevel: UInt8?
    private var pendingSend: DispatchWorkItem?

    init(level: UInt8) {
        iconView = NSImageView()
        titleLabel = NSTextField(labelWithString: "Brightness")
        slider = NSSlider()
        valueLabel = NSTextField(labelWithString: "")
        super.init(frame: NSRect(x: 0, y: 0, width: 282, height: 48))

        iconView.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "Brightness")
        iconView.contentTintColor = .secondaryLabelColor
        iconView.imageScaling = .scaleProportionallyUpOrDown

        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.textColor = .labelColor

        slider.minValue = Double(NativeBrightnessController.minimumLevel)
        slider.maxValue = Double(NativeBrightnessController.maximumLevel)
        slider.doubleValue = Double(NativeBrightnessController.clampedLevel(Int(level)))
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(valueChanged(_:))
        slider.setAccessibilityLabel("SideTab tablet brightness")

        valueLabel.alignment = .right
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        valueLabel.textColor = .secondaryLabelColor

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(slider)
        addSubview(valueLabel)
        updateValueLabel(for: UInt8(slider.integerValue))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let y = (bounds.height - 18) / 2
        iconView.frame = NSRect(x: 12, y: y, width: 18, height: 18)
        titleLabel.frame = NSRect(x: 36, y: y - 1, width: 72, height: 20)
        valueLabel.frame = NSRect(x: bounds.width - 48, y: y - 1, width: 38, height: 20)
        slider.frame = NSRect(x: 112, y: y, width: bounds.width - 166, height: 18)
    }

    @objc private func valueChanged(_ sender: NSSlider) {
        let level = UInt8(NativeBrightnessController.clampedLevel(sender.integerValue))
        updateValueLabel(for: level)
        if NSApp.currentEvent?.type == .leftMouseUp {
            pendingLevel = level
            flushPendingSend()
            return
        }
        sendThrottled(level)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            flushPendingSend()
        }
    }

    override func mouseUp(with event: NSEvent) {
        flushPendingSend()
        super.mouseUp(with: event)
    }

    /// Deliver the latest throttled drag value immediately, if any. Called
    /// on mouse-up so the persisted level always ends at the released
    /// position, not at the last 20 Hz tick.
    func flushPendingSend() {
        pendingSend?.cancel()
        pendingSend = nil
        guard let level = pendingLevel else { return }
        pendingLevel = nil
        lastSentAt = ProcessInfo.processInfo.systemUptime
        onChange?(level)
    }

    private func sendThrottled(_ level: UInt8) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastSentAt >= Self.sendThrottleSeconds {
            lastSentAt = now
            pendingLevel = nil
            pendingSend?.cancel()
            pendingSend = nil
            onChange?(level)
            return
        }
        pendingLevel = level
        guard pendingSend == nil else { return }
        let delay = Self.sendThrottleSeconds - (now - lastSentAt)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSend = nil
            guard let latest = self.pendingLevel else { return }
            self.pendingLevel = nil
            self.lastSentAt = ProcessInfo.processInfo.systemUptime
            self.onChange?(latest)
        }
        pendingSend = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateValueLabel(for level: UInt8) {
        let percent = Int((NativeBrightnessController.normalizedValue(for: level) * 100.0).rounded())
        valueLabel.stringValue = "\(percent)%"
        slider.setAccessibilityValue("\(percent) percent")
    }
}

import Foundation
import os

/// Per-stage timing for the host's frame pipeline.
///
/// The repository had no signpost interval, no Instruments template and no
/// per-stage wall-clock breakdown, so the only performance number available was
/// a single end-to-end "frame age" from capture PTS to send. That is enough to
/// see *that* the pipeline is slow but not *where*, which matters because the
/// obvious next question — "would a lower-level language be faster?" — is
/// unanswerable without knowing how much time is spent in Swift glue versus
/// inside VideoToolbox and the kernel.
///
/// These intervals make that question answerable directly in Instruments. They
/// answer the four stages a rewrite would have to target:
///   1. the ScreenCaptureKit callback itself
///   2. the hop onto the encode queue
///   3. `VTCompressionSessionEncodeFrame` (the hardware encoder's submit path)
///   4. the VideoToolbox output callback, where Annex-B framing happens
///
/// Cost when no trace is being recorded is not zero: on macOS 27 / Apple
/// silicon `OSSignposter.isEnabled` is true by default, and one begin/end
/// interval pair measures ~1 µs (~5 µs across all five stages on a frame).
/// These intervals are therefore gated behind an explicit launch-time opt-in
/// (`SIDESCREEN_SIGNPOSTS=1` or
/// `defaults write com.sidescreen.app SideScreen_exp_signposts -bool true`)
/// so steady-state streaming pays a single static bool check per stage.
///
/// Record a trace with:
///   xcrun xctrace record --template 'Time Profiler' \
///     --env SIDESCREEN_SIGNPOSTS=1 \
///     --launch -- /Applications/SideScreen.app/Contents/MacOS/SideScreen
enum FramePipelineSignpost {
    private static let subsystem = "com.sidescreen.framepipeline"
    static let defaultsKey = "SideScreen_exp_signposts"
    static let environmentKey = "SIDESCREEN_SIGNPOSTS"

    static func isEnabled(environment: [String: String], defaultsValue: Bool) -> Bool {
        if let raw = environment[environmentKey] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty {
                return trimmed == "1" || trimmed == "true" || trimmed == "yes"
            }
        }
        return defaultsValue
    }

    static let isEnabled: Bool = isEnabled(
        environment: ProcessInfo.processInfo.environment,
        defaultsValue: UserDefaults.standard.bool(forKey: defaultsKey)
    )

    // Category names double as the stage labels Instruments displays. These are
    // string literals rather than an enum because `OSSignposter` takes a
    // `StaticString` category, which cannot be a `RawRepresentable` raw type.
    static let captureCallback = OSSignposter(subsystem: subsystem, category: "SCK callback")
    static let encodeQueueHop = OSSignposter(subsystem: subsystem, category: "encode queue hop")
    static let vtEncodeSubmit =
        OSSignposter(subsystem: subsystem, category: "VTCompressionSessionEncodeFrame")
    static let vtOutputCallback =
        OSSignposter(subsystem: subsystem, category: "VT output / Annex-B framing")
    static let socketSend = OSSignposter(subsystem: subsystem, category: "NWConnection send")

    @inline(__always)
    static func beginInterval(
        _ signposter: OSSignposter,
        _ name: StaticString,
        uniqueID: Bool = false
    ) -> OSSignpostIntervalState? {
        guard isEnabled else { return nil }
        if uniqueID {
            let id = signposter.makeSignpostID()
            return signposter.beginInterval(name, id: id)
        }
        return signposter.beginInterval(name)
    }

    @inline(__always)
    static func endInterval(
        _ signposter: OSSignposter,
        _ name: StaticString,
        _ state: OSSignpostIntervalState?
    ) {
        guard let state else { return }
        signposter.endInterval(name, state)
    }
}

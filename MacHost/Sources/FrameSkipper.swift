import Foundation
import CoreVideo

/// FrameSkipper — SANDBOX-ONLY (efficiency audit Entry T, Lever 1). NOT
/// deployed to production or exp_bin.
///
/// Problem: on a static screen the pipeline encodes + tunnels + decodes +
/// presents ~55 pixel-identical frames per second (measured: 2.2 Mbps of
/// churn, tablet decode burn, bursty presents).
///
/// This gate hash-compares each captured frame against the last SENT frame
/// and skips encode+send when nothing changed:
///   - static screen  -> ~1 encode per keepalive interval (default 1.5s)
///   - content change -> full rate resumes instantly (hash mismatch)
///   - client connect -> forceNextFrame() (paired with encoder keyframe
///     request) guarantees the next frame goes out as an IDR
///
/// Hash: even-stride sampling of the Y plane (every 8th px/row) + CbCr plane
/// (every 8th byte/row) — ~91KB sampled for 2800×1752, FNV-1a 64, ~µs.
///
/// Knobs: SideScreen_exp_skipFrames = 1 (default 0 = off)
///        SideScreen_exp_skipKeepaliveMs = 1500 (default)
enum FrameSkipper {
    struct Decision {
        let skip: Bool
        let hash: UInt64
    }

    private static var lastHash: UInt64 = 0
    private static var lastSendNs: UInt64 = 0
    private static var forceNext = false
    private static let lock = NSLock()

    static var enabled: Bool {
        UserDefaults.standard.integer(forKey: "SideScreen_exp_skipFrames") > 0
    }

    static var keepaliveNs: UInt64 {
        let ms = UserDefaults.standard.integer(forKey: "SideScreen_exp_skipKeepaliveMs")
        return UInt64(ms > 0 ? ms : 1500) * 1_000_000
    }

    /// Force the next frame through (call alongside encoder.requestKeyframe()).
    static func forceNextFrame() {
        // One startup/reconnect keyframe is normal and merely primes the recovery
        // pulse counter. Repeated requests in a short window are strong evidence
        // of downstream decoder pressure, so let the USB load controller learn
        // from the same recovery path without changing the wire protocol.
        USBAdaptiveLoadController.shared.observeRecoveryPulse()

        // The production USB adaptive pacer sits before the optional hash gate,
        // so recovery/startup keyframes must bypass both layers.
        USBAdaptiveFramePacer.shared.forceNextFrame()
        lock.lock(); defer { lock.unlock() }
        forceNext = true
    }

    /// Stride-sampled FNV-1a 64 over the Y plane (every 8th pixel of every
    /// 8th row) and the interleaved CbCr plane (every 8th byte of every 8th
    /// row) — ~91 KB sampled for 2800×1752 instead of a 2–3 ms full-plane
    /// SHA-256 over 7.4 MB. A change confined between sample points is
    /// invisible to this gate; that is the documented trade for an
    /// experiment-only skip path, and the keepalive still bounds staleness.
    /// Buffer padding is never sampled (fresh SCStream buffers carry
    /// nondeterministic tail bytes that would defeat the comparison).
    static func hash(_ buf: CVPixelBuffer) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        func mix(_ byte: UInt8) {
            hash = (hash ^ UInt64(byte)) &* prime
        }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        if let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0) {
            let w = CVPixelBufferGetWidth(buf)
            let hh = CVPixelBufferGetHeight(buf)
            let rb = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
            let p = y.assumingMemoryBound(to: UInt8.self)
            var row = 0
            while row < hh {
                let base = row * rb
                var x = 0
                while x < w {
                    mix(p[base + x])
                    x += 8
                }
                row += 8
            }
        }
        if let c = CVPixelBufferGetBaseAddressOfPlane(buf, 1) {
            let cw = CVPixelBufferGetWidthOfPlane(buf, 1)
            let ch = CVPixelBufferGetHeightOfPlane(buf, 1)
            let rb = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
            let p = c.assumingMemoryBound(to: UInt8.self)
            var row = 0
            while row < ch {
                let base = row * rb
                var x = 0
                while x < cw * 2 {
                    mix(p[base + x])
                    x += 8
                }
                row += 8
            }
        }
        return hash
    }

    // --- trial instrumentation -------------------------------------------------
    // Counters live behind `lock` with the rest of the gate state: updating
    // them outside the lock raced every concurrent caller.
    private static var callCount = 0
    private static var skipCount = 0

    /// Decision: true = skip this frame (identical content, keepalive not
    /// due, no force pending). Call on the capture thread.
    static func decide(_ buf: CVPixelBuffer) -> Decision {
        decide(buf, keepaliveNs: keepaliveNs)
    }

    /// Decision with a session-cached keepalive so `UserDefaults` is never
    /// read on the frame path (and never under `lock`).
    static func decide(_ buf: CVPixelBuffer, keepaliveNs cachedKeepaliveNs: UInt64) -> Decision {
        let now = DispatchTime.now().uptimeNanoseconds
        let h = hash(buf)
        lock.lock()
        let skip: Bool
        if forceNext {
            skip = false
        } else if h != lastHash {
            skip = false
        } else if lastSendNs != 0 && now &- lastSendNs >= cachedKeepaliveNs {
            skip = false
        } else if lastSendNs == 0 {
            // Nothing sent yet this session: the first identical-hash frame
            // still goes out so the client has pixels to show.
            skip = false
        } else {
            skip = true
        }
        callCount += 1
        if skip { skipCount += 1 }
        let calls = callCount
        let skips = skipCount
        lock.unlock()
        if calls % 300 == 0 {
            debugLog("FrameSkipper: calls=" + String(calls) + " skipped=" + String(skips) + " (" + String(skips * 100 / calls) + "%) lastHash=" + String(h))
        }
        return Decision(skip: skip, hash: h)
    }

    /// Counter snapshot for tests.
    static func statsForTest() -> (calls: Int, skips: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (callCount, skipCount)
    }

    /// Record that a frame with this hash was handed to the encoder.
    static func noteSent(hash h: UInt64) {
        lock.lock(); defer { lock.unlock() }
        lastHash = h
        lastSendNs = DispatchTime.now().uptimeNanoseconds
        forceNext = false
    }

    /// Test hook: reset state between scenarios.
    static func resetForTest() {
        lock.lock(); defer { lock.unlock() }
        lastHash = 0
        lastSendNs = 0
        forceNext = false
        callCount = 0
        skipCount = 0
    }
}

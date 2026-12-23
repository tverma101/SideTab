import Foundation
import CoreVideo

/// DitherPass — slope-adaptive blue-noise (Bayer 8x8) dithering for the
/// 8-bit Y plane of the 4:2:0 capture buffer. EXPERIMENT-FORK ONLY.
///
/// Goal: break the step structure the tablet's video path re-quantizes into
/// visible banding (R1: 256 source levels collapse to ~98 with 2.8-step
/// jumps). Adding sub-visible blue noise before encode decorrelates the
/// tablet's per-pixel rounding: hard steps become mixed-level noise the eye
/// integrates as smooth.
///
/// Amplitude gating (the "engineered, not vibecoded" part):
///   A(x,y) = min(ampMax, (localRange/8) * k) — localRange is the 8px-window
///   difference in 8-bit LSB, so (localRange/8) is the local SLOPE in LSB/px.
///   - flat areas (range 0)  -> NO noise (grain-free surfaces)
///   - 1-LSB ramps           -> sub-LSB amplitude
///   - steep edges           -> capped at ampMax (invisible on high contrast)
/// The amplitude is measured against an UNMUTATED copy of the source rows:
/// measuring against the plane being written re-reads the noise this pass just
/// injected, so a flat region manufactures its own local contrast and fills in
/// with a visible value set — a direct violation of the contract above.
/// Static pattern -> no temporal shimmer. Offline-validated by the D-series
/// harness experiments (plateau collapse 17.8->2.8/1.5 post-Q98).
///
/// Knobs: SideScreen_exp_dither = 1|2 (ampMax in 8-bit LSB units; 0 = off)
///        SideScreen_exp_ditherK = 5.5 (default)
enum DitherPass {
    static let bayer: [Int] = [
        0, 48, 12, 60, 3, 51, 15, 63,
        32, 16, 44, 28, 35, 19, 47, 31,
        8, 56, 4, 52, 11, 59, 7, 55,
        40, 24, 36, 20, 43, 27, 39, 23,
        2, 50, 14, 62, 1, 49, 13, 61,
        34, 18, 46, 30, 33, 17, 45, 29,
        10, 58, 6, 54, 9, 57, 5, 53,
        42, 26, 38, 22, 41, 25, 37, 21,
    ]

    /// Window of the local-gradient estimate, in pixels. Also the divisor that
    /// turns an 8px LSB difference into a slope in LSB/px.
    private static let windowPx = 8

    /// Pristine source rows kept in a ring so the vertical half of the gradient
    /// never sees already-dithered pixels. Must be a power of two.
    private static let sourceRingRows = 8

    static var enabled: Bool {
        UserDefaults.standard.integer(forKey: "SideScreen_exp_dither") > 0
    }

    /// Amplitude cap in 8-bit LSB units, bounded by the container so the
    /// fixed-point noise multiply below cannot overflow.
    static var ampMax: Int {
        min(255, max(1, UserDefaults.standard.integer(forKey: "SideScreen_exp_dither")))
    }

    /// Slope gain, fixed point in 1/16 LSB units per LSB/px. Bounded so a typo
    /// in the knob cannot overflow the multiply.
    static var kQ16: Int {
        let k = UserDefaults.standard.double(forKey: "SideScreen_exp_ditherK")
        return min(4096, max(1, Int((k > 0 ? k : 5.5) * 16)))
    }

    /// Knobs cached at session start so the frame path never reads
    /// `UserDefaults`. `apply(_:)` with no knobs keeps the legacy
    /// read-once-per-call behavior for tests and the fallback path.
    struct Knobs: Equatable {
        let ampMax: Int
        let kQ16: Int
        let budgetUs: Int

        static var fromDefaults: Knobs {
            Knobs(ampMax: DitherPass.ampMax, kQ16: DitherPass.kQ16, budgetUs: DitherPass.budgetUs)
        }
    }

    /// Session-owned scratch, reused across frames instead of allocating
    /// ~44 KB per frame. Guarded by `bufferLock` because `apply` can be
    /// reached from the capture queue and from tests on any thread; the
    /// capture queue is serial, so the lock is uncontended in production.
    private static let bufferLock = NSLock()
    private static var scratchRing: [UInt8] = []
    private static var scratchRow: [UInt8] = []
    private static var scratchWidth = 0

    /// Drops the reused scratch buffers (pause/stop hygiene; they regrow on
    /// the next `apply`). Also the test hook for buffer-reuse assertions.
    static func releaseBuffers() {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        scratchRing = []
        scratchRow = []
        scratchWidth = 0
    }

    /// Reused-buffer capacity in bytes, for tests.
    static var scratchCapacityForTest: Int {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return scratchRing.count + scratchRow.count
    }

    /// Per-frame CPU budget (µs). Photo/video frames are the worst case for
    /// the per-pixel pass but banding is invisible there (noise-masked), so
    /// partial coverage is free perceptually. The stop row depends on content
    /// AND machine load, so the dithered band's lower edge can move between
    /// frames — a moving horizontal seam. Inside the dithered region the pattern
    /// is static, so there is no temporal shimmer; the moving edge is why this
    /// pass stays experiment-only.
    static var budgetUs: Int {
        let b = UserDefaults.standard.integer(forKey: "SideScreen_exp_ditherBudget")
        return b > 0 ? b : 4000
    }

    /// In-place dither of the Y plane. Returns false when the buffer format
    /// is not an 8-bit 4:2:0 biplanar (format guard, like PatternInjector).
    @discardableResult
    static func apply(_ buf: CVPixelBuffer) -> Bool {
        apply(buf, knobs: .fromDefaults)
    }

    /// Dither with session-cached knobs. The amplitude + apply sweeps are
    /// fused into one pass over each row: the row is first snapshotted into
    /// reused scratch, the fused pass measures both gradient axes against
    /// pristine pixels (the snapshot for x, the ring slot for y — slot
    /// `y & 7` still holds row y-8 because the snapshot lands in the ring
    /// only after the row is written), and only then writes the plane.
    @discardableResult
    static func apply(_ buf: CVPixelBuffer, knobs: Knobs) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(buf)
        guard fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            return false
        }
        bufferLock.lock()
        defer { bufferLock.unlock() }
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        guard let yb = CVPixelBufferGetBaseAddressOfPlane(buf, 0) else { return false }
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let p = yb.assumingMemoryBound(to: UInt8.self)
        let ampMaxQ = knobs.ampMax * 16
        let kQ = knobs.kQ16
        let budgetNs = Int64(knobs.budgetUs) * 1000
        let t0 = Int64(DispatchTime.now().uptimeNanoseconds)
        // Row padding is never read (x < w) and never snapshotted. Scratch is
        // reused across frames; it only grows when a wider frame arrives.
        if w > scratchWidth {
            scratchRing = [UInt8](repeating: 0, count: sourceRingRows * w)
            scratchRow = [UInt8](repeating: 0, count: w)
            scratchWidth = w
        }
        // Operate on the statics directly: a `var copy = scratchRing` would
        // copy-on-write on first mutation and allocate per frame anyway.
        // Hoist the array accesses into unsafe pointers once per frame: the
        // per-pixel pass is the only Swift loop in the pipeline, and bounds /
        // exclusivity checks on the static arrays dominated it. Row copies
        // use memcpy instead of byte loops.
        bayer.withUnsafeBufferPointer { bayer in
            scratchRing.withUnsafeMutableBufferPointer { ring in
                scratchRow.withUnsafeMutableBufferPointer { rowBuf in
                    guard let ringBasePtr = ring.baseAddress,
                          let rowPtr = rowBuf.baseAddress,
                          let bayerBase = bayer.baseAddress else { return }
                    for y in 0..<h {
                        if y & 63 == 0 && DispatchTime.now().uptimeNanoseconds - UInt64(t0) > UInt64(budgetNs) {
                            break  // time-boxed: photo frames degrade gracefully, no drops
                        }
                        let row = p + y * rowBytes
                        let ringRow = ringBasePtr + (y & (sourceRingRows - 1)) * w
                        let byRow = (y & 7) * 8
                        // Row pre-check: sample both axes against pristine source pixels.
                        // Flat rows still update sourceRing so later non-flat rows never
                        // compare against stale or zeroed ring entries.
                        var rowFlat = true
                        for s in 0..<8 {
                            let sx = (s * 2 + 1) * w / 16
                            let v = Int(row[sx])
                            let vy = y >= windowPx ? Int(ringRow[sx]) : v
                            let left = sx >= windowPx ? sx - windowPx : 0
                            if v - Int(row[left]) != 0 || v - vy != 0 {
                                rowFlat = false
                                break
                            }
                        }
                        if rowFlat {
                            memcpy(ringRow, row, w)
                            continue
                        }

                        // Snapshot the pristine row, then one fused measure+apply pass.
                        // `vx` reads the snapshot (never the plane being written) and
                        // `vy` reads ring slot `y & 7`, which still holds row y-8.
                        memcpy(rowPtr, row, w)
                        for x in 0..<w {
                            let v = Int(rowPtr[x])
                            let vx = Int(rowPtr[x >= windowPx ? x - windowPx : 0])
                            let vy = y >= windowPx ? Int(ringRow[x]) : v
                            let dx = abs(v - vx)
                            let dy = abs(v - vy)
                            let range = dx > dy ? dx : dy
                            let ampQ = min((range * kQ) / windowPx, ampMaxQ)
                            if ampQ == 0 { continue }  // flat: no noise
                            // noise = amp * (bayer/31.5 - 1)  in 1/16-LSB fixed point:
                            //   nQ = ampQ * (b*2 - 63);  noise_LSB = nQ / (16 * 63)
                            //   exact divisor 1008; approximated by *65>>16 (0.02% error)
                            let nQ = ampQ * (bayerBase[byRow + (x & 7)] * 2 - 63)
                            var nv = v + ((nQ * 65 + 32768) >> 16)  // round-to-nearest
                            if nv < 0 { nv = 0 } else if nv > 255 { nv = 255 }
                            row[x] = UInt8(nv)
                        }
                        memcpy(ringRow, rowPtr, w)
                    }
                }
            }
        }
        return true
    }
}

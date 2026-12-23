import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import os

/// In-sender test-pattern injection — RIG VALIDATION ONLY. This exists so a
/// validation run shows known pixels.
///
/// Enabled by `SideScreen_exp_pattern` = "gradient" | "lowramp" | "stepped" |
/// "text" | "color". ONE static pattern per sender run (NOT a wall-clock
/// cycle): SCStream freezes when the display is idle and the keepalive
/// re-encodes the last frame, so the tablet shows a stable pattern the whole
/// run.
///
/// This file is the single source of truth for the pattern math. An earlier
/// revision pointed at a "probes/offline_enc/main.swift" harness that never
/// existed in any commit on any branch, so nothing could drift out of lockstep
/// with it — the cross-reference was pure rot and has been removed.
///
/// Format guard: 8-bit full/video-range biplanar buffers (2 planes,
/// interleaved CbCr) are supported — 10-bit biplanar buffers no-op with a log
/// line.
enum PatternInjector {
    private static let cachedFileImage = OSAllocatedUnfairLock<(path: String, image: RGBImage)?>(initialState: nil)

    /// Everything that changes the rendered pixels. Compared field-by-field
    /// instead of building a formatted key string on every frame.
    private struct Signature: Equatable {
        let kind: String
        let path: String
        let width: Int
        let height: Int
        let format: OSType
        let fullRange: Bool
    }

    /// One-time log signatures for the current session. The renderer runs
    /// per frame, so an unconditional line per frame floods the log at
    /// capture rate; each distinct (kind, format, size) logs once instead.
    private static let logSignature = OSAllocatedUnfairLock<Signature?>(initialState: nil)
    private static let unsupportedSignature = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// Pre-rendered static pattern, keyed by everything that changes the
    /// pixels. The pattern is identical on every frame of a session, so it
    /// is rendered once into a scratch buffer and blitted per frame.
    private struct PreRendered: @unchecked Sendable {
        let signature: Signature
        let buffer: CVPixelBuffer
    }
    private static let preRenderedCache = OSAllocatedUnfairLock<PreRendered?>(initialState: nil)

    static func isActive() -> Bool {
        UserDefaults.standard.string(forKey: "SideScreen_exp_pattern") != nil
    }

    /// Pattern kind cached at session start (no per-frame defaults read).
    static var cachedKind: String {
        UserDefaults.standard.string(forKey: "SideScreen_exp_pattern") ?? ""
    }

    /// Pattern PNG file path cached at session start (no per-frame defaults read).
    static var cachedFilePath: String {
        UserDefaults.standard.string(forKey: "SideScreen_exp_patternFile") ?? ""
    }

    /// Drops the cached RGBA PNG (~19.6 MB at 2800×1752) and the pre-rendered
    /// pattern. Called when pattern mode turns off and on stop.
    static func releaseCachedPattern() {
        cachedFileImage.withLock { $0 = nil }
        preRenderedCache.withLock { $0 = nil }
    }

    /// Re-arms the once-per-session logs. Call at session start.
    static func resetSessionLogging() {
        logSignature.withLock { $0 = nil }
        unsupportedSignature.withLock { $0 = nil }
    }

    static func fill(_ buffer: CVPixelBuffer) {
        let kind = cachedKind
        fill(buffer, kind: kind, filePath: kind == "file" ? cachedFilePath : "")
    }

    /// Fill with a session-cached kind and optional cached file path (zero
    /// per-frame `UserDefaults` reads on the capture hot path).
    static func fill(_ buffer: CVPixelBuffer, kind: String, filePath: String? = nil) {
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        guard VideoColorProfile.isSupportedEightBit420(fmt) else {
            let signature = "unsupported-\(kind)-0x\(String(fmt, radix: 16))"
            let isNew = unsupportedSignature.withLock { state -> Bool in
                guard state != signature else { return false }
                state = signature
                return true
            }
            if isNew {
                debugLog("PatternInjector: format 0x\(String(fmt, radix: 16)) unsupported — skipping (10-bit path not supported on rig)")
            }
            return
        }
        let fullRange = VideoColorProfile.isFullRange(fmt)
        let path = kind == "file" ? (filePath ?? cachedFilePath) : ""
        let signature = Signature(
            kind: kind,
            path: path,
            width: w,
            height: h,
            format: fmt,
            fullRange: fullRange
        )

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }

        if let cached = preRenderedCache.withLock({ $0 }), cached.signature == signature {
            blit(from: cached.buffer, into: buffer)
        } else {
            // "file" mode: load a PNG (SideScreen_exp_patternFile) and blit
            // it 1:1. Used for the native-vs-stream chart A/B (2026-08-15).
            if kind == "file" {
                guard !path.isEmpty, let rgb = cachedOrLoadPNG(path) else {
                    debugLog("PatternInjector: file mode but no loadable PNG at '\(path)'")
                    return
                }
                fillFromRGB(rgb, into: buffer, fullRange: fullRange)
            } else {
                fillPattern(kind, buffer: buffer, base: base, fullRange: fullRange)
            }
            if let scratch = renderScratch(kind: kind, path: path, width: w, height: h, format: fmt, fullRange: fullRange) {
                preRenderedCache.withLock { $0 = PreRendered(signature: signature, buffer: scratch) }
            }
        }

        let isNewLog = logSignature.withLock { state -> Bool in
            guard state != signature else { return false }
            state = signature
            return true
        }
        if isNewLog {
            debugLog("PatternInjector: injected '\(kind)' \(w)x\(h)")
        }
    }

    /// Renders the pattern once into a scratch buffer of the same geometry
    /// so later frames are a plane blit. Returns nil when the scratch
    /// cannot be allocated or rendered (the live fill above already ran).
    private static func renderScratch(
        kind: String,
        path: String,
        width: Int,
        height: Int,
        format: OSType,
        fullRange: Bool
    ) -> CVPixelBuffer? {
        // Unknown kinds render nothing; `fillPattern` already logged them.
        let known: Set<String> = ["gradient", "lowramp", "stepped", "text", "color", "file"]
        guard known.contains(kind) else { return nil }
        var scratch: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs as CFDictionary, &scratch) == kCVReturnSuccess,
              let scratch else { return nil }
        CVPixelBufferLockBaseAddress(scratch, [])
        defer { CVPixelBufferUnlockBaseAddress(scratch, []) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(scratch, 0) else { return nil }
        if kind == "file" {
            guard let rgb = cachedOrLoadPNG(path) else { return nil }
            fillFromRGB(rgb, into: scratch, fullRange: fullRange)
        } else {
            fillPattern(kind, buffer: scratch, base: base, fullRange: fullRange)
        }
        return scratch
    }

    /// Row-wise plane copy from the pre-rendered scratch into a live buffer
    /// of the same geometry (strides may differ; the covered width is the
    /// smaller plane width). Caller holds the destination lock; the scratch
    /// buffer is locked here.
    private static func blit(from source: CVPixelBuffer, into dest: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(source, [.readOnly])
        defer { CVPixelBufferUnlockBaseAddress(source, [.readOnly]) }
        for plane in 0..<2 {
            guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                  let dstBase = CVPixelBufferGetBaseAddressOfPlane(dest, plane) else { continue }
            let rows = min(CVPixelBufferGetHeightOfPlane(source, plane), CVPixelBufferGetHeightOfPlane(dest, plane))
            let srcRow = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            let dstRow = CVPixelBufferGetBytesPerRowOfPlane(dest, plane)
            // Plane 1 is interleaved CbCr: width in pixels × 2 bytes.
            let bytesPerRow: Int
            if plane == 0 {
                bytesPerRow = min(CVPixelBufferGetWidthOfPlane(source, plane), CVPixelBufferGetWidthOfPlane(dest, plane))
            } else {
                bytesPerRow = min(CVPixelBufferGetWidthOfPlane(source, plane), CVPixelBufferGetWidthOfPlane(dest, plane)) * 2
            }
            for row in 0..<rows {
                memcpy(dstBase + row * dstRow, srcBase + row * srcRow, bytesPerRow)
            }
        }
    }

    struct RGBImage { let width: Int; let height: Int; let pixels: [UInt8] } // RGBA

    private static func cachedOrLoadPNG(_ path: String) -> RGBImage? {
        if let cached = cachedFileImage.withLock({ $0 }), cached.path == path {
            return cached.image
        }
        guard let loaded = loadPNG(path) else { return nil }
        cachedFileImage.withLock { $0 = (path, loaded) }
        debugLog("PatternInjector: loaded file \(path) (\(loaded.width)x\(loaded.height))")
        return loaded
    }

    static func loadPNG(_ path: String) -> RGBImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = img.width, h = img.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return RGBImage(width: w, height: h, pixels: pixels)
    }

    /// Blit an RGBA image into an 8-bit 420 buffer (Y + interleaved CbCr), 1:1
    /// at the buffer's top-left; un-covered area stays as-is. Encode samples
    /// in the same range as the destination buffer.
    static func fillFromRGB(
        _ rgb: RGBImage,
        into buffer: CVPixelBuffer,
        fullRange: Bool = true
    ) {
        let bw = CVPixelBufferGetWidth(buffer)
        let bh = CVPixelBufferGetHeight(buffer)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let cbCr = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let w = min(rgb.width, bw), h = min(rgb.height, bh)
        for y in 0..<h {
            let yp = yBase + y * yRow
            let cp = cbCr + (y / 2) * cRow
            for x in 0..<w {
                let o = (y * rgb.width + x) * 4
                let r = rgb.pixels[o], g = rgb.pixels[o + 1], b = rgb.pixels[o + 2]
                let (yv, cb, cr) = ycbcr(r, g, b, fullRange: fullRange)
                yp.advanced(by: x).storeBytes(of: yv, as: UInt8.self)
                let cx = x / 2
                cp.advanced(by: cx * 2).storeBytes(of: cb, as: UInt8.self)
                cp.advanced(by: cx * 2 + 1).storeBytes(of: cr, as: UInt8.self)
            }
        }
    }

    static func fillPattern(
        _ kind: String,
        buffer: CVPixelBuffer,
        base: UnsafeMutableRawPointer,
        fullRange: Bool = true
    ) {
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard let cbCr = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let cH = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let cw = CVPixelBufferGetWidthOfPlane(buffer, 1)

        // ---- Y plane (identical math to harness fillY8) ----
        switch kind {
        case "gradient":
            for y in 0..<h {
                let v = UInt8(min(255, y * 255 / max(h - 1, 1)))
                memset(
                    base + y * yRow,
                    Int32(VideoColorProfile.encodeLuma(Double(v), fullRange: fullRange)),
                    w
                )
            }
        case "lowramp":
            for y in 0..<h {
                let v = UInt8(min(64, y * 64 / max(h - 1, 1)))
                memset(
                    base + y * yRow,
                    Int32(VideoColorProfile.encodeLuma(Double(v), fullRange: fullRange)),
                    w
                )
            }
        case "stepped":
            let patches = 17, ph = h / patches
            for i in 0..<patches {
                let v = VideoColorProfile.encodeLuma(Double(i * 8), fullRange: fullRange)
                for y in (i * ph)..<min((i + 1) * ph, h) {
                    memset(base + y * yRow, Int32(v), w)
                }
            }
        case "text":
            for y in 0..<h {
                let row = base + y * yRow
                let band = (y / 90) % 4
                for x in 0..<w {
                    let xb = x % 48
                    var v: UInt8 = 255
                    switch band {
                    case 0: if xb < 1 { v = 0 }
                    case 1: if xb < 2 { v = 0 }
                    case 2: if xb < 4 { v = 0 }
                    default: if xb < 8 { v = 0 }
                    }
                    if x % 7 == 0 && y % 7 == 0 { v = 0 }
                    row.advanced(by: x).storeBytes(
                        of: VideoColorProfile.encodeLuma(Double(v), fullRange: fullRange),
                        as: UInt8.self
                    )
                }
            }
        case "color":
            let cols = 6, rows = 4
            let pw = w / cols, ph = h / rows
            for i in 0..<colorPatches.count {
                let (y, _, _) = ycbcr(
                    colorPatches[i].0,
                    colorPatches[i].1,
                    colorPatches[i].2,
                    fullRange: fullRange
                )
                let cx = i % cols, cy = i / cols
                for yy in (cy * ph)..<min((cy + 1) * ph, h) {
                    memset(base + yy * yRow + cx * pw, Int32(y), pw)
                }
            }
        default:
            debugLog("PatternInjector: unknown pattern '\(kind)' — no-op")
            return
        }

        // ---- CbCr plane (interleaved, 4:2:0: 1 pair per 2x2 luma) ----
        if kind == "color" {
            let cols = 6, rows = 4
            let cpw = cw / cols, cph = cH / rows
            for i in 0..<colorPatches.count {
                let (_, cb, cr) = ycbcr(
                    colorPatches[i].0,
                    colorPatches[i].1,
                    colorPatches[i].2,
                    fullRange: fullRange
                )
                let cx = i % cols, cy = i / cols
                for yy in (cy * cph)..<min((cy + 1) * cph, cH) {
                    let row = cbCr + yy * cRow
                    for xx in 0..<cpw {
                        let off = (cx * cpw + xx) * 2
                        row.advanced(by: off).storeBytes(of: cb, as: UInt8.self)
                        row.advanced(by: off + 1).storeBytes(of: cr, as: UInt8.self)
                    }
                }
            }
        } else {
            memset(cbCr, 128, cRow * cH)
        }
        // No per-render log here: `fill` logs once per session signature.
    }

    static let colorPatches: [(UInt8, UInt8, UInt8)] = [
        (255,255,255),(0,0,0),(255,0,0),(0,255,0),(0,0,255),(255,255,0),
        (0,255,255),(255,0,255),(245,222,179),(255,140,105),(135,206,250),(255,215,0),
        (64,64,64),(128,128,128),(192,192,192),(255,99,71),(60,179,113),(70,130,180),
        (255,182,193),(255,228,196),(176,224,230),(238,130,238),(255,160,122),(128,0,128),
    ]

    /// sRGB -> BT.709 YCbCr in the selected 8-bit range.
    static func ycbcr(
        _ r: UInt8,
        _ g: UInt8,
        _ b: UInt8,
        fullRange: Bool = true
    ) -> (UInt8, UInt8, UInt8) {
        let result = VideoColorProfile.ycbcr(
            red: r,
            green: g,
            blue: b,
            fullRange: fullRange
        )
        return (result.y, result.cb, result.cr)
    }
}

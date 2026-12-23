import Foundation
import CoreMedia
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// Uses ScreenCaptureKit's own change metadata instead of hashing a 2800x1752
/// pixel buffer. `nil` means the SDK/producer did not provide usable metadata,
/// so callers must encode normally. `false` means the key was present and the
/// frame contains no changed area.
///
/// Constraint worth knowing before trusting `false` right after a restart:
/// ScreenCaptureKit does not apply a correct attachment after
/// `updateConfiguration` (documented in WebRTC's screen_capturer_sck), so the
/// metadata can be stale for the first frames of a new configuration. The host
/// covers that by requesting a keyframe from the freshly built encoder before
/// restarting the stream, which forces at least one real encode per restart.
enum CaptureDirtyRectGate {
    /// Cached CFString key: `object(forKey:)` bridges a Swift String to
    /// NSString on every frame, and this lookup runs on every complete frame
    /// (and on every callback for the status key).
    private static let dirtyRectsKey = SCStreamFrameInfo.dirtyRects.rawValue as CFString
    private static let telemetryLock = NSLock()
    /// Frames whose dirty-rect attachment could not be decoded into rects at
    /// all. Without this, a silently dead optimization is indistinguishable
    /// from one that is correctly reporting "no change".
    private(set) static var unknownRepresentationCount = 0
    private(set) static var lastUnknownRepresentation: String?

    static func resetTelemetry() {
        telemetryLock.lock()
        unknownRepresentationCount = 0
        lastUnknownRepresentation = nil
        telemetryLock.unlock()
    }

    static func attachments(for sampleBuffer: CMSampleBuffer) -> NSDictionary? {
        guard let array = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              CFArrayGetCount(array) > 0,
              let first = CFArrayGetValueAtIndex(array, 0) else { return nil }
        // CoreMedia provides a dictionary for each sample. Keep the original
        // dictionary so reading one key doesn't bridge every entry to Swift.
        return Unmanaged<NSDictionary>.fromOpaque(first).takeUnretainedValue()
    }

    static func frameHasChanges(_ attachments: NSDictionary?) -> Bool? {
        guard let attachments else { return nil }
        let dictionary = attachments as CFDictionary
        let key = Unmanaged.passUnretained(dirtyRectsKey).toOpaque()
        guard let rawPointer = CFDictionaryGetValue(dictionary, key) else { return nil }
        let raw = Unmanaged<AnyObject>.fromOpaque(rawPointer).takeUnretainedValue()
        // The real attachment is a CFArray of CFDictionary rects — this is how
        // Chromium's production screen_capturer_sck.mm reads it, with
        // CGRectMakeWithDictionaryRepresentation. Apple's published header text
        // is stale, and for that representation BOTH `as? [CGRect]` and
        // `as? [NSValue]` return false, which made this gate answer nil
        // (never skip) for EVERY frame.
        if let changed = dictionaryRectsHaveChanges(raw) {
            return changed
        }

        if let rects = raw as? [CGRect] {
            return rects.contains { !$0.isNull && !$0.isEmpty }
        }

        // Foundation may bridge CGRect arrays through NSValue on other
        // SDK/runtime combinations. An explicitly empty array is an
        // unambiguous "nothing changed". Anything else must be provably rects:
        // NSNumber also bridges to NSValue, so a payload of numbers would
        // otherwise decode to zero rects and be reported as clean — a silently
        // frozen screen.
        if let values = raw as? [NSValue] {
            if values.isEmpty { return false }
            guard !values.contains(where: { $0 is NSNumber }) else {
                recordUnknownRepresentation(raw)
                return nil
            }
            return values.contains { value in
                let rect = value.rectValue
                return !rect.isNull && !rect.isEmpty
            }
        }

        recordUnknownRepresentation(raw)
        return nil
    }

    static func shouldSkip(
        frameHasChanges: Bool?,
        mutatesCapturedPixels: Bool
    ) -> Bool {
        guard !mutatesCapturedPixels else { return false }
        return frameHasChanges == false
    }

    /// nil when the payload is not the dictionary representation.
    private static func dictionaryRectsHaveChanges(_ raw: Any) -> Bool? {
        // `as? NSArray` rather than `as? CFArray`: the latter is an
        // unconditional success for Any, so it would claim payloads that are
        // not arrays at all.
        guard let elements = raw as? NSArray else { return nil }
        let array = elements as CFArray
        let count = CFArrayGetCount(array)
        for index in 0..<count {
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { return nil }
            let element = Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
            // CGRectMakeWithDictionaryRepresentation sends objectForKey: to
            // whatever it is handed, so a non-dictionary element raises an
            // NSInvalidArgumentException instead of returning false. The type
            // has to be checked before the call, never after.
            guard CFGetTypeID(element) == CFDictionaryGetTypeID() else { return nil }
            let dictionary = unsafeBitCast(element, to: CFDictionary.self)
            var rect = CGRect.zero
            // One undecodable element must not be mistaken for "clean".
            guard CGRectMakeWithDictionaryRepresentation(dictionary, &rect) else { return nil }
            // First changed rect decides the frame. Decoding the remaining
            // rects cannot change the answer, so stop here instead of paying
            // for every dictionary on a busy desktop.
            if !rect.isNull && !rect.isEmpty {
                return true
            }
        }
        return false
    }

    private static func recordUnknownRepresentation(_ raw: Any) {
        let description = String(describing: type(of: raw))
        telemetryLock.lock()
        unknownRepresentationCount += 1
        let isNewKind = lastUnknownRepresentation != description
        lastUnknownRepresentation = description
        let total = unknownRepresentationCount
        telemetryLock.unlock()
        // One line per distinct representation keeps the dead-gate signal
        // visible in the log without flooding it.
        if isNewKind || total % 1_000 == 0 {
            debugLog("Dirty-rect gate: unrecognized dirtyRects representation \(description) (\(total) frames) — dirty-rect skipping is inactive")
        }
    }
}

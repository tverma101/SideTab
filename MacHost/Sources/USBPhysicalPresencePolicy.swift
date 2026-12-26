import Foundation
import IOKit

struct USBPhysicalPresencePolicy {
    private(set) var boundSerial: String?
    private(set) var boundRegistryID: UInt64?
    private var consecutiveAbsences = 0

    mutating func bind(serial: String, attachments: [UInt64: String]?) {
        guard boundSerial == nil else { return }
        boundSerial = serial
        let ids = attachments?.compactMap { $0.value == serial ? $0.key : nil } ?? []
        if ids.count == 1 { boundRegistryID = ids.first }
    }

    // Registry IDs belong to one attachment. Replugging the same serial
    // creates a different entry, even if it happened between two polls.
    func registryAttachmentWasRemoved(from attachments: [UInt64: String]) -> Bool {
        boundRegistryID.map { attachments[$0] == nil } ?? false
    }

    // Some tablets don't publish a serial in IOKit. Fall back to two
    // successful ADB inventories; command failures aren't removal evidence.
    mutating func adbAttachmentWasRemoved(physicalSerials: [String]?) -> Bool {
        guard let boundSerial else { return false }
        guard let physicalSerials else {
            consecutiveAbsences = 0
            return false
        }
        if physicalSerials.contains(boundSerial) {
            consecutiveAbsences = 0
            return false
        }
        consecutiveAbsences += 1
        return consecutiveAbsences >= 2
    }

    static func registryAttachments() -> [UInt64: String]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var attachments: [UInt64: String] = [:]
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(device, &id) == KERN_SUCCESS else { return nil }
            let serial = IORegistryEntryCreateCFProperty(
                device, "USB Serial Number" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String
            attachments[id] = serial ?? ""
        }
        return IOIteratorIsValid(iterator) != 0 ? attachments : nil
    }

    /// True when a USB device on this Mac publishes the Android debugging
    /// interface (class 0xFF, subclass 0x42, protocol 1). macOS sees this even
    /// when the adb server has lost the tablet, which is what separates "adb
    /// needs a restart" from "no cable".
    static func debuggingInterfaceAttached() -> Bool {
        guard let matching = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary? else { return false }
        matching[kIOPropertyMatchKey] = [
            "bInterfaceClass": 0xFF,
            "bInterfaceSubClass": 0x42,
            "bInterfaceProtocol": 1,
        ]
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }
}

struct USBPhysicalPresencePolicy {
    private(set) var boundSerial: String?
    private var consecutiveAbsences = 0

    // Once bound, another USB tablet cannot replace this session's target.
    // Require two successful probes that omit it; command failures are not evidence.
    mutating func observe(physicalSerials: [String]?, verifiedSerial: String? = nil) -> Bool {
        guard let physicalSerials else {
            consecutiveAbsences = 0
            return false
        }
        guard let boundSerial else {
            if let verifiedSerial, physicalSerials == [verifiedSerial] {
                self.boundSerial = verifiedSerial
            }
            return false
        }
        if physicalSerials.contains(boundSerial) {
            consecutiveAbsences = 0
            return false
        }
        consecutiveAbsences += 1
        return consecutiveAbsences == 2
    }
}

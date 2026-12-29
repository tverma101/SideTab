import Foundation

enum HandshakeError: Error, Equatable {
    case invalidMagic
    case invalidName
    case truncated
}

enum HandshakeStatus: UInt8 {
    case ok = 0x00
    case invalidToken = 0x01
    case invalidMagic = 0x02
    case invalidName = 0x03
    /// Valid token, but the Mac is staying in USB mode.
    case hostInUSBMode = 0x04
    /// Valid token, and the Mac is restarting its server in wireless mode.
    case hostSwitchingToWireless = 0x05
}

struct ParsedHandshake {
    let token: Data
    let deviceName: String
}

enum HandshakeCodec {
    static let requestMagic: [UInt8] = [0x53, 0x53, 0x57, 0x41]   // "SSWA"
    static let responseMagic: [UInt8] = [0x53, 0x53, 0x57, 0x52]  // "SSWR"
    static let fixedPrefixLen = 4 + 32 + 1                         // magic + token + name_len

    /// Validates the fixed prefix and returns the declared device-name length.
    /// `StreamingServer` reads the request in two phases — it needs the name
    /// length before it can read the variable tail — so the prefix checks
    /// live here, next to the full parser, instead of being duplicated inline
    /// at the receive site. Checks run in `parseRequest` order: a prefix
    /// shorter than `fixedPrefixLen` is truncated, then magic, then the
    /// name-length range.
    static func requestNameLength(inPrefix prefix: Data) throws -> Int {
        guard prefix.count >= fixedPrefixLen else { throw HandshakeError.truncated }
        return try prefix.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { throw HandshakeError.truncated }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            guard bytes[0] == requestMagic[0], bytes[1] == requestMagic[1],
                  bytes[2] == requestMagic[2], bytes[3] == requestMagic[3] else {
                throw HandshakeError.invalidMagic
            }
            let nameLen = Int(bytes[36])
            guard (1...64).contains(nameLen) else { throw HandshakeError.invalidName }
            return nameLen
        }
    }

    /// Parses the variable-length request `[magic 4][token 32][name_len 1][name N]`.
    ///
    /// Reads the bytes in place: the only copies are the token handed back to
    /// the caller and the decoded name string, both required outputs. The
    /// previous implementation copied the whole request to `[UInt8]` and then
    /// sliced token and name out of that copy.
    static func parseRequest(_ data: Data) throws -> ParsedHandshake {
        try data.withUnsafeBytes { raw -> ParsedHandshake in
            guard data.count >= fixedPrefixLen, let base = raw.baseAddress else {
                throw HandshakeError.truncated
            }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            guard bytes[0] == requestMagic[0], bytes[1] == requestMagic[1],
                  bytes[2] == requestMagic[2], bytes[3] == requestMagic[3] else {
                throw HandshakeError.invalidMagic
            }
            let nameLen = Int(bytes[36])
            guard (1...64).contains(nameLen) else { throw HandshakeError.invalidName }
            guard data.count >= fixedPrefixLen + nameLen else { throw HandshakeError.truncated }
            let token = Data(bytes: bytes.advanced(by: 4), count: 32)
            let nameBytes = UnsafeBufferPointer(start: bytes.advanced(by: fixedPrefixLen), count: nameLen)
            guard let name = String(bytes: nameBytes, encoding: .utf8), !name.isEmpty else {
                throw HandshakeError.invalidName
            }
            return ParsedHandshake(token: token, deviceName: name)
        }
    }

    static func encodeResponse(status: HandshakeStatus) -> Data {
        Data(responseMagic + [status.rawValue])
    }
}

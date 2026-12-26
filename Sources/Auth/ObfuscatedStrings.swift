import Foundation

/// Default obfuscated auth endpoint. CI overwrites this file from GitHub Secrets
/// (`AUTH_BASE_URL`, `OBF_SEED`) prior to Release compilation so plain strings do not
/// appear directly in the binary.
enum ObfuscatedStrings {
    private static let key: [UInt8] = [0x5A, 0x3C, 0x91, 0xE7, 0x42, 0xB8, 0x1F, 0x6D]

    // XOR("https://auth.looooown.cc.cd", key)
    private static let authBaseBytes: [UInt8] = [
        0x32, 0x48, 0xE5, 0x97, 0x31, 0x82, 0x30, 0x42,
        0x3B, 0x49, 0xE5, 0x8F, 0x6C, 0xD4, 0x70, 0x02,
        0x35, 0x53, 0xFE, 0x90, 0x2C, 0x96, 0x7C, 0x0E,
        0x74, 0x5F, 0xF5
    ]

    static let appId = "shuttle-seat-ios"

    static var authBaseURL: String {
        decode(authBaseBytes, key: key)
    }

    static func decode(_ bytes: [UInt8], key: [UInt8]) -> String {
        guard !key.isEmpty else { return "" }
        let plain = bytes.enumerated().map { index, byte in
            byte ^ key[index % key.count]
        }
        return String(bytes: plain, encoding: .utf8) ?? ""
    }

    static func encode(_ plain: String, key: [UInt8]) -> [UInt8] {
        guard !key.isEmpty else { return [] }
        return Array(plain.utf8).enumerated().map { index, byte in
            byte ^ key[index % key.count]
        }
    }
}

import Foundation
import CommonCrypto
import Security

enum LibraryCryptoError: Error, LocalizedError {
    case invalidAESKey
    case aesEncryptionFailed(CCCryptorStatus)
    case invalidPublicKey
    case rsaEncryptionFailed

    var errorDescription: String? {
        switch self {
        case .invalidAESKey:
            return "AES 密钥必须为 16 个 UTF-8 字节。"
        case .aesEncryptionFailed(let status):
            return "AES 加密失败（\(status)）。"
        case .invalidPublicKey:
            return "RSA 公钥格式无效。"
        case .rsaEncryptionFailed:
            return "RSA 加密失败。"
        }
    }
}

enum LibraryCrypto {
    static let aesIV = "ABCDEF1234123412"

    static func generateAESKey(length: Int = 16) -> String {
        precondition(length >= 0, "AES key length must be nonnegative")
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8)
        var result = [UInt8]()
        result.reserveCapacity(length)
        var randomBytes = [UInt8](repeating: 0, count: 32)
        while result.count < length {
            let status = randomBytes.withUnsafeMutableBytes { bytes in
                SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
            }
            precondition(status == errSecSuccess, "Secure random generation failed")
            // Rejection sampling avoids modulo bias across the 62 characters.
            for byte in randomBytes where byte < 248 {
                result.append(alphabet[Int(byte) % alphabet.count])
                if result.count == length { break }
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    static func encryptSeatDevId(_ devId: Int, aesKey: String) throws -> String {
        return try encryptStringZeroPadded(String(devId), aesKey: aesKey)
    }

    static func encryptStringZeroPadded(_ plaintext: String, aesKey: String) throws -> String {
        let key = Data(aesKey.utf8)
        guard key.count == kCCKeySizeAES128 else { throw LibraryCryptoError.invalidAESKey }
        let iv = Data(aesIV.utf8)
        var input = Data(plaintext.utf8)
        let remainder = input.count % kCCBlockSizeAES128
        if input.isEmpty {
            input.append(Data(repeating: 0, count: kCCBlockSizeAES128))
        } else if remainder != 0 {
            input.append(Data(repeating: 0, count: kCCBlockSizeAES128 - remainder))
        }
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var outputLength = 0
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                input.withUnsafeBytes { inputBytes in
                    output.withUnsafeMutableBytes { outputBytes in
                        CCCrypt(
                            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                            keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                            inputBytes.baseAddress, input.count,
                            outputBytes.baseAddress, outputCapacity, &outputLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw LibraryCryptoError.aesEncryptionFailed(status) }
        return output.prefix(outputLength).map { String(format: "%02X", $0) }.joined()
    }

    static func stripSPKIHeaderToPKCS1(_ spkiData: Data) throws -> Data {
        var document = DERReader(bytes: Array(spkiData))
        let sequence = try document.read(tag: 0x30)
        guard document.isAtEnd else { throw LibraryCryptoError.invalidPublicKey }
        var spki = DERReader(bytes: sequence)
        var algorithm = DERReader(bytes: try spki.read(tag: 0x30))
        let oid = try algorithm.read(tag: 0x06)
        // rsaEncryption, 1.2.840.113549.1.1.1.
        guard oid == [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01] else {
            throw LibraryCryptoError.invalidPublicKey
        }
        if !algorithm.isAtEnd {
            guard try algorithm.read(tag: 0x05).isEmpty else {
                throw LibraryCryptoError.invalidPublicKey
            }
        }
        guard algorithm.isAtEnd else { throw LibraryCryptoError.invalidPublicKey }
        let bitString = try spki.read(tag: 0x03)
        guard spki.isAtEnd, bitString.first == 0 else { throw LibraryCryptoError.invalidPublicKey }
        let pkcs1 = Array(bitString.dropFirst())
        var keyDocument = DERReader(bytes: pkcs1)
        var key = DERReader(bytes: try keyDocument.read(tag: 0x30))
        guard keyDocument.isAtEnd else { throw LibraryCryptoError.invalidPublicKey }
        try key.readPositiveInteger()
        try key.readPositiveInteger()
        guard key.isAtEnd else { throw LibraryCryptoError.invalidPublicKey }
        return Data(pkcs1)
    }

    static func encryptAESKeyWithRSA(_ aesKey: String, spkiBase64PublicKey: String) throws -> String {
        let plaintext = Data(aesKey.utf8)
        guard plaintext.count == kCCKeySizeAES128 else { throw LibraryCryptoError.invalidAESKey }
        let base64 = spkiBase64PublicKey.components(separatedBy: .whitespacesAndNewlines).joined()
        guard let spki = Data(base64Encoded: base64) else { throw LibraryCryptoError.invalidPublicKey }
        let pkcs1 = try stripSPKIHeaderToPKCS1(spki)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic
        ]
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) else {
            _ = error?.takeRetainedValue()
            throw LibraryCryptoError.invalidPublicKey
        }
        guard SecKeyIsAlgorithmSupported(publicKey, .encrypt, .rsaEncryptionPKCS1) else {
            throw LibraryCryptoError.invalidPublicKey
        }
        guard let encrypted = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionPKCS1, plaintext as CFData, &error) else {
            _ = error?.takeRetainedValue()
            throw LibraryCryptoError.rsaEncryptionFailed
        }
        return (encrypted as Data).base64EncodedString()
    }

    private struct DERReader {
        let bytes: [UInt8]
        private var offset = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        var isAtEnd: Bool { offset == bytes.count }

        mutating func read(tag: UInt8) throws -> [UInt8] {
            guard bytes.count - offset >= 2, bytes[offset] == tag else {
                throw LibraryCryptoError.invalidPublicKey
            }
            offset += 1
            let firstLength = bytes[offset]
            offset += 1
            var length = Int(firstLength)
            if firstLength & 0x80 != 0 {
                let lengthBytes = Int(firstLength & 0x7F)
                guard lengthBytes > 0, lengthBytes <= MemoryLayout<Int>.size,
                      lengthBytes <= bytes.count - offset, bytes[offset] != 0 else {
                    throw LibraryCryptoError.invalidPublicKey
                }
                length = 0
                for _ in 0..<lengthBytes {
                    let byte = Int(bytes[offset])
                    guard length <= (Int.max - byte) / 256 else {
                        throw LibraryCryptoError.invalidPublicKey
                    }
                    length = length * 256 + byte
                    offset += 1
                }
                guard length >= 128 else { throw LibraryCryptoError.invalidPublicKey }
            }
            guard length <= bytes.count - offset else { throw LibraryCryptoError.invalidPublicKey }
            let payload = Array(bytes[offset..<(offset + length)])
            offset += length
            return payload
        }

        mutating func readPositiveInteger() throws {
            let value = try read(tag: 0x02)
            guard let first = value.first, first & 0x80 == 0,
                  value.contains(where: { $0 != 0 }) else {
                throw LibraryCryptoError.invalidPublicKey
            }
            if value.count > 1 && first == 0 && value[1] & 0x80 == 0 {
                throw LibraryCryptoError.invalidPublicKey
            }
        }
    }
}

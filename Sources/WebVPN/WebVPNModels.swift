import Foundation
import CommonCrypto

struct WebVPNSession: Codable, Equatable {
    var cookieHeader: String
    var username: String? = nil
    var displayName: String? = nil
    var savedAt: Date = Date()
    var lastRefreshedAt: Date? = nil
    /// CAS cookies captured during the QR/web login, including the TGC. Kept in the
    /// same encrypted Keychain item as the WebVPN session so silent CAS SSO can mint
    /// a fresh `wengine_vpn_ticket` when the old one reaches its absolute TTL.
    var casCookieHeader: String? = nil
}

struct WebVPNUserInfo: Codable, Equatable {
    var username: String
    var userType: String? = nil
    var selfAccess: Bool = false
}

struct CampusVisitorSession: Codable, Equatable {
    var cookieHeader: String
    var displayName: String? = nil
    var departmentId: Int? = nil
    var departmentName: String? = nil
    var viaWebVPN: Bool = false
    var savedAt: Date = Date()
    var lastRefreshedAt: Date? = nil
}

struct QRSession: Identifiable, Equatable {
    var id: String
    var uuid: String
    var qrURL: String
    var createdAt: Date
    var expiresAt: Date

    init(id: String? = nil, uuid: String, qrURL: String, createdAt: Date = Date(), expiresAt: Date) {
        self.id = id ?? uuid
        self.uuid = uuid
        self.qrURL = qrURL
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

enum QRPollResult: Equatable {
    case pending(remainingSeconds: Int)
    case authenticated(WebVPNSession)
    case expired
}

enum ProbeResult: Equatable {
    case valid(WebVPNSession)
    case expired
    case networkError(String)
}

enum WebVPNTargetHost: String, CaseIterable {
    case cas = "cas.bucm.edu.cn"
    case library = "kjyy.bucm.edu.cn"
    case workflow = "workflow.bucm.edu.cn"
    case shuttle = "zhhq.bucm.edu.cn"
}

@MainActor
protocol WebVPNAuthProviding: AnyObject {
    var webVPNSession: WebVPNSession? { get }
    var visitorSession: CampusVisitorSession? { get }
    var isWebVPNAuthenticated: Bool { get }
    var isVisitorAuthenticated: Bool { get }

    func verifyWebVPNSession() async -> Bool
    func refreshWebVPNSessionIfNeeded() async -> Bool
    func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String)
    func updateVisitorCookieIfRefreshed(_ newCookieHeader: String)
    func saveVisitorSession(_ session: CampusVisitorSession)
}

enum WebVPNURLRewriter {
    static let origin = "https://webvpn.bucm.edu.cn"
    private static let key = Array("wrdvpnisthebest!".utf8)

    static func encryptHost(_ host: String) -> String {
        precondition(key.count == kCCKeySizeAES128)
        let plaintext = Array(host.utf8)
        var feedback = key
        var ciphertext: [UInt8] = []
        ciphertext.reserveCapacity(plaintext.count)

        for offset in stride(from: 0, to: plaintext.count, by: kCCBlockSizeAES128) {
            var keystream = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
            var bytesWritten = 0
            let status = key.withUnsafeBytes { keyBytes in
                feedback.withUnsafeBytes { feedbackBytes in
                    keystream.withUnsafeMutableBytes { outputBytes in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode),
                            keyBytes.baseAddress, key.count, nil,
                            feedbackBytes.baseAddress, feedback.count,
                            outputBytes.baseAddress, outputBytes.count, &bytesWritten
                        )
                    }
                }
            }
            precondition(status == kCCSuccess && bytesWritten == kCCBlockSizeAES128)
            let blockCount = min(kCCBlockSizeAES128, plaintext.count - offset)
            let block = (0..<blockCount).map { plaintext[offset + $0] ^ keystream[$0] }
            ciphertext.append(contentsOf: block)
            if blockCount == kCCBlockSizeAES128 {
                feedback = block
            }
        }

        return (key + ciphertext).map { String(format: "%02x", $0) }.joined()
    }

    static func proxyURL(
        scheme: String = "https",
        host: String,
        port: Int? = nil,
        path: String = "/",
        query: String? = nil
    ) -> URL? {
        let scheme = scheme.lowercased()
        guard ["http", "https"].contains(scheme),
              !host.isEmpty,
              host.utf8.count <= 253,
              host.range(of: "^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\\z", options: .regularExpression) != nil,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.utf8.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-")
              }),
              port.map({ (1...65535).contains($0) }) ?? true,
              path.hasPrefix("/"),
              let normalizedPath = normalizeTargetPath(path),
              let encodedPath = encodeComponent(normalizedPath, allowedCharacters: .urlPathAllowed) else { return nil }

        var components = URLComponents(string: origin)
        let proxyScheme = port.map { "\(scheme)-\($0)" } ?? scheme
        components?.percentEncodedPath = "/\(proxyScheme)/\(encryptHost(host))\(encodedPath)"
        if let query = query {
            guard let encodedQuery = encodeComponent(query, allowedCharacters: .urlQueryAllowed) else { return nil }
            components?.percentEncodedQuery = encodedQuery
        }
        return components?.url
    }

    static func targetBaseURL(for target: WebVPNTargetHost, viaWebVPN: Bool = true) -> URL {
        if viaWebVPN {
            return proxyURL(host: target.rawValue)!
        }
        return URL(string: "https://\(target.rawValue)/")!
    }

    private static func normalizeTargetPath(_ path: String) -> String? {
        let stripped = path.dropFirst()
        let parts = stripped.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var stack: [String] = []
        var trailingSlash = false
        for raw in parts {
            guard let decoded = raw.removingPercentEncoding else { return nil }
            if decoded == "." {
                trailingSlash = true
            } else if decoded == ".." {
                if !stack.isEmpty { stack.removeLast() }
                trailingSlash = true
            } else {
                stack.append(raw)
                trailingSlash = false
            }
        }
        var joined = "/" + stack.joined(separator: "/")
        if trailingSlash && !joined.hasSuffix("/") {
            joined += "/"
        }
        return joined
    }

    private static func encodeComponent(_ value: String, allowedCharacters: CharacterSet) -> String? {
        guard value.range(of: "%(?![0-9A-Fa-f]{2})", options: .regularExpression) == nil else { return nil }
        var allowedCharacters = allowedCharacters
        allowedCharacters.insert(charactersIn: "%")
        allowedCharacters.remove(charactersIn: "#")
        return value.addingPercentEncoding(withAllowedCharacters: allowedCharacters)
    }
}


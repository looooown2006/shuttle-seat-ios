import Foundation
import XCTest
@testable import ShuttleSeat

private final class AuthMemoryVault: VaultStorage {
    private var storage: [String: Data] = [:]

    func save<T: Encodable>(_ value: T, key: String) throws {
        storage[key] = try JSONEncoder().encode(value)
    }

    func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = storage[key] else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func delete(key: String) {
        storage.removeValue(forKey: key)
    }
}

final class AppAuthTests: XCTestCase {
    func testObfuscatedURLRoundTrip() {
        XCTAssertEqual(ObfuscatedStrings.authBaseURL, "https://auth.looooown.cc.cd")
        let key: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        let sample = "https://example.looooown.cc.cd"
        let encoded = ObfuscatedStrings.encode(sample, key: key)
        XCTAssertNotEqual(encoded, Array(sample.utf8))
        XCTAssertEqual(ObfuscatedStrings.decode(encoded, key: key), sample)
    }

    func testJWTDecoderParsesPayload() {
        let header = Data("{\"alg\":\"HS256\",\"typ\":\"JWT\"}".utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        let payload = Data("{\"sub\":\"owner\",\"did\":\"ios-1\",\"app\":\"shuttle-seat-ios\",\"exp\":1900000000}".utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let decoded = AppAuthJWTDecoder.decodePayload("\(header).\(payload).sig")
        XCTAssertEqual(decoded?.sub, "owner")
        XCTAssertEqual(decoded?.did, "ios-1")
        XCTAssertEqual(decoded?.app, "shuttle-seat-ios")
        XCTAssertEqual(decoded?.exp, 1_900_000_000)
    }

    @MainActor
    func testOfflineGraceAndIntegrityLock() throws {
        let vault = AuthMemoryVault()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let session = AppAuthSession(
            username: "owner",
            deviceId: "ios-device-001",
            appId: "shuttle-seat-ios",
            accessToken: "a.b.c",
            refreshToken: "rt",
            accessExpiresAt: now.timeIntervalSince1970 + 3600,
            lastVerifiedAt: now.timeIntervalSince1970
        )
        try vault.save(session, key: "app_auth_session_v1")

        // Within offline grace
        var currentNow = now.addingTimeInterval(6 * 3600)
        let store = AppAuthStore(
            vault: vault,
            client: AppAuthClient(baseURLString: "https://auth.looooown.cc.cd"),
            integrityCheck: { true },
            nowProvider: { currentNow }
        )
        XCTAssertTrue(store.isUnlocked)

        // Past offline grace and access expiry -> locked
        currentNow = now.addingTimeInterval(13 * 3600)
        store.evaluateLocalUnlockState()
        XCTAssertFalse(store.isUnlocked)

        // Integrity failure wipes session and locks
        try vault.save(session, key: "app_auth_session_v1")
        let tampered = AppAuthStore(
            vault: vault,
            client: AppAuthClient(baseURLString: "https://auth.looooown.cc.cd"),
            integrityCheck: { false },
            nowProvider: { now }
        )
        XCTAssertFalse(tampered.isUnlocked)
        XCTAssertNil(vault.load(AppAuthSession.self, key: "app_auth_session_v1"))
    }
}

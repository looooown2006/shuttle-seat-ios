import CryptoKit
import Foundation
import Security
import UIKit

@MainActor
final class AppAuthStore: ObservableObject {
    static weak var shared: AppAuthStore?

    private static let sessionKey = "app_auth_session_v1"
    private static let deviceIdKey = "app_auth_device_id_v1"
    private static let deviceKeyKey = "app_auth_device_p256_v1"

    static let offlineGraceSeconds: TimeInterval = 12 * 60 * 60
    private static let refreshLeadSeconds: TimeInterval = 2 * 60 * 60
    private static let verifyIntervalSeconds: TimeInterval = 30 * 60
    private static let maxClockRollbackSeconds: TimeInterval = 60

    @Published private(set) var session: AppAuthSession?
    @Published private(set) var isUnlocked: Bool = false
    @Published private(set) var isBusy: Bool = false
    @Published var errorMessage: String = ""

    private let vault: VaultStorage
    private let client: AppAuthClient
    private let integrityCheck: () -> Bool
    private let nowProvider: () -> Date
    private var lastRevalidateAttempt: TimeInterval = 0
    private var authGeneration: UInt64 = 0

    init(
        vault: VaultStorage = KeychainStore.shared,
        client: AppAuthClient = AppAuthClient(),
        integrityCheck: @escaping () -> Bool = { AppIntegrityGuard.evaluateEnvironment() },
        nowProvider: @escaping () -> Date = { Date() }
    ) {
        self.vault = vault
        self.client = client
        self.integrityCheck = integrityCheck
        self.nowProvider = nowProvider
        self.session = vault.load(AppAuthSession.self, key: Self.sessionKey)
        Self.shared = self
        evaluateLocalUnlockState()
    }

    static func isPersistedSessionUnlocked(
        vault: VaultStorage = KeychainStore.shared,
        now: Date = Date()
    ) -> Bool {
        guard AppIntegrityGuard.evaluateEnvironment(),
              let saved = vault.load(AppAuthSession.self, key: sessionKey) else {
            return false
        }
        let ts = now.timeIntervalSince1970
        if ts < saved.lastVerifiedAt - maxClockRollbackSeconds {
            return false
        }
        return ts <= max(saved.accessExpiresAt, saved.lastVerifiedAt + offlineGraceSeconds)
    }

    func evaluateLocalUnlockState() {
        guard integrityCheck() else {
            clearLocalSession()
            errorMessage = AppAuthError.integrityViolation.localizedDescription
            return
        }
        guard let saved = session else {
            isUnlocked = false
            return
        }
        let now = nowProvider().timeIntervalSince1970
        if now < saved.lastVerifiedAt - Self.maxClockRollbackSeconds {
            isUnlocked = false
            errorMessage = "系统时间异常，请重新验证"
            return
        }
        let deadline = max(saved.accessExpiresAt, saved.lastVerifiedAt + Self.offlineGraceSeconds)
        isUnlocked = now <= deadline
        if !isUnlocked {
            errorMessage = "登录已过期，请重新验证"
        }
    }

    func login(username: String, password: String) async {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty else {
            errorMessage = "请输入账号和密码"
            return
        }
        guard integrityCheck() else {
            clearLocalSession()
            errorMessage = AppAuthError.integrityViolation.localizedDescription
            return
        }
        authGeneration &+= 1
        let gen = authGeneration
        isBusy = true
        errorMessage = ""
        defer {
            if authGeneration == gen {
                isBusy = false
            }
        }

        do {
            let deviceId = try loadOrCreateDeviceId()
            let key = try loadOrCreateDeviceKey()
            let pubB64 = key.publicKey.x963Representation.base64EncodedString()
            let devName = UIDevice.current.model
            let newSession = try await client.login(
                username: trimmedUser,
                password: password,
                deviceId: deviceId,
                devicePublicKeyB64: pubB64,
                deviceName: devName,
                now: nowProvider()
            )
            guard authGeneration == gen else {
                await client.logout(accessToken: newSession.accessToken)
                return
            }
            do {
                try vault.save(newSession, key: Self.sessionKey)
            } catch {
                await client.logout(accessToken: newSession.accessToken)
                throw error
            }
            session = newSession
            isUnlocked = true
            errorMessage = ""
        } catch let err as AppAuthError {
            if authGeneration == gen {
                errorMessage = err.localizedDescription
                isUnlocked = false
            }
        } catch {
            if authGeneration == gen {
                errorMessage = error.localizedDescription
                isUnlocked = false
            }
        }
    }

    func handleBecomeActive() async {
        evaluateLocalUnlockState()
        guard let current = session else { return }
        let gen = authGeneration
        let now = nowProvider().timeIntervalSince1970
        let clockRolledBack = now < current.lastVerifiedAt - Self.maxClockRollbackSeconds
        guard clockRolledBack || now - lastRevalidateAttempt >= 10 else { return }
        let needsRefresh = clockRolledBack || now >= current.accessExpiresAt - Self.refreshLeadSeconds
        let needsVerify = now - current.lastVerifiedAt >= Self.verifyIntervalSeconds
        guard needsRefresh || needsVerify else { return }

        lastRevalidateAttempt = now
        do {
            if needsRefresh {
                try await refreshSession(current: current, expectedGeneration: gen)
            } else {
                try await client.verify(accessToken: current.accessToken)
                guard authGeneration == gen, session == current else { return }
                var updated = current
                updated.lastVerifiedAt = nowProvider().timeIntervalSince1970
                try vault.save(updated, key: Self.sessionKey)
                session = updated
                isUnlocked = true
                errorMessage = ""
            }
        } catch let err as AppAuthError where err.isFatalAuthFailure {
            guard authGeneration == gen, session == current else { return }
            clearLocalSession()
            errorMessage = err.localizedDescription
        } catch {
            guard authGeneration == gen, session == current else { return }
            evaluateLocalUnlockState()
        }
    }

    func logout() async {
        let token = session?.accessToken
        clearLocalSession()
        errorMessage = ""
        if let token {
            await client.logout(accessToken: token)
        }
    }

    private func refreshSession(current: AppAuthSession, expectedGeneration: UInt64) async throws {
        let key = try loadOrCreateDeviceKey()
        let timestamp = Int(nowProvider().timeIntervalSince1970)
        let nonce = try Self.randomNonce()
        let canonical = "refresh\n\(current.username)\n\(current.deviceId)\n\(timestamp)\n\(nonce)\n\(current.appId)"
        let signature = try key.signature(for: Data(canonical.utf8))
        let renewed = try await client.refresh(
            session: current,
            timestamp: timestamp,
            nonce: nonce,
            signatureB64: signature.rawRepresentation.base64EncodedString(),
            now: nowProvider()
        )
        guard authGeneration == expectedGeneration, session == current else {
            await client.logout(accessToken: renewed.accessToken)
            return
        }
        do {
            try vault.save(renewed, key: Self.sessionKey)
        } catch {
            await client.logout(accessToken: renewed.accessToken)
            clearLocalSession()
            throw error
        }
        session = renewed
        isUnlocked = true
        errorMessage = ""
    }

    private func clearLocalSession() {
        authGeneration &+= 1
        vault.delete(key: Self.sessionKey)
        session = nil
        isUnlocked = false
    }

    private func loadOrCreateDeviceId() throws -> String {
        if let existing = vault.load(String.self, key: Self.deviceIdKey), !existing.isEmpty {
            return existing
        }
        let created = "ios-\(UUID().uuidString.lowercased())"
        try vault.save(created, key: Self.deviceIdKey)
        return created
    }

    private func loadOrCreateDeviceKey() throws -> P256.Signing.PrivateKey {
        if let rawB64 = vault.load(String.self, key: Self.deviceKeyKey),
           let raw = Data(base64Encoded: rawB64),
           let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            return key
        }
        let created = P256.Signing.PrivateKey()
        try vault.save(created.rawRepresentation.base64EncodedString(), key: Self.deviceKeyKey)
        return created
    }

    private static func randomNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw AppAuthError.serverError("随机数生成失败")
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

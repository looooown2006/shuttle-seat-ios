import Combine
import Foundation
import UIKit

@MainActor
final class WebVPNStore: ObservableObject, WebVPNAuthProviding {
    @Published private(set) var webVPNSession: WebVPNSession?
    @Published private(set) var visitorSession: CampusVisitorSession?
    @Published private(set) var isRefreshing = false
    @Published private(set) var statusMessage = ""
    @Published private(set) var isError = false
    @Published private(set) var webVPNHealth: ServiceHealthSnapshot.ProbeState = .idle
    @Published private(set) var libraryHealth: ServiceHealthSnapshot.ProbeState = .idle
    @Published private(set) var workflowHealth: ServiceHealthSnapshot.ProbeState = .idle
    @Published private(set) var isProbingServices = false
    @Published private(set) var lastHealthCheckAt: Date?
    /// Username of the optional CAS auto-login credential (shown in Settings).
    @Published private(set) var casAutoLoginUsername: String?

    let client: WebVPNClient
    private let vault: VaultStorage
    private static let webVPNSessionKey = "session:webvpn"
    private static let visitorSessionKey = "session:campus-visitor"
    private static let casCredentialKey = "credentials:cas-auto-login"
    private static let refreshInterval: TimeInterval = 5 * 60
    private static let networkRetryCooldown: TimeInterval = 15
    var allowBackgroundRefresh: (() -> Bool)?
    private var keepAliveTimer: Timer?
    private var refreshTask: Task<Bool, Never>?
    private(set) var sessionRevision = UUID()
    private(set) var webVPNCookieRevision = UUID()
    private(set) var visitorSessionRevision = UUID()
    private var sessionIdentityRevision = UUID()
    private var healthRevision = UUID()
    private var casCredentialRevision = UUID()
    private var casCookieRevision = UUID()
    private var pendingCASCookieHeader: (header: String, identityRevision: UUID)?
    private var lastRefreshAttemptAt: Date?
    private var lastRefreshSucceeded = false
    private var lastRefreshFailedDueToNetwork = false
    private var casCredential: CASAutoLoginCredential?

    var isWebVPNAuthenticated: Bool {
        guard let session = webVPNSession else { return false }
        return !WebVPNClient.normalizeCookieHeader(session.cookieHeader).isEmpty
    }

    var isVisitorAuthenticated: Bool {
        guard let session = visitorSession else { return false }
        return !WebVPNClient.normalizeCookieHeader(session.cookieHeader).isEmpty
    }

    init(
        client: WebVPNClient = WebVPNClient(),
        vault: VaultStorage = KeychainStore.shared,
        autoKeepAlive: Bool = true
    ) {
        self.client = client
        self.vault = vault
        self.webVPNSession = vault.load(WebVPNSession.self, key: Self.webVPNSessionKey)
        self.visitorSession = vault.load(CampusVisitorSession.self, key: Self.visitorSessionKey)
        let savedCredential = vault.load(CASAutoLoginCredential.self, key: Self.casCredentialKey)
        self.casCredential = savedCredential
        self.casAutoLoginUsername = savedCredential?.username
        if autoKeepAlive {
            keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          UIApplication.shared.applicationState == .active || (self.allowBackgroundRefresh?() ?? false) else { return }
                    _ = await self.refreshWebVPNSessionIfNeeded()
                }
            }
        }
    }

    deinit {
        keepAliveTimer?.invalidate()
        refreshTask?.cancel()
    }

    func saveWebVPNSession(_ session: WebVPNSession) {
        var normalizedSession = session
        normalizedSession.cookieHeader = WebVPNClient.normalizeCookieHeader(session.cookieHeader)
        guard !normalizedSession.cookieHeader.isEmpty else {
            setNotice("WebVPN 会话无效，请重新登录", error: true)
            return
        }
        do {
            try vault.save(normalizedSession, key: Self.webVPNSessionKey)
            sessionIdentityRevision = UUID()
            pendingCASCookieHeader = nil
            invalidateSessionWork()
            webVPNSession = normalizedSession
            setNotice("WebVPN 登录已保存")
        } catch {
            setNotice("WebVPN 会话保存失败，请重试", error: true)
        }
    }

    func logoutWebVPN() {
        vault.delete(key: Self.webVPNSessionKey)
        sessionIdentityRevision = UUID()
        pendingCASCookieHeader = nil
        invalidateSessionWork()
        webVPNSession = nil
        setNotice("WebVPN 已退出")
    }

    /// Save optional CAS credentials in the encrypted vault. They are only used
    /// after the captured CAS TGC reaches its own absolute TTL.
    @discardableResult
    func saveCASAutoLoginCredential(username: String, password: String) -> Bool {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty, user.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            setNotice("请填写有效的 CAS 学号/工号和密码", error: true)
            return false
        }
        let credential = CASAutoLoginCredential(username: user, password: password)
        do {
            try vault.save(credential, key: Self.casCredentialKey)
            casCredential = credential
            casAutoLoginUsername = user
            casCredentialRevision = UUID()
            invalidateSessionWork(invalidateCookie: false)
            setNotice("CAS 自动重登凭据已加密保存")
            return true
        } catch {
            setNotice("CAS 自动重登凭据保存失败，请重试", error: true)
            return false
        }
    }

    func clearCASAutoLoginCredential() {
        vault.delete(key: Self.casCredentialKey)
        casCredential = nil
        casAutoLoginUsername = nil
        casCredentialRevision = UUID()
        invalidateSessionWork(invalidateCookie: false)
        setNotice("已关闭 CAS 自动重登")
    }

    /// Obtain a fresh shuttle `sid` without the WeChat QR page by exchanging a
    /// CAS service ticket for zhhq through the official `web.user.sso_login`.
    func acquireShuttleSSOSession() async -> ShuttleSSOSession? {
        let identityRevision = sessionIdentityRevision
        let credRevision = casCredentialRevision
        let cookieRevision = casCookieRevision
        let cas = CASReauthClient()
        let initialCASHeader = (pendingCASCookieHeader?.identityRevision == sessionIdentityRevision ? pendingCASCookieHeader?.header : nil)
            ?? webVPNSession?.casCookieHeader
        guard let result = await cas.acquireShuttleSession(
            existingCASHeader: initialCASHeader,
            credential: casCredential
        ) else { return nil }
        guard sessionIdentityRevision == identityRevision,
              casCredentialRevision == credRevision,
              !Task.isCancelled else { return nil }
        if var session = webVPNSession,
           casCookieRevision == cookieRevision,
           !result.casCookieHeader.isEmpty,
           let expectedUser = session.username?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedUser.isEmpty,
           result.userId?.trimmingCharacters(in: .whitespacesAndNewlines) == expectedUser {
            let effectiveCAS = (pendingCASCookieHeader?.identityRevision == identityRevision ? pendingCASCookieHeader?.header : nil)
                ?? session.casCookieHeader
            if result.casCookieHeader != effectiveCAS {
                if result.casCookieHeader == session.casCookieHeader {
                    pendingCASCookieHeader = nil
                    casCookieRevision = UUID()
                } else {
                    session.casCookieHeader = result.casCookieHeader
                    do {
                        try vault.save(session, key: Self.webVPNSessionKey)
                        pendingCASCookieHeader = nil
                        casCookieRevision = UUID()
                        webVPNSession = session
                    } catch {
                        // Retain the refreshed CAS header as the effective CAS cookie until persisted.
                        pendingCASCookieHeader = (header: result.casCookieHeader, identityRevision: identityRevision)
                        casCookieRevision = UUID()
                    }
                }
            }
        }
        return result
    }

    func saveVisitorSession(_ session: CampusVisitorSession) {
        var normalizedSession = session
        normalizedSession.cookieHeader = WebVPNClient.normalizeCookieHeader(session.cookieHeader)
        guard !normalizedSession.cookieHeader.isEmpty else {
            setNotice("访客会话无效，请重新登录", error: true)
            return
        }
        normalizedSession.lastRefreshedAt = Date()
        do {
            try vault.save(normalizedSession, key: Self.visitorSessionKey)
            visitorSessionRevision = UUID()
            visitorSession = normalizedSession
            setNotice("访客登录已保存")
        } catch {
            setNotice("访客会话保存失败，请重试", error: true)
        }
    }

    func updateVisitorCookieIfRefreshed(_ newCookieHeader: String) {
        updateVisitorCookieIfRefreshed(newCookieHeader, expectedRevision: visitorSessionRevision)
    }

    func updateVisitorCookieIfRefreshed(_ newCookieHeader: String, expectedRevision: UUID) {
        guard visitorSessionRevision == expectedRevision else { return }
        guard var session = visitorSession else { return }
        let cookieHeader = WebVPNClient.normalizeCookieHeader(newCookieHeader)
        guard !cookieHeader.isEmpty, cookieHeader != session.cookieHeader else { return }
        session.cookieHeader = cookieHeader
        session.lastRefreshedAt = Date()
        do {
            try vault.save(session, key: Self.visitorSessionKey)
            visitorSessionRevision = UUID()
            visitorSession = session
        } catch {
            setNotice("访客会话保存失败，请重试", error: true)
        }
    }

    func logoutVisitor() {
        vault.delete(key: Self.visitorSessionKey)
        visitorSessionRevision = UUID()
        visitorSession = nil
        setNotice("访客已退出")
    }

    func verifyWebVPNSession() async -> Bool {
        let identityRevision = sessionIdentityRevision
        for _ in 0..<2 {
            let revision = sessionRevision
            if let refreshTask {
                let result = await refreshTask.value
                if sessionRevision == revision { return result }
                if sessionIdentityRevision == identityRevision { continue }
                return false
            }
            guard let session = webVPNSession, isWebVPNAuthenticated else {
                setNotice("请先登录 WebVPN", error: true)
                return false
            }
            lastRefreshAttemptAt = Date()
            isRefreshing = true
            let task = Task { [weak self] in
                guard let self else { return false }
                return await self.refreshSession(session, revision: revision)
            }
            refreshTask = task
            let result = await task.value
            guard sessionRevision == revision else {
                if sessionIdentityRevision == identityRevision { continue }
                return false
            }
            refreshTask = nil
            isRefreshing = false
            lastRefreshSucceeded = result
            if !result {
                lastRefreshAttemptAt = Date()
            }
            return result
        }
        return false
    }

    func refreshWebVPNSessionIfNeeded() async -> Bool {
        if refreshTask != nil {
            return await verifyWebVPNSession()
        }
        guard let session = webVPNSession, isWebVPNAuthenticated else { return false }
        let now = Date()
        if let attemptedAt = lastRefreshAttemptAt {
            let cooldown = lastRefreshFailedDueToNetwork ? Self.networkRetryCooldown : Self.refreshInterval
            if now.timeIntervalSince(attemptedAt) < cooldown {
                return lastRefreshSucceeded
            }
        }
        if lastRefreshAttemptAt == nil || lastRefreshSucceeded,
           let refreshedAt = session.lastRefreshedAt,
           now.timeIntervalSince(refreshedAt) < Self.refreshInterval {
            return true
        }
        return await verifyWebVPNSession()
    }

    func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String) {
        updateWebVPNCookieIfRefreshed(newCookieHeader, expectedRevision: webVPNCookieRevision)
    }

    func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String, expectedRevision: UUID) {
        guard webVPNCookieRevision == expectedRevision else { return }
        guard var session = webVPNSession else { return }
        let cookieHeader = WebVPNClient.normalizeCookieHeader(newCookieHeader)
        guard !cookieHeader.isEmpty, cookieHeader != session.cookieHeader else { return }
        session.cookieHeader = cookieHeader
        session.lastRefreshedAt = Date()
        if let pending = pendingCASCookieHeader, pending.identityRevision == sessionIdentityRevision {
            session.casCookieHeader = pending.header
        }
        do {
            try vault.save(session, key: Self.webVPNSessionKey)
            pendingCASCookieHeader = nil
            sessionRevision = UUID()
            webVPNCookieRevision = UUID()
            refreshTask?.cancel()
            refreshTask = nil
            isRefreshing = false
            lastRefreshAttemptAt = nil
            lastRefreshSucceeded = false
            lastRefreshFailedDueToNetwork = false
            invalidateHealthCheck()
            webVPNSession = session
        } catch {
            setNotice("WebVPN 会话保存失败，请重试", error: true)
        }
    }

    func runWorkbenchHealthCheck() async {
        guard !isProbingServices else { return }
        guard let session = webVPNSession, isWebVPNAuthenticated else {
            let warning = ServiceHealthSnapshot.ProbeState.warning("请先登录 WebVPN 后检测校内服务")
            webVPNHealth = warning
            libraryHealth = warning
            workflowHealth = warning
            lastHealthCheckAt = Date()
            return
        }
        let revision = healthRevision
        let cookieHeader = WebVPNClient.normalizeCookieHeader(session.cookieHeader)
        let client = client
        isProbingServices = true
        webVPNHealth = .checking
        libraryHealth = .checking
        workflowHealth = .checking
        async let webVPN = client.probeService(.cas, cookieHeader: cookieHeader)
        async let library = client.probeService(.library, cookieHeader: cookieHeader)
        async let workflow = client.probeService(.workflow, cookieHeader: cookieHeader)
        let results = await (webVPN, library, workflow)
        guard healthRevision == revision else { return }
        webVPNHealth = results.0
        libraryHealth = results.1
        workflowHealth = results.2
        lastHealthCheckAt = Date()
        isProbingServices = false
    }

    func handleBecomeActive() {
        Task { [weak self] in
            guard let self else { return }
            _ = await self.refreshWebVPNSessionIfNeeded()
            await self.runWorkbenchHealthCheck()
        }
    }

    func setNotice(_ text: String, error: Bool = false) {
        statusMessage = text
        isError = error
    }

    private func refreshSession(_ session: WebVPNSession, revision: UUID) async -> Bool {
        let credRevision = casCredentialRevision
        let result = await client.probeSession(session)
        guard sessionRevision == revision, !Task.isCancelled else { return false }
        switch result {
        case .valid(var refreshedSession):
            lastRefreshFailedDueToNetwork = false
            refreshedSession.cookieHeader = WebVPNClient.normalizeCookieHeader(refreshedSession.cookieHeader)
            guard !refreshedSession.cookieHeader.isEmpty else {
                setNotice("WebVPN 会话校验失败，请重新登录", error: true)
                return false
            }
            // Preserve the latest in-memory CAS cookie so a routine WebVPN probe
            // never overwrites a newer CAS cookie written concurrently.
            if let pending = pendingCASCookieHeader, pending.identityRevision == sessionIdentityRevision {
                refreshedSession.casCookieHeader = pending.header
            } else if let currentCAS = webVPNSession?.casCookieHeader, !currentCAS.isEmpty {
                refreshedSession.casCookieHeader = currentCAS
            }
            if (refreshedSession.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let currentUser = webVPNSession?.username, !currentUser.isEmpty {
                refreshedSession.username = currentUser
            }
            refreshedSession.lastRefreshedAt = Date()
            do {
                try vault.save(refreshedSession, key: Self.webVPNSessionKey)
                if pendingCASCookieHeader?.identityRevision == sessionIdentityRevision {
                    pendingCASCookieHeader = nil
                }
                if refreshedSession.cookieHeader != webVPNSession?.cookieHeader {
                    webVPNCookieRevision = UUID()
                    invalidateHealthCheck()
                }
                webVPNSession = refreshedSession
                setNotice("WebVPN 会话已验证")
                return true
            } catch {
                setNotice("WebVPN 会话保存失败，请重试", error: true)
                return false
            }
        case .expired:
            lastRefreshFailedDueToNetwork = false
            // The wengine ticket has an absolute TTL. Renew it silently from the
            // captured CAS TGC (or, once the TGC itself expires, from the optional
            // encrypted CAS credential) instead of dropping straight to QR login.
            setNotice("WebVPN 会话已过期，正在自动重登…")
            let cas = CASReauthClient()
            var renewalSession = effectiveWebVPNSession(webVPNSession ?? session)
            var cookieRevision = casCookieRevision
            for attempt in 0..<2 {
                switch await cas.renewWebVPNSessionResult(existing: renewalSession, credential: casCredential) {
                case .renewed(var renewed):
                    guard sessionRevision == revision,
                          casCredentialRevision == credRevision,
                          !Task.isCancelled else { return false }
                    let preservedNewerCAS = casCookieRevision != cookieRevision
                    let stagedHeader = (pendingCASCookieHeader?.identityRevision == sessionIdentityRevision ? pendingCASCookieHeader?.header : nil)
                    let previousEffectiveCAS = stagedHeader ?? webVPNSession?.casCookieHeader
                    if preservedNewerCAS,
                       let currentCAS = previousEffectiveCAS,
                       !currentCAS.isEmpty {
                        renewed.casCookieHeader = currentCAS
                    }
                    do {
                        try vault.save(renewed, key: Self.webVPNSessionKey)
                        pendingCASCookieHeader = nil
                        if !preservedNewerCAS && renewed.casCookieHeader != previousEffectiveCAS {
                            casCookieRevision = UUID()
                        }
                        webVPNCookieRevision = UUID()
                        invalidateHealthCheck()
                        webVPNSession = renewed
                        lastRefreshSucceeded = true
                        setNotice("WebVPN 会话已自动续期")
                        return true
                    } catch {
                        setNotice("WebVPN 会话保存失败，请重试", error: true)
                        return false
                    }
                case .networkError:
                    guard sessionRevision == revision, !Task.isCancelled else { return false }
                    lastRefreshFailedDueToNetwork = true
                    setNotice("WebVPN 自动续期暂未完成，请检查网络后重试", error: true)
                    return false
                case .failed:
                    guard sessionRevision == revision,
                          casCredentialRevision == credRevision,
                          !Task.isCancelled else { return false }
                    if casCookieRevision != cookieRevision {
                        if attempt == 0 {
                            renewalSession = effectiveWebVPNSession(webVPNSession ?? renewalSession)
                            cookieRevision = casCookieRevision
                            continue
                        }
                        return false
                    }
                    vault.delete(key: Self.webVPNSessionKey)
                    sessionIdentityRevision = UUID()
                    pendingCASCookieHeader = nil
                    invalidateSessionWork()
                    webVPNSession = nil
                    webVPNHealth = .warning("WebVPN 登录已过期")
                    setNotice("WebVPN 登录已过期，请重新扫码登录", error: true)
                    return false
                }
            }
            return false
        case .networkError:
            lastRefreshFailedDueToNetwork = true
            setNotice("WebVPN 会话校验暂未完成，请稍后重试", error: true)
            return false
        }
    }

    private func effectiveWebVPNSession(_ base: WebVPNSession) -> WebVPNSession {
        var effective = base
        if let pending = pendingCASCookieHeader, pending.identityRevision == sessionIdentityRevision {
            effective.casCookieHeader = pending.header
        }
        return effective
    }

    private func invalidateSessionWork(invalidateCookie: Bool = true) {
        sessionRevision = UUID()
        if invalidateCookie {
            webVPNCookieRevision = UUID()
        }
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        lastRefreshAttemptAt = nil
        lastRefreshSucceeded = false
        lastRefreshFailedDueToNetwork = false
        invalidateHealthCheck()
    }

    private func invalidateHealthCheck() {
        healthRevision = UUID()
        isProbingServices = false
        webVPNHealth = .idle
        libraryHealth = .idle
        workflowHealth = .idle
        lastHealthCheckAt = nil
    }
}

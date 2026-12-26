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

    let client: WebVPNClient
    private let vault: VaultStorage
    private static let webVPNSessionKey = "session:webvpn"
    private static let visitorSessionKey = "session:campus-visitor"
    private static let refreshInterval: TimeInterval = 5 * 60
    private static let networkRetryCooldown: TimeInterval = 15
    private var keepAliveTimer: Timer?
    private var refreshTask: Task<Bool, Never>?
    private var sessionRevision = UUID()
    private var healthRevision = UUID()
    private var lastRefreshAttemptAt: Date?
    private var lastRefreshSucceeded = false
    private var lastRefreshFailedDueToNetwork = false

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
        if autoKeepAlive {
            keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, UIApplication.shared.applicationState == .active else { return }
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
            invalidateSessionWork()
            webVPNSession = normalizedSession
            setNotice("WebVPN 登录已保存")
        } catch {
            setNotice("WebVPN 会话保存失败，请重试", error: true)
        }
    }

    func logoutWebVPN() {
        vault.delete(key: Self.webVPNSessionKey)
        invalidateSessionWork()
        webVPNSession = nil
        setNotice("WebVPN 已退出")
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
            visitorSession = normalizedSession
            setNotice("访客登录已保存")
        } catch {
            setNotice("访客会话保存失败，请重试", error: true)
        }
    }

    func updateVisitorCookieIfRefreshed(_ newCookieHeader: String) {
        guard var session = visitorSession else { return }
        let cookieHeader = WebVPNClient.normalizeCookieHeader(newCookieHeader)
        guard !cookieHeader.isEmpty, cookieHeader != session.cookieHeader else { return }
        session.cookieHeader = cookieHeader
        session.lastRefreshedAt = Date()
        do {
            try vault.save(session, key: Self.visitorSessionKey)
            visitorSession = session
        } catch {
            setNotice("访客会话保存失败，请重试", error: true)
        }
    }

    func logoutVisitor() {
        vault.delete(key: Self.visitorSessionKey)
        visitorSession = nil
        setNotice("访客已退出")
    }

    func verifyWebVPNSession() async -> Bool {
        let revision = sessionRevision
        if let refreshTask {
            let result = await refreshTask.value
            return sessionRevision == revision && result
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
        guard sessionRevision == revision else { return false }
        refreshTask = nil
        isRefreshing = false
        lastRefreshSucceeded = result
        return result
    }

    func refreshWebVPNSessionIfNeeded() async -> Bool {
        if let refreshTask {
            let revision = sessionRevision
            let result = await refreshTask.value
            return sessionRevision == revision && result
        }
        guard let session = webVPNSession, isWebVPNAuthenticated else { return false }
        let now = Date()
        if let attemptedAt = lastRefreshAttemptAt {
            let cooldown = lastRefreshFailedDueToNetwork ? Self.networkRetryCooldown : Self.refreshInterval
            if now.timeIntervalSince(attemptedAt) < cooldown {
                return lastRefreshSucceeded
            }
        }
        if let refreshedAt = session.lastRefreshedAt,
           now.timeIntervalSince(refreshedAt) < Self.refreshInterval {
            return true
        }
        return await verifyWebVPNSession()
    }

    func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String) {
        guard var session = webVPNSession else { return }
        let cookieHeader = WebVPNClient.normalizeCookieHeader(newCookieHeader)
        guard !cookieHeader.isEmpty, cookieHeader != session.cookieHeader else { return }
        session.cookieHeader = cookieHeader
        session.lastRefreshedAt = Date()
        do {
            try vault.save(session, key: Self.webVPNSessionKey)
            sessionRevision = UUID()
            refreshTask?.cancel()
            refreshTask = nil
            isRefreshing = false
            lastRefreshAttemptAt = nil
            lastRefreshSucceeded = false
            lastRefreshFailedDueToNetwork = false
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
            refreshedSession.lastRefreshedAt = Date()
            do {
                try vault.save(refreshedSession, key: Self.webVPNSessionKey)
                if refreshedSession.cookieHeader != webVPNSession?.cookieHeader {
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
            vault.delete(key: Self.webVPNSessionKey)
            invalidateSessionWork()
            webVPNSession = nil
            webVPNHealth = .warning("WebVPN 登录已过期")
            setNotice("WebVPN 登录已过期，请重新登录", error: true)
            return false
        case .networkError:
            lastRefreshFailedDueToNetwork = true
            setNotice("WebVPN 会话校验暂未完成，请稍后重试", error: true)
            return false
        }
    }

    private func invalidateSessionWork() {
        sessionRevision = UUID()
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

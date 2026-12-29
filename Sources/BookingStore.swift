import Foundation
import UIKit
import UserNotifications

enum PaymentHandoffChannel {
    case auto
    case local
    case remote
}

struct ServiceHealthSnapshot: Equatable {
    enum ProbeState: Equatable {
        case idle
        case checking
        case healthy(String)
        case warning(String)
        case failed(String)
    }

    var official: ProbeState = .idle
    var relay: ProbeState = .idle
    var checkedAt: Date?
}

@MainActor
final class BookingStore: ObservableObject {
    @Published var accounts: [AccountRecord] = []
    @Published var plans: [BookingPlan] = []
    @Published var tasks: [BookingTask] = []
    @Published var statusMessage: String = ""
    @Published var isError: Bool = false
    @Published var isKeepingAwake: Bool = false
    @Published var backgroundKeepAliveEnabled: Bool {
        didSet {
            UserDefaults.standard.set(backgroundKeepAliveEnabled, forKey: Self.bgKeepAlivePrefKey)
            updateIdleTimer()
        }
    }
    @Published var isBackgroundKeepAliveRunning: Bool = false
    @Published private(set) var externalKeepAliveNeeded: Bool = false
    @Published var serviceHealth = ServiceHealthSnapshot()
    @Published var isCheckingServices: Bool = false
    @Published var paymentRelayURL: String {
        didSet {
            UserDefaults.standard.set(paymentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.relayURLPrefKey)
        }
    }
    @Published var paymentRelaySecret: String {
        didSet {
            let trimmed = paymentRelaySecret.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                keychain.delete(key: Self.relaySecretKey)
            } else {
                try? keychain.save(trimmed, key: Self.relaySecretKey)
            }
        }
    }
    @Published var defaultSeatPreferences: [SeatPreference] {
        didSet {
            UserDefaults.standard.set(defaultSeatPreferences.map(\.rawValue), forKey: Self.defaultSeatPrefsKey)
        }
    }

    private static let bgKeepAlivePrefKey = "shuttle_seat_bg_keep_alive_enabled"
    private static let relayURLPrefKey = "shuttle_seat_payment_relay_url"
    private static let relaySecretKey = "relay:secret"
    private static let defaultSeatPrefsKey = "shuttle_seat_default_preferences"

    let client: OfficialClient
    private let keychain: VaultStorage
    private weak var authProvider: WebVPNAuthProviding?
    private let customStateDir: URL?
    private let autoStartScheduler: Bool
    private let enableNotifications: Bool
    private let enableBackgroundAudio: Bool
    private let keepAlive = BackgroundKeepAlive()
    private let handoffServer = LocalPaymentHandoffServer()
    private var handoffKeepAliveUntil: Date?
    private var schedulerTimer: Timer?
    private var pendingDispatchPlanIds: Set<String> = []
    private var runningPlanIds = Set<String>()
    private var retryAfter: [String: Date] = [:]
    private var loginSeq: [AccountSlot: Int] = [:]
    private var verifySeq: [AccountSlot: Int] = [:]
    private var hasPendingLogoutPersist = false
    private var lastShuttleAutoHealAt: Date?
    private static let shuttleAutoHealCooldown: TimeInterval = 300

    private var stateDirectoryURL: URL {
        customStateDir ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    }

    private var stateFileURL: URL {
        stateDirectoryURL.appendingPathComponent("shuttle-seat-state.json")
    }

    init(
        client: OfficialClient = OfficialClient(),
        vault: VaultStorage = KeychainStore.shared,
        authProvider: WebVPNAuthProviding? = nil,
        stateDirectory: URL? = nil,
        autoStartScheduler: Bool = true,
        enableNotifications: Bool = true,
        enableBackgroundAudio: Bool = true
    ) {
        self.client = client
        self.keychain = vault
        self.authProvider = authProvider
        self.customStateDir = stateDirectory
        self.autoStartScheduler = autoStartScheduler
        self.enableNotifications = enableNotifications
        self.enableBackgroundAudio = enableBackgroundAudio
        if UserDefaults.standard.object(forKey: Self.bgKeepAlivePrefKey) == nil {
            self.backgroundKeepAliveEnabled = true
        } else {
            self.backgroundKeepAliveEnabled = UserDefaults.standard.bool(forKey: Self.bgKeepAlivePrefKey)
        }
        self.paymentRelayURL = UserDefaults.standard.string(forKey: Self.relayURLPrefKey) ?? ""
        self.paymentRelaySecret = vault.load(String.self, key: Self.relaySecretKey) ?? ""
        self.defaultSeatPreferences = Self.loadDefaultSeatPreferences()
        self.keepAlive.onRunningStateChanged = { [weak self] running in
            self?.isBackgroundKeepAliveRunning = running
        }
        loadState()
        recoverInterruptedTasks()
        if enableNotifications {
            requestNotificationPermission()
        }
        if autoStartScheduler {
            updateIdleTimer()
        }
    }

    deinit {
        schedulerTimer?.invalidate()
        handoffServer.stop()
    }

    func account(for slot: AccountSlot) -> AccountRecord? {
        accounts.first { $0.slot == slot }
    }

    func session(for accountId: String) -> OfficialSession? {
        keychain.load(OfficialSession.self, key: "session:\(accountId)")
    }

    func paymentHandoff(for orderRecordId: String) -> PaymentHandoffData? {
        keychain.load(PaymentHandoffData.self, key: "payment:\(orderRecordId)")
    }

    var activeWebVPNCookie: String? {
        guard let raw = authProvider?.webVPNSession?.cookieHeader else { return nil }
        let normalized = WebVPNClient.normalizeCookieHeader(raw)
        return normalized.isEmpty ? nil : normalized
    }

    var isWebVPNRouteActive: Bool {
        activeWebVPNCookie != nil
    }

    func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String) {
        authProvider?.updateWebVPNCookieIfRefreshed(newCookieHeader)
    }

    private func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String, expectedRevision: UUID?) {
        if let webVPN = authProvider as? WebVPNStore, let expectedRevision {
            webVPN.updateWebVPNCookieIfRefreshed(newCookieHeader, expectedRevision: expectedRevision)
        } else {
            authProvider?.updateWebVPNCookieIfRefreshed(newCookieHeader)
        }
    }

    func saveOfficialCookieIfRefreshed(accountId: String, newCookieHeader: String, expectedCookie: String) {
        guard let existing = session(for: accountId), existing.cookie == expectedCookie else { return }
        let cleaned = newCookieHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != existing.cookie,
              let parsed = try? OfficialClient.parseSessionInput(cleaned) else { return }
        do {
            try keychain.save(parsed, key: "session:\(accountId)")
            if let slot = accounts.first(where: { $0.id == accountId })?.slot {
                verifySeq[slot] = (verifySeq[slot] ?? 0) + 1
            }
        } catch {
            // Best-effort opportunistic refresh write; do not advance verifySeq on failure.
        }
    }

    func saveLogin(slot: AccountSlot, session: OfficialSession) async throws -> AccountRecord {
        let seq = (loginSeq[slot] ?? 0) + 1
        loginSeq[slot] = seq
        verifySeq[slot] = (verifySeq[slot] ?? 0) + 1
        let vpnCookie = activeWebVPNCookie
        let expectedWebVPNRevision = (authProvider as? WebVPNStore)?.webVPNCookieRevision
        var latestSession = session
        let record = try await client.fetchUserInfo(
            session: session,
            slot: slot,
            viaWebVPN: vpnCookie != nil,
            webVPNCookieHeader: vpnCookie,
            onWebVPNCookiesRefreshed: { [weak self] merged in
                Task { @MainActor in self?.updateWebVPNCookieIfRefreshed(merged, expectedRevision: expectedWebVPNRevision) }
            },
            onOfficialCookiesRefreshed: { merged in
                if let parsed = try? OfficialClient.parseSessionInput(merged) {
                    latestSession = parsed
                }
            }
        )
        guard loginSeq[slot] == seq else {
            throw GatewayError("账号 \(slot.rawValue) 登录状态已变更，请重试")
        }
        let sessionKey = "session:\(record.id)"
        let previousSession = self.session(for: record.id)
        let previousAccounts = accounts
        try keychain.save(latestSession, key: sessionKey)
        accounts.removeAll { $0.slot == slot || $0.id == record.id }
        accounts.append(record)
        accounts.sort { $0.slot.rawValue < $1.slot.rawValue }
        guard saveState() else {
            accounts = previousAccounts
            if let previousSession {
                do {
                    try keychain.save(previousSession, key: sessionKey)
                } catch {
                    throw GatewayError("账号 \(slot.rawValue) 状态保存失败且旧会话回滚失败，请重新登录")
                }
            } else {
                keychain.delete(key: sessionKey)
            }
            throw GatewayError("账号 \(slot.rawValue) 状态保存失败，请重试")
        }
        verifySeq[slot] = (verifySeq[slot] ?? 0) + 1
        setNotice("账号 \(slot.rawValue)（\(record.displayName)）登录成功")
        return record
    }

    private func verifiedAccount(for plan: BookingPlan, at index: Int) -> (AccountRecord, OfficialSession)? {
        guard index < plan.accountIds.count else { return nil }
        guard let expectedNos = plan.accountUserNos, index < expectedNos.count, !expectedNos[index].isEmpty else {
            return nil
        }
        let accountId = plan.accountIds[index]
        guard let acc = accounts.first(where: { $0.id == accountId }),
              let sess = session(for: accountId),
              acc.userNo == expectedNos[index] else { return nil }
        return (acc, sess)
    }

    func logout(slot: AccountSlot) {
        loginSeq[slot] = (loginSeq[slot] ?? 0) + 1
        verifySeq[slot] = (verifySeq[slot] ?? 0) + 1
        keychain.delete(key: "session:official-\(slot.rawValue)")
        if let acc = account(for: slot) {
            keychain.delete(key: "session:\(acc.id)")
            accounts.removeAll { $0.id == acc.id }
            if saveState() || saveState() {
                hasPendingLogoutPersist = false
                setNotice("账号 \(slot.rawValue) 已退出")
            } else {
                hasPendingLogoutPersist = true
                setNotice("账号 \(slot.rawValue) 会话已清除，但账号列表保存失败，请重试", error: true)
            }
        } else if hasPendingLogoutPersist {
            if saveState() {
                hasPendingLogoutPersist = false
                setNotice("账号 \(slot.rawValue) 已退出")
            } else {
                setNotice("账号 \(slot.rawValue) 账号列表保存失败，请重试", error: true)
            }
        }
    }

    func resetDefaultSeatPreferences() {
        defaultSeatPreferences = SeatPreference.defaultOrder
    }

    func hasActivePlan(forAccountId accountId: String) -> Bool {
        plans.contains { ($0.status == .scheduled || $0.status == .running) && $0.accountIds.contains(accountId) }
    }

    func verifyAccountSession(slot: AccountSlot) async throws -> AccountRecord {
        guard let existing = account(for: slot),
              var sess = session(for: existing.id) else {
            throw GatewayError("账号 \(slot.rawValue) 未登录")
        }
        let seq = loginSeq[slot] ?? 0
        let expectedVerifySeq = verifySeq[slot] ?? 0

        func fetchLive(_ current: OfficialSession) async throws -> (record: AccountRecord, refreshedCookie: String?) {
            let attemptVPNCookie = activeWebVPNCookie
            let attemptVPNRevision = (authProvider as? WebVPNStore)?.webVPNCookieRevision
            var attemptOfficialCookie: String?
            let record = try await client.fetchUserInfo(
                session: current,
                slot: slot,
                viaWebVPN: attemptVPNCookie != nil,
                webVPNCookieHeader: attemptVPNCookie,
                onWebVPNCookiesRefreshed: { [weak self] merged in
                    Task { @MainActor in self?.updateWebVPNCookieIfRefreshed(merged, expectedRevision: attemptVPNRevision) }
                },
                onOfficialCookiesRefreshed: { merged in
                    attemptOfficialCookie = merged
                }
            )
            return (record, attemptOfficialCookie)
        }

        var didRecoverWebVPN = false
        var didRecoverShuttle = false
        var renewedShuttleSession: OfficialSession?
        let live: AccountRecord
        let pendingOfficialCookie: String?
        while true {
            do {
                let fetched = try await fetchLive(sess)
                live = fetched.record
                pendingOfficialCookie = fetched.refreshedCookie
                break
            } catch let error as GatewayError where Self.isShuttleAuthExpired(error) {
                guard (loginSeq[slot] ?? 0) == seq,
                      (verifySeq[slot] ?? 0) == expectedVerifySeq else { throw error }
                if error.code == "WEBVPN_AUTH_REQUIRED" {
                    guard !didRecoverWebVPN else { throw error }
                    didRecoverWebVPN = true
                    guard let authProvider, await authProvider.verifyWebVPNSession() else {
                        throw error
                    }
                    guard (loginSeq[slot] ?? 0) == seq,
                          (verifySeq[slot] ?? 0) == expectedVerifySeq else { throw error }
                    continue
                }
                guard !didRecoverShuttle else { throw error }
                didRecoverShuttle = true
                // The shuttle sid has an absolute TTL. Retry through CAS SSO
                // (`web.user.sso_login`) so a valid TGC/password can mint a new sid
                // without asking the user to scan the shuttle WeChat QR again.
                guard let renewed = await acquireShuttleSSOSession(for: existing, existingSession: sess) else {
                    throw error
                }
                guard (loginSeq[slot] ?? 0) == seq,
                      (verifySeq[slot] ?? 0) == expectedVerifySeq else { throw error }
                sess = renewed
                renewedShuttleSession = renewed
                setNotice("账号 \(slot.rawValue) 会话已过期，正在通过 CAS 自动重登…")
            }
        }
        guard (loginSeq[slot] ?? 0) == seq,
              (verifySeq[slot] ?? 0) == expectedVerifySeq,
              let idx = accounts.firstIndex(where: { $0.id == existing.id && $0.slot == slot && $0.userNo == existing.userNo }) else {
            if account(for: slot) != nil {
                throw GatewayError("账号 \(slot.rawValue) 登录状态已变更，请重新验证")
            }
            throw GatewayError("账号 \(slot.rawValue) 未登录")
        }
        guard live.userNo == existing.userNo else {
            throw GatewayError("会话对应账号已变更，请重新登录")
        }
        let sessionKey = "session:\(existing.id)"
        let previousSession = self.session(for: existing.id)
        var didSaveSession = false
        var didRenewShuttle = false
        if var renewed = renewedShuttleSession {
            if let pendingOfficialCookie,
               let parsed = try? OfficialClient.parseSessionInput(pendingOfficialCookie) {
                renewed = parsed
            }
            do {
                try keychain.save(renewed, key: sessionKey)
                didSaveSession = true
                didRenewShuttle = true
            } catch {
                DebugLog.error("SHUTTLE", "failed to persist CAS-refreshed shuttle session")
                throw error
            }
        } else if let pendingOfficialCookie {
            let cleaned = pendingOfficialCookie.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty,
               cleaned != sess.cookie,
               let parsed = try? OfficialClient.parseSessionInput(cleaned) {
                try keychain.save(parsed, key: sessionKey)
                didSaveSession = true
            }
        }
        let previousAccount = accounts[idx]
        accounts[idx].displayName = live.displayName
        accounts[idx].phone = live.phone
        guard saveState() else {
            accounts[idx] = previousAccount
            if didSaveSession {
                if let previousSession {
                    do {
                        try keychain.save(previousSession, key: sessionKey)
                    } catch {
                        throw GatewayError("账号 \(slot.rawValue) 状态保存失败且旧会话回滚失败，请重新登录")
                    }
                } else {
                    keychain.delete(key: sessionKey)
                }
            }
            throw GatewayError("账号 \(slot.rawValue) 状态保存失败，请重试")
        }
        verifySeq[slot] = (verifySeq[slot] ?? 0) + 1
        if didRenewShuttle {
            setNotice("账号 \(slot.rawValue) 已通过 CAS 免扫码自动重登")
        }
        return accounts[idx]
    }

    private static func isShuttleAuthExpired(_ error: GatewayError) -> Bool {
        if ["AUTH_EXPIRED", "WEBVPN_AUTH_REQUIRED", "GATEWAY_AUTH_EXPIRED"].contains(error.code ?? "") { return true }
        let message = error.message
        return message.contains("会话已过期") || message.contains("请重新登录") || message.lowercased().contains("session expired")
    }

    static func normalizePhone(_ raw: String) -> String {
        guard !raw.contains("*") else { return "" }
        let digits = raw.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.map(String.init).joined()
        if digits.count == 13 && digits.hasPrefix("86") {
            return String(digits.dropFirst(2))
        }
        return digits.count >= 7 ? digits : ""
    }

    static func matchesCASIdentity(
        accountUserNo: String,
        accountDisplayName: String,
        accountPhone: String,
        ssoUserId: String?,
        ssoDisplayName: String?,
        ssoPhone: String?
    ) -> Bool {
        let uid = ssoUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expectedUid = accountUserNo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !uid.isEmpty && !expectedUid.isEmpty && uid == expectedUid {
            return true
        }
        let phone = normalizePhone(ssoPhone ?? "")
        let expectedPhone = normalizePhone(accountPhone)
        if !phone.isEmpty && !expectedPhone.isEmpty && phone == expectedPhone {
            return true
        }
        let name = ssoDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expectedName = accountDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if uid.isEmpty && !name.isEmpty && !expectedName.isEmpty && name == expectedName {
            return true
        }
        return false
    }

    /// Exchange the saved CAS TGC (or optional saved CAS credential) for a new
    /// shuttle sid. Does not persist to Keychain until caller verifies `live.userNo`.
    private func acquireShuttleSSOSession(for account: AccountRecord, existingSession: OfficialSession) async -> OfficialSession? {
        guard let webVPN = authProvider as? WebVPNStore,
              let result = await webVPN.acquireShuttleSSOSession() else { return nil }
        guard Self.matchesCASIdentity(
            accountUserNo: account.userNo,
            accountDisplayName: account.displayName,
            accountPhone: account.phone,
            ssoUserId: result.userId,
            ssoDisplayName: result.displayName,
            ssoPhone: result.phone
        ) else {
            DebugLog.warn("SHUTTLE", "CAS SSO identity mismatch; keeping existing stored session")
            return nil
        }
        guard result.session.sid != existingSession.sid || result.session.cookie != existingSession.cookie else { return nil }
        return result.session
    }

    private func healExpiredShuttleSessionsIfNeeded(now: Date) async {
        let activeSlots = AccountSlot.allCases.filter { account(for: $0) != nil }
        guard !activeSlots.isEmpty else { return }
        if let last = lastShuttleAutoHealAt, now.timeIntervalSince(last) < Self.shuttleAutoHealCooldown { return }
        lastShuttleAutoHealAt = now
        for slot in activeSlots {
            _ = try? await verifyAccountSession(slot: slot)
        }
    }

    var activePlanCount: Int {
        plans.filter { $0.status == .scheduled || $0.status == .running }.count
    }

    func runServiceHealthCheck() async {
        guard !isCheckingServices else { return }
        isCheckingServices = true
        serviceHealth.official = .checking
        serviceHealth.relay = .checking
        defer { isCheckingServices = false }

        let targetSlot = account(for: .A)?.slot ?? accounts.first?.slot
        let relayURL = paymentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)

        async let officialResult = probeOfficialService(slot: targetSlot)
        async let relayResult = probeRelayService(relayURL: relayURL)
        let (officialState, relayState) = await (officialResult, relayResult)
        serviceHealth = ServiceHealthSnapshot(
            official: officialState,
            relay: relayState,
            checkedAt: Date()
        )
    }

    private func probeOfficialService(slot: AccountSlot?) async -> ServiceHealthSnapshot.ProbeState {
        guard let slot else {
            return .warning("未登录")
        }
        let start = Date()
        do {
            _ = try await verifyAccountSession(slot: slot)
            let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
            return .healthy("正常 · \(ms)ms")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func probeRelayService(relayURL: String) async -> ServiceHealthSnapshot.ProbeState {
        if relayURL.isEmpty {
            do {
                _ = try await handoffServer.warmUp()
                return .healthy("本机中转就绪")
            } catch {
                return .warning("本机模式")
            }
        }
        let start = Date()
        do {
            _ = try await testPaymentRelay()
            let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
            return .healthy("正常 · \(ms)ms")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func testPaymentRelay() async throws -> String {
        let relay = paymentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if relay.isEmpty {
            return "未配置公网中转，当前使用本机交接"
        }
        try await client.testRemoteHandoffRelay(relayBaseURL: relay, secret: paymentRelaySecret)
        return "公网支付中转连接正常"
    }

    private static func loadDefaultSeatPreferences() -> [SeatPreference] {
        guard let rawValues = UserDefaults.standard.stringArray(forKey: defaultSeatPrefsKey) else {
            return SeatPreference.defaultOrder
        }
        var seen = Set<SeatPreference>()
        var result: [SeatPreference] = []
        for raw in rawValues {
            if let pref = SeatPreference(rawValue: raw), seen.insert(pref).inserted {
                result.append(pref)
            }
        }
        for pref in SeatPreference.defaultOrder where seen.insert(pref).inserted {
            result.append(pref)
        }
        return result
    }

    private func isClearablePlan(_ plan: BookingPlan) -> Bool {
        switch plan.status {
        case .completed, .failed, .cancelled:
            let linkedToUnknown = tasks.contains {
                $0.planId == plan.id && ($0.status == .resultUnknown || $0.orders.contains { $0.status == .unknown })
            }
            return !linkedToUnknown
        case .scheduled, .running:
            return false
        }
    }

    private static func isClearableTask(_ task: BookingTask) -> Bool {
        if task.orders.contains(where: { $0.status == .unknown }) {
            return false
        }
        switch task.status {
        case .failed, .cancelled:
            return !task.orders.contains { $0.status == .success }
        case .paymentPending, .partialPaymentPending:
            return task.isPaymentExpired()
        case .running, .resultUnknown:
            return false
        }
    }

    var hasClearableHistory: Bool {
        plans.contains(where: isClearablePlan) || tasks.contains(where: Self.isClearableTask)
    }

    @discardableResult
    func clearHistory() -> Int {
        let removedPlanIds = Set(plans.filter(isClearablePlan).map(\.id))
        let removedTasks = tasks.filter(Self.isClearableTask)
        let totalRemoved = removedPlanIds.count + removedTasks.count
        guard totalRemoved > 0 else { return 0 }

        plans.removeAll { removedPlanIds.contains($0.id) }
        for planId in removedPlanIds {
            retryAfter.removeValue(forKey: planId)
        }
        for task in removedTasks {
            for order in task.orders {
                keychain.delete(key: "payment:\(order.id)")
            }
        }
        tasks.removeAll(where: Self.isClearableTask)
        saveState()
        return totalRemoved
    }

    func createPlan(
        mode: BookingMode,
        seatMode: SeatSelectionMode,
        seatPreferences: [SeatPreference],
        accountAId: String,
        accountBId: String?,
        route: RouteShift,
        manualSeatA: SeatInfo?,
        manualSeatB: SeatInfo?,
        startMode: BookingStartMode = .scheduled
    ) async throws {
        guard let accA = accounts.first(where: { $0.id == accountAId }),
              !accA.userNo.isEmpty,
              let sessA = session(for: accA.id) else {
            throw GatewayError("请先登录账号 A")
        }
        var accountIds = [accA.id]
        var accountSlots = [accA.slot]
        var accountUserNos = [accA.userNo]
        if mode == .dual {
            guard let bId = accountBId, bId != accA.id,
                  let accB = accounts.first(where: { $0.id == bId }),
                  !accB.userNo.isEmpty,
                  session(for: accB.id) != nil else {
                throw GatewayError("双账号协同需要两个已登录的不同账号")
            }
            guard accB.userNo != accA.userNo else {
                throw GatewayError("账号 A 与账号 B 登录的是同一个官方账号，不能用于双账号协同")
            }
            accountIds.append(accB.id)
            accountSlots.append(accB.slot)
            accountUserNos.append(accB.userNo)
        }

        let newUserSet = Set(accountUserNos.filter { !$0.isEmpty })
        if hasBlockingPlanOrUnknownTask(date: route.date, shiftId: route.shiftId, userNos: newUserSet, accountIds: Set(accountIds)) {
            throw GatewayError("该账号在当前日期和班次已有待执行计划或未核对的结果未知订单，请先核对后再试")
        }

        var manualSeats: [SeatInfo] = []
        if seatMode == .manual {
            guard let sA = manualSeatA else { throw GatewayError("请选择账号 A 的座位") }
            manualSeats.append(sA)
            if mode == .dual {
                guard let sB = manualSeatB else { throw GatewayError("请选择账号 B 的座位") }
                guard sB.seq != sA.seq else { throw GatewayError("双账号不能选择同一座位") }
                manualSeats.append(sB)
            }
        }

        guard let openAt = route.officialOpenAt ?? BeijingTime.plannedOpeningDate(date: route.date, depart: route.depart) else {
            throw GatewayError("无法计算官方开放时间，请刷新班次")
        }
        let now = Date()
        var plan = BookingPlan(
            id: "plan_\(UUID().uuidString.prefix(12).lowercased())",
            mode: mode,
            seatMode: seatMode,
            seatPreferences: seatPreferences,
            accountIds: accountIds,
            accountSlots: accountSlots,
            accountUserNos: accountUserNos,
            manualSeats: manualSeats,
            routeId: route.id,
            routeLabel: route.label,
            date: route.date,
            depart: route.depart,
            startSite: route.startSite,
            endSite: route.endSite,
            roadSite: route.roadSite,
            vehicleId: route.vehicleId,
            shiftId: route.shiftId,
            shiftDirection: route.shiftDirection,
            canMendCode: route.canMendCode,
            startSiteId: route.startSiteId,
            endSiteId: route.endSiteId,
            startSiteNum: route.startSiteNum,
            endSiteNum: route.endSiteNum,
            officialOpenAt: openAt,
            preflightAt: startMode == .immediate ? now : openAt.addingTimeInterval(-ShuttleBookingTiming.earlyGrabLeadTime),
            status: .scheduled,
            error: nil,
            createdAt: now,
            updatedAt: now
        )

        // Pre-validate booking window with official gateway before saving.
        let prevalidateVPN = activeWebVPNCookie
        let prevalidatedState = try await client.bookingStatus(
            session: sessA,
            plan: &plan,
            viaWebVPN: prevalidateVPN != nil,
            webVPNCookieHeader: prevalidateVPN,
            onWebVPNCookiesRefreshed: { [weak self] merged in
                Task { @MainActor in self?.updateWebVPNCookieIfRefreshed(merged) }
            },
            onOfficialCookiesRefreshed: { [weak self] merged in
                Task { @MainActor in self?.saveOfficialCookieIfRefreshed(accountId: accountAId, newCookieHeader: merged, expectedCookie: sessA.cookie) }
            }
        )
        if startMode == .immediate, prevalidatedState != .open {
            throw GatewayError("官方当前尚未开放预约，请使用「提前抢票」保存定时计划，由系统在开放时自动提交")
        }
        for index in plan.accountIds.indices {
            guard verifiedAccount(for: plan, at: index) != nil else {
                throw GatewayError("账号登录状态已变更，请重新创建计划")
            }
        }
        if hasBlockingPlanOrUnknownTask(date: route.date, shiftId: route.shiftId, userNos: newUserSet, accountIds: Set(accountIds)) {
            throw GatewayError("该账号在当前日期和班次已有待执行计划或未核对的结果未知订单，请先核对后再试")
        }
        plans.insert(plan, at: 0)
        let saved = saveState()
        updateIdleTimer()
        scheduleOpeningReminder(for: plan)
        if saved {
            switch startMode {
            case .immediate:
                setNotice("正在向官方提交预约…")
            case .scheduled:
                if isBackgroundKeepAliveRunning {
                    setNotice("提前抢票计划已保存（预计开放 \(BeijingTime.formatDateTime(plan.officialOpenAt))）；官方一旦显示已开放就立即提交，发车前约 \(Int(ShuttleBookingTiming.earlyGrabLeadTime / 60)) 分钟开始提前尝试")
                } else {
                    setNotice("提前抢票计划已保存；请保持 App 运行，系统将从发车前约 \(Int(ShuttleBookingTiming.earlyGrabLeadTime / 60)) 分钟开始提前尝试，官方一开放就自动提交")
                }
            }
        }
        await tick()
    }

    func cancelPlan(_ planId: String) {
        guard let index = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
        plans[index].status = .cancelled
        plans[index].updatedAt = Date()
        retryAfter.removeValue(forKey: planId)
        if enableNotifications {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["open-\(planId)"])
        }
        let saved = saveState()
        updateIdleTimer()
        if saved {
            setNotice("预约计划已取消")
        }
    }

    func cancelOrder(taskId: String, orderRecordId: String) async throws {
        guard let taskIdx = tasks.firstIndex(where: { $0.id == taskId }),
              let orderIdx = tasks[taskIdx].orders.firstIndex(where: { $0.id == orderRecordId }) else {
            throw GatewayError("未找到对应订单记录")
        }
        let order = tasks[taskIdx].orders[orderIdx]
        guard order.status == .success else {
            throw GatewayError("当前订单状态不可取消")
        }
        guard let reservationId = order.orderId?.trimmingCharacters(in: .whitespacesAndNewlines), !reservationId.isEmpty else {
            throw GatewayError("该订单缺少官方订单号，无法取消")
        }
        let sessionAccountId: String
        if accounts.contains(where: { $0.id == order.accountId }) {
            sessionAccountId = order.accountId
        } else if let slotAccount = account(for: order.slot) {
            sessionAccountId = slotAccount.id
        } else {
            throw GatewayError("账号 \(order.slot.rawValue) 未登录，请先登录后再取消订单")
        }
        guard let session = session(for: sessionAccountId) else {
            throw GatewayError("账号 \(order.slot.rawValue) 登录凭证已失效，请重新登录后再取消订单")
        }

        let cancelVPNCookie = activeWebVPNCookie
        try await client.cancelReservation(
            session: session,
            reservationId: reservationId,
            viaWebVPN: cancelVPNCookie != nil,
            webVPNCookieHeader: cancelVPNCookie,
            onWebVPNCookiesRefreshed: { [weak self] merged in
                Task { @MainActor in self?.updateWebVPNCookieIfRefreshed(merged) }
            },
            onOfficialCookiesRefreshed: { [weak self] merged in
                Task { @MainActor in self?.saveOfficialCookieIfRefreshed(accountId: sessionAccountId, newCookieHeader: merged, expectedCookie: session.cookie) }
            }
        )

        guard let liveTaskIdx = tasks.firstIndex(where: { $0.id == taskId }),
              let liveOrderIdx = tasks[liveTaskIdx].orders.firstIndex(where: { $0.id == orderRecordId }) else {
            return
        }
        let now = Date()
        tasks[liveTaskIdx].orders[liveOrderIdx].status = .cancelled
        tasks[liveTaskIdx].orders[liveOrderIdx].hasPayment = false
        tasks[liveTaskIdx].orders[liveOrderIdx].paymentError = nil
        tasks[liveTaskIdx].orders[liveOrderIdx].error = nil
        tasks[liveTaskIdx].orders[liveOrderIdx].updatedAt = now
        keychain.delete(key: "payment:\(orderRecordId)")

        let orders = tasks[liveTaskIdx].orders
        let hasUnknown = orders.contains { $0.status == .unknown }
        let successCount = orders.filter { $0.status == .success }.count
        let cancelledCount = orders.filter { $0.status == .cancelled }.count
        if hasUnknown {
            tasks[liveTaskIdx].status = .resultUnknown
        } else if successCount > 0 {
            tasks[liveTaskIdx].status = successCount == orders.count ? .paymentPending : .partialPaymentPending
        } else if cancelledCount > 0 {
            tasks[liveTaskIdx].status = .cancelled
        } else {
            tasks[liveTaskIdx].status = .failed
        }
        tasks[liveTaskIdx].updatedAt = now
        if saveState() {
            setNotice("订单 \(reservationId) 已取消，座位已释放")
        }
    }

    func acknowledgeUnknownTask(_ taskId: String) {
        guard let idx = tasks.firstIndex(where: {
            $0.id == taskId && ($0.status == .resultUnknown || $0.orders.contains { $0.status == .unknown })
        }) else { return }
        let previousTask = tasks[idx]
        let now = Date()
        for j in tasks[idx].orders.indices where tasks[idx].orders[j].status == .unknown {
            tasks[idx].orders[j].status = .failed
            tasks[idx].orders[j].error = "用户已核对官方账号，解除重复下单锁定"
            tasks[idx].orders[j].updatedAt = now
        }
        let successCount = tasks[idx].orders.filter { $0.status == .success }.count
        tasks[idx].status = successCount > 0 ? .partialPaymentPending : .failed
        tasks[idx].updatedAt = now
        if saveState() {
            setNotice("已标记核对完成，现在可为该班次重新创建计划")
        } else {
            tasks[idx] = previousTask
            setNotice("核对状态保存失败，请重试", error: true)
        }
    }

    private func hasBlockingPlanOrUnknownTask(date: String, shiftId: String, userNos: Set<String>, accountIds: Set<String>) -> Bool {
        let overlaps: (BookingPlan) -> Bool = { existing in
            existing.date == date && existing.shiftId == shiftId && (
                !userNos.isDisjoint(with: Set((existing.accountUserNos ?? []).filter { !$0.isEmpty }))
                    || !accountIds.isDisjoint(with: Set(existing.accountIds))
            )
        }
        if plans.contains(where: { ($0.status == .scheduled || $0.status == .running) && overlaps($0) }) {
            return true
        }
        return tasks.contains { task in
            guard task.status == .resultUnknown || task.orders.contains(where: { $0.status == .unknown }) else {
                return false
            }
            if let relatedPlan = plans.first(where: { $0.id == task.planId }) {
                return overlaps(relatedPlan)
            }
            return task.date == date && task.orders.contains { accountIds.contains($0.accountId) }
        }
    }

    func setNotice(_ text: String, error: Bool = false) {
        statusMessage = text
        isError = error
    }

    // MARK: - Foreground Scheduler

    private func syncSchedulerTimer() {
        guard autoStartScheduler else { return }
        let needsTimer = plans.contains { $0.status == .scheduled } || handoffKeepAliveUntil != nil
        if needsTimer {
            if schedulerTimer == nil {
                let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.tick()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                schedulerTimer = timer
            }
        } else {
            schedulerTimer?.invalidate()
            schedulerTimer = nil
        }
    }

    func ensureLocalHandoffReady() async {
        do {
            _ = try await handoffServer.warmUp()
            handoffKeepAliveUntil = Date().addingTimeInterval(10 * 60)
            updateIdleTimer()
        } catch {
            // Best-effort pre-warm; issueWeChatHandoffURL will retry and surface errors if needed.
        }
    }

    func issueWeChatHandoffURL(
        for handoff: PaymentHandoffData,
        channel: PaymentHandoffChannel = .auto
    ) async throws -> (url: URL, isPublic: Bool) {
        let relay = paymentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        switch channel {
        case .local:
            let url = try await handoffServer.issueURL(for: handoff)
            handoffKeepAliveUntil = Date().addingTimeInterval(10 * 60)
            updateIdleTimer()
            return (url, false)
        case .remote:
            guard !relay.isEmpty else {
                throw GatewayError("尚未在「设置」配置公网支付中转地址")
            }
            let url = try await client.createRemoteHandoffURL(relayBaseURL: relay, secret: paymentRelaySecret, handoff: handoff)
            return (url, true)
        case .auto:
            if !relay.isEmpty {
                do {
                    let url = try await client.createRemoteHandoffURL(relayBaseURL: relay, secret: paymentRelaySecret, handoff: handoff)
                    return (url, true)
                } catch let err as GatewayError where err.retryable {
                    // Remote relay unreachable (e.g., PC powered off): fall back to built-in phone relay.
                }
            }
            let url = try await handoffServer.issueURL(for: handoff)
            handoffKeepAliveUntil = Date().addingTimeInterval(10 * 60)
            updateIdleTimer()
            return (url, false)
        }
    }

    func setExternalKeepAliveNeeded(_ needed: Bool) {
        guard externalKeepAliveNeeded != needed else { return }
        externalKeepAliveNeeded = needed
        updateIdleTimer()
    }

    func updateIdleTimer() {
        let now = Date()
        if let until = handoffKeepAliveUntil, until <= now {
            handoffKeepAliveUntil = nil
        }
        let hasActivePlan = plans.contains { $0.status == .scheduled || $0.status == .running }
        let needsKeepAlive = hasActivePlan || externalKeepAliveNeeded
        let hasActiveHandoff = handoffKeepAliveUntil != nil
        UIApplication.shared.isIdleTimerDisabled = needsKeepAlive
        isKeepingAwake = needsKeepAlive
        if enableBackgroundAudio && ((backgroundKeepAliveEnabled && needsKeepAlive) || hasActiveHandoff) {
            keepAlive.start()
        } else {
            keepAlive.stop()
        }
        isBackgroundKeepAliveRunning = keepAlive.isRunning
        syncSchedulerTimer()
    }

    func handleBecomeActive() {
        updateIdleTimer()
        Task {
            // Refresh expired shuttle sids when the app returns to the foreground,
            // even when no scheduled plan exists yet.
            await healExpiredShuttleSessionsIfNeeded(now: Date())
            await tick()
        }
    }

    func tick() async {
        let hasScheduled = plans.contains { $0.status == .scheduled }
        if handoffKeepAliveUntil == nil && !hasScheduled {
            return
        }
        let now = Date()
        if let until = handoffKeepAliveUntil, until <= now {
            handoffKeepAliveUntil = nil
            updateIdleTimer()
        }
        guard hasScheduled else { return }
        if plans.contains(where: { $0.status == .scheduled && $0.preflightAt.timeIntervalSince(now) < 900 }) {
            await healExpiredShuttleSessionsIfNeeded(now: now)
        }
        let duePlans = plans.filter {
            $0.status == .scheduled
                && $0.preflightAt <= now
                && !runningPlanIds.contains($0.id)
                && !pendingDispatchPlanIds.contains($0.id)
                && (retryAfter[$0.id] ?? .distantPast) <= now
        }
        await withTaskGroup(of: Void.self) { group in
            for plan in duePlans {
                pendingDispatchPlanIds.insert(plan.id)
                let planId = plan.id
                group.addTask { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.pendingDispatchPlanIds.remove(planId) }
                    await self.executePlan(planId)
                }
            }
        }
    }

    private func executePlan(_ planId: String) async {
        guard !runningPlanIds.contains(planId), (retryAfter[planId] ?? .distantPast) <= Date() else { return }
        runningPlanIds.insert(planId)
        defer {
            runningPlanIds.remove(planId)
            updateIdleTimer()
        }

        guard let planIndex = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
        var plan = plans[planIndex]
        let retryDeadline = plan.officialOpenAt.addingTimeInterval(20 * 60)
        guard let (_, firstSession) = verifiedAccount(for: plan, at: 0),
              plan.accountIds.indices.allSatisfy({ verifiedAccount(for: plan, at: $0) != nil }) else {
            markPlanFailed(planId, error: "原绑定账号已退出、已切换或为旧版未绑定计划，请重新创建计划")
            return
        }

        let planVPNCookie = activeWebVPNCookie
        let planViaWebVPN = planVPNCookie != nil
        let onPlanVPNRefreshed: (String) -> Void = { [weak self] merged in
            Task { @MainActor in self?.updateWebVPNCookieIfRefreshed(merged) }
        }
        let preflightStartedAt = Date()
        do {
            let status = try await client.bookingStatus(
                session: firstSession,
                plan: &plan,
                viaWebVPN: planViaWebVPN,
                webVPNCookieHeader: planVPNCookie,
                onWebVPNCookiesRefreshed: onPlanVPNRefreshed
            )
            guard let liveIdx = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
            if plans[liveIdx].canMendCode != plan.canMendCode {
                updatePlanField(planId) { $0.canMendCode = plan.canMendCode }
            }
            if status == .waiting {
                let now = Date()
                if now >= retryDeadline {
                    let message = "已超过发车时间，官方仍未开放该班次预约"
                    markPlanFailed(planId, error: message)
                    sendLocalNotification(title: "班车预约未提交", body: message)
                    return
                }
                let remaining = plan.officialOpenAt.timeIntervalSince(now)
                let delay: TimeInterval
                if remaining <= 0 {
                    // Official should be open now; poll fast.
                    delay = 0.25
                } else if remaining <= ShuttleBookingTiming.preflightLeadTime + 1 {
                    delay = min(1.0, remaining)
                } else {
                    // We deliberately start the early-grab window well before the
                    // predicted opening; keep a light poll cadence until it gets close.
                    delay = min(ShuttleBookingTiming.earlyPollInterval, remaining)
                }
                retryAfter[planId] = now.addingTimeInterval(delay)
                return
            }
            retryAfter.removeValue(forKey: planId)
        } catch {
            guard plans.contains(where: { $0.id == planId && $0.status == .scheduled }) else { return }
            if let gw = error as? GatewayError, gw.retryable, Date() < retryDeadline {
                retryAfter[planId] = Date().addingTimeInterval(0.5)
                return
            }
            let message = Date() >= retryDeadline ? "已超过发车时间且持续网络异常，未提交预约" : error.localizedDescription
            markPlanFailed(planId, error: message)
            sendLocalNotification(title: "班车预约未提交", body: message)
            return
        }

        let openObservedAt = Date()
        let seatReqStartedAt = Date()

        do {
            let seats = try await client.fetchSeats(
                session: firstSession,
                vehicleId: plan.vehicleId,
                shiftId: plan.shiftId,
                shiftDirection: plan.shiftDirection,
                date: plan.date,
                startSiteId: plan.startSiteId,
                endSiteId: plan.endSiteId,
                viaWebVPN: planViaWebVPN,
                webVPNCookieHeader: planVPNCookie,
                onWebVPNCookiesRefreshed: onPlanVPNRefreshed
            )
            guard plans.contains(where: { $0.id == planId && $0.status == .scheduled }) else { return }
            if plan.seatMode == .auto {
                let rankedAvailable = SeatRanking.rankSeats(seats: seats, plan: plan).filter(\.available)
                guard !rankedAvailable.isEmpty else {
                    throw GatewayError("没有足够的可用座位完成自动选座")
                }
            } else {
                let availableSeats = seats.filter(\.available)
                guard !availableSeats.isEmpty else {
                    throw GatewayError("预选座位已不可用，且没有足够的可用空座完成自动退阶")
                }
            }

            var preparedList: [PreparedBooking] = []
            for index in plan.accountIds.indices {
                guard plans.contains(where: { $0.id == planId && $0.status == .scheduled }) else { return }
                guard let (acc, sess) = verifiedAccount(for: plan, at: index) else {
                    throw GatewayError("原绑定账号已退出或已更换，未提交预约")
                }
                let prepared = try await client.prepareBooking(
                    session: sess,
                    account: acc,
                    plan: plan,
                    viaWebVPN: planViaWebVPN,
                    webVPNCookieHeader: planVPNCookie,
                    onWebVPNCookiesRefreshed: onPlanVPNRefreshed,
                    onOfficialCookiesRefreshed: { [weak self] merged in
                        Task { @MainActor in self?.saveOfficialCookieIfRefreshed(accountId: acc.id, newCookieHeader: merged, expectedCookie: sess.cookie) }
                    }
                )
                guard prepared.userNo == acc.userNo else {
                    throw GatewayError("当前会话对应的官方账号与计划绑定账号不一致，已中止提交")
                }
                preparedList.append(prepared)
            }

            guard Date() < retryDeadline else {
                throw GatewayError("已超过发车时间，未提交预约")
            }

            // Re-check status synchronously on MainActor right before entering RUNNING to honor user cancellation.
            guard let liveIdx = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
            plans[liveIdx].status = .running
            plans[liveIdx].updatedAt = Date()
            retryAfter.removeValue(forKey: planId)

            var task = BookingTask(
                id: "task_\(UUID().uuidString.prefix(12).lowercased())",
                planId: plan.id,
                routeLabel: plan.routeLabel,
                date: plan.date,
                depart: plan.depart,
                mode: plan.mode,
                status: .running,
                orders: [],
                error: nil,
                preflightStartedAt: preflightStartedAt,
                officialOpenObservedAt: openObservedAt,
                seatRequestStartedAt: seatReqStartedAt,
                createdAt: Date(),
                updatedAt: Date()
            )
            tasks.insert(task, at: 0)
            saveState()

            var cachedSeats = seats
            var usedSeqs = Set<Int>()
            var lastError: Error?

            for (index, accountId) in plan.accountIds.enumerated() {
                var didRefreshOnConflict = false
                guard let (acc, sess) = verifiedAccount(for: plan, at: index) else {
                    lastError = GatewayError("原绑定账号已退出或已更换")
                    continue
                }
                var blocked = usedSeqs
                let otherReservedManualSeqs: Set<Int> = {
                    guard plan.seatMode == .manual else { return [] }
                    var reserved = Set<Int>()
                    for otherIdx in (index + 1)..<plan.manualSeats.count {
                        let candidateSeq = plan.manualSeats[otherIdx].seq
                        if cachedSeats.contains(where: { $0.seq == candidateSeq && $0.available }) {
                            reserved.insert(candidateSeq)
                        }
                    }
                    return reserved
                }()
                let manualChoice = (plan.seatMode == .manual && index < plan.manualSeats.count) ? plan.manualSeats[index] : nil
                var currentSeat: SeatInfo?
                var manualFallbackFrom: String?

                if plan.seatMode == .auto {
                    currentSeat = SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: blocked).first
                    if currentSeat == nil && !didRefreshOnConflict {
                        didRefreshOnConflict = true
                        if let refreshed = try? await client.fetchSeats(
                            session: sess,
                            vehicleId: plan.vehicleId,
                            shiftId: plan.shiftId,
                            shiftDirection: plan.shiftDirection,
                            date: plan.date,
                            startSiteId: plan.startSiteId,
                            endSiteId: plan.endSiteId,
                            viaWebVPN: planViaWebVPN,
                            webVPNCookieHeader: planVPNCookie,
                            onWebVPNCookiesRefreshed: onPlanVPNRefreshed
                        ) {
                            cachedSeats = refreshed
                            currentSeat = SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: blocked).first
                        }
                    }
                } else {
                    if let manualChoice,
                       let liveManual = cachedSeats.first(where: { $0.seq == manualChoice.seq && $0.available && !blocked.contains($0.seq) }) {
                        currentSeat = liveManual
                    } else {
                        manualFallbackFrom = manualChoice?.label ?? "原预选座"
                        let preferredBlocked = blocked.union(otherReservedManualSeqs)
                        currentSeat = SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: preferredBlocked).first
                            ?? SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: blocked).first
                        if currentSeat == nil && !didRefreshOnConflict {
                            didRefreshOnConflict = true
                            if let refreshed = try? await client.fetchSeats(
                                session: sess,
                                vehicleId: plan.vehicleId,
                                shiftId: plan.shiftId,
                                shiftDirection: plan.shiftDirection,
                                date: plan.date,
                                startSiteId: plan.startSiteId,
                                endSiteId: plan.endSiteId,
                                viaWebVPN: planViaWebVPN,
                                webVPNCookieHeader: planVPNCookie,
                                onWebVPNCookiesRefreshed: onPlanVPNRefreshed
                            ) {
                                cachedSeats = refreshed
                                currentSeat = SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: preferredBlocked).first
                                    ?? SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: blocked).first
                            }
                        }
                    }
                }
                guard var seat = currentSeat else {
                    lastError = GatewayError(plan.seatMode == .auto ? "没有足够的可用座位完成自动选座" : "预选座位已不可用，且没有足够的可用空座完成自动退阶")
                    continue
                }

                let orderRecId = "ord_\(UUID().uuidString.prefix(12).lowercased())"
                let reason: String
                if plan.seatMode == .auto {
                    reason = "自动选座：\(seat.selectionPreference?.label ?? "当前可用座位")"
                } else if let fromLabel = manualFallbackFrom {
                    reason = "手动原座 \(fromLabel) 被占，已按偏好退阶：\(seat.selectionPreference?.label ?? "当前可用座位")"
                } else {
                    reason = "手动选座：\(seat.label)"
                }
                var orderRecord = OrderRecord(
                    id: orderRecId,
                    accountId: accountId,
                    slot: acc.slot,
                    seat: seat,
                    selectionReason: reason,
                    status: .preparing,
                    orderId: nil,
                    fareFen: preparedList[index].fareFen,
                    hasPayment: false,
                    paymentError: nil,
                    error: nil,
                    submittedAt: nil,
                    createdAt: Date(),
                    updatedAt: Date()
                )
                task.orders.append(orderRecord)
                updateTask(task)

                var conflictRetries = 0
                let maxConflictRetries = 5

                while true {
                    guard Date() < retryDeadline else {
                        let err = GatewayError("已超过发车时间，未提交预约")
                        orderRecord.status = .failed
                        orderRecord.error = err.localizedDescription
                        orderRecord.updatedAt = Date()
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        lastError = err
                        break
                    }
                    guard let (liveAcc, liveSess) = verifiedAccount(for: plan, at: index) else {
                        let err = GatewayError("账号已退出或已更换，已停止提交")
                        orderRecord.status = .failed
                        orderRecord.error = err.localizedDescription
                        orderRecord.updatedAt = Date()
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        lastError = err
                        break
                    }
                    orderRecord.status = .submitting
                    orderRecord.submittedAt = Date()
                    orderRecord.updatedAt = Date()
                    replaceOrder(in: &task, order: orderRecord)
                    updateTask(task)

                    do {
                        let result = try await client.book(
                            session: liveSess,
                            account: liveAcc,
                            plan: plan,
                            seat: seat,
                            prepared: preparedList[index],
                            viaWebVPN: planViaWebVPN,
                            webVPNCookieHeader: planVPNCookie,
                            onWebVPNCookiesRefreshed: onPlanVPNRefreshed,
                            onOfficialCookiesRefreshed: { [weak self] merged in
                                Task { @MainActor in self?.saveOfficialCookieIfRefreshed(accountId: liveAcc.id, newCookieHeader: merged, expectedCookie: liveSess.cookie) }
                            }
                        )
                        orderRecord.status = .success
                        orderRecord.orderId = result.orderId
                        orderRecord.fareFen = result.fareFen
                        orderRecord.paymentError = result.paymentError
                        if let handoff = result.paymentHandoff {
                            let validUrl = OfficialClient.isTrustedPaymentURL(handoff.paymentUrl)
                            let validRequiredForm = !OfficialClient.paymentNeedsGatewayFields(handoff.paymentUrl) || handoff.formData != nil
                            let validForm = handoff.formData.map {
                                !$0.partnerid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && !$0.jsonData.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && !$0.sign.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            } ?? true
                            if !validUrl || !validRequiredForm || !validForm {
                                orderRecord.paymentError = "官方返回的支付表单数据不完整，请前往官方账号核对支付"
                            } else {
                                do {
                                    try keychain.save(handoff, key: "payment:\(orderRecord.id)")
                                    orderRecord.hasPayment = true
                                } catch {
                                    orderRecord.paymentError = "支付信息保存失败，请前往官方账号完成支付"
                                }
                            }
                        }
                        orderRecord.updatedAt = Date()
                        usedSeqs.insert(seat.seq)
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        break
                    } catch {
                        if SeatRanking.isSeatConflict(error) && conflictRetries < maxConflictRetries {
                            conflictRetries += 1
                            blocked.insert(seat.seq)
                            usedSeqs.insert(seat.seq)
                            orderRecord.status = .preparing
                            orderRecord.updatedAt = Date()
                            replaceOrder(in: &task, order: orderRecord)
                            updateTask(task)
                            let preferredBlocked = blocked.union(otherReservedManualSeqs)
                            var nextSeat = SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: preferredBlocked).first
                                ?? SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: blocked).first
                            if (conflictRetries >= 2 || nextSeat == nil) && !didRefreshOnConflict {
                                didRefreshOnConflict = true
                                if let refreshed = try? await client.fetchSeats(
                                    session: liveSess,
                                    vehicleId: plan.vehicleId,
                                    shiftId: plan.shiftId,
                                    shiftDirection: plan.shiftDirection,
                                    date: plan.date,
                                    startSiteId: plan.startSiteId,
                                    endSiteId: plan.endSiteId,
                                    viaWebVPN: planViaWebVPN,
                                    webVPNCookieHeader: planVPNCookie,
                                    onWebVPNCookiesRefreshed: onPlanVPNRefreshed
                                ) {
                                    cachedSeats = refreshed
                                    nextSeat = SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: preferredBlocked).first
                                        ?? SeatRanking.rankByPreferences(seats: cachedSeats, preferences: plan.seatPreferences, blockedSeqs: blocked).first
                                }
                            }
                            if let nextSeat {
                                seat = nextSeat
                                orderRecord.seat = nextSeat
                                if plan.seatMode == .manual {
                                    let origLabel = manualChoice?.label ?? "原预选座"
                                    orderRecord.selectionReason = "手动原座 \(origLabel) 被占，已按偏好退阶：\(nextSeat.selectionPreference?.label ?? "当前可用座位")"
                                } else {
                                    orderRecord.selectionReason = "自动选座（冲突回退）：\(nextSeat.selectionPreference?.label ?? "当前可用座位")"
                                }
                                orderRecord.updatedAt = Date()
                                continue
                            }
                        }
                        let unknown = (error as? GatewayError)?.resultUnknown == true
                        if unknown { usedSeqs.insert(seat.seq) }
                        orderRecord.status = unknown ? .unknown : .failed
                        orderRecord.error = error.localizedDescription
                        orderRecord.updatedAt = Date()
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        lastError = error
                        break
                    }
                }
            }

            let successCount = task.orders.filter { $0.status == .success }.count
            let hasUnknown = task.orders.contains { $0.status == .unknown }
            if hasUnknown {
                task.status = .resultUnknown
            } else if successCount == 0 {
                task.status = .failed
            } else if successCount < plan.accountIds.count {
                task.status = .partialPaymentPending
            } else {
                task.status = .paymentPending
            }
            task.error = lastError?.localizedDescription
            task.updatedAt = Date()
            if let tIdx = tasks.firstIndex(where: { $0.id == task.id }) {
                tasks[tIdx] = task
            }
            if let pIdx = plans.firstIndex(where: { $0.id == planId }) {
                plans[pIdx].status = (successCount > 0 && !hasUnknown) ? .completed : .failed
                plans[pIdx].error = hasUnknown ? (lastError?.localizedDescription ?? "部分或全部订单结果未知，请前往官方账号核对") : lastError?.localizedDescription
                plans[pIdx].updatedAt = Date()
            }
            let saved = saveState()
            let saveSuffix = saved ? "" : "（本地状态保存失败）"
            let hadManualFallback = plan.seatMode == .manual && task.orders.contains { $0.status == .success && $0.selectionReason.contains("退阶") }
            let fallbackSuffix = hadManualFallback ? "（原预选座被占，已按偏好自动退阶）" : ""

            if hasUnknown && successCount > 0 {
                let seatsDesc = task.orders.filter { $0.status == .success }.map { "\($0.slot.rawValue):\($0.seat.label)" }.joined(separator: " / ")
                setNotice("部分预约成功（\(seatsDesc)）\(fallbackSuffix)，另有订单结果未知，请前往官方账号核对并完成付款\(saveSuffix)", error: true)
                sendLocalNotification(title: "班车预约需核对", body: "\(plan.routeLabel)（\(seatsDesc)）\(fallbackSuffix)部分成功，另有订单结果未知，请核对官方账号。")
            } else if hasUnknown {
                let msg = lastError?.localizedDescription ?? "请前往官方账号核对是否已下单"
                setNotice("预约结果未知：\(msg)\(saveSuffix)", error: true)
                sendLocalNotification(title: "班车预约结果未知", body: msg)
            } else if successCount > 0 && successCount < plan.accountIds.count {
                let seatsDesc = task.orders.filter { $0.status == .success }.map { "\($0.slot.rawValue):\($0.seat.label)" }.joined(separator: " / ")
                setNotice("部分预约成功（\(seatsDesc)）\(fallbackSuffix)，请前往“计划与订单”手动付款并查看失败原因\(saveSuffix)", error: !saved)
                sendLocalNotification(title: "班车部分预约成功", body: "\(plan.routeLabel)（\(seatsDesc)）\(fallbackSuffix)，请打开 App 完成支付并查看另一账号结果。")
            } else if successCount > 0 {
                let seatsDesc = task.orders.filter { $0.status == .success }.map { "\($0.slot.rawValue):\($0.seat.label)" }.joined(separator: " / ")
                setNotice("预约成功（\(seatsDesc)）\(fallbackSuffix)，请前往“计划与订单”手动付款\(saveSuffix)", error: !saved)
                sendLocalNotification(title: hadManualFallback ? "班车预约成功（已按偏好退阶）" : "班车预约成功！", body: "\(plan.routeLabel)（\(seatsDesc)）\(fallbackSuffix)，请立即打开 App 完成支付。")
            } else {
                setNotice("预约失败：\(lastError?.localizedDescription ?? "未知错误")\(saveSuffix)", error: true)
                sendLocalNotification(title: "班车预约失败", body: lastError?.localizedDescription ?? "请检查订单详情")
            }
        } catch {
            if let current = plans.first(where: { $0.id == planId }), current.status == .scheduled,
               let gw = error as? GatewayError, gw.retryable, Date() < retryDeadline {
                retryAfter[planId] = Date().addingTimeInterval(0.5)
                return
            }
            if plans.contains(where: { $0.id == planId && $0.status != .cancelled }) {
                markPlanFailed(planId, error: error.localizedDescription)
                sendLocalNotification(title: "班车预约失败", body: error.localizedDescription)
            }
        }
    }

    // MARK: - Persistence & Notifications

    private func replaceOrder(in task: inout BookingTask, order: OrderRecord) {
        if let idx = task.orders.firstIndex(where: { $0.id == order.id }) {
            task.orders[idx] = order
        }
    }

    private func updateTask(_ task: BookingTask) {
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = task
        }
        saveState()
    }

    private func updatePlanField(_ planId: String, mutate: (inout BookingPlan) -> Void) {
        guard let idx = plans.firstIndex(where: { $0.id == planId }) else { return }
        mutate(&plans[idx])
        saveState()
    }

    private func markPlanFailed(_ planId: String, error: String) {
        retryAfter.removeValue(forKey: planId)
        if enableNotifications {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["open-\(planId)"])
        }
        updatePlanField(planId) {
            $0.status = .failed
            $0.error = error
            $0.updatedAt = Date()
        }
        setNotice(error, error: true)
    }

    func recoverInterruptedTasks() {
        var changed = false
        let now = Date()
        for i in tasks.indices where tasks[i].status == .running {
            for j in tasks[i].orders.indices {
                if tasks[i].orders[j].status == .submitting {
                    tasks[i].orders[j].status = .unknown
                    tasks[i].orders[j].error = "App 中断重启，请前往官方账号核对是否已下单"
                    tasks[i].orders[j].updatedAt = now
                } else if tasks[i].orders[j].status == .preparing {
                    tasks[i].orders[j].status = .failed
                    tasks[i].orders[j].error = "App 中断重启，预约尚未提交"
                    tasks[i].orders[j].updatedAt = now
                }
            }
            let hasUnknown = tasks[i].orders.contains { $0.status == .unknown }
            let successCount = tasks[i].orders.filter { $0.status == .success }.count
            let fallbackExpected = tasks[i].mode == .dual ? 2 : 1
            let expectedCount = plans.first(where: { $0.id == tasks[i].planId })?.accountIds.count ?? max(tasks[i].orders.count, fallbackExpected)
            if hasUnknown {
                tasks[i].status = .resultUnknown
                if tasks[i].error == nil {
                    tasks[i].error = "App 中断重启，请前往官方账号核对是否已下单"
                }
            } else if successCount == 0 {
                tasks[i].status = .failed
                if tasks[i].error == nil {
                    tasks[i].error = "App 中断重启，预约未完成"
                }
            } else if successCount < expectedCount {
                tasks[i].status = .partialPaymentPending
                if tasks[i].error == nil {
                    tasks[i].error = "App 中断重启，部分订单未完成"
                }
            } else {
                tasks[i].status = .paymentPending
            }
            tasks[i].updatedAt = now
            changed = true
        }
        for i in plans.indices where plans[i].status == .running {
            if let related = tasks.first(where: { $0.planId == plans[i].id }) {
                plans[i].status = (related.status == .paymentPending || related.status == .partialPaymentPending) ? .completed : .failed
                plans[i].error = related.status == .paymentPending ? nil : (related.error ?? "App 中断重启，请前往官方账号核对是否已下单")
            } else {
                plans[i].status = .failed
                plans[i].error = "App 中断重启，预约未完成"
            }
            plans[i].updatedAt = now
            changed = true
        }
        if changed { saveState() }
    }

    private func loadState() {
        let url = stateFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            let backupName = "shuttle-seat-state.corrupt-\(Int(Date().timeIntervalSince1970)).json"
            let backupURL = stateDirectoryURL.appendingPathComponent(backupName)
            try? FileManager.default.copyItem(at: url, to: backupURL)
            setNotice("本地记录读取失败，已备份损坏文件并使用空状态", error: true)
            return
        }
        accounts = decoded.accounts
        plans = decoded.plans
        tasks = decoded.tasks
    }

    @discardableResult
    private func saveState() -> Bool {
        let state = PersistedState(accounts: accounts, plans: plans, tasks: tasks)
        do {
            try FileManager.default.createDirectory(at: stateDirectoryURL, withIntermediateDirectories: true)
            var url = stateFileURL
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: .atomic)
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? url.setResourceValues(resourceValues)
            return true
        } catch {
            setNotice("本地状态保存失败：\(error.localizedDescription)", error: true)
            return false
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func scheduleOpeningReminder(for plan: BookingPlan) {
        guard enableNotifications else { return }
        let remindAt = plan.preflightAt.addingTimeInterval(-60)
        let interval = remindAt.timeIntervalSinceNow
        guard interval >= 1 else { return }
        let content = UNMutableNotificationContent()
        content.title = "班车即将开放预约"
        content.body = isBackgroundKeepAliveRunning
            ? "\(plan.routeLabel) 将于 \(BeijingTime.formatDateTime(plan.officialOpenAt)) 开放，后台保活运行中，即将自动预约（请勿划掉 App）。"
            : "\(plan.routeLabel) 将于 \(BeijingTime.formatDateTime(plan.officialOpenAt)) 开放，请立即打开 App 保持亮屏等待。"
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        let request = UNNotificationRequest(identifier: "open-\(plan.id)", content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    private func sendLocalNotification(title: String, body: String) {
        guard enableNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "evt-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

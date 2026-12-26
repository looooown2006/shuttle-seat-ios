import Combine
import Foundation

@MainActor
final class CampusEntryStore: ObservableObject {
    @Published private(set) var profiles: [CampusEntryProfile] = []
    @Published private(set) var records: [CampusEntryRecord] = []
    @Published private(set) var isSubmitting = false
    @Published private(set) var isSyncingProfile = false
    @Published private(set) var statusMessage = ""
    @Published private(set) var isError = false
    @Published var autoDebounceEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoDebounceEnabled, forKey: Self.debounceKey)
        }
    }

    let client: CampusEntryClient
    private let authProvider: WebVPNAuthProviding
    private let vault: VaultStorage
    private let recordsURL: URL?
    private static let profilesKey = "campus_entry:profiles"
    private static let debounceKey = "campus_entry_auto_debounce"

    init(
        authProvider: WebVPNAuthProviding,
        client: CampusEntryClient = CampusEntryClient(),
        vault: VaultStorage = KeychainStore.shared,
        stateDirectory: URL? = nil,
        registerBridge: Bool = true
    ) {
        self.authProvider = authProvider
        self.client = client
        self.vault = vault
        self.recordsURL = (stateDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first)?.appendingPathComponent("campus-entry-records.json")
        self.autoDebounceEnabled = UserDefaults.standard.object(forKey: Self.debounceKey) == nil
            ? true : UserDefaults.standard.bool(forKey: Self.debounceKey)

        let savedProfiles = vault.load([CampusEntryProfile].self, key: Self.profilesKey) ?? []
        profiles = Self.normalizedDefaults(savedProfiles)
        if profiles != savedProfiles {
            _ = saveProfiles(profiles)
        }
        if let url = recordsURL, FileManager.default.fileExists(atPath: url.path) {
            do {
                let saved = try JSONDecoder().decode([CampusEntryRecord].self, from: Data(contentsOf: url))
                records = Array(saved.sorted { $0.submittedAt > $1.submittedAt }.prefix(100))
            } catch {
                setNotice("入校记录读取失败，请先在官方平台核实当日申请。", error: true)
            }
        }
        if registerBridge {
            CampusEntryIntentBridge.shared.register(self)
        }
    }

    var defaultProfile: CampusEntryProfile? {
        profiles.first(where: { $0.isDefault }) ?? profiles.first
    }

    func upsertProfile(_ profile: CampusEntryProfile) {
        var profile = profile
        profile.id = profile.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.id.isEmpty { profile.id = UUID().uuidString }
        profile.label = profile.label.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.idCardType = profile.idCardType.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.idCard = profile.idCard.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.mobile = profile.mobile.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.genderValue = profile.genderValue.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.licensePlate = profile.licensePlate.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.reason = profile.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.campuses = CampusLocation.normalized(profile.campuses)

        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            updated.append(profile)
        }
        if profile.isDefault {
            for index in updated.indices {
                updated[index].isDefault = updated[index].id == profile.id
            }
        }
        if saveProfiles(Self.normalizedDefaults(updated)) {
            setNotice("入校资料已保存。")
        }
    }

    func deleteProfile(id: String) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        if saveProfiles(Self.normalizedDefaults(profiles.filter { $0.id != id })) {
            setNotice("入校资料已删除。")
        }
    }

    func setDefaultProfile(id: String) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        var updated = profiles
        for index in updated.indices {
            updated[index].isDefault = updated[index].id == id
        }
        if saveProfiles(updated) {
            setNotice("默认入校资料已设置。")
        }
    }

    func syncProfileFromServer() async {
        guard !isSyncingProfile else { return }
        isSyncingProfile = true
        defer { isSyncingProfile = false }
        do {
            let info = try await withRouteFallback { route, cookie, onRefreshed in
                try await self.client.fetchBaseInfo(route: route, cookieHeader: cookie, onCookiesRefreshed: onRefreshed)
            }
            var profile = defaultProfile ?? CampusEntryProfile()
            let trimmedName = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedIdCard = info.idCard.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedMobile = info.mobile.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedIdCardType = info.idCardType.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty { profile.name = trimmedName }
            if !trimmedIdCard.isEmpty { profile.idCard = trimmedIdCard }
            if !trimmedMobile.isEmpty { profile.mobile = trimmedMobile }
            if !trimmedIdCardType.isEmpty { profile.idCardType = trimmedIdCardType }
            profile.isDefault = true
            upsertProfile(profile)
        } catch {
            setNotice(
                Self.failureMessage(
                    error,
                    hasVisitorSession: authProvider.visitorSession != nil,
                    hasWebVPNSession: authProvider.webVPNSession != nil
                ),
                error: true
            )
        }
    }

    func hasSubmittedToday(
        profileId: String, campus: CampusLocation, now: Date = Date()
    ) -> Bool {
        hasSubmittedToday(profileId: profileId, campuses: [campus], now: now)
    }

    func hasSubmittedToday(
        profileId: String, campuses: [CampusLocation], now: Date = Date()
    ) -> Bool {
        let day = BeijingTime.todayString(now: now)
        let requested = Set(CampusLocation.normalized(campuses))
        let covered = records
            .filter { $0.profileId == profileId && $0.day == day && $0.status == .submitted }
            .reduce(into: Set<CampusLocation>()) { $0.formUnion($1.campuses) }
        return !requested.isEmpty && requested.isSubset(of: covered)
    }

    func todaySuccessfulRecords(now: Date = Date()) -> [CampusEntryRecord] {
        let day = BeijingTime.todayString(now: now)
        return records.filter { $0.day == day && $0.status == .submitted }
    }

    func submitEntry(
        profileId: String? = nil,
        campusOverride: CampusLocation? = nil,
        campusesOverride: [CampusLocation]? = nil,
        source: CampusEntrySource = .app,
        forceRepeat: Bool = false,
        now: Date = Date()
    ) async -> CampusEntryOutcome {
        let profile = profileId.flatMap { id in profiles.first(where: { $0.id == id }) }
            ?? (profileId == nil ? defaultProfile : nil)
        guard let profile = profile else {
            let message = "请先保存并选择入校资料。"
            setNotice(message, error: true)
            return .failure(message)
        }
        let targetCampuses: [CampusLocation]
        if let list = campusesOverride, !list.isEmpty {
            targetCampuses = CampusLocation.normalized(list)
        } else if let single = campusOverride {
            targetCampuses = [single]
        } else {
            targetCampuses = CampusLocation.normalized(profile.campuses)
        }
        let day = BeijingTime.todayString(now: now)
        if autoDebounceEnabled && !forceRepeat,
           hasSubmittedToday(profileId: profile.id, campuses: targetCampuses, now: now),
           let existing = records.first(where: {
               $0.profileId == profile.id && $0.day == day && $0.status == .submitted
           }) {
            let outcome = CampusEntryOutcome.alreadySubmitted(existing)
            setNotice(outcome.message)
            return outcome
        }
        guard !isSubmitting else {
            let message = "入校申请正在提交，请稍候。"
            setNotice(message, error: true)
            return .failure(message)
        }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            return try await withRouteFallback { route, cookie, onRefreshed in
                let sessionId: String
                do {
                    sessionId = try await self.client.submitApplication(
                        profile: profile, campuses: targetCampuses, route: route, cookieHeader: cookie,
                        now: now, onCookiesRefreshed: onRefreshed
                    )
                } catch let error as CampusEntryError {
                    if case .submissionUnknown(let sessionId) = error {
                        let record = CampusEntryRecord(
                            profileId: profile.id, campuses: targetCampuses, day: day, submittedAt: now,
                            sessionId: sessionId, route: route, source: source, status: .unknown
                        )
                        let outcome = CampusEntryOutcome.resultUnknown(
                            CampusEntryError.submissionUnknown(sessionId: nil).localizedDescription
                        )
                        self.setNotice(outcome.message, error: true)
                        self.appendRecord(record)
                        return outcome
                    }
                    throw error
                }
                let record = CampusEntryRecord(
                    profileId: profile.id, campuses: targetCampuses, day: day, submittedAt: now,
                    sessionId: sessionId, route: route, source: source, status: .submitted
                )
                let outcome = CampusEntryOutcome.success(record)
                self.setNotice(outcome.message)
                self.appendRecord(record)
                return outcome
            }
        } catch {
            let message = Self.failureMessage(
                error,
                hasVisitorSession: authProvider.visitorSession != nil,
                hasWebVPNSession: authProvider.webVPNSession != nil
            )
            setNotice(message, error: true)
            return .failure(message)
        }
    }

    func clearRecords() {
        do {
            try writeRecords([])
            records = []
            setNotice("入校记录已清空。")
        } catch {
            setNotice("入校记录清空失败，请重试。", error: true)
        }
    }

    func handleDeepLink(_ url: URL) async -> Bool {
        guard url.scheme?.lowercased() == "shuttleseat",
              url.host?.lowercased() == "campus-entry", url.path == "/book",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let items = components.queryItems ?? []
        for key in ["campus", "profile", "force"] {
            guard items.filter({ $0.name == key }).count <= 1 else { return false }
        }
        var campuses: [CampusLocation]?
        if let item = items.first(where: { $0.name == "campus" }) {
            let rawValue = item.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lowered = rawValue.lowercased()
            if ["all", "全部", "全部校区", "全部三校区", "三校区"].contains(lowered) {
                campuses = CampusLocation.allCases
            } else {
                let tokens = rawValue
                    .replacingOccurrences(of: "，", with: ",")
                    .split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                guard !tokens.isEmpty else { return false }
                var parsed: [CampusLocation] = []
                for token in tokens {
                    switch token {
                    case "和平街", "和平街校区", "hepingjie": parsed.append(.hepingjie)
                    case "良乡", "良乡校区", "liangxiang": parsed.append(.liangxiang)
                    case "望京", "望京校区", "wangjing": parsed.append(.wangjing)
                    default: return false
                    }
                }
                campuses = CampusLocation.normalized(parsed)
            }
        }
        var profileId: String?
        if let item = items.first(where: { $0.name == "profile" }) {
            guard let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return false }
            profileId = value
        }
        var forceRepeat = false
        if let item = items.first(where: { $0.name == "force" }) {
            guard item.value == "0" || item.value == "1" else { return false }
            forceRepeat = item.value == "1"
        }
        _ = await submitEntry(
            profileId: profileId, campusesOverride: campuses, source: .deepLink, forceRepeat: forceRepeat
        )
        return true
    }

    func setNotice(_ text: String, error: Bool = false) {
        statusMessage = text
        isError = error
    }

    private func routeAttempts() -> [(route: CampusEntryRoute, cookie: String, source: String, canBootstrapCAS: Bool)] {
        let visitor = authProvider.visitorSession
        let webVPN = authProvider.webVPNSession
        var attempts: [(route: CampusEntryRoute, cookie: String, source: String, canBootstrapCAS: Bool)] = []

        if let webVPN {
            let cookie = WebVPNClient.normalizeCookieHeader(webVPN.cookieHeader)
            if !cookie.isEmpty {
                attempts.append((.webVPN, cookie, "student-webVPN", true))
                return attempts
            }
        }
        if let visitor, visitor.viaWebVPN {
            let cookie = WebVPNClient.normalizeCookieHeader(visitor.cookieHeader)
            if !cookie.isEmpty {
                attempts.append((.webVPN, cookie, "visitor-webVPN", false))
            }
            return attempts
        }
        if let visitor, !visitor.viaWebVPN {
            let cookie = WebVPNClient.normalizeCookieHeader(visitor.cookieHeader)
            if !cookie.isEmpty {
                attempts.append((.direct, cookie, "visitor-direct", false))
            }
        }
        return attempts
    }

    private func withRouteFallback<T>(
        _ operation: (CampusEntryRoute, String, @escaping (String) -> Void) async throws -> T
    ) async throws -> T {
        let attempts = routeAttempts()
        DebugLog.info("ENTRY-STORE", "withRouteFallback routes=\(attempts.map { "\($0.source):\($0.route.rawValue)" }.joined(separator: ","))")
        for (index, attempt) in attempts.enumerated() {
            try Task.checkCancellation()
            let persistCookies: (String) -> Void = { [weak self] merged in
                guard let self else { return }
                Task { @MainActor in
                    if attempt.source == "student-webVPN" {
                        self.authProvider.updateWebVPNCookieIfRefreshed(merged)
                    } else if attempt.source == "visitor-webVPN" || attempt.source == "visitor-direct" {
                        self.authProvider.updateVisitorCookieIfRefreshed(merged)
                    }
                }
            }
            do {
                return try await operation(attempt.route, attempt.cookie, persistCookies)
            } catch let error as CampusEntryError {
                DebugLog.warn("ENTRY-STORE", "route=\(attempt.source) 失败: \(error.localizedDescription)")
                if attempt.route == .webVPN, attempt.canBootstrapCAS, error == .authenticationRequired {
                    let refreshed = await authProvider.refreshWebVPNSessionIfNeeded()
                    DebugLog.info("ENTRY-STORE", "refreshWebVPNSessionIfNeeded=\(refreshed)")
                    let pureWebVPNCookie = WebVPNClient.normalizeCookieHeader(
                        authProvider.webVPNSession?.cookieHeader ?? ""
                    )
                    let seedCookie = pureWebVPNCookie.isEmpty ? attempt.cookie : pureWebVPNCookie
                    if let bootstrapped = try? await client.bootstrapCASLogin(cookieHeader: seedCookie, route: .webVPN),
                       !bootstrapped.isEmpty {
                        DebugLog.info("ENTRY-STORE", "CAS 引导成功，重试 webVPN")
                        if bootstrapped != pureWebVPNCookie {
                            authProvider.updateWebVPNCookieIfRefreshed(bootstrapped)
                        }
                        do {
                            return try await operation(.webVPN, bootstrapped, persistCookies)
                        } catch let retryError as CampusEntryError {
                            DebugLog.warn("ENTRY-STORE", "CAS 引导后重试仍失败: \(retryError.localizedDescription)")
                            guard retryError.allowsRouteFallback, index + 1 < attempts.count else { throw retryError }
                            continue
                        }
                    } else {
                        DebugLog.warn("ENTRY-STORE", "CAS 引导未通过")
                    }
                }
                guard error.allowsRouteFallback, index + 1 < attempts.count else { throw error }
            }
        }
        throw CampusEntryError.authenticationRequired
    }

    private static func normalizedDefaults(_ profiles: [CampusEntryProfile]) -> [CampusEntryProfile] {
        var result = profiles
        let selected = result.firstIndex(where: { $0.isDefault }) ?? result.indices.first
        for index in result.indices {
            result[index].isDefault = index == selected
        }
        return result
    }

    @discardableResult
    private func saveProfiles(_ updated: [CampusEntryProfile]) -> Bool {
        do {
            try vault.save(updated, key: Self.profilesKey)
            profiles = updated
            return true
        } catch {
            setNotice("入校资料保存失败，请重试。", error: true)
            return false
        }
    }

    private func appendRecord(_ record: CampusEntryRecord) {
        // Keep the result in memory even if persistence fails, preserving same-session debounce.
        records = Array(([record] + records).prefix(100))
        do {
            try writeRecords(records)
        } catch {
            setNotice("申请结果已收到，但入校记录保存失败，请先在官方平台核实。", error: true)
        }
    }

    private func writeRecords(_ records: [CampusEntryRecord]) throws {
        guard let url = recordsURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil
        )
        let data = try JSONEncoder().encode(records)
        try data.write(to: url, options: .atomic)
    }

    private static func failureMessage(
        _ error: Error,
        hasVisitorSession: Bool = true,
        hasWebVPNSession: Bool = false
    ) -> String {
        if let error = error as? CampusEntryError {
            if !hasWebVPNSession && !hasVisitorSession {
                switch error {
                case .authenticationRequired:
                    return "请先登录「校园 WebVPN」（或备用访客微信会话）后再提交入校申请。"
                case .applicationUnavailable(let detail):
                    let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !trimmed.isEmpty {
                        return "入校平台未接受此申请：\(trimmed)（请确认已完成 WebVPN 或访客登录）"
                    }
                    return "入校平台未接受此申请，请先登录「校园 WebVPN」或「访客微信会话」。"
                default:
                    break
                }
            }
            if hasWebVPNSession && hasVisitorSession && error == .authenticationRequired {
                return "WebVPN 与访客会话均已失效或未生效，请重新登录 WebVPN 或访客扫码。"
            }
            if hasWebVPNSession && !hasVisitorSession && error == .authenticationRequired {
                return "WebVPN 校内认证未生效或已过期，请重新登录 WebVPN（或改用访客微信会话）。"
            }
            return error.localizedDescription
        }
        return "入校操作未完成，请检查登录与网络后重试。"
    }
}

@MainActor
final class CampusEntryIntentBridge {
    static let shared = CampusEntryIntentBridge()
    private weak var liveStore: CampusEntryStore?

    func register(_ store: CampusEntryStore) {
        liveStore = store
    }

    func resolvedStore() -> CampusEntryStore {
        if let store = liveStore { return store }
        let authProvider = WebVPNStore(autoKeepAlive: false)
        let store = CampusEntryStore(
            authProvider: authProvider, vault: KeychainStore.shared, registerBridge: false
        )
        liveStore = store
        return store
    }
}

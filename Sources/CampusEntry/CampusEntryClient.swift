import Foundation

struct WorkflowLaunchSummary: Codable, Identifiable, Equatable {
    var id: Int
    var appId: Int
    var appName: String
    var created: String
    var statusText: String
}

final class CampusEntryClient {
    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        let baseURL: URL?

        init(baseURL: URL? = nil) {
            self.baseURL = baseURL
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let base = baseURL, let url = request.url,
                  url.scheme == base.scheme, url.host == base.host, url.port == base.port,
                  url.user == nil, url.password == nil,
                  url.path.hasPrefix(base.path) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private struct PendingLogin {
        var qr: VisitorQRLoginSession
        let createdAt: Date
        let session: URLSession
        let cookies: HTTPCookieStorage
        var isPolling = false
    }

    private let session: URLSession
    private let ownsSession: Bool
    private let lock = NSLock()
    private var pending: [String: PendingLogin] = [:]

    init(session: URLSession? = nil) {
        ownsSession = session == nil
        if let session = session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = 20
            configuration.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: configuration, delegate: RedirectDelegate(), delegateQueue: nil)
        }
    }

    deinit {
        for login in pending.values { login.session.invalidateAndCancel() }
        if ownsSession { session.invalidateAndCancel() }
    }

    func startVisitorQRLogin(route: CampusEntryRoute, webVPNCookie: String?) async throws -> VisitorQRLoginSession {
        let base = Self.baseURL(route)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.protocolClasses = session.configuration.protocolClasses
        configuration.httpShouldSetCookies = true
        // Every ephemeral configuration owns a separate memory-only cookie store.
        guard let cookies = configuration.httpCookieStorage else {
            throw CampusEntryError.invalidResponse(detail: "扫码会话初始化失败")
        }
        if route == .webVPN {
            let header = WebVPNClient.normalizeCookieHeader(webVPNCookie ?? "")
            guard !header.isEmpty else { throw CampusEntryError.authenticationRequired }
            for part in header.components(separatedBy: "; ") {
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, let host = base.host,
                      let cookie = HTTPCookie(properties: [
                        .domain: host, .path: "/", .name: String(pair[0]),
                        .value: String(pair[1]), .secure: "TRUE"
                      ]) else { continue }
                cookies.setCookie(cookie)
            }
        }
        let transport = URLSession(configuration: configuration, delegate: RedirectDelegate(baseURL: base), delegateQueue: nil)
        let token = UUID().uuidString
        let now = Date()
        locked {
            removeExpiredLogins()
            if pending.count >= 4, let oldest = pending.min(by: { $0.value.createdAt < $1.value.createdAt }) {
                pending.removeValue(forKey: oldest.key)?.session.invalidateAndCancel()
            }
            pending[token] = PendingLogin(
                qr: VisitorQRLoginSession(sessionId: token, qrURL: "", expiresAt: now.addingTimeInterval(180), route: route),
                createdAt: now, session: transport, cookies: cookies
            )
        }
        do {
            let object = try await requestJSON(path: "/newservice/api/visitor/pc-login", route: route, using: transport)
            guard let data = object["d"] as? [String: Any],
                  let id = Self.string(data["session_id"]), !id.isEmpty,
                  let qrString = Self.string(data["url"]),
                  let qrURL = URL(string: qrString), ["https", "http"].contains(qrURL.scheme?.lowercased() ?? ""),
                  qrURL.host != nil else { throw CampusEntryError.invalidResponse(detail: "pc-login") }
            let time = Self.string(data["time"]).flatMap(Double.init) ?? 180
            let expiresAt: Date
            if time > 0 && time <= 3600 {
                expiresAt = now.addingTimeInterval(time)
            } else {
                let timestamp = Date(timeIntervalSince1970: time > 1_000_000_000_000 ? time / 1000 : time)
                expiresAt = timestamp > now ? timestamp : now.addingTimeInterval(180)
            }
            let qr = VisitorQRLoginSession(sessionId: id, qrURL: qrString, expiresAt: expiresAt, route: route)
            try Task.checkCancellation()
            let retained = locked { () -> Bool in
                guard var login = pending[token], login.session === transport,
                      login.qr.expiresAt > Date(), pending[id] == nil else { return false }
                pending.removeValue(forKey: token)
                login.qr = qr
                pending[id] = login
                return true
            }
            guard retained else { throw CampusEntryError.authenticationRequired }
            return qr
        } catch {
            cancelVisitorQRLogin(sessionId: token)
            transport.invalidateAndCancel()
            throw error
        }
    }

    func pollVisitorQRLogin(sessionId: String) async throws -> VisitorQRPollResult {
        let claim: (PendingLogin?, Bool) = locked {
            removeExpiredLogins()
            guard var login = pending[sessionId] else { return (nil, false) }
            guard !login.isPolling else { return (login, false) }
            login.isPolling = true
            pending[sessionId] = login
            return (login, true)
        }
        guard let login = claim.0 else { return .expired }
        guard claim.1 else { return .pending }
        defer {
            locked {
                if pending[sessionId]?.session === login.session { pending[sessionId]?.isPolling = false }
            }
        }
        do {
            let object = try await requestJSON(
                path: "/newservice/api/visitor/pc-auth-status", route: login.qr.route,
                query: [URLQueryItem(name: "session_id", value: sessionId)], using: login.session
            )
            guard isActive(login) else { return .expired }
            guard let payload = object["d"] as? [String: Any],
                  let status = Self.integer(payload["status"]) else {
                throw CampusEntryError.invalidResponse(detail: "pc-auth-status")
            }
            if status == -1 || (payload["expired"] as? Bool) == true {
                cancelVisitorQRLogin(sessionId: sessionId)
                return .expired
            }
            guard status == 1 else { return .pending }
            _ = try await requestData(path: "/newservice/fe/site/m_portalHome", route: login.qr.route, using: login.session)
            let baseObject = try await requestJSON(path: "/newservice/site/user/baseinfo", route: login.qr.route, using: login.session)
            let info = try Self.parseBaseInfo(baseObject["d"])
            let base = Self.baseURL(login.qr.route)
            let portal = base.appendingPathComponent("newservice/fe/site/m_portalHome")
            let api = base.appendingPathComponent("newservice/site/user/baseinfo")
            let storedCookies = (login.cookies.cookies ?? [])
                + (login.cookies.cookies(for: base) ?? [])
                + (login.cookies.cookies(for: portal) ?? [])
                + (login.cookies.cookies(for: api) ?? [])
            let header = WebVPNClient.normalizeCookieHeader(storedCookies.filter {
                $0.expiresDate.map { $0 > Date() } ?? true
            }.sorted { $0.path.count < $1.path.count }.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
            let cookieNames = Set(storedCookies.map(\.name)).sorted().joined(separator: ",")
            DebugLog.info("ENTRY", "visitor QR 会话 Cookie 数量=\(storedCookies.count) names=\(cookieNames)")
            guard !header.isEmpty else { throw CampusEntryError.authenticationRequired }
            let basePayload = baseObject["d"] as? [String: Any] ?? [:]
            let visitor = CampusVisitorSession(
                cookieHeader: header, displayName: info.name,
                departmentId: Self.integer(basePayload["depart_id"] ?? basePayload["department_id"]),
                departmentName: Self.string(basePayload["depart_name"] ?? basePayload["department_name"]),
                viaWebVPN: login.qr.route == .webVPN
            )
            try Task.checkCancellation()
            let completed = locked { () -> Bool in
                guard pending[sessionId]?.session === login.session, login.qr.expiresAt > Date() else { return false }
                pending.removeValue(forKey: sessionId)
                return true
            }
            login.session.finishTasksAndInvalidate()
            return completed ? .authenticated(visitor) : .expired
        } catch {
            if !isActive(login) { return .expired }
            if Task.isCancelled { cancelVisitorQRLogin(sessionId: sessionId) }
            throw error
        }
    }

    func cancelVisitorQRLogin(sessionId: String) {
        let transport = locked { pending.removeValue(forKey: sessionId)?.session }
        transport?.invalidateAndCancel()
    }

    func fetchBaseInfo(
        route: CampusEntryRoute,
        cookieHeader: String,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> CampusEntryBaseInfo {
        let object = try await requestJSON(
            path: "/newservice/site/user/baseinfo",
            route: route,
            cookieHeader: cookieHeader,
            onCookiesRefreshed: onCookiesRefreshed
        )
        return try Self.parseBaseInfo(object["d"])
    }

    private static let authErrorCodes: Set<String> = [
        "401", "403", "UN_AUTH", "AUTH_ERROR", "SITE_AUTH_ERROR",
        "NOT_LOGIN", "NO_LOGIN", "UNAUTHORIZED", "LOGIN_REQUIRED"
    ]
    private static let matterRefererPath = "newservice/fe/taskCenter/matterApplication?app_id=177"

    func checkAppEligible(
        route: CampusEntryRoute,
        cookieHeader: String,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> (eligible: Bool, message: String) {
        let object = try await requestJSON(
            path: "/newservice/site/app/app-check", route: route, cookieHeader: cookieHeader,
            query: [URLQueryItem(name: "app_id", value: "177")],
            refererPath: Self.matterRefererPath, requireOK: false,
            onCookiesRefreshed: onCookiesRefreshed
        )
        let errorCode = Self.string(object["e"])?.uppercased() ?? ""
        if Self.authErrorCodes.contains(errorCode) {
            throw CampusEntryError.authenticationRequired
        }
        let payload = object["d"] as? [String: Any] ?? [:]
        let message = Self.extractErrorDetail(from: object)
        if errorCode != "OK" { return (false, message) }
        let value = payload["is_apply"] ?? payload["eligible"] ?? payload["check"] ?? payload["status"] ?? payload["result"] ?? object["d"]
        if let bool = value as? Bool { return (bool, message) }
        if let text = Self.string(value)?.lowercased(), ["0", "1", "true", "false"].contains(text) {
            return (["1", "true"].contains(text), message)
        }
        return (true, message)
    }

    func fetchStartDepartment(
        route: CampusEntryRoute,
        cookieHeader: String,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> (id: Int, name: String) {
        let object = try await requestJSON(
            path: "/newservice/site/user/get-start-department", route: route, cookieHeader: cookieHeader,
            query: [URLQueryItem(name: "app_id", value: "177")],
            refererPath: Self.matterRefererPath,
            onCookiesRefreshed: onCookiesRefreshed
        )
        let container = Self.container(object["d"])
        let dict = container as? [String: Any]
        let list = (container as? [[String: Any]])
            ?? (dict?["list"] as? [[String: Any]])
            ?? (dict?["data"] as? [[String: Any]])
            ?? (dict?["rows"] as? [[String: Any]])
        let department = (dict?["department"] as? [String: Any])
            ?? list?.first
            ?? dict
        guard let department = department,
              let id = Self.integer(
                department["id"] ?? department["department_id"] ?? department["depart_id"] ?? department["dept_id"]
              ) else {
            throw CampusEntryError.invalidResponse(detail: "部门信息缺少编号")
        }
        let name = Self.string(department["name"] ?? department["department_name"] ?? department["depart_name"]) ?? ""
        return (id, name)
    }

    func fetchStartData(
        route: CampusEntryRoute,
        cookieHeader: String,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> CampusEntryStartData {
        let department = try await fetchStartDepartment(route: route, cookieHeader: cookieHeader, onCookiesRefreshed: onCookiesRefreshed)
        let object = try await requestJSON(
            path: "/newservice/site/form/start-data", route: route, cookieHeader: cookieHeader,
            query: [URLQueryItem(name: "app_id", value: "177"), URLQueryItem(name: "department_id", value: String(department.id))],
            refererPath: Self.matterRefererPath,
            onCookiesRefreshed: onCookiesRefreshed
        )
        guard let payload = Self.container(object["d"]) else {
            throw CampusEntryError.invalidResponse(detail: "start-data")
        }
        let payloadDict = payload as? [String: Any] ?? [:]
        // Strip form_auth before generic fallback lookups so permission codes ("sn"/"qy") never shadow real values or options.
        let sanitizedPayload: Any = {
            guard var dict = payload as? [String: Any] else { return payload }
            dict.removeValue(forKey: "form_auth")
            return dict
        }()
        let forms = (Self.container(payloadDict["forms"]) as? [[String: Any]]) ?? []
        let primaryForm = forms.first ?? (Self.container(payloadDict["form"]) as? [String: Any])
        let formID = Self.string(primaryForm?["id"])
            ?? Self.string(Self.find("formId", in: sanitizedPayload) ?? Self.find("form_id", in: sanitizedPayload))
            ?? "260"
        let resolvedFormID = formID.isEmpty ? "260" : formID

        let formDataRoot = Self.container(payloadDict["form_data"]) as? [String: Any]
        let prefillSource: Any
        if let scopedFormData = formDataRoot?[resolvedFormID] {
            prefillSource = scopedFormData
        } else if let formDataRoot {
            prefillSource = formDataRoot
        } else {
            prefillSource = sanitizedPayload
        }

        let primaryConfig = Self.container(primaryForm?["config"]) as? [String: Any]
        let outerPlugins = Self.container(primaryConfig?["plugins"]) as? [String: Any]
        let pluginSource: Any
        if let innerPlugins = Self.container(outerPlugins?["plugins"]) {
            pluginSource = innerPlugins
        } else if let outerPlugins {
            pluginSource = outerPlugins
        } else if let primaryForm {
            pluginSource = primaryForm
        } else {
            pluginSource = sanitizedPayload
        }

        return CampusEntryStartData(
            formId: resolvedFormID, departmentId: department.id, departmentName: department.name,
            name: Self.prefill("User_5", in: prefillSource), idCardType: Self.prefill("User_46", in: prefillSource),
            idCard: Self.prefill("User_7", in: prefillSource), mobile: Self.prefill("User_12", in: prefillSource),
            genderOptions: try Self.options("Radio_10", in: pluginSource, fallback: CampusEntryFormOption.fallbackGenderOptions),
            campusOptions: try Self.options("Checkbox_15", in: pluginSource, fallback: CampusEntryFormOption.fallbackCampusOptions)
        )
    }

    static func buildFormDataJSON(
        startData: CampusEntryStartData, profile: CampusEntryProfile, campus: CampusLocation,
        startDate: Date, endDate: Date
    ) throws -> String {
        try buildFormDataJSON(
            startData: startData, profile: profile, campuses: [campus],
            startDate: startDate, endDate: endDate
        )
    }

    static func buildFormDataJSON(
        startData: CampusEntryStartData, profile: CampusEntryProfile, campuses: [CampusLocation],
        startDate: Date, endDate: Date
    ) throws -> String {
        func preferred(_ value: String, _ fallback: String) -> String {
            return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : value
        }
        let name = preferred(profile.name, startData.name)
        let idCard = preferred(profile.idCard, startData.idCard)
        let mobile = preferred(profile.mobile, startData.mobile)
        let normalizedCampuses = CampusLocation.normalized(campuses)
        let matchedLocations = normalizedCampuses.compactMap { loc in
            startData.campusOptions.first(where: { $0.value == loc.formValue })
        }
        guard [name, idCard, mobile].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              !startData.formId.isEmpty,
              let gender = startData.genderOptions.first(where: { $0.value == profile.genderValue }),
              !matchedLocations.isEmpty,
              matchedLocations.count == normalizedCampuses.count else {
            throw CampusEntryError.invalidProfile
        }
        let startSec = floor(startDate.timeIntervalSince1970)
        let endSec = floor(endDate.timeIntervalSince1970)
        guard startSec.isFinite, endSec.isFinite, startSec >= 1_000_000_000,
              endSec <= 9_999_999_999, endSec > startSec else { throw CampusEntryError.invalidDateRange }
        let start = Int64(startSec) * 1000
        let end = Int64(endSec) * 1000
        let fields: [String: Any] = [
            "User_5": name, "User_46": preferred(profile.idCardType, startData.idCardType),
            "User_7": idCard, "Radio_10": try gender.selectedJSON(), "User_12": mobile,
            "Checkbox_15": try matchedLocations.map { try $0.selectedJSON() }, "Input_13": profile.licensePlate,
            "Input_17": profile.reason, "CalendarRange_20": [start, end],
            "RepeatTable_22": [Any]()
        ]
        let data = try JSONSerialization.data(withJSONObject: [startData.formId: fields], options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw CampusEntryError.invalidResponse(detail: "表单序列化失败")
        }
        return json
    }

    static func buildMultipartBody(fields: [(String, String)], boundary: String) -> Data {
        var body = Data()
        for (name, value) in fields {
            let escaped = name.replacingOccurrences(of: "\r", with: "%0D")
                .replacingOccurrences(of: "\n", with: "%0A").replacingOccurrences(of: "\"", with: "%22")
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(escaped)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    func submitApplication(
        profile: CampusEntryProfile, campus: CampusLocation, route: CampusEntryRoute, cookieHeader: String,
        now: Date = Date(), durationHours: Int = 24,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> String {
        try await submitApplication(
            profile: profile, campuses: [campus], route: route, cookieHeader: cookieHeader,
            now: now, durationHours: durationHours, onCookiesRefreshed: onCookiesRefreshed
        )
    }

    func submitApplication(
        profile: CampusEntryProfile, campuses: [CampusLocation], route: CampusEntryRoute, cookieHeader: String,
        now: Date = Date(), durationHours: Int = 24,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> String {
        guard durationHours > 0 else { throw CampusEntryError.invalidDateRange }
        var activeCookie = WebVPNClient.normalizeCookieHeader(cookieHeader)
        let handleRefreshed: (String) -> Void = { merged in
            activeCookie = merged
            onCookiesRefreshed?(merged)
        }
        let eligibility = try await checkAppEligible(route: route, cookieHeader: activeCookie, onCookiesRefreshed: handleRefreshed)
        guard eligibility.eligible else {
            let detail = eligibility.message.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CampusEntryError.applicationUnavailable(detail: detail.isEmpty ? nil : detail)
        }
        let startData = try await fetchStartData(route: route, cookieHeader: activeCookie, onCookiesRefreshed: handleRefreshed)
        let formData = try Self.buildFormDataJSON(
            startData: startData, profile: profile, campuses: campuses, startDate: now,
            endDate: now.addingTimeInterval(Double(durationHours) * 3600)
        )
        let saved = try await requestJSON(
            path: "/newservice/site/app/save", route: route, cookieHeader: activeCookie,
            fields: [("app_id", "177"), ("department_id", String(startData.departmentId)), ("form_data", formData), ("load_id[]", "0")],
            refererPath: Self.matterRefererPath,
            onCookiesRefreshed: handleRefreshed
        )
        guard let sessId = Self.extractSessionId(from: saved["d"]), !sessId.isEmpty else {
            throw CampusEntryError.invalidResponse(detail: "保存申请未返回编号")
        }
        do {
            _ = try await requestJSON(
                path: "/newservice/site/app/start", route: route, cookieHeader: activeCookie,
                fields: [("sess_id", sessId), ("data", "{}")],
                refererPath: Self.matterRefererPath,
                onCookiesRefreshed: handleRefreshed
            )
        } catch let error as CampusEntryError {
            switch error {
            case .transport, .invalidResponse: throw CampusEntryError.submissionUnknown(sessionId: sessId)
            default: throw error
            }
        } catch {
            throw CampusEntryError.submissionUnknown(sessionId: sessId)
        }
        return sessId
    }

    func fetchCampusEntrySessions(route: CampusEntryRoute, cookieHeader: String) async throws -> [WorkflowLaunchSummary] {
        let object = try await requestJSON(
            path: "/newservice/site/session/list", route: route, cookieHeader: cookieHeader,
            query: [URLQueryItem(name: "app_id", value: "177"), URLQueryItem(name: "status", value: "0")],
            refererPath: Self.matterRefererPath
        )
        if object["d"] == nil || object["d"] is NSNull {
            return []
        }
        let container = Self.container(object["d"])
        let payload = container as? [String: Any]
        let rows: [[String: Any]]
        if let list = (payload?["list"] as? [[String: Any]]) ?? (container as? [[String: Any]]) {
            rows = list
        } else if let payload,
                  payload["list"] == nil || payload["list"] is NSNull {
            return []
        } else {
            throw CampusEntryError.invalidResponse(detail: "session/list")
        }
        return rows.compactMap { row in
            let app = row["app"] as? [String: Any] ?? [:]
            let appNameObj = app["name"] as? [String: Any]
            guard let id = Self.integer(row["id"]) else { return nil }
            let appId = Self.integer(row["appId"] ?? row["app_id"] ?? app["id"]) ?? 177
            let appName = Self.string(appNameObj?["zh"] ?? app["name"] ?? row["appName"] ?? row["app_name"]) ?? "来访人员自助预约入校申请"
            let currNodes = Self.string(row["curr_nodes"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let statusFallback = Self.integer(row["status"]) == 4 ? "已完成" : (Self.string(row["status"]) ?? "")
            return WorkflowLaunchSummary(
                id: id, appId: appId, appName: appName,
                created: Self.string(row["created"] ?? row["created_at"]) ?? "",
                statusText: currNodes.isEmpty ? statusFallback : currNodes
            )
        }
    }

    func fetchMyLaunches(route: CampusEntryRoute, cookieHeader: String) async throws -> [WorkflowLaunchSummary] {
        let object = try await requestJSON(path: "/newservice/site/officeFlow/myLaunch", route: route, cookieHeader: cookieHeader)
        if object["d"] == nil || object["d"] is NSNull {
            return []
        }
        let container = Self.container(object["d"])
        let payload = container as? [String: Any]
        let rows: [[String: Any]]
        if let list = (container as? [[String: Any]])
            ?? (payload?["list"] as? [[String: Any]])
            ?? (payload?["data"] as? [[String: Any]])
            ?? (payload?["rows"] as? [[String: Any]]) {
            rows = list
        } else if let payload,
                  payload["list"] == nil || payload["list"] is NSNull,
                  payload["data"] == nil || payload["data"] is NSNull,
                  payload["rows"] == nil || payload["rows"] is NSNull {
            return []
        } else {
            throw CampusEntryError.invalidResponse(detail: "myLaunch")
        }
        return rows.compactMap { row in
            let app = row["app"] as? [String: Any] ?? [:]
            guard let id = Self.integer(row["id"]),
                  let appId = Self.integer(row["appId"] ?? row["app_id"] ?? app["id"]) else {
                return nil
            }
            return WorkflowLaunchSummary(
                id: id, appId: appId, appName: Self.string(row["appName"] ?? row["app_name"] ?? app["name"]) ?? "",
                created: Self.string(row["created"] ?? row["created_at"]) ?? "",
                statusText: Self.string(row["statusText"] ?? row["status_text"] ?? row["status_name"] ?? row["status"]) ?? ""
            )
        }
    }

    /// Triggers `workflow.bucm.edu.cn` CAS SSO (`/site/login/cas-login`) using the active WebVPN session
    /// so Wengine binds the backend `eai-sess` cookie without requiring separate visitor WeChat QR login.
    func bootstrapCASLogin(cookieHeader: String, route: CampusEntryRoute = .webVPN) async throws -> String {
        let normalized = WebVPNClient.normalizeCookieHeader(cookieHeader)
        guard !normalized.isEmpty else { throw CampusEntryError.authenticationRequired }
        let viaWebVPN = route == .webVPN
        let base = Self.baseURL(route)
        var components = URLComponents(url: base.appendingPathComponent("site/login/cas-login"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "redirect_url", value: "https://workflow.bucm.edu.cn/newservice/fe/site/m_portalHome")
        ]
        guard var currentURL = components?.url else {
            throw CampusEntryError.invalidResponse(detail: "cas-login")
        }

        let cookieHost = viaWebVPN ? "webvpn.bucm.edu.cn" : WebVPNTargetHost.workflow.rawValue
        var currentCookie = normalized
        var previousReferer = base.absoluteString

        var completedSSO = false
        for _ in 0..<8 {
            try Task.checkCancellation()
            var request = URLRequest(url: currentURL)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            request.setValue(previousReferer, forHTTPHeaderField: "Referer")
            request.httpShouldHandleCookies = false
            if currentURL.host?.lowercased() == cookieHost, !currentCookie.isEmpty {
                request.setValue(currentCookie, forHTTPHeaderField: "Cookie")
            }

            let urlResponse: URLResponse
            do {
                (_, urlResponse) = try await session.data(for: request)
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                throw CampusEntryError.transport
            }

            guard let response = urlResponse as? HTTPURLResponse else {
                throw CampusEntryError.invalidResponse(detail: "cas-login")
            }

            if let responseURL = response.url, responseURL.host?.lowercased() == cookieHost {
                let setCookieHeaders = WebVPNClient.extractSetCookieHeaders(from: response)
                if !setCookieHeaders.isEmpty {
                    currentCookie = WebVPNClient.mergeCookies(
                        existing: currentCookie,
                        setCookieHeaders: setCookieHeaders
                    )
                }
            }

            guard (300..<400).contains(response.statusCode) else {
                guard (200..<300).contains(response.statusCode) else {
                    throw CampusEntryError.authenticationRequired
                }
                let finalPath = (response.url ?? currentURL).path.lowercased()
                if finalPath.contains("/login") || finalPath.contains("/cas/") {
                    throw CampusEntryError.authenticationRequired
                }
                completedSSO = true
                break
            }
            guard let location = response.value(forHTTPHeaderField: "Location")?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !location.isEmpty,
                  let nextURL = Self.resolveSSOTargetURL(location, relativeTo: currentURL, viaWebVPN: viaWebVPN) else {
                throw CampusEntryError.authenticationRequired
            }
            previousReferer = currentURL.absoluteString
            currentURL = nextURL
        }

        guard completedSSO else {
            throw CampusEntryError.authenticationRequired
        }
        return currentCookie.isEmpty ? normalized : currentCookie
    }

    static func resolveSSOTargetURL(_ raw: String, relativeTo baseURL: URL, viaWebVPN: Bool) -> URL? {
        guard let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
              url.user == nil,
              url.password == nil,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if viaWebVPN {
            if host == "webvpn.bucm.edu.cn" {
                guard scheme == "https", url.port == nil || url.port == 443 else { return nil }
                return url
            }
            guard host.hasSuffix(".bucm.edu.cn"),
                  scheme == "http" || scheme == "https" else {
                return nil
            }
            let path = url.path.isEmpty ? "/" : url.path
            return WebVPNURLRewriter.proxyURL(
                scheme: scheme,
                host: host,
                port: url.port,
                path: path,
                query: url.query
            )
        } else {
            guard scheme == "https",
                  host.hasSuffix(".bucm.edu.cn"),
                  url.port == nil || url.port == 443 else {
                return nil
            }
            return url
        }
    }

    private static func baseURL(_ route: CampusEntryRoute) -> URL {
        return WebVPNURLRewriter.targetBaseURL(for: .workflow, viaWebVPN: route == .webVPN)
    }

    private func requestData(
        path: String, route: CampusEntryRoute, cookieHeader: String? = nil,
        query: [URLQueryItem] = [], fields: [(String, String)]? = nil,
        refererPath: String = "newservice/fe/site/m_portalHome", using transport: URLSession? = nil,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> Data {
        let base = Self.baseURL(route)
        var components = URLComponents(url: base.appendingPathComponent(String(path.drop(while: { $0 == "/" }))), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else {
            throw CampusEntryError.invalidResponse(detail: Self.endpointLabel(path))
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        let baseString = base.absoluteString.hasSuffix("/") ? base.absoluteString : base.absoluteString + "/"
        let cleanRefererPath = refererPath.hasPrefix("/") ? String(refererPath.dropFirst()) : refererPath
        request.setValue(baseString + cleanRefererPath, forHTTPHeaderField: "Referer")
        var normalizedCookie: String?
        if let cookieHeader = cookieHeader {
            let normalized = WebVPNClient.normalizeCookieHeader(cookieHeader)
            guard !normalized.isEmpty else { throw CampusEntryError.authenticationRequired }
            normalizedCookie = normalized
            request.httpShouldHandleCookies = false
            request.setValue(normalized, forHTTPHeaderField: "Cookie")
        }
        if let fields = fields {
            let boundary = "CampusEntry-" + UUID().uuidString
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            var origin = URLComponents(url: base, resolvingAgainstBaseURL: false)
            origin?.path = ""
            origin?.query = nil
            request.setValue(origin?.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")), forHTTPHeaderField: "Origin")
            request.httpBody = Self.buildMultipartBody(fields: fields, boundary: boundary)
        }
        let result: (Data, URLResponse)
        do {
            result = try await (transport ?? session).data(for: request)
        } catch {
            throw CampusEntryError.transport
        }
        guard let response = result.1 as? HTTPURLResponse else {
            throw CampusEntryError.invalidResponse(detail: Self.endpointLabel(path))
        }
        if let normalizedCookie,
           let onCookiesRefreshed,
           let responseHost = response.url?.host?.lowercased(),
           responseHost == base.host?.lowercased() {
            let setCookieHeaders = WebVPNClient.extractSetCookieHeaders(from: response)
            if !setCookieHeaders.isEmpty {
                let merged = WebVPNClient.mergeCookies(existing: normalizedCookie, setCookieHeaders: setCookieHeaders)
                if !merged.isEmpty, merged != normalizedCookie {
                    onCookiesRefreshed(merged)
                }
            }
        }
        if response.statusCode == 401 || response.statusCode == 403 { throw CampusEntryError.authenticationRequired }
        if let finalURL = response.url,
           finalURL.host != base.host || finalURL.path.lowercased().contains("/login") || finalURL.path.contains("/cas/") {
            throw CampusEntryError.authenticationRequired
        }
        if (300..<400).contains(response.statusCode),
           let location = response.value(forHTTPHeaderField: "Location"),
           location.lowercased().contains("login") || location.contains("/cas/") {
            throw CampusEntryError.authenticationRequired
        }
        guard (200..<300).contains(response.statusCode) else {
            throw CampusEntryError.invalidResponse(detail: "\(Self.endpointLabel(path)) HTTP \(response.statusCode)")
        }
        return result.0
    }

    private func requestJSON(
        path: String, route: CampusEntryRoute, cookieHeader: String? = nil,
        query: [URLQueryItem] = [], fields: [(String, String)]? = nil,
        refererPath: String = "newservice/fe/site/m_portalHome",
        using transport: URLSession? = nil, requireOK: Bool = true,
        onCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> [String: Any] {
        let label = Self.endpointLabel(path)
        let method = fields == nil ? "GET" : "POST"
        let startedAt = Date()
        let data = try await requestData(
            path: path, route: route, cookieHeader: cookieHeader, query: query,
            fields: fields, refererPath: refererPath, using: transport,
            onCookiesRefreshed: onCookiesRefreshed
        )
        let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let snippet = String(decoding: data.prefix(80), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            DebugLog.error("ENTRY", "\(method) \(route.rawValue) \(label) \(elapsedMs)ms 非JSON")
            if snippet.lowercased().contains("<html") || snippet.lowercased().contains("<!doctype") {
                throw CampusEntryError.invalidResponse(detail: "\(label) 返回网页")
            }
            throw CampusEntryError.invalidResponse(detail: "\(label) 非 JSON")
        }
        guard let error = Self.string(object["e"]) else {
            DebugLog.error("ENTRY", "\(method) \(route.rawValue) \(label) \(elapsedMs)ms 缺少e keys=\(object.keys.sorted().joined(separator: ","))")
            let summary = Self.extractErrorDetail(from: object)
            let normalizedSummary = summary.lowercased()
            if normalizedSummary.contains("会话已经过期") || normalizedSummary.contains("请重新登录") {
                throw CampusEntryError.authenticationRequired
            }
            if let altCode = Self.string(object["code"] ?? object["errno"] ?? object["status"])?.uppercased(),
               Self.authErrorCodes.contains(altCode) {
                throw CampusEntryError.authenticationRequired
            }
            if !summary.isEmpty {
                throw CampusEntryError.invalidResponse(detail: "\(label)：\(summary)")
            }
            throw CampusEntryError.invalidResponse(detail: "\(label) 缺少状态码")
        }
        if error != "OK" {
            let code = error.uppercased()
            let detail = Self.extractErrorDetail(from: object)
            DebugLog.warn("ENTRY", "\(method) \(route.rawValue) \(label) \(elapsedMs)ms e=\(error) detail=\(detail)")
            if Self.authErrorCodes.contains(code) {
                throw CampusEntryError.authenticationRequired
            }
            if requireOK {
                throw CampusEntryError.applicationUnavailable(detail: detail.isEmpty ? nil : detail)
            }
        } else {
            DebugLog.info("ENTRY", "\(method) \(route.rawValue) \(label) \(elapsedMs)ms e=OK")
        }
        return object
    }

    private static func extractErrorDetail(from object: [String: Any]) -> String {
        let code = string(object["e"])?.uppercased() ?? ""
        if code == "UN_VERIFIED" {
            return "访客账号尚未完善实名信息，请先在官方入校平台完善资料"
        }
        if code == "FORM_VALIDATE_ERROR", let items = object["d"] as? [[String: Any]] {
            let fieldLabels: [String: String] = [
                "User_5": "姓名", "User_46": "证件类型", "User_7": "证件号",
                "Radio_10": "性别", "User_12": "手机号", "Checkbox_15": "进入校区",
                "Input_13": "车牌号", "Input_17": "入校事由", "CalendarRange_20": "入校离校时间"
            ]
            let typeLabels: [String: String] = [
                "ABNORMAL_CLOCK_TIME": "打卡时间异常",
                "SENSETIVE_KEYWORD": "含有敏感词汇",
                "MOBILE_DOES_NOT_MATCH": "手机号与账号绑定手机号不一致",
                "FORM_COMPONENT_REQUIRED": "必填项未填"
            ]
            let parts = items.compactMap { item -> String? in
                let key = string(item["key"]) ?? ""
                let label = fieldLabels[key] ?? key
                let type = string(item["type"]) ?? ""
                let rawMsg = string(item["message"] ?? item["msg"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let reason = rawMsg.isEmpty ? (typeLabels[type] ?? "") : rawMsg
                if !label.isEmpty && !reason.isEmpty { return "\(label)：\(reason)" }
                if !reason.isEmpty { return reason }
                return label.isEmpty ? nil : label
            }
            if !parts.isEmpty {
                return parts.joined(separator: "；")
            }
        }
        let payload = object["d"] as? [String: Any] ?? [:]
        for candidate in [payload["msg"], payload["message"], object["m"], object["message"], object["msg"]] {
            if let text = string(candidate)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return code.isEmpty || code == "OK" ? "" : code
    }

    private static func parseBaseInfo(_ value: Any?) throws -> CampusEntryBaseInfo {
        guard let payload = container(value) as? [String: Any] else {
            throw CampusEntryError.invalidResponse(detail: "baseinfo")
        }
        let user = payload["user"] as? [String: Any] ?? payload
        let isOutschool = string(user["identity_type"])?.lowercased() == "outschool"
        let idCardFallback = isOutschool ? (user["number"] ?? user["username"]) : nil
        return CampusEntryBaseInfo(
            name: string(user["name"] ?? user["realname"] ?? user["User_5"]) ?? "",
            idCardType: string(user["id_card_type"] ?? user["idCardType"] ?? user["idcard_type"] ?? user["User_46"]) ?? "",
            idCard: string(user["id_card"] ?? user["idCard"] ?? user["idcard"] ?? user["User_7"] ?? idCardFallback) ?? "",
            mobile: string(user["mobile"] ?? user["users__mobile"] ?? user["phone"] ?? user["User_12"]) ?? ""
        )
    }

    private static func string(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func integer(_ value: Any?) -> Int? {
        return string(value).flatMap(Int.init)
    }

    private static func container(_ value: Any?) -> Any? {
        if value is [String: Any] || value is [Any] { return value }
        guard let text = value as? String, let data = text.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data),
              decoded is [String: Any] || decoded is [Any] else { return nil }
        return decoded
    }

    // Form definitions and prefill may be nested or JSON-encoded by the platform.
    private static func find(_ key: String, in value: Any, depth: Int = 0) -> Any? {
        guard depth < 24 else { return nil }
        if let object = value as? [String: Any] {
            if let direct = object[key] { return direct }
            if ["id", "_id", "key", "field", "name"].contains(where: { string(object[$0]) == key }) { return object }
            for childKey in object.keys.sorted() {
                if let child = container(object[childKey]), let found = find(key, in: child, depth: depth + 1) { return found }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = find(key, in: child, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    private static func prefill(_ key: String, in payload: Any) -> String {
        guard let field = find(key, in: payload) else { return "" }
        if let text = string(field) { return text }
        let object = field as? [String: Any] ?? [:]
        return string(object["value"] ?? object["defaultValue"] ?? object["default_value"]) ?? ""
    }

    private static func endpointLabel(_ path: String) -> String {
        let last = path.split(separator: "/").last.map(String.init) ?? path
        return last.isEmpty ? "接口" : last
    }

    private static func extractSessionId(from raw: Any?) -> String? {
        if let text = string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        guard let payload = container(raw) as? [String: Any] else { return nil }
        for candidate in [payload["id"], payload["sess_id"], payload["session_id"], payload["sessionId"]] {
            if let text = string(candidate)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        if let nested = payload["session"] as? [String: Any] {
            for candidate in [nested["id"], nested["sess_id"], nested["session_id"], nested["sessionId"]] {
                if let text = string(candidate)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    private static func options(_ key: String, in payload: Any, fallback: [CampusEntryFormOption]) throws -> [CampusEntryFormOption] {
        guard let field = find(key, in: payload) else { return fallback }
        let object = container(field) as? [String: Any] ?? [:]
        let values = (container(field) as? [[String: Any]])
            ?? (container(find("options", in: object)) as? [[String: Any]])
            ?? (container(find("items", in: object)) as? [[String: Any]])
        guard let values = values, !values.isEmpty else { return fallback }
        let parsed = values.compactMap { try? CampusEntryFormOption(json: $0) }
        return parsed.isEmpty ? fallback : parsed
    }

    private func locked<T>(_ action: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return action()
    }

    // Called while holding lock, including before reserving capacity for a start request.
    private func removeExpiredLogins() {
        let expired = pending.filter { $0.value.qr.expiresAt <= Date() }.map { $0.key }
        for id in expired { pending.removeValue(forKey: id)?.session.invalidateAndCancel() }
    }

    private func isActive(_ login: PendingLogin) -> Bool {
        return locked { pending[login.qr.sessionId]?.session === login.session && login.qr.expiresAt > Date() }
    }
}

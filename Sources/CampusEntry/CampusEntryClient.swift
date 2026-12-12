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
        guard let cookies = configuration.httpCookieStorage else { throw CampusEntryError.invalidResponse }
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
                  qrURL.host != nil else { throw CampusEntryError.invalidResponse }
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
                  let status = Self.integer(payload["status"]) else { throw CampusEntryError.invalidResponse }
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
            let stored = (login.cookies.cookies(for: portal) ?? []) + (login.cookies.cookies(for: api) ?? [])
            let header = WebVPNClient.normalizeCookieHeader(stored.filter {
                $0.expiresDate.map { $0 > Date() } ?? true
            }.sorted { $0.path.count < $1.path.count }.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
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

    func fetchBaseInfo(route: CampusEntryRoute, cookieHeader: String) async throws -> CampusEntryBaseInfo {
        let object = try await requestJSON(path: "/newservice/site/user/baseinfo", route: route, cookieHeader: cookieHeader)
        return try Self.parseBaseInfo(object["d"])
    }

    func checkAppEligible(route: CampusEntryRoute, cookieHeader: String) async throws -> (eligible: Bool, message: String) {
        let object = try await requestJSON(
            path: "/newservice/site/app/app-check", route: route, cookieHeader: cookieHeader,
            query: [URLQueryItem(name: "app_id", value: "177")], requireOK: false
        )
        let payload = object["d"] as? [String: Any] ?? [:]
        let message = Self.string(payload["message"] ?? payload["msg"] ?? object["m"] ?? object["message"] ?? object["msg"]) ?? ""
        if Self.string(object["e"]) != "OK" { return (false, message) }
        let value = payload["is_apply"] ?? payload["eligible"] ?? payload["check"] ?? payload["status"] ?? payload["result"] ?? object["d"]
        if let bool = value as? Bool { return (bool, message) }
        if let text = Self.string(value)?.lowercased(), ["0", "1", "true", "false"].contains(text) {
            return (["1", "true"].contains(text), message)
        }
        return (true, message)
    }

    func fetchStartDepartment(route: CampusEntryRoute, cookieHeader: String) async throws -> (id: Int, name: String) {
        let object = try await requestJSON(
            path: "/newservice/site/user/get-start-department", route: route, cookieHeader: cookieHeader,
            query: [URLQueryItem(name: "app_id", value: "177")]
        )
        let payload = (object["d"] as? [String: Any]) ?? (object["d"] as? [[String: Any]])?.first
        guard let department = payload, let id = Self.integer(department["id"] ?? department["department_id"]) else {
            throw CampusEntryError.invalidResponse
        }
        return (id, Self.string(department["name"] ?? department["department_name"]) ?? "")
    }

    func fetchStartData(route: CampusEntryRoute, cookieHeader: String) async throws -> CampusEntryStartData {
        let department = try await fetchStartDepartment(route: route, cookieHeader: cookieHeader)
        let object = try await requestJSON(
            path: "/newservice/site/form/start-data", route: route, cookieHeader: cookieHeader,
            query: [URLQueryItem(name: "app_id", value: "177"), URLQueryItem(name: "department_id", value: String(department.id))]
        )
        guard let payload = Self.container(object["d"]) else { throw CampusEntryError.invalidResponse }
        let form = Self.find("form", in: payload)
        let formID = Self.string(Self.find("formId", in: payload) ?? Self.find("form_id", in: payload))
            ?? Self.string((form as? [String: Any])?["id"]) ?? "260"
        return CampusEntryStartData(
            formId: formID.isEmpty ? "260" : formID, departmentId: department.id, departmentName: department.name,
            name: Self.prefill("User_5", in: payload), idCardType: Self.prefill("User_46", in: payload),
            idCard: Self.prefill("User_7", in: payload), mobile: Self.prefill("User_12", in: payload),
            genderOptions: try Self.options("Radio_10", in: payload, fallback: CampusEntryFormOption.fallbackGenderOptions),
            campusOptions: try Self.options("Checkbox_15", in: payload, fallback: CampusEntryFormOption.fallbackCampusOptions)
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
        let start = floor(startDate.timeIntervalSince1970 * 1000)
        let end = floor(endDate.timeIntervalSince1970 * 1000)
        guard start.isFinite, end.isFinite, start >= 1_000_000_000_000,
              end <= 9_999_999_999_999, end > start else { throw CampusEntryError.invalidDateRange }
        let fields: [String: Any] = [
            "User_5": name, "User_46": preferred(profile.idCardType, startData.idCardType),
            "User_7": idCard, "Radio_10": try gender.selectedJSON(), "User_12": mobile,
            "Checkbox_15": try matchedLocations.map { try $0.selectedJSON() }, "Input_13": profile.licensePlate,
            "Input_17": profile.reason, "CalendarRange_20": [Int64(start), Int64(end)],
            "RepeatTable_22": [Any]()
        ]
        let data = try JSONSerialization.data(withJSONObject: [startData.formId: fields], options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else { throw CampusEntryError.invalidResponse }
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
        now: Date = Date(), durationHours: Int = 24
    ) async throws -> String {
        try await submitApplication(
            profile: profile, campuses: [campus], route: route, cookieHeader: cookieHeader,
            now: now, durationHours: durationHours
        )
    }

    func submitApplication(
        profile: CampusEntryProfile, campuses: [CampusLocation], route: CampusEntryRoute, cookieHeader: String,
        now: Date = Date(), durationHours: Int = 24
    ) async throws -> String {
        guard durationHours > 0 else { throw CampusEntryError.invalidDateRange }
        let eligibility = try await checkAppEligible(route: route, cookieHeader: cookieHeader)
        guard eligibility.eligible else { throw CampusEntryError.applicationUnavailable }
        let startData = try await fetchStartData(route: route, cookieHeader: cookieHeader)
        let formData = try Self.buildFormDataJSON(
            startData: startData, profile: profile, campuses: campuses, startDate: now,
            endDate: now.addingTimeInterval(Double(durationHours) * 3600)
        )
        let saved = try await requestJSON(
            path: "/newservice/site/app/save", route: route, cookieHeader: cookieHeader,
            fields: [("app_id", "177"), ("department_id", String(startData.departmentId)), ("form_data", formData), ("load_id[]", "0")]
        )
        guard let payload = saved["d"] as? [String: Any], let sessId = Self.string(payload["id"]), !sessId.isEmpty else {
            throw CampusEntryError.invalidResponse
        }
        do {
            _ = try await requestJSON(
                path: "/newservice/site/app/start", route: route, cookieHeader: cookieHeader,
                fields: [("sess_id", sessId), ("data", "{}")]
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

    func fetchMyLaunches(route: CampusEntryRoute, cookieHeader: String) async throws -> [WorkflowLaunchSummary] {
        let object = try await requestJSON(path: "/newservice/site/officeFlow/myLaunch", route: route, cookieHeader: cookieHeader)
        let payload = object["d"] as? [String: Any]
        guard let rows = (object["d"] as? [[String: Any]]) ?? (payload?["list"] as? [[String: Any]])
            ?? (payload?["data"] as? [[String: Any]]) ?? (payload?["rows"] as? [[String: Any]]) else {
            throw CampusEntryError.invalidResponse
        }
        return try rows.map { row in
            let app = row["app"] as? [String: Any] ?? [:]
            guard let id = Self.integer(row["id"]),
                  let appId = Self.integer(row["appId"] ?? row["app_id"] ?? app["id"]) else {
                throw CampusEntryError.invalidResponse
            }
            return WorkflowLaunchSummary(
                id: id, appId: appId, appName: Self.string(row["appName"] ?? row["app_name"] ?? app["name"]) ?? "",
                created: Self.string(row["created"] ?? row["created_at"]) ?? "",
                statusText: Self.string(row["statusText"] ?? row["status_text"] ?? row["status_name"] ?? row["status"]) ?? ""
            )
        }
    }

    private static func baseURL(_ route: CampusEntryRoute) -> URL {
        return WebVPNURLRewriter.targetBaseURL(for: .workflow, viaWebVPN: route == .webVPN)
    }

    private func requestData(
        path: String, route: CampusEntryRoute, cookieHeader: String? = nil,
        query: [URLQueryItem] = [], fields: [(String, String)]? = nil, using transport: URLSession? = nil
    ) async throws -> Data {
        let base = Self.baseURL(route)
        var components = URLComponents(url: base.appendingPathComponent(String(path.drop(while: { $0 == "/" }))), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw CampusEntryError.invalidResponse }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue(base.appendingPathComponent("newservice/fe/site/m_portalHome").absoluteString, forHTTPHeaderField: "Referer")
        if let cookieHeader = cookieHeader {
            let normalized = WebVPNClient.normalizeCookieHeader(cookieHeader)
            guard !normalized.isEmpty else { throw CampusEntryError.authenticationRequired }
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
        guard let response = result.1 as? HTTPURLResponse else { throw CampusEntryError.invalidResponse }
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
        guard (200..<300).contains(response.statusCode) else { throw CampusEntryError.invalidResponse }
        return result.0
    }

    private func requestJSON(
        path: String, route: CampusEntryRoute, cookieHeader: String? = nil,
        query: [URLQueryItem] = [], fields: [(String, String)]? = nil,
        using transport: URLSession? = nil, requireOK: Bool = true
    ) async throws -> [String: Any] {
        let data = try await requestData(path: path, route: route, cookieHeader: cookieHeader, query: query, fields: fields, using: transport)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = Self.string(object["e"]) else { throw CampusEntryError.invalidResponse }
        if error != "OK" {
            let code = error.uppercased()
            if ["401", "403", "NOT_LOGIN", "NO_LOGIN", "UNAUTHORIZED", "LOGIN_REQUIRED"].contains(code) {
                throw CampusEntryError.authenticationRequired
            }
            if requireOK { throw CampusEntryError.applicationUnavailable }
        }
        return object
    }

    private static func parseBaseInfo(_ value: Any?) throws -> CampusEntryBaseInfo {
        guard let payload = value as? [String: Any] else { throw CampusEntryError.invalidResponse }
        let user = payload["user"] as? [String: Any] ?? payload
        return CampusEntryBaseInfo(
            name: string(user["name"] ?? user["realname"] ?? user["User_5"]) ?? "",
            idCardType: string(user["id_card_type"] ?? user["idCardType"] ?? user["User_46"]) ?? "",
            idCard: string(user["id_card"] ?? user["idCard"] ?? user["User_7"]) ?? "",
            mobile: string(user["mobile"] ?? user["phone"] ?? user["User_12"]) ?? ""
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

    private static func options(_ key: String, in payload: Any, fallback: [CampusEntryFormOption]) throws -> [CampusEntryFormOption] {
        guard let field = find(key, in: payload) else { return fallback }
        let object = container(field) as? [String: Any] ?? [:]
        let values = (container(field) as? [[String: Any]])
            ?? (find("options", in: object) as? [[String: Any]])
            ?? (find("items", in: object) as? [[String: Any]])
        guard let values = values, !values.isEmpty else { return fallback }
        return try values.map { try CampusEntryFormOption(json: $0) }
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

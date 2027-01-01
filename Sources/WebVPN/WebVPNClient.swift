import Foundation

enum WebVPNError: Error, LocalizedError {
    case invalidURL
    case invalidResponse
    case httpStatus(Int)
    case missingCookies
    case invalidUserInfo
    case loginExpired

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "WebVPN 地址无效"
        case .invalidResponse: return "WebVPN 响应无效"
        case .httpStatus(let status): return "WebVPN 请求失败（HTTP \(status)）"
        case .missingCookies: return "WebVPN 登录凭据缺失"
        case .invalidUserInfo: return "WebVPN 用户信息无效"
        case .loginExpired: return "二维码已过期，请重新登录"
        }
    }
}

final class WebVPNClient {
    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        let followsRedirects: Bool

        init(followsRedirects: Bool) {
            self.followsRedirects = followsRedirects
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard followsRedirects,
                  let url = request.url,
                  url.scheme?.lowercased() == "https",
                  let host = url.host,
                  WebVPNClient.isTrustedWebVPNLoginHost(host) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private struct PendingLogin {
        let qr: QRSession
        let session: URLSession
        let cookies: HTTPCookieStorage
        var isPolling = false
    }

    private static let origin = URL(string: "https://webvpn.bucm.edu.cn/")!
    private let lock = NSLock()
    private var pending: [String: PendingLogin] = [:]

    init() {}

    deinit {
        for login in pending.values {
            login.session.invalidateAndCancel()
        }
    }

    func startQRLogin() async throws -> QRSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Ephemeral configurations own a private, memory-only cookie store.
        guard let cookies = configuration.httpCookieStorage else {
            throw WebVPNError.missingCookies
        }
        configuration.httpShouldSetCookies = true
        let session = URLSession(
            configuration: configuration,
            delegate: RedirectDelegate(followsRedirects: true),
            delegateQueue: nil
        )
        let uuid = UUID().uuidString.lowercased()
        let now = Date()
        let qr = QRSession(
            uuid: uuid,
            qrURL: "https://cas.bucm.edu.cn/cas/qyQrLogin?uuid=\(uuid)&service=https%3A%2F%2Fwebvpn.bucm.edu.cn%2Flogin%3Fcas_login%3Dtrue",
            createdAt: now,
            expiresAt: now.addingTimeInterval(180)
        )
        locked {
            removeExpiredLogins()
            if pending.count >= 4,
               let oldest = pending.values.min(by: { $0.qr.createdAt < $1.qr.createdAt }) {
                pending.removeValue(forKey: oldest.qr.id)?.session.invalidateAndCancel()
            }
            pending[qr.id] = PendingLogin(qr: qr, session: session, cookies: cookies)
        }
        do {
            let (_, response) = try await session.data(from: Self.origin.appendingPathComponent("login"))
            try Self.checkResponse(response)
            guard locked({ pending[qr.id] != nil && qr.expiresAt > Date() }) else {
                throw WebVPNError.loginExpired
            }
            try Task.checkCancellation()
            return qr
        } catch {
            cancelQRLogin(sessionId: qr.id)
            throw error
        }
    }

    func pollQRLogin(sessionId: String) async throws -> QRPollResult {
        let claimed: (PendingLogin?, Bool) = locked {
            removeExpiredLogins()
            guard var login = pending[sessionId] else { return (nil, false) }
            guard !login.isPolling else { return (login, false) }
            login.isPolling = true
            pending[sessionId] = login
            return (login, true)
        }
        guard let login = claimed.0 else { return .expired }
        guard claimed.1 else {
            return .pending(remainingSeconds: Self.remainingSeconds(login.qr))
        }
        defer {
            locked { pending[sessionId]?.isPolling = false }
        }
        guard let url = WebVPNURLRewriter.proxyURL(
            host: WebVPNTargetHost.cas.rawValue,
            path: "/cas/checkQRCodeScan",
            query: "random=\(Double.random(in: 0..<1))&uuid=\(login.qr.uuid)"
        ) else { throw WebVPNError.invalidURL }
        let (data, response) = try await login.session.data(from: url)
        try Self.checkResponse(response)
        guard isActive(login) else {
            cancelQRLogin(sessionId: sessionId)
            return .expired
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let payload = (object?["data"] as? [String: Any]) ?? object
        let redirect = ["redirect_url", "redirectUrl", "url"].compactMap { key -> String? in
            guard let value = payload?[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }.first
        guard let redirect = redirect else {
            return .pending(remainingSeconds: Self.remainingSeconds(login.qr))
        }
        guard let destination = URL(string: redirect, relativeTo: Self.origin)?.absoluteURL,
              destination.scheme?.lowercased() == "https",
              let host = destination.host,
              Self.isTrustedWebVPNLoginHost(host),
              destination.user == nil, destination.password == nil else {
            throw WebVPNError.invalidURL
        }
        let (_, loginResponse) = try await login.session.data(from: destination)
        try Self.checkResponse(loginResponse)
        guard let finalURL = loginResponse.url, Self.isAuthenticatedWebVPNURL(finalURL) else {
            return .pending(remainingSeconds: Self.remainingSeconds(login.qr))
        }
        let cookieHeader = Self.cookieHeader(in: login.cookies)
        guard !cookieHeader.isEmpty else { throw WebVPNError.missingCookies }
        let info = try await fetchUserInfo(cookieHeader: cookieHeader, using: login.session)
        try Task.checkCancellation()
        let authenticated = locked { () -> Bool in
            guard let current = pending[sessionId],
                  current.session === login.session,
                  current.qr.expiresAt > Date() else { return false }
            pending.removeValue(forKey: sessionId)
            return true
        }
        login.session.finishTasksAndInvalidate()
        guard authenticated else { return .expired }
        let casCookies = Self.cookieHeader(in: login.cookies, host: "cas.bucm.edu.cn")
        return .authenticated(WebVPNSession(
            cookieHeader: Self.cookieHeader(in: login.cookies),
            username: info.username,
            lastRefreshedAt: Date(),
            casCookieHeader: casCookies.isEmpty ? nil : casCookies
        ))
    }

    func cancelQRLogin(sessionId: String) {
        let session = locked { pending.removeValue(forKey: sessionId)?.session }
        session?.invalidateAndCancel()
    }

    func probeSession(_ session: WebVPNSession) async -> ProbeResult {
        let cookies = Self.normalizeCookieHeader(session.cookieHeader)
        guard !cookies.isEmpty else { return .expired }
        let transport = Self.makeProbeSession()
        defer { transport.invalidateAndCancel() }
        do {
            let (response, merged) = try await refresh(using: transport, cookieHeader: cookies)
            if Self.isExpired(response) { return .expired }
            if response.statusCode == 200 || Self.isAuthenticatedRedirect(response) {
                guard !merged.isEmpty else { return .expired }
                var updated = session
                updated.cookieHeader = merged
                updated.lastRefreshedAt = Date()
                return .valid(updated)
            }
            return .networkError("WebVPN 请求失败（HTTP \(response.statusCode)）")
        } catch {
            return .networkError("WebVPN 网络请求失败，请稍后重试")
        }
    }

    func fetchUserInfo(cookieHeader: String) async throws -> WebVPNUserInfo {
        let transport = Self.makeProbeSession()
        defer { transport.invalidateAndCancel() }
        return try await fetchUserInfo(cookieHeader: cookieHeader, using: transport)
    }

    func probeService(
        _ target: WebVPNTargetHost,
        cookieHeader: String
    ) async -> ServiceHealthSnapshot.ProbeState {
        let cookies = Self.normalizeCookieHeader(cookieHeader)
        guard !cookies.isEmpty else { return .warning("会话已过期") }
        let transport = Self.makeProbeSession()
        defer { transport.invalidateAndCancel() }
        let startedAt = ProcessInfo.processInfo.systemUptime
        do {
            let response: HTTPURLResponse
            switch target {
            case .cas:
                response = try await refresh(using: transport, cookieHeader: cookies).0
            case .library, .workflow, .shuttle:
                let path: String
                switch target {
                case .library: path = "/ic-web/sysConfig/public"
                case .workflow: path = "/newservice/api/site/info"
                case .shuttle: path = "/wx/"
                case .cas: path = "/"
                }
                guard let url = WebVPNURLRewriter.proxyURL(host: target.rawValue, path: path) else {
                    throw WebVPNError.invalidURL
                }
                let (_, result) = try await transport.data(for: Self.request(url, cookies: cookies))
                guard let http = result as? HTTPURLResponse else { throw WebVPNError.invalidResponse }
                response = http
            }
            if Self.isExpired(response) { return .warning("会话已过期") }
            guard (200..<300).contains(response.statusCode) || Self.isAuthenticatedRedirect(response) else {
                return .failed("服务响应异常（HTTP \(response.statusCode)）")
            }
            let ms = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            return .healthy("正常 · \(ms)ms")
        } catch {
            return .failed("服务连接失败，请稍后重试")
        }
    }

    static func normalizeCookieHeader(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        var names: [String] = []
        var values: [String: String] = [:]
        for part in cleaned.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespaces)
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty,
                  name.range(of: "^[!#$%&'*+.^_`|~0-9A-Za-z-]+$", options: .regularExpression) != nil,
                  value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7f }),
                  !value.contains(",") else { continue }
            if values[name] == nil { names.append(name) }
            values[name] = value
        }
        return names.map { "\($0)=\(values[$0]!)" }.joined(separator: "; ")
    }

    static func mergeCookies(existing: String, setCookieHeaders: [String]) -> String {
        var pairs = normalizeCookieHeader(existing).components(separatedBy: "; ").filter { !$0.isEmpty }
        for header in setCookieHeaders {
            for field in splitSetCookieHeader(header) {
                guard let first = field.components(separatedBy: ";").first else { continue }
                let pair = normalizeCookieHeader(first)
                guard let separator = pair.firstIndex(of: "=") else { continue }
                let name = String(pair[..<separator])
                let parsed = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": field], for: origin).first
                let maxAge = field.components(separatedBy: ";").dropFirst().compactMap { attribute -> Int? in
                    let parts = attribute.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2,
                          parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "max-age" else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.last
                let value = String(pair[pair.index(after: separator)...])
                let expired = value.isEmpty || (maxAge.map { $0 <= 0 } ?? (parsed?.expiresDate.map { $0 <= Date() } ?? false))
                pairs.removeAll { $0.hasPrefix(name + "=") }
                if !expired { pairs.append(pair) }
            }
        }
        return normalizeCookieHeader(pairs.joined(separator: "; "))
    }

    static func extractSetCookieHeaders(from response: HTTPURLResponse) -> [String] {
        var headers: [String] = []
        for (key, value) in response.allHeaderFields {
            guard String(describing: key).lowercased() == "set-cookie" else { continue }
            if let fields = value as? [String] {
                headers.append(contentsOf: fields.flatMap { splitSetCookieHeader($0) })
            } else if let field = value as? String {
                headers.append(contentsOf: splitSetCookieHeader(field))
            }
        }
        return headers
    }

    static func isAuthenticatedWebVPNURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "webvpn.bucm.edu.cn",
              url.user == nil, url.password == nil else { return false }
        let path = url.path.lowercased()
        return !path.split(separator: "/").contains("login") && !path.hasPrefix("/cas/")
    }

    static func isTrustedWebVPNLoginHost(_ host: String) -> Bool {
        let host = host.lowercased()
        guard host.hasSuffix(".bucm.edu.cn"), host.utf8.count <= 253 else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 &&
                label.range(of: "^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$", options: .regularExpression) != nil
        }
    }

    private func locked<T>(_ action: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return action()
    }

    // Called only while holding lock.
    private func removeExpiredLogins() {
        let now = Date()
        let expired = pending.values.filter { $0.qr.expiresAt <= now }.map { $0.qr.id }
        for id in expired {
            pending.removeValue(forKey: id)?.session.invalidateAndCancel()
        }
    }

    private func isActive(_ login: PendingLogin) -> Bool {
        return locked {
            pending[login.qr.id]?.session === login.session && login.qr.expiresAt > Date()
        }
    }

    private static func remainingSeconds(_ qr: QRSession) -> Int {
        return max(0, Int(ceil(qr.expiresAt.timeIntervalSinceNow)))
    }

    private static func cookieHeader(in storage: HTTPCookieStorage) -> String {
        cookieHeader(in: storage, host: origin.host ?? "webvpn.bucm.edu.cn")
    }

    /// Collect live cookies for one host. Used to capture the CAS TGC from the same
    /// isolated login session that produced the WebVPN ticket.
    static func cookieHeader(in storage: HTTPCookieStorage, host: String) -> String {
        let now = Date()
        let expected = host.lowercased()
        let cookies = (storage.cookies ?? []).filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let notExpired = cookie.expiresDate.map { $0 > now } ?? true
            return domain == expected && notExpired
        }.sorted { $0.path.count < $1.path.count }
        return normalizeCookieHeader(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
    }

    private static func makeProbeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(
            configuration: configuration,
            delegate: RedirectDelegate(followsRedirects: false),
            delegateQueue: nil
        )
    }

    private static func request(_ url: URL, cookies: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(normalizeCookieHeader(cookies), forHTTPHeaderField: "Cookie")
        request.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        return request
    }

    private static func checkResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw WebVPNError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw WebVPNError.httpStatus(http.statusCode) }
    }

    private func refresh(
        using transport: URLSession,
        cookieHeader: String
    ) async throws -> (HTTPURLResponse, String) {
        var cookies = cookieHeader
        for path in ["wengine-vpn/refresh", ""] {
            let url = path.isEmpty ? Self.origin : Self.origin.appendingPathComponent(path)
            let (_, result) = try await transport.data(for: Self.request(url, cookies: cookies))
            guard let response = result as? HTTPURLResponse else { throw WebVPNError.invalidResponse }
            cookies = Self.mergeCookies(existing: cookies, setCookieHeaders: Self.extractSetCookieHeaders(from: response))
            if !path.isEmpty && (response.statusCode == 404 || response.statusCode == 405 || (500...599).contains(response.statusCode)) {
                continue
            }
            return (response, cookies)
        }
        throw WebVPNError.invalidResponse
    }

    private func fetchUserInfo(
        cookieHeader: String,
        using transport: URLSession
    ) async throws -> WebVPNUserInfo {
        let url = Self.origin.appendingPathComponent("user/info")
        let (data, response) = try await transport.data(for: Self.request(url, cookies: cookieHeader))
        if let http = response as? HTTPURLResponse, Self.isExpired(http) {
            throw WebVPNError.loginExpired
        }
        try Self.checkResponse(response)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WebVPNError.invalidUserInfo
        }
        let payload = (object["data"] as? [String: Any]) ?? object
        guard let username = payload["username"] as? String,
              !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WebVPNError.invalidUserInfo
        }
        let userType = (payload["userType"] as? String) ?? (payload["userType"] as? NSNumber)?.stringValue
        let access = payload["selfAccess"]
        let selfAccess = (access as? Bool) ?? ["true", "1"].contains((access as? String)?.lowercased() ?? "")
        return WebVPNUserInfo(username: username, userType: userType, selfAccess: selfAccess)
    }

    private static func redirectURL(_ response: HTTPURLResponse) -> URL? {
        guard (300..<400).contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location") else { return nil }
        return URL(string: location, relativeTo: response.url ?? origin)?.absoluteURL
    }

    private static func isExpired(_ response: HTTPURLResponse) -> Bool {
        if response.statusCode == 401 || response.statusCode == 403 { return true }
        guard let url = redirectURL(response) else { return false }
        return url.host?.lowercased() == "cas.bucm.edu.cn" ||
            url.path.lowercased().split(separator: "/").contains("login")
    }

    private static func isAuthenticatedRedirect(_ response: HTTPURLResponse) -> Bool {
        guard let url = redirectURL(response) else { return false }
        return isAuthenticatedWebVPNURL(url)
    }

    private static func splitSetCookieHeader(_ value: String) -> [String] {
        // The lookahead keeps the comma inside an Expires date intact.
        guard let expression = try? NSRegularExpression(pattern: ",(?=\\s*[!#$%&'*+.^_`|~0-9A-Za-z-]+=)") else {
            return [value]
        }
        let source = value as NSString
        var start = 0
        var fields: [String] = []
        for match in expression.matches(in: value, range: NSRange(location: 0, length: source.length)) {
            fields.append(source.substring(with: NSRange(location: start, length: match.range.location - start)))
            start = NSMaxRange(match.range)
        }
        fields.append(source.substring(from: start))
        return fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}


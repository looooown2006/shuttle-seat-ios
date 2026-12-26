import Foundation

/// Optional CAS account credentials kept only in the encrypted vault. They are used
/// to obtain a fresh TGC after silent CAS SSO finally hits its absolute TTL.
struct CASAutoLoginCredential: Codable, Equatable {
    var username: String
    var password: String
}

struct ShuttleSSOSession: Equatable {
    let session: OfficialSession
    let userId: String?
    let displayName: String?
    let phone: String?
    let casCookieHeader: String
}

enum CASReauthError: Error, LocalizedError {
    case invalidLoginPage
    case invalidCredentials
    case interactionRequired
    case invalidRedirect
    case invalidResponse
    case ticketMissing

    var errorDescription: String? {
        switch self {
        case .invalidLoginPage: return "CAS 登录页格式无效"
        case .invalidCredentials: return "CAS 自动登录失败，请检查学号或密码"
        case .interactionRequired: return "CAS 要求额外验证，请扫码登录"
        case .invalidRedirect: return "CAS 返回了不受信任的跳转"
        case .invalidResponse: return "CAS 响应无效"
        case .ticketMissing: return "CAS 未返回班车登录票据"
        }
    }
}

/// Silent session renewal through BUCM's CAS server.
///
/// While the CAS TGC is still alive, CAS can mint service tickets for:
/// - webvpn.bucm.edu.cn (fresh `wengine_vpn_ticket`, which in turn lets Wengine
///   rebind the library token and the workflow `eai-sess`),
/// - zhhq.bucm.edu.cn (fresh shuttle `sid` through `web.user.sso_login`).
///
/// When the TGC itself has reached its absolute TTL, an optional saved CAS
/// account/password is submitted through the official login form to obtain a
/// fresh TGC. Both steps are the same authentication flow the website uses;
/// nothing here forges or extends a server-side token past its TTL.
final class CASReauthClient {
    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                  url.scheme?.lowercased() == "https",
                  let host = url.host?.lowercased(),
                  CASReauthClient.isTrustedHost(host),
                  url.user == nil, url.password == nil else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    struct LoginOutcome {
        let finalURL: URL
        let casCookieHeader: String
        let webVPNCookieHeader: String
    }

    struct CASLoginForm: Equatable {
        let actionURL: URL
        let fields: [String: String]
    }

    private static let casHost = "cas.bucm.edu.cn"
    private static let webVPNHost = "webvpn.bucm.edu.cn"
    private static let shuttleHost = "zhhq.bucm.edu.cn"
    private static let trustedHosts: Set<String> = [casHost, webVPNHost, shuttleHost]
    private static let webVPNService = "https://webvpn.bucm.edu.cn/login?cas_login=true"
    private static let shuttleSSOService = "https://zhhq.bucm.edu.cn/wx/#/basicSsoCb"

    static func isTrustedHost(_ host: String) -> Bool {
        trustedHosts.contains(host.lowercased())
    }

    enum RenewResult {
        case renewed(WebVPNSession)
        case failed
        case networkError
    }

    /// Renew the WebVPN session from the saved CAS TGC, or by a fresh CAS
    /// password login when the TGC has expired and credentials were saved.
    func renewWebVPNSession(existing: WebVPNSession, credential: CASAutoLoginCredential?) async -> WebVPNSession? {
        if case .renewed(let updated) = await renewWebVPNSessionResult(existing: existing, credential: credential) {
            return updated
        }
        return nil
    }

    func renewWebVPNSessionResult(existing: WebVPNSession, credential: CASAutoLoginCredential?) async -> RenewResult {
        let casResult = await casLoginResult(service: Self.webVPNService,
                                             seedCASHeader: existing.casCookieHeader,
                                             credential: credential)
        guard case .success(let outcome) = casResult else {
            if case .networkError = casResult { return .networkError }
            return .failed
        }
        guard !outcome.webVPNCookieHeader.isEmpty else { return .failed }
        do {
            let info = try await WebVPNClient().fetchUserInfo(cookieHeader: outcome.webVPNCookieHeader)
            var updated = existing
            updated.cookieHeader = outcome.webVPNCookieHeader
            updated.username = info.username
            updated.lastRefreshedAt = Date()
            if !outcome.casCookieHeader.isEmpty { updated.casCookieHeader = outcome.casCookieHeader }
            return .renewed(updated)
        } catch let error as URLError {
            _ = error
            return .networkError
        } catch {
            return .failed
        }
    }

    /// Get a fresh shuttle `sid` without the shuttle WeChat QR page: CAS issues a
    /// service ticket for zhhq, then the shuttle gateway exchanges it through
    /// `web.user.sso_login` (the same callback as `/wx/#/basicSsoCb`).
    func acquireShuttleSession(existingCASHeader: String?, credential: CASAutoLoginCredential?) async -> ShuttleSSOSession? {
        guard let outcome = await casLogin(service: Self.shuttleSSOService,
                                           seedCASHeader: existingCASHeader,
                                           credential: credential),
              let ticket = Self.extractTicket(from: outcome.finalURL) else { return nil }
        return try? await exchangeShuttleTicket(ticket: ticket,
                                                serviceURL: Self.shuttleSSOService,
                                                casCookieHeader: outcome.casCookieHeader)
    }

    static func extractTicket(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if let ticket = components.queryItems?.first(where: { $0.name == "ticket" })?.value,
           !ticket.isEmpty {
            return ticket
        }
        if let fragment = components.fragment,
           let qIndex = fragment.firstIndex(of: "?") {
            var fragmentComponents = URLComponents()
            fragmentComponents.percentEncodedQuery = String(fragment[fragment.index(after: qIndex)...])
            if let ticket = fragmentComponents.queryItems?.first(where: { $0.name == "ticket" })?.value,
               !ticket.isEmpty {
                return ticket
            }
        }
        return nil
    }

    // MARK: - CAS protocol

    private enum CASLoginResult {
        case success(LoginOutcome)
        case failed
        case networkError
    }

    private func casLogin(service: String, seedCASHeader: String?, credential: CASAutoLoginCredential?) async -> LoginOutcome? {
        if case .success(let outcome) = await casLoginResult(service: service, seedCASHeader: seedCASHeader, credential: credential) {
            return outcome
        }
        return nil
    }

    private func casLoginResult(service: String, seedCASHeader: String?, credential: CASAutoLoginCredential?) async -> CASLoginResult {
        var sawNetworkError = false
        if let seedCASHeader, !seedCASHeader.isEmpty {
            do {
                if let outcome = try await followCASLogin(service: service, seedCASHeader: seedCASHeader) {
                    return .success(outcome)
                }
            } catch is URLError {
                sawNetworkError = true
            } catch {
                // Fall through to password login when credential is available.
            }
        }
        guard let credential else {
            return sawNetworkError ? .networkError : .failed
        }
        do {
            return .success(try await passwordLogin(service: service, credential: credential))
        } catch is URLError {
            return .networkError
        } catch {
            return .failed
        }
    }

    private func followCASLogin(service: String, seedCASHeader: String) async throws -> LoginOutcome? {
        let transport = try Self.makeTransport()
        defer { transport.session.finishTasksAndInvalidate() }
        Self.seedCookies(in: transport.storage, header: seedCASHeader, host: Self.casHost, path: "/cas")
        let (_, response) = try await transport.session.data(from: try Self.casLoginURL(service: service))
        guard let finalURL = response.url, let host = finalURL.host?.lowercased() else {
            throw CASReauthError.invalidResponse
        }
        guard Self.isTrustedHost(host) else { throw CASReauthError.invalidRedirect }
        if host == Self.casHost { return nil }
        return Self.outcome(finalURL: finalURL, storage: transport.storage)
    }

    private func passwordLogin(service: String, credential: CASAutoLoginCredential) async throws -> LoginOutcome {
        let transport = try Self.makeTransport()
        defer { transport.session.finishTasksAndInvalidate() }
        let loginURL = try Self.casLoginURL(service: service)
        let (data, response) = try await transport.session.data(from: loginURL)
        guard let http = response as? HTTPURLResponse else { throw CASReauthError.invalidResponse }
        if let finalURL = http.url, finalURL.host?.lowercased() != Self.casHost, Self.isTrustedHost(finalURL.host?.lowercased() ?? "") {
            // An already-live TGC was accepted even though the caller did not have its header.
            return try Self.requireOutcome(finalURL: finalURL, storage: transport.storage)
        }
        let html = String(data: data, encoding: .utf8) ?? ""
        guard let form = Self.parseLoginForm(html: html, responseURL: http.url ?? loginURL) else {
            if html.contains("验证码") || html.lowercased().contains("captcha") { throw CASReauthError.interactionRequired }
            throw CASReauthError.invalidLoginPage
        }
        guard let lt = form.fields["lt"], !lt.isEmpty,
              let rsa = CASLoginCrypto.encryptedLoginPayload(username: credential.username, password: credential.password, lt: lt) else {
            throw CASReauthError.invalidLoginPage
        }
        var fields = form.fields
        fields["rsa"] = rsa
        fields["ul"] = String(credential.username.utf16.count)
        fields["pl"] = String(credential.password.utf16.count)
        fields["_eventId"] = fields["_eventId"] ?? "submit"
        var request = URLRequest(url: form.actionURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.httpBody = Self.formEncoded(fields)
        let (loginData, finalResponse) = try await transport.session.data(for: request)
        guard let finalURL = finalResponse.url, let host = finalURL.host?.lowercased() else {
            throw CASReauthError.invalidResponse
        }
        guard Self.isTrustedHost(host) else { throw CASReauthError.invalidRedirect }
        guard host != Self.casHost else {
            let text = String(data: loginData, encoding: .utf8) ?? ""
            if text.contains("验证码") || text.lowercased().contains("captcha") { throw CASReauthError.interactionRequired }
            throw CASReauthError.invalidCredentials
        }
        return try Self.requireOutcome(finalURL: finalURL, storage: transport.storage)
    }

    private static func requireOutcome(finalURL: URL, storage: HTTPCookieStorage) throws -> LoginOutcome {
        let outcome = Self.outcome(finalURL: finalURL, storage: storage)
        guard !outcome.casCookieHeader.isEmpty || !outcome.webVPNCookieHeader.isEmpty else {
            throw CASReauthError.invalidCredentials
        }
        return outcome
    }

    private static func outcome(finalURL: URL, storage: HTTPCookieStorage) -> LoginOutcome {
        LoginOutcome(
            finalURL: finalURL,
            casCookieHeader: cookieHeader(in: storage, host: casHost),
            webVPNCookieHeader: cookieHeader(in: storage, host: webVPNHost)
        )
    }

    private static func casLoginURL(service: String) throws -> URL {
        var components = URLComponents(string: "https://cas.bucm.edu.cn/cas/login")!
        components.queryItems = [URLQueryItem(name: "service", value: service)]
        guard let url = components.url else { throw CASReauthError.invalidResponse }
        return url
    }

    private static func makeTransport() throws -> (session: URLSession, storage: HTTPCookieStorage) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        guard let storage = configuration.httpCookieStorage else { throw CASReauthError.invalidResponse }
        let session = URLSession(configuration: configuration, delegate: RedirectDelegate(), delegateQueue: nil)
        return (session, storage)
    }

    private static func seedCookies(in storage: HTTPCookieStorage, header: String?, host: String, path: String) {
        guard let header else { return }
        let normalized = WebVPNClient.normalizeCookieHeader(header)
        guard !normalized.isEmpty else { return }
        for part in normalized.components(separatedBy: "; ") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            guard let cookie = HTTPCookie(properties: [
                .domain: host,
                .path: path,
                .name: String(pair[0]),
                .value: String(pair[1]),
                .secure: "TRUE",
                .discard: "TRUE"
            ]) else { continue }
            storage.setCookie(cookie)
        }
    }

    static func cookieHeader(in storage: HTTPCookieStorage, host: String) -> String {
        let now = Date()
        let expected = host.lowercased()
        let pairs = (storage.cookies ?? []).filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let notExpired = cookie.expiresDate.map { $0 > now } ?? true
            return domain == expected && notExpired
        }.sorted { $0.path.count < $1.path.count }.map { "\($0.name)=\($0.value)" }
        return WebVPNClient.normalizeCookieHeader(pairs.joined(separator: "; "))
    }

    // MARK: - Login form parsing and submission

    static func parseLoginForm(html: String, responseURL: URL) -> CASLoginForm? {
        let ns = html as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        var action = "/cas/login"
        if let formExpression = try? NSRegularExpression(pattern: "<form\\b[^>]*>", options: [.caseInsensitive]) {
            for match in formExpression.matches(in: html, range: fullRange) {
                let tag = ns.substring(with: match.range)
                let attrs = attributes(in: tag)
                if (attrs["id"] ?? "").lowercased() == "loginform", let value = attrs["action"], !value.isEmpty {
                    action = value
                    break
                }
            }
        }
        guard let actionURL = URL(string: decodeEntities(action), relativeTo: responseURL)?.absoluteURL,
              actionURL.host?.lowercased() == casHost,
              actionURL.scheme?.lowercased() == "https" else { return nil }
        var fields: [String: String] = [:]
        if let inputExpression = try? NSRegularExpression(pattern: "<input\\b[^>]*>", options: [.caseInsensitive]) {
            for match in inputExpression.matches(in: html, range: fullRange) {
                let attrs = attributes(in: ns.substring(with: match.range))
                guard let name = attrs["name"], !name.isEmpty else { continue }
                let type = (attrs["type"] ?? "text").lowercased()
                if ["hidden", "text"].contains(type) || name == "lt" || name == "execution" || name == "_eventId" {
                    fields[name] = decodeEntities(attrs["value"] ?? "")
                }
            }
        }
        guard fields["lt"] != nil else { return nil }
        return CASLoginForm(actionURL: actionURL, fields: fields)
    }

    private static func attributes(in tag: String) -> [String: String] {
        guard let expression = try? NSRegularExpression(pattern: "([A-Za-z_:][-A-Za-z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')", options: []) else { return [:] }
        let ns = tag as NSString
        var result: [String: String] = [:]
        for match in expression.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1)).lowercased()
            let value = match.range(at: 2).location != NSNotFound ? ns.substring(with: match.range(at: 2)) : ns.substring(with: match.range(at: 3))
            result[key] = value
        }
        return result
    }

    private static func decodeEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&#47;", with: "/")
    }

    static func formEncoded(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=%#/?")
        return fields.sorted { $0.key < $1.key }.map { pair -> String in
            let k = pair.key.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.key
            let v = pair.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.value
            return "\(k)=\(v)"
        }.joined(separator: "&").data(using: .utf8) ?? Data()
    }

    // MARK: - Shuttle SSO ticket exchange

    private func exchangeShuttleTicket(ticket: String, serviceURL: String, casCookieHeader: String) async throws -> ShuttleSSOSession {
        guard let gatewayURL = URL(string: "https://zhhq.bucm.edu.cn/wx/api/gateway") else { throw CASReauthError.invalidResponse }
        var request = URLRequest(url: gatewayURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        request.httpBody = Self.formEncoded([
            "service": "web.user.sso_login",
            "space": "3",
            "ticket": ticket,
            "service_url": serviceURL
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw CASReauthError.invalidResponse
        }
        return try Self.parseShuttleSSOResponse(data: data, response: http, casCookieHeader: casCookieHeader)
    }

    static func parseShuttleSSOResponse(data: Data, response: HTTPURLResponse, casCookieHeader: String) throws -> ShuttleSSOSession {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CASReauthError.invalidResponse
        }
        let codeZero: Bool
        if let rawCode = object["code"] as? NSNumber {
            codeZero = CFGetTypeID(rawCode) != CFBooleanGetTypeID() && rawCode.intValue == 0
        } else if let rawCode = object["code"] as? String {
            codeZero = rawCode.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
        } else {
            codeZero = false
        }
        guard codeZero else {
            throw CASReauthError.invalidResponse
        }
        let body = object["body"] as? [String: Any] ?? [:]
        let user = body["user"] as? [String: Any] ?? [:]
        var sid = stringValue(body["sid"]) ?? stringValue(user["sid"])
        var cookieMap: [String: String] = [:]
        for field in WebVPNClient.extractSetCookieHeaders(from: response) {
            guard let first = field.components(separatedBy: ";").first else { continue }
            let pair = first.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let name = String(pair[0]).trimmingCharacters(in: .whitespaces)
            var value = String(pair[1]).trimmingCharacters(in: .whitespaces)
            if value.removingPercentEncoding != nil { value = value.removingPercentEncoding ?? value }
            cookieMap[name] = value
        }
        if sid == nil { sid = OfficialClient.extractSid(from: cookieMap) }
        guard let sid, OfficialClient.isValidSid(sid) else { throw CASReauthError.ticketMissing }
        var pairs = ["sid=\(sid)"]
        if let userInfo = cookieMap["user_info"], OfficialClient.isValidCookieValue(userInfo),
           OfficialClient.isValidCookieHeader(pairs.joined(separator: "; ") + "; user_info=\(userInfo)") {
            pairs.append("user_info=\(userInfo)")
        }
        let cookieHeader = pairs.joined(separator: "; ")
        guard OfficialClient.isValidCookieHeader(cookieHeader) else { throw CASReauthError.invalidResponse }
        let userId = ["user_no", "userNo", "username", "userid", "user_id", "id", "gh", "xh"].compactMap { stringValue(user[$0]) ?? stringValue(body[$0]) }.first
        let name = ["real_name", "realName", "name", "user_name", "xm", "nickname"].compactMap { stringValue(user[$0]) ?? stringValue(body[$0]) }.first
        let phone = ["phone", "mobile", "mobile_phone", "tel"].compactMap { stringValue(user[$0]) ?? stringValue(body[$0]) }.first
        return ShuttleSSOSession(session: OfficialSession(sid: sid, cookie: cookieHeader), userId: userId, displayName: name, phone: phone, casCookieHeader: casCookieHeader)
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let value = value as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }
}


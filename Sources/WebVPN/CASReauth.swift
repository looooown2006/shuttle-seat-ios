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
    case networkError

    var errorDescription: String? {
        switch self {
        case .invalidLoginPage: return "CAS 登录页格式无效"
        case .invalidCredentials: return "CAS 自动登录失败，请检查学号或密码"
        case .interactionRequired: return "CAS 要求额外验证，请扫码登录"
        case .invalidRedirect: return "CAS 返回了不受信任的跳转"
        case .invalidResponse: return "CAS 响应无效"
        case .ticketMissing: return "CAS 未返回班车登录票据"
        case .networkError: return "CAS 服务暂时不可达"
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
                  (url.port ?? 443) == 443,
                  url.user == nil, url.password == nil else {
                completionHandler(nil)
                return
            }
            let carriesSecret = request.httpBody != nil || request.httpMethod?.uppercased() == "POST"
            if carriesSecret && !CASReauthClient.isCASOrigin(url) {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private final class ShuttleRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Never follow redirects on the shuttle ticket exchange POST.
            completionHandler(nil)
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

    static func isCASOrigin(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == casHost
            && (url.port ?? 443) == 443
            && url.user == nil
            && url.password == nil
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
            let expectedUser = (existing.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let actualUser = info.username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !actualUser.isEmpty,
                  expectedUser.isEmpty || actualUser == expectedUser else {
                return .failed
            }
            var updated = existing
            updated.cookieHeader = outcome.webVPNCookieHeader
            updated.username = actualUser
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
        if let fragment = components.percentEncodedFragment,
           let qIndex = fragment.firstIndex(of: "?") {
            let query = fragment[fragment.index(after: qIndex)...]
            for pair in query.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let rawName = String(parts[0])
                let name = rawName.removingPercentEncoding ?? rawName
                guard name == "ticket", parts.count == 2 else { continue }
                let rawValue = String(parts[1])
                if let value = rawValue.removingPercentEncoding, !value.isEmpty {
                    return value
                }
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
        if let seedCASHeader, !seedCASHeader.isEmpty {
            do {
                if let outcome = try await followCASLogin(service: service, seedCASHeader: seedCASHeader) {
                    return .success(outcome)
                }
            } catch is URLError {
                return .networkError
            } catch CASReauthError.networkError {
                return .networkError
            } catch {
                // Fall through to password login when credential is available.
            }
        }
        guard let credential else {
            return .failed
        }
        do {
            return .success(try await passwordLogin(service: service, credential: credential))
        } catch is URLError {
            return .networkError
        } catch CASReauthError.networkError, CASReauthError.invalidLoginPage, CASReauthError.invalidResponse {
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
        guard let http = response as? HTTPURLResponse,
              let finalURL = http.url, let host = finalURL.host?.lowercased() else {
            throw CASReauthError.invalidResponse
        }
        guard Self.isTrustedHost(host) else { throw CASReauthError.invalidRedirect }
        if http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500 {
            throw CASReauthError.networkError
        }
        guard (200..<400).contains(http.statusCode) else { throw CASReauthError.invalidResponse }
        if host == Self.casHost { return nil }
        let candidate = Self.outcome(finalURL: finalURL, storage: transport.storage)
        guard Self.isUsableOutcome(candidate, for: service) else { return nil }
        return candidate
    }

    private func passwordLogin(service: String, credential: CASAutoLoginCredential) async throws -> LoginOutcome {
        let transport = try Self.makeTransport()
        defer { transport.session.finishTasksAndInvalidate() }
        let loginURL = try Self.casLoginURL(service: service)
        let (data, response) = try await transport.session.data(from: loginURL)
        guard let http = response as? HTTPURLResponse else { throw CASReauthError.invalidResponse }
        if http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500 {
            throw CASReauthError.networkError
        }
        guard (200..<400).contains(http.statusCode) else { throw CASReauthError.invalidResponse }
        if let finalURL = http.url, finalURL.host?.lowercased() != Self.casHost, Self.isTrustedHost(finalURL.host?.lowercased() ?? "") {
            // An already-live TGC was accepted even though the caller did not have its header.
            return try Self.requireOutcome(finalURL: finalURL, storage: transport.storage, service: service)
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
        guard let finalHTTP = finalResponse as? HTTPURLResponse,
              let finalURL = finalHTTP.url, let host = finalURL.host?.lowercased() else {
            throw CASReauthError.invalidResponse
        }
        if finalHTTP.statusCode == 408 || finalHTTP.statusCode == 429 || finalHTTP.statusCode >= 500 {
            throw CASReauthError.networkError
        }
        if finalHTTP.statusCode == 401 {
            throw CASReauthError.invalidCredentials
        }
        guard (200..<400).contains(finalHTTP.statusCode) else { throw CASReauthError.invalidResponse }
        guard Self.isTrustedHost(host) else { throw CASReauthError.invalidRedirect }
        guard host != Self.casHost else {
            let text = String(data: loginData, encoding: .utf8) ?? ""
            if text.contains("验证码") || text.lowercased().contains("captcha") { throw CASReauthError.interactionRequired }
            throw CASReauthError.invalidCredentials
        }
        return try Self.requireOutcome(finalURL: finalURL, storage: transport.storage, service: service)
    }

    private static func isUsableOutcome(_ outcome: LoginOutcome, for service: String) -> Bool {
        let host = outcome.finalURL.host?.lowercased()
        if service == webVPNService {
            return host == webVPNHost && hasNonEmptyCookie("wengine_vpn_ticket", in: outcome.webVPNCookieHeader)
        }
        return host == shuttleHost && extractTicket(from: outcome.finalURL) != nil
    }

    private static func hasNonEmptyCookie(_ name: String, in header: String) -> Bool {
        for part in header.components(separatedBy: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            if pair[0].trimmingCharacters(in: .whitespacesAndNewlines) == name {
                return !pair[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        return false
    }

    private static func requireOutcome(finalURL: URL, storage: HTTPCookieStorage, service: String) throws -> LoginOutcome {
        let outcome = Self.outcome(finalURL: finalURL, storage: storage)
        guard isUsableOutcome(outcome, for: service) else {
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
        let targetURL: URL?
        switch expected {
        case casHost: targetURL = URL(string: "https://cas.bucm.edu.cn/cas/login")
        case webVPNHost: targetURL = URL(string: "https://webvpn.bucm.edu.cn/")
        default: targetURL = URL(string: "https://\(expected)/")
        }
        guard let targetURL else { return "" }
        let sourceCookies = storage.cookies(for: targetURL) ?? []
        let pairs = sourceCookies.filter { cookie in
            let notExpired = cookie.expiresDate.map { $0 > now } ?? true
            return notExpired
        }.sorted { $0.path.count < $1.path.count }.map { "\($0.name)=\($0.value)" }
        return WebVPNClient.normalizeCookieHeader(pairs.joined(separator: "; "))
    }

    // MARK: - Login form parsing and submission

    static func parseLoginForm(html: String, responseURL: URL) -> CASLoginForm? {
        let cleanedHTML = stripCommentsAndScripts(html)
        let ns = cleanedHTML as NSString
        var action: String?
        var formBody: String?
        for tagRange in htmlTagRanges(in: cleanedHTML, tagName: "form") {
            let tag = ns.substring(with: tagRange)
            let attrs = attributes(in: tag)
            if (attrs["id"] ?? "").lowercased() == "loginform" {
                if let value = attrs["action"], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    action = value
                }
                let afterStart = tagRange.location + tagRange.length
                if let closeLocation = findClosingFormTag(in: cleanedHTML, from: afterStart) {
                    formBody = ns.substring(with: NSRange(location: afterStart, length: closeLocation - afterStart))
                } else {
                    formBody = ns.substring(with: NSRange(location: afterStart, length: ns.length - afterStart))
                }
                break
            }
        }
        guard let formBody else { return nil }
        let actionURL: URL
        if let action, !action.isEmpty {
            guard let resolved = URL(string: decodeEntities(action), relativeTo: responseURL)?.absoluteURL else {
                return nil
            }
            actionURL = resolved
        } else {
            actionURL = responseURL
        }
        guard Self.isCASOrigin(actionURL) else { return nil }
        let formNS = formBody as NSString
        var fields: [String: String] = [:]
        for tagRange in htmlTagRanges(in: formBody, tagName: "input") {
            let tag = formNS.substring(with: tagRange)
            if isDisabledTag(tag) { continue }
            let attrs = attributes(in: tag)
            guard let name = attrs["name"], !name.isEmpty else { continue }
            let type = (attrs["type"] ?? "text").lowercased()
            if ["hidden", "text"].contains(type) || name == "lt" || name == "execution" || name == "_eventId" {
                fields[name] = decodeEntities(attrs["value"] ?? "")
            }
        }
        guard fields["lt"] != nil else { return nil }
        return CASLoginForm(actionURL: actionURL, fields: fields)
    }

    private static func stripCommentsAndScripts(_ html: String) -> String {
        var result = html
        for pattern in ["<!--[\\s\\S]*?-->", "<script\\b[^>]*>[\\s\\S]*?</script\\s*>", "<style\\b[^>]*>[\\s\\S]*?</style\\s*>"] {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(location: 0, length: (result as NSString).length),
                    withTemplate: ""
                )
            }
        }
        return result
    }

    private static func findClosingFormTag(in html: String, from startOffset: Int) -> Int? {
        let units = Array(html.utf16)
        let closeTarget = Array("/form".utf16)
        var i = startOffset
        var inTag = false
        var quote: UInt16?
        while i < units.count {
            let ch = units[i]
            if let q = quote {
                if ch == q { quote = nil }
                i += 1
                continue
            }
            if inTag {
                if ch == 0x22 || ch == 0x27 {
                    quote = ch
                } else if ch == 0x3E /* > */ {
                    inTag = false
                }
                i += 1
                continue
            }
            if ch == 0x3C /* < */ {
                var matched = true
                for (offset, code) in closeTarget.enumerated() {
                    let idx = i + 1 + offset
                    if idx >= units.count { matched = false; break }
                    var c = units[idx]
                    if c >= 0x41 && c <= 0x5A { c += 0x20 }
                    if c != code { matched = false; break }
                }
                if matched {
                    var j = i + 1 + closeTarget.count
                    while j < units.count && [0x20, 0x09, 0x0A, 0x0D, 0x0C].contains(units[j]) { j += 1 }
                    if j < units.count && units[j] == 0x3E /* > */ {
                        return i
                    }
                }
                inTag = true
            }
            i += 1
        }
        return nil
    }

    private static func isDisabledTag(_ tag: String) -> Bool {
        let units = Array(tag.utf16)
        var i = 0
        // Skip "<tagName"
        while i < units.count && units[i] != 0x20 && units[i] != 0x09 && units[i] != 0x0A && units[i] != 0x0D && units[i] != 0x0C && units[i] != 0x2F && units[i] != 0x3E {
            i += 1
        }
        while i < units.count {
            while i < units.count && [0x20, 0x09, 0x0A, 0x0D, 0x0C, 0x2F].contains(units[i]) { i += 1 }
            if i >= units.count || units[i] == 0x3E /* > */ { break }
            let nameStart = i
            while i < units.count && ![0x20, 0x09, 0x0A, 0x0D, 0x0C, 0x3D, 0x2F, 0x3E].contains(units[i]) { i += 1 }
            let name = String(utf16CodeUnits: Array(units[nameStart..<i]), count: i - nameStart).lowercased()
            if name == "disabled" { return true }
            while i < units.count && [0x20, 0x09, 0x0A, 0x0D, 0x0C].contains(units[i]) { i += 1 }
            if i < units.count && units[i] == 0x3D /* = */ {
                i += 1
                while i < units.count && [0x20, 0x09, 0x0A, 0x0D, 0x0C].contains(units[i]) { i += 1 }
                if i < units.count && (units[i] == 0x22 || units[i] == 0x27) {
                    let q = units[i]
                    i += 1
                    while i < units.count && units[i] != q { i += 1 }
                    if i < units.count { i += 1 }
                } else {
                    while i < units.count && ![0x20, 0x09, 0x0A, 0x0D, 0x0C, 0x3E].contains(units[i]) { i += 1 }
                }
            }
        }
        return false
    }

    private static func htmlTagRanges(in html: String, tagName: String) -> [NSRange] {
        let units = Array(html.utf16)
        let target = tagName.lowercased()
        var ranges: [NSRange] = []
        var i = 0
        while i < units.count {
            guard units[i] == 0x3C /* < */ else { i += 1; continue }
            var j = i + 1
            // Skip closing tags or declarations.
            if j < units.count && (units[j] == 0x2F || units[j] == 0x21 || units[j] == 0x3F) {
                while j < units.count && units[j] != 0x3E { j += 1 }
                i = min(j + 1, units.count)
                continue
            }
            let nameStart = j
            while j < units.count && ![0x20, 0x09, 0x0A, 0x0D, 0x0C, 0x2F, 0x3E].contains(units[j]) {
                j += 1
            }
            let foundName = String(utf16CodeUnits: Array(units[nameStart..<j]), count: j - nameStart).lowercased()
            var quote: UInt16?
            while j < units.count {
                let ch = units[j]
                if let q = quote {
                    if ch == q { quote = nil }
                } else if ch == 0x22 || ch == 0x27 {
                    quote = ch
                } else if ch == 0x3E /* > */ {
                    if foundName == target {
                        ranges.append(NSRange(location: i, length: j - i + 1))
                    }
                    i = j + 1
                    break
                }
                j += 1
            }
            if quote != nil || j >= units.count { break }
        }
        return ranges
    }

    private static func attributes(in tag: String) -> [String: String] {
        guard let expression = try? NSRegularExpression(pattern: "([A-Za-z_:][-A-Za-z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'=<>`]+))", options: []) else { return [:] }
        let ns = tag as NSString
        var result: [String: String] = [:]
        for match in expression.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1)).lowercased()
            let value: String
            if match.range(at: 2).location != NSNotFound {
                value = ns.substring(with: match.range(at: 2))
            } else if match.range(at: 3).location != NSNotFound {
                value = ns.substring(with: match.range(at: 3))
            } else {
                value = ns.substring(with: match.range(at: 4))
            }
            result[key] = value
        }
        return result
    }

    private static func decodeEntities(_ text: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: "&(?:#([0-9]+)|#[xX]([0-9A-Fa-f]+)|(amp|lt|gt|quot|apos));", options: []) else {
            return text
        }
        let ns = text as NSString
        let matches = expression.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            if match.range(at: 1).location != NSNotFound,
               let value = UInt32(ns.substring(with: match.range(at: 1)), radix: 10),
               let scalar = UnicodeScalar(value) {
                out.unicodeScalars.append(scalar)
            } else if match.range(at: 2).location != NSNotFound,
                      let value = UInt32(ns.substring(with: match.range(at: 2)), radix: 16),
                      let scalar = UnicodeScalar(value) {
                out.unicodeScalars.append(scalar)
            } else if match.range(at: 3).location != NSNotFound {
                switch ns.substring(with: match.range(at: 3)) {
                case "amp": out += "&"
                case "lt": out += "<"
                case "gt": out += ">"
                case "quot": out += "\""
                case "apos": out += "'"
                default: out += ns.substring(with: match.range)
                }
            } else {
                out += ns.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            out += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return out
    }

    static func formEncoded(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._ ")
        return fields.sorted { $0.key < $1.key }.map { pair -> String in
            let k = (pair.key.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.key).replacingOccurrences(of: " ", with: "+")
            let v = (pair.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.value).replacingOccurrences(of: " ", with: "+")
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
        let session = URLSession(configuration: configuration, delegate: ShuttleRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let finalURL = http.url,
              finalURL.scheme?.lowercased() == "https",
              finalURL.host?.lowercased() == Self.shuttleHost else {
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
            codeZero = CFGetTypeID(rawCode) != CFBooleanGetTypeID() && rawCode.compare(NSNumber(value: 0)) == .orderedSame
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
        var cookieMap: [String: String] = [:]
        let gatewayURL = URL(string: "https://zhhq.bucm.edu.cn/wx/api/gateway")!
        let now = Date()
        var parsedCookies: [HTTPCookie] = []
        let setCookieFields = WebVPNClient.extractSetCookieHeaders(from: response)
        for field in setCookieFields {
            parsedCookies.append(contentsOf: HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": field], for: gatewayURL))
        }
        for cookie in parsedCookies.sorted(by: { $0.path.count < $1.path.count }) {
            if let exp = cookie.expiresDate, exp <= now { continue }
            guard !cookie.value.isEmpty else { continue }
            cookieMap[cookie.name] = cookie.value
        }
        let sidCandidates = [stringValue(body["sid"]), stringValue(user["sid"]), OfficialClient.extractSid(from: cookieMap)]
        guard let sid = sidCandidates.compactMap({ $0 }).first(where: { OfficialClient.isValidSid($0) }) else {
            throw CASReauthError.ticketMissing
        }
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
        if let value = value as? NSNumber {
            guard CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return value.stringValue
        }
        return nil
    }
}


import Foundation

enum BookingWindowState: Equatable {
    case waiting
    case open
}

struct GatewayError: LocalizedError {
    let message: String
    let code: String?
    let retryable: Bool
    let resultUnknown: Bool

    var errorDescription: String? { message }

    init(_ message: String, code: String? = nil, retryable: Bool = false, resultUnknown: Bool = false) {
        self.message = message
        self.code = code
        self.retryable = retryable
        self.resultUnknown = resultUnknown
    }
}

struct PreparedBooking {
    let userNo: String
    let phone: String
    let fareFen: Int?
}

struct BookingResult {
    let orderId: String?
    let paymentHandoff: PaymentHandoffData?
    let paymentError: String?
    let fareFen: Int?
}

final class OfficialClient {
    static let baseURLString = "https://zhhq.bucm.edu.cn"
    static let gatewayPath = "/wx/api/gateway"
    static let loginURL = URL(string: "https://zhhq.bucm.edu.cn/wx/#/busHome?app_id=22")!
    static let paymentFrontURL = "https://zhhq.bucm.edu.cn/wx/order/datalookPay/whimbrel"

    private static let trustedPaymentHosts = [
        "pay.bucm.edu.cn",
        "zhhq.bucm.edu.cn",
        "pay.weixin.qq.com",
        "payapp.weixin.qq.com",
        "tenpay.com",
        "weixin.qq.com"
    ]

    private let session: URLSession
    private let relaySession: URLSession

    init(timeout: TimeInterval = 5.0, protocolClasses: [AnyClass]? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2.0
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
        self.session = URLSession(configuration: config)

        let relayConfig = URLSessionConfiguration.ephemeral
        relayConfig.timeoutIntervalForRequest = 15.0
        relayConfig.timeoutIntervalForResource = 20.0
        relayConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        relayConfig.httpCookieStorage = nil
        relayConfig.httpShouldSetCookies = false
        if let protocolClasses {
            relayConfig.protocolClasses = protocolClasses
        }
        self.relaySession = URLSession(configuration: relayConfig)
    }

    deinit {
        session.finishTasksAndInvalidate()
        relaySession.finishTasksAndInvalidate()
    }

    static func isTrustedPaymentURL(_ urlString: String?) -> Bool {
        guard let urlString, !urlString.isEmpty,
              urlString.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }),
              let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              !host.isEmpty, !host.hasPrefix("."), !host.contains("..") else { return false }
        return trustedPaymentHosts.contains { allowed in
            host == allowed || host.hasSuffix(".\(allowed)")
        }
    }

    static func paymentNeedsGatewayFields(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        return host == "pay.bucm.edu.cn" && (path.hasSuffix("/paypreservice/showselect") || path.hasSuffix("/paypreservice/showselect/"))
    }

    private static let cookieNameDisallowed: Set<UInt32> = Set("()<>@,;:\\\"/[]?={}".unicodeScalars.map(\.value))

    static func parseSessionInput(_ raw: String) throws -> OfficialSession {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(?i)cookie\s*:\s*"#, with: "", options: .regularExpression)
        guard !trimmed.isEmpty else { throw GatewayError("请粘贴官方 Cookie 或 sid") }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            throw GatewayError("Cookie 或 sid 包含非法控制字符或非 ASCII 字符")
        }
        let isBareSid = !trimmed.contains(";") && (trimmed.firstIndex(of: "=").map { $0 != trimmed.startIndex && trimmed[$0...].allSatisfy { $0 == "=" } } ?? true)
        if isBareSid {
            guard isValidSid(trimmed) else { throw GatewayError("sid 格式无效，请重新复制") }
            return OfficialSession(sid: trimmed, cookie: "sid=\(trimmed)")
        }
        var pairs: [(String, String)] = []
        var byName: [String: String] = [:]
        for part in trimmed.split(separator: ";") {
            let text = part.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            guard let eq = text.firstIndex(of: "=") else { continue }
            let name = String(text[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(text[text.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard isValidCookieName(name) else {
                throw GatewayError("Cookie 名称包含非法字符")
            }
            if value.isEmpty { continue }
            guard isValidCookieValue(value) else {
                throw GatewayError("Cookie 值包含非法字符")
            }
            pairs.append((name, value))
            byName[name] = value
        }
        guard let sid = extractSid(from: byName) else {
            throw GatewayError("未找到官方 sid，请确认已复制完整的 zhhq.bucm.edu.cn Cookie")
        }
        let cookieHeader = pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
        guard isValidCookieHeader(cookieHeader) else {
            throw GatewayError("Cookie 校验失败，请重新复制完整的官方 Cookie")
        }
        return OfficialSession(sid: sid, cookie: cookieHeader)
    }

    static func extractSid(from cookies: [String: String]) -> String? {
        if let sid = cookies["sid"], isValidSid(sid) { return sid }
        guard var raw = cookies["user_info"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        for _ in 0..<3 {
            let unquoted = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let data = unquoted.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sid = obj["sid"] as? String, isValidSid(sid) {
                return sid
            }
            guard let decoded = raw.removingPercentEncoding, decoded != raw else { break }
            raw = decoded
        }
        return nil
    }

    static func isValidSid(_ sid: String) -> Bool {
        guard !sid.isEmpty, sid.count <= 4096 else { return false }
        return sid.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E && scalar.value != 0x3B
        }
    }

    static func isValidCookieName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 256 else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E && !cookieNameDisallowed.contains(scalar.value)
        }
    }

    static func isValidCookieValue(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 4096 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x21 && scalar.value <= 0x7E && scalar.value != 0x3B
        }
    }

    static func isValidCookieHeader(_ cookieHeader: String) -> Bool {
        guard !cookieHeader.isEmpty, cookieHeader.count <= 8192 else { return false }
        guard cookieHeader.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            return false
        }
        let parts = cookieHeader.split(separator: ";", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        for part in parts {
            let text = part.trimmingCharacters(in: CharacterSet(charactersIn: " "))
            guard let eq = text.firstIndex(of: "=") else { return false }
            let name = String(text[..<eq])
            let value = String(text[text.index(after: eq)...])
            guard isValidCookieName(name), isValidCookieValue(value) else { return false }
        }
        return true
    }

    static func gatewayURL(
        viaWebVPN: Bool,
        service: String,
        sid: String,
        params: [String: String] = [:]
    ) throws -> URL {
        var queryItems = [
            URLQueryItem(name: "service", value: service),
            URLQueryItem(name: "sid", value: sid)
        ]
        for (key, value) in params.sorted(by: { $0.key < $1.key }) {
            queryItems.append(URLQueryItem(name: key, value: value))
        }
        var queryBuilder = URLComponents()
        queryBuilder.queryItems = queryItems
        // URLComponents leaves '+' unencoded; encode as %2B so base64 sid/params are not decoded as spaces.
        let encodedQuery = queryBuilder.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
        if viaWebVPN {
            guard let url = WebVPNURLRewriter.proxyURL(
                host: WebVPNTargetHost.shuttle.rawValue,
                path: Self.gatewayPath,
                query: encodedQuery
            ) else {
                throw GatewayError("WebVPN 班车网关地址构造失败")
            }
            return url
        }
        var components = URLComponents(string: Self.baseURLString + Self.gatewayPath)!
        components.percentEncodedQuery = encodedQuery
        guard let url = components.url else { throw GatewayError("官方网关地址构造失败") }
        return url
    }

    static func composeCookieHeader(
        officialCookie: String,
        webVPNCookie: String?,
        viaWebVPN: Bool
    ) -> String {
        guard viaWebVPN,
              let webVPNCookie = webVPNCookie else {
            return officialCookie
        }
        let normalizedVPN = WebVPNClient.normalizeCookieHeader(webVPNCookie)
        guard !normalizedVPN.isEmpty else { return officialCookie }
        let filteredOfficial = officialCookie
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { pair in
                let name = pair.split(separator: "=", maxSplits: 1).first.map { $0.lowercased() } ?? ""
                return !name.hasPrefix("wengine_vpn_ticket")
            }
            .joined(separator: "; ")
        guard !filteredOfficial.isEmpty else { return normalizedVPN }
        return WebVPNClient.normalizeCookieHeader("\(normalizedVPN); \(filteredOfficial)")
    }

    func gateway(
        session auth: OfficialSession,
        service: String,
        params: [String: String] = [:],
        mutating: Bool = false,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> Any {
        guard Self.isValidSid(auth.sid), Self.isValidCookieHeader(auth.cookie) else {
            throw GatewayError("官方会话 Cookie 或 sid 无效，请重新登录")
        }
        let normalizedVPN = webVPNCookieHeader.map { WebVPNClient.normalizeCookieHeader($0) }
        let useWebVPN = viaWebVPN && !(normalizedVPN ?? "").isEmpty
        if viaWebVPN && !useWebVPN {
            throw GatewayError("校内 WebVPN 会话缺失或已失效，请重新登录 WebVPN", code: "WEBVPN_AUTH_REQUIRED", retryable: false, resultUnknown: false)
        }
        let url = try Self.gatewayURL(viaWebVPN: useWebVPN, service: service, sid: auth.sid, params: params)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let cookieHeader = Self.composeCookieHeader(
            officialCookie: auth.cookie,
            webVPNCookie: normalizedVPN,
            viaWebVPN: useWebVPN
        )
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("com.shuttleseat.app", forHTTPHeaderField: "X-Requested-With")
        if useWebVPN,
           let refererURL = WebVPNURLRewriter.proxyURL(host: WebVPNTargetHost.shuttle.rawValue, path: "/wx/") {
            request.setValue(refererURL.absoluteString, forHTTPHeaderField: "Referer")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let nsError = error as NSError
            let timedOut = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
            DebugLog.warn("SHUTTLE", "gateway \(service) route=\(useWebVPN ? "webVPN" : "direct") error=\(nsError.code)")
            throw GatewayError(
                timedOut ? "官方接口请求超时" : "官方接口网络请求失败：\(error.localizedDescription)",
                code: timedOut ? "GATEWAY_TIMEOUT" : "GATEWAY_NETWORK_ERROR",
                retryable: !mutating,
                resultUnknown: mutating
            )
        }

        guard let http = response as? HTTPURLResponse else {
            throw GatewayError("无效的 HTTP 响应", resultUnknown: mutating)
        }
        let setCookieHeaders = WebVPNClient.extractSetCookieHeaders(from: http)
        if !setCookieHeaders.isEmpty,
           let responseHost = http.url?.host?.lowercased(),
           responseHost == url.host?.lowercased() {
            if useWebVPN, let vpnBase = normalizedVPN {
                if let onWebVPNCookiesRefreshed {
                    let mergedVPN = WebVPNClient.mergeCookies(existing: vpnBase, setCookieHeaders: setCookieHeaders)
                    if !mergedVPN.isEmpty, mergedVPN != vpnBase {
                        onWebVPNCookiesRefreshed(mergedVPN)
                    }
                }
                if let onOfficialCookiesRefreshed,
                   setCookieHeaders.contains(where: { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("sid=") }) {
                    let mergedOfficial = WebVPNClient.mergeCookies(existing: auth.cookie, setCookieHeaders: setCookieHeaders)
                    if !mergedOfficial.isEmpty, mergedOfficial != auth.cookie {
                        onOfficialCookiesRefreshed(mergedOfficial)
                    }
                }
            } else if !useWebVPN, let onOfficialCookiesRefreshed {
                let mergedOfficial = WebVPNClient.mergeCookies(existing: auth.cookie, setCookieHeaders: setCookieHeaders)
                if !mergedOfficial.isEmpty, mergedOfficial != auth.cookie {
                    onOfficialCookiesRefreshed(mergedOfficial)
                }
            }
        }
        if let finalURL = http.url {
            let finalPath = finalURL.path.lowercased()
            if finalPath.contains("/login") || finalPath.contains("/cas/") {
                DebugLog.warn("SHUTTLE", "gateway \(service) route=\(useWebVPN ? "webVPN" : "direct") redirected-to-login")
                throw GatewayError(
                    useWebVPN ? "WebVPN 或班车会话已过期，请重新登录" : "官方会话已过期，请重新登录",
                    code: "AUTH_EXPIRED",
                    retryable: false,
                    resultUnknown: mutating
                )
            }
        }
        if !(200...299).contains(http.statusCode) {
            let transient = http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500
            DebugLog.warn("SHUTTLE", "gateway \(service) route=\(useWebVPN ? "webVPN" : "direct") http=\(http.statusCode)")
            throw GatewayError("官方接口 HTTP \(http.statusCode)", retryable: !mutating && transient, resultUnknown: mutating && transient)
        }

        let rawText = String(data: data, encoding: .utf8) ?? ""
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if rawText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") || contentType.contains("text/html") {
                DebugLog.warn("SHUTTLE", "gateway \(service) route=\(useWebVPN ? "webVPN" : "direct") html-response")
                throw GatewayError("官方网关返回了 HTML 登录页，会话已过期，请重新登录", resultUnknown: mutating)
            }
            throw GatewayError("官方接口响应不是有效 JSON", resultUnknown: mutating)
        }

        guard let code = intValue(json["code"]) else {
            throw GatewayError("官方接口响应缺少有效 code", resultUnknown: mutating)
        }
        if code != 0 {
            let message = stringValue(json["message"]) ?? stringValue(json["msg"]) ?? stringValue(json["error"]) ?? "官方接口错误 \(code)"
            DebugLog.warn("SHUTTLE", "gateway \(service) route=\(useWebVPN ? "webVPN" : "direct") code=\(code)")
            throw GatewayError(message, code: String(code), retryable: false, resultUnknown: false)
        }
        guard let body = json["body"], !(mutating && body is NSNull) else {
            throw GatewayError("官方接口响应缺少 body", resultUnknown: mutating)
        }
        return body
    }

    func createRemoteHandoffURL(relayBaseURL: String, secret: String, handoff: PaymentHandoffData) async throws -> URL {
        guard Self.isTrustedPaymentURL(handoff.paymentUrl) else {
            throw GatewayError("支付链接未通过域名校验")
        }
        let trimmedBase = relayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty,
              trimmedBase.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }),
              let baseURL = URL(string: trimmedBase),
              baseURL.scheme?.lowercased() == "https",
              let baseHost = baseURL.host, !baseHost.isEmpty,
              baseURL.user == nil, baseURL.password == nil else {
            throw GatewayError("公网支付中转地址必须为有效的 HTTPS 地址")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = baseHost
        components.port = baseURL.port
        components.path = "/create"
        guard let endpoint = components.url else {
            throw GatewayError("公网支付中转地址无效")
        }
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else {
            throw GatewayError("请在「设置」填写公网支付中转访问密钥")
        }
        guard trimmedSecret.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            throw GatewayError("支付中转访问密钥包含非法字符，请核对设置")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(trimmedSecret)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(handoff)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await relaySession.data(for: request)
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
                throw GatewayError("公网支付中转连接超时，可先改用本机链接给自己付款", retryable: true)
            }
            throw GatewayError("连接支付中转服务失败：\(error.localizedDescription)", retryable: true)
        }
        guard let http = response as? HTTPURLResponse else {
            throw GatewayError("支付中转服务响应无效")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 { throw GatewayError("支付中转密钥错误（HTTP 401），请核对设置") }
            throw GatewayError("支付中转服务返回 HTTP \(http.statusCode)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlString = stringValue(json["url"]),
              urlString.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }),
              let resultURL = URL(string: urlString),
              resultURL.scheme?.lowercased() == "https",
              resultURL.host?.lowercased() == baseHost.lowercased(),
              (resultURL.port ?? 443) == (baseURL.port ?? 443),
              resultURL.user == nil,
              resultURL.password == nil,
              resultURL.query == nil,
              resultURL.fragment == nil,
              resultURL.path.hasPrefix("/pay/") else {
            throw GatewayError("支付中转服务返回的链接无效或域名不匹配")
        }
        let token = String(resultURL.path.dropFirst("/pay/".count))
        guard !token.isEmpty, !token.contains("/"), token != ".", !token.contains("..") else {
            throw GatewayError("支付中转服务返回的链接无效或域名不匹配")
        }
        return resultURL
    }

    func testRemoteHandoffRelay(relayBaseURL: String, secret: String) async throws {
        let trimmedBase = relayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty,
              trimmedBase.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }),
              let baseURL = URL(string: trimmedBase),
              baseURL.scheme?.lowercased() == "https",
              let baseHost = baseURL.host, !baseHost.isEmpty,
              baseURL.user == nil, baseURL.password == nil else {
            throw GatewayError("公网支付中转地址必须为有效的 HTTPS 地址")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = baseHost
        components.port = baseURL.port
        components.path = "/ping"
        guard let endpoint = components.url else {
            throw GatewayError("公网支付中转地址无效")
        }
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else {
            throw GatewayError("请在「设置」填写公网支付中转访问密钥")
        }
        guard trimmedSecret.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            throw GatewayError("支付中转访问密钥包含非法字符，请核对设置")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("Bearer \(trimmedSecret)", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await relaySession.data(for: request)
        } catch {
            throw GatewayError("连接支付中转服务失败：\(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw GatewayError("支付中转服务响应无效")
        }
        switch http.statusCode {
        case 200...299:
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["ok"] as? Bool) == true else {
                throw GatewayError("支付中转服务响应无效，请检查地址是否为支付中转 Worker")
            }
            return
        case 401:
            throw GatewayError("支付中转密钥错误（HTTP 401），请核对设置")
        case 404:
            throw GatewayError("中转地址可达，但 Worker 需重新部署以支持连通性检测")
        default:
            throw GatewayError("支付中转服务返回 HTTP \(http.statusCode)")
        }
    }

    func fetchUserInfo(
        session auth: OfficialSession,
        slot: AccountSlot,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> AccountRecord {
        let body = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.user.info",
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        guard let dict = body as? [String: Any] else { throw GatewayError("用户信息格式异常") }
        let userNo = stringValue(dict["user_no"]) ?? stringValue(dict["userNo"]) ?? ""
        guard !userNo.isEmpty else { throw GatewayError("官方登录已完成，但未返回 user_no") }
        let name = stringValue(dict["real_name"]) ?? stringValue(dict["name"]) ?? "官方账号 \(slot.rawValue)"
        let phone = stringValue(dict["phone"]) ?? stringValue(dict["mobile"]) ?? ""
        return AccountRecord(
            id: "official-\(slot.rawValue)",
            slot: slot,
            displayName: name,
            userNo: userNo,
            phone: phone,
            loggedInAt: Date()
        )
    }

    func fetchRoutes(
        session auth: OfficialSession,
        date: String,
        startSite: String? = nil,
        departTime: String? = nil,
        roadSite: String? = nil,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> RouteQueryResult {
        let startsBody = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.get_start_site_list",
            params: ["shift_date": date],
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        let startSites = stringArray(startsBody)
        let selectedStart = (startSite.flatMap { startSites.contains($0) ? $0 : nil }) ?? startSites.first ?? ""
        if selectedStart.isEmpty {
            return RouteQueryResult(startSites: startSites, departureTimes: [], roadSites: [], selectedStartSite: "", selectedDepartureTime: "", selectedRoadSite: "", routes: [])
        }

        let timeBody = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.get_shift_leave_time",
            params: [
                "shift_date": date,
                "start_site": selectedStart
            ],
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        let departureTimes = stringArray((timeBody as? [String: Any])?["shift_leave_time_list"])
        let selectedDepart = (departTime.flatMap { departureTimes.contains($0) ? $0 : nil }) ?? departureTimes.first ?? ""
        if selectedDepart.isEmpty {
            return RouteQueryResult(startSites: startSites, departureTimes: departureTimes, roadSites: [], selectedStartSite: selectedStart, selectedDepartureTime: "", selectedRoadSite: "", routes: [])
        }

        let roadsBody = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.get_road_site_list",
            params: [
                "shift_date": date,
                "shift_leave_time": selectedDepart,
                "start_site": selectedStart
            ],
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        let roadSites = stringArray(roadsBody)
        let selectedRoad = (roadSite.flatMap { roadSites.contains($0) ? $0 : nil }) ?? ""

        let listBody = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.list_shift",
            params: [
                "shift_date": date,
                "shift_leave_time": selectedDepart,
                "road_site": selectedRoad,
                "start_site": selectedStart,
                "page": "1",
                "psize": "50"
            ],
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        guard let list = (listBody as? [String: Any])?["list"] as? [[String: Any]] else {
            throw GatewayError("官方班次响应缺少 list")
        }
        let routes = list.compactMap { parseRoute($0, date: date, start: selectedStart, depart: selectedDepart, roadSite: selectedRoad) }
        return RouteQueryResult(
            startSites: startSites,
            departureTimes: departureTimes,
            roadSites: roadSites,
            selectedStartSite: selectedStart,
            selectedDepartureTime: selectedDepart,
            selectedRoadSite: selectedRoad,
            routes: routes
        )
    }

    func fetchSeats(
        session auth: OfficialSession,
        vehicleId: String,
        shiftId: String,
        shiftDirection: Int,
        date: String,
        startSiteId: String,
        endSiteId: String,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> [SeatInfo] {
        let body = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.seat",
            params: [
                "vehicle_id": vehicleId,
                "shift_id": shiftId,
                "shift_direction": String(shiftDirection),
                "shift_date": date,
                "start_site_id": startSiteId,
                "end_site_id": endSiteId
            ],
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        guard let dict = body as? [String: Any], let rows = dict["row_list"] as? [[String: Any]] else {
            throw GatewayError("官方座位响应缺少 row_list")
        }
        let storyCount = intValue(dict["story_count"]) ?? 1
        var result: [SeatInfo] = []
        let sides = ["left", "middle", "right"]

        for row in rows {
            let rowSeq = intValue(row["row_seq"]) ?? 0
            let storySeq = intValue(row["story_seq"]) ?? 1
            let doorSides = sides.filter { side in
                let block = row[side] as? [String: Any]
                return stringValue(block?["is_door"]) == "1"
            }
            let stairSides = sides.filter { side in
                let block = row[side] as? [String: Any]
                return stringValue(block?["is_stair"]) == "1"
            }
            // Official bus payloads place doors/stairs on an empty-seat side block (seat_list: []).
            // Apply row-level fallback only when the marked side has no seats; otherwise scope to that side.
            let rowHasEmptyDoorSide = doorSides.contains { side in
                let block = row[side] as? [String: Any]
                let list = block?["seat_list"] as? [[String: Any]] ?? []
                return list.isEmpty
            }
            let rowHasEmptyStairSide = stairSides.contains { side in
                let block = row[side] as? [String: Any]
                let list = block?["seat_list"] as? [[String: Any]] ?? []
                return list.isEmpty
            }

            for side in sides {
                guard let block = row[side] as? [String: Any],
                      let seatList = block["seat_list"] as? [[String: Any]] else { continue }
                let nearDoor = doorSides.contains(side) || rowHasEmptyDoorSide
                let nearEmergencyExit = stairSides.contains(side) || rowHasEmptyStairSide
                for (index, seat) in seatList.enumerated() {
                    guard let seq = intValue(seat["seat_seq"]), seq > 0 else { continue }
                    let isWindow = side == "left" ? (index == seatList.count - 1) : (side == "right" ? index == 0 : false)
                    let isAisle = side == "left" ? (index == 0 && seatList.count > 1) : (side == "right" ? (index == seatList.count - 1 && seatList.count > 1) : false)
                    let label = stringValue(seat["seat_desc"]) ?? "座位 \(seq)"
                    let baseDesc = "第\(rowSeq)排 · 第\(seq)座"
                    let officialDesc = storyCount > 1 ? "第\(storySeq)层车厢 · \(baseDesc)" : baseDesc
                    // Official production contract: bookable == "1" is available, "2" is occupied.
                    let available = stringValue(seat["bookable"]) == "1"
                    result.append(SeatInfo(
                        seq: seq,
                        label: label,
                        officialSeatDesc: officialDesc,
                        available: available,
                        row: rowSeq,
                        storySeq: storySeq,
                        side: side,
                        isWindow: isWindow,
                        isAisle: isAisle,
                        nearDoor: nearDoor,
                        nearEmergencyExit: nearEmergencyExit,
                        selectionPreference: nil
                    ))
                }
            }
        }
        return result
    }

    func bookingStatus(
        session auth: OfficialSession,
        plan: inout BookingPlan,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> BookingWindowState {
        let body = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.list_shift",
            params: [
                "shift_date": plan.date,
                "shift_leave_time": plan.depart,
                "road_site": plan.roadSite.isEmpty ? plan.endSite : plan.roadSite,
                "start_site": plan.startSite,
                "page": "1",
                "psize": "50"
            ],
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        guard let list = (body as? [String: Any])?["list"] as? [[String: Any]] else {
            throw GatewayError("官方班次响应缺少 list")
        }
        guard let shift = list.first(where: { stringValue($0["shift_id"]) == plan.shiftId }) else {
            throw GatewayError("官方班次已不存在，未提交预约", code: "SHIFT_NOT_FOUND")
        }
        let enabled = stringValue(shift["vehicle_enable_book"]) == "1"
        let bookedUp = stringValue(shift["shift_booked_up"]) == "1"
        let expired = stringValue(shift["shift_expire"]) == "1"
        let canMend = stringValue(shift["can_mend"]) ?? ""
        let exceeds = stringValue(shift["exceed_book_time"]) ?? ""
        if !canMend.isEmpty { plan.canMendCode = canMend }
        let beforePlannedOpening = Date() < plan.officialOpenAt

        if expired { throw GatewayError("官方班次已过期，未提交预约", code: "SHIFT_EXPIRED") }
        if bookedUp {
            // Before the predicted opening the official side may temporarily
            // report no sellable inventory. Treat that as waiting so an early
            // grab can keep trying instead of failing at the first probe.
            if beforePlannedOpening { return .waiting }
            throw GatewayError("官方班次已约满，未提交预约", code: "SHIFT_BOOKED_UP")
        }
        if !enabled || (stringValue(shift["shift_enable_book_today"]) ?? "1") == "2" {
            if beforePlannedOpening { return .waiting }
            throw GatewayError("官方当前未开放或已禁止该班次预约，未提交预约", code: "BOOKING_NOT_ALLOWED")
        }
        if canMend == "2" && exceeds == "2" {
            if beforePlannedOpening { return .waiting }
            throw GatewayError("官方班次预约窗口已关闭，未提交预约", code: "BOOKING_WINDOW_CLOSED")
        }
        if canMend == "2" && exceeds == "1" { return .waiting }
        // Deliberately do NOT block on Date() < plan.officialOpenAt here. The
        // official gateway is authoritative: if it already reports OPEN before
        // the calculated departure-minus-20-minutes point, submit immediately.
        if canMend == "2" && !["1", "2"].contains(exceeds) {
            throw GatewayError("官方当前未开放或已禁止该班次预约，未提交预约", code: "BOOKING_NOT_ALLOWED")
        }
        return .open
    }

    func prepareBooking(
        session auth: OfficialSession,
        account: AccountRecord,
        plan: BookingPlan,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> PreparedBooking {
        async let userBody = gateway(
            session: auth,
            service: "web.whimbrel.usns.user.info",
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        async let fareBody = gateway(
            session: auth,
            service: "web.whimbrel.usns.fare.detail",
            params: [
                "vehicle_id": plan.vehicleId,
                "shift_direction": String(plan.shiftDirection),
                "start_site_num": String(plan.startSiteNum),
                "end_site_num": String(plan.endSiteNum)
            ],
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        let (u, f) = try await (userBody, fareBody)
        let uDict = u as? [String: Any]
        let fDict = f as? [String: Any]
        guard let liveUserNo = stringValue(uDict?["user_no"]) ?? stringValue(uDict?["userNo"]), !liveUserNo.isEmpty else {
            throw GatewayError("官方会话用户信息缺失，请重新登录")
        }
        return PreparedBooking(
            userNo: liveUserNo,
            phone: stringValue(uDict?["phone"]) ?? stringValue(uDict?["mobile"]) ?? account.phone,
            fareFen: intValue(fDict?["fare"])
        )
    }

    func book(
        session auth: OfficialSession,
        account: AccountRecord,
        plan: BookingPlan,
        seat: SeatInfo,
        prepared: PreparedBooking,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws -> BookingResult {
        var params: [String: String] = [
            "vehicle_id": plan.vehicleId,
            "shift_id": plan.shiftId,
            "shift_direction": String(plan.shiftDirection),
            "shift_date": plan.date,
            "start_site_id": plan.startSiteId,
            "end_site_id": plan.endSiteId,
            "start_site_num": String(plan.startSiteNum),
            "end_site_num": String(plan.endSiteNum),
            "passenger_user_no": prepared.userNo,
            "passenger_user_phone": prepared.phone,
            "notify_time": "900",
            "is_mend": plan.canMendCode.isEmpty ? "2" : plan.canMendCode,
            "seat_seq": String(seat.seq),
            "seat_desc": seat.officialSeatDesc,
            "charge_way": "7",
            "front_url": Self.paymentFrontURL
        ]
        if let fare = prepared.fareFen {
            params["fare"] = String(fare)
        }
        let body = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.add",
            params: params,
            mutating: true,
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
        guard let order = body as? [String: Any] else {
            throw GatewayError("官方下单响应格式异常", resultUnknown: true)
        }
        let prepay = order["prepay"] as? [String: Any]
        let formDict = (prepay?["form_data"] as? [String: Any]) ?? (order["form_data"] as? [String: Any])
        let paymentUrl = stringValue(prepay?["trade_url"])
            ?? stringValue(prepay?["pay_url"])
            ?? stringValue(order["trade_url"])
            ?? stringValue(order["pay_url"])
            ?? stringValue(formDict?["trade_url"])
            ?? stringValue(formDict?["pay_url"])

        let formData: GatewayFormFields?
        if let formDict,
           let partnerid = stringValue(formDict["partnerid"]) ?? stringValue(formDict["partnerId"]),
           let jsonData = stringValue(formDict["jsonData"]) ?? stringValue(formDict["json_data"]),
           let sign = stringValue(formDict["sign"]),
           !partnerid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !jsonData.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !sign.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            formData = GatewayFormFields(partnerid: partnerid, jsonData: jsonData, sign: sign)
        } else {
            formData = nil
        }

        let orderId = stringValue(order["order_id"])
            ?? stringValue(order["order_no"])
            ?? stringValue(order["reservation_id"])
            ?? stringValue((order["reservation"] as? [String: Any])?["reservation_id"])

        var handoff: PaymentHandoffData?
        var paymentError: String?
        if let paymentUrl {
            if !Self.isTrustedPaymentURL(paymentUrl) {
                paymentError = "官方返回了未验证的支付域名，已阻止跳转"
            } else if Self.paymentNeedsGatewayFields(paymentUrl) && formData == nil {
                paymentError = "该官方支付页需要完整 POST 表单字段，当前订单缺失"
            } else {
                handoff = PaymentHandoffData(paymentUrl: paymentUrl, formData: formData)
            }
        } else {
            paymentError = "官方未返回可用支付目标，请前往官方账号核对支付"
        }
        return BookingResult(orderId: orderId, paymentHandoff: handoff, paymentError: paymentError, fareFen: prepared.fareFen)
    }

    func cancelReservation(
        session auth: OfficialSession,
        reservationId: String,
        viaWebVPN: Bool = false,
        webVPNCookieHeader: String? = nil,
        onWebVPNCookiesRefreshed: ((String) -> Void)? = nil,
        onOfficialCookiesRefreshed: ((String) -> Void)? = nil
    ) async throws {
        let trimmed = reservationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GatewayError("缺少官方订单号，无法取消预约")
        }
        _ = try await gateway(
            session: auth,
            service: "web.whimbrel.usns.reservation.vehicle.cancel",
            params: ["reservation_id": trimmed],
            mutating: true,
            viaWebVPN: viaWebVPN,
            webVPNCookieHeader: webVPNCookieHeader,
            onWebVPNCookiesRefreshed: onWebVPNCookiesRefreshed,
            onOfficialCookiesRefreshed: onOfficialCookiesRefreshed
        )
    }

    private func parseRoute(_ item: [String: Any], date: String, start: String, depart: String, roadSite: String) -> RouteShift? {
        guard let shiftId = stringValue(item["shift_id"]),
              let vehicleId = stringValue(item["vehicle_id"]),
              let rawSites = item["site_list"] as? [[String: Any]] else { return nil }

        struct SiteItem { let id: String; let name: String; let siteNum: Int; let type: Int }
        let sites: [SiteItem] = rawSites.compactMap { site in
            guard let id = stringValue(site["id"]),
                  let name = stringValue(site["name"]),
                  let num = intValue(site["site_num"]) else { return nil }
            return SiteItem(id: id, name: name, siteNum: num, type: intValue(site["type"]) ?? 0)
        }
        guard let startItem = sites.first(where: { $0.name == start }) ?? sites.first,
              let endItem = sites.first(where: { $0.name == roadSite }) ?? sites.last(where: { $0.type == 3 }) ?? sites.last else {
            return nil
        }
        let leaveTime = stringValue(item["shift_leave_time"]) ?? depart
        let openDate = BeijingTime.plannedOpeningDate(date: date, depart: leaveTime)
        let beforePlannedOpening = openDate.map { Date() < $0 } ?? false
        let canMend = stringValue(item["can_mend"]) ?? ""
        let exceeds = stringValue(item["exceed_book_time"]) ?? ""
        let shiftEnableBookToday = (stringValue(item["shift_enable_book_today"]) ?? "1") != "2"
        let vehicleEnableBook = stringValue(item["vehicle_enable_book"]) == "1"
        // Early-grab support: trust the official state when it already reports
        // open before departure-minus-20-minutes. Locally-clock-based waiting is
        // only a fallback for ambiguous "not yet released" payloads.
        let awaitingOfficialRelease = (canMend == "2" && ["1", "2"].contains(exceeds))
        let temporaryDisabled = beforePlannedOpening && (!vehicleEnableBook || !shiftEnableBookToday)
        let bookingWindowNotOpen = awaitingOfficialRelease || temporaryDisabled
        let bookingWindowClosed = !beforePlannedOpening && canMend == "2" && exceeds == "2"
        let vehicleName = stringValue(item["vehicle_name"]) ?? startItem.name

        return RouteShift(
            id: shiftId,
            shiftId: shiftId,
            vehicleId: vehicleId,
            shiftDirection: intValue(item["shift_direction"]) ?? 0,
            canMendCode: canMend,
            date: date,
            depart: leaveTime,
            label: "\(vehicleName) · \(startItem.name) → \(endItem.name)",
            startSite: startItem.name,
            endSite: endItem.name,
            roadSite: roadSite,
            startSiteId: startItem.id,
            endSiteId: endItem.id,
            startSiteNum: startItem.siteNum,
            endSiteNum: endItem.siteNum,
            vehicleName: vehicleName,
            availableCount: intValue(item["vehicle_avail_book_count"]) ?? 0,
            canBook: vehicleEnableBook,
            officialOpenAt: openDate,
            bookingWindowNotOpen: bookingWindowNotOpen,
            bookingWindowClosed: bookingWindowClosed,
            shiftEnableBookToday: shiftEnableBookToday,
            shiftExpired: stringValue(item["shift_expire"]) == "1",
            shiftBookedUp: stringValue(item["shift_booked_up"]) == "1"
        )
    }

    private func stringValue(_ value: Any?) -> String? {
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.stringValue }
        return nil
    }

    private func intValue(_ value: Any?) -> Int? {
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            if CFGetTypeID(n) == CFNumberGetTypeID(), !CFNumberIsFloatType(n) {
                guard n.compare(NSNumber(value: Int.min)) != .orderedAscending,
                      n.compare(NSNumber(value: Int.max)) != .orderedDescending else { return nil }
                return n.intValue
            }
            let d = n.doubleValue
            guard d.isFinite, d.rounded(.towardZero) == d,
                  d >= Double(Int.min), d < Double(Int.max) else { return nil }
            return Int(d)
        }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private func stringArray(_ value: Any?) -> [String] {
        guard let arr = value as? [Any] else { return [] }
        return arr.compactMap { stringValue($0) }
    }
}

import Foundation

enum LibraryError: Error, LocalizedError {
    case authRequired
    case tokenExpired
    case apiError(code: Int, message: String)
    case seatUnavailable(String)
    case network(String)
    case invalidResponse(detail: String? = nil)
    case cryptoFailed(String)

    var errorDescription: String? {
        switch self {
        case .authRequired: return "请重新登录图书馆"
        case .tokenExpired: return "图书馆登录凭据已过期"
        case .apiError(_, let message), .seatUnavailable(let message),
             .network(let message), .cryptoFailed(let message): return message
        case .invalidResponse(let detail):
            let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                return "图书馆响应格式无效（\(trimmed)）"
            }
            return "图书馆响应格式无效"
        }
    }

    var isRetryableSeatConflict: Bool {
        let message: String
        switch self {
        case .apiError(_, let value), .seatUnavailable(let value): message = value
        default: return false
        }
        // An existing reservation for this account also blocks other seats.
        if ["已有预约", "已经有预约", "已有有效预约", "已存在预约", "已有未结束", "已有未完成"].contains(where: message.contains) {
            return false
        }
        return ["已被预约", "已被占用", "占用", "冲突", "状态异常", "不可预约"].contains(where: message.contains)
    }
}

struct LibraryPublicKey: Codable, Equatable {
    var publicKey: String
    var nonceStr: String
}

struct LibraryReservationResponse: Equatable {
    var uuid: String?
    var resvId: Int?
    var message: String
}

final class LibraryClient {
    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let session: URLSession
    private let ownsSession: Bool
    private let floorplans = NSCache<NSNumber, NSData>()
    var onCookiesRefreshed: ((String) -> Void)?

    init(session: URLSession? = nil) {
        if let session = session {
            self.session = session
            ownsSession = false
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = 20
            configuration.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: configuration, delegate: RedirectDelegate(), delegateQueue: nil)
            ownsSession = true
        }
        floorplans.totalCostLimit = 30 * 1024 * 1024
    }

    deinit {
        if ownsSession { session.invalidateAndCancel() }
    }

    func fetchUserInfo(cookieHeader: String, viaWebVPN: Bool = true) async throws -> (user: LibraryUserInfo, serverDate: Date?) {
        let (object, response) = try await request("auth/userInfo", cookieHeader: cookieHeader, viaWebVPN: viaWebVPN)
        let user: LibraryUserInfo = try decode(object["data"])
        return (user, Self.parseHTTPDate(response.value(forHTTPHeaderField: "Date")))
    }

    /// Triggers official `loginMode: 2` CAS SSO (`/ic-web/auth/address`) using the existing WebVPN session
    /// so Wengine binds the backend `ic-cookie` without forcing manual login when CAS TGC is still active.
    func bootstrapCASLogin(cookieHeader: String, viaWebVPN: Bool = true) async throws -> String {
        let normalized = WebVPNClient.normalizeCookieHeader(cookieHeader)
        guard !normalized.isEmpty else { throw LibraryError.authRequired }
        let directRoot = "https://\(WebVPNTargetHost.library.rawValue)"
        let (object, _) = try await request(
            "auth/address",
            query: [
                URLQueryItem(name: "finalAddress", value: directRoot),
                URLQueryItem(name: "errPageUrl", value: "\(directRoot)/#/error"),
                URLQueryItem(name: "manager", value: "false"),
                URLQueryItem(name: "consoleType", value: "16")
            ],
            cookieHeader: normalized,
            viaWebVPN: viaWebVPN
        )
        let libraryBaseURL = WebVPNURLRewriter.targetBaseURL(for: .library, viaWebVPN: viaWebVPN)
        guard let rawTarget = (object["data"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTarget.isEmpty,
              var currentURL = Self.resolveSSOTargetURL(rawTarget, relativeTo: libraryBaseURL, viaWebVPN: viaWebVPN) else {
            throw LibraryError.authRequired
        }

        let cookieHost = viaWebVPN ? "webvpn.bucm.edu.cn" : WebVPNTargetHost.library.rawValue
        var currentCookie = normalized
        var previousReferer = libraryBaseURL.absoluteString

        // Follow redirects manually on `session` so every hop is host-validated, rewritten through WebVPN
        // when required, and testable via injected URLSession/URLProtocol without extra cookie stores.
        for _ in 0..<8 {
            try Task.checkCancellation()
            var ssoRequest = URLRequest(url: currentURL)
            ssoRequest.httpMethod = "GET"
            ssoRequest.setValue(previousReferer, forHTTPHeaderField: "Referer")
            if currentURL.host?.lowercased() == cookieHost, !currentCookie.isEmpty {
                ssoRequest.setValue(currentCookie, forHTTPHeaderField: "Cookie")
            }

            let urlResponse: URLResponse
            do {
                (_, urlResponse) = try await session.data(for: ssoRequest)
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                throw LibraryError.network("图书馆 SSO 网络请求失败，请稍后重试")
            }

            guard let response = urlResponse as? HTTPURLResponse else {
                throw LibraryError.invalidResponse(detail: "SSO 响应异常")
            }

            if let responseURL = response.url, responseURL.host?.lowercased() == cookieHost {
                var headers: [String: String] = [:]
                for (key, value) in response.allHeaderFields {
                    if let keyString = key as? String, let valueString = value as? String {
                        headers[keyString] = valueString
                    }
                }
                let setCookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: responseURL)
                    .filter { cookie in
                        let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                        return domain == cookieHost
                    }
                if !setCookies.isEmpty {
                    let appended = setCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                    currentCookie = WebVPNClient.normalizeCookieHeader("\(currentCookie); \(appended)")
                }
            }

            guard (300..<400).contains(response.statusCode) else {
                break
            }
            guard let location = response.value(forHTTPHeaderField: "Location")?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !location.isEmpty,
                  let nextURL = Self.resolveSSOTargetURL(location, relativeTo: currentURL, viaWebVPN: viaWebVPN) else {
                throw LibraryError.authRequired
            }
            previousReferer = currentURL.absoluteString
            currentURL = nextURL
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

    func fetchSeatMenu(cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> [LibraryFloor] {
        let (object, _) = try await request("seatMenu", cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        return try decode(list(object["data"]))
    }

    func fetchRoomMenu(cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> [LibraryStudyRoomKind] {
        let (object, _) = try await request("roomMenu", cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        return try decode(list(object["data"]))
    }

    func fetchSeats(roomId: Int, date: String, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> [LibrarySeat] {
        let (object, _) = try await request("reserve", query: [
            URLQueryItem(name: "roomIds", value: String(roomId)),
            URLQueryItem(name: "resvDates", value: LibraryOpeningRule.compactDateString(from: date)),
            URLQueryItem(name: "sysKind", value: "8")
        ], cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        let values = try list(object["data"], context: "reserve(seat)").map { value -> [String: Any] in
            guard var seat = value as? [String: Any] else {
                throw LibraryError.invalidResponse(detail: "座位条目格式无效")
            }
            seat["resvInfo"] = try slots(seat["resvInfo"], context: "seat.resvInfo")
            return seat
        }
        return try decode(values, context: "seats")
    }

    func fetchStudyRooms(kindId: Int, date: String, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> [LibraryStudyRoom] {
        let (object, _) = try await request("reserve", query: [
            URLQueryItem(name: "sysKind", value: "1"),
            URLQueryItem(name: "resvDates", value: LibraryOpeningRule.compactDateString(from: date)),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pageSize", value: "20"),
            URLQueryItem(name: "kindIds", value: String(kindId))
        ], cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        let values = try list(object["data"], context: "reserve(studyRoom)").map { value -> [String: Any] in
            guard var room = value as? [String: Any] else {
                throw LibraryError.invalidResponse(detail: "研讨间条目格式无效")
            }
            room["resvInfo"] = try slots(room["resvInfo"], context: "studyRoom.resvInfo")
            return room
        }
        return try decode(values, context: "studyRooms")
    }

    func fetchFloorplanPath(roomId: Int, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> String? {
        let (object, _) = try await request("sysInfo", query: [
            URLQueryItem(name: "sysType", value: "2"),
            URLQueryItem(name: "sysValue", value: String(roomId)),
            URLQueryItem(name: "sysKind", value: "16")
        ], cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        if object["data"] == nil || object["data"] is NSNull { return nil }
        guard let data = object["data"] as? [String: Any] else {
            throw LibraryError.invalidResponse(detail: "sysInfo.data")
        }
        guard let content = data["content"], !(content is NSNull) else { return nil }
        guard let path = content as? String else {
            throw LibraryError.invalidResponse(detail: "sysInfo.content")
        }
        return path.isEmpty ? nil : path
    }

    func fetchFloorplanImageData(roomId: Int, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> Data {
        let cacheKey = NSNumber(value: roomId)
        if let cached = floorplans.object(forKey: cacheKey) { return cached as Data }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("LibraryFloorplans", isDirectory: true)
        let file = directory?.appendingPathComponent("room_\(roomId).jpg")
        if let file = file, let cached = try? Data(contentsOf: file), Self.isImage(cached) {
            floorplans.setObject(cached as NSData, forKey: cacheKey, cost: cached.count)
            return cached
        }
        guard let path = try await fetchFloorplanPath(roomId: roomId, cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN) else {
            throw LibraryError.invalidResponse(detail: "平面图路径为空")
        }
        let data = try await downloadImage(path: path, cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        floorplans.setObject(data as NSData, forKey: cacheKey, cost: data.count)
        if let directory = directory, let file = file {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            try? data.write(to: file, options: .atomic)
        }
        return data
    }

    func fetchStudyRoomPhotoData(roomSn: String, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> Data? {
        let (object, _) = try await request("pad/picture", query: [URLQueryItem(name: "roomNo", value: roomSn)],
            cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        var value = object["data"]
        if let entries = value as? [Any] { value = entries.first }
        if let entry = value as? [String: Any] {
            value = ["picPath", "picture", "path", "url", "content"].compactMap { key in
                let raw = entry[key]
                return (raw == nil || raw is NSNull) ? nil : raw
            }.first
        }
        guard let value = value, !(value is NSNull) else { return nil }
        guard let path = value as? String else {
            throw LibraryError.invalidResponse(detail: "pad/picture")
        }
        if path.isEmpty { return nil }
        return try await downloadImage(path: path, cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
    }

    func searchMembers(keyword: String, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> [LibraryMemberCandidate] {
        let (object, _) = try await request("account/getMembers", query: [
            URLQueryItem(name: "key", value: keyword),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pageNum", value: "10")
        ], cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        guard let data = object["data"], !(data is NSNull) else { return [] }
        return try decode(list(data))
    }

    func fetchPublicKey(cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> (key: LibraryPublicKey, serverDate: Date?) {
        let (object, response) = try await request("login/publicKey", cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        let key: LibraryPublicKey = try decode(object["data"])
        return (key, Self.parseHTTPDate(response.value(forHTTPHeaderField: "Date")))
    }

    func reserveSeat(accNo: Int, devId: Int, beginTime: String, endTime: String, memo: String = "", publicKey: LibraryPublicKey? = nil, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> LibraryReservationResponse {
        let pk: LibraryPublicKey
        if let publicKey = publicKey {
            pk = publicKey
        } else {
            pk = try await fetchPublicKey(cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN).key
        }
        let aesKey = LibraryCrypto.generateAESKey(length: 16)
        let encryptVlaue: String
        let resvDevEncrypts: [String]
        do {
            encryptVlaue = try LibraryCrypto.encryptAESKeyWithRSA(aesKey, spkiBase64PublicKey: pk.publicKey)
            resvDevEncrypts = [try LibraryCrypto.encryptSeatDevId(devId, aesKey: aesKey)]
        } catch {
            throw LibraryError.cryptoFailed(error.localizedDescription)
        }
        let payload: [String: Any] = [
            "sysKind": 8, "appAccNo": accNo, "memberKind": 1, "resvMember": [accNo],
            "resvBeginTime": beginTime, "resvEndTime": endTime, "testName": "", "captcha": "",
            "resvProperty": 0, "resvDev": [0], "encryptVlaue": encryptVlaue,
            "resvDevEncrypts": resvDevEncrypts, "memo": memo
        ]
        let (object, _) = try await request("reserve/seat", body: payload, cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        return reservationResponse(object)
    }

    func reserveStudyRoom(accNo: Int, memberAccNos: [Int], devId: Int, beginTime: String, endTime: String, theme: String = "", memo: String = "", cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> LibraryReservationResponse {
        var members = [accNo]
        for member in memberAccNos where !members.contains(member) { members.append(member) }
        let payload: [String: Any] = [
            "sysKind": 1, "appAccNo": accNo, "memberKind": members.count > 1 ? 2 : 1,
            "resvMember": members, "resvDev": [devId], "resvBeginTime": beginTime,
            "resvEndTime": endTime, "testName": theme, "captcha": "", "memo": memo,
            "resvKind": 2, "resvProperty": 0, "appUrl": "", "addServices": [String]()
        ]
        let (object, _) = try await request("reserve", body: payload, cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        return reservationResponse(object)
    }

    func fetchMyReservations(beginDate: String, endDate: String, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws -> [LibraryReservationItem] {
        let (object, _) = try await request("reserve/resvInfo", query: [
            URLQueryItem(name: "beginDate", value: beginDate),
            URLQueryItem(name: "endDate", value: endDate),
            URLQueryItem(name: "needStatus", value: "8582"),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pageNum", value: "20"),
            URLQueryItem(name: "orderKey", value: "gmt_create"),
            URLQueryItem(name: "orderModel", value: "desc")
        ], cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        return try decode(list(object["data"]))
    }

    func endReservationEarly(uuid: String, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws {
        _ = try await request("reserve/endAhaed", body: ["uuid": uuid], cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
    }

    func cancelReservation(uuid: String, cookieHeader: String, token: String, viaWebVPN: Bool = true) async throws {
        _ = try await request("reserve/delete", body: ["uuid": uuid], cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
    }

    private static let httpDateLock = NSLock()
    private static let httpDateFormatters: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss 'GMT'",
        "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
        "EEE MMM d HH:mm:ss yyyy"
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        formatter.dateFormat = format
        return formatter
    }

    static func parseHTTPDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        httpDateLock.lock()
        defer { httpDateLock.unlock() }
        // RFC 7231 recipients also accept the two obsolete HTTP-date formats.
        for formatter in httpDateFormatters {
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }

    private func request(
        _ path: String,
        query: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        cookieHeader: String,
        token: String = "",
        viaWebVPN: Bool
    ) async throws -> ([String: Any], HTTPURLResponse) {
        let baseURL = WebVPNURLRewriter.targetBaseURL(for: .library, viaWebVPN: viaWebVPN)
        guard var components = URLComponents(url: baseURL.appendingPathComponent("ic-web/" + path), resolvingAgainstBaseURL: false) else {
            throw LibraryError.invalidResponse(detail: path)
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw LibraryError.invalidResponse(detail: path) }
        var request = makeRequest(url, cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        if let body = body {
            request.httpMethod = "POST"
            request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
            var origin = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            origin?.path = ""
            origin?.query = nil
            if let originString = origin?.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
               !originString.isEmpty {
                request.setValue(originString, forHTTPHeaderField: "Origin")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let startedAt = Date()
        let method = request.httpMethod ?? "GET"
        let hasToken = !token.isEmpty
        let hasCookie = !cookieHeader.isEmpty
        let (data, response) = try await perform(request)
        if viaWebVPN,
           let onCookiesRefreshed,
           let responseHost = response.url?.host?.lowercased(),
           responseHost == url.host?.lowercased() {
            let normalizedCookie = WebVPNClient.normalizeCookieHeader(cookieHeader)
            let setCookieHeaders = WebVPNClient.extractSetCookieHeaders(from: response)
            if !normalizedCookie.isEmpty, !setCookieHeaders.isEmpty {
                let merged = WebVPNClient.mergeCookies(existing: normalizedCookie, setCookieHeaders: setCookieHeaders)
                if !merged.isEmpty, merged != normalizedCookie {
                    onCookiesRefreshed(merged)
                }
            }
        }
        let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            DebugLog.error("LIB", "\(method) \(path) HTTP \(response.statusCode) \(elapsedMs)ms 非JSON hasToken=\(hasToken) hasCookie=\(hasCookie)")
            throw LibraryError.invalidResponse(detail: "\(path) 非 JSON")
        }
        guard let code = Self.integer(object["code"]) else {
            DebugLog.error("LIB", "\(method) \(path) HTTP \(response.statusCode) \(elapsedMs)ms 缺少code keys=\(object.keys.sorted().joined(separator: ","))")
            throw LibraryError.invalidResponse(detail: "\(path) 缺少 code")
        }
        let message = (object["message"] as? String) ?? (object["msg"] as? String) ?? ""
        if code == 30001 || code == 30002 || message.contains("未登录") || message.contains("未登陆") {
            DebugLog.warn("LIB", "\(method) \(path) HTTP \(response.statusCode) \(elapsedMs)ms 需登录 code=\(code) msg=\(message) hasToken=\(hasToken)")
            throw LibraryError.authRequired
        }
        guard code == 0 || code == 200 else {
            DebugLog.warn("LIB", "\(method) \(path) HTTP \(response.statusCode) \(elapsedMs)ms code=\(code) msg=\(message)")
            if message.lowercased().contains("token") && ["过期", "失效", "expired", "invalid"].contains(where: message.lowercased().contains) {
                throw LibraryError.tokenExpired
            }
            let error = LibraryError.apiError(code: code, message: message.isEmpty ? "图书馆请求失败（\(code)）" : message)
            if error.isRetryableSeatConflict { throw LibraryError.seatUnavailable(message) }
            throw error
        }
        DebugLog.info("LIB", "\(method) \(path) HTTP \(response.statusCode) \(elapsedMs)ms code=\(code) msg=\(message) hasToken=\(hasToken)")
        return (object, response)
    }

    private func makeRequest(_ url: URL, cookieHeader: String, token: String, viaWebVPN: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("1", forHTTPHeaderField: "lan")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(WebVPNURLRewriter.targetBaseURL(for: .library, viaWebVPN: viaWebVPN).absoluteString, forHTTPHeaderField: "Referer")
        if viaWebVPN { request.setValue(WebVPNClient.normalizeCookieHeader(cookieHeader), forHTTPHeaderField: "Cookie") }
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "token") }
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let result: URLResponse
        do {
            (data, result) = try await session.data(for: request)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            // Transport descriptions can contain URLs or credentials.
            throw LibraryError.network("图书馆网络请求失败，请稍后重试")
        }
        guard let response = result as? HTTPURLResponse else {
            throw LibraryError.invalidResponse(detail: "非 HTTP 响应")
        }
        let location = response.value(forHTTPHeaderField: "Location") ?? ""
        let destination = URL(string: location, relativeTo: response.url)?.absoluteURL
        if response.statusCode == 401 || response.statusCode == 403 ||
            Self.isLoginURL(response.url) || Self.isLoginURL(destination) {
            DebugLog.warn("LIB", "perform \(request.httpMethod ?? "GET") \(request.url?.path ?? "") HTTP \(response.statusCode) 触发登录跳转 loc=\(location)")
            throw LibraryError.authRequired
        }
        let prefix = String(decoding: data.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if response.mimeType?.lowercased().contains("html") == true ||
            prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html") ||
            prefix.hasPrefix("<head") || prefix.hasPrefix("<body") {
            DebugLog.warn("LIB", "perform \(request.httpMethod ?? "GET") \(request.url?.path ?? "") HTTP \(response.statusCode) 返回HTML mime=\(response.mimeType ?? "")")
            throw LibraryError.authRequired
        }
        guard (200..<300).contains(response.statusCode) else {
            throw LibraryError.network("图书馆请求失败（HTTP \(response.statusCode)）")
        }
        return (data, response)
    }

    private static func isLoginURL(_ url: URL?) -> Bool {
        guard let url = url else { return false }
        let path = url.path.lowercased()
        if path.contains("/ic-web/") { return false }
        return url.host?.lowercased() == WebVPNTargetHost.cas.rawValue ||
            path.contains("/cas/") || path.hasSuffix("/login") || path.contains("/login/") ||
            path.contains("/authserver/")
    }

    private func downloadImage(path: String, cookieHeader: String, token: String, viaWebVPN: Bool) async throws -> Data {
        let baseURL = WebVPNURLRewriter.targetBaseURL(for: .library, viaWebVPN: viaWebVPN)
        guard let decoded = path.removingPercentEncoding else {
            throw LibraryError.invalidResponse(detail: "图片路径编码")
        }
        var relative = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        while relative.hasPrefix("/") { relative.removeFirst() }
        if relative.hasPrefix("ic-web/") { relative.removeFirst("ic-web/".count) }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty, !relative.contains(":"), !relative.contains("\\"),
              !parts.contains(".."), !parts.contains(".") else {
            throw LibraryError.invalidResponse(detail: "图片路径无效")
        }
        // Encode each segment once so existing escapes and spaces both resolve correctly.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/%?#")
        let encoded = try parts.map { part -> String in
            guard let value = String(part).addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw LibraryError.invalidResponse(detail: "图片路径转义")
            }
            return value
        }.joined(separator: "/")
        guard let url = URL(string: "ic-web/" + encoded, relativeTo: baseURL)?.absoluteURL else {
            throw LibraryError.invalidResponse(detail: "图片地址无效")
        }
        var request = makeRequest(url, cookieHeader: cookieHeader, token: token, viaWebVPN: viaWebVPN)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, _) = try await perform(request)
        guard Self.isImage(data) else {
            throw LibraryError.invalidResponse(detail: "图片内容无效")
        }
        return data
    }

    private static func isImage(_ data: Data) -> Bool {
        let bytes = Array(data.prefix(12))
        if bytes.starts(with: [0xff, 0xd8, 0xff]) { return true }
        if bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return true }
        if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) { return true }
        if bytes.starts(with: [0x42, 0x4d]) { return true }
        return bytes.count == 12 && bytes.starts(with: Array("RIFF".utf8)) && Array(bytes[8..<12]) == Array("WEBP".utf8)
    }

    private func decode<T: Decodable>(_ value: Any?, context: String = "") throws -> T {
        let prefix = context.isEmpty ? "" : "\(context)："
        guard let value = value, !(value is NSNull) else {
            throw LibraryError.invalidResponse(detail: "\(prefix)data 为空")
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            return try JSONDecoder().decode(T.self, from: data)
        } catch let decodingError as DecodingError {
            let reason = Self.describeDecodingError(decodingError)
            throw LibraryError.invalidResponse(detail: "\(prefix)\(reason)")
        } catch {
            throw LibraryError.invalidResponse(detail: "\(prefix)字段不匹配")
        }
    }

    private static func describeDecodingError(_ error: DecodingError) -> String {
        func formatPath(_ path: [CodingKey]) -> String {
            path.isEmpty ? "根节点" : path.map { $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let ctx):
            return "缺少字段 \(formatPath(ctx.codingPath + [key]))"
        case .typeMismatch(let type, let ctx):
            return "类型不符 \(formatPath(ctx.codingPath))(\(type))"
        case .valueNotFound(let type, let ctx):
            return "空值 \(formatPath(ctx.codingPath))(\(type))"
        case .dataCorrupted(let ctx):
            return "数据异常 \(formatPath(ctx.codingPath))"
        @unknown default:
            return "字段不匹配"
        }
    }

    private func list(_ value: Any?, context: String = "") throws -> [Any] {
        if value == nil || value is NSNull { return [] }
        if let values = value as? [Any] { return values }
        if let object = value as? [String: Any] {
            for key in ["records", "rows", "list", "data"] {
                if let values = object[key] as? [Any] { return values }
            }
        }
        let label = context.isEmpty ? "列表" : context
        throw LibraryError.invalidResponse(detail: "\(label)非数组")
    }

    private func slots(_ value: Any?, context: String = "") throws -> [[String: Any]] {
        if value == nil || value is NSNull { return [] }
        return try list(value, context: context).enumerated().map { index, value in
            guard var slot = value as? [String: Any] else {
                throw LibraryError.invalidResponse(detail: "\(context)条目异常")
            }
            if slot["id"] == nil || slot["id"] is NSNull {
                slot["id"] = (slot["uuid"] as? String) ?? Self.integer(slot["resvId"]).map { String($0) } ?? String(index)
            } else if let number = slot["id"] as? NSNumber {
                slot["id"] = number.stringValue
            }
            return slot
        }
    }

    private func reservationResponse(_ object: [String: Any]) -> LibraryReservationResponse {
        let data = object["data"] as? [String: Any]
        return LibraryReservationResponse(
            uuid: (data?["uuid"] as? String) ?? (object["data"] as? String),
            resvId: Self.integer(data?["resvId"]),
            message: (object["message"] as? String) ?? (object["msg"] as? String) ?? "预约成功"
        )
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}

import Foundation

enum BookingWindowState {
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

    init(timeout: TimeInterval = 5.0) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2.0
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        self.session = URLSession(configuration: config)
    }

    static func isTrustedPaymentURL(_ urlString: String?) -> Bool {
        guard let urlString, let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return trustedPaymentHosts.contains { allowed in
            host == allowed || host.hasSuffix(".\(allowed)")
        }
    }

    static func paymentNeedsGatewayFields(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        return host == "pay.bucm.edu.cn" && (path.hasSuffix("/paypreservice/showselect") || path.hasSuffix("/paypreservice/showselect/"))
    }

    static func parseSessionInput(_ raw: String) throws -> OfficialSession {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(?i)cookie\s*:\s*"#, with: "", options: .regularExpression)
        guard !trimmed.isEmpty else { throw GatewayError("请粘贴官方 Cookie 或 sid") }
        if !trimmed.contains("=") {
            guard isValidSid(trimmed) else { throw GatewayError("sid 格式无效") }
            return OfficialSession(sid: trimmed, cookie: "sid=\(trimmed)")
        }
        var pairs: [(String, String)] = []
        var byName: [String: String] = [:]
        for part in trimmed.split(separator: ";") {
            let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = text.firstIndex(of: "=") else { continue }
            let name = String(text[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(text[text.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !value.isEmpty {
                pairs.append((name, value))
                byName[name] = value
            }
        }
        guard let sid = extractSid(from: byName) else {
            throw GatewayError("未找到官方 sid，请确认已复制完整的 zhhq.bucm.edu.cn Cookie")
        }
        let cookieHeader = pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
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
        !sid.isEmpty && sid.count <= 4096 && !sid.contains(";") && !sid.contains("\r") && !sid.contains("\n")
    }

    func gateway(session auth: OfficialSession, service: String, params: [String: String] = [:], mutating: Bool = false) async throws -> Any {
        var components = URLComponents(string: Self.baseURLString + Self.gatewayPath)!
        var queryItems = [URLQueryItem(name: "service", value: service)]
        if !auth.sid.isEmpty {
            queryItems.append(URLQueryItem(name: "sid", value: auth.sid))
        }
        for (key, value) in params.sorted(by: { $0.key < $1.key }) {
            queryItems.append(URLQueryItem(name: key, value: value))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw GatewayError("官方网关地址构造失败") }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(auth.cookie, forHTTPHeaderField: "Cookie")
        request.setValue("com.shuttleseat.app", forHTTPHeaderField: "X-Requested-With")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let nsError = error as NSError
            let timedOut = nsError.code == NSURLErrorTimedOut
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
        if !(200...299).contains(http.statusCode) {
            let transient = http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500
            throw GatewayError("官方接口 HTTP \(http.statusCode)", retryable: !mutating && transient, resultUnknown: mutating && transient)
        }

        let rawText = String(data: data, encoding: .utf8) ?? ""
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if rawText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") || contentType.contains("text/html") {
                throw GatewayError("官方网关返回了 HTML 登录页，会话已过期，请重新登录", resultUnknown: mutating)
            }
            throw GatewayError("官方接口响应不是有效 JSON", resultUnknown: mutating)
        }

        let code = intValue(json["code"]) ?? -1
        if code != 0 {
            let message = stringValue(json["message"]) ?? stringValue(json["msg"]) ?? stringValue(json["error"]) ?? "官方接口错误 \(code)"
            throw GatewayError(message, code: String(code), retryable: false, resultUnknown: false)
        }
        guard let body = json["body"] else {
            throw GatewayError("官方接口响应缺少 body", resultUnknown: mutating)
        }
        return body
    }

    func fetchUserInfo(session auth: OfficialSession, slot: AccountSlot) async throws -> AccountRecord {
        let body = try await gateway(session: auth, service: "web.whimbrel.usns.user.info")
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

    func fetchRoutes(session auth: OfficialSession, date: String, startSite: String? = nil, departTime: String? = nil, roadSite: String? = nil) async throws -> RouteQueryResult {
        let startsBody = try await gateway(session: auth, service: "web.whimbrel.usns.reservation.vehicle.get_start_site_list", params: ["shift_date": date])
        let startSites = stringArray(startsBody)
        let selectedStart = (startSite.flatMap { startSites.contains($0) ? $0 : nil }) ?? startSites.first ?? ""
        if selectedStart.isEmpty {
            return RouteQueryResult(startSites: startSites, departureTimes: [], roadSites: [], selectedStartSite: "", selectedDepartureTime: "", selectedRoadSite: "", routes: [])
        }

        let timeBody = try await gateway(session: auth, service: "web.whimbrel.usns.reservation.vehicle.get_shift_leave_time", params: [
            "shift_date": date,
            "start_site": selectedStart
        ])
        let departureTimes = stringArray((timeBody as? [String: Any])?["shift_leave_time_list"])
        let selectedDepart = (departTime.flatMap { departureTimes.contains($0) ? $0 : nil }) ?? departureTimes.first ?? ""
        if selectedDepart.isEmpty {
            return RouteQueryResult(startSites: startSites, departureTimes: departureTimes, roadSites: [], selectedStartSite: selectedStart, selectedDepartureTime: "", selectedRoadSite: "", routes: [])
        }

        let roadsBody = try await gateway(session: auth, service: "web.whimbrel.usns.reservation.vehicle.get_road_site_list", params: [
            "shift_date": date,
            "shift_leave_time": selectedDepart,
            "start_site": selectedStart
        ])
        let roadSites = stringArray(roadsBody)
        let selectedRoad = (roadSite.flatMap { roadSites.contains($0) ? $0 : nil }) ?? ""

        let listBody = try await gateway(session: auth, service: "web.whimbrel.usns.reservation.vehicle.list_shift", params: [
            "shift_date": date,
            "shift_leave_time": selectedDepart,
            "road_site": selectedRoad,
            "start_site": selectedStart,
            "page": "1",
            "psize": "50"
        ])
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

    func fetchSeats(session auth: OfficialSession, vehicleId: String, shiftId: String, shiftDirection: Int, date: String, startSiteId: String, endSiteId: String) async throws -> [SeatInfo] {
        let body = try await gateway(session: auth, service: "web.whimbrel.usns.reservation.vehicle.seat", params: [
            "vehicle_id": vehicleId,
            "shift_id": shiftId,
            "shift_direction": String(shiftDirection),
            "shift_date": date,
            "start_site_id": startSiteId,
            "end_site_id": endSiteId
        ])
        guard let dict = body as? [String: Any], let rows = dict["row_list"] as? [[String: Any]] else {
            throw GatewayError("官方座位响应缺少 row_list")
        }
        let storyCount = intValue(dict["story_count"]) ?? 1
        var result: [SeatInfo] = []
        let sides = ["left", "middle", "right"]

        for row in rows {
            let rowSeq = intValue(row["row_seq"]) ?? 0
            let storySeq = intValue(row["story_seq"]) ?? 1
            let nearDoor = sides.contains { side in
                let block = row[side] as? [String: Any]
                return stringValue(block?["is_door"]) == "1"
            }
            let nearEmergencyExit = sides.contains { side in
                let block = row[side] as? [String: Any]
                return stringValue(block?["is_stair"]) == "1"
            }

            for side in sides {
                guard let block = row[side] as? [String: Any],
                      let seatList = block["seat_list"] as? [[String: Any]] else { continue }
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

    func bookingStatus(session auth: OfficialSession, plan: inout BookingPlan) async throws -> BookingWindowState {
        let body = try await gateway(session: auth, service: "web.whimbrel.usns.reservation.vehicle.list_shift", params: [
            "shift_date": plan.date,
            "shift_leave_time": plan.depart,
            "road_site": plan.roadSite.isEmpty ? plan.endSite : plan.roadSite,
            "start_site": plan.startSite,
            "page": "1",
            "psize": "50"
        ])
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
        let waitingForPlanned = Date() < plan.officialOpenAt

        if expired { throw GatewayError("官方班次已过期，未提交预约", code: "SHIFT_EXPIRED") }
        if bookedUp { throw GatewayError("官方班次已约满，未提交预约", code: "SHIFT_BOOKED_UP") }
        if !enabled || (stringValue(shift["shift_enable_book_today"]) ?? "1") == "2" {
            throw GatewayError("官方当前未开放或已禁止该班次预约，未提交预约", code: "BOOKING_NOT_ALLOWED")
        }
        if canMend == "2" && exceeds == "2" {
            if waitingForPlanned { return .waiting }
            throw GatewayError("官方班次预约窗口已关闭，未提交预约", code: "BOOKING_WINDOW_CLOSED")
        }
        if canMend == "2" && exceeds == "1" { return .waiting }
        if waitingForPlanned { return .waiting }
        if canMend == "2" && !["1", "2"].contains(exceeds) {
            throw GatewayError("官方当前未开放或已禁止该班次预约，未提交预约", code: "BOOKING_NOT_ALLOWED")
        }
        return .open
    }

    func prepareBooking(session auth: OfficialSession, account: AccountRecord, plan: BookingPlan) async throws -> PreparedBooking {
        async let userBody = gateway(session: auth, service: "web.whimbrel.usns.user.info")
        async let fareBody = gateway(session: auth, service: "web.whimbrel.usns.fare.detail", params: [
            "vehicle_id": plan.vehicleId,
            "shift_direction": String(plan.shiftDirection),
            "start_site_num": String(plan.startSiteNum),
            "end_site_num": String(plan.endSiteNum)
        ])
        let (u, f) = try await (userBody, fareBody)
        let uDict = u as? [String: Any]
        let fDict = f as? [String: Any]
        return PreparedBooking(
            userNo: stringValue(uDict?["user_no"]) ?? account.userNo,
            phone: stringValue(uDict?["phone"]) ?? account.phone,
            fareFen: intValue(fDict?["fare"])
        )
    }

    func book(session auth: OfficialSession, account: AccountRecord, plan: BookingPlan, seat: SeatInfo, prepared: PreparedBooking) async throws -> BookingResult {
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
        let body = try await gateway(session: auth, service: "web.whimbrel.usns.reservation.vehicle.add", params: params, mutating: true)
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
           let sign = stringValue(formDict["sign"]) {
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
        } else if formData != nil {
            paymentError = "官方未返回可用支付目标，不能生成付款页"
        }
        return BookingResult(orderId: orderId, paymentHandoff: handoff, paymentError: paymentError, fareFen: prepared.fareFen)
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
        let waitingForPlanned = openDate.map { Date() < $0 } ?? false
        let canMend = stringValue(item["can_mend"]) ?? ""
        let exceeds = stringValue(item["exceed_book_time"]) ?? ""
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
            canBook: stringValue(item["vehicle_enable_book"]) == "1",
            officialOpenAt: openDate,
            bookingWindowNotOpen: waitingForPlanned || (canMend == "2" && exceeds == "1"),
            bookingWindowClosed: !waitingForPlanned && canMend == "2" && exceeds == "2",
            shiftEnableBookToday: (stringValue(item["shift_enable_book_today"]) ?? "1") != "2",
            shiftExpired: stringValue(item["shift_expire"]) == "1",
            shiftBookedUp: stringValue(item["shift_booked_up"]) == "1"
        )
    }

    private func stringValue(_ value: Any?) -> String? {
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private func intValue(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private func stringArray(_ value: Any?) -> [String] {
        guard let arr = value as? [Any] else { return [] }
        return arr.compactMap { stringValue($0) }
    }
}

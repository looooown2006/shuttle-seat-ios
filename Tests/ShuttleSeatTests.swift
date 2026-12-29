import Foundation
import XCTest
@testable import ShuttleSeat

private final class InMemoryVault: VaultStorage {
    private var storage: [String: Data] = [:]

    func save<T: Encodable>(_ value: T, key: String) throws {
        storage[key] = try JSONEncoder().encode(value)
    }

    func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = storage[key] else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func delete(key: String) {
        storage.removeValue(forKey: key)
    }
}

private final class MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json; charset=utf-8"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class ShuttleSeatTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("shuttle-seat-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        MockURLProtocol.handler = nil
    }

    override func tearDownWithError() throws {
        MockURLProtocol.handler = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeClient() -> OfficialClient {
        OfficialClient(timeout: 3.0, protocolClasses: [MockURLProtocol.self])
    }

    @MainActor
    private func makeStore(vault: InMemoryVault = InMemoryVault()) -> (BookingStore, InMemoryVault) {
        let store = BookingStore(
            client: makeClient(),
            vault: vault,
            stateDirectory: tempDir,
            autoStartScheduler: false,
            enableNotifications: false,
            enableBackgroundAudio: false
        )
        return (store, vault)
    }

    private func jsonData(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func queryParam(_ request: URLRequest, _ name: String) -> String? {
        guard let url = request.url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return comps.queryItems?.first { $0.name == name }?.value
    }

    private func sampleRoute(openAt: Date, date: String = "2026-12-01", depart: String = "20:40", shiftId: String = "shift-1") -> RouteShift {
        RouteShift(
            id: shiftId,
            shiftId: shiftId,
            vehicleId: "veh-1",
            shiftDirection: 1,
            canMendCode: "2",
            date: date,
            depart: depart,
            label: "京A001 · 良乡 → 和平街",
            startSite: "良乡",
            endSite: "和平街",
            roadSite: "和平街",
            startSiteId: "s1",
            endSiteId: "s2",
            startSiteNum: 1,
            endSiteNum: 2,
            vehicleName: "京A001",
            availableCount: 40,
            canBook: true,
            officialOpenAt: openAt,
            bookingWindowNotOpen: openAt > Date(),
            bookingWindowClosed: false,
            shiftEnableBookToday: true,
            shiftExpired: false,
            shiftBookedUp: false
        )
    }

    // MARK: - 1. SID & Cookie Parsing

    func testIsValidSidAcceptsLongJwtAndBase64TokensAndRejectsControlChars() {
        let jwtLike = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJ1aWQiOiIxMDAxIiwibmFtZSI6InRlc3QifQ.sig+base64/ok=="
        XCTAssertGreaterThan(jwtLike.count, 64)
        XCTAssertTrue(OfficialClient.isValidSid(jwtLike))
        XCTAssertTrue(OfficialClient.isValidSid("short123"))
        XCTAssertFalse(OfficialClient.isValidSid(""))
        XCTAssertFalse(OfficialClient.isValidSid("bad;sid"))
        XCTAssertFalse(OfficialClient.isValidSid("bad\rsid"))
        XCTAssertFalse(OfficialClient.isValidSid("bad\nsid"))
        XCTAssertFalse(OfficialClient.isValidSid("bad sid"))
    }

    func testParseSessionInputSkipsEmptyCookieAndExtractsNestedUserInfoSid() throws {
        let encodedUserInfo = "%22%7B%5C%22sid%5C%22%3A%5C%22nested-sid-value-123456%5C%22%7D%22"
            .replacingOccurrences(of: "%5C%22", with: "%22")
        let raw = "Cookie: empty_flag=; foo=bar; user_info=\(encodedUserInfo)"
        let session = try OfficialClient.parseSessionInput(raw)
        XCTAssertEqual(session.sid, "nested-sid-value-123456")
        XCTAssertTrue(session.cookie.contains("foo=bar"))
        XCTAssertFalse(session.cookie.contains("empty_flag="))

        let bare = try OfficialClient.parseSessionInput("bare.jwt.token+ok==")
        XCTAssertEqual(bare.sid, "bare.jwt.token+ok==")
        XCTAssertEqual(bare.cookie, "sid=bare.jwt.token+ok==")
    }

    // MARK: - 2. Gateway Exact Integer Code & Bool Coercion Protection

    func testGatewayRejectsBooleanFloatAndMissingCodes() async {
        let client = makeClient()
        let session = OfficialSession(sid: "valid-sid-123456", cookie: "sid=valid-sid-123456")

        let invalidPayloads: [String] = [
            #"{"code": false, "body": {}}"#,
            #"{"code": true, "body": {}}"#,
            #"{"code": 0.5, "body": {}}"#,
            #"{"body": {}}"#
        ]

        for payload in invalidPayloads {
            MockURLProtocol.handler = { _ in (200, Data(payload.utf8)) }
            do {
                _ = try await client.gateway(session: session, service: "web.whimbrel.usns.reservation.vehicle.add", mutating: true)
                XCTFail("Expected gateway error for payload: \(payload)")
            } catch let error as GatewayError {
                XCTAssertTrue(error.resultUnknown, "Mutating malformed code must stay resultUnknown for: \(payload)")
            } catch {
                XCTFail("Unexpected error type: \(error)")
            }
        }
    }

    // MARK: - 3. Seat Parsing & Ranking

    func testSeatParsingFollowsOfficialBookableContractAndStorySeq() async throws {
        let client = makeClient()
        let session = OfficialSession(sid: "valid-sid-123456", cookie: "sid=valid-sid-123456")
        MockURLProtocol.handler = { _ in
            let payload: [String: Any] = [
                "code": 0,
                "body": [
                    "story_count": 2,
                    "row_list": [
                        [
                            "story_seq": 1,
                            "row_seq": 1,
                            "left": [
                                "is_door": "1",
                                "seat_list": [
                                    ["seat_seq": 1, "seat_desc": "1座", "bookable": "1"],
                                    ["seat_seq": 2, "seat_desc": "2座", "bookable": "2"]
                                ]
                            ],
                            "right": [
                                "is_stair": "1",
                                "seat_list": []
                            ]
                        ],
                        [
                            "story_seq": 2,
                            "row_seq": 1,
                            "left": [
                                "seat_list": [
                                    ["seat_seq": 21, "seat_desc": "21座", "bookable": "1"]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
            return (200, self.jsonData(payload))
        }

        let seats = try await client.fetchSeats(
            session: session,
            vehicleId: "v1",
            shiftId: "s1",
            shiftDirection: 1,
            date: "2026-12-01",
            startSiteId: "a",
            endSiteId: "b"
        )
        XCTAssertEqual(seats.count, 3)
        let s1 = try XCTUnwrap(seats.first { $0.seq == 1 })
        let s2 = try XCTUnwrap(seats.first { $0.seq == 2 })
        let s21 = try XCTUnwrap(seats.first { $0.seq == 21 })
        XCTAssertTrue(s1.available)
        XCTAssertFalse(s2.available)
        XCTAssertEqual(s1.effectiveStory, 1)
        XCTAssertEqual(s21.effectiveStory, 2)
        XCTAssertTrue(s1.nearDoor)
        XCTAssertTrue(s1.nearEmergencyExit)
        XCTAssertTrue(s21.officialSeatDesc.contains("第2层车厢"))
    }

    func testSeatRankingPrioritizes21_22Then1_2ThenCustomPreferencesAndRespectsBlocked() {
        let seats = [
            SeatInfo(seq: 10, label: "10", officialSeatDesc: "10", available: true, row: 3, storySeq: 1, side: "left", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil),
            SeatInfo(seq: 1, label: "1", officialSeatDesc: "1", available: true, row: 1, storySeq: 1, side: "left", isWindow: false, isAisle: true, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil),
            SeatInfo(seq: 22, label: "22", officialSeatDesc: "22", available: true, row: 6, storySeq: 1, side: "right", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil),
            SeatInfo(seq: 21, label: "21", officialSeatDesc: "21", available: true, row: 6, storySeq: 1, side: "left", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil),
            SeatInfo(seq: 5, label: "5", officialSeatDesc: "5", available: true, row: 2, storySeq: 1, side: "left", isWindow: false, isAisle: true, nearDoor: true, nearEmergencyExit: false, selectionPreference: nil)
        ]
        let now = Date()
        let plan = BookingPlan(
            id: "p1", mode: .dual, seatMode: .auto,
            seatPreferences: [.frontRow, .door, .largeSpace, .window, .random],
            accountIds: ["official-A", "official-B"], accountSlots: [.A, .B], accountUserNos: ["U1", "U2"],
            manualSeats: [], routeId: "r1", routeLabel: "R", date: "2026-12-01", depart: "20:40",
            startSite: "A", endSite: "B", roadSite: "B", vehicleId: "v1", shiftId: "s1", shiftDirection: 1,
            canMendCode: "2", startSiteId: "1", endSiteId: "2", startSiteNum: 1, endSiteNum: 2,
            officialOpenAt: now, preflightAt: now, status: .scheduled, error: nil, createdAt: now, updatedAt: now
        )

        let ranked = SeatRanking.rankSeats(seats: seats, plan: plan)
        XCTAssertEqual(ranked.map(\.seq), [1, 5, 21, 22, 10])

        let rankedBlocked = SeatRanking.rankSeats(seats: seats, plan: plan, blockedSeqs: [1, 21])
        XCTAssertEqual(rankedBlocked.map(\.seq), [5, 22, 10])
    }

    // MARK: - 4. Payment Validation & Beijing Opening Time

    func testBookFlagsMissingPaymentUrlAndUntrustedHostAndAcceptsOfficialShowselect() async throws {
        let client = makeClient()
        let session = OfficialSession(sid: "valid-sid-123456", cookie: "sid=valid-sid-123456")
        let account = AccountRecord(id: "official-A", slot: .A, displayName: "A", userNo: "U1", phone: "13800000001", loggedInAt: Date())
        let now = Date()
        let plan = BookingPlan(
            id: "p1", mode: .single, seatMode: .auto, seatPreferences: [.random],
            accountIds: ["official-A"], accountSlots: [.A], accountUserNos: ["U1"],
            manualSeats: [], routeId: "r1", routeLabel: "R", date: "2026-12-01", depart: "20:40",
            startSite: "A", endSite: "B", roadSite: "B", vehicleId: "v1", shiftId: "s1", shiftDirection: 1,
            canMendCode: "2", startSiteId: "1", endSiteId: "2", startSiteNum: 1, endSiteNum: 2,
            officialOpenAt: now, preflightAt: now, status: .scheduled, error: nil, createdAt: now, updatedAt: now
        )
        let seat = SeatInfo(seq: 21, label: "21", officialSeatDesc: "第6排 · 第21座", available: true, row: 6, storySeq: 1, side: "left", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: .largeSpace)
        let prepared = PreparedBooking(userNo: "U1", phone: "13800000001", fareFen: 500)

        // Missing payment URL entirely -> must produce paymentError
        MockURLProtocol.handler = { _ in
            (200, self.jsonData(["code": 0, "body": ["order_id": "ORD-1"]]))
        }
        let missingRes = try await client.book(session: session, account: account, plan: plan, seat: seat, prepared: prepared)
        XCTAssertEqual(missingRes.orderId, "ORD-1")
        XCTAssertNil(missingRes.paymentHandoff)
        XCTAssertNotNil(missingRes.paymentError)

        // Untrusted host -> blocked
        MockURLProtocol.handler = { _ in
            (200, self.jsonData(["code": 0, "body": ["order_id": "ORD-2", "trade_url": "https://evil.example/pay"]]))
        }
        let evilRes = try await client.book(session: session, account: account, plan: plan, seat: seat, prepared: prepared)
        XCTAssertNil(evilRes.paymentHandoff)
        XCTAssertTrue(evilRes.paymentError?.contains("未验证") == true)

        // Official pay.bucm.edu.cn/PayPreService/showselect with complete fields -> accepted
        MockURLProtocol.handler = { _ in
            (200, self.jsonData([
                "code": 0,
                "body": [
                    "order_id": "ORD-3",
                    "prepay": [
                        "trade_url": "https://pay.bucm.edu.cn/PayPreService/showselect",
                        "form_data": ["partnerid": "P1", "jsonData": "J1", "sign": "S1"]
                    ]
                ]
            ]))
        }
        let okRes = try await client.book(session: session, account: account, plan: plan, seat: seat, prepared: prepared)
        XCTAssertEqual(okRes.paymentHandoff?.paymentUrl, "https://pay.bucm.edu.cn/PayPreService/showselect")
        XCTAssertEqual(okRes.paymentHandoff?.formData?.sign, "S1")
        XCTAssertNil(okRes.paymentError)
    }

    func testBeijingPlannedOpeningIs20MinutesBeforeDeparture() throws {
        let openDate = try XCTUnwrap(BeijingTime.plannedOpeningDate(date: "2026-12-01", depart: "20:40"))
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T20:20:00+08:00"))
        XCTAssertEqual(openDate.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.5)
    }

    // MARK: - 5. BookingStore State Machine, Account Isolation & Recovery

    @MainActor
    func testCreatePlanRejectsSameOfficialUserInDualModeAndDuplicateActivePlan() async throws {
        let (store, _) = makeStore()
        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            if service == "web.whimbrel.usns.user.info" {
                return (200, self.jsonData(["code": 0, "body": ["user_no": "SAME-USER", "real_name": "张三", "phone": "13800000001"]]))
            }
            if service == "web.whimbrel.usns.reservation.vehicle.list_shift" {
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "2", "exceed_book_time": "1", "shift_enable_book_today": "1"
                ]]]]))
            }
            return (200, self.jsonData(["code": 0, "body": [:]]))
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-A-1234567890", cookie: "sid=sid-A-1234567890"))
        let accB = try await store.saveLogin(slot: .B, session: OfficialSession(sid: "sid-B-1234567890", cookie: "sid=sid-B-1234567890"))
        let futureRoute = sampleRoute(openAt: Date().addingTimeInterval(3600))

        // Dual mode with same official userNo must fail
        do {
            try await store.createPlan(mode: .dual, seatMode: .auto, seatPreferences: [.random], accountAId: accA.id, accountBId: accB.id, route: futureRoute, manualSeatA: nil, manualSeatB: nil)
            XCTFail("Expected duplicate userNo rejection in dual mode")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("同一个官方账号"))
        }

        // First single plan succeeds; second duplicate plan for same account+date+shift must fail
        try await store.createPlan(mode: .single, seatMode: .auto, seatPreferences: [.random], accountAId: accA.id, accountBId: nil, route: futureRoute, manualSeatA: nil, manualSeatB: nil)
        do {
            try await store.createPlan(mode: .single, seatMode: .auto, seatPreferences: [.random], accountAId: accA.id, accountBId: nil, route: futureRoute, manualSeatA: nil, manualSeatB: nil)
            XCTFail("Expected duplicate active plan rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已有待执行计划"), "Actual error: \(error.localizedDescription)")
        }
    }

    @MainActor
    func testSwappedAccountOnSlotRefusesOldPlanExecution() async throws {
        let (store, _) = makeStore()
        var currentUserNo = "USER-1"
        var bookCalled = false

        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                return (200, self.jsonData(["code": 0, "body": ["user_no": currentUserNo, "real_name": currentUserNo, "phone": "138"]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "2", "exceed_book_time": "1", "shift_enable_book_today": "1"
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.add":
                bookCalled = true
                return (200, self.jsonData(["code": 0, "body": ["order_id": "SHOULD-NOT-HAPPEN"]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-user1-123456", cookie: "sid=sid-user1-123456"))
        let route = sampleRoute(openAt: Date().addingTimeInterval(3600))
        try await store.createPlan(mode: .single, seatMode: .auto, seatPreferences: [.random], accountAId: accA.id, accountBId: nil, route: route, manualSeatA: nil, manualSeatB: nil)

        // Swap account on slot A to USER-2 and make plan due
        store.logout(slot: .A)
        currentUserNo = "USER-2"
        _ = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-user2-123456", cookie: "sid=sid-user2-123456"))

        let oldPlan = store.plans[0]
        store.plans[0] = BookingPlan(
            id: oldPlan.id, mode: oldPlan.mode, seatMode: oldPlan.seatMode, seatPreferences: oldPlan.seatPreferences,
            accountIds: oldPlan.accountIds, accountSlots: oldPlan.accountSlots, accountUserNos: oldPlan.accountUserNos,
            manualSeats: oldPlan.manualSeats, routeId: oldPlan.routeId, routeLabel: oldPlan.routeLabel,
            date: oldPlan.date, depart: oldPlan.depart, startSite: oldPlan.startSite, endSite: oldPlan.endSite,
            roadSite: oldPlan.roadSite, vehicleId: oldPlan.vehicleId, shiftId: oldPlan.shiftId,
            shiftDirection: oldPlan.shiftDirection, canMendCode: oldPlan.canMendCode,
            startSiteId: oldPlan.startSiteId, endSiteId: oldPlan.endSiteId,
            startSiteNum: oldPlan.startSiteNum, endSiteNum: oldPlan.endSiteNum,
            officialOpenAt: Date().addingTimeInterval(-10), preflightAt: Date().addingTimeInterval(-15),
            status: .scheduled, error: nil, createdAt: oldPlan.createdAt, updatedAt: Date()
        )

        await store.tick()
        XCTAssertFalse(bookCalled)
        XCTAssertEqual(store.plans[0].status, .failed)
    }

    @MainActor
    func testEndToEndAutoSeatConflictFallbackBooksNextSeatAndSavesPayment() async throws {
        let (store, _) = makeStore()
        var submittedSeats: [String] = []

        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                return (200, self.jsonData(["code": 0, "body": ["user_no": "U100", "real_name": "测试用户", "phone": "13800000001"]]))
            case "web.whimbrel.usns.fare.detail":
                return (200, self.jsonData(["code": 0, "body": ["fare": 500]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "1", "exceed_book_time": "0", "shift_enable_book_today": "1"
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.seat":
                return (200, self.jsonData(["code": 0, "body": ["story_count": 1, "row_list": [[
                    "story_seq": 1, "row_seq": 6,
                    "left": ["seat_list": [
                        ["seat_seq": 21, "seat_desc": "21座", "bookable": "1"],
                        ["seat_seq": 22, "seat_desc": "22座", "bookable": "1"]
                    ]]
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.add":
                let seq = self.queryParam(request, "seat_seq") ?? ""
                submittedSeats.append(seq)
                if seq == "21" {
                    return (200, self.jsonData(["code": 1, "message": "该座位已被占用"]))
                }
                return (200, self.jsonData(["code": 0, "body": [
                    "order_id": "ORD-22",
                    "prepay": [
                        "trade_url": "https://pay.bucm.edu.cn/PayPreService/showselect",
                        "form_data": ["partnerid": "P", "jsonData": "J", "sign": "S"]
                    ]
                ]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-u100-123456", cookie: "sid=sid-u100-123456"))
        let openRoute = sampleRoute(openAt: Date().addingTimeInterval(-10))
        try await store.createPlan(mode: .single, seatMode: .auto, seatPreferences: SeatPreference.defaultOrder, accountAId: accA.id, accountBId: nil, route: openRoute, manualSeatA: nil, manualSeatB: nil)

        XCTAssertEqual(submittedSeats, ["21", "22"])
        XCTAssertEqual(store.plans.first?.status, .completed)
        XCTAssertEqual(store.tasks.first?.status, .paymentPending)
        let order = try XCTUnwrap(store.tasks.first?.orders.first)
        XCTAssertEqual(order.seat.seq, 22)
        XCTAssertEqual(order.orderId, "ORD-22")
        XCTAssertTrue(order.hasPayment)
        XCTAssertEqual(store.paymentHandoff(for: order.id)?.formData?.sign, "S")
    }

    @MainActor
    func testImmediateBookingRejectsWaitingGatewayWithoutSavingPlan() async throws {
        let (store, _) = makeStore()
        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                return (200, self.jsonData(["code": 0, "body": ["user_no": "U100", "real_name": "测试用户", "phone": "13800000001"]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                // Local clock says the calculated opening has passed, but the official
                // gateway still reports waiting. Immediate submit must not fire yet.
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "2", "exceed_book_time": "1", "shift_enable_book_today": "1"
                ]]]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-u100-123456", cookie: "sid=sid-u100-123456"))
        let route = sampleRoute(openAt: Date().addingTimeInterval(-10))
        do {
            try await store.createPlan(
                mode: .single, seatMode: .auto, seatPreferences: [.largeSpace],
                accountAId: accA.id, accountBId: nil, route: route,
                manualSeatA: nil, manualSeatB: nil, startMode: .immediate
            )
            XCTFail("Expected immediate booking to be rejected while official gateway is waiting")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("提前抢票"), "Actual error: \(error.localizedDescription)")
        }
        XCTAssertTrue(store.plans.isEmpty, "Rejected immediate attempt must not leave a scheduled plan")
        XCTAssertTrue(store.tasks.isEmpty)
    }

    @MainActor
    func testImmediateBookingSubmitsOpenShiftAndSavesOrder() async throws {
        let (store, _) = makeStore()
        var submittedSeats: [String] = []

        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                return (200, self.jsonData(["code": 0, "body": ["user_no": "U100", "real_name": "测试用户", "phone": "13800000001"]]))
            case "web.whimbrel.usns.fare.detail":
                return (200, self.jsonData(["code": 0, "body": ["fare": 500]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "1", "exceed_book_time": "0", "shift_enable_book_today": "1"
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.seat":
                return (200, self.jsonData(["code": 0, "body": ["story_count": 1, "row_list": [[
                    "story_seq": 1, "row_seq": 6,
                    "left": ["seat_list": [
                        ["seat_seq": 21, "seat_desc": "21座", "bookable": "1"]
                    ]]
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.add":
                submittedSeats.append(self.queryParam(request, "seat_seq") ?? "")
                return (200, self.jsonData(["code": 0, "body": [
                    "order_id": "ORD-IMM",
                    "prepay": [
                        "trade_url": "https://pay.bucm.edu.cn/PayPreService/showselect",
                        "form_data": ["partnerid": "P", "jsonData": "J", "sign": "S"]
                    ]
                ]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-u100-123456", cookie: "sid=sid-u100-123456"))
        let route = sampleRoute(openAt: Date().addingTimeInterval(-10))
        try await store.createPlan(
            mode: .single, seatMode: .auto, seatPreferences: [.largeSpace],
            accountAId: accA.id, accountBId: nil, route: route,
            manualSeatA: nil, manualSeatB: nil, startMode: .immediate
        )

        XCTAssertEqual(submittedSeats, ["21"])
        XCTAssertEqual(store.plans.count, 1)
        XCTAssertEqual(store.plans.first?.status, .completed)
        XCTAssertEqual(store.tasks.first?.status, .paymentPending)
        let order = try XCTUnwrap(store.tasks.first?.orders.first)
        XCTAssertEqual(order.orderId, "ORD-IMM")
        XCTAssertEqual(order.status, .success)
        XCTAssertTrue(store.paymentHandoff(for: order.id) != nil)
        XCTAssertTrue(store.statusMessage.contains("预约成功"))
    }

    @MainActor
    func testEarlyGrabSubmitsWhenOfficialGatewayOpensBeforeTwentyMinutePoint() async throws {
        let (store, _) = makeStore()
        let openAt = Date().addingTimeInterval(600) // 10 minutes before departure-minus-20-minutes
        var submittedSeats: [String] = []

        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                return (200, self.jsonData(["code": 0, "body": ["user_no": "U100", "real_name": "测试用户", "phone": "13800000001"]]))
            case "web.whimbrel.usns.fare.detail":
                return (200, self.jsonData(["code": 0, "body": ["fare": 500]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                // Official website opens the window early. Even though local time is
                // still before departure-20-minutes, booking must proceed now.
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "1", "exceed_book_time": "0", "shift_enable_book_today": "1"
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.seat":
                return (200, self.jsonData(["code": 0, "body": ["story_count": 1, "row_list": [[
                    "story_seq": 1, "row_seq": 6,
                    "left": ["seat_list": [
                        ["seat_seq": 21, "seat_desc": "21座", "bookable": "1"]
                    ]]
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.add":
                submittedSeats.append(self.queryParam(request, "seat_seq") ?? "")
                return (200, self.jsonData(["code": 0, "body": ["order_id": "ORD-EARLY-OPEN"]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-u100-123456", cookie: "sid=sid-u100-123456"))
        let route = sampleRoute(openAt: openAt)
        try await store.createPlan(
            mode: .single, seatMode: .auto, seatPreferences: [.largeSpace],
            accountAId: accA.id, accountBId: nil, route: route,
            manualSeatA: nil, manualSeatB: nil
        )

        XCTAssertEqual(submittedSeats, ["21"])
        XCTAssertEqual(store.plans.first?.status, .completed)
        XCTAssertEqual(store.tasks.first?.orders.first?.orderId, "ORD-EARLY-OPEN")
        // Proof it was submitted before the calculated departure-minus-20-minutes point.
        XCTAssertGreaterThan(openAt.timeIntervalSinceNow, 300)
    }

    @MainActor
    func testEarlyGrabKeepsPollingWhenOfficialStillLockedBeforeTwentyMinutes() async throws {
        let (store, _) = makeStore()
        let openAt = Date().addingTimeInterval(600)
        var submitted = false

        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                return (200, self.jsonData(["code": 0, "body": ["user_no": "U100", "real_name": "测试用户", "phone": "13800000001"]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "0", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "2", "exceed_book_time": "2", "shift_enable_book_today": "2"
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.add":
                submitted = true
                return (200, self.jsonData(["code": 0, "body": ["order_id": "SHOULD-NOT-HAPPEN"]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-u100-123456", cookie: "sid=sid-u100-123456"))
        let route = sampleRoute(openAt: openAt)
        try await store.createPlan(
            mode: .single, seatMode: .auto, seatPreferences: [.largeSpace],
            accountAId: accA.id, accountBId: nil, route: route,
            manualSeatA: nil, manualSeatB: nil
        )

        XCTAssertFalse(submitted)
        XCTAssertEqual(store.plans.count, 1)
        XCTAssertEqual(store.plans.first?.status, .scheduled)
        XCTAssertTrue(store.tasks.isEmpty)
    }

    @MainActor
    func testScheduledEarlyGrabWaitsForOfficialOpenThenSubmits() async throws {
        let (store, _) = makeStore()
        let openAt = Date().addingTimeInterval(3.0)
        var submittedSeats: [String] = []

        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                return (200, self.jsonData(["code": 0, "body": ["user_no": "U100", "real_name": "测试用户", "phone": "13800000001"]]))
            case "web.whimbrel.usns.fare.detail":
                return (200, self.jsonData(["code": 0, "body": ["fare": 500]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                // Before official open the gateway reports the shift as locked;
                // after openAt it reports an open window.
                if Date() < openAt {
                    return (200, self.jsonData(["code": 0, "body": ["list": [[
                        "shift_id": "shift-1", "vehicle_enable_book": "0", "shift_booked_up": "0",
                        "shift_expire": "0", "can_mend": "2", "exceed_book_time": "2", "shift_enable_book_today": "2"
                    ]]]]))
                }
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "1", "exceed_book_time": "0", "shift_enable_book_today": "1"
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.seat":
                return (200, self.jsonData(["code": 0, "body": ["story_count": 1, "row_list": [[
                    "story_seq": 1, "row_seq": 6,
                    "left": ["seat_list": [
                        ["seat_seq": 22, "seat_desc": "22座", "bookable": "1"]
                    ]]
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.add":
                submittedSeats.append(self.queryParam(request, "seat_seq") ?? "")
                return (200, self.jsonData(["code": 0, "body": ["order_id": "ORD-EARLY"]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-u100-123456", cookie: "sid=sid-u100-123456"))
        let route = sampleRoute(openAt: openAt)
        try await store.createPlan(
            mode: .single, seatMode: .auto, seatPreferences: [.largeSpace],
            accountAId: accA.id, accountBId: nil, route: route,
            manualSeatA: nil, manualSeatB: nil
        )

        XCTAssertEqual(store.plans.count, 1)
        XCTAssertEqual(store.plans[0].status, .scheduled)
        XCTAssertEqual(store.plans[0].officialOpenAt.timeIntervalSince(store.plans[0].preflightAt), ShuttleBookingTiming.earlyGrabLeadTime, accuracy: 0.01)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertTrue(submittedSeats.isEmpty)

        // Before officialOpenAt: even after preflightAt, executePlan must wait.
        await store.tick()
        XCTAssertTrue(submittedSeats.isEmpty)
        XCTAssertEqual(store.plans.first?.status, .scheduled)

        // After officialOpenAt: next tick submits.
        try await Task.sleep(nanoseconds: 3_200_000_000)
        await store.tick()

        XCTAssertEqual(submittedSeats, ["22"])
        XCTAssertEqual(store.plans.first?.status, .completed)
        XCTAssertEqual(store.tasks.first?.status, .paymentPending)
        XCTAssertEqual(store.tasks.first?.orders.first?.orderId, "ORD-EARLY")
    }

    @MainActor
    func testCrashRecoveryPreservesExistingUnknownAndSeparatesPreparingVsSubmitting() {
        let (store, _) = makeStore()
        let now = Date()
        let seat = SeatInfo(seq: 21, label: "21", officialSeatDesc: "21", available: true, row: 6, storySeq: 1, side: "left", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: .largeSpace)
        let plan = BookingPlan(
            id: "plan-rec", mode: .dual, seatMode: .auto, seatPreferences: [.random],
            accountIds: ["official-A", "official-B"], accountSlots: [.A, .B], accountUserNos: ["U1", "U2"],
            manualSeats: [], routeId: "r1", routeLabel: "R", date: "2026-12-01", depart: "20:40",
            startSite: "A", endSite: "B", roadSite: "B", vehicleId: "v1", shiftId: "s1", shiftDirection: 1,
            canMendCode: "2", startSiteId: "1", endSiteId: "2", startSiteNum: 1, endSiteNum: 2,
            officialOpenAt: now, preflightAt: now, status: .running, error: nil, createdAt: now, updatedAt: now
        )
        let task = BookingTask(
            id: "task-rec", planId: "plan-rec", routeLabel: "R", date: "2026-12-01", depart: "20:40",
            mode: .dual, status: .running,
            orders: [
                OrderRecord(id: "o1", accountId: "official-A", slot: .A, seat: seat, selectionReason: "A", status: .unknown, orderId: nil, fareFen: 500, hasPayment: false, paymentError: nil, error: "超时", submittedAt: now, createdAt: now, updatedAt: now),
                OrderRecord(id: "o2", accountId: "official-B", slot: .B, seat: seat, selectionReason: "B", status: .preparing, orderId: nil, fareFen: 500, hasPayment: false, paymentError: nil, error: nil, submittedAt: nil, createdAt: now, updatedAt: now)
            ],
            error: nil, preflightStartedAt: now, officialOpenObservedAt: now, seatRequestStartedAt: now, createdAt: now, updatedAt: now
        )
        store.plans = [plan]
        store.tasks = [task]

        store.recoverInterruptedTasks()

        XCTAssertEqual(store.tasks[0].orders[0].status, .unknown)
        XCTAssertEqual(store.tasks[0].orders[1].status, .failed)
        XCTAssertEqual(store.tasks[0].status, .resultUnknown)
        XCTAssertEqual(store.plans[0].status, .failed)
    }

    @MainActor
    func testUnknownTaskBlocksDuplicatePlanUntilAcknowledged() async throws {
        let (store, _) = makeStore()
        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            if service == "web.whimbrel.usns.user.info" {
                return (200, self.jsonData(["code": 0, "body": ["user_no": "U1", "real_name": "A", "phone": "138"]]))
            }
            if service == "web.whimbrel.usns.reservation.vehicle.list_shift" {
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "2", "exceed_book_time": "1", "shift_enable_book_today": "1"
                ]]]]))
            }
            return (200, self.jsonData(["code": 0, "body": [:]]))
        }
        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-u1-12345678", cookie: "sid=sid-u1-12345678"))
        let now = Date()
        let seat = SeatInfo(seq: 1, label: "1", officialSeatDesc: "1", available: true, row: 1, storySeq: 1, side: "left", isWindow: false, isAisle: true, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)
        store.plans = [BookingPlan(
            id: "plan-u", mode: .single, seatMode: .auto, seatPreferences: [.random],
            accountIds: [accA.id], accountSlots: [.A], accountUserNos: [accA.userNo],
            manualSeats: [], routeId: "shift-1", routeLabel: "R", date: "2026-12-01", depart: "20:40",
            startSite: "良乡", endSite: "和平街", roadSite: "和平街", vehicleId: "veh-1", shiftId: "shift-1", shiftDirection: 1,
            canMendCode: "2", startSiteId: "s1", endSiteId: "s2", startSiteNum: 1, endSiteNum: 2,
            officialOpenAt: now, preflightAt: now, status: .failed, error: "超时", createdAt: now, updatedAt: now
        )]
        store.tasks = [BookingTask(
            id: "task-u", planId: "plan-u", routeLabel: "R", date: "2026-12-01", depart: "20:40",
            mode: .single, status: .resultUnknown,
            orders: [OrderRecord(id: "o-u", accountId: accA.id, slot: .A, seat: seat, selectionReason: "A", status: .unknown, orderId: nil, fareFen: 500, hasPayment: false, paymentError: nil, error: "超时", submittedAt: now, createdAt: now, updatedAt: now)],
            error: "超时", preflightStartedAt: now, officialOpenObservedAt: now, seatRequestStartedAt: now, createdAt: now, updatedAt: now
        )]

        let route = sampleRoute(openAt: Date().addingTimeInterval(3600))
        do {
            try await store.createPlan(mode: .single, seatMode: .auto, seatPreferences: [.random], accountAId: accA.id, accountBId: nil, route: route, manualSeatA: nil, manualSeatB: nil)
            XCTFail("Expected unknown-task lock to block duplicate plan")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("结果未知"))
        }

        store.acknowledgeUnknownTask("task-u")
        XCTAssertEqual(store.tasks[0].status, .failed)
        try await store.createPlan(mode: .single, seatMode: .auto, seatPreferences: [.random], accountAId: accA.id, accountBId: nil, route: route, manualSeatA: nil, manualSeatB: nil)
        XCTAssertEqual(store.plans.first?.status, .scheduled)
    }

    func testLocalPaymentHandoffServerServesOneTimePostAndBlocksOtherPaths() async throws {
        let server = LocalPaymentHandoffServer()
        defer { server.stop() }
        let handoff = PaymentHandoffData(
            paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect",
            formData: GatewayFormFields(partnerid: "P-9", jsonData: "J-9", sign: "S-9")
        )
        async let firstURL = server.issueURL(for: handoff)
        async let secondURL = server.issueURL(for: handoff)
        let (url, url2) = try await (firstURL, secondURL)
        XCTAssertTrue(url.absoluteString.hasPrefix("http://127.0.0.1:"))
        XCTAssertEqual(url.port, url2.port)
        XCTAssertNotEqual(url.path, url2.path)

        let (getData, getResp) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 200)
        let getHtml = String(data: getData, encoding: .utf8) ?? ""
        XCTAssertTrue(getHtml.contains("继续到官方微信支付"))
        XCTAssertFalse(getHtml.contains("J-9"))
        XCTAssertFalse(getHtml.contains("pay.bucm.edu.cn"))

        var postReq = URLRequest(url: url)
        postReq.httpMethod = "POST"
        let (postData, postResp) = try await URLSession.shared.data(for: postReq)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 200)
        let postHtml = String(data: postData, encoding: .utf8) ?? ""
        XCTAssertTrue(postHtml.contains("https://pay.bucm.edu.cn/PayPreService/showselect"))
        XCTAssertTrue(postHtml.contains("J-9"))
        XCTAssertTrue(postHtml.contains("S-9"))

        let (_, replayResp) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((replayResp as? HTTPURLResponse)?.statusCode, 410)

        let badUrl = URL(string: "http://127.0.0.1:\(url.port!)/other")!
        let (_, badResp) = try await URLSession.shared.data(from: badUrl)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 404)
    }

    @MainActor
    func testIssueWeChatHandoffURLUsesConfiguredPublicRelayAndRejectsOriginMismatch() async throws {
        let (store, _) = makeStore()
        defer {
            store.paymentRelayURL = ""
            store.paymentRelaySecret = ""
        }
        store.paymentRelayURL = "https://shuttle-pay.example.workers.dev/create?foo=1"
        store.paymentRelaySecret = "top-secret-123"
        let handoff = PaymentHandoffData(
            paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect",
            formData: GatewayFormFields(partnerid: "P1", jsonData: "J1", sign: "S1")
        )

        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://shuttle-pay.example.workers.dev/create")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer top-secret-123")
            return (200, self.jsonData(["ok": true, "url": "https://shuttle-pay.example.workers.dev/pay/AbCdEfGhIjKlMnOpQrStUv"]))
        }
        let result = try await store.issueWeChatHandoffURL(for: handoff)
        XCTAssertTrue(result.isPublic)
        XCTAssertEqual(result.url.absoluteString, "https://shuttle-pay.example.workers.dev/pay/AbCdEfGhIjKlMnOpQrStUv")

        // Mismatched port returned by relay must be rejected
        MockURLProtocol.handler = { _ in
            (200, self.jsonData(["ok": true, "url": "https://shuttle-pay.example.workers.dev:8443/pay/AbCdEfGhIjKlMnOpQrStUv"]))
        }
        do {
            _ = try await store.issueWeChatHandoffURL(for: handoff)
            XCTFail("Expected origin/port mismatch rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("不匹配"))
        }

        // Untrusted paymentUrl must be rejected before calling relay
        let untrusted = PaymentHandoffData(paymentUrl: "https://evil.example/pay", formData: nil)
        do {
            _ = try await store.issueWeChatHandoffURL(for: untrusted)
            XCTFail("Expected untrusted paymentUrl rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("域名校验"))
        }
    }

    func testLocalPaymentHandoffServerHeadDoesNotConsumeToken() async throws {
        let server = LocalPaymentHandoffServer()
        defer { server.stop() }
        let handoff = PaymentHandoffData(
            paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect",
            formData: GatewayFormFields(partnerid: "P-H", jsonData: "J-H", sign: "S-H")
        )
        let url = try await server.issueURL(for: handoff)

        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await URLSession.shared.data(for: headReq)
        XCTAssertEqual((headResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(headData.isEmpty)

        var postReq = URLRequest(url: url)
        postReq.httpMethod = "POST"
        let (_, postResp) = try await URLSession.shared.data(for: postReq)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 200)

        let (_, headAfterResp) = try await URLSession.shared.data(for: headReq)
        XCTAssertEqual((headAfterResp as? HTTPURLResponse)?.statusCode, 410)
    }

    func testLocalPaymentHandoffHTTPParserHandlesSplitReadsContentLengthAndMalformedInputs() {
        XCTAssertEqual(
            LocalPaymentHandoffServer.parseHTTPRequest(from: Data("GET /pay/tok".utf8)),
            .incomplete
        )
        XCTAssertEqual(
            LocalPaymentHandoffServer.parseHTTPRequest(from: Data("GET /pay/tok HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)),
            .complete(method: "GET", target: "/pay/tok")
        )
        XCTAssertEqual(
            LocalPaymentHandoffServer.parseHTTPRequest(from: Data("POST /pay/tok HTTP/1.1\r\nContent-Length: 5\r\n\r\nab".utf8)),
            .incomplete
        )
        XCTAssertEqual(
            LocalPaymentHandoffServer.parseHTTPRequest(from: Data("POST /pay/tok HTTP/1.1\r\nContent-Length: 5\r\n\r\nabcde".utf8)),
            .complete(method: "POST", target: "/pay/tok")
        )
        XCTAssertEqual(
            LocalPaymentHandoffServer.parseHTTPRequest(from: Data("POST /pay/tok HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 4\r\n\r\nabcd".utf8)),
            .badRequest
        )
        XCTAssertEqual(
            LocalPaymentHandoffServer.parseHTTPRequest(from: Data("BROKEN\r\n\r\n".utf8)),
            .badRequest
        )
        XCTAssertEqual(
            LocalPaymentHandoffServer.parseHTTPRequest(from: Data(repeating: 0x41, count: LocalPaymentHandoffServer.maxRequestBytes + 1)),
            .payloadTooLarge
        )

        XCTAssertEqual(LocalPaymentHandoffServer.extractPath(from: "/pay/abc%2Ddef%5F1?foo=1"), "/pay/abc-def_1")
        XCTAssertEqual(LocalPaymentHandoffServer.extractPath(from: "http://127.0.0.1:8080/pay/abc-1/"), "/pay/abc-1/")
        XCTAssertNil(LocalPaymentHandoffServer.extractPath(from: "/pay/%ZZ"))
        XCTAssertNil(LocalPaymentHandoffServer.extractPath(from: "/pay/bad\r\n"))

        XCTAssertEqual(LocalPaymentHandoffServer.extractPayToken(from: "/pay/Abc_123-xyz"), "Abc_123-xyz")
        XCTAssertEqual(LocalPaymentHandoffServer.extractPayToken(from: "/pay/Abc_123-xyz/"), "Abc_123-xyz")
        XCTAssertNil(LocalPaymentHandoffServer.extractPayToken(from: "/pay/"))
        XCTAssertNil(LocalPaymentHandoffServer.extractPayToken(from: "/pay/a/b"))
        XCTAssertNil(LocalPaymentHandoffServer.extractPayToken(from: "/pay/../secret"))
    }

    func testLocalPaymentHandoffServerTrailingSlashEscapingHeadLengthAndRestart() async throws {
        let server = LocalPaymentHandoffServer()
        defer { server.stop() }

        // Rejects whitespace/control chars in paymentUrl and empty form fields
        do {
            _ = try await server.issueURL(for: PaymentHandoffData(paymentUrl: "https://pay.bucm.edu.cn/a b", formData: nil))
            XCTFail("Expected whitespace URL rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("域名校验"))
        }
        do {
            _ = try await server.issueURL(for: PaymentHandoffData(
                paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect",
                formData: GatewayFormFields(partnerid: " ", jsonData: "J", sign: "S")
            ))
            XCTFail("Expected blank formData rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("不完整"))
        }

        let handoff = PaymentHandoffData(
            paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect?a=1&b=2",
            formData: GatewayFormFields(partnerid: "P<\"1\">", jsonData: "{\"x\":\"'&<script>\"}", sign: "S-1")
        )
        let url = try await server.issueURL(for: handoff)
        let trailingURL = URL(string: url.absoluteString + "/?from=wx")!

        // HEAD matches GET Content-Length and does not consume token
        var headReq = URLRequest(url: trailingURL)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await URLSession.shared.data(for: headReq)
        XCTAssertEqual((headResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(headData.isEmpty)

        // Unsupported method returns 405 without consuming token
        var putReq = URLRequest(url: url)
        putReq.httpMethod = "PUT"
        let (_, putResp) = try await URLSession.shared.data(for: putReq)
        XCTAssertEqual((putResp as? HTTPURLResponse)?.statusCode, 405)

        // GET with trailing slash returns confirmation page with normalized action path
        let (getData, getResp) = try await URLSession.shared.data(from: trailingURL)
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((headResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), String(getData.count))
        let getHtml = String(data: getData, encoding: .utf8) ?? ""
        XCTAssertTrue(getHtml.contains("action=\"\(url.path)\""))

        // POST consumes token and escapes HTML special chars
        var postReq = URLRequest(url: url)
        postReq.httpMethod = "POST"
        let (postData, postResp) = try await URLSession.shared.data(for: postReq)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 200)
        let postHtml = String(data: postData, encoding: .utf8) ?? ""
        XCTAssertTrue(postHtml.contains("https://pay.bucm.edu.cn/PayPreService/showselect?a=1&amp;b=2"))
        XCTAssertTrue(postHtml.contains("P&lt;&quot;1&quot;&gt;"))
        XCTAssertTrue(postHtml.contains("&lt;script&gt;"))
        XCTAssertTrue(postHtml.contains("<noscript>"))

        // Stop and cleanly restart server for a new handoff
        server.stop()
        let restartedURL = try await server.issueURL(for: handoff)
        let (_, restartedResp) = try await URLSession.shared.data(from: restartedURL)
        XCTAssertEqual((restartedResp as? HTTPURLResponse)?.statusCode, 200)
    }

    @MainActor
    func testPaymentRelayPingChecksAuthAndHandlesEmptyConfig() async throws {
        let (store, _) = makeStore()
        defer {
            store.paymentRelayURL = ""
            store.paymentRelaySecret = ""
        }

        store.paymentRelayURL = ""
        let localMsg = try await store.testPaymentRelay()
        XCTAssertTrue(localMsg.contains("本机"))

        store.paymentRelayURL = "https://shuttle-pay.example.workers.dev/pay/ignored"
        store.paymentRelaySecret = "ping-secret"
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://shuttle-pay.example.workers.dev/ping")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer ping-secret")
            return (200, self.jsonData(["ok": true]))
        }
        let okMsg = try await store.testPaymentRelay()
        XCTAssertTrue(okMsg.contains("正常"))

        MockURLProtocol.handler = { _ in (401, self.jsonData(["ok": false])) }
        do {
            _ = try await store.testPaymentRelay()
            XCTFail("Expected 401 relay error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("401"))
        }
    }

    @MainActor
    func testClearHistoryPreservesActiveUnpaidAndUnknownRecords() throws {
        let (store, vault) = makeStore()
        let savedPrefs = store.defaultSeatPreferences
        defer { store.defaultSeatPreferences = savedPrefs }

        store.defaultSeatPreferences = [.window, .largeSpace, .frontRow, .aisle, .door, .emergencyExit, .random]
        XCTAssertEqual(store.defaultSeatPreferences.first, .window)
        store.resetDefaultSeatPreferences()
        XCTAssertEqual(store.defaultSeatPreferences, SeatPreference.defaultOrder)

        let now = Date()
        let seat = SeatInfo(seq: 1, label: "1座", officialSeatDesc: "1座", available: true, row: 1, storySeq: 1, side: "left", isWindow: false, isAisle: true, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)
        func makePlan(id: String, status: PlanStatus) -> BookingPlan {
            BookingPlan(
                id: id, mode: .single, seatMode: .auto, seatPreferences: [.random],
                accountIds: ["official-A"], accountSlots: [.A], accountUserNos: ["U1"],
                manualSeats: [], routeId: "r1", routeLabel: "R", date: "2026-12-01", depart: "20:40",
                startSite: "A", endSite: "B", roadSite: "B", vehicleId: "v1", shiftId: "s1", shiftDirection: 1,
                canMendCode: "2", startSiteId: "1", endSiteId: "2", startSiteNum: 1, endSiteNum: 2,
                officialOpenAt: now, preflightAt: now, status: status, error: nil, createdAt: now, updatedAt: now
            )
        }
        let futureDate = BeijingTime.todayString(now: now.addingTimeInterval(7 * 86400))
        try vault.save(PaymentHandoffData(paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect", formData: nil), key: "payment:ord-failed")
        try vault.save(PaymentHandoffData(paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect", formData: nil), key: "payment:ord-unpaid")
        try vault.save(PaymentHandoffData(paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect", formData: nil), key: "payment:ord-expired")

        store.plans = [
            makePlan(id: "p-sched", status: .scheduled),
            makePlan(id: "p-done", status: .completed),
            makePlan(id: "p-unknown", status: .failed)
        ]
        let expiredTask = BookingTask(
            id: "t-expired", planId: "p-done", routeLabel: "R", date: "2020-01-01", depart: "08:00", mode: .single, status: .paymentPending,
            orders: [OrderRecord(id: "ord-expired", accountId: "official-A", slot: .A, seat: seat, selectionReason: "A", status: .success, orderId: "O-EXP", fareFen: 500, hasPayment: true, paymentError: nil, error: nil, submittedAt: now, createdAt: now, updatedAt: now)],
            error: nil, preflightStartedAt: now, officialOpenObservedAt: now, seatRequestStartedAt: now, createdAt: now, updatedAt: now
        )
        let activeUnpaidTask = BookingTask(
            id: "t-unpaid", planId: "p-done", routeLabel: "R", date: futureDate, depart: "20:40", mode: .single, status: .paymentPending,
            orders: [OrderRecord(id: "ord-unpaid", accountId: "official-A", slot: .A, seat: seat, selectionReason: "A", status: .success, orderId: "O1", fareFen: 500, hasPayment: true, paymentError: nil, error: nil, submittedAt: now, createdAt: now, updatedAt: now)],
            error: nil, preflightStartedAt: now, officialOpenObservedAt: now, seatRequestStartedAt: now, createdAt: now, updatedAt: now
        )
        XCTAssertTrue(expiredTask.isPaymentExpired(now: now))
        XCTAssertEqual(expiredTask.activePayableOrderCount(now: now), 0)
        XCTAssertFalse(activeUnpaidTask.isPaymentExpired(now: now))
        XCTAssertEqual(activeUnpaidTask.activePayableOrderCount(now: now), 1)

        store.tasks = [
            BookingTask(
                id: "t-failed", planId: "p-done", routeLabel: "R", date: "2020-01-01", depart: "20:40", mode: .single, status: .failed,
                orders: [OrderRecord(id: "ord-failed", accountId: "official-A", slot: .A, seat: seat, selectionReason: "A", status: .failed, orderId: nil, fareFen: 500, hasPayment: false, paymentError: nil, error: "err", submittedAt: now, createdAt: now, updatedAt: now)],
                error: "err", preflightStartedAt: now, officialOpenObservedAt: now, seatRequestStartedAt: now, createdAt: now, updatedAt: now
            ),
            expiredTask,
            activeUnpaidTask,
            BookingTask(
                id: "t-unknown", planId: "p-unknown", routeLabel: "R", date: "2020-01-01", depart: "20:40", mode: .single, status: .resultUnknown,
                orders: [OrderRecord(id: "ord-unk", accountId: "official-A", slot: .A, seat: seat, selectionReason: "A", status: .unknown, orderId: nil, fareFen: 500, hasPayment: false, paymentError: nil, error: "timeout", submittedAt: now, createdAt: now, updatedAt: now)],
                error: "timeout", preflightStartedAt: now, officialOpenObservedAt: now, seatRequestStartedAt: now, createdAt: now, updatedAt: now
            )
        ]

        XCTAssertTrue(store.hasClearableHistory)
        let removed = store.clearHistory()
        XCTAssertEqual(removed, 3) // p-done + t-failed + t-expired
        XCTAssertEqual(Set(store.plans.map(\.id)), Set(["p-sched", "p-unknown"]))
        XCTAssertEqual(Set(store.tasks.map(\.id)), Set(["t-unpaid", "t-unknown"]))
        XCTAssertNil(store.paymentHandoff(for: "ord-failed"))
        XCTAssertNil(store.paymentHandoff(for: "ord-expired"))
        XCTAssertNotNil(store.paymentHandoff(for: "ord-unpaid"))
    }

    func testPlanStatusLabelsAndCountdownFormatting() {
        XCTAssertEqual(PlanStatus.scheduled.label, "待执行")
        XCTAssertEqual(PlanStatus.completed.label, "已完成")
        XCTAssertEqual(PlanStatus.failed.label, "失败")
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(BeijingTime.formatCountdown(to: base.addingTimeInterval(45), now: base), "45 秒后开放")
        XCTAssertEqual(BeijingTime.formatCountdown(to: base.addingTimeInterval(125), now: base), "02:05 后开放")
        XCTAssertEqual(BeijingTime.formatCountdown(to: base.addingTimeInterval(-1), now: base), "已到开放时间")
    }

    func testBackendSecurityDateAndManualBlockedSeatRegressions() {
        XCTAssertNil(BeijingTime.plannedOpeningDate(date: "2026-02-30", depart: "10:00"))
        XCTAssertNil(BeijingTime.plannedOpeningDate(date: "2026-12-01", depart: "25:00"))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(BeijingTime.formatCountdown(to: .distantFuture, now: base).contains("小时"))

        XCTAssertFalse(OfficialClient.isTrustedPaymentURL("https://pay.bucm.edu.cn/a b"))
        XCTAssertFalse(OfficialClient.isTrustedPaymentURL("https://.pay.bucm.edu.cn/pay"))
        XCTAssertFalse(OfficialClient.isTrustedPaymentURL("https://pay..bucm.edu.cn/pay"))
        XCTAssertThrowsError(try OfficialClient.parseSessionInput("=="))

        let seat1 = SeatInfo(seq: 1, label: "1", officialSeatDesc: "1", available: true, row: 1, storySeq: 1, side: "left", isWindow: false, isAisle: true, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)
        let seat2 = SeatInfo(seq: 2, label: "2", officialSeatDesc: "2", available: true, row: 1, storySeq: 1, side: "left", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)
        let now = Date()
        let manualPlan = BookingPlan(
            id: "pm", mode: .dual, seatMode: .manual, seatPreferences: [.random],
            accountIds: ["official-A", "official-B"], accountSlots: [.A, .B], accountUserNos: ["U1", "U2"],
            manualSeats: [seat1, seat2], routeId: "r1", routeLabel: "R", date: "2026-12-01", depart: "20:40",
            startSite: "A", endSite: "B", roadSite: "B", vehicleId: "v1", shiftId: "s1", shiftDirection: 1,
            canMendCode: "2", startSiteId: "1", endSiteId: "2", startSiteNum: 1, endSiteNum: 2,
            officialOpenAt: now, preflightAt: now, status: .scheduled, error: nil, createdAt: now, updatedAt: now
        )
        XCTAssertEqual(SeatRanking.rankSeats(seats: [seat1, seat2], plan: manualPlan, blockedSeqs: [1]).map(\.seq), [2])
    }

    func testGatewayEncodesPlusInSidRejectsNullMutatingBodyAndRelayEdgeCases() async throws {
        let client = makeClient()
        let session = OfficialSession(sid: "abc+def/123==", cookie: "sid=abc+def/123==")

        var capturedURLString: String?
        MockURLProtocol.handler = { request in
            capturedURLString = request.url?.absoluteString
            return (200, Data(#"{"code": 0, "body": null}"#.utf8))
        }
        do {
            _ = try await client.gateway(session: session, service: "web.whimbrel.usns.reservation.vehicle.add", mutating: true)
            XCTFail("Expected mutating null body to fail as resultUnknown")
        } catch let error as GatewayError {
            XCTAssertTrue(error.resultUnknown)
        }
        XCTAssertTrue(capturedURLString?.contains("sid=abc%2Bdef") == true)

        MockURLProtocol.handler = { _ in (200, self.jsonData(["ok": false])) }
        do {
            try await client.testRemoteHandoffRelay(relayBaseURL: "https://shuttle-pay.example.workers.dev", secret: "sec")
            XCTFail("Expected ping ok:false rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("响应无效"))
        }

        let handoff = PaymentHandoffData(paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect", formData: nil)
        MockURLProtocol.handler = { _ in
            (200, self.jsonData(["ok": true, "url": "https://shuttle-pay.example.workers.dev/pay/AbCdEfGhIjKlMnOpQrStUv?extra=1"]))
        }
        do {
            _ = try await client.createRemoteHandoffURL(relayBaseURL: "https://shuttle-pay.example.workers.dev", secret: "sec", handoff: handoff)
            XCTFail("Expected relay URL with query string to be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("不匹配"))
        }
    }

    @MainActor
    func testRunServiceHealthCheckReportsHealthyAndFailedStates() async throws {
        let (store, _) = makeStore()
        defer {
            store.paymentRelayURL = ""
            store.paymentRelaySecret = ""
        }

        store.paymentRelayURL = ""
        await store.runServiceHealthCheck()
        XCTAssertEqual(store.serviceHealth.official, .warning("未登录"))
        XCTAssertEqual(store.serviceHealth.relay, .healthy("本机中转就绪"))
        XCTAssertNotNil(store.serviceHealth.checkedAt)

        MockURLProtocol.handler = { request in
            if request.url?.path == "/ping" {
                return (200, self.jsonData(["ok": true]))
            }
            return (200, self.jsonData(["code": 0, "body": ["user_no": "U-MON", "real_name": "监控测试", "phone": "138"]]))
        }
        _ = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-mon-123456", cookie: "sid=sid-mon-123456"))
        store.paymentRelayURL = "https://shuttle-pay.example.workers.dev"
        store.paymentRelaySecret = "mon-secret"

        await store.runServiceHealthCheck()
        if case .healthy(let officialText) = store.serviceHealth.official {
            XCTAssertTrue(officialText.hasPrefix("正常"))
        } else {
            XCTFail("Expected healthy official state, got \(store.serviceHealth.official)")
        }
        if case .healthy(let relayText) = store.serviceHealth.relay {
            XCTAssertTrue(relayText.hasPrefix("正常"))
        } else {
            XCTFail("Expected healthy relay state, got \(store.serviceHealth.relay)")
        }

        MockURLProtocol.handler = { request in
            if request.url?.path == "/ping" {
                return (401, self.jsonData(["ok": false]))
            }
            return (200, self.jsonData(["code": 0, "body": ["user_no": "U-MON", "real_name": "监控测试", "phone": "138"]]))
        }
        await store.runServiceHealthCheck()
        if case .failed(let msg) = store.serviceHealth.relay {
            XCTAssertTrue(msg.contains("401"))
        } else {
            XCTFail("Expected failed relay state, got \(store.serviceHealth.relay)")
        }
    }

    @MainActor
    func testLocalHandoffChannelWorksEvenWhenRemoteRelayIsConfiguredAndFailing() async throws {
        let (store, _) = makeStore()
        defer {
            store.paymentRelayURL = ""
            store.paymentRelaySecret = ""
        }

        store.paymentRelayURL = "https://shuttle-pay.example.workers.dev"
        store.paymentRelaySecret = "broken-secret"
        let handoff = PaymentHandoffData(
            paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect",
            formData: GatewayFormFields(partnerid: "P1", jsonData: "J1", sign: "S1")
        )

        MockURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }

        // Remote channel fails with clear timeout message
        do {
            _ = try await store.issueWeChatHandoffURL(for: handoff, channel: .remote)
            XCTFail("Expected remote channel timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"))
        }

        // Local channel still succeeds immediately on 127.0.0.1 despite broken remote relay
        let localResult = try await store.issueWeChatHandoffURL(for: handoff, channel: .local)
        XCTAssertFalse(localResult.isPublic)
        XCTAssertTrue(localResult.url.absoluteString.hasPrefix("http://127.0.0.1:"))
    }

    @MainActor
    func testManualSeatPreOccupiedAndConflictFallbackFollowsUserPreferenceOrder() async throws {
        let (store, _) = makeStore()
        var submittedSeats: [String] = []
        var bookCallCount = 0

        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service")
            switch service {
            case "web.whimbrel.usns.user.info":
                let sid = self.queryParam(request, "sid") ?? ""
                let userNo = sid.contains("B") ? "U-B" : "U-A"
                return (200, self.jsonData(["code": 0, "body": ["user_no": userNo, "real_name": userNo, "phone": "138"]]))
            case "web.whimbrel.usns.fare.detail":
                return (200, self.jsonData(["code": 0, "body": ["fare": 500]]))
            case "web.whimbrel.usns.reservation.vehicle.list_shift":
                return (200, self.jsonData(["code": 0, "body": ["list": [[
                    "shift_id": "shift-1", "vehicle_enable_book": "1", "shift_booked_up": "0",
                    "shift_expire": "0", "can_mend": "1", "exceed_book_time": "0", "shift_enable_book_today": "1"
                ]]]]))
            case "web.whimbrel.usns.reservation.vehicle.seat":
                // Account A picked 21 (already occupied: bookable="2"), Account B picked 1 (still available: bookable="1")
                // Window seat 10 and door seat 5 are available; custom preference puts .door before .window
                return (200, self.jsonData(["code": 0, "body": ["story_count": 1, "row_list": [
                    [
                        "story_seq": 1, "row_seq": 1,
                        "left": ["seat_list": [
                            ["seat_seq": 1, "seat_desc": "1座", "bookable": "1"],
                            ["seat_seq": 10, "seat_desc": "10座", "bookable": "1"]
                        ]]
                    ],
                    [
                        "story_seq": 1, "row_seq": 2,
                        "left": ["is_door": "1", "seat_list": [
                            ["seat_seq": 5, "seat_desc": "5座", "bookable": "1"]
                        ]]
                    ],
                    [
                        "story_seq": 1, "row_seq": 6,
                        "left": ["seat_list": [
                            ["seat_seq": 21, "seat_desc": "21座", "bookable": "2"]
                        ]]
                    ]
                ]]]))
            case "web.whimbrel.usns.reservation.vehicle.add":
                bookCallCount += 1
                let seq = self.queryParam(request, "seat_seq") ?? ""
                submittedSeats.append(seq)
                // First submit for A falls back to door seat 5 -> simulate submit-time conflict -> next preference is window seat 10!
                if seq == "5" && bookCallCount == 1 {
                    return (200, self.jsonData(["code": 1, "message": "该座位已被占用"]))
                }
                return (200, self.jsonData(["code": 0, "body": [
                    "order_id": "ORD-\(seq)",
                    "prepay": [
                        "trade_url": "https://pay.bucm.edu.cn/PayPreService/showselect",
                        "form_data": ["partnerid": "P", "jsonData": "J", "sign": "S"]
                    ]
                ]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-A-manual123", cookie: "sid=sid-A-manual123"))
        let accB = try await store.saveLogin(slot: .B, session: OfficialSession(sid: "sid-B-manual123", cookie: "sid=sid-B-manual123"))
        let seat21 = SeatInfo(seq: 21, label: "21座", officialSeatDesc: "21座", available: true, row: 6, storySeq: 1, side: "left", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)
        let seat1 = SeatInfo(seq: 1, label: "1座", officialSeatDesc: "1座", available: true, row: 1, storySeq: 1, side: "left", isWindow: false, isAisle: true, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)

        let openRoute = sampleRoute(openAt: Date().addingTimeInterval(-10))
        // Custom preference order: frontRow (1 is reserved for B!), then door (5 -> conflict!), then window (10 -> succeeds!)
        try await store.createPlan(
            mode: .dual,
            seatMode: .manual,
            seatPreferences: [.frontRow, .door, .window, .aisle, .largeSpace, .emergencyExit, .random],
            accountAId: accA.id,
            accountBId: accB.id,
            route: openRoute,
            manualSeatA: seat21,
            manualSeatB: seat1
        )

        // A skipped B's reserved manual seat 1, tried door 5 (conflict), fell back to window 10; B kept its manual seat 1!
        XCTAssertEqual(submittedSeats, ["5", "10", "1"])
        let task = try XCTUnwrap(store.tasks.first)
        XCTAssertEqual(task.status, .paymentPending)
        XCTAssertEqual(task.orders.count, 2)
        XCTAssertEqual(task.orders[0].seat.seq, 10)
        XCTAssertTrue(task.orders[0].selectionReason.contains("21座"))
        XCTAssertTrue(task.orders[0].selectionReason.contains("退阶"))
        XCTAssertEqual(task.orders[1].seat.seq, 1)
        XCTAssertEqual(task.orders[1].selectionReason, "手动选座：1座")
        XCTAssertTrue(store.statusMessage.contains("退阶"))
    }

    @MainActor
    func testCancelOrderCallsOfficialGatewayAndUpdatesTaskState() async throws {
        let (store, vault) = makeStore()
        var cancelledIds: [String] = []
        MockURLProtocol.handler = { request in
            let service = self.queryParam(request, "service") ?? ""
            switch service {
            case "web.whimbrel.usns.user.info":
                let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
                let isA = cookie.contains("sid-A-cancel")
                return (200, self.jsonData(["code": 0, "body": [
                    "user_no": isA ? "U_CANCEL_A" : "U_CANCEL_B",
                    "name": isA ? "张三" : "李四",
                    "phone": isA ? "13800138001" : "13800138002"
                ]]))
            case "web.whimbrel.usns.reservation.vehicle.cancel":
                if let id = self.queryParam(request, "reservation_id") {
                    cancelledIds.append(id)
                }
                return (200, self.jsonData(["code": 0, "body": [:]]))
            default:
                return (200, self.jsonData(["code": 0, "body": [:]]))
            }
        }

        let accA = try await store.saveLogin(slot: .A, session: OfficialSession(sid: "sid-A-cancel123", cookie: "sid=sid-A-cancel123"))
        let accB = try await store.saveLogin(slot: .B, session: OfficialSession(sid: "sid-B-cancel123", cookie: "sid=sid-B-cancel123"))
        let now = Date()
        let seatA = SeatInfo(seq: 21, label: "21座", officialSeatDesc: "21座", available: true, row: 6, storySeq: 1, side: "left", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)
        let seatB = SeatInfo(seq: 22, label: "22座", officialSeatDesc: "22座", available: true, row: 6, storySeq: 1, side: "right", isWindow: true, isAisle: false, nearDoor: false, nearEmergencyExit: false, selectionPreference: nil)
        let orderA = OrderRecord(id: "ord-rec-a", accountId: accA.id, slot: .A, seat: seatA, selectionReason: "手动选座：21座", status: .success, orderId: "320901", fareFen: 500, hasPayment: true, paymentError: nil, error: nil, submittedAt: now, createdAt: now, updatedAt: now)
        let orderB = OrderRecord(id: "ord-rec-b", accountId: accB.id, slot: .B, seat: seatB, selectionReason: "手动选座：22座", status: .success, orderId: "320902", fareFen: 500, hasPayment: true, paymentError: nil, error: nil, submittedAt: now, createdAt: now, updatedAt: now)
        try vault.save(PaymentHandoffData(paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect", formData: GatewayFormFields(partnerid: "P", jsonData: "J", sign: "S")), key: "payment:\(orderA.id)")
        try vault.save(PaymentHandoffData(paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect", formData: GatewayFormFields(partnerid: "P", jsonData: "J", sign: "S")), key: "payment:\(orderB.id)")

        let task = BookingTask(
            id: "task-cancel-dual",
            planId: "plan-cancel-dual",
            routeLabel: "测试班次",
            date: "2099-12-31",
            depart: "21:00:00",
            mode: .dual,
            status: .paymentPending,
            orders: [orderA, orderB],
            error: nil,
            preflightStartedAt: now,
            officialOpenObservedAt: now,
            seatRequestStartedAt: now,
            createdAt: now,
            updatedAt: now
        )
        store.tasks = [task]
        XCTAssertEqual(store.tasks[0].activePayableOrderCount(), 2)

        try await store.cancelOrder(taskId: task.id, orderRecordId: orderA.id)
        XCTAssertEqual(cancelledIds, ["320901"])
        XCTAssertEqual(store.tasks[0].orders[0].status, .cancelled)
        XCTAssertFalse(store.tasks[0].orders[0].hasPayment)
        XCTAssertNil(store.paymentHandoff(for: orderA.id))
        XCTAssertEqual(store.tasks[0].status, .partialPaymentPending)
        XCTAssertEqual(store.tasks[0].activePayableOrderCount(), 1)

        try await store.cancelOrder(taskId: task.id, orderRecordId: orderB.id)
        XCTAssertEqual(cancelledIds, ["320901", "320902"])
        XCTAssertEqual(store.tasks[0].orders[1].status, .cancelled)
        XCTAssertEqual(store.tasks[0].status, .cancelled)
        XCTAssertEqual(store.tasks[0].activePayableOrderCount(), 0)
        XCTAssertTrue(store.hasClearableHistory)
    }

    @MainActor
    func testAutoHandoffFallsBackToLocalPhoneRelayWhenRemoteUnreachable() async throws {
        let (store, _) = makeStore()
        defer {
            store.paymentRelayURL = ""
            store.paymentRelaySecret = ""
        }
        store.paymentRelayURL = "https://unreachable.example.test"
        store.paymentRelaySecret = "secret"
        MockURLProtocol.handler = { _ in throw URLError(.timedOut) }

        let handoff = PaymentHandoffData(
            paymentUrl: "https://pay.bucm.edu.cn/PayPreService/showselect",
            formData: GatewayFormFields(partnerid: "P", jsonData: "J", sign: "S")
        )
        let result = try await store.issueWeChatHandoffURL(for: handoff, channel: .auto)
        XCTAssertFalse(result.isPublic)
        XCTAssertEqual(result.url.host, "127.0.0.1")
        XCTAssertTrue(result.url.path.hasPrefix("/pay/"))
    }

    func testGatewayViaWebVPNRoutesThroughProxyAndMergesCookies() async throws {
        let client = OfficialClient(timeout: 5.0, protocolClasses: [MockURLProtocol.self])
        let auth = OfficialSession(sid: "s+1", cookie: "sid=s+1")
        var capturedURL: URL?
        var capturedCookie: String?
        var capturedReferer: String?

        MockURLProtocol.handler = { request in
            capturedURL = request.url
            capturedCookie = request.value(forHTTPHeaderField: "Cookie")
            capturedReferer = request.value(forHTTPHeaderField: "Referer")
            return (200, self.jsonData(["code": 0, "body": ["user_no": "U1", "real_name": "测试"]]))
        }

        let record = try await client.fetchUserInfo(
            session: auth,
            slot: .A,
            viaWebVPN: true,
            webVPNCookieHeader: "wengine_vpn_ticketwebvpn_bucm_edu_cn=vpn1"
        )
        XCTAssertEqual(record.userNo, "U1")
        XCTAssertEqual(capturedURL?.host, "webvpn.bucm.edu.cn")
        XCTAssertTrue(capturedURL?.path.contains(WebVPNURLRewriter.encryptHost(WebVPNTargetHost.shuttle.rawValue)) == true)
        XCTAssertTrue(URLComponents(url: try XCTUnwrap(capturedURL), resolvingAgainstBaseURL: false)?.percentEncodedQuery?.contains("sid=s%2B1") == true)
        XCTAssertEqual(capturedCookie, "wengine_vpn_ticketwebvpn_bucm_edu_cn=vpn1; sid=s+1")
        XCTAssertTrue(capturedReferer?.hasPrefix("https://webvpn.bucm.edu.cn/https/") == true)
    }
}

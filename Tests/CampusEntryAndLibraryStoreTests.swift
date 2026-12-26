import Foundation
import XCTest
@testable import ShuttleSeat

private final class MockStoreVault: VaultStorage {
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

    func hasValue(forKey key: String) -> Bool {
        return storage[key] != nil
    }
}

@MainActor
private final class MockWebVPNAuth: WebVPNAuthProviding {
    var webVPNSession: WebVPNSession?
    var visitorSession: CampusVisitorSession?
    var refreshResult = true

    var isWebVPNAuthenticated: Bool { webVPNSession != nil }
    var isVisitorAuthenticated: Bool { visitorSession != nil }

    func verifyWebVPNSession() async -> Bool {
        return refreshResult && webVPNSession != nil
    }

    func refreshWebVPNSessionIfNeeded() async -> Bool {
        return refreshResult && webVPNSession != nil
    }

    func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String) {
        guard var session = webVPNSession else { return }
        let cookieHeader = newCookieHeader
        session.cookieHeader = cookieHeader
        webVPNSession = session
    }

    func updateVisitorCookieIfRefreshed(_ newCookieHeader: String) {
        guard var session = visitorSession else { return }
        session.cookieHeader = newCookieHeader
        visitorSession = session
    }

    func saveVisitorSession(_ session: CampusVisitorSession) {
        visitorSession = session
    }
}

private final class MockCampusURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var headersProvider: ((URLRequest) -> [String: String])?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (status, data) = try handler(request)
            var headers = Self.headersProvider?(request) ?? [:]
            if headers["Content-Type"] == nil {
                headers["Content-Type"] = "application/json; charset=utf-8"
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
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

final class CampusEntryAndLibraryStoreTests: XCTestCase {
    private var tempDir: URL!
    private static let debounceKey = "campus_entry_auto_debounce"

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("campus-library-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        MockCampusURLProtocol.handler = nil
        MockCampusURLProtocol.headersProvider = nil
        UserDefaults.standard.removeObject(forKey: Self.debounceKey)
    }

    override func tearDownWithError() throws {
        MockCampusURLProtocol.handler = nil
        MockCampusURLProtocol.headersProvider = nil
        UserDefaults.standard.removeObject(forKey: Self.debounceKey)
        if let tempDir = tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeMockCampusClient() -> CampusEntryClient {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.protocolClasses = [MockCampusURLProtocol.self]
        return CampusEntryClient(session: URLSession(configuration: config))
    }

    private func jsonData(_ object: Any) -> Data {
        return try! JSONSerialization.data(withJSONObject: object)
    }

    // MARK: - 1. CampusEntryClient Form & Multipart

    func testBuildFormDataJSONKeysOverridesPrefillFallbackAndValidation() throws {
        let startData = CampusEntryStartData(
            formId: "260",
            departmentId: 42,
            departmentName: "信息中心",
            name: "预填姓名",
            idCardType: "身份证",
            idCard: "110101199901011234",
            mobile: "13800138000",
            genderOptions: CampusEntryFormOption.fallbackGenderOptions,
            campusOptions: CampusEntryFormOption.fallbackCampusOptions
        )

        let overrideProfile = CampusEntryProfile(
            id: "p-1",
            label: "本人",
            name: "张三",
            idCardType: "护照",
            idCard: "E12345678",
            mobile: "13900139000",
            genderValue: "2",
            campus: .liangxiang,
            licensePlate: "京A12345",
            reason: "学术交流",
            isDefault: true
        )

        let start = Date(timeIntervalSince1970: 1_797_091_200) // 2026-12-12T16:00:00Z
        let end = start.addingTimeInterval(24 * 3600)
        let jsonString = try CampusEntryClient.buildFormDataJSON(
            startData: startData,
            profile: overrideProfile,
            campus: .hepingjie,
            startDate: start,
            endDate: end
        )
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any]
        )
        let form = try XCTUnwrap(root["260"] as? [String: Any])
        XCTAssertEqual(form["User_5"] as? String, "张三")
        XCTAssertEqual(form["User_46"] as? String, "护照")
        XCTAssertEqual(form["User_7"] as? String, "E12345678")
        XCTAssertEqual(form["User_12"] as? String, "13900139000")
        XCTAssertEqual(form["Input_13"] as? String, "京A12345")
        XCTAssertEqual(form["Input_17"] as? String, "学术交流")
        XCTAssertEqual((form["RepeatTable_22"] as? [Any])?.count, 0)

        let radio = try XCTUnwrap(form["Radio_10"] as? [String: Any])
        XCTAssertEqual(radio["value"] as? String, "2")
        XCTAssertEqual(radio["defaultChecked"] as? Bool, true)

        let checkbox = try XCTUnwrap(form["Checkbox_15"] as? [[String: Any]])
        XCTAssertEqual(checkbox.count, 1)
        XCTAssertEqual(checkbox.first?["value"] as? String, "2")

        let rangeNumbers = try XCTUnwrap(form["CalendarRange_20"] as? [NSNumber])
        let range = rangeNumbers.map { $0.int64Value }
        XCTAssertEqual(range, [1_797_091_200_000, 1_797_177_600_000])
        XCTAssertEqual(String(range[0]).count, 13)
        XCTAssertEqual(String(range[1]).count, 13)

        // Fallback to startData prefill when profile fields are blank, and custom dynamic formId.
        var customStartData = startData
        customStartData.formId = "315"
        let blankProfile = CampusEntryProfile(
            id: "p-2",
            label: "空字段",
            name: "  ",
            idCardType: "",
            idCard: "",
            mobile: "",
            genderValue: "1",
            campus: .wangjing,
            licensePlate: "",
            reason: "入校办事"
        )
        let fallbackJSON = try CampusEntryClient.buildFormDataJSON(
            startData: customStartData,
            profile: blankProfile,
            campus: .wangjing,
            startDate: start,
            endDate: end
        )
        let fallbackRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(fallbackJSON.utf8)) as? [String: Any]
        )
        let fallbackForm = try XCTUnwrap(fallbackRoot["315"] as? [String: Any])
        XCTAssertEqual(fallbackForm["User_5"] as? String, "预填姓名")
        XCTAssertEqual(fallbackForm["User_46"] as? String, "身份证")
        XCTAssertEqual(fallbackForm["User_7"] as? String, "110101199901011234")
        XCTAssertEqual(fallbackForm["User_12"] as? String, "13800138000")

        // Invalid date range throws invalidDateRange.
        XCTAssertThrowsError(try CampusEntryClient.buildFormDataJSON(
            startData: startData,
            profile: overrideProfile,
            campus: .hepingjie,
            startDate: start,
            endDate: start
        )) { error in
            guard case CampusEntryError.invalidDateRange = error else {
                XCTFail("Expected invalidDateRange, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try CampusEntryClient.buildFormDataJSON(
            startData: startData,
            profile: overrideProfile,
            campus: .hepingjie,
            startDate: Date(timeIntervalSince1970: 100),
            endDate: end
        )) { error in
            guard case CampusEntryError.invalidDateRange = error else {
                XCTFail("Expected invalidDateRange, got \(error)")
                return
            }
        }
    }

    func testBuildMultipartBodyFormat() {
        let boundary = "CampusEntry-TestBoundary"
        let saveBody = CampusEntryClient.buildMultipartBody(
            fields: [
                ("app_id", "177"),
                ("department_id", "42"),
                ("form_data", "{\"260\":{}}"),
                ("load_id[]", "0")
            ],
            boundary: boundary
        )
        let saveText = String(decoding: saveBody, as: UTF8.self)
        XCTAssertTrue(saveText.contains("--\(boundary)\r\nContent-Disposition: form-data; name=\"app_id\"\r\n\r\n177\r\n"))
        XCTAssertTrue(saveText.contains("name=\"department_id\"\r\n\r\n42\r\n"))
        XCTAssertTrue(saveText.contains("name=\"form_data\"\r\n\r\n{\"260\":{}}\r\n"))
        XCTAssertTrue(saveText.contains("name=\"load_id[]\"\r\n\r\n0\r\n"))
        XCTAssertTrue(saveText.hasSuffix("--\(boundary)--\r\n"))

        let startBody = CampusEntryClient.buildMultipartBody(
            fields: [("sess_id", "sess-123"), ("data", "{}")],
            boundary: boundary
        )
        let startText = String(decoding: startBody, as: UTF8.self)
        XCTAssertTrue(startText.contains("name=\"sess_id\"\r\n\r\nsess-123\r\n"))
        XCTAssertTrue(startText.contains("name=\"data\"\r\n\r\n{}\r\n"))
    }

    // MARK: - 2. CampusEntryStore

    @MainActor
    func testCampusEntryStoreProfileCRUDAndKeychainIsolation() {
        let vault = MockStoreVault()
        let auth = MockWebVPNAuth()
        let store = CampusEntryStore(
            authProvider: auth,
            client: makeMockCampusClient(),
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )

        let p1 = CampusEntryProfile(
            id: "prof-1",
            label: "个人",
            name: "测试用户A",
            idCard: "11010119990101001X",
            mobile: "13800000001",
            campus: .liangxiang,
            isDefault: false
        )
        store.upsertProfile(p1)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertEqual(store.defaultProfile?.id, "prof-1")
        XCTAssertTrue(store.profiles[0].isDefault)
        XCTAssertTrue(vault.hasValue(forKey: "campus_entry:profiles"))

        let p2 = CampusEntryProfile(
            id: "prof-2",
            label: "家属",
            name: "测试用户B",
            idCard: "110101199901010028",
            mobile: "13800000002",
            campus: .hepingjie,
            isDefault: true
        )
        store.upsertProfile(p2)
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertEqual(store.defaultProfile?.id, "prof-2")
        XCTAssertFalse(store.profiles.first(where: { $0.id == "prof-1" })?.isDefault ?? true)

        store.setDefaultProfile(id: "prof-1")
        XCTAssertEqual(store.defaultProfile?.id, "prof-1")

        store.deleteProfile(id: "prof-1")
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertEqual(store.defaultProfile?.id, "prof-2")

        let reloaded = CampusEntryStore(
            authProvider: auth,
            client: makeMockCampusClient(),
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )
        XCTAssertEqual(reloaded.profiles.map { $0.id }, ["prof-2"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("campus-entry-records.json").path))
    }

    @MainActor
    func testCampusEntryStoreSubmitDebounceAndRecordsDiskPrivacy() async throws {
        let vault = MockStoreVault()
        let auth = MockWebVPNAuth()
        auth.visitorSession = CampusVisitorSession(cookieHeader: "JSESSIONID=mock-visitor", viaWebVPN: false)

        let store = CampusEntryStore(
            authProvider: auth,
            client: makeMockCampusClient(),
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )
        store.upsertProfile(CampusEntryProfile(
            id: "prof-main",
            label: "本人",
            name: "李四",
            idCard: "411122199808080037",
            mobile: "13700137000",
            campus: .liangxiang,
            licensePlate: "京B99999",
            isDefault: true
        ))

        var requestCount = 0
        MockCampusURLProtocol.handler = { request in
            requestCount += 1
            let path = request.url?.path ?? ""
            if path.hasSuffix("/app-check") {
                return (200, self.jsonData(["e": "OK", "d": ["eligible": true]]))
            }
            if path.hasSuffix("/get-start-department") {
                return (200, self.jsonData(["e": "OK", "d": ["id": 7, "name": "访客部门"]]))
            }
            if path.hasSuffix("/form/start-data") {
                return (200, self.jsonData(["e": "OK", "d": ["formId": "260"]]))
            }
            if path.hasSuffix("/app/save") {
                return (200, self.jsonData(["e": "OK", "d": ["id": "sess-9001"]]))
            }
            if path.hasSuffix("/app/start") {
                return (200, self.jsonData(["e": "OK", "d": [:]]))
            }
            throw URLError(.badURL)
        }

        let fixedNow = Date(timeIntervalSince1970: 1_797_091_200)
        let first = await store.submitEntry(campusOverride: .hepingjie, source: .app, now: fixedNow)
        guard case .success(let record) = first else {
            XCTFail("Expected .success, got \(first)")
            return
        }
        XCTAssertEqual(record.campus, .hepingjie)
        XCTAssertEqual(record.sessionId, "sess-9001")
        XCTAssertTrue(store.hasSubmittedToday(profileId: "prof-main", campus: .hepingjie, now: fixedNow))
        XCTAssertEqual(requestCount, 5)

        // Verify disk records file never leaks profile PII (name, idCard, mobile, licensePlate).
        let recordsFile = tempDir.appendingPathComponent("campus-entry-records.json")
        let recordsText = try String(contentsOf: recordsFile, encoding: .utf8)
        XCTAssertFalse(recordsText.contains("411122199808080037"))
        XCTAssertFalse(recordsText.contains("13700137000"))
        XCTAssertFalse(recordsText.contains("李四"))
        XCTAssertFalse(recordsText.contains("京B99999"))

        // Second submission on the same day & campus debounces with zero network calls.
        MockCampusURLProtocol.handler = { _ in
            XCTFail("Debounced submitEntry must not issue network requests")
            throw URLError(.cancelled)
        }
        store.autoDebounceEnabled = true
        let second = await store.submitEntry(campusOverride: .hepingjie, source: .shortcut, forceRepeat: false, now: fixedNow)
        guard case .alreadySubmitted(let existing) = second else {
            XCTFail("Expected .alreadySubmitted, got \(second)")
            return
        }
        XCTAssertEqual(existing.id, record.id)
    }

    @MainActor
    func testCampusEntryStoreDeepLinkParsing() async {
        let vault = MockStoreVault()
        let auth = MockWebVPNAuth()
        auth.visitorSession = CampusVisitorSession(cookieHeader: "JSESSIONID=mock-visitor", viaWebVPN: false)

        let store = CampusEntryStore(
            authProvider: auth,
            client: makeMockCampusClient(),
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )
        store.upsertProfile(CampusEntryProfile(
            id: "prof-dl",
            label: "默认",
            name: "王五",
            idCard: "110101199901019999",
            mobile: "13600136000",
            campus: .wangjing,
            isDefault: true
        ))

        MockCampusURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/app-check") { return (200, self.jsonData(["e": "OK", "d": ["eligible": true]])) }
            if path.hasSuffix("/get-start-department") { return (200, self.jsonData(["e": "OK", "d": ["id": 7, "name": "访客"]])) }
            if path.hasSuffix("/form/start-data") { return (200, self.jsonData(["e": "OK", "d": ["formId": "260"]])) }
            if path.hasSuffix("/app/save") { return (200, self.jsonData(["e": "OK", "d": ["id": "sess-dl"]])) }
            if path.hasSuffix("/app/start") { return (200, self.jsonData(["e": "OK", "d": [:]])) }
            throw URLError(.badURL)
        }

        let invalidURLs = [
            "https://campus-entry/book?campus=和平街",
            "shuttleseat://other-host/book?campus=和平街",
            "shuttleseat://campus-entry/other?campus=和平街",
            "shuttleseat://campus-entry/book?campus=unknown",
            "shuttleseat://campus-entry/book?campus=和平街&campus=良乡",
            "shuttleseat://campus-entry/book?force=2"
        ]
        for raw in invalidURLs {
            let handled = await store.handleDeepLink(URL(string: raw)!)
            XCTAssertFalse(handled, "Expected invalid deep link to be ignored: \(raw)")
        }
        XCTAssertTrue(store.records.isEmpty)

        let hepingjieURL = URL(string: "shuttleseat://campus-entry/book?campus=%E5%92%8C%E5%B9%B3%E8%A1%97")!
        let handledHepingjie = await store.handleDeepLink(hepingjieURL)
        XCTAssertTrue(handledHepingjie)
        XCTAssertEqual(store.records.first?.campus, .hepingjie)
        XCTAssertEqual(store.records.first?.source, .deepLink)

        let liangxiangURL = URL(string: "shuttleseat://campus-entry/book?campus=liangxiang")!
        let handledLiangxiang = await store.handleDeepLink(liangxiangURL)
        XCTAssertTrue(handledLiangxiang)
        XCTAssertEqual(store.records.first?.campus, .liangxiang)
        XCTAssertEqual(store.records.first?.source, .deepLink)
    }

    // MARK: - 3. LibraryClient Helpers

    func testLibraryClientParseHTTPDate() {
        let expected = Date(timeIntervalSince1970: 1_797_091_200) // Sat, 12 Dec 2026 16:00:00 GMT
        XCTAssertEqual(LibraryClient.parseHTTPDate("Sat, 12 Dec 2026 16:00:00 GMT"), expected)
        XCTAssertEqual(LibraryClient.parseHTTPDate(" Saturday, 12-Dec-26 16:00:00 GMT "), expected)
        XCTAssertEqual(LibraryClient.parseHTTPDate("Sat Dec 12 16:00:00 2026"), expected)
        XCTAssertNil(LibraryClient.parseHTTPDate(nil))
        XCTAssertNil(LibraryClient.parseHTTPDate(""))
        XCTAssertNil(LibraryClient.parseHTTPDate("2026-12-12 16:00:00"))
    }

    func testLibraryErrorIsRetryableSeatConflict() {
        XCTAssertTrue(LibraryError.apiError(code: 1, message: "该座位已被预约").isRetryableSeatConflict)
        XCTAssertTrue(LibraryError.seatUnavailable("座位已被占用").isRetryableSeatConflict)
        XCTAssertTrue(LibraryError.apiError(code: 1, message: "时间冲突").isRetryableSeatConflict)
        XCTAssertTrue(LibraryError.apiError(code: 1, message: "当前不可预约").isRetryableSeatConflict)

        XCTAssertFalse(LibraryError.apiError(code: 1, message: "当前时段已有预约").isRetryableSeatConflict)
        XCTAssertFalse(LibraryError.apiError(code: 1, message: "已经有预约记录").isRetryableSeatConflict)
        XCTAssertFalse(LibraryError.apiError(code: 1, message: "已有有效预约").isRetryableSeatConflict)
        XCTAssertFalse(LibraryError.authRequired.isRetryableSeatConflict)
        XCTAssertFalse(LibraryError.tokenExpired.isRetryableSeatConflict)
        XCTAssertFalse(LibraryError.network("连接超时").isRetryableSeatConflict)
        XCTAssertFalse(LibraryError.invalidResponse().isRetryableSeatConflict)
    }

    // MARK: - 4. LibraryStore Persistence & Scheduling

    @MainActor
    func testLibraryStoreScheduleCancelKeepAliveAndPersistence() throws {
        let auth = MockWebVPNAuth()
        auth.webVPNSession = WebVPNSession(cookieHeader: "secret_cookie=should_never_be_persisted")
        let store = LibraryStore(
            authProvider: auth,
            stateDirectory: tempDir,
            autoStartScheduler: false,
            enableNotifications: false
        )

        var demandChanges: [Bool] = []
        store.onKeepAliveDemandChanged = { [weak store] in
            demandChanges.append(store?.hasPendingScheduledPlan ?? false)
        }

        let candidate = LibrarySeatCandidate(devId: 1001, devName: "2N183", xPercent: 8.25, yPercent: 89.55)
        let plan = try store.scheduleSeatPlan(
            roomId: 10,
            roomName: "二层北区",
            labName: "良乡图书馆",
            targetDate: "2026-12-14",
            startTime: "08:00",
            endTime: "12:00",
            candidateSeats: [candidate],
            allowSameRoomFallback: true,
            memo: "备考"
        )

        var beijing = Calendar(identifier: .gregorian)
        beijing.timeZone = BeijingTime.timeZone
        let expectedOpening = beijing.date(from: DateComponents(
            calendar: beijing,
            timeZone: BeijingTime.timeZone,
            year: 2026,
            month: 12,
            day: 13,
            hour: 0,
            minute: 0,
            second: 0
        ))
        XCTAssertEqual(plan.plannedOpeningAt, expectedOpening)
        XCTAssertEqual(plan.status, .scheduled)
        XCTAssertTrue(store.hasPendingScheduledPlan)
        XCTAssertEqual(store.activePlanCount, 1)
        XCTAssertEqual(demandChanges, [true])

        store.toggleFavoriteSeat(roomId: 10, devId: 1001)
        XCTAssertTrue(store.isFavoriteSeat(roomId: 10, devId: 1001))

        let member = LibraryMemberCandidate(accNo: 2001, pid: "2024001", logonName: "2024001", trueName: "同行同学")
        store.addCompanion(member)
        store.addCompanion(member)
        XCTAssertEqual(store.companions.count, 1)

        // Verify persisted JSON excludes cookies/tokens.
        let stateFile = tempDir.appendingPathComponent("library-workbench-state.json")
        let persistedText = try String(contentsOf: stateFile, encoding: .utf8)
        XCTAssertFalse(persistedText.contains("should_never_be_persisted"))
        XCTAssertFalse(persistedText.contains("secret_cookie"))

        store.cancelPlan(id: plan.id)
        XCTAssertEqual(store.plans.first?.status, .cancelled)
        XCTAssertFalse(store.hasPendingScheduledPlan)
        XCTAssertEqual(store.activePlanCount, 0)
        XCTAssertEqual(demandChanges, [true, false])

        store.removeCompanion(accNo: 2001)
        XCTAssertTrue(store.companions.isEmpty)

        // Reload from disk verifies plans, favorites, and companions round-trip cleanly.
        store.toggleFavoriteSeat(roomId: 10, devId: 1002)
        store.addCompanion(member)
        let reloaded = LibraryStore(
            authProvider: auth,
            stateDirectory: tempDir,
            autoStartScheduler: false,
            enableNotifications: false
        )
        XCTAssertEqual(reloaded.plans.count, 1)
        XCTAssertEqual(reloaded.plans.first?.status, .cancelled)
        XCTAssertTrue(reloaded.isFavoriteSeat(roomId: 10, devId: 1001))
        XCTAssertTrue(reloaded.isFavoriteSeat(roomId: 10, devId: 1002))
        XCTAssertEqual(reloaded.companions.map { $0.accNo }, [2001])

        reloaded.toggleFavoriteSeat(roomId: 10, devId: 1001)
        XCTAssertFalse(reloaded.isFavoriteSeat(roomId: 10, devId: 1001))
    }

    // MARK: - 5. Multi-Campus & Library CAS SSO Recovery

    func testBuildFormDataJSONAllSevenCampusCombinations() throws {
        let startData = CampusEntryStartData(
            formId: "260",
            departmentId: 42,
            departmentName: "信息中心",
            name: "测试",
            idCardType: "身份证",
            idCard: "110101199901011234",
            mobile: "13800138000",
            genderOptions: CampusEntryFormOption.fallbackGenderOptions,
            campusOptions: CampusEntryFormOption.fallbackCampusOptions
        )
        let profile = CampusEntryProfile(id: "p-multi", name: "测试", campuses: CampusLocation.allCases)
        let start = Date(timeIntervalSince1970: 1_797_091_200)
        let end = start.addingTimeInterval(24 * 3600)

        let combos: [([CampusLocation], [String])] = [
            ([.hepingjie], ["2"]),
            ([.liangxiang], ["1"]),
            ([.wangjing], ["3"]),
            ([.hepingjie, .liangxiang], ["2", "1"]),
            ([.hepingjie, .wangjing], ["2", "3"]),
            ([.liangxiang, .wangjing], ["1", "3"]),
            ([.wangjing, .hepingjie, .liangxiang, .hepingjie], ["2", "1", "3"])
        ]

        for (campuses, expectedValues) in combos {
            let jsonString = try CampusEntryClient.buildFormDataJSON(
                startData: startData,
                profile: profile,
                campuses: campuses,
                startDate: start,
                endDate: end
            )
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any])
            let form = try XCTUnwrap(root["260"] as? [String: Any])
            let checkbox = try XCTUnwrap(form["Checkbox_15"] as? [[String: Any]])
            let values = checkbox.compactMap { item -> String? in
                if let str = item["value"] as? String { return str }
                if let num = item["value"] as? NSNumber { return num.stringValue }
                return nil
            }
            XCTAssertEqual(values, expectedValues)
            if let wangjingItem = checkbox.first(where: { ($0["name"] as? String) == "望京" }) {
                XCTAssertTrue(wangjingItem["value"] is NSNumber && !(wangjingItem["value"] is String))
                XCTAssertEqual((wangjingItem["value"] as? NSNumber)?.intValue, 3)
            }
            XCTAssertTrue(checkbox.allSatisfy { ($0["defaultChecked"] as? Bool) == true })
        }
    }

    @MainActor
    func testCampusEntryLegacySingleCampusCodableAndUpsertNormalization() throws {
        let legacyProfileJSON = """
        {"id":"legacy-1","label":"旧档案","name":"甲","idCardType":"身份证","idCard":"110101199901010011","mobile":"13800001111","genderValue":"1","campus":"liangxiang","licensePlate":"","reason":"办事","isDefault":true}
        """
        let decodedProfile = try JSONDecoder().decode(CampusEntryProfile.self, from: Data(legacyProfileJSON.utf8))
        XCTAssertEqual(decodedProfile.campuses, [.liangxiang])
        XCTAssertEqual(decodedProfile.campus, .liangxiang)

        let legacyRecordJSON = """
        {"id":"rec-1","profileId":"legacy-1","campus":"wangjing","day":"2026-12-12","submittedAt":1797091200,"sessionId":"sess-old","source":"app","route":"webVPN","status":"submitted"}
        """
        let decodedRecord = try JSONDecoder().decode(CampusEntryRecord.self, from: Data(legacyRecordJSON.utf8))
        XCTAssertEqual(decodedRecord.campuses, [.wangjing])
        XCTAssertEqual(decodedRecord.campus, .wangjing)

        let vault = MockStoreVault()
        let auth = MockWebVPNAuth()
        let store = CampusEntryStore(
            authProvider: auth,
            client: makeMockCampusClient(),
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )
        var messy = CampusEntryProfile(id: "norm-1", label: "乱序", name: "乙", campuses: [.wangjing, .hepingjie, .wangjing])
        store.upsertProfile(messy)
        XCTAssertEqual(store.profiles.first?.campuses, [.hepingjie, .wangjing])

        messy.campuses = []
        store.upsertProfile(messy)
        XCTAssertEqual(store.profiles.first?.campuses, [.hepingjie])

        let reloaded = CampusEntryStore(
            authProvider: auth,
            client: makeMockCampusClient(),
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )
        XCTAssertEqual(reloaded.profiles.first?.campuses, store.profiles.first?.campuses)
    }

    @MainActor
    func testCampusEntryMultiCampusDebounceAndDeepLinks() async {
        let vault = MockStoreVault()
        let auth = MockWebVPNAuth()
        auth.visitorSession = CampusVisitorSession(cookieHeader: "JSESSIONID=mock", viaWebVPN: false)
        let store = CampusEntryStore(
            authProvider: auth,
            client: makeMockCampusClient(),
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )
        store.upsertProfile(CampusEntryProfile(
            id: "prof-mc",
            label: "多校区",
            name: "赵六",
            idCard: "110101199901010099",
            mobile: "13500135000",
            campuses: CampusLocation.allCases,
            isDefault: true
        ))

        var submitCalls = 0
        MockCampusURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/app-check") { return (200, self.jsonData(["e": "OK", "d": ["eligible": true]])) }
            if path.hasSuffix("/get-start-department") { return (200, self.jsonData(["e": "OK", "d": ["id": 7, "name": "访客"]])) }
            if path.hasSuffix("/form/start-data") { return (200, self.jsonData(["e": "OK", "d": ["formId": "260"]])) }
            if path.hasSuffix("/app/save") { submitCalls += 1; return (200, self.jsonData(["e": "OK", "d": ["id": "s-\(submitCalls)"]])) }
            if path.hasSuffix("/app/start") { return (200, self.jsonData(["e": "OK", "d": [:]])) }
            throw URLError(.badURL)
        }

        let fixedNow = Date(timeIntervalSince1970: 1_797_091_200)
        _ = await store.submitEntry(campusesOverride: [.hepingjie], source: .app, now: fixedNow)
        _ = await store.submitEntry(campusesOverride: [.liangxiang], source: .app, now: fixedNow)
        XCTAssertEqual(submitCalls, 2)

        // Union of today's records covers [.hepingjie, .liangxiang] -> debounced with 0 network calls.
        let unionCovered = await store.submitEntry(campusesOverride: [.hepingjie, .liangxiang], source: .shortcut, now: fixedNow)
        guard case .alreadySubmitted = unionCovered else {
            XCTFail("Expected union-covered debounce, got \(unionCovered)")
            return
        }
        XCTAssertEqual(submitCalls, 2)

        // Superset including .wangjing is NOT covered -> must submit.
        let superset = await store.submitEntry(campusesOverride: CampusLocation.allCases, source: .shortcut, now: fixedNow)
        guard case .success(let allRecord) = superset else {
            XCTFail("Expected superset submission to proceed, got \(superset)")
            return
        }
        XCTAssertEqual(allRecord.campuses, CampusLocation.allCases)
        XCTAssertEqual(submitCalls, 3)

        // Multi-campus deep links + invalid empty/unknown tokens rejected with zero network calls.
        let beforeDeepLinks = submitCalls
        for bad in [
            "shuttleseat://campus-entry/book?campus=%E5%92%8C%E5%B9%B3%E8%A1%97,",
            "shuttleseat://campus-entry/book?campus=%E5%92%8C%E5%B9%B3%E8%A1%97,unknown",
            "shuttleseat://campus-entry/book?campus=%E5%92%8C%E5%B9%B3%E8%A1%97&campus=%E8%89%AF%E4%B9%A1"
        ] {
            let handled = await store.handleDeepLink(URL(string: bad)!)
            XCTAssertFalse(handled)
        }
        XCTAssertEqual(submitCalls, beforeDeepLinks)

        let multiURL = URL(string: "shuttleseat://campus-entry/book?campus=%E5%92%8C%E5%B9%B3%E8%A1%97,%E8%89%AF%E4%B9%A1&force=1")!
        let handledMulti = await store.handleDeepLink(multiURL)
        XCTAssertTrue(handledMulti)
        XCTAssertEqual(store.records.first?.campuses, [.hepingjie, .liangxiang])

        let allURL = URL(string: "shuttleseat://campus-entry/book?campus=%E5%85%A8%E9%83%A8&force=1")!
        let handledAll = await store.handleDeepLink(allURL)
        XCTAssertTrue(handledAll)
        XCTAssertEqual(store.records.first?.campuses, CampusLocation.allCases)
    }

    @MainActor
    func testLibraryBootstrapCASLoginAndEnsureSessionRecovery() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.protocolClasses = [MockCampusURLProtocol.self]
        let mockClient = LibraryClient(session: URLSession(configuration: config))

        let auth = MockWebVPNAuth()
        auth.webVPNSession = WebVPNSession(cookieHeader: "wengine_vpn_ticketwebvpn_bucm_edu_cn=initial-ticket")
        let store = LibraryStore(
            authProvider: auth,
            client: mockClient,
            stateDirectory: tempDir,
            autoStartScheduler: false,
            enableNotifications: false
        )

        var userInfoCalls = 0
        var casHopVisited = false
        MockCampusURLProtocol.headersProvider = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/cas/login") {
                return [
                    "Location": "https://kjyy.bucm.edu.cn/#/home",
                    "Set-Cookie": "wengine_vpn_ticketwebvpn_bucm_edu_cn=refreshed-ticket; Path=/; Secure"
                ]
            }
            return [:]
        }
        MockCampusURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/ic-web/auth/userInfo") {
                userInfoCalls += 1
                if userInfoCalls == 1 {
                    return (200, self.jsonData(["code": 30001, "message": "未登录"]))
                }
                XCTAssertTrue(request.value(forHTTPHeaderField: "Cookie")?.contains("refreshed-ticket") == true)
                return (200, self.jsonData([
                    "code": 0,
                    "data": [
                        "accNo": 10086,
                        "pid": "2024001",
                        "logonName": "2024001",
                        "trueName": "北中医同学",
                        "token": "tok-sso-ok"
                    ]
                ]))
            }
            if url.contains("/ic-web/auth/address") {
                return (200, self.jsonData([
                    "code": 0,
                    "data": "https://cas.bucm.edu.cn/cas/login?service=https%3A%2F%2Fkjyy.bucm.edu.cn"
                ]))
            }
            if url.contains("/cas/login") {
                XCTAssertEqual(request.url?.host, "webvpn.bucm.edu.cn")
                casHopVisited = true
                return (302, Data())
            }
            return (200, Data("OK".utf8))
        }

        let recovered = try await store.ensureSession()
        XCTAssertTrue(casHopVisited)
        XCTAssertEqual(recovered.user.token, "tok-sso-ok")
        XCTAssertFalse(store.needsLibraryAuth)
        XCTAssertTrue(auth.webVPNSession?.cookieHeader.contains("refreshed-ticket") == true)

        // Network timeout during SSO must NOT misclassify as needsLibraryAuth = true.
        MockCampusURLProtocol.headersProvider = nil
        MockCampusURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/ic-web/auth/userInfo") {
                return (200, self.jsonData(["code": 30001, "message": "未登录"]))
            }
            if url.contains("/ic-web/auth/address") {
                throw URLError(.timedOut)
            }
            return (200, Data())
        }
        do {
            _ = try await store.ensureSession()
            XCTFail("Expected network error")
        } catch LibraryError.network {
            XCTAssertFalse(store.needsLibraryAuth)
        }

        // Untrusted external redirect host must fail auth and NEVER receive cookies.
        MockCampusURLProtocol.headersProvider = nil
        MockCampusURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("evil.example") {
                XCTFail("Must never send request or cookies to untrusted host")
            }
            if url.contains("/ic-web/auth/userInfo") {
                return (200, self.jsonData(["code": 30001, "message": "未登录"]))
            }
            if url.contains("/ic-web/auth/address") {
                return (200, self.jsonData(["code": 0, "data": "https://evil.example/steal"]))
            }
            return (200, Data())
        }
        do {
            _ = try await store.ensureSession()
            XCTFail("Expected authRequired")
        } catch LibraryError.authRequired {
            XCTAssertTrue(store.needsLibraryAuth)
        }
    }

    // MARK: - 6. CampusEntry Real HAR Schema, UN_AUTH & Server Error Propagation

    func testCampusEntryStartDataIgnoresFormAuthAndPreservesIntegerCampusValue() async throws {
        let client = makeMockCampusClient()
        MockCampusURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/get-start-department") {
                return (200, self.jsonData(["e": "OK", "m": "", "d": ["id": 2093, "name": "校外用户"]]))
            }
            if path.hasSuffix("/form/start-data") {
                let realLikePayload: [String: Any] = [
                    "e": "OK",
                    "m": "",
                    "d": [
                        "form_auth": [
                            "260": [
                                "User_5": "sn",
                                "User_7": "sn",
                                "User_12": "sn",
                                "User_46": "sn",
                                "Radio_10": "qy",
                                "Checkbox_15": "qy"
                            ]
                        ],
                        "form_data": [
                            "260": [
                                "User_5": "真实姓名",
                                "User_7": "110101200001011234",
                                "User_12": "13800138000",
                                "User_46": "身份证"
                            ]
                        ],
                        "forms": [
                            [
                                "id": 260,
                                "config": [
                                    "plugins": [
                                        "plugins": [
                                            "Radio_10": [
                                                "attr": [
                                                    "data": [
                                                        "options": [
                                                            ["_id": "live-male", "name": "男", "value": "1"],
                                                            ["_id": "live-female", "name": "女", "value": "2"]
                                                        ]
                                                    ]
                                                ]
                                            ],
                                            "Checkbox_15": [
                                                "attr": [
                                                    "data": [
                                                        "options": [
                                                            ["_id": "live-lx", "name": "良乡", "value": "1", "maxSelectCount": 0],
                                                            ["_id": "live-hpj", "name": "和平街", "value": "2"],
                                                            ["_id": "live-wj", "name": "望京", "value": 3]
                                                        ]
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
                return (200, self.jsonData(realLikePayload))
            }
            throw URLError(.badURL)
        }

        let startData = try await client.fetchStartData(route: .direct, cookieHeader: "process_uid=1; process_vd=abc")
        XCTAssertEqual(startData.formId, "260")
        XCTAssertEqual(startData.departmentId, 2093)
        XCTAssertEqual(startData.name, "真实姓名")
        XCTAssertEqual(startData.idCardType, "身份证")
        XCTAssertEqual(startData.idCard, "110101200001011234")
        XCTAssertEqual(startData.mobile, "13800138000")
        XCTAssertEqual(startData.genderOptions.first?._id, "live-male")
        XCTAssertEqual(startData.campusOptions.map(\._id), ["live-lx", "live-hpj", "live-wj"])

        let blankProfile = CampusEntryProfile(
            id: "p-live",
            name: "",
            idCardType: "",
            idCard: "",
            mobile: "",
            genderValue: "1",
            campuses: CampusLocation.allCases
        )
        let fractionalStart = Date(timeIntervalSince1970: 1_797_091_200.789)
        let fractionalEnd = fractionalStart.addingTimeInterval(24 * 3600)
        let jsonString = try CampusEntryClient.buildFormDataJSON(
            startData: startData,
            profile: blankProfile,
            campuses: CampusLocation.allCases,
            startDate: fractionalStart,
            endDate: fractionalEnd
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any])
        let form = try XCTUnwrap(root["260"] as? [String: Any])
        XCTAssertEqual(form["User_5"] as? String, "真实姓名")
        XCTAssertEqual(form["User_46"] as? String, "身份证")
        let range = try XCTUnwrap(form["CalendarRange_20"] as? [NSNumber]).map(\.int64Value)
        XCTAssertEqual(range, [1_797_091_200_000, 1_797_177_600_000])
        let checkbox = try XCTUnwrap(form["Checkbox_15"] as? [[String: Any]])
        let wj = try XCTUnwrap(checkbox.first(where: { ($0["_id"] as? String) == "live-wj" }))
        XCTAssertEqual((wj["value"] as? NSNumber)?.intValue, 3)
        XCTAssertFalse(wj["value"] is String)
    }

    @MainActor
    func testCampusEntryUnAuthAndServerErrorDetailsPropagation() async throws {
        let client = makeMockCampusClient()

        // 1. app-check returning UN_AUTH must throw authenticationRequired (not applicationUnavailable).
        MockCampusURLProtocol.handler = { _ in
            return (200, self.jsonData(["e": "UN_AUTH", "m": "请先登录", "d": [:]]))
        }
        do {
            _ = try await client.checkAppEligible(route: .direct, cookieHeader: "process_uid=expired")
            XCTFail("Expected authenticationRequired on UN_AUTH")
        } catch CampusEntryError.authenticationRequired {
            // Expected
        }

        // 2. app-check returning a session-expired payload without `e` must require auth.
        MockCampusURLProtocol.handler = { _ in
            return (200, self.jsonData([
                "message": "您的会话已经过期，请重新登录",
                "success": false,
                "url": "/login"
            ]))
        }
        do {
            _ = try await client.checkAppEligible(route: .direct, cookieHeader: "process_uid=expired")
            XCTFail("Expected authenticationRequired on session-expired payload")
        } catch CampusEntryError.authenticationRequired {
            // Expected
        }

        // 3. app-check returning is_apply == 0 with msg must surface server msg.
        MockCampusURLProtocol.handler = { _ in
            return (200, self.jsonData(["e": "OK", "m": "", "d": ["is_apply": 0, "msg": "仅限校外人员发起"]]))
        }
        do {
            _ = try await client.submitApplication(
                profile: CampusEntryProfile(id: "p1", name: "甲", idCard: "110101200001011234", mobile: "13800138000"),
                campuses: [.hepingjie],
                route: .direct,
                cookieHeader: "process_uid=1"
            )
            XCTFail("Expected applicationUnavailable with detail")
        } catch CampusEntryError.applicationUnavailable(let detail) {
            XCTAssertEqual(detail, "仅限校外人员发起")
        }

        // 3. app/save returning FORM_VALIDATE_ERROR must surface mapped field reason.
        MockCampusURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/app-check") { return (200, self.jsonData(["e": "OK", "d": ["is_apply": 1, "msg": ""]])) }
            if path.hasSuffix("/get-start-department") { return (200, self.jsonData(["e": "OK", "d": ["id": 2093, "name": "校外用户"]])) }
            if path.hasSuffix("/form/start-data") { return (200, self.jsonData(["e": "OK", "d": ["formId": "260"]])) }
            if path.hasSuffix("/app/save") {
                return (200, self.jsonData([
                    "e": "FORM_VALIDATE_ERROR",
                    "m": "",
                    "d": [["key": "Input_13", "type": "FORMAT", "message": "请输入正确的车牌号"]]
                ]))
            }
            throw URLError(.badURL)
        }
        do {
            _ = try await client.submitApplication(
                profile: CampusEntryProfile(id: "p1", name: "甲", idCard: "110101200001011234", mobile: "13800138000", licensePlate: "bad"),
                campuses: [.hepingjie],
                route: .direct,
                cookieHeader: "process_uid=1"
            )
            XCTFail("Expected applicationUnavailable on FORM_VALIDATE_ERROR")
        } catch CampusEntryError.applicationUnavailable(let detail) {
            XCTAssertEqual(detail, "车牌号：请输入正确的车牌号")
        }

        // 4. WebVPN-only store without visitorSession gives explicit visitor QR guidance.
        let vault = MockStoreVault()
        let auth = MockWebVPNAuth()
        auth.webVPNSession = WebVPNSession(cookieHeader: "wengine_vpn_ticketwebvpn_bucm_edu_cn=student-only")
        let store = CampusEntryStore(
            authProvider: auth,
            client: client,
            vault: vault,
            stateDirectory: tempDir,
            registerBridge: false
        )
        store.upsertProfile(CampusEntryProfile(
            id: "p-student",
            name: "测试",
            idCard: "110101200001011234",
            mobile: "13800138000",
            campuses: [.hepingjie],
            isDefault: true
        ))
        MockCampusURLProtocol.handler = { _ in
            return (200, self.jsonData(["e": "UN_AUTH", "m": "未登录", "d": [:]]))
        }
        let outcome = await store.submitEntry(source: .shortcut)
        guard case .failure(let message) = outcome else {
            XCTFail("Expected failure outcome, got \(outcome)")
            return
        }
        XCTAssertTrue(message.contains("访客微信会话"))
        XCTAssertEqual(outcome.message, message)

        // 5. fetchCampusEntrySessions parses /newservice/site/session/list rows.
        MockCampusURLProtocol.handler = { request in
            XCTAssertTrue(request.url?.path.hasSuffix("/newservice/site/session/list") == true)
            return (200, self.jsonData([
                "e": "OK",
                "m": "",
                "d": [
                    "list": [
                        [
                            "id": 261022753,
                            "app": ["id": 177, "name": ["zh": "来访人员自助预约入校申请"]],
                            "created": "2026-12-12 14:00:53",
                            "status": 4,
                            "curr_nodes": "已完成"
                        ]
                    ]
                ]
            ]))
        }
        let sessions = try await client.fetchCampusEntrySessions(route: .direct, cookieHeader: "process_uid=1")
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].id, 261022753)
        XCTAssertEqual(sessions[0].appId, 177)
        XCTAssertEqual(sessions[0].statusText, "已完成")
    }

    @MainActor
    func testLibraryStoreIgnoresCancellationErrors() async {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.protocolClasses = [MockCampusURLProtocol.self]
        let mockClient = LibraryClient(session: URLSession(configuration: config))

        let auth = MockWebVPNAuth()
        auth.webVPNSession = WebVPNSession(cookieHeader: "wengine_vpn_ticketwebvpn_bucm_edu_cn=mock-ticket")
        let store = LibraryStore(
            authProvider: auth,
            client: mockClient,
            stateDirectory: tempDir,
            autoStartScheduler: false,
            enableNotifications: false
        )

        MockCampusURLProtocol.handler = { _ in
            throw URLError(.cancelled)
        }

        await store.refreshOverview()
        XCTAssertFalse(store.isError)
        XCTAssertTrue(store.statusMessage.isEmpty)

        await store.loadSeats(roomId: 10, date: "2026-12-14")
        XCTAssertFalse(store.isError)
        XCTAssertTrue(store.statusMessage.isEmpty)

        await store.loadStudyRooms(kindId: 1, date: "2026-12-14")
        XCTAssertFalse(store.isError)
        XCTAssertTrue(store.statusMessage.isEmpty)

        await store.refreshMyReservations()
        XCTAssertFalse(store.isError)
        XCTAssertTrue(store.statusMessage.isEmpty)
    }

    @MainActor
    func testCampusEntryUsesStudentWebVPNSessionBeforeVisitorWebVPNSession() async {
        let client = makeMockCampusClient()
        let auth = MockWebVPNAuth()
        auth.visitorSession = CampusVisitorSession(
            cookieHeader: "eai-sess=visitor-ticket", viaWebVPN: true
        )
        auth.webVPNSession = WebVPNSession(cookieHeader: "wengine-vpn-ticket=student-ticket")
        let store = CampusEntryStore(
            authProvider: auth,
            client: client,
            vault: MockStoreVault(),
            stateDirectory: tempDir,
            registerBridge: false
        )

        MockCampusURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            guard path.hasSuffix("/newservice/site/user/baseinfo") else {
                return (404, Data())
            }
            if cookie.contains("wengine-vpn-ticket=student-ticket") {
                return (200, self.jsonData([
                    "e": "OK", "m": "",
                    "d": ["name": "学生本人", "idcard": "110101200001011234", "mobile": "13800138000"]
                ]))
            }
            return (200, self.jsonData(["e": "UN_AUTH", "m": "未认证！", "d": NSNull()]))
        }

        await store.syncProfileFromServer()

        XCTAssertFalse(store.isError)
        XCTAssertEqual(store.defaultProfile?.name, "学生本人")
    }

    @MainActor
    func testCampusEntryDoesNotFallbackFromVisitorToStudentSession() async {
        let client = makeMockCampusClient()
        let auth = MockWebVPNAuth()
        auth.visitorSession = CampusVisitorSession(cookieHeader: "eai-sess=visitor", viaWebVPN: true)
        auth.webVPNSession = WebVPNSession(cookieHeader: "wengine-vpn-ticket=student")
        let store = CampusEntryStore(
            authProvider: auth,
            client: client,
            vault: MockStoreVault(),
            stateDirectory: tempDir,
            registerBridge: false
        )
        store.upsertProfile(CampusEntryProfile(
            id: "visitor-only", name: "访客", idCard: "110101200001011234", mobile: "13800138000", isDefault: true
        ))
        MockCampusURLProtocol.handler = { _ in
            return (200, self.jsonData(["e": "UN_AUTH", "m": "未认证！", "d": NSNull()]))
        }

        let outcome = await store.submitEntry(source: .app, forceRepeat: true)

        guard case .failure(let message) = outcome else {
            XCTFail("Expected visitor auth failure")
            return
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(auth.webVPNSession?.cookieHeader.contains("bootstrapped") == true)
    }

    @MainActor
    func testCampusEntryStoreBootstrapsWebVPNCASLoginOnUnAuth() async {
        let client = makeMockCampusClient()
        let auth = MockWebVPNAuth()
        auth.webVPNSession = WebVPNSession(cookieHeader: "wengine_vpn_ticketwebvpn_bucm_edu_cn=initial-ticket")
        auth.visitorSession = nil

        let store = CampusEntryStore(
            authProvider: auth,
            client: client,
            vault: MockStoreVault(),
            stateDirectory: tempDir,
            registerBridge: false
        )

        var baseInfoCalls = 0
        var casBootstrapHit = false

        MockCampusURLProtocol.headersProvider = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/site/login/cas-login") {
                return [
                    "Location": "https://cas.bucm.edu.cn/cas/login?service=https%3A%2F%2Fworkflow.bucm.edu.cn%2Fsite%2Flogin%2Fcas-login"
                ]
            }
            if path.contains("/cas/login") {
                return [
                    "Set-Cookie": "wengine_vpn_ticketwebvpn_bucm_edu_cn=bootstrapped-ticket; Path=/; Secure",
                    "Location": "https://workflow.bucm.edu.cn/newservice/fe/site/m_portalHome"
                ]
            }
            return [:]
        }

        MockCampusURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            if path.hasSuffix("/site/login/cas-login") {
                casBootstrapHit = true
                return (302, Data())
            }
            if path.contains("/cas/login") {
                return (302, Data())
            }
            if path.hasSuffix("/newservice/fe/site/m_portalHome") {
                return (200, Data("<html>ok</html>".utf8))
            }
            if path.hasSuffix("/newservice/site/user/baseinfo") {
                baseInfoCalls += 1
                if cookie.contains("bootstrapped-ticket") {
                    return (200, self.jsonData([
                        "e": "OK",
                        "m": "",
                        "d": [
                            "name": "校内同学",
                            "idcard": "110101200001011234",
                            "mobile": "13800138000",
                            "idcard_type": "身份证"
                        ]
                    ]))
                }
                return (200, self.jsonData(["e": "UN_AUTH", "m": "未认证！", "d": NSNull()]))
            }
            return (404, Data())
        }

        await store.syncProfileFromServer()

        XCTAssertTrue(casBootstrapHit, "Expected WebVPN CAS SSO bootstrap to run on UN_AUTH")
        XCTAssertEqual(baseInfoCalls, 2, "Expected initial UN_AUTH plus retried baseinfo")
        XCTAssertFalse(store.isError)
        XCTAssertEqual(store.defaultProfile?.name, "校内同学")
        XCTAssertTrue(auth.webVPNSession?.cookieHeader.contains("bootstrapped-ticket") == true)
    }

    func testLibrarySearchMembersParsesOfficialPayloadWithoutTrueNameAndNullData() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCampusURLProtocol.self]
        let client = LibraryClient(session: URLSession(configuration: config))

        MockCampusURLProtocol.headersProvider = nil
        MockCampusURLProtocol.handler = { request in
            XCTAssertTrue(request.url?.path.contains("/ic-web/account/getMembers") == true)
            let query = request.url?.query ?? ""
            if query.contains("key=empty") {
                return (200, self.jsonData(["code": 0, "message": "ok", "data": NSNull()]))
            }
            return (200, self.jsonData([
                "code": 0,
                "message": "ok",
                "data": [
                    ["accNo": 3001, "logonName": "2024001(张三)", "localstatus": 1, "status": 1],
                    ["accNo": "3002", "logonName": "2024002", "localstatus": 2, "status": 1]
                ]
            ]))
        }

        let members = try await client.searchMembers(keyword: "2024", cookieHeader: "wengine_vpn_ticketwebvpn_bucm_edu_cn=t", token: "tok")
        XCTAssertEqual(members.count, 2)
        XCTAssertEqual(members[0].accNo, 3001)
        XCTAssertEqual(members[0].logonName, "2024001(张三)")
        XCTAssertEqual(members[0].trueName, "2024001(张三)")
        XCTAssertFalse(members[0].isDisabled)
        XCTAssertEqual(members[1].accNo, 3002)
        XCTAssertEqual(members[1].trueName, "2024002")
        XCTAssertTrue(members[1].isDisabled)

        let empty = try await client.searchMembers(keyword: "empty", cookieHeader: "wengine_vpn_ticketwebvpn_bucm_edu_cn=t", token: "tok")
        XCTAssertTrue(empty.isEmpty)
    }

    func testCampusEntryToleratesVariantPayloadsAndNullSessionLists() async throws {
        let client = makeMockCampusClient()
        MockCampusURLProtocol.headersProvider = nil
        MockCampusURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.contains("get-start-department") {
                return (200, self.jsonData(["e": "OK", "d": ["list": [["depart_id": "42", "depart_name": "信息中心"]]]]))
            }
            if path.contains("start-data") {
                return (200, self.jsonData([
                    "e": "OK",
                    "d": [
                        "forms": [[
                            "id": "260",
                            "config": [
                                "plugins": [
                                    "Radio_10": [
                                        "options": [
                                            ["id": "g-1", "name": "男", "value": "1"],
                                            ["name": "坏选项"]
                                        ]
                                    ],
                                    "Checkbox_15": [
                                        "options": [
                                            ["_id": "c-1", "name": "和平街", "value": "2"]
                                        ]
                                    ]
                                ]
                            ]
                        ]],
                        "form_data": ["260": ["User_5": "张三", "User_46": "身份证", "User_7": "110101200001011234", "User_12": "13800138000"]]
                    ]
                ]))
            }
            if path.contains("session/list") {
                return (200, self.jsonData(["e": "OK", "d": NSNull()]))
            }
            if path.contains("officeFlow/myLaunch") {
                return (200, self.jsonData(["e": "OK", "d": ["list": NSNull()]]))
            }
            if path.contains("app-check") {
                return (200, self.jsonData(["e": "OK", "d": ["is_apply": true]]))
            }
            if path.contains("app/save") {
                return (200, self.jsonData(["e": "OK", "d": ["sess_id": "sess-999"]]))
            }
            if path.contains("app/start") {
                return (200, self.jsonData(["e": "OK", "d": [:]]))
            }
            return (404, Data())
        }

        let startData = try await client.fetchStartData(route: .direct, cookieHeader: "eai-sess=test")
        XCTAssertEqual(startData.departmentId, 42)
        XCTAssertEqual(startData.departmentName, "信息中心")
        XCTAssertEqual(startData.genderOptions.count, 1)
        XCTAssertEqual(startData.genderOptions[0]._id, "g-1")
        XCTAssertEqual(startData.campusOptions.count, 1)

        let sessions = try await client.fetchCampusEntrySessions(route: .direct, cookieHeader: "eai-sess=test")
        XCTAssertTrue(sessions.isEmpty)
        let launches = try await client.fetchMyLaunches(route: .direct, cookieHeader: "eai-sess=test")
        XCTAssertTrue(launches.isEmpty)

        let profile = CampusEntryProfile(
            id: "p1", label: "本人", name: "张三", idCardType: "身份证",
            idCard: "110101200001011234", mobile: "13800138000", genderValue: "1",
            campus: .hepingjie, reason: "办事"
        )
        let sessId = try await client.submitApplication(
            profile: profile, campus: .hepingjie, route: .direct, cookieHeader: "eai-sess=test"
        )
        XCTAssertEqual(sessId, "sess-999")
    }

    func testCampusEntryInvalidResponseIncludesDiagnosticDetail() async {
        let client = makeMockCampusClient()
        MockCampusURLProtocol.headersProvider = nil
        MockCampusURLProtocol.handler = { _ in
            return (200, Data("<html><body>error</body></html>".utf8))
        }
        do {
            _ = try await client.fetchStartDepartment(route: .direct, cookieHeader: "eai-sess=test")
            XCTFail("Expected invalidResponse")
        } catch let error as CampusEntryError {
            guard case .invalidResponse(let detail) = error else {
                XCTFail("Expected invalidResponse, got \(error)")
                return
            }
            XCTAssertTrue(detail?.contains("get-start-department") == true)
            XCTAssertTrue(error.localizedDescription.contains("get-start-department"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCampusEntryFetchBaseInfoParsesOutschoolHARFields() async throws {
        let client = makeMockCampusClient()
        MockCampusURLProtocol.headersProvider = nil
        MockCampusURLProtocol.handler = { _ in
            return (200, self.jsonData([
                "e": "OK",
                "m": "",
                "d": [
                    "uid": 142257,
                    "name": "测试访客",
                    "number": "110101200001011234",
                    "username": "110101200001011234",
                    "users__mobile": "13800138000",
                    "identity_type": "outschool"
                ]
            ]))
        }
        let info = try await client.fetchBaseInfo(route: .direct, cookieHeader: "eai-sess=test")
        XCTAssertEqual(info.name, "测试访客")
        XCTAssertEqual(info.idCard, "110101200001011234")
        XCTAssertEqual(info.mobile, "13800138000")
    }

    func testLibraryInvalidResponseIncludesDiagnosticDetail() {
        let error = LibraryError.invalidResponse(detail: "reserve 缺少 code")
        XCTAssertEqual(error.localizedDescription, "图书馆响应格式无效（reserve 缺少 code）")
        XCTAssertEqual(LibraryError.invalidResponse().localizedDescription, "图书馆响应格式无效")
    }

    func testLibraryReservationItemDecodesHARPayloadWithNullDevName() throws {
        let data = jsonData([
            "uuid": "d9be30c11bc94d61a758152f1e1d1bcc",
            "resvId": 101568,
            "classKind": 8,
            "resvDate": 20261212,
            "resvBeginTime": "2026-12-12T06:25:00.000+00:00",
            "resvEndTime": "2026-12-12T10:25:00.000+00:00",
            "resvStatus": 1093,
            "endEarly": true,
            "devName": NSNull(),
            "resvDevInfoList": [
                ["devName": "2N183", "roomName": "二层北区", "labName": "图书馆二层"]
            ],
            "resvMemberInfoList": [
                ["trueName": "测试用户", "logonName": "2024001"]
            ]
        ])
        let item = try JSONDecoder().decode(LibraryReservationItem.self, from: data)
        XCTAssertEqual(item.uuid, "d9be30c11bc94d61a758152f1e1d1bcc")
        XCTAssertEqual(item.devName, "2N183")
        XCTAssertEqual(item.roomName, "二层北区")
        XCTAssertEqual(item.labName, "图书馆二层")
        XCTAssertEqual(item.memberNames, ["测试用户"])
        XCTAssertTrue(item.isActive)
        XCTAssertFalse(item.isCancellable)
    }

    func testDebugLogStoreRedactsSecretsAndStoresEntries() {
        let raw = "Cookie: wengine_vpn_ticketwebvpn_bucm_edu_cn=secret123; token: abc456; 110101200001011234"
        let redacted = DebugLogStore.redact(raw)
        XCTAssertFalse(redacted.contains("secret123"))
        XCTAssertFalse(redacted.contains("abc456"))
        XCTAssertFalse(redacted.contains("110101200001011234"))
        XCTAssertTrue(redacted.contains("[REDACTED]"))
        XCTAssertTrue(redacted.contains("[IDCARD]"))
    }
}

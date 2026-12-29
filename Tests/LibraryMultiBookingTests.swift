import Foundation
import XCTest
@testable import ShuttleSeat

@MainActor
private final class LibraryMultiBookingAuth: WebVPNAuthProviding {
    var webVPNSession: WebVPNSession? = WebVPNSession(cookieHeader: "wengine_vpn_ticket=test-ticket")
    var visitorSession: CampusVisitorSession?
    var isWebVPNAuthenticated: Bool { webVPNSession != nil }
    var isVisitorAuthenticated: Bool { visitorSession != nil }
    func verifyWebVPNSession() async -> Bool { webVPNSession != nil }
    func refreshWebVPNSessionIfNeeded() async -> Bool { webVPNSession != nil }
    func updateWebVPNCookieIfRefreshed(_ newCookieHeader: String) {}
    func updateVisitorCookieIfRefreshed(_ newCookieHeader: String) {}
    func saveVisitorSession(_ session: CampusVisitorSession) { visitorSession = session }
}

private final class LibraryMultiBookingURLProtocol: URLProtocol {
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

final class LibraryMultiBookingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("library-multi-booking-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        LibraryMultiBookingURLProtocol.handler = nil
    }

    override func tearDownWithError() throws {
        LibraryMultiBookingURLProtocol.handler = nil
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    private func makeStore() -> LibraryStore {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.protocolClasses = [LibraryMultiBookingURLProtocol.self]
        let client = LibraryClient(session: URLSession(configuration: config))
        let auth = LibraryMultiBookingAuth()
        return LibraryStore(
            authProvider: auth,
            client: client,
            stateDirectory: tempDir,
            autoStartScheduler: false,
            enableNotifications: false
        )
    }

    private func jsonData(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor @escaping () -> Bool, timeout: TimeInterval = 6) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    func testSameAccountMultiSegmentPlansSubmitSeriallyAndBothSucceed() async throws {
        let store = makeStore()
        let lock = NSLock()
        var reserveCount = 0
        var inFlight = 0
        var maxInFlight = 0

        LibraryMultiBookingURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.contains("ic-web/auth/userInfo") {
                return (200, self.jsonData(["code": 0, "data": ["accNo": 1001, "logonName": "2024001", "trueName": "测试", "token": "tok"]]))
            }
            if path.contains("ic-web/login/publicKey") {
                return (200, self.jsonData(["code": 0, "data": ["publicKey": "PUB", "nonceStr": "NONCE"]]))
            }
            if path.contains("ic-web/reserve/seat") {
                lock.lock()
                inFlight += 1
                maxInFlight = max(maxInFlight, inFlight)
                reserveCount += 1
                let index = reserveCount
                lock.unlock()
                // Simulate network latency so a concurrent second request would overlap.
                Thread.sleep(forTimeInterval: 0.15)
                lock.lock()
                inFlight -= 1
                lock.unlock()
                return (200, self.jsonData(["code": 0, "message": "预约成功", "data": ["uuid": "UUID-\(index)"]]))
            }
            if path.contains("ic-web/reserve/resvInfo") {
                return (200, self.jsonData(["code": 0, "data": []]))
            }
            return (200, self.jsonData(["code": 0, "data": []]))
        }

        let candidate = LibrarySeatCandidate(devId: 1001, devName: "2N183", xPercent: 8.0, yPercent: 90.0)
        let segments = [
            LibraryTimeSegment(startMinutes: 8 * 60, endMinutes: 10 * 60),
            LibraryTimeSegment(startMinutes: 10 * 60, endMinutes: 12 * 60)
        ]
        let created = try store.scheduleSeatPlans(
            roomId: 10,
            roomName: "二层北区",
            labName: "良乡图书馆",
            targetDate: "2020-01-01",
            segments: segments,
            candidateSeats: [candidate],
            allowSameRoomFallback: false
        )
        XCTAssertEqual(created.count, 2)

        store.handleBecomeActive()
        await waitUntil { store.plans.allSatisfy { $0.status == .completed || $0.status == .failed } }

        XCTAssertEqual(store.plans.count, 2)
        XCTAssertTrue(store.plans.allSatisfy { $0.status == .completed }, "plans=\(store.plans.map(\.statusMessage))")
        XCTAssertEqual(reserveCount, 2)
        XCTAssertEqual(maxInFlight, 1, "Same-account segment submissions must not overlap")
        let successes = store.records.filter(\.success)
        XCTAssertEqual(successes.count, 2)
    }

    @MainActor
    func testTransientExistingReservationRetriesSameSegmentAndSucceeds() async throws {
        let store = makeStore()
        let lock = NSLock()
        var reserveAttempts = 0

        LibraryMultiBookingURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path.contains("ic-web/auth/userInfo") {
                return (200, self.jsonData(["code": 0, "data": ["accNo": 1001, "logonName": "2024001", "trueName": "测试", "token": "tok"]]))
            }
            if path.contains("ic-web/login/publicKey") {
                return (200, self.jsonData(["code": 0, "data": ["publicKey": "PUB", "nonceStr": "NONCE"]]))
            }
            if path.contains("ic-web/reserve/seat") {
                lock.lock()
                reserveAttempts += 1
                let attempt = reserveAttempts
                lock.unlock()
                if attempt == 1 {
                    return (200, self.jsonData(["code": 1, "message": "当前时段已有预约"]))
                }
                return (200, self.jsonData(["code": 0, "message": "预约成功", "data": ["uuid": "UUID-RETRY"]]))
            }
            if path.contains("ic-web/reserve/resvInfo") {
                return (200, self.jsonData(["code": 0, "data": []]))
            }
            return (200, self.jsonData(["code": 0, "data": []]))
        }

        let candidate = LibrarySeatCandidate(devId: 1001, devName: "2N183", xPercent: 8.0, yPercent: 90.0)
        let created = try store.scheduleSeatPlans(
            roomId: 10,
            roomName: "二层北区",
            labName: "良乡图书馆",
            targetDate: "2020-01-01",
            segments: [LibraryTimeSegment(startMinutes: 8 * 60, endMinutes: 10 * 60)],
            candidateSeats: [candidate],
            allowSameRoomFallback: false
        )
        XCTAssertEqual(created.count, 1)

        store.handleBecomeActive()
        await waitUntil { store.plans.allSatisfy { $0.status == .completed || $0.status == .failed } }

        XCTAssertEqual(reserveAttempts, 2, "Existing-reservation rejection should be retried once before succeeding")
        XCTAssertEqual(store.plans.first?.status, .completed)
        XCTAssertEqual(store.records.last?.resvUUID, "UUID-RETRY")
    }

    func testTransientExistingReservationClassification() {
        XCTAssertTrue(LibraryStore.isTransientExistingReservation(LibraryError.apiError(code: 1, message: "当前时段已有预约")))
        XCTAssertTrue(LibraryStore.isTransientExistingReservation(LibraryError.apiError(code: 1, message: "已经有预约记录")))
        XCTAssertTrue(LibraryStore.isTransientExistingReservation(LibraryError.apiError(code: 1, message: "操作频繁，请稍后再试")))
        XCTAssertFalse(LibraryStore.isTransientExistingReservation(LibraryError.apiError(code: 1, message: "该座位已被预约")))
        XCTAssertFalse(LibraryStore.isTransientExistingReservation(LibraryError.authRequired))
        XCTAssertFalse(LibraryStore.isTransientExistingReservation(CancellationError()))
    }
}

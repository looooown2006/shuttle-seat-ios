import Foundation
import XCTest
@testable import ShuttleSeat

final class CASReauthTests: XCTestCase {
    func testCASLoginPayloadMatchesOfficialEncryptionVector() {
        let vector = CASLoginCrypto.encryptedLoginPayload(
            username: "alice",
            password: "123456",
            lt: "LT-123456-AbCdEf-cas"
        )
        XCTAssertEqual(
            vector,
            "AF11E81E69EE61292524B2FC94BA57FB890C30BCD9BF9E072507AE69E09009C9B490F7A15590EEB19777376B9FE88B2DF43D82648C2835C1369041DED879FBF3"
        )
    }

    func testCASLoginPayloadMatchesSecondKnownVector() {
        let vector = CASLoginCrypto.encryptedLoginPayload(
            username: "20240001",
            password: "P@ssw0rd",
            lt: "LT-528293-pfeLamCjqtKaTpwJfRqRZifpeKoKv9-cas"
        )
        XCTAssertEqual(
            vector,
            "912F97589B78631B3C137590495BDF44296CA990DAE05D9440D6C5A9B2ABE5BEA66E6F2CE3705393E8C4F49EAADC6AE2A934C78ABE490C26022C223E606F662845A031E9B160155BAEDE1A5533D8E297F5A6BE01E01A511384E08E6FD185A41B4B8D70E0D642C86D06DAD19A1CF76E0A8AB35967D5AA0BA7"
        )
    }

    func testCASLoginFormParsesActionAndHiddenFields() throws {
        let html = """
        <form id="loginForm" action="/cas/login?service=https%3A%2F%2Fwebvpn.bucm.edu.cn%2Flogin%3Fcas_login%3Dtrue" method="post">
          <input type="hidden" id="rsa" name="rsa"/>
          <input type="hidden" id="ul" name="ul"/>
          <input type="hidden" id="pl" name="pl"/>
          <input type="hidden" id="lt" name="lt" value="LT-123-cas" />
          <input type="hidden" name="execution" value="e1s1" />
          <input type="hidden" name="_eventId" value="submit" />
          <input type="text" id="un" />
          <input type="password" id="pd" />
        </form>
        """
        let base = URL(string: "https://cas.bucm.edu.cn/cas/login?service=x")!
        let form = try XCTUnwrap(CASReauthClient.parseLoginForm(html: html, responseURL: base))
        XCTAssertEqual(form.actionURL.host, "cas.bucm.edu.cn")
        XCTAssertEqual(form.actionURL.scheme, "https")
        let query = URLComponents(url: form.actionURL, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first(where: { $0.name == "service" })?.value, "https://webvpn.bucm.edu.cn/login?cas_login=true")
        XCTAssertEqual(form.fields["lt"], "LT-123-cas")
        XCTAssertEqual(form.fields["execution"], "e1s1")
        XCTAssertEqual(form.fields["_eventId"], "submit")
    }

    func testCASLoginFormRejectsForeignSubmitAction() {
        let html = """
        <form id="loginForm" action="https://evil.example/steal" method="post">
          <input type="hidden" name="lt" value="LT-123-cas" />
        </form>
        """
        let base = URL(string: "https://cas.bucm.edu.cn/cas/login?service=x")!
        XCTAssertNil(CASReauthClient.parseLoginForm(html: html, responseURL: base))
    }

    func testCASLoginFormDecodesEncodedActionAmpersand() throws {
        let html = """
        <form method="post" id="loginForm" action="/cas/login?service=a&amp;locale=zh_CN">
          <input type="hidden" name="lt" value="LT-9-cas">
        </form>
        """
        let base = URL(string: "https://cas.bucm.edu.cn/cas/login")!
        let form = try XCTUnwrap(CASReauthClient.parseLoginForm(html: html, responseURL: base))
        XCTAssertEqual(form.actionURL.absoluteString, "https://cas.bucm.edu.cn/cas/login?service=a&locale=zh_CN")
    }

    func testShuttleSSOResponseParsesBodySidAndIdentity() throws {
        let url = URL(string: "https://zhhq.bucm.edu.cn/wx/api/gateway")!
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]))
        let data = try JSONSerialization.data(withJSONObject: [
            "code": 0,
            "msg": "SUCC",
            "body": [
                "sid": "fresh-shuttle-sid",
                "user": ["user_no": "20240001", "real_name": "Alice"]
            ]
        ])
        let session = try CASReauthClient.parseShuttleSSOResponse(data: data, response: response, casCookieHeader: "CASTGC=tgc")
        XCTAssertEqual(session.session.sid, "fresh-shuttle-sid")
        XCTAssertEqual(session.session.cookie, "sid=fresh-shuttle-sid")
        XCTAssertEqual(session.userId, "20240001")
        XCTAssertEqual(session.displayName, "Alice")
        XCTAssertEqual(session.casCookieHeader, "CASTGC=tgc")
    }

    func testShuttleSSOResponseFallsBackToSetCookieSid() throws {
        let url = URL(string: "https://zhhq.bucm.edu.cn/wx/api/gateway")!
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Set-Cookie": "sid=cookie-sid; Path=/wx; HttpOnly"]
        ))
        let data = try JSONSerialization.data(withJSONObject: ["code": 0, "body": ["user": ["user_no": "20240001"]]])
        let session = try CASReauthClient.parseShuttleSSOResponse(data: data, response: response, casCookieHeader: "")
        XCTAssertEqual(session.session.sid, "cookie-sid")
        XCTAssertEqual(session.userId, "20240001")
    }

    func testShuttleSSORejectsNonZeroGatewayCode() throws {
        let url = URL(string: "https://zhhq.bucm.edu.cn/wx/api/gateway")!
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let data = try JSONSerialization.data(withJSONObject: ["code": 6, "msg": "鉴权失败", "body": NSNull()])
        XCTAssertThrowsError(try CASReauthClient.parseShuttleSSOResponse(data: data, response: response, casCookieHeader: ""))
    }

    func testFormEncodingPreservesReservedCharacters() throws {
        let data = CASReauthClient.formEncoded(["ticket": "ST-1+a/b=c", "service": "web.user.sso_login"])
        let encoded = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(encoded.contains("ticket=ST-1%2Ba%2Fb%3Dc"))
        XCTAssertTrue(encoded.contains("service=web.user.sso_login"))
    }

    func testExtractTicketFromQueryAndFragment() {
        let queryURL = URL(string: "https://zhhq.bucm.edu.cn/wx/?ticket=ST-QUERY-123#/basicSsoCb")!
        XCTAssertEqual(CASReauthClient.extractTicket(from: queryURL), "ST-QUERY-123")

        let fragmentURL = URL(string: "https://zhhq.bucm.edu.cn/wx/#/basicSsoCb?ticket=ST-FRAG-456&foo=bar")!
        XCTAssertEqual(CASReauthClient.extractTicket(from: fragmentURL), "ST-FRAG-456")

        let encodedFragmentURL = URL(string: "https://zhhq.bucm.edu.cn/wx/#/basicSsoCb?ticket=ST%25%2B1")!
        XCTAssertEqual(CASReauthClient.extractTicket(from: encodedFragmentURL), "ST%+1")

        let missingURL = URL(string: "https://zhhq.bucm.edu.cn/wx/#/basicSsoCb")!
        XCTAssertNil(CASReauthClient.extractTicket(from: missingURL))
    }

    func testShuttleSSOResponseAcceptsStringZeroAndBodyFallbackAndRejectsBool() throws {
        let url = URL(string: "https://zhhq.bucm.edu.cn/wx/api/gateway")!
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

        let okData = try JSONSerialization.data(withJSONObject: [
            "code": "0",
            "body": [
                "sid": "str-code-sid",
                "mobile_phone": "+86 138-0013-8000",
                "real_name": "Alice"
            ]
        ])
        let session = try CASReauthClient.parseShuttleSSOResponse(data: okData, response: response, casCookieHeader: "")
        XCTAssertEqual(session.session.sid, "str-code-sid")
        XCTAssertEqual(session.phone, "+86 138-0013-8000")
        XCTAssertEqual(session.displayName, "Alice")

        let boolData = try JSONSerialization.data(withJSONObject: [
            "code": false,
            "body": ["sid": "should-fail-sid"]
        ])
        XCTAssertThrowsError(try CASReauthClient.parseShuttleSSOResponse(data: boolData, response: response, casCookieHeader: ""))

        let fractionalData = try JSONSerialization.data(withJSONObject: [
            "code": 0.5,
            "body": ["sid": "should-fail-sid"]
        ])
        XCTAssertThrowsError(try CASReauthClient.parseShuttleSSOResponse(data: fractionalData, response: response, casCookieHeader: ""))
    }

    func testShuttleSSOSidFallbackSkipsInvalidSid() throws {
        let url = URL(string: "https://zhhq.bucm.edu.cn/wx/api/gateway")!
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Set-Cookie": "sid=valid-cookie-sid; Path=/wx; HttpOnly"]
        ))
        let data = try JSONSerialization.data(withJSONObject: [
            "code": 0,
            "body": ["sid": "bad;sid", "user": ["sid": "also bad"]]
        ])
        let session = try CASReauthClient.parseShuttleSSOResponse(data: data, response: response, casCookieHeader: "")
        XCTAssertEqual(session.session.sid, "valid-cookie-sid")
    }

    func testCASLoginFormScopesInputsToLoginFormAndDefaultsActionToResponseURL() throws {
        let html = """
        <form id="loginForm" method="post">
          <input type="hidden" name="lt" value="LT-REAL" />
        </form>
        <form id="otherForm" method="post" action="/other">
          <input type="hidden" name="lt" value="LT-FAKE" />
          <input type="hidden" name="extra" value="BAD" />
        </form>
        """
        let base = URL(string: "https://cas.bucm.edu.cn/cas/login?service=https%3A%2F%2Fwebvpn.bucm.edu.cn%2Flogin")!
        let form = try XCTUnwrap(CASReauthClient.parseLoginForm(html: html, responseURL: base))
        XCTAssertEqual(form.actionURL, base)
        XCTAssertEqual(form.fields["lt"], "LT-REAL")
        XCTAssertNil(form.fields["extra"])
    }

    @MainActor
    func testMatchesCASIdentityHandlesNormalizedPhoneAndPreventsNameCollision() {
        XCTAssertTrue(BookingStore.matchesCASIdentity(
            accountUserNo: "20240001",
            accountDisplayName: "Alice",
            accountPhone: "13800138000",
            ssoUserId: "99999",
            ssoDisplayName: "Other",
            ssoPhone: "+86 138-0013-8000"
        ))
        XCTAssertFalse(BookingStore.matchesCASIdentity(
            accountUserNo: "20240001",
            accountDisplayName: "Alice",
            accountPhone: "13800138000",
            ssoUserId: "20240002",
            ssoDisplayName: "Alice",
            ssoPhone: "13900139000"
        ))
        XCTAssertFalse(BookingStore.matchesCASIdentity(
            accountUserNo: "20240001",
            accountDisplayName: "Alice",
            accountPhone: "138****8000",
            ssoUserId: "20240002",
            ssoDisplayName: "Alice",
            ssoPhone: "138****8000"
        ))
        XCTAssertTrue(BookingStore.matchesCASIdentity(
            accountUserNo: "20240001",
            accountDisplayName: "Alice",
            accountPhone: "",
            ssoUserId: nil,
            ssoDisplayName: "Alice",
            ssoPhone: nil
        ))
    }
}

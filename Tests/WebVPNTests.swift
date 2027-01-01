import Foundation
import XCTest
@testable import ShuttleSeat

private final class InMemoryWebVPNVault: VaultStorage {
    private var storage: [String: Data] = [:]
    var saveError: Error?

    func save<T: Encodable>(_ value: T, key: String) throws {
        if let saveError = saveError {
            throw saveError
        }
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

final class WebVPNTests: XCTestCase {
    // MARK: - 1. WebVPNURLRewriter

    func testEncryptHostMatchesExactHARTokens() {
        XCTAssertEqual(
            WebVPNURLRewriter.encryptHost("cas.bucm.edu.cn"),
            "77726476706e69737468656265737421f3f652d225256b5d300d8db9d6562d"
        )
        XCTAssertEqual(
            WebVPNURLRewriter.encryptHost("kjyy.bucm.edu.cn"),
            "77726476706e69737468656265737421fbfd588569327d5373468ca88d1b203b"
        )
        XCTAssertEqual(
            WebVPNURLRewriter.encryptHost("workflow.bucm.edu.cn"),
            "77726476706e69737468656265737421e7f85397213c6747300a9caf951b2631895e8419"
        )
    }

    func testProxyURLWithPortAndQueryEncoding() {
        let portURL = WebVPNURLRewriter.proxyURL(
            scheme: "HTTP",
            host: "kjyy.bucm.edu.cn",
            port: 88,
            path: "/ic-web/reserve",
            query: "roomName=三层 自习&flag=1#ignored"
        )
        XCTAssertEqual(
            portURL?.absoluteString,
            "https://webvpn.bucm.edu.cn/http-88/77726476706e69737468656265737421fbfd588569327d5373468ca88d1b203b/ic-web/reserve?roomName=%E4%B8%89%E5%B1%82%20%E8%87%AA%E4%B9%A0&flag=1%23ignored"
        )

        let preEncodedQueryURL = WebVPNURLRewriter.proxyURL(
            host: "cas.bucm.edu.cn",
            path: "/cas/login",
            query: "service=https%3A%2F%2Fwebvpn.bucm.edu.cn%2F"
        )
        XCTAssertEqual(
            preEncodedQueryURL?.absoluteString,
            "https://webvpn.bucm.edu.cn/https/77726476706e69737468656265737421f3f652d225256b5d300d8db9d6562d/cas/login?service=https%3A%2F%2Fwebvpn.bucm.edu.cn%2F"
        )

        XCTAssertEqual(
            WebVPNURLRewriter.targetBaseURL(for: .library, viaWebVPN: true).absoluteString,
            "https://webvpn.bucm.edu.cn/https/77726476706e69737468656265737421fbfd588569327d5373468ca88d1b203b/"
        )
        XCTAssertEqual(
            WebVPNURLRewriter.targetBaseURL(for: .workflow, viaWebVPN: false).absoluteString,
            "https://workflow.bucm.edu.cn/"
        )
    }

    func testProxyURLRejectsInvalidHostsPortsSchemesPathsAndPercentEscapes() {
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: ""))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "cas..bucm.edu.cn"))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "cas bucm.edu.cn"))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "-cas.bucm.edu.cn"))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "cas-.bucm.edu.cn"))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: ".bucm.edu.cn"))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(scheme: "ftp", host: "cas.bucm.edu.cn"))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "cas.bucm.edu.cn", port: 0))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "cas.bucm.edu.cn", port: 65536))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "cas.bucm.edu.cn", path: "relative/path"))
        XCTAssertNil(WebVPNURLRewriter.proxyURL(host: "cas.bucm.edu.cn", query: "bad=%ZZ"))
    }

    // MARK: - 2. WebVPNClient Cookie & URL Helpers

    func testNormalizeCookieHeaderSanitizesDeduplicatesAndPreservesOrder() {
        let raw = " wengine_vpn_ticketwebvpn_bucm_edu_cn = ticket1 ; bad name=1; show_vpn=0;\r\n wengine_vpn_ticketwebvpn_bucm_edu_cn=ticket2; comma=a,b; nonascii=值; missingEquals "
        XCTAssertEqual(
            WebVPNClient.normalizeCookieHeader(raw),
            "wengine_vpn_ticketwebvpn_bucm_edu_cn=ticket2; show_vpn=0"
        )
        XCTAssertEqual(WebVPNClient.normalizeCookieHeader(" \r\n "), "")
    }

    func testMergeCookiesUpdatesAppendsExpiresAndHandlesExpiresComma() {
        let existing = "a=1; b=2; keep=ok"
        let setCookies = [
            "b=22; Path=/; Expires=Wed, 21 Oct 2099 07:28:00 GMT; HttpOnly, c=3; Path=/",
            "a=deleted; Max-Age=0; Path=/",
            "keep=old; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/",
            "d=4; Max-Age=3600; Path=/"
        ]
        XCTAssertEqual(
            WebVPNClient.mergeCookies(existing: existing, setCookieHeaders: setCookies),
            "b=22; c=3; d=4"
        )
        XCTAssertEqual(
            WebVPNClient.mergeCookies(existing: "b=22; c=3", setCookieHeaders: ["b=; Path=/"]),
            "c=3"
        )
    }

    func testIsAuthenticatedWebVPNURL() {
        XCTAssertTrue(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "https://webvpn.bucm.edu.cn/")!))
        XCTAssertTrue(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "https://webvpn.bucm.edu.cn/https/77726476/ic-web/index")!))
        XCTAssertFalse(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "https://webvpn.bucm.edu.cn/login")!))
        XCTAssertFalse(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "https://webvpn.bucm.edu.cn/login?cas_login=true")!))
        XCTAssertFalse(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "https://webvpn.bucm.edu.cn/cas/login")!))
        XCTAssertFalse(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "http://webvpn.bucm.edu.cn/")!))
        XCTAssertFalse(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "https://user:pass@webvpn.bucm.edu.cn/")!))
        XCTAssertFalse(WebVPNClient.isAuthenticatedWebVPNURL(URL(string: "https://evil.example.com/")!))
    }

    func testIsTrustedWebVPNLoginHost() {
        XCTAssertTrue(WebVPNClient.isTrustedWebVPNLoginHost("webvpn.bucm.edu.cn"))
        XCTAssertTrue(WebVPNClient.isTrustedWebVPNLoginHost("CAS.BUCM.EDU.CN"))
        XCTAssertTrue(WebVPNClient.isTrustedWebVPNLoginHost("kjyy.bucm.edu.cn"))

        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost("bucm.edu.cn"))
        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost("evil-bucm.edu.cn"))
        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost("cas.bucm.edu.cn.evil.com"))
        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost(".bucm.edu.cn"))
        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost("cas..bucm.edu.cn"))
        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost("-cas.bucm.edu.cn"))
        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost("cas host.bucm.edu.cn"))
        XCTAssertFalse(WebVPNClient.isTrustedWebVPNLoginHost(""))
    }

    // MARK: - 3. WebVPNStore Persistence (In-Memory VaultStorage)

    @MainActor
    func testWebVPNStoreSaveLoadUpdateAndLogout() {
        let vault = InMemoryWebVPNVault()
        let store = WebVPNStore(client: WebVPNClient(), vault: vault, autoKeepAlive: false)
        XCTAssertNil(store.webVPNSession)
        XCTAssertFalse(store.isWebVPNAuthenticated)
        XCTAssertFalse(store.isVisitorAuthenticated)

        store.saveWebVPNSession(WebVPNSession(cookieHeader: "bad\r\n"))
        XCTAssertTrue(store.isError)
        XCTAssertNil(store.webVPNSession)
        XCTAssertFalse(vault.hasValue(forKey: "session:webvpn"))

        let session = WebVPNSession(
            cookieHeader: " wengine_vpn_ticketwebvpn_bucm_edu_cn=abc123; show_vpn=1\r\n",
            username: "20240001",
            displayName: "测试同学"
        )
        store.saveWebVPNSession(session)
        XCTAssertFalse(store.isError)
        XCTAssertTrue(store.isWebVPNAuthenticated)
        XCTAssertEqual(
            store.webVPNSession?.cookieHeader,
            "wengine_vpn_ticketwebvpn_bucm_edu_cn=abc123; show_vpn=1"
        )
        XCTAssertTrue(vault.hasValue(forKey: "session:webvpn"))

        store.updateWebVPNCookieIfRefreshed("wengine_vpn_ticketwebvpn_bucm_edu_cn=abc123; show_vpn=1")
        XCTAssertEqual(
            store.webVPNSession?.cookieHeader,
            "wengine_vpn_ticketwebvpn_bucm_edu_cn=abc123; show_vpn=1"
        )

        store.updateWebVPNCookieIfRefreshed("wengine_vpn_ticketwebvpn_bucm_edu_cn=xyz789; show_vpn=1")
        XCTAssertEqual(
            store.webVPNSession?.cookieHeader,
            "wengine_vpn_ticketwebvpn_bucm_edu_cn=xyz789; show_vpn=1"
        )

        let visitor = CampusVisitorSession(
            cookieHeader: "JSESSIONID=visitor-1; extra=ok",
            displayName: "访客",
            departmentId: 12,
            departmentName: "信息中心",
            viaWebVPN: true
        )
        store.saveVisitorSession(visitor)
        XCTAssertTrue(store.isVisitorAuthenticated)
        XCTAssertNotNil(store.visitorSession?.lastRefreshedAt)
        XCTAssertTrue(vault.hasValue(forKey: "session:campus-visitor"))

        store.updateVisitorCookieIfRefreshed("JSESSIONID=visitor-2; extra=ok")
        XCTAssertEqual(store.visitorSession?.cookieHeader, "JSESSIONID=visitor-2; extra=ok")

        let reloaded = WebVPNStore(client: WebVPNClient(), vault: vault, autoKeepAlive: false)
        XCTAssertTrue(reloaded.isWebVPNAuthenticated)
        XCTAssertEqual(reloaded.webVPNSession?.username, "20240001")
        XCTAssertEqual(
            reloaded.webVPNSession?.cookieHeader,
            "wengine_vpn_ticketwebvpn_bucm_edu_cn=xyz789; show_vpn=1"
        )
        XCTAssertTrue(reloaded.isVisitorAuthenticated)
        XCTAssertEqual(reloaded.visitorSession?.departmentId, 12)
        XCTAssertEqual(reloaded.visitorSession?.cookieHeader, "JSESSIONID=visitor-2; extra=ok")

        reloaded.logoutWebVPN()
        XCTAssertFalse(reloaded.isWebVPNAuthenticated)
        XCTAssertNil(reloaded.webVPNSession)
        XCTAssertFalse(vault.hasValue(forKey: "session:webvpn"))

        reloaded.logoutVisitor()
        XCTAssertFalse(reloaded.isVisitorAuthenticated)
        XCTAssertNil(reloaded.visitorSession)
        XCTAssertFalse(vault.hasValue(forKey: "session:campus-visitor"))
    }

    @MainActor
    func testWebVPNStoreReportsVaultSaveFailureWithoutMutatingState() {
        enum StubError: Error { case diskFull }
        let vault = InMemoryWebVPNVault()
        vault.saveError = StubError.diskFull
        let store = WebVPNStore(client: WebVPNClient(), vault: vault, autoKeepAlive: false)

        store.saveWebVPNSession(WebVPNSession(cookieHeader: "ticket=123"))
        XCTAssertTrue(store.isError)
        XCTAssertNil(store.webVPNSession)
        XCTAssertFalse(store.isWebVPNAuthenticated)
    }

    func testShuttleGatewayURLRewritingAndCookieMerge() throws {
        let encrypted = WebVPNURLRewriter.encryptHost(WebVPNTargetHost.shuttle.rawValue)
        let url = try OfficialClient.gatewayURL(
            viaWebVPN: true,
            service: "web.whimbrel.usns.user.info",
            sid: "abc+def==",
            params: ["shift_date": "2026-12-26"]
        )
        XCTAssertEqual(url.host, "webvpn.bucm.edu.cn")
        XCTAssertTrue(url.path.hasPrefix("/https/\(encrypted)/wx/api/gateway"))
        XCTAssertTrue(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery?.contains("sid=abc%2Bdef") == true)
        XCTAssertEqual(
            OfficialClient.composeCookieHeader(
                officialCookie: "wengine_vpn_ticketwebvpn_bucm_edu_cn=stale-vpn; sid=official-sid",
                webVPNCookie: "wengine_vpn_ticketwebvpn_bucm_edu_cn=vpn-ticket; sid=stale",
                viaWebVPN: true
            ),
            "wengine_vpn_ticketwebvpn_bucm_edu_cn=vpn-ticket; sid=official-sid"
        )
    }
}

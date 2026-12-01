import SwiftUI
import WebKit

struct WebLoginSheet: View {
    let slot: AccountSlot
    let onSessionCaptured: (OfficialSession) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var useManual = false
    @State private var manualCookie = ""
    @State private var manualError: String?
    @State private var reloadSeq = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("登录方式", selection: $useManual) {
                    Text("网页扫码/授权登录").tag(false)
                    Text("手动粘贴 Cookie/sid").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 10)
                .padding(.bottom, 8)

                if useManual {
                    Form {
                        Section("粘贴官方 Cookie 或 sid") {
                            TextEditor(text: $manualCookie)
                                .frame(minHeight: 110)
                                .font(.footnote.monospaced())
                            if let manualError {
                                Text(manualError)
                                    .foregroundStyle(.red)
                                    .font(.footnote)
                            }
                            Button("校验并保存账号 \(slot.rawValue)") {
                                do {
                                    let session = try OfficialClient.parseSessionInput(manualCookie)
                                    onSessionCaptured(session)
                                    dismiss()
                                } catch {
                                    manualError = error.localizedDescription
                                }
                            }
                        }
                    }
                } else {
                    Text("已启用桌面扫码模式：请截屏后用微信/企业微信「扫一扫 → 相册」识别，或用另一台设备扫码；授权后自动保存返回。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                    IsolatedOfficialLoginWebView(reloadSeq: reloadSeq) { session in
                        onSessionCaptured(session)
                        dismiss()
                    }
                }
            }
            .navigationTitle("登录账号 \(slot.rawValue)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !useManual {
                    ToolbarItem(placement: .primaryAction) {
                        Button("刷新") { reloadSeq += 1 }
                    }
                }
            }
        }
    }
}

private struct IsolatedOfficialLoginWebView: UIViewRepresentable {
    private static let desktopUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    let reloadSeq: Int
    let onCaptured: (OfficialSession) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCaptured: onCaptured)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Non-persistent data store guarantees strict cookie isolation between Account A and Account B.
        config.websiteDataStore = .nonPersistent()
        // Keep mobile viewport (do NOT force .desktop content mode) and inject responsive viewport meta
        // so the QR code renders ~2.5x larger on iPhone while customUserAgent still triggers desktop QR login.
        let viewportJS = """
        (function() {
          var meta = document.querySelector('meta[name="viewport"]');
          if (!meta) {
            meta = document.createElement('meta');
            meta.name = 'viewport';
            (document.head || document.documentElement).appendChild(meta);
          }
          meta.content = 'width=device-width, initial-scale=1.0, maximum-scale=3.0, user-scalable=yes';
        })();
        """
        config.userContentController.addUserScript(WKUserScript(source: viewportJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Self.desktopUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.lastReloadSeq = reloadSeq
        context.coordinator.startPolling(webView: webView)
        webView.load(URLRequest(url: OfficialClient.loginURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastReloadSeq != reloadSeq {
            context.coordinator.lastReloadSeq = reloadSeq
            uiView.load(URLRequest(url: OfficialClient.loginURL))
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let onCaptured: (OfficialSession) -> Void
        private var timer: Timer?
        private var captured = false
        var lastReloadSeq = 0

        init(onCaptured: @escaping (OfficialSession) -> Void) {
            self.onCaptured = onCaptured
        }

        func startPolling(webView: WKWebView) {
            stopPolling()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self, weak webView] _ in
                guard let self, let webView, !self.captured else { return }
                self.checkCookies(in: webView)
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func stopPolling() {
            timer?.invalidate()
            timer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            checkCookies(in: webView)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               !["http", "https", "about"].contains(scheme) {
                if ["weixin", "weixinulapi", "wxwork", "wxworkrdm"].contains(scheme) {
                    UIApplication.shared.open(url)
                }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        private func checkCookies(in webView: WKWebView) {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.captured else { return }
                let official = cookies.filter {
                    $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == "zhhq.bucm.edu.cn"
                }
                var map: [String: String] = [:]
                for cookie in official { map[cookie.name] = cookie.value }
                guard let sid = OfficialClient.extractSid(from: map), OfficialClient.isValidSid(sid) else { return }
                var pairs: [String] = ["sid=\(sid)"]
                var totalLen = pairs[0].count
                if let userInfo = map["user_info"], OfficialClient.isValidCookieValue(userInfo) {
                    let entry = "user_info=\(userInfo)"
                    if totalLen + 2 + entry.count <= 8192 {
                        pairs.append(entry)
                        totalLen += 2 + entry.count
                    }
                }
                for (name, value) in map.sorted(by: { $0.key < $1.key }) {
                    if name == "sid" || name == "user_info" { continue }
                    guard OfficialClient.isValidCookieName(name), OfficialClient.isValidCookieValue(value) else { continue }
                    let entry = "\(name)=\(value)"
                    if totalLen + 2 + entry.count > 8192 { break }
                    pairs.append(entry)
                    totalLen += 2 + entry.count
                }
                let cookieHeader = pairs.joined(separator: "; ")
                guard OfficialClient.isValidCookieHeader(cookieHeader) else { return }
                let session = OfficialSession(sid: sid, cookie: cookieHeader)
                self.captured = true
                self.stopPolling()
                DispatchQueue.main.async {
                    self.onCaptured(session)
                }
            }
        }
    }
}

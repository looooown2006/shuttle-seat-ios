import SwiftUI
import WebKit

struct WebLoginSheet: View {
    let slot: AccountSlot
    let webVPNCookie: String?
    let onSessionCaptured: (OfficialSession) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var useManual = false
    @State private var viaWebVPN: Bool
    @State private var manualCookie = ""
    @State private var manualError: String?
    @State private var reloadSeq = 0
    @State private var isLoadingPage = true
    @State private var loadProgress: Double = 0
    @State private var loadError: String?
    @FocusState private var isManualCookieFocused: Bool

    init(
        slot: AccountSlot,
        webVPNCookie: String? = nil,
        onSessionCaptured: @escaping (OfficialSession) -> Void
    ) {
        self.slot = slot
        self.webVPNCookie = webVPNCookie
        self.onSessionCaptured = onSessionCaptured
        let normalized = WebVPNClient.normalizeCookieHeader(webVPNCookie ?? "")
        self._viaWebVPN = State(initialValue: !normalized.isEmpty)
    }

    private var hasWebVPNCookie: Bool {
        !WebVPNClient.normalizeCookieHeader(webVPNCookie ?? "").isEmpty
    }

    private var targetLoginURL: URL {
        if viaWebVPN,
           hasWebVPNCookie,
           let base = WebVPNURLRewriter.proxyURL(host: WebVPNTargetHost.shuttle.rawValue, path: "/wx/"),
           let url = URL(string: base.absoluteString + "#/busHome?app_id=22") {
            return url
        }
        return OfficialClient.loginURL
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("登录方式", selection: $useManual) {
                    Text("网页扫码").tag(false)
                    Text("粘贴 Cookie").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 10)
                .padding(.bottom, 8)

                if !useManual && hasWebVPNCookie {
                    HStack(spacing: 8) {
                        Text("访问通道")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("访问通道", selection: $viaWebVPN) {
                            Text("WebVPN").tag(true)
                            Text("直连").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 180)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .onChange(of: viaWebVPN) { _ in
                        loadError = nil
                        isLoadingPage = true
                        loadProgress = 0
                        reloadSeq += 1
                    }
                }

                if useManual {
                    manualLoginForm
                } else {
                    webLoginContent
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
                        Button("刷新") {
                            loadError = nil
                            isLoadingPage = true
                            loadProgress = 0
                            reloadSeq += 1
                        }
                    }
                }
                if useManual {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("完成") {
                            isManualCookieFocused = false
                        }
                    }
                }
            }
            .onChange(of: useManual) { manual in
                if !manual {
                    isManualCookieFocused = false
                    loadError = nil
                    isLoadingPage = true
                    loadProgress = 0
                }
            }
        }
    }

    private var webLoginContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SlotAvatar(slot: slot)
                Text("截屏后用微信或企业微信「扫一扫 → 相册」扫码登录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)

            if let loadError {
                NoticeBanner(message: loadError, isError: true, actionTitle: "重试") {
                    self.loadError = nil
                    isLoadingPage = true
                    loadProgress = 0
                    reloadSeq += 1
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }

            if isLoadingPage {
                ProgressView(value: min(max(loadProgress, 0.08), 1.0), total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(AppTheme.accent)
            }

            IsolatedOfficialLoginWebView(
                targetURL: targetLoginURL,
                viaWebVPN: viaWebVPN && hasWebVPNCookie,
                webVPNCookie: webVPNCookie,
                reloadSeq: reloadSeq,
                onLoadingChanged: { loading in
                    isLoadingPage = loading
                },
                onProgressChanged: { progress in
                    loadProgress = progress
                },
                onLoadError: { message in
                    loadError = message
                },
                onCaptured: { session in
                    onSessionCaptured(session)
                    dismiss()
                }
            )
        }
    }

    private var manualLoginForm: some View {
        Form {
            Section {
                TextEditor(text: $manualCookie)
                    .frame(minHeight: 120)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isManualCookieFocused)
                    .onChange(of: manualCookie) { _ in
                        if manualError != nil {
                            manualError = nil
                        }
                    }

                if let manualError {
                    NoticeBanner(message: manualError, isError: true)
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                }

                Button {
                    submitManualCookie()
                } label: {
                    PrimaryActionButtonLabel(title: "校验并保存账号 \(slot.rawValue)", icon: "checkmark.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .disabled(manualCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("粘贴 Cookie 或 sid")
            } footer: {
                Text("支持直接粘贴完整 Cookie 或 sid 值，保存后立即校验。")
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func submitManualCookie() {
        isManualCookieFocused = false
        do {
            let session = try OfficialClient.parseSessionInput(manualCookie)
            manualError = nil
            onSessionCaptured(session)
            dismiss()
        } catch {
            manualError = error.localizedDescription
        }
    }
}

private struct IsolatedOfficialLoginWebView: UIViewRepresentable {
    private static let desktopUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    let targetURL: URL
    let viaWebVPN: Bool
    let webVPNCookie: String?
    let reloadSeq: Int
    let onLoadingChanged: (Bool) -> Void
    let onProgressChanged: (Double) -> Void
    let onLoadError: (String?) -> Void
    let onCaptured: (OfficialSession) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            targetURL: targetURL,
            viaWebVPN: viaWebVPN,
            onLoadingChanged: onLoadingChanged,
            onProgressChanged: onProgressChanged,
            onLoadError: onLoadError,
            onCaptured: onCaptured
        )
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
        context.coordinator.observeProgress(of: webView)
        context.coordinator.startPolling(webView: webView)
        if viaWebVPN, let rawCookie = webVPNCookie {
            let cookies = WebLoginHostGuard.makeHTTPCookies(from: rawCookie, domain: "webvpn.bucm.edu.cn")
            let group = DispatchGroup()
            for cookie in cookies {
                group.enter()
                config.websiteDataStore.httpCookieStore.setCookie(cookie) { group.leave() }
            }
            group.notify(queue: .main) {
                webView.load(URLRequest(url: targetURL))
            }
        } else {
            webView.load(URLRequest(url: targetURL))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.targetURL = targetURL
        context.coordinator.viaWebVPN = viaWebVPN
        context.coordinator.onLoadingChanged = onLoadingChanged
        context.coordinator.onProgressChanged = onProgressChanged
        context.coordinator.onLoadError = onLoadError
        context.coordinator.onCaptured = onCaptured
        if context.coordinator.lastReloadSeq != reloadSeq {
            context.coordinator.lastReloadSeq = reloadSeq
            if viaWebVPN, let rawCookie = webVPNCookie {
                let cookies = WebLoginHostGuard.makeHTTPCookies(from: rawCookie, domain: "webvpn.bucm.edu.cn")
                let group = DispatchGroup()
                for cookie in cookies {
                    group.enter()
                    uiView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { group.leave() }
                }
                group.notify(queue: .main) {
                    uiView.load(URLRequest(url: targetURL))
                }
            } else {
                uiView.load(URLRequest(url: targetURL))
            }
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.dismantle()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var targetURL: URL
        var viaWebVPN: Bool
        var onLoadingChanged: (Bool) -> Void
        var onProgressChanged: (Double) -> Void
        var onLoadError: (String?) -> Void
        var onCaptured: (OfficialSession) -> Void
        private var timer: Timer?
        private var progressObservation: NSKeyValueObservation?
        private var captured = false
        private var isDismantled = false
        var lastReloadSeq = 0

        init(
            targetURL: URL,
            viaWebVPN: Bool,
            onLoadingChanged: @escaping (Bool) -> Void,
            onProgressChanged: @escaping (Double) -> Void,
            onLoadError: @escaping (String?) -> Void,
            onCaptured: @escaping (OfficialSession) -> Void
        ) {
            self.targetURL = targetURL
            self.viaWebVPN = viaWebVPN
            self.onLoadingChanged = onLoadingChanged
            self.onProgressChanged = onProgressChanged
            self.onLoadError = onLoadError
            self.onCaptured = onCaptured
        }

        deinit {
            dismantle()
        }

        func observeProgress(of webView: WKWebView) {
            progressObservation?.invalidate()
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let progress = view.estimatedProgress
                DispatchQueue.main.async {
                    guard let self, !self.isDismantled else { return }
                    self.onProgressChanged(progress)
                }
            }
        }

        func startPolling(webView: WKWebView) {
            stopTimer()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self, weak webView] _ in
                guard let self, let webView, !self.captured, !self.isDismantled else { return }
                self.checkCookies(in: webView)
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func dismantle() {
            isDismantled = true
            stopPolling()
        }

        func stopPolling() {
            stopTimer()
            progressObservation?.invalidate()
            progressObservation = nil
        }

        private func stopTimer() {
            timer?.invalidate()
            timer = nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onLoadError(nil)
                self.onLoadingChanged(true)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onLoadError(nil)
                self.onLoadingChanged(false)
                self.onProgressChanged(1.0)
            }
            checkCookies(in: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !isDismantled, !captured else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onLoadError(nil)
                self.onLoadingChanged(true)
                self.onProgressChanged(0)
            }
            if webView.url != nil {
                webView.reload()
            } else {
                webView.load(URLRequest(url: targetURL))
            }
        }

        private static let externalAppSchemes: Set<String> = ["weixin", "weixinulapi", "wxwork", "wxworkrdm"]
        private static let allowedWebSchemes: Set<String> = ["http", "https", "about"]
        private static let popupWebSchemes: Set<String> = ["http", "https"]

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleLoadFailure(webView: webView, error: error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleLoadFailure(webView: webView, error: error)
        }

        private func handleLoadFailure(webView: WKWebView, error: Error) {
            let nsError = error as NSError
            let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
            let isFrameLoadInterrupted = nsError.domain == "WebKitErrorDomain" && nsError.code == 102
            if isCancelled || isFrameLoadInterrupted {
                if !webView.isLoading {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.isDismantled else { return }
                        self.onLoadingChanged(false)
                    }
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onLoadingChanged(false)
                self.onLoadError("页面加载失败：\(error.localizedDescription)")
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let url = navigationAction.request.url else { return nil }
            let scheme = url.scheme?.lowercased() ?? ""
            if Self.externalAppSchemes.contains(scheme) {
                openExternalApp(url)
                return nil
            }
            if Self.popupWebSchemes.contains(scheme),
               navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == false {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if Self.externalAppSchemes.contains(scheme) {
                openExternalApp(url)
                decisionHandler(.cancel)
                return
            }
            if Self.allowedWebSchemes.contains(scheme) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }

        private func openExternalApp(_ url: URL) {
            UIApplication.shared.open(url) { [weak self] success in
                if !success {
                    DispatchQueue.main.async {
                        guard let self, !self.isDismantled else { return }
                        self.onLoadError("无法打开微信或企业微信，请截屏后手动扫码登录。")
                    }
                }
            }
        }

        private func checkCookies(in webView: WKWebView) {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.captured, !self.isDismantled else { return }
                let now = Date()
                let official = cookies.filter { cookie in
                    let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                    let notExpired = cookie.expiresDate.map { $0 > now } ?? true
                    if self.viaWebVPN {
                        return (domain == "zhhq.bucm.edu.cn" || domain == "webvpn.bucm.edu.cn") && notExpired
                    }
                    return domain == "zhhq.bucm.edu.cn" && notExpired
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

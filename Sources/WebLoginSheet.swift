import SwiftUI
import WebKit

struct WebLoginSheet: View {
    let slot: AccountSlot
    let onSessionCaptured: (OfficialSession) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var useManual = false
    @State private var manualCookie = ""
    @State private var manualError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("登录方式", selection: $useManual) {
                    Text("网页扫码/授权登录").tag(false)
                    Text("手动粘贴 Cookie/sid").tag(true)
                }
                .pickerStyle(.segmented)
                .padding()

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
                    IsolatedOfficialLoginWebView { session in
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
            }
        }
    }
}

private struct IsolatedOfficialLoginWebView: UIViewRepresentable {
    let onCaptured: (OfficialSession) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCaptured: onCaptured)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Non-persistent data store guarantees strict cookie isolation between Account A and Account B.
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.startPolling(webView: webView)
        webView.load(URLRequest(url: OfficialClient.loginURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onCaptured: (OfficialSession) -> Void
        private var timer: Timer?
        private var captured = false

        init(onCaptured: @escaping (OfficialSession) -> Void) {
            self.onCaptured = onCaptured
        }

        func startPolling(webView: WKWebView) {
            stopPolling()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak webView] _ in
                guard let self, let webView, !self.captured else { return }
                self.checkCookies(in: webView)
            }
        }

        func stopPolling() {
            timer?.invalidate()
            timer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            checkCookies(in: webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               !["http", "https", "about"].contains(scheme) {
                UIApplication.shared.open(url)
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
                var pairs = official.filter { $0.name != "sid" }.map { "\($0.name)=\($0.value)" }
                guard pairs.allSatisfy({ !$0.contains(";") && !$0.contains("\r") && !$0.contains("\n") }) else { return }
                pairs.append("sid=\(sid)")
                let session = OfficialSession(sid: sid, cookie: pairs.joined(separator: "; "))
                self.captured = true
                self.stopPolling()
                DispatchQueue.main.async {
                    self.onCaptured(session)
                }
            }
        }
    }
}

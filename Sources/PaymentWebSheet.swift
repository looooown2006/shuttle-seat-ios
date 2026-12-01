import SwiftUI
import WebKit

struct PaymentWebSheet: View {
    let order: OrderRecord
    let handoff: PaymentHandoffData
    @Environment(\.dismiss) private var dismiss
    @State private var confirmed = false
    @State private var openAppError: String?

    private var isTrustedPaymentTarget: Bool {
        OfficialClient.isTrustedPaymentURL(handoff.paymentUrl)
    }

    var body: some View {
        NavigationStack {
            Group {
                if !isTrustedPaymentTarget {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.red)
                        Text("支付链接未通过域名校验")
                            .font(.title3.bold())
                        Text("检测到非受信任的支付目标，已阻止打开，请前往官方账号核对支付。")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    .padding()
                } else if !confirmed {
                    VStack(spacing: 18) {
                        Image(systemName: "creditcard.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.green)
                        Text("手动支付确认")
                            .font(.title2.bold())
                        Text("订单号：\(order.orderId ?? order.id)\n座位：\(order.seat.label) · 金额：\(order.formattedFare)")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                        Text("点击下方按钮后将向官方支付网关提交表单，并由你本人手动完成微信/支付宝付款。")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                        Button {
                            confirmed = true
                        } label: {
                            Text("继续前往官方支付页")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.horizontal)
                    }
                    .padding()
                } else {
                    VStack(spacing: 0) {
                        if let openAppError {
                            Text(openAppError)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .padding(10)
                                .frame(maxWidth: .infinity)
                                .background(Color.red.opacity(0.12))
                        }
                        PaymentGatewayWebView(handoff: handoff) { err in
                            openAppError = err
                        }
                    }
                }
            }
            .navigationTitle("官方支付交接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct PaymentGatewayWebView: UIViewRepresentable {
    let handoff: PaymentHandoffData
    let onOpenAppFailed: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpenAppFailed: onOpenAppFailed)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator

        guard OfficialClient.isTrustedPaymentURL(handoff.paymentUrl) else {
            return webView
        }

        if let form = handoff.formData {
            let html = """
            <!doctype html>
            <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head>
            <body style="font-family:-apple-system,sans-serif;padding:24px;text-align:center">
            <p>正在打开官方支付页…</p>
            <form id="f" method="post" action="\(escapeHtml(handoff.paymentUrl))">
              <input type="hidden" name="partnerid" value="\(escapeHtml(form.partnerid))">
              <input type="hidden" name="jsonData" value="\(escapeHtml(form.jsonData))">
              <input type="hidden" name="sign" value="\(escapeHtml(form.sign))">
            </form>
            <script>document.getElementById('f').submit();</script>
            </body></html>
            """
            webView.loadHTMLString(html, baseURL: URL(string: "https://zhhq.bucm.edu.cn/"))
        } else if let url = URL(string: handoff.paymentUrl) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    private func escapeHtml(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onOpenAppFailed: (String) -> Void

        init(onOpenAppFailed: @escaping (String) -> Void) {
            self.onOpenAppFailed = onOpenAppFailed
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if ["weixin", "weixinulapi", "alipay", "alipays"].contains(scheme) {
                UIApplication.shared.open(url) { [weak self] success in
                    if !success {
                        DispatchQueue.main.async {
                            self?.onOpenAppFailed("无法拉起微信或支付宝，请确认手机已安装对应 App。")
                        }
                    }
                }
                decisionHandler(.cancel)
                return
            }
            if ["http", "https", "about"].contains(scheme) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }
    }
}

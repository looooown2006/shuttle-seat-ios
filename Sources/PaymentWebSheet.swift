import SwiftUI
import WebKit

struct PaymentWebSheet: View {
    let order: OrderRecord
    let handoff: PaymentHandoffData
    @Environment(\.dismiss) private var dismiss
    @State private var confirmed = false

    var body: some View {
        NavigationStack {
            Group {
                if !confirmed {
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
                    PaymentGatewayWebView(handoff: handoff)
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

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator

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
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if ["weixin", "weixinulapi", "alipay", "alipays"].contains(scheme) {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            if !["http", "https", "about"].contains(scheme) {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}

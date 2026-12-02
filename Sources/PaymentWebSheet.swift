import SwiftUI
import WebKit

struct PaymentWebSheet: View {
    @EnvironmentObject private var store: BookingStore
    let order: OrderRecord
    let handoff: PaymentHandoffData
    @Environment(\.dismiss) private var dismiss
    @State private var confirmed = false
    @State private var openAppError: String?
    @State private var wechatLinkText: String?
    @State private var wechatLinkIsPublic = false
    @State private var handoffError: String?
    @State private var isIssuingLink = false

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
                    VStack(spacing: 16) {
                        Image(systemName: "creditcard.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.green)
                        Text("微信支付交接")
                            .font(.title2.bold())
                        Text("订单号：\(order.orderId ?? order.id)\n座位：\(order.seat.label) · 金额：\(order.formattedFare)")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                        Text("学校收银台仅支持在真微信内调起微信支付。点击下方按钮复制一次性链接，粘贴到微信「文件传输助手」点开即可付款。")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)

                        Button {
                            Task { await copyAndOpenWeChat(openWeChat: true) }
                        } label: {
                            Text(isIssuingLink ? "正在生成链接…" : "复制微信支付链接并打开微信")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .disabled(isIssuingLink)
                        .padding(.horizontal)

                        Button {
                            Task { await copyAndOpenWeChat(openWeChat: false) }
                        } label: {
                            Text("仅复制链接（发给第二个人或文件传输助手）")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isIssuingLink)
                        .padding(.horizontal)

                        if let wechatLinkText {
                            VStack(spacing: 6) {
                                Text(wechatLinkIsPublic
                                     ? "已复制公网链接（10 分钟一次性有效，可发给自己或第二个人微信直接打开）："
                                     : "已复制本机链接（仅限本台 iPhone 微信打开；发给别人请先在「设置」配置公网中转）：")
                                    .font(.caption)
                                    .foregroundStyle(wechatLinkIsPublic ? .green : .orange)
                                Text(wechatLinkText)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                            }
                            .padding(.horizontal)
                        }
                        if let handoffError {
                            Text(handoffError)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .padding(.horizontal)
                        }

                        Button("仍在 App 内打开官方支付页（可能报 H5 异常）") {
                            confirmed = true
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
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

    private func copyAndOpenWeChat(openWeChat: Bool) async {
        guard !isIssuingLink else { return }
        isIssuingLink = true
        defer { isIssuingLink = false }
        handoffError = nil
        do {
            let result = try await store.issueWeChatHandoffURL(for: handoff)
            UIPasteboard.general.string = result.url.absoluteString
            wechatLinkText = result.url.absoluteString
            wechatLinkIsPublic = result.isPublic
            if openWeChat, let wxURL = URL(string: "weixin://") {
                UIApplication.shared.open(wxURL) { success in
                    if !success {
                        DispatchQueue.main.async {
                            handoffError = "链接已复制，请手动切到微信粘贴到「文件传输助手」或对方聊天框打开。"
                        }
                    }
                }
            }
        } catch {
            handoffError = error.localizedDescription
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

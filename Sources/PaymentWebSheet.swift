import SwiftUI
import WebKit

struct PaymentWebSheet: View {
    @EnvironmentObject private var store: BookingStore
    let order: OrderRecord
    let handoff: PaymentHandoffData
    @Environment(\.dismiss) private var dismiss

    @State private var confirmed = false
    @State private var wechatLinkText: String?
    @State private var wechatLinkIsPublic = false
    @State private var handoffError: String?
    @State private var lastFailedWasRemote = false
    @State private var isIssuingLink = false
    @State private var issuingRemote = false
    @State private var isWebLoading = false
    @State private var webProgress: Double = 0
    @State private var webError: String?
    @State private var webReloadSeq = 0
    @State private var shareItem: ShareablePaymentURL?

    private var isTrustedPaymentTarget: Bool {
        OfficialClient.isTrustedPaymentURL(handoff.paymentUrl)
    }

    private var isPublicRelayConfigured: Bool {
        !store.paymentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if !isTrustedPaymentTarget {
                    untrustedTargetView
                } else if !confirmed {
                    handoffOptionsView
                } else {
                    inAppWebView
                }
            }
            .navigationTitle("订单支付")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if confirmed {
                    ToolbarItem(placement: .primaryAction) {
                        Button("返回") {
                            confirmed = false
                            isWebLoading = false
                            webProgress = 0
                            webError = nil
                        }
                    }
                }
            }
            .sheet(item: $shareItem) { item in
                PaymentActivityShareSheet(items: [item.url])
            }
            .task {
                await store.ensureLocalHandoffReady()
            }
        }
    }

    private var untrustedTargetView: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 44))
                .foregroundStyle(AppTheme.danger)
            Text("链接校验未通过")
                .font(.title3.bold())
            Text("目标地址不受信任，已阻止打开。请前往官方渠道核对支付。")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var handoffOptionsView: some View {
        ScrollView {
            VStack(spacing: 16) {
                orderSummaryCard

                Text("给自己付款请直接用本机链接（秒生成、不依赖公网）；发给第二个人手机付款时再点公网链接。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 2)

                VStack(spacing: 10) {
                    Button {
                        Task { @MainActor in await issueLink(channel: .local, openWeChat: false, presentShare: true) }
                    } label: {
                        PrimaryActionButtonLabel(
                            title: (isIssuingLink && !issuingRemote) ? "正在生成本机链接…" : "分享本机链接到微信",
                            icon: "square.and.arrow.up",
                            isLoading: isIssuingLink && !issuingRemote
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.wechatGreen)
                    .disabled(isIssuingLink)

                    if isPublicRelayConfigured {
                        Button {
                            Task { @MainActor in await issueLink(channel: .remote, openWeChat: false, presentShare: true) }
                        } label: {
                            PrimaryActionButtonLabel(
                                title: (isIssuingLink && issuingRemote) ? "正在生成公网链接…" : "分享公网链接（发给他人）",
                                icon: "paperplane.fill",
                                isLoading: isIssuingLink && issuingRemote
                            )
                        }
                        .buttonStyle(.bordered)
                        .tint(AppTheme.accent)
                        .disabled(isIssuingLink)
                    }
                }

                if let wechatLinkText {
                    generatedLinkCard(wechatLinkText)
                }

                if let handoffError {
                    NoticeBanner(
                        message: handoffError,
                        isError: true,
                        actionTitle: lastFailedWasRemote ? "改用本机链接" : nil,
                        action: lastFailedWasRemote ? {
                            Task { @MainActor in await issueLink(channel: .local, openWeChat: true) }
                        } : nil
                    )
                }

                HStack(spacing: 18) {
                    Button("复制并打开微信") {
                        Task { @MainActor in await issueLink(channel: .local, openWeChat: true) }
                    }
                    .font(.footnote)
                    .foregroundStyle(AppTheme.accent)
                    .disabled(isIssuingLink)

                    Text("·")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)

                    Button("在应用内打开支付页") {
                        webError = nil
                        webProgress = 0
                        isWebLoading = true
                        confirmed = true
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .disabled(isIssuingLink)
                }
                .padding(.top, 4)
            }
            .padding()
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }

    private var orderSummaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                SlotAvatar(slot: order.slot)
                VStack(alignment: .leading, spacing: 3) {
                    Text("座位 \(order.seat.label)")
                        .font(.headline)
                    Text("订单号 \(order.orderId ?? order.id)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text(order.formattedFare)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
            }

            Divider()

            HStack {
                Text("链接通道")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 6) {
                    StatusBadge(text: "本机就绪", tone: .success)
                    StatusBadge(
                        text: isPublicRelayConfigured ? "公网已配" : "公网未配",
                        tone: isPublicRelayConfigured ? .accent : .neutral
                    )
                }
            }
        }
        .padding(14)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
    }

    private func generatedLinkCard(_ linkText: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(wechatLinkIsPublic ? "已复制公网链接" : "已复制本机链接")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(wechatLinkIsPublic ? AppTheme.success : AppTheme.warning)
                Spacer()
                StatusBadge(
                    text: "10 分钟内单次有效",
                    tone: wechatLinkIsPublic ? .success : .warning
                )
            }
            Text(linkText)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
    }

    private var inAppWebView: some View {
        VStack(spacing: 0) {
            if isWebLoading {
                ProgressView(value: min(max(webProgress, 0.08), 1.0), total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(AppTheme.accent)
            }
            if let webError {
                NoticeBanner(message: webError, isError: true, actionTitle: "重试") {
                    self.webError = nil
                    webProgress = 0
                    isWebLoading = true
                    webReloadSeq += 1
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            PaymentGatewayWebView(
                handoff: handoff,
                reloadSeq: webReloadSeq,
                onLoadingChanged: { loading in
                    isWebLoading = loading
                },
                onProgressChanged: { progress in
                    webProgress = progress
                },
                onError: { err in
                    webError = err
                }
            )
        }
    }

    @MainActor
    private func issueLink(
        channel: PaymentHandoffChannel,
        openWeChat: Bool,
        presentShare: Bool = false
    ) async {
        guard !isIssuingLink else { return }
        isIssuingLink = true
        issuingRemote = (channel == .remote)
        defer {
            isIssuingLink = false
            issuingRemote = false
        }
        handoffError = nil
        lastFailedWasRemote = false
        do {
            let result = try await store.issueWeChatHandoffURL(for: handoff, channel: channel)
            UIPasteboard.general.string = result.url.absoluteString
            wechatLinkText = result.url.absoluteString
            wechatLinkIsPublic = result.isPublic
            if presentShare {
                shareItem = ShareablePaymentURL(url: result.url)
            } else if openWeChat, let wxURL = URL(string: "weixin://") {
                UIApplication.shared.open(wxURL) { success in
                    if !success {
                        DispatchQueue.main.async {
                            handoffError = "链接已复制，请手动切到微信粘贴打开。"
                        }
                    }
                }
            }
        } catch {
            lastFailedWasRemote = (channel == .remote)
            handoffError = error.localizedDescription
        }
    }
}

private struct ShareablePaymentURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct PaymentActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct PaymentGatewayWebView: UIViewRepresentable {
    let handoff: PaymentHandoffData
    let reloadSeq: Int
    let onLoadingChanged: (Bool) -> Void
    let onProgressChanged: (Double) -> Void
    let onError: (String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onLoadingChanged: onLoadingChanged,
            onProgressChanged: onProgressChanged,
            onError: onError
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.lastReloadSeq = reloadSeq
        context.coordinator.observeProgress(of: webView)
        loadPayment(into: webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onLoadingChanged = onLoadingChanged
        context.coordinator.onProgressChanged = onProgressChanged
        context.coordinator.onError = onError
        if context.coordinator.lastReloadSeq != reloadSeq {
            context.coordinator.lastReloadSeq = reloadSeq
            loadPayment(into: uiView)
        }
    }

    private func loadPayment(into webView: WKWebView) {
        guard OfficialClient.isTrustedPaymentURL(handoff.paymentUrl) else {
            DispatchQueue.main.async {
                onLoadingChanged(false)
                onError("支付链接未通过安全校验")
            }
            return
        }

        if let form = handoff.formData {
            let html = """
            <!doctype html>
            <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <style>:root{color-scheme:light dark;}body{font-family:-apple-system,sans-serif;padding:24px;text-align:center;}</style></head>
            <body>
            <p>正在打开支付页…</p>
            <form id="f" method="post" action="\(escapeHtml(handoff.paymentUrl))">
              <input type="hidden" name="partnerid" value="\(escapeHtml(form.partnerid))">
              <input type="hidden" name="jsonData" value="\(escapeHtml(form.jsonData))">
              <input type="hidden" name="sign" value="\(escapeHtml(form.sign))">
            </form>
            <script>document.getElementById('f').submit();</script>
            </body></html>
            """
            webView.loadHTMLString(html, baseURL: URL(string: "https://zhhq.bucm.edu.cn/"))
        } else if OfficialClient.paymentNeedsGatewayFields(handoff.paymentUrl) {
            DispatchQueue.main.async {
                onLoadingChanged(false)
                onError("支付表单数据不完整，请前往官方账号完成支付")
            }
        } else if let url = URL(string: handoff.paymentUrl) {
            webView.load(URLRequest(url: url))
        } else {
            DispatchQueue.main.async {
                onLoadingChanged(false)
                onError("支付链接格式无效")
            }
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.invalidate()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
    }

    private func escapeHtml(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private static let externalAppSchemes: Set<String> = ["weixin", "weixinulapi", "alipay", "alipays"]
        private static let allowedWebSchemes: Set<String> = ["http", "https", "about"]
        private static let popupWebSchemes: Set<String> = ["http", "https"]

        var onLoadingChanged: (Bool) -> Void
        var onProgressChanged: (Double) -> Void
        var onError: (String?) -> Void
        var lastReloadSeq = 0
        private var progressObservation: NSKeyValueObservation?
        private var isDismantled = false

        init(
            onLoadingChanged: @escaping (Bool) -> Void,
            onProgressChanged: @escaping (Double) -> Void,
            onError: @escaping (String?) -> Void
        ) {
            self.onLoadingChanged = onLoadingChanged
            self.onProgressChanged = onProgressChanged
            self.onError = onError
        }

        deinit {
            invalidate()
        }

        func observeProgress(of webView: WKWebView) {
            progressObservation?.invalidate()
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let value = view.estimatedProgress
                DispatchQueue.main.async {
                    guard let self, !self.isDismantled else { return }
                    self.onProgressChanged(value)
                }
            }
        }

        func invalidate() {
            isDismantled = true
            progressObservation?.invalidate()
            progressObservation = nil
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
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

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onError(nil)
                self.onLoadingChanged(true)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onProgressChanged(1.0)
                self.onLoadingChanged(false)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onLoadingChanged(false)
                self.onError("支付页面连接已中断，请点击重试或返回复制链接在微信打开。")
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleNavigationFailure(webView: webView, error: error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleNavigationFailure(webView: webView, error: error)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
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
                        self.onError("无法拉起微信或支付宝，请确认已安装对应应用。")
                    }
                }
            }
        }

        private func handleNavigationFailure(webView: WKWebView, error: Error) {
            if shouldIgnoreNavigationError(error) {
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
                self.onError("页面加载失败：\(error.localizedDescription)")
            }
        }

        private func shouldIgnoreNavigationError(_ error: Error) -> Bool {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return true
            }
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
                return true
            }
            return false
        }
    }
}

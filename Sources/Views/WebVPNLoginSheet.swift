import CoreImage
import CoreImage.CIFilterBuiltins
import Photos
import SwiftUI
import UIKit
import WebKit

// MARK: - Reusable QR Code View

struct QRCodeImageView: View {
    let content: String
    var size: CGFloat = 220

    private static let context = CIContext()

    var body: some View {
        Group {
            if let image = generateQRCode(from: content) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "qrcode")
                    .font(.system(size: 56))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .padding(16)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func generateQRCode(from text: String) -> UIImage? {
        Self.generateRawImage(from: text)
    }

    static func generateRawImage(from text: String) -> UIImage? {
        guard !text.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cgImage = Self.context.createCGImage(output, from: output.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Renders a high-resolution QR code with a white quiet zone for reliable WeChat album scanning.
    static func renderExportableImage(from text: String, dimension: CGFloat = 600, padding: CGFloat = 48) -> UIImage? {
        guard let raw = generateRawImage(from: text) else { return nil }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let canvasSize = CGSize(width: dimension, height: dimension)
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: canvasSize))
            ctx.cgContext.interpolationQuality = .none
            let drawRect = CGRect(
                x: padding,
                y: padding,
                width: dimension - padding * 2,
                height: dimension - padding * 2
            )
            raw.draw(in: drawRect)
        }
    }
}

private enum WeChatQuickJump {
    @MainActor
    static func saveQRAndOpenScan(link: String, onFeedback: @escaping @MainActor (String) -> Void) {
        UIPasteboard.general.string = link
        guard let qrImage = QRCodeImageView.renderExportableImage(from: link) else {
            openWeChatURL(scanFirst: false, savedToPhotos: false, onFeedback: onFeedback)
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    openWeChatURL(scanFirst: false, savedToPhotos: false, onFeedback: onFeedback)
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: qrImage)
            }) { success, _ in
                Task { @MainActor in
                    openWeChatURL(scanFirst: success, savedToPhotos: success, onFeedback: onFeedback)
                }
            }
        }
    }

    @MainActor
    private static func openWeChatURL(
        scanFirst: Bool,
        savedToPhotos: Bool,
        onFeedback: @escaping @MainActor (String) -> Void
    ) {
        let primaryURL = URL(string: scanFirst ? "weixin://scanqrcode" : "weixin://")
        let fallbackURL = URL(string: "weixin://")
        guard let target = primaryURL ?? fallbackURL else {
            onFeedback(savedToPhotos ? "二维码已存相册，请打开微信扫一扫选相册第一张" : "已复制链接，请前往微信粘贴打开")
            return
        }
        UIApplication.shared.open(target, options: [:]) { opened in
            DispatchQueue.main.async {
                if opened {
                    if savedToPhotos {
                        onFeedback("二维码已存相册并打开微信扫一扫，点「相册」选第一张即可")
                    } else {
                        onFeedback("未授权相册，已复制链接并打开微信")
                    }
                } else if scanFirst, let fallback = fallbackURL {
                    UIApplication.shared.open(fallback, options: [:]) { fallbackOpened in
                        DispatchQueue.main.async {
                            if fallbackOpened {
                                onFeedback(savedToPhotos ? "二维码已存相册，请在微信扫一扫选第一张" : "已复制链接并打开微信")
                            } else {
                                onFeedback(savedToPhotos ? "二维码已存相册，请手动打开微信扫一扫" : "已复制链接，请手动打开微信")
                            }
                        }
                    }
                } else {
                    onFeedback(savedToPhotos ? "二维码已存相册，请手动打开微信扫一扫" : "已复制链接，请手动打开微信粘贴打开")
                }
            }
        }
    }
}

// MARK: - WebVPN Login Sheet

struct WebVPNLoginSheet: View {
    private enum LoginMode: String, CaseIterable, Identifiable {
        case web
        case qr

        var id: String { rawValue }

        var title: String {
            switch self {
            case .web: return "学号密码"
            case .qr: return "扫码登录"
            }
        }
    }

    private static let webVPNLoginURL = URL(string: "https://webvpn.bucm.edu.cn/login")!

    @EnvironmentObject private var webVPNStore: WebVPNStore
    @Environment(\.dismiss) private var dismiss

    @State private var mode: LoginMode = .web

    // QR Login State
    @State private var qrSession: QRSession?
    @State private var isStartingQR = false
    @State private var isQRExpired = false
    @State private var qrError: String?
    @State private var copyFeedback: String?
    @State private var startQRTask: Task<Void, Never>?
    @State private var feedbackTask: Task<Void, Never>?

    // Web Login State
    @State private var webReloadSeq = 0
    @State private var webManualExtractSeq = 0
    @State private var isWebLoading = true
    @State private var webProgress: Double = 0
    @State private var webError: String?
    @State private var isSavingWebSession = false
    @State private var pendingAutoCookieHeader: String?
    @State private var saveWebTask: Task<Void, Never>?
    @State private var saveWebTaskToken = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("登录方式", selection: $mode) {
                    ForEach(LoginMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 10)
                .padding(.bottom, 8)

                if mode == .qr {
                    qrModeContent
                } else {
                    webModeContent
                }
            }
            .navigationTitle("登录 WebVPN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if mode == .qr {
                        Button("刷新") {
                            startWebVPNQR()
                        }
                        .disabled(isStartingQR)
                    } else {
                        Button("刷新") {
                            webError = nil
                            isWebLoading = true
                            webProgress = 0
                            webReloadSeq += 1
                        }
                        .disabled(isSavingWebSession)
                    }
                }
                if mode == .web {
                    ToolbarItem(placement: .bottomBar) {
                        HStack {
                            Spacer()
                            Button {
                                webError = nil
                                webManualExtractSeq += 1
                            } label: {
                                HStack(spacing: 6) {
                                    if isSavingWebSession {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "checkmark.shield.fill")
                                    }
                                    Text("我已登录，读取会话")
                                        .font(.subheadline.weight(.semibold))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.accent)
                            .disabled(isSavingWebSession)
                            Spacer()
                        }
                    }
                }
            }
            .onAppear {
                if mode == .qr && qrSession == nil && !isStartingQR {
                    startWebVPNQR()
                }
            }
            .onChange(of: mode) { newMode in
                if newMode == .qr {
                    saveWebTask?.cancel()
                    saveWebTask = nil
                    isSavingWebSession = false
                    pendingAutoCookieHeader = nil
                    if qrSession == nil && !isStartingQR {
                        startWebVPNQR()
                    }
                } else {
                    cancelActiveQRSession()
                    pendingAutoCookieHeader = nil
                    webError = nil
                    isWebLoading = true
                    webProgress = 0
                }
            }
            .task(id: qrSession?.id) {
                guard let session = qrSession, mode == .qr else { return }
                await pollWebVPNQR(session: session)
            }
            .onDisappear {
                cancelActiveQRSession()
                saveWebTask?.cancel()
                saveWebTask = nil
                pendingAutoCookieHeader = nil
                feedbackTask?.cancel()
                feedbackTask = nil
            }
        }
    }

    private var qrModeContent: some View {
        ScrollView {
            QRLoginCardView(
                qrURL: qrSession?.qrURL,
                expiresAt: qrSession?.expiresAt,
                isLoading: isStartingQR,
                isExpired: isQRExpired,
                tip: "点击存码并打开微信扫一扫，或使用其他设备扫码登录",
                errorMessage: qrError,
                feedbackMessage: copyFeedback,
                primaryTitle: "刷新二维码",
                primaryIcon: "arrow.clockwise",
                primaryRequiresActiveQR: false,
                onPrimary: { startWebVPNQR() },
                secondaryTitle: "复制链接",
                secondaryIcon: "doc.on.doc",
                secondaryRequiresActiveQR: true,
                onSecondary: {
                    guard let urlString = qrSession?.qrURL else { return }
                    UIPasteboard.general.string = urlString
                    showCopyFeedback("已复制扫码链接")
                },
                wechatTitle: "存码扫一扫",
                onOpenWeChat: {
                    guard let urlString = qrSession?.qrURL else { return }
                    openInWeChat(link: urlString)
                }
            )
            .padding()
        }
    }

    private var webModeContent: some View {
        WebLoginContainerView(
            tip: "在页面中完成 WebVPN 登录，成功后自动保存会话",
            errorMessage: webError,
            isLoading: isWebLoading,
            progress: webProgress,
            isSaving: isSavingWebSession,
            onRetry: {
                webError = nil
                isWebLoading = true
                webProgress = 0
                webReloadSeq += 1
            }
        ) {
            IsolatedPortalWebView(
                initialURL: Self.webVPNLoginURL,
                seedCookies: [],
                cookieDomain: "webvpn.bucm.edu.cn",
                reloadSeq: webReloadSeq,
                manualExtractSeq: webManualExtractSeq,
                isAuthenticatedURL: { WebVPNClient.isAuthenticatedWebVPNURL($0) },
                onLoadingChanged: { isWebLoading = $0 },
                onProgressChanged: { webProgress = $0 },
                onLoadError: { webError = $0 },
                onCookiesExtracted: { cookieHeader, isManual in
                    handleWebVPNCookies(cookieHeader, isManual: isManual)
                }
            )
        }
    }

    private func startWebVPNQR() {
        cancelActiveQRSession()
        isStartingQR = true
        isQRExpired = false
        qrError = nil

        let client = webVPNStore.client
        startQRTask = Task { @MainActor in
            do {
                let session = try await client.startQRLogin()
                if Task.isCancelled || mode != .qr {
                    client.cancelQRLogin(sessionId: session.id)
                    return
                }
                qrSession = session
                isStartingQR = false
            } catch {
                if Task.isCancelled { return }
                isStartingQR = false
                qrError = error.localizedDescription
            }
        }
    }

    private func pollWebVPNQR(session: QRSession) async {
        var authenticated = false
        var consecutiveErrors = 0
        let client = webVPNStore.client

        defer {
            if !authenticated {
                client.cancelQRLogin(sessionId: session.id)
            }
        }

        while !Task.isCancelled {
            if Date() >= session.expiresAt {
                isQRExpired = true
                return
            }

            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return
            }

            if Task.isCancelled { return }

            do {
                let result = try await client.pollQRLogin(sessionId: session.id)
                if Task.isCancelled { return }
                consecutiveErrors = 0
                qrError = nil

                switch result {
                case .pending(let remaining):
                    if remaining <= 0 {
                        isQRExpired = true
                        return
                    }
                case .authenticated(let webVPNSession):
                    authenticated = true
                    webVPNStore.saveWebVPNSession(webVPNSession)
                    dismiss()
                    return
                case .expired:
                    isQRExpired = true
                    return
                }
            } catch WebVPNError.loginExpired {
                isQRExpired = true
                return
            } catch {
                if Task.isCancelled { return }
                consecutiveErrors += 1
                qrError = error.localizedDescription
                if consecutiveErrors >= 5 {
                    return
                }
            }
        }
    }

    private func cancelActiveQRSession() {
        startQRTask?.cancel()
        startQRTask = nil
        if let activeId = qrSession?.id {
            webVPNStore.client.cancelQRLogin(sessionId: activeId)
        }
        qrSession = nil
        isStartingQR = false
    }

    private func handleWebVPNCookies(_ cookieHeader: String, isManual: Bool) {
        let normalized = WebVPNClient.normalizeCookieHeader(cookieHeader)
        guard !normalized.isEmpty else {
            if isManual {
                webError = "暂未检测到登录会话，请先完成登录"
            }
            return
        }
        if isSavingWebSession {
            if isManual {
                saveWebTask?.cancel()
                pendingAutoCookieHeader = nil
            } else {
                pendingAutoCookieHeader = normalized
                return
            }
        }

        isSavingWebSession = true
        webError = nil
        let client = webVPNStore.client

        saveWebTask?.cancel()
        saveWebTaskToken += 1
        let taskToken = saveWebTaskToken
        saveWebTask = Task { @MainActor in
            var didDismiss = false
            defer {
                if self.saveWebTaskToken == taskToken {
                    isSavingWebSession = false
                    if !didDismiss, !Task.isCancelled, let queued = pendingAutoCookieHeader {
                        pendingAutoCookieHeader = nil
                        if queued != normalized {
                            handleWebVPNCookies(queued, isManual: false)
                        }
                    }
                }
            }
            do {
                let info = try await client.fetchUserInfo(cookieHeader: normalized)
                if Task.isCancelled { return }
                let session = WebVPNSession(
                    cookieHeader: normalized,
                    username: info.username,
                    savedAt: Date(),
                    lastRefreshedAt: Date()
                )
                webVPNStore.saveWebVPNSession(session)
                didDismiss = true
                dismiss()
            } catch WebVPNError.loginExpired {
                if Task.isCancelled { return }
                if isManual {
                    webError = "尚未检测到有效登录，请先在页面中完成登录"
                }
            } catch {
                if Task.isCancelled { return }
                let probe = await client.probeSession(WebVPNSession(cookieHeader: normalized))
                if Task.isCancelled { return }
                switch probe {
                case .valid(let validSession):
                    webVPNStore.saveWebVPNSession(validSession)
                    didDismiss = true
                    dismiss()
                case .expired:
                    if isManual {
                        webError = "登录会话无效或已过期，请重新登录"
                    }
                case .networkError(let message):
                    if isManual {
                        webError = message
                    }
                }
            }
        }
    }

    private func openInWeChat(link: String) {
        WeChatQuickJump.saveQRAndOpenScan(link: link) { message in
            showCopyFeedback(message)
        }
    }

    private func showCopyFeedback(_ message: String) {
        copyFeedback = message
        feedbackTask?.cancel()
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled {
                copyFeedback = nil
            }
        }
    }
}

// MARK: - Campus Visitor Login Sheet

struct VisitorLoginSheet: View {
    private enum LoginMode: String, CaseIterable, Identifiable {
        case qr
        case web

        var id: String { rawValue }

        var title: String {
            switch self {
            case .qr: return "微信扫码"
            case .web: return "网页登录"
            }
        }
    }

    @EnvironmentObject private var webVPNStore: WebVPNStore
    let client: CampusEntryClient
    @Environment(\.dismiss) private var dismiss

    @State private var mode: LoginMode = .qr
    @State private var route: CampusEntryRoute = .direct

    // QR Login State
    @State private var qrSession: VisitorQRLoginSession?
    @State private var isStartingQR = false
    @State private var isQRExpired = false
    @State private var qrError: String?
    @State private var copyFeedback: String?
    @State private var startQRTask: Task<Void, Never>?
    @State private var feedbackTask: Task<Void, Never>?

    // Web Login State
    @State private var webReloadSeq = 0
    @State private var webManualExtractSeq = 0
    @State private var isWebLoading = true
    @State private var webProgress: Double = 0
    @State private var webError: String?
    @State private var isSavingWebSession = false
    @State private var pendingAutoCookieHeader: String?
    @State private var saveWebTask: Task<Void, Never>?
    @State private var saveWebTaskToken = 0

    init(client: CampusEntryClient = CampusEntryClient()) {
        self.client = client
    }

    private var portalURL: URL {
        switch route {
        case .direct:
            return URL(string: "https://workflow.bucm.edu.cn/newservice/fe/site/m_portalHome")!
        case .webVPN:
            return WebVPNURLRewriter.proxyURL(
                host: WebVPNTargetHost.workflow.rawValue,
                path: "/newservice/fe/site/m_portalHome"
            )!
        }
    }

    private var webCookieDomain: String {
        route == .webVPN ? "webvpn.bucm.edu.cn" : "workflow.bucm.edu.cn"
    }

    private var webSeedCookies: [HTTPCookie] {
        guard route == .webVPN,
              let header = webVPNStore.webVPNSession?.cookieHeader else {
            return []
        }
        return WebLoginHostGuard.makeHTTPCookies(from: header, domain: "webvpn.bucm.edu.cn")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("登录方式", selection: $mode) {
                    ForEach(LoginMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 10)
                .padding(.bottom, 6)

                if webVPNStore.isWebVPNAuthenticated {
                    routeToggleBar
                }

                if mode == .qr {
                    qrModeContent
                } else {
                    webModeContent
                }
            }
            .navigationTitle("访客登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if mode == .qr {
                        Button("刷新") {
                            startVisitorQR(allowFallback: false)
                        }
                        .disabled(isStartingQR)
                    } else {
                        Button("刷新") {
                            webError = nil
                            isWebLoading = true
                            webProgress = 0
                            webReloadSeq += 1
                        }
                        .disabled(isSavingWebSession)
                    }
                }
                if mode == .web {
                    ToolbarItem(placement: .bottomBar) {
                        HStack {
                            Spacer()
                            Button {
                                webError = nil
                                webManualExtractSeq += 1
                            } label: {
                                HStack(spacing: 6) {
                                    if isSavingWebSession {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "checkmark.shield.fill")
                                    }
                                    Text("我已登录，读取会话")
                                        .font(.subheadline.weight(.semibold))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.accent)
                            .disabled(isSavingWebSession)
                            Spacer()
                        }
                    }
                }
            }
            .onAppear {
                if mode == .qr && qrSession == nil && !isStartingQR {
                    startVisitorQR(allowFallback: true)
                }
            }
            .onChange(of: mode) { newMode in
                if newMode == .qr {
                    saveWebTask?.cancel()
                    saveWebTask = nil
                    isSavingWebSession = false
                    pendingAutoCookieHeader = nil
                    if qrSession == nil && !isStartingQR {
                        startVisitorQR(allowFallback: true)
                    }
                } else {
                    cancelActiveQRSession()
                    pendingAutoCookieHeader = nil
                    webError = nil
                    isWebLoading = true
                    webProgress = 0
                }
            }
            .onChange(of: route) { newRoute in
                if mode == .qr {
                    if qrSession?.route != newRoute {
                        startVisitorQR(allowFallback: false)
                    }
                } else {
                    saveWebTask?.cancel()
                    saveWebTask = nil
                    isSavingWebSession = false
                    pendingAutoCookieHeader = nil
                    webError = nil
                    isWebLoading = true
                    webProgress = 0
                }
            }
            .onChange(of: webVPNStore.isWebVPNAuthenticated) { authenticated in
                if !authenticated && route == .webVPN {
                    route = .direct
                }
            }
            .task(id: qrSession?.id) {
                guard let session = qrSession, mode == .qr else { return }
                await pollVisitorQR(session: session)
            }
            .onDisappear {
                cancelActiveQRSession()
                saveWebTask?.cancel()
                saveWebTask = nil
                pendingAutoCookieHeader = nil
                feedbackTask?.cancel()
                feedbackTask = nil
            }
        }
    }

    private var routeToggleBar: some View {
        HStack(spacing: 8) {
            Text("访问通道")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("访问通道", selection: $route) {
                Text("直连").tag(CampusEntryRoute.direct)
                Text("WebVPN").tag(CampusEntryRoute.webVPN)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 180)
            Spacer(minLength: 0)
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var qrModeContent: some View {
        ScrollView {
            QRLoginCardView(
                qrURL: qrSession?.qrURL,
                expiresAt: qrSession?.expiresAt,
                isLoading: isStartingQR,
                isExpired: isQRExpired,
                tip: "点击一键存码并跳微信扫一扫，点「相册」选第一张即可授权",
                errorMessage: qrError,
                feedbackMessage: copyFeedback,
                primaryTitle: "一键存码并打开微信扫一扫",
                primaryIcon: "qrcode.viewfinder",
                primaryTint: AppTheme.wechatGreen,
                primaryRequiresActiveQR: true,
                onPrimary: {
                    guard let urlString = qrSession?.qrURL else { return }
                    openInWeChat(link: urlString)
                },
                secondaryTitle: "刷新二维码",
                secondaryIcon: "arrow.clockwise",
                secondaryRequiresActiveQR: false,
                onSecondary: {
                    startVisitorQR(allowFallback: false)
                }
            )
            .padding()
        }
    }

    private var webModeContent: some View {
        WebLoginContainerView(
            tip: "在页面中完成访客登录，成功后自动保存会话",
            errorMessage: webError,
            isLoading: isWebLoading,
            progress: webProgress,
            isSaving: isSavingWebSession,
            onRetry: {
                webError = nil
                isWebLoading = true
                webProgress = 0
                webReloadSeq += 1
            }
        ) {
            IsolatedPortalWebView(
                initialURL: portalURL,
                seedCookies: webSeedCookies,
                cookieDomain: webCookieDomain,
                reloadSeq: webReloadSeq,
                manualExtractSeq: webManualExtractSeq,
                isAuthenticatedURL: { Self.isVisitorPortalURL($0, route: route) },
                onLoadingChanged: { isWebLoading = $0 },
                onProgressChanged: { webProgress = $0 },
                onLoadError: { webError = $0 },
                onCookiesExtracted: { cookieHeader, isManual in
                    handleVisitorCookies(cookieHeader, isManual: isManual)
                }
            )
            .id(route)
        }
    }

    private static func isVisitorPortalURL(_ url: URL, route: CampusEntryRoute) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil else {
            return false
        }
        let path = url.path.lowercased()
        guard path.contains("/newservice/"),
              !path.contains("/login"),
              !path.contains("/cas/") else {
            return false
        }
        switch route {
        case .direct:
            return url.host?.lowercased() == WebVPNTargetHost.workflow.rawValue
        case .webVPN:
            return WebVPNClient.isAuthenticatedWebVPNURL(url)
        }
    }

    private func startVisitorQR(allowFallback: Bool) {
        cancelActiveQRSession()
        isStartingQR = true
        isQRExpired = false
        qrError = nil

        let activeRoute = route
        let vpnCookie = webVPNStore.webVPNSession?.cookieHeader
        let canFallback = allowFallback && activeRoute == .direct && webVPNStore.isWebVPNAuthenticated
        let entryClient = client

        startQRTask = Task { @MainActor in
            do {
                let session = try await entryClient.startVisitorQRLogin(
                    route: activeRoute,
                    webVPNCookie: activeRoute == .webVPN ? vpnCookie : nil
                )
                if Task.isCancelled || mode != .qr || route != activeRoute {
                    entryClient.cancelVisitorQRLogin(sessionId: session.sessionId)
                    return
                }
                qrSession = session
                isStartingQR = false
            } catch let error as CampusEntryError where canFallback && error.allowsRouteFallback {
                if Task.isCancelled { return }
                do {
                    let fallbackSession = try await entryClient.startVisitorQRLogin(
                        route: .webVPN,
                        webVPNCookie: vpnCookie
                    )
                    if Task.isCancelled || mode != .qr {
                        entryClient.cancelVisitorQRLogin(sessionId: fallbackSession.sessionId)
                        return
                    }
                    qrSession = fallbackSession
                    route = .webVPN
                    isStartingQR = false
                } catch {
                    if Task.isCancelled { return }
                    isStartingQR = false
                    qrError = error.localizedDescription
                }
            } catch {
                if Task.isCancelled { return }
                isStartingQR = false
                qrError = error.localizedDescription
            }
        }
    }

    private func pollVisitorQR(session: VisitorQRLoginSession) async {
        var authenticated = false
        var consecutiveErrors = 0
        let entryClient = client

        defer {
            if !authenticated {
                entryClient.cancelVisitorQRLogin(sessionId: session.sessionId)
            }
        }

        while !Task.isCancelled {
            if Date() >= session.expiresAt {
                isQRExpired = true
                return
            }

            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return
            }

            if Task.isCancelled { return }

            do {
                let result = try await entryClient.pollVisitorQRLogin(sessionId: session.sessionId)
                if Task.isCancelled { return }
                consecutiveErrors = 0
                qrError = nil

                switch result {
                case .pending:
                    if Date() >= session.expiresAt {
                        isQRExpired = true
                        return
                    }
                case .expired:
                    isQRExpired = true
                    return
                case .authenticated(let visitorSession):
                    authenticated = true
                    webVPNStore.saveVisitorSession(visitorSession)
                    dismiss()
                    return
                }
            } catch {
                if Task.isCancelled { return }
                consecutiveErrors += 1
                qrError = error.localizedDescription
                if consecutiveErrors >= 5 {
                    return
                }
            }
        }
    }

    private func cancelActiveQRSession() {
        startQRTask?.cancel()
        startQRTask = nil
        if let activeId = qrSession?.sessionId {
            client.cancelVisitorQRLogin(sessionId: activeId)
        }
        qrSession = nil
        isStartingQR = false
    }

    private func handleVisitorCookies(_ cookieHeader: String, isManual: Bool) {
        let normalized = WebVPNClient.normalizeCookieHeader(cookieHeader)
        guard !normalized.isEmpty else {
            if isManual {
                webError = "暂未检测到登录会话，请先完成登录"
            }
            return
        }
        if isSavingWebSession {
            if isManual {
                saveWebTask?.cancel()
                pendingAutoCookieHeader = nil
            } else {
                pendingAutoCookieHeader = normalized
                return
            }
        }

        isSavingWebSession = true
        if isManual {
            webError = nil
        }

        let activeRoute = route
        let entryClient = client

        saveWebTask?.cancel()
        saveWebTaskToken += 1
        let taskToken = saveWebTaskToken
        saveWebTask = Task { @MainActor in
            var didDismiss = false
            defer {
                if self.saveWebTaskToken == taskToken {
                    isSavingWebSession = false
                    if !didDismiss, !Task.isCancelled, let queued = pendingAutoCookieHeader {
                        pendingAutoCookieHeader = nil
                        if queued != normalized {
                            handleVisitorCookies(queued, isManual: false)
                        }
                    }
                }
            }
            do {
                let info = try await entryClient.fetchBaseInfo(route: activeRoute, cookieHeader: normalized)
                if Task.isCancelled { return }
                let department = try? await entryClient.fetchStartDepartment(route: activeRoute, cookieHeader: normalized)
                if Task.isCancelled { return }

                let trimmedName = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedDepartment = department?.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let session = CampusVisitorSession(
                    cookieHeader: normalized,
                    displayName: trimmedName.isEmpty ? nil : trimmedName,
                    departmentId: department?.id,
                    departmentName: (trimmedDepartment?.isEmpty == false) ? trimmedDepartment : nil,
                    viaWebVPN: activeRoute == .webVPN,
                    savedAt: Date()
                )
                webVPNStore.saveVisitorSession(session)
                didDismiss = true
                dismiss()
            } catch {
                if Task.isCancelled { return }
                if isManual {
                    webError = "暂未检测到有效访客登录，请先完成登录后再试"
                }
            }
        }
    }

    private func openInWeChat(link: String) {
        WeChatQuickJump.saveQRAndOpenScan(link: link) { message in
            showCopyFeedback(message)
        }
    }

    private func showCopyFeedback(_ message: String) {
        copyFeedback = message
        feedbackTask?.cancel()
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled {
                copyFeedback = nil
            }
        }
    }
}

// MARK: - Shared QR Login Card

private struct QRLoginCardView: View {
    let qrURL: String?
    let expiresAt: Date?
    let isLoading: Bool
    let isExpired: Bool
    let tip: String
    let errorMessage: String?
    let feedbackMessage: String?
    let primaryTitle: String
    let primaryIcon: String
    var primaryTint: Color = AppTheme.accent
    var primaryRequiresActiveQR: Bool = false
    let onPrimary: () -> Void
    let secondaryTitle: String
    let secondaryIcon: String
    var secondaryRequiresActiveQR: Bool = false
    let onSecondary: () -> Void
    var wechatTitle: String? = nil
    var onOpenWeChat: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 16) {
            if let errorMessage {
                NoticeBanner(message: errorMessage, isError: true)
            }

            if let feedbackMessage {
                NoticeBanner(message: feedbackMessage, isError: false)
            }

            qrBox

            if let expiresAt, qrURL != nil, !isLoading {
                QRCountdownBadge(expiresAt: expiresAt, isExpired: isExpired)
            }

            Text(tip)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)

            actionButtons
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
    }

    private var qrBox: some View {
        ZStack {
            if let qrURL, !qrURL.isEmpty {
                QRCodeImageView(content: qrURL, size: 210)
                    .opacity(isExpired ? 0.25 : 1.0)
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .frame(width: 242, height: 242)
            }

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在生成二维码…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if isExpired {
                VStack(spacing: 8) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.title)
                        .foregroundStyle(AppTheme.warning)
                    Text("二维码已过期")
                        .font(.subheadline.weight(.semibold))
                }
                .padding(14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private var hasActiveQR: Bool {
        guard let qrURL, !qrURL.isEmpty else { return false }
        return !isExpired
    }

    private var actionButtons: some View {
        VStack(spacing: 10) {
            Button(action: onPrimary) {
                PrimaryActionButtonLabel(title: primaryTitle, icon: primaryIcon, isLoading: isLoading && qrURL == nil)
            }
            .buttonStyle(.borderedProminent)
            .tint(primaryTint)
            .disabled(isLoading || (primaryRequiresActiveQR && !hasActiveQR))

            HStack(spacing: 10) {
                Button(action: onSecondary) {
                    Label(secondaryTitle, systemImage: secondaryIcon)
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.accent)
                .disabled(isLoading || (secondaryRequiresActiveQR && !hasActiveQR))

                if let wechatTitle, let onOpenWeChat {
                    Button(action: onOpenWeChat) {
                        Label(wechatTitle, systemImage: "message.fill")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.wechatGreen)
                    .disabled(isLoading || !hasActiveQR)
                }
            }
        }
    }
}

private struct QRCountdownBadge: View {
    let expiresAt: Date
    let isExpired: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let remaining = max(0, Int(ceil(expiresAt.timeIntervalSince(context.date))))
            let expired = isExpired || remaining <= 0
            HStack(spacing: 6) {
                Image(systemName: expired ? "exclamationmark.circle.fill" : "clock")
                    .font(.caption)
                    .foregroundStyle(expired ? AppTheme.warning : AppTheme.accent)
                Text(expired ? "二维码已过期，请刷新" : formatRemaining(remaining))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(expired ? AppTheme.warning : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                (expired ? AppTheme.warning : AppTheme.accent).opacity(0.12),
                in: Capsule()
            )
        }
    }

    private func formatRemaining(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let secs = seconds % 60
        if minutes > 0 {
            return String(format: "剩余 %d:%02d", minutes, secs)
        }
        return "剩余 \(secs) 秒"
    }
}

// MARK: - Shared Web Login Container

private struct WebLoginContainerView<Content: View>: View {
    let tip: String
    let errorMessage: String?
    let isLoading: Bool
    let progress: Double
    let isSaving: Bool
    let onRetry: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(AppTheme.accent)
                Text(tip)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)

            if let errorMessage {
                NoticeBanner(message: errorMessage, isError: true, actionTitle: "重试", action: onRetry)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }

            if isLoading {
                ProgressView(value: min(max(progress, 0.08), 1.0), total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(AppTheme.accent)
            }

            ZStack {
                content()

                if isSaving {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在验证并保存会话…")
                            .font(.subheadline.weight(.medium))
                    }
                    .padding(18)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }
}

// MARK: - Trusted Host Guard & Cookie Helpers

private enum WebLoginHostGuard {
    static let externalAppSchemes: Set<String> = ["weixin", "weixinulapi", "wxwork", "wxworkrdm"]

    private static let trustedOAuthHosts: Set<String> = [
        "open.weixin.qq.com",
        "open.work.weixin.qq.com",
        "login.work.weixin.qq.com",
        "work.weixin.qq.com",
        "login.wx.qq.com",
        "res.wx.qq.com",
        "mp.weixin.qq.com",
        "qyapi.weixin.qq.com",
        "wx.qq.com",
        "weixin.qq.com",
        "wwcdn.weixin.qq.com",
        "rescdn.qqmail.com"
    ]

    static func isTrustedHost(_ host: String) -> Bool {
        let normalized = host.lowercased()
        if WebVPNClient.isTrustedWebVPNLoginHost(normalized) {
            return true
        }
        return trustedOAuthHosts.contains(normalized)
    }

    static func makeHTTPCookies(from header: String, domain: String) -> [HTTPCookie] {
        let normalized = WebVPNClient.normalizeCookieHeader(header)
        guard !normalized.isEmpty else { return [] }
        return normalized.components(separatedBy: "; ").compactMap { part in
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            return HTTPCookie(properties: [
                .domain: domain,
                .path: "/",
                .name: String(pair[0]),
                .value: String(pair[1]),
                .secure: "TRUE"
            ])
        }
    }

    static func buildCookieHeader(from cookies: [HTTPCookie], matchingDomain targetDomain: String) -> String {
        let now = Date()
        let expected = targetDomain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let filtered = cookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let notExpired = cookie.expiresDate.map { $0 > now } ?? true
            return domain == expected && notExpired
        }.sorted { $0.path.count < $1.path.count }
        let raw = filtered.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return WebVPNClient.normalizeCookieHeader(raw)
    }
}

// MARK: - Isolated Non-Persistent Login WebView

private struct IsolatedPortalWebView: UIViewRepresentable {
    let initialURL: URL
    let seedCookies: [HTTPCookie]
    let cookieDomain: String
    let reloadSeq: Int
    let manualExtractSeq: Int
    let isAuthenticatedURL: (URL) -> Bool
    let onLoadingChanged: (Bool) -> Void
    let onProgressChanged: (Double) -> Void
    let onLoadError: (String?) -> Void
    let onCookiesExtracted: (String, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            initialURL: initialURL,
            seedCookies: seedCookies,
            cookieDomain: cookieDomain,
            isAuthenticatedURL: isAuthenticatedURL,
            onLoadingChanged: onLoadingChanged,
            onProgressChanged: onProgressChanged,
            onLoadError: onLoadError,
            onCookiesExtracted: onCookiesExtracted
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.lastReloadSeq = reloadSeq
        context.coordinator.lastManualExtractSeq = manualExtractSeq
        context.coordinator.observeProgress(of: webView)
        context.coordinator.startPolling(webView: webView)
        context.coordinator.loadInitialPage(in: webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isAuthenticatedURL = isAuthenticatedURL
        coordinator.onLoadingChanged = onLoadingChanged
        coordinator.onProgressChanged = onProgressChanged
        coordinator.onLoadError = onLoadError
        coordinator.onCookiesExtracted = onCookiesExtracted

        if coordinator.lastReloadSeq != reloadSeq {
            coordinator.lastReloadSeq = reloadSeq
            coordinator.resetAutoCapture()
            coordinator.loadInitialPage(in: uiView)
        }
        if coordinator.lastManualExtractSeq != manualExtractSeq {
            coordinator.lastManualExtractSeq = manualExtractSeq
            coordinator.extractCookies(from: uiView, isManual: true)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.dismantle()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let initialURL: URL
        let seedCookies: [HTTPCookie]
        let cookieDomain: String
        var isAuthenticatedURL: (URL) -> Bool
        var onLoadingChanged: (Bool) -> Void
        var onProgressChanged: (Double) -> Void
        var onLoadError: (String?) -> Void
        var onCookiesExtracted: (String, Bool) -> Void

        var lastReloadSeq = 0
        var lastManualExtractSeq = 0

        private var timer: Timer?
        private var progressObservation: NSKeyValueObservation?
        private var lastAutoCookieHeader: String?
        private var lastAutoCaptureURL: String?
        private var isDismantled = false

        init(
            initialURL: URL,
            seedCookies: [HTTPCookie],
            cookieDomain: String,
            isAuthenticatedURL: @escaping (URL) -> Bool,
            onLoadingChanged: @escaping (Bool) -> Void,
            onProgressChanged: @escaping (Double) -> Void,
            onLoadError: @escaping (String?) -> Void,
            onCookiesExtracted: @escaping (String, Bool) -> Void
        ) {
            self.initialURL = initialURL
            self.seedCookies = seedCookies
            self.cookieDomain = cookieDomain
            self.isAuthenticatedURL = isAuthenticatedURL
            self.onLoadingChanged = onLoadingChanged
            self.onProgressChanged = onProgressChanged
            self.onLoadError = onLoadError
            self.onCookiesExtracted = onCookiesExtracted
        }

        deinit {
            dismantle()
        }

        func resetAutoCapture() {
            lastAutoCookieHeader = nil
            lastAutoCaptureURL = nil
        }

        func loadInitialPage(in webView: WKWebView) {
            guard !seedCookies.isEmpty else {
                webView.load(URLRequest(url: initialURL))
                return
            }
            let store = webView.configuration.websiteDataStore.httpCookieStore
            let group = DispatchGroup()
            for cookie in seedCookies {
                group.enter()
                store.setCookie(cookie) {
                    group.leave()
                }
            }
            group.notify(queue: .main) { [weak self, weak webView] in
                guard let self, let webView, !self.isDismantled else { return }
                webView.load(URLRequest(url: self.initialURL))
            }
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
            let t = Timer(timeInterval: 1.5, repeats: true) { [weak self, weak webView] _ in
                guard let self, let webView, !self.isDismantled else { return }
                self.checkAutoCapture(in: webView)
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func dismantle() {
            isDismantled = true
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

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            checkAutoCapture(in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onLoadError(nil)
                self.onLoadingChanged(false)
                self.onProgressChanged(1.0)
            }
            checkAutoCapture(in: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !isDismantled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isDismantled else { return }
                self.onLoadError(nil)
                self.onLoadingChanged(true)
                self.onProgressChanged(0)
            }
            if webView.url != nil {
                webView.reload()
            } else {
                loadInitialPage(in: webView)
            }
        }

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

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard let url = navigationAction.request.url else { return nil }
            let scheme = url.scheme?.lowercased() ?? ""
            if WebLoginHostGuard.externalAppSchemes.contains(scheme) {
                openExternalApp(url)
                return nil
            }
            if scheme == "https",
               url.user == nil,
               url.password == nil,
               let host = url.host,
               WebLoginHostGuard.isTrustedHost(host),
               navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == false {
                webView.load(navigationAction.request)
            }
            return nil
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
            if scheme == "about" {
                decisionHandler(.allow)
                return
            }
            if WebLoginHostGuard.externalAppSchemes.contains(scheme) {
                openExternalApp(url)
                decisionHandler(.cancel)
                return
            }
            if scheme == "https",
               url.user == nil,
               url.password == nil,
               let host = url.host,
               WebLoginHostGuard.isTrustedHost(host) {
                decisionHandler(.allow)
                return
            }
            if navigationAction.targetFrame?.isMainFrame != false {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isDismantled else { return }
                    self.onLoadingChanged(false)
                    self.onLoadError("已拦截非信任页面跳转")
                }
            }
            decisionHandler(.cancel)
        }

        private func openExternalApp(_ url: URL) {
            UIApplication.shared.open(url) { [weak self] success in
                if !success {
                    DispatchQueue.main.async {
                        guard let self, !self.isDismantled else { return }
                        self.onLoadError("无法打开微信或企业微信，请改用扫码登录")
                    }
                }
            }
        }

        private func checkAutoCapture(in webView: WKWebView) {
            guard !isDismantled,
                  let url = webView.url,
                  isAuthenticatedURL(url) else {
                return
            }
            extractCookies(from: webView, isManual: false)
        }

        func extractCookies(from webView: WKWebView, isManual: Bool) {
            let currentURL = webView.url?.absoluteString ?? ""
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.isDismantled else { return }
                let header = WebLoginHostGuard.buildCookieHeader(from: cookies, matchingDomain: self.cookieDomain)
                if isManual {
                    DispatchQueue.main.async {
                        guard !self.isDismantled else { return }
                        self.onCookiesExtracted(header, true)
                    }
                    return
                }
                guard !header.isEmpty,
                      header != self.lastAutoCookieHeader || currentURL != self.lastAutoCaptureURL else { return }
                self.lastAutoCookieHeader = header
                self.lastAutoCaptureURL = currentURL
                DispatchQueue.main.async {
                    guard !self.isDismantled else { return }
                    self.onCookiesExtracted(header, false)
                }
            }
        }
    }
}

// MARK: - Library CAS SSO Login Sheet

struct LibraryLoginSheet: View {
    @EnvironmentObject private var webVPNStore: WebVPNStore
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var isLoading = true
    @State private var progress: Double = 0
    @State private var loadError: String?
    @State private var isVerifying = false
    @State private var reloadSeq = 0
    @State private var manualExtractSeq = 0
    @State private var didComplete = false
    @State private var pendingAutoCookieHeader: String?
    @State private var verifyTask: Task<Void, Never>?
    @State private var verifyTaskToken = 0

    private var libraryEntryURL: URL {
        WebVPNURLRewriter.targetBaseURL(for: .library, viaWebVPN: true)
    }

    private var seedCookies: [HTTPCookie] {
        guard let header = webVPNStore.webVPNSession?.cookieHeader else { return [] }
        return WebLoginHostGuard.makeHTTPCookies(from: header, domain: "webvpn.bucm.edu.cn")
    }

    var body: some View {
        NavigationStack {
            WebLoginContainerView(
                tip: "进入图书馆页面完成统一身份认证后，将自动返回并加载平面图",
                errorMessage: loadError,
                isLoading: isLoading,
                progress: progress,
                isSaving: isVerifying,
                onRetry: {
                    loadError = nil
                    isLoading = true
                    progress = 0
                    reloadSeq += 1
                }
            ) {
                IsolatedPortalWebView(
                    initialURL: libraryEntryURL,
                    seedCookies: seedCookies,
                    cookieDomain: "webvpn.bucm.edu.cn",
                    reloadSeq: reloadSeq,
                    manualExtractSeq: manualExtractSeq,
                    isAuthenticatedURL: { url in
                        WebVPNClient.isAuthenticatedWebVPNURL(url)
                            && url.path.contains(WebVPNURLRewriter.encryptHost(WebVPNTargetHost.library.rawValue))
                    },
                    onLoadingChanged: { isLoading = $0 },
                    onProgressChanged: { progress = $0 },
                    onLoadError: { loadError = $0 },
                    onCookiesExtracted: { cookieHeader, isManual in
                        verifyAndComplete(cookieHeader: cookieHeader, isManual: isManual)
                    }
                )
            }
            .navigationTitle("授权登录图书馆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        loadError = nil
                        manualExtractSeq += 1
                    } label: {
                        Label("我已登录，继续", systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(isVerifying)
                }
            }
            .task {
                // Poll quietly every 2s because Wengine binds `ic-cookie` server-side after CAS SSO completes.
                while !Task.isCancelled && !didComplete {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, !didComplete, !isVerifying,
                          let cookie = webVPNStore.webVPNSession?.cookieHeader, !cookie.isEmpty else { continue }
                    if let result = try? await libraryStore.client.fetchUserInfo(cookieHeader: cookie) {
                        guard !Task.isCancelled, !didComplete else { return }
                        didComplete = true
                        verifyTask?.cancel()
                        libraryStore.markLibraryAuthenticated(user: result.user)
                        dismiss()
                        return
                    }
                }
            }
            .onDisappear {
                verifyTask?.cancel()
                verifyTask = nil
                pendingAutoCookieHeader = nil
            }
        }
    }

    private func verifyAndComplete(cookieHeader: String, isManual: Bool) {
        guard !didComplete else { return }
        let merged = WebVPNClient.normalizeCookieHeader(
            "\(webVPNStore.webVPNSession?.cookieHeader ?? ""); \(cookieHeader)"
        )
        guard !merged.isEmpty else {
            if isManual {
                loadError = "未读取到校园会话，请先在下方网页完成登录后重试"
            }
            return
        }
        if isVerifying {
            if isManual {
                verifyTask?.cancel()
                pendingAutoCookieHeader = nil
            } else {
                pendingAutoCookieHeader = merged
                return
            }
        }
        isVerifying = true
        loadError = nil
        verifyTask?.cancel()
        verifyTaskToken += 1
        let taskToken = verifyTaskToken
        verifyTask = Task { @MainActor in
            defer {
                if self.verifyTaskToken == taskToken {
                    isVerifying = false
                    if !didComplete, !Task.isCancelled, let queued = pendingAutoCookieHeader {
                        pendingAutoCookieHeader = nil
                        if queued != merged {
                            verifyAndComplete(cookieHeader: queued, isManual: false)
                        }
                    }
                }
            }
            do {
                let result = try await libraryStore.client.fetchUserInfo(cookieHeader: merged)
                guard !Task.isCancelled, !didComplete else { return }
                if webVPNStore.webVPNSession != nil {
                    webVPNStore.updateWebVPNCookieIfRefreshed(merged)
                } else {
                    webVPNStore.saveWebVPNSession(WebVPNSession(cookieHeader: merged))
                }
                didComplete = true
                libraryStore.markLibraryAuthenticated(user: result.user)
                dismiss()
            } catch {
                guard !Task.isCancelled, !didComplete else { return }
                if isManual {
                    loadError = "图书馆尚未完成认证，请在下方网页完成统一身份登录后再点击继续"
                }
            }
        }
    }
}

import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var authStore: AppAuthStore
    @EnvironmentObject private var store: BookingStore
    @EnvironmentObject private var webVPNStore: WebVPNStore
    @EnvironmentObject private var campusEntryStore: CampusEntryStore
    @Binding var loginSlot: AccountSlot?
    @Binding var showWebVPNLogin: Bool
    @Binding var showVisitorLogin: Bool

    private enum Field: Hashable {
        case relayURL
        case relaySecret
    }

    @State private var verifyingSlots: Set<AccountSlot> = []
    @State private var pendingLogoutSlot: AccountSlot?
    @State private var showWebVPNLogoutConfirm = false
    @State private var showVisitorLogoutConfirm = false
    @State private var editMode: EditMode = .inactive
    @State private var isTestingRelay = false
    @State private var relayTestResult: (message: String, isError: Bool)?
    @State private var relayTestTask: Task<Void, Never>?
    @State private var relayTestSeq = 0
    @State private var casUsername = ""
    @State private var casPassword = ""
    @FocusState private var focusedField: Field?

    init(
        loginSlot: Binding<AccountSlot?>,
        showWebVPNLogin: Binding<Bool>,
        showVisitorLogin: Binding<Bool>
    ) {
        self._loginSlot = loginSlot
        self._showWebVPNLogin = showWebVPNLogin
        self._showVisitorLogin = showVisitorLogin
    }

    var body: some View {
        NavigationStack {
            List {
                if !webVPNStore.statusMessage.isEmpty || !store.statusMessage.isEmpty {
                    Section {
                        if !webVPNStore.statusMessage.isEmpty {
                            NoticeBanner(
                                message: webVPNStore.statusMessage,
                                isError: webVPNStore.isError
                            )
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        }
                        if !store.statusMessage.isEmpty {
                            NoticeBanner(
                                message: store.statusMessage,
                                isError: store.isError
                            )
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        }
                    }
                }

                webVPNSection
                casAutoLoginSection
                visitorSessionSection
                accountsSection
                backgroundKeepAliveSection
                paymentRelaySection
                defaultPreferencesSection
                SettingsLANLogSection()
                appAuthSection
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("设置")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        focusedField = nil
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .alert(
                "确认退出账号？",
                isPresented: Binding(
                    get: { pendingLogoutSlot != nil },
                    set: { isPresented in
                        if !isPresented {
                            pendingLogoutSlot = nil
                        }
                    }
                ),
                presenting: pendingLogoutSlot
            ) { slot in
                Button("退出", role: .destructive) {
                    store.logout(slot: slot)
                    pendingLogoutSlot = nil
                }
                Button("取消", role: .cancel) {
                    pendingLogoutSlot = nil
                }
            } message: { slot in
                let hasActive = store.account(for: slot).map { store.hasActivePlan(forAccountId: $0.id) } ?? false
                Text(
                    hasActive
                        ? "账号 \(slot.rawValue) 存在待执行计划，退出后相关计划将无法提交。"
                        : "退出后需重新登录账号 \(slot.rawValue)。"
                )
            }
            .alert("确认退出 WebVPN？", isPresented: $showWebVPNLogoutConfirm) {
                Button("退出", role: .destructive) {
                    webVPNStore.logoutWebVPN()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("退出后将无法访问图书馆预约及需 WebVPN 的校内服务。")
            }
            .alert("确认退出访客会话？", isPresented: $showVisitorLogoutConfirm) {
                Button("退出", role: .destructive) {
                    webVPNStore.logoutVisitor()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("退出后入校直连提交需重新扫码登录，已保存的入校档案不受影响。")
            }
            .onDisappear {
                focusedField = nil
                if editMode.isEditing {
                    editMode = .inactive
                }
            }
        }
    }

    private var appAuthSection: some View {
        Section("应用访问") {
            if let session = authStore.session {
                LabeledContent("当前账号", value: session.username)
            }
            Button("退出登录", role: .destructive) {
                Task { @MainActor in
                    await authStore.logout()
                }
            }
        }
    }

    private var webVPNSection: some View {
        SettingsWebVPNSection(
            session: webVPNStore.webVPNSession,
            isAuthenticated: webVPNStore.isWebVPNAuthenticated,
            isRefreshing: webVPNStore.isRefreshing,
            onLogin: { showWebVPNLogin = true },
            onVerify: {
                Task { @MainActor in
                    _ = await webVPNStore.verifyWebVPNSession()
                }
            },
            onLogout: { showWebVPNLogoutConfirm = true }
        )
    }

    private var casAutoLoginSection: some View {
        Section {
            TextField("CAS 学号 / 工号", text: $casUsername)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("统一身份认证密码", text: $casPassword)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                if webVPNStore.saveCASAutoLoginCredential(username: casUsername, password: casPassword) {
                    casPassword = ""
                }
            } label: {
                Label(webVPNStore.casAutoLoginUsername == nil ? "保存并开启自动重登" : "更新自动重登凭据", systemImage: "key.fill")
            }
            .disabled(casUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || casPassword.isEmpty)
            if let saved = webVPNStore.casAutoLoginUsername {
                HStack {
                    Text("已保存：\(saved)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Button("移除", role: .destructive) {
                        webVPNStore.clearCASAutoLoginCredential()
                        casPassword = ""
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
        } header: {
            Text("CAS 自动重登（免扫码）")
        } footer: {
            Text("凭据仅加密保存在本机钥匙串。wengine_vpn_ticket、CAS TGC、eai-sess 或班车 sid 到达绝对过期时间后，优先用扫码登录时保存的 CAS TGC 静默重登；TGC 本身过期时，再用这里的统一身份认证账号密码自动获取新 TGC。密码不会写入日志或明文文件。")
        }
        .onAppear {
            if casUsername.isEmpty, let saved = webVPNStore.casAutoLoginUsername {
                casUsername = saved
            }
        }
    }

    private var visitorSessionSection: some View {
        SettingsVisitorSessionSection(
            session: webVPNStore.visitorSession,
            isAuthenticated: webVPNStore.isVisitorAuthenticated,
            savedProfileCount: campusEntryStore.profiles.count,
            onLogin: { showVisitorLogin = true },
            onLogout: { showVisitorLogoutConfirm = true }
        )
    }

    private var accountsSection: some View {
        Section("班车账号管理") {
            ForEach(AccountSlot.allCases) { slot in
                let acc = store.account(for: slot)
                let isVerifying = verifyingSlots.contains(slot)

                HStack(spacing: 12) {
                    SlotAvatar(slot: slot, active: acc != nil)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("账号 \(slot.rawValue)")
                            .font(.subheadline.weight(.semibold))
                        if let acc {
                            Text("\(acc.displayName) · \(acc.userNo)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("未登录")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 8)

                    if acc != nil {
                        Button {
                            verifyAccount(slot: slot)
                        } label: {
                            Group {
                                if isVerifying {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("验证")
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                AppTheme.accent.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                            )
                        }
                        .buttonStyle(.borderless)
                        .disabled(isVerifying)

                        Button(role: .destructive) {
                            pendingLogoutSlot = slot
                        } label: {
                            Text("退出")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.danger)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    AppTheme.danger.opacity(0.16),
                                    in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                                )
                        }
                        .buttonStyle(.borderless)
                        .disabled(isVerifying)
                    } else {
                        Button {
                            loginSlot = slot
                        } label: {
                            Text("登录")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    AppTheme.accent,
                                    in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                                )
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var backgroundKeepAliveSection: some View {
        Section {
            Toggle("后台保活", isOn: $store.backgroundKeepAliveEnabled)
                .tint(AppTheme.accent)

            HStack {
                Text("当前状态")
                Spacer()
                keepAliveStatusBadge
            }
        } header: {
            Text("后台运行")
        } footer: {
            Text("有待执行计划时自动开启，锁屏或切换应用仍会准点执行班车预约与 00:00 图书馆抢座。")
        }
    }

    @ViewBuilder
    private var keepAliveStatusBadge: some View {
        if store.isBackgroundKeepAliveRunning {
            StatusBadge(text: "运行中", tone: .success)
        } else if store.isKeepingAwake {
            StatusBadge(text: "前台常亮", tone: .warning)
        } else {
            StatusBadge(text: "待机", tone: .neutral)
        }
    }

    private var paymentRelaySection: some View {
        Section {
            TextField("中转地址（https://...）", text: $store.paymentRelayURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .focused($focusedField, equals: .relayURL)
                .submitLabel(.next)
                .onSubmit {
                    focusedField = .relaySecret
                }
                .onChange(of: store.paymentRelayURL) { _ in
                    invalidateRelayTest()
                }

            SecureField("访问密钥", text: $store.paymentRelaySecret)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .relaySecret)
                .submitLabel(.done)
                .onSubmit {
                    focusedField = nil
                }
                .onChange(of: store.paymentRelaySecret) { _ in
                    invalidateRelayTest()
                }

            Button {
                testRelayConnection()
            } label: {
                PrimaryActionButtonLabel(
                    title: isTestingRelay ? "正在测试…" : "测试连接",
                    icon: "network",
                    isLoading: isTestingRelay
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .disabled(isTestingRelay)

            if let relayTestResult {
                NoticeBanner(message: relayTestResult.message, isError: relayTestResult.isError)
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            }
        } header: {
            Text("支付中转")
        } footer: {
            Text("配置后可生成公网链接发给他人微信付款；留空则仅本机可用。")
        }
    }

    private var defaultPreferencesSection: some View {
        Section {
            ForEach(store.defaultSeatPreferences) { pref in
                let rank = (store.defaultSeatPreferences.firstIndex(of: pref) ?? 0) + 1
                HStack(spacing: 10) {
                    Text("\(rank)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 20, height: 20)
                        .background(
                            AppTheme.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                        )
                    Text(pref.label)
                        .font(.subheadline)
                    Spacer()
                    if !editMode.isEditing {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .onMove { indices, newOffset in
                store.defaultSeatPreferences.move(fromOffsets: indices, toOffset: newOffset)
            }
            .deleteDisabled(true)

            Button("恢复默认顺序") {
                store.resetDefaultSeatPreferences()
                store.setNotice("已恢复默认选座偏好")
            }
            .tint(AppTheme.accent)
        } header: {
            HStack {
                Text("班车默认选座偏好")
                Spacer()
                Button(editMode.isEditing ? "完成" : "排序") {
                    withAnimation {
                        editMode = editMode.isEditing ? .inactive : .active
                    }
                }
                .font(.caption.weight(.semibold))
                .textCase(nil)
            }
        }
    }

    @MainActor
    private func verifyAccount(slot: AccountSlot) {
        guard !verifyingSlots.contains(slot) else { return }
        verifyingSlots.insert(slot)
        Task { @MainActor in
            defer { verifyingSlots.remove(slot) }
            do {
                let verified = try await store.verifyAccountSession(slot: slot)
                guard !Task.isCancelled else { return }
                store.setNotice("账号 \(slot.rawValue)（\(verified.displayName)）验证有效")
            } catch {
                guard !Task.isCancelled else { return }
                store.setNotice("账号 \(slot.rawValue) 验证失败：\(error.localizedDescription)", error: true)
            }
        }
    }

    @MainActor
    private func invalidateRelayTest() {
        relayTestTask?.cancel()
        relayTestTask = nil
        relayTestSeq += 1
        isTestingRelay = false
        relayTestResult = nil
    }

    @MainActor
    private func testRelayConnection() {
        guard !isTestingRelay else { return }
        focusedField = nil
        relayTestTask?.cancel()
        relayTestSeq += 1
        let currentSeq = relayTestSeq
        isTestingRelay = true
        relayTestResult = nil
        relayTestTask = Task { @MainActor in
            defer {
                if currentSeq == relayTestSeq {
                    isTestingRelay = false
                    relayTestTask = nil
                }
            }
            do {
                let message = try await store.testPaymentRelay()
                guard currentSeq == relayTestSeq, !Task.isCancelled else { return }
                relayTestResult = (message, false)
            } catch {
                guard currentSeq == relayTestSeq, !Task.isCancelled else { return }
                relayTestResult = (error.localizedDescription, true)
            }
        }
    }
}

private struct SettingsWebVPNSection: View {
    let session: WebVPNSession?
    let isAuthenticated: Bool
    let isRefreshing: Bool
    let onLogin: () -> Void
    let onVerify: () -> Void
    let onLogout: () -> Void

    private var accountTitle: String {
        if let display = nonEmpty(session?.displayName), let user = nonEmpty(session?.username), display != user {
            return "\(display) · \(user)"
        }
        return nonEmpty(session?.displayName) ?? nonEmpty(session?.username) ?? (isAuthenticated ? "已登录校园账号" : "未登录")
    }

    private var statusDetail: String {
        guard isAuthenticated else { return "登录后可使用图书馆预约与校内服务" }
        if let refreshedAt = session?.lastRefreshedAt {
            return "上次验证：\(BeijingTime.formatDateTime(refreshedAt))"
        }
        return "会话已保存"
    }

    var body: some View {
        Section("校园 WebVPN（图书馆与校内服务）") {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title3)
                    .foregroundStyle(isAuthenticated ? AppTheme.success : Color.secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (isAuthenticated ? AppTheme.success : Color.secondary).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(accountTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(statusDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                StatusBadge(
                    text: isAuthenticated ? "已登录" : "未登录",
                    tone: isAuthenticated ? .success : .neutral
                )
            }
            .padding(.vertical, 2)

            HStack(spacing: 8) {
                Button(action: onLogin) {
                    Text("登录 WebVPN")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isAuthenticated ? AppTheme.accent : Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            isAuthenticated ? AppTheme.accent.opacity(0.16) : AppTheme.accent,
                            in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                        )
                }
                .buttonStyle(.borderless)
                .disabled(isRefreshing)

                if isAuthenticated {
                    Button(action: onVerify) {
                        Group {
                            if isRefreshing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("验证会话")
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            AppTheme.accent.opacity(0.16),
                            in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                        )
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRefreshing)

                    Spacer(minLength: 0)

                    Button(role: .destructive, action: onLogout) {
                        Text("退出")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                AppTheme.danger.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                            )
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRefreshing)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

private struct SettingsVisitorSessionSection: View {
    let session: CampusVisitorSession?
    let isAuthenticated: Bool
    let savedProfileCount: Int
    let onLogin: () -> Void
    let onLogout: () -> Void

    private var titleText: String {
        if let name = session?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return isAuthenticated ? "已登录访客会话" : "未登录"
    }

    private var subtitleText: String {
        if isAuthenticated {
            let routeText = session?.viaWebVPN == true ? "WebVPN 通道" : "直连通道"
            if savedProfileCount > 0 {
                return "\(routeText) · 已保存 \(savedProfileCount) 份入校档案"
            }
            return routeText
        }
        if savedProfileCount > 0 {
            return "已保存 \(savedProfileCount) 份入校档案，扫码登录后可直连提交"
        }
        return "微信扫码登录后支持直连预约入校"
    }

    var body: some View {
        Section("入校访客会话") {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .font(.title3)
                    .foregroundStyle(isAuthenticated ? AppTheme.wechatGreen : Color.secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (isAuthenticated ? AppTheme.wechatGreen : Color.secondary).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                StatusBadge(
                    text: isAuthenticated ? "已登录" : "未登录",
                    tone: isAuthenticated ? .success : .neutral
                )
            }
            .padding(.vertical, 2)

            HStack(spacing: 8) {
                Button(action: onLogin) {
                    Text("访客登录")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isAuthenticated ? AppTheme.accent : Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            isAuthenticated ? AppTheme.accent.opacity(0.16) : AppTheme.accent,
                            in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                        )
                }
                .buttonStyle(.borderless)

                if isAuthenticated {
                    Spacer(minLength: 0)

                    Button(role: .destructive, action: onLogout) {
                        Text("退出")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                AppTheme.danger.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                            )
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.vertical, 2)
        }
    }
}

private struct SettingsLANLogSection: View {
    @ObservedObject private var logStore = DebugLogStore.shared
    @ObservedObject private var server = LANLogServer.shared
    @State private var copied = false

    var body: some View {
        Section("局域网日志") {
            Toggle("自动记录详细日志", isOn: $logStore.isEnabled)
                .tint(AppTheme.accent)

            if logStore.isEnabled {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(server.lanURL.isEmpty ? "正在启动服务..." : server.lanURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(server.isRunning ? AppTheme.accent : .secondary)
                            .lineLimit(1)
                        Text("已记录 \(logStore.entryCount) 条")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    if !server.lanURL.isEmpty {
                        Button(copied ? "已复制" : "复制地址") {
                            UIPasteboard.general.string = server.lanURL
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copied = false
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                }

                HStack(spacing: 12) {
                    Button("复制全部日志") {
                        UIPasteboard.general.string = logStore.plainText()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)

                    Spacer(minLength: 0)

                    Button("清空日志", role: .destructive) {
                        logStore.clear()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
        }
    }
}

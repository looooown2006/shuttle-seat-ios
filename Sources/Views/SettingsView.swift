import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var loginSlot: AccountSlot?

    private enum Field: Hashable {
        case relayURL
        case relaySecret
    }

    @State private var verifyingSlots: Set<AccountSlot> = []
    @State private var pendingLogoutSlot: AccountSlot?
    @State private var isTestingRelay = false
    @State private var relayTestResult: (message: String, isError: Bool)?
    @State private var relayTestTask: Task<Void, Never>?
    @State private var relayTestSeq = 0
    @FocusState private var focusedField: Field?

    var body: some View {
        NavigationStack {
            List {
                if !store.statusMessage.isEmpty {
                    Section {
                        NoticeBanner(message: store.statusMessage, isError: store.isError)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                accountsSection
                backgroundKeepAliveSection
                paymentRelaySection
                defaultPreferencesSection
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
            .onDisappear {
                focusedField = nil
            }
        }
    }

    private var accountsSection: some View {
        Section("账号管理") {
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
            Text("有待执行计划时自动开启，锁屏或切换应用仍会准点提交。")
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
        Section("默认选座偏好") {
            Text(store.defaultSeatPreferences.map(\.label).joined(separator: " / "))
                .font(.footnote)
                .foregroundStyle(.secondary)

            Button("恢复默认顺序") {
                store.resetDefaultSeatPreferences()
                store.setNotice("已恢复默认选座偏好")
            }
            .tint(AppTheme.accent)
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

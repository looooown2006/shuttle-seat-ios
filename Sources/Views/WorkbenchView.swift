import SwiftUI

struct WorkbenchView: View {
    @EnvironmentObject private var store: BookingStore
    @EnvironmentObject private var webVPNStore: WebVPNStore
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var campusEntryStore: CampusEntryStore

    @Binding var selectedTab: AppTab
    @Binding var showWebVPNLogin: Bool
    @Binding var showVisitorLogin: Bool
    @Binding var showCampusEntry: Bool

    private var payableShuttleOrderCount: Int {
        store.tasks.reduce(0) { $0 + $1.activePayableOrderCount() }
    }

    private var activeLibraryReservationCount: Int {
        libraryStore.myReservations.filter(\.isActive).count
    }

    private var totalActivePlans: Int {
        store.activePlanCount + libraryStore.activePlanCount
    }

    private var totalPendingCount: Int {
        totalActivePlans + payableShuttleOrderCount
    }

    private var isCheckingAllServices: Bool {
        store.isCheckingServices || webVPNStore.isProbingServices
    }

    private var latestCheckedAt: Date? {
        switch (store.serviceHealth.checkedAt, webVPNStore.lastHealthCheckAt) {
        case let (lhs?, rhs?): return max(lhs, rhs)
        case let (lhs?, nil): return lhs
        case let (nil, rhs?): return rhs
        case (nil, nil): return nil
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if store.isKeepingAwake {
                    Section {
                        KeepAliveBanner(isBackgroundRunning: store.isBackgroundKeepAliveRunning)
                    }
                }

                if !campusEntryStore.statusMessage.isEmpty {
                    Section {
                        NoticeBanner(
                            message: campusEntryStore.statusMessage,
                            isError: campusEntryStore.isError
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                campusEntryHeroSection
                quickEntriesSection
                serviceMonitorSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("北中医工作台")
            .onAppear {
                runInitialHealthCheckIfNeeded()
            }
        }
    }

    // MARK: - Section 1: Campus Entry Hero

    private var campusEntryHeroSection: some View {
        Section {
            WorkbenchCampusEntryHeroCard(
                profile: campusEntryStore.defaultProfile,
                statusBadge: campusEntryHeroBadge,
                subtitle: campusEntryHeroSubtitle,
                isSubmitting: campusEntryStore.isSubmitting,
                onSubmitNow: handleQuickCampusEntry,
                onOpenProfiles: { showCampusEntry = true }
            )
            .listRowInsets(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
        } header: {
            Text("一键预约入校")
        }
    }

    private var campusEntryHeroBadge: (text: String, tone: StatusTone) {
        if campusEntryStore.isSubmitting {
            return ("提交中", .accent)
        }
        if let profile = campusEntryStore.defaultProfile,
           campusEntryStore.hasSubmittedToday(profileId: profile.id, campuses: profile.campuses) {
            return ("今日已提交", .success)
        }
        let todayCount = campusEntryStore.todaySuccessfulRecords().count
        if todayCount > 0 {
            return ("今日已约 \(todayCount) 次", .success)
        }
        if campusEntryStore.defaultProfile == nil {
            return ("待配置", .warning)
        }
        if !webVPNStore.isVisitorAuthenticated && !webVPNStore.isWebVPNAuthenticated {
            return ("待登录", .warning)
        }
        return ("可立即预约", .accent)
    }

    private var campusEntryHeroSubtitle: String {
        guard let profile = campusEntryStore.defaultProfile else {
            return "添加常用入校资料后即可一键预约"
        }
        let title = profile.label.isEmpty
            ? (profile.name.isEmpty ? "默认档案" : profile.name)
            : profile.label
        let channel: String
        if webVPNStore.isVisitorAuthenticated {
            channel = "访客会话已就绪"
        } else if webVPNStore.isWebVPNAuthenticated {
            channel = "WebVPN 已就绪"
        } else {
            channel = "需登录访客或 WebVPN"
        }
        return "\(title) · \(CampusLocation.formattedSummary(profile.campuses)) · \(channel)"
    }

    private func handleQuickCampusEntry() {
        guard campusEntryStore.defaultProfile != nil else {
            showCampusEntry = true
            return
        }
        guard webVPNStore.isVisitorAuthenticated || webVPNStore.isWebVPNAuthenticated else {
            campusEntryStore.setNotice("请先登录访客账号或校园 WebVPN", error: true)
            showVisitorLogin = true
            return
        }
        Task {
            _ = await campusEntryStore.submitEntry()
        }
    }

    // MARK: - Section 2: Quick Entries & Today's Activity

    private var quickEntriesSection: some View {
        Section("快捷入口与今日动态") {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ],
                spacing: 10
            ) {
                WorkbenchMetricCard(
                    title: "班车预约",
                    icon: "bus.fill",
                    tint: AppTheme.slotA,
                    value: shuttleCardValue,
                    detail: shuttleCardDetail,
                    badge: shuttleCardBadge
                ) {
                    selectedTab = payableShuttleOrderCount > 0 ? .plansAndOrders : .booking
                }

                WorkbenchMetricCard(
                    title: "图书馆",
                    icon: "books.vertical.fill",
                    tint: AppTheme.accent,
                    value: libraryCardValue,
                    detail: libraryCardDetail,
                    badge: libraryCardBadge
                ) {
                    selectedTab = .library
                }

                WorkbenchMetricCard(
                    title: "计划与订单",
                    icon: "list.bullet.rectangle",
                    tint: AppTheme.warning,
                    value: "\(totalPendingCount) 项",
                    detail: totalPendingCount > 0 ? "含待执行计划与待付款" : "当前无待办事项",
                    badge: totalPendingCount > 0 ? ("进行中", .accent) : ("空闲", .neutral)
                ) {
                    selectedTab = .plansAndOrders
                }

                WorkbenchMetricCard(
                    title: "校园 WebVPN",
                    icon: "lock.shield.fill",
                    tint: webVPNStore.isWebVPNAuthenticated ? AppTheme.success : AppTheme.warning,
                    value: webVPNCardValue,
                    detail: webVPNCardDetail,
                    badge: webVPNStore.isWebVPNAuthenticated ? ("已连接", .success) : ("去登录", .warning)
                ) {
                    if webVPNStore.isWebVPNAuthenticated {
                        selectedTab = .settings
                    } else {
                        showWebVPNLogin = true
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            .listRowBackground(Color.clear)
        }
    }

    private var shuttleCardValue: String {
        if payableShuttleOrderCount > 0 {
            return "待付 \(payableShuttleOrderCount) 单"
        }
        if store.activePlanCount > 0 {
            return "计划 \(store.activePlanCount) 个"
        }
        return store.accounts.isEmpty ? "未登录" : "已登录 \(store.accounts.count) 号"
    }

    private var shuttleCardDetail: String {
        if payableShuttleOrderCount > 0 {
            return "点击前往完成支付"
        }
        if store.activePlanCount > 0 {
            return "待执行班车预约计划"
        }
        return "单/双账号选座预约"
    }

    private var shuttleCardBadge: (String, StatusTone) {
        if payableShuttleOrderCount > 0 {
            return ("待付款", .warning)
        }
        if store.activePlanCount > 0 {
            return ("监控中", .accent)
        }
        return store.accounts.isEmpty ? ("待登录", .neutral) : ("就绪", .success)
    }

    private var libraryCardValue: String {
        if libraryStore.activePlanCount > 0 {
            return "0点计划 \(libraryStore.activePlanCount)"
        }
        if activeLibraryReservationCount > 0 {
            return "预约中 \(activeLibraryReservationCount)"
        }
        return webVPNStore.isWebVPNAuthenticated ? "查看空位" : "需 WebVPN"
    }

    private var libraryCardDetail: String {
        if libraryStore.activePlanCount > 0 && activeLibraryReservationCount > 0 {
            return "当前有效预约 \(activeLibraryReservationCount) 条"
        }
        if libraryStore.activePlanCount > 0 {
            return "次日 00:00 自动抢座"
        }
        if activeLibraryReservationCount > 0 {
            return "可随时签到或取消"
        }
        return "平面图选座与研讨间"
    }

    private var libraryCardBadge: (String, StatusTone) {
        if libraryStore.activePlanCount > 0 {
            return ("待抢座", .accent)
        }
        if activeLibraryReservationCount > 0 {
            return ("已预约", .success)
        }
        return webVPNStore.isWebVPNAuthenticated ? ("可用", .neutral) : ("待登录", .warning)
    }

    private var webVPNCardValue: String {
        guard webVPNStore.isWebVPNAuthenticated else { return "未登录" }
        if let name = webVPNStore.webVPNSession?.displayName, !name.isEmpty {
            return name
        }
        if let user = webVPNStore.webVPNSession?.username, !user.isEmpty {
            return user
        }
        return "已登录"
    }

    private var webVPNCardDetail: String {
        webVPNStore.isWebVPNAuthenticated
            ? "图书馆与办事大厅可用"
            : "登录后畅用校内服务"
    }

    // MARK: - Section 3: Unified Campus Service Monitor

    private var serviceMonitorSection: some View {
        Section {
            HStack(spacing: 10) {
                Label("校园服务监控", systemImage: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                StatusBadge(text: overallHealthBadge.text, tone: overallHealthBadge.tone)
                Spacer(minLength: 0)
                Button {
                    Task { @MainActor in
                        await runAllHealthChecks()
                    }
                } label: {
                    if isCheckingAllServices {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("全部检测")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(AppTheme.accent)
                .disabled(isCheckingAllServices)
            }

            WorkbenchProbeRow(title: "WebVPN", icon: "lock.shield", state: webVPNStore.webVPNHealth)
            WorkbenchProbeRow(title: "班车官方", icon: "bus", state: store.serviceHealth.official)
            WorkbenchProbeRow(title: "图书馆系统", icon: "books.vertical", state: webVPNStore.libraryHealth)
            WorkbenchProbeRow(title: "办事大厅入校", icon: "building.columns", state: webVPNStore.workflowHealth)
            WorkbenchProbeRow(title: "支付中转", icon: "arrow.triangle.2.circlepath", state: store.serviceHealth.relay)

            WorkbenchStatusRow(
                title: "后台熄屏保活",
                icon: "bolt.shield",
                badgeText: keepAliveBadge.text,
                tone: keepAliveBadge.tone
            )

            WorkbenchStatusRow(
                title: "定时调度",
                icon: "clock.badge.checkmark",
                badgeText: schedulerBadge.text,
                tone: schedulerBadge.tone
            )
        } footer: {
            if let checkedAt = latestCheckedAt {
                Text("上次检测：\(BeijingTime.formatDateTime(checkedAt))")
            }
        }
    }

    private var overallHealthBadge: (text: String, tone: StatusTone) {
        if isCheckingAllServices {
            return ("检测中", .accent)
        }
        let states: [ServiceHealthSnapshot.ProbeState] = [
            webVPNStore.webVPNHealth,
            store.serviceHealth.official,
            webVPNStore.libraryHealth,
            webVPNStore.workflowHealth,
            store.serviceHealth.relay
        ]
        if states.contains(where: { if case .failed = $0 { return true }; return false }) {
            return ("存在异常", .danger)
        }
        if states.allSatisfy({ $0 == .idle }) {
            return ("待检测", .neutral)
        }
        if states.contains(where: { if case .warning = $0 { return true }; return false }) {
            return ("部分待登录", .warning)
        }
        return ("运行正常", .success)
    }

    private var keepAliveBadge: (text: String, tone: StatusTone) {
        if store.isBackgroundKeepAliveRunning {
            return ("运行中", .success)
        }
        if store.isKeepingAwake {
            return ("前台常亮", .warning)
        }
        if store.backgroundKeepAliveEnabled {
            return ("待机就绪", .neutral)
        }
        return ("已关闭", .warning)
    }

    private var schedulerBadge: (text: String, tone: StatusTone) {
        if totalActivePlans > 0 {
            return ("监控中 · \(totalActivePlans) 个", .success)
        }
        return ("待机", .neutral)
    }

    private func runInitialHealthCheckIfNeeded() {
        let needsShuttle = store.serviceHealth.checkedAt == nil && !store.isCheckingServices
        let needsCampus = webVPNStore.lastHealthCheckAt == nil && !webVPNStore.isProbingServices
        guard needsShuttle || needsCampus else { return }
        Task { @MainActor in
            if needsShuttle && needsCampus {
                await runAllHealthChecks()
            } else if needsShuttle {
                await store.runServiceHealthCheck()
            } else {
                await webVPNStore.runWorkbenchHealthCheck()
            }
        }
    }

    private func runAllHealthChecks() async {
        async let shuttle: Void = store.runServiceHealthCheck()
        async let campus: Void = webVPNStore.runWorkbenchHealthCheck()
        _ = await (shuttle, campus)
    }
}

// MARK: - Subviews

private struct WorkbenchCampusEntryHeroCard: View {
    let profile: CampusEntryProfile?
    let statusBadge: (text: String, tone: StatusTone)
    let subtitle: String
    let isSubmitting: Bool
    let onSubmitNow: () -> Void
    let onOpenProfiles: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "person.badge.shield.checkmark.fill")
                    .font(.title2)
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 36, height: 36)
                    .background(AppTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(profile.map { "\(CampusLocation.formattedSummary($0.campuses))入校" } ?? "预约今日入校")
                            .font(.headline)
                        Spacer(minLength: 4)
                        StatusBadge(text: statusBadge.text, tone: statusBadge.tone)
                    }
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            HStack(spacing: 10) {
                Button(action: onSubmitNow) {
                    PrimaryActionButtonLabel(
                        title: "立即预约入校",
                        icon: "checkmark.seal.fill",
                        isLoading: isSubmitting
                    )
                    .foregroundStyle(.white)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 12)
                    .background(
                        AppTheme.accent,
                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)

                Button(action: onOpenProfiles) {
                    HStack(spacing: 5) {
                        Image(systemName: "person.text.rectangle")
                        Text("档案与快捷指令")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(AppTheme.accent)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 10)
                    .background(
                        AppTheme.accent.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct WorkbenchMetricCard: View {
    let title: String
    let icon: String
    let tint: Color
    let value: String
    let detail: String
    let badge: (String, StatusTone)
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tint)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    StatusBadge(text: badge.0, tone: badge.1)
                }

                Text(value)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct WorkbenchProbeRow: View {
    let title: String
    let icon: String
    let state: ServiceHealthSnapshot.ProbeState

    var body: some View {
        let badge = AppTheme.probeBadge(state)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.footnote)
                Spacer(minLength: 8)
                StatusBadge(text: badge.0, tone: badge.1)
            }
            if case .failed(let message) = state {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.danger)
                    .padding(.leading, 26)
            }
        }
    }
}

private struct WorkbenchStatusRow: View {
    let title: String
    let icon: String
    let badgeText: String
    let tone: StatusTone

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(title)
                .font(.footnote)
            Spacer(minLength: 8)
            StatusBadge(text: badgeText, tone: tone)
        }
    }
}

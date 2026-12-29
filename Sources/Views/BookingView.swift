import SwiftUI

struct BookingView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var selectedTab: AppTab
    @Binding var loginSlot: AccountSlot?

    @State private var bookingMode: BookingMode = .single
    @State private var seatMode: SeatSelectionMode = .auto
    @State private var seatTargetSlot: AccountSlot = .A
    @State private var selectedAccountAId: String = ""
    @State private var selectedAccountBId: String = ""
    @State private var date: Date = Date()

    @State private var startSites: [String] = []
    @State private var departureTimes: [String] = []
    @State private var roadSites: [String] = []
    @State private var selectedStartSite: String = ""
    @State private var selectedDepartTime: String = ""
    @State private var selectedRoadSite: String = ""
    @State private var routes: [RouteShift] = []
    @State private var selectedRouteId: String = ""

    @State private var seats: [SeatInfo] = []
    @State private var manualSeatA: SeatInfo?
    @State private var manualSeatB: SeatInfo?

    @State private var routeLoadingCount = 0
    @State private var seatLoadingCount = 0
    @State private var isSavingPlan = false
    @State private var editMode: EditMode = .inactive
    @State private var hasAutoLoadedRoutes = false
    @State private var saveFeedback: String = ""
    @State private var saveFeedbackIsError = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var alertShowGoToPlans = false
    @State private var showSaveAlert = false
    @State private var lastLoadedStartSite = ""
    @State private var lastLoadedDepartTime = ""
    @State private var lastLoadedRoadSite = ""
    @State private var routeRequestSeq = 0
    @State private var seatRequestSeq = 0

    private var isLoadingRoutes: Bool { routeLoadingCount > 0 }
    private var isLoadingSeats: Bool { seatLoadingCount > 0 }
    private var isLoading: Bool { isLoadingRoutes || isLoadingSeats || isSavingPlan }

    private var safeAccountABinding: Binding<String> {
        Binding(
            get: {
                store.accounts.contains(where: { $0.id == selectedAccountAId })
                    ? selectedAccountAId
                    : (store.account(for: .A)?.id ?? store.accounts.first?.id ?? "")
            },
            set: { selectedAccountAId = $0 }
        )
    }

    private var safeAccountBBinding: Binding<String> {
        Binding(
            get: {
                store.accounts.contains(where: { $0.id == selectedAccountBId && $0.id != selectedAccountAId })
                    ? selectedAccountBId
                    : ""
            },
            set: { selectedAccountBId = $0 }
        )
    }

    private var dateString: String {
        BeijingTime.todayString(now: date)
    }

    private var selectedRoute: RouteShift? {
        routes.first { $0.id == selectedRouteId }
    }

    private static var beijingCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = BeijingTime.timeZone
        return cal
    }

    private var missingAccountSlot: AccountSlot {
        store.account(for: .A) == nil ? .A : .B
    }

    /// True only when the official window is currently known to be open. If the
    /// local clock has passed the calculated opening time but the last official
    /// response still says "waiting", keep using the scheduled (early-grab) path
    /// so it polls and submits as soon as the gateway really reports OPEN.
    private var shouldSubmitImmediately: Bool {
        guard let route = selectedRoute else { return false }
        return !route.bookingWindowNotOpen
            && !route.bookingWindowClosed
            && route.canBook
            && route.shiftEnableBookToday
            && !route.shiftExpired
            && !route.shiftBookedUp
    }

    private var selectedRouteCanAttemptBooking: Bool {
        guard let route = selectedRoute else { return false }
        guard !route.shiftExpired, !route.shiftBookedUp, !route.bookingWindowClosed else { return false }
        // While the official side says "not released yet", allow saving an
        // early-grab plan even if the route row currently reports disabled.
        if route.bookingWindowNotOpen { return true }
        return route.canBook && route.shiftEnableBookToday
    }

    private var dualAccountReadinessWarning: String? {
        guard bookingMode == .dual else { return nil }
        if store.accounts.count < 2 {
            return "双账号预约需登录 2 个不同账号，请先登录账号 \(missingAccountSlot.rawValue)。"
        }
        if selectedAccountBId.isEmpty || selectedAccountBId == selectedAccountAId {
            return "请选择协同账号 B。"
        }
        if let accA = store.accounts.first(where: { $0.id == selectedAccountAId }),
           let accB = store.accounts.first(where: { $0.id == selectedAccountBId }),
           accA.userNo == accB.userNo {
            return "账号 A 与账号 B 为同一账号，请更换其中一个。"
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            List {
                if store.isKeepingAwake {
                    Section {
                        KeepAliveBanner(isBackgroundRunning: store.isBackgroundKeepAliveRunning)
                    }
                }

                ServiceMonitorSection()

                if store.accounts.isEmpty {
                    loginPromptSection
                }

                routeAndAccountSection
                seatStrategySection
            }
            .navigationTitle("班车预约")
            .toolbar {
                if seatMode == .auto {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(editMode.isEditing ? "完成" : "编辑") {
                            withAnimation {
                                editMode = editMode.isEditing ? .inactive : .active
                            }
                        }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .onAppear {
                syncAccountSelection()
                triggerInitialRouteLoadIfNeeded()
            }
            .onDisappear {
                if editMode.isEditing {
                    editMode = .inactive
                }
            }
            .onChange(of: store.accounts) { accounts in
                syncAccountSelection()
                if accounts.isEmpty {
                    routeRequestSeq += 1
                    seatRequestSeq += 1
                    startSites = []
                    departureTimes = []
                    roadSites = []
                    selectedStartSite = ""
                    selectedDepartTime = ""
                    selectedRoadSite = ""
                    lastLoadedStartSite = ""
                    lastLoadedDepartTime = ""
                    lastLoadedRoadSite = ""
                    routes = []
                    selectedRouteId = ""
                    seats = []
                    manualSeatA = nil
                    manualSeatB = nil
                    hasAutoLoadedRoutes = false
                    saveFeedback = ""
                } else {
                    triggerInitialRouteLoadIfNeeded()
                }
            }
            .alert(alertTitle, isPresented: $showSaveAlert) {
                if alertShowGoToPlans {
                    Button("查看计划与订单") {
                        selectedTab = .plansAndOrders
                    }
                }
                Button("知道了", role: .cancel) {}
            } message: {
                Text(alertMessage)
            }
        }
    }

    private var loginPromptSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(AppTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("尚未登录账号")
                        .font(.subheadline.weight(.semibold))
                    Text("登录后可查询班次并保存预约计划")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("去登录") {
                    loginSlot = .A
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
            }
            .padding(.vertical, 4)
        }
    }

    private var routeAndAccountSection: some View {
        Section("班次与账号") {
            Picker("预约模式", selection: $bookingMode) {
                ForEach(BookingMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: bookingMode) { newMode in
                saveFeedback = ""
                if newMode == .dual {
                    syncAccountSelection()
                } else {
                    seatTargetSlot = .A
                    manualSeatB = nil
                }
            }

            DatePicker("乘车日期", selection: $date, displayedComponents: .date)
                .environment(\.calendar, Self.beijingCalendar)
                .environment(\.timeZone, BeijingTime.timeZone)
                .onChange(of: date) { _ in
                    syncAccountSelection()
                    routeRequestSeq += 1
                    seatRequestSeq += 1
                    lastLoadedRoadSite = ""
                    selectedRoadSite = ""
                    routes = []
                    selectedRouteId = ""
                    seats = []
                    manualSeatA = nil
                    manualSeatB = nil
                    saveFeedback = ""
                    if !selectedAccountAId.isEmpty {
                        scheduleRouteRefresh()
                    }
                }

            accountPickersContent
            routeFilterPickersContent
        }
    }

    @ViewBuilder
    private var accountPickersContent: some View {
        if !store.accounts.isEmpty {
            Picker("账号 A", selection: safeAccountABinding) {
                ForEach(store.accounts) { acc in
                    Text("账号 \(acc.slot.rawValue) · \(acc.displayName)").tag(acc.id)
                }
            }
            .onChange(of: selectedAccountAId) { newValue in
                saveFeedback = ""
                if selectedAccountBId == newValue {
                    selectedAccountBId = store.accounts.first(where: { $0.id != newValue })?.id ?? ""
                    if bookingMode == .dual {
                        let prevA = manualSeatA
                        manualSeatA = manualSeatB
                        manualSeatB = prevA
                    }
                }
                if routes.isEmpty && !newValue.isEmpty {
                    triggerInitialRouteLoadIfNeeded()
                }
            }

            if bookingMode == .dual {
                Picker("账号 B", selection: safeAccountBBinding) {
                    Text("请选择账号 B").tag("")
                    ForEach(store.accounts.filter { $0.id != selectedAccountAId }) { acc in
                        Text("账号 \(acc.slot.rawValue) · \(acc.displayName)").tag(acc.id)
                    }
                }

                if let warning = dualAccountReadinessWarning {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                        Text(warning)
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                        Spacer(minLength: 0)
                        if store.accounts.count < 2 {
                            Button("登录 \(missingAccountSlot.rawValue)") {
                                loginSlot = missingAccountSlot
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                        } else {
                            Button("去设置") {
                                selectedTab = .settings
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var routeFilterPickersContent: some View {
        Button {
            scheduleRouteRefresh()
        } label: {
            HStack {
                Label("刷新班次", systemImage: "arrow.clockwise")
                Spacer()
                if isLoadingRoutes {
                    ProgressView()
                }
            }
        }
        .disabled(isLoadingRoutes || isSavingPlan || store.accounts.isEmpty)

        if !startSites.isEmpty {
            Picker("起点", selection: $selectedStartSite) {
                ForEach(startSites, id: \.self) { Text($0).tag($0) }
            }
            .onChange(of: selectedStartSite) { newValue in
                guard newValue != lastLoadedStartSite else { return }
                lastLoadedStartSite = newValue
                lastLoadedRoadSite = ""
                selectedRoadSite = ""
                clearDisplayedRoutesAndSeats()
                scheduleRouteRefresh()
            }
        }

        if !departureTimes.isEmpty {
            Picker("发车时间", selection: $selectedDepartTime) {
                ForEach(departureTimes, id: \.self) { Text($0).tag($0) }
            }
            .onChange(of: selectedDepartTime) { newValue in
                guard newValue != lastLoadedDepartTime else { return }
                lastLoadedDepartTime = newValue
                lastLoadedRoadSite = ""
                selectedRoadSite = ""
                clearDisplayedRoutesAndSeats()
                scheduleRouteRefresh()
            }
        }

        if !roadSites.isEmpty {
            Picker("途经/终点", selection: $selectedRoadSite) {
                Text("全部").tag("")
                ForEach(roadSites, id: \.self) { Text($0).tag($0) }
            }
            .onChange(of: selectedRoadSite) { newValue in
                guard newValue != lastLoadedRoadSite else { return }
                lastLoadedRoadSite = newValue
                clearDisplayedRoutesAndSeats()
                scheduleRouteRefresh()
            }
        }

        if !routes.isEmpty {
            Picker("班次", selection: $selectedRouteId) {
                ForEach(routes) { route in
                    Text("\(route.label) · \(route.depart) · \(route.statusText)").tag(route.id)
                }
            }

            if let route = selectedRoute {
                HStack(spacing: 8) {
                    Text("余座 \(route.availableCount)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let openAt = route.officialOpenAt {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("开放时间 \(BeijingTime.formatDateTime(openAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        Color.clear
            .frame(height: 0)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .onChange(of: selectedRouteId) { newRouteId in
                seatRequestSeq += 1
                seats = []
                manualSeatA = nil
                manualSeatB = nil
                saveFeedback = ""
                if seatMode == .manual && !newRouteId.isEmpty {
                    scheduleSeatRefresh()
                }
            }
    }

    private var seatStrategySection: some View {
        Section("选座方式") {
            Picker("选座方式", selection: $seatMode) {
                ForEach(SeatSelectionMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: seatMode) { newMode in
                saveFeedback = ""
                if newMode != .auto && editMode.isEditing {
                    editMode = .inactive
                }
                if newMode == .manual && selectedRoute != nil && seats.isEmpty {
                    scheduleSeatRefresh()
                }
            }

            if seatMode == .auto {
                autoSeatContent
            } else {
                manualSeatContent
            }

            if let route = selectedRoute {
                Group {
                    if !selectedRouteCanAttemptBooking {
                        Text("当前班次不可预约：\(route.statusText)")
                            .foregroundStyle(AppTheme.warning)
                    } else if shouldSubmitImmediately {
                        Text("官方当前已开放预约，点击后立即提交；支付仍需在「计划与订单」中手动完成。")
                    } else {
                        Text("提前抢票：发车前约 \(Int(ShuttleBookingTiming.earlyGrabLeadTime / 60)) 分钟开始尝试，官方一显示开放就立即提交选座；早于官方开放时间也会持续重试。")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                let startMode: BookingStartMode = shouldSubmitImmediately ? .immediate : .scheduled
                Task { @MainActor in await savePlan(startMode: startMode) }
            } label: {
                PrimaryActionButtonLabel(
                    title: isSavingPlan
                        ? (shouldSubmitImmediately ? "正在预约…" : "正在保存…")
                        : (shouldSubmitImmediately ? "立即预约" : "提前抢票（开放时自动提交）"),
                    icon: shouldSubmitImmediately ? "bolt.fill" : "alarm.fill",
                    isLoading: isSavingPlan
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .disabled(isLoading || selectedRoute == nil || !selectedRouteCanAttemptBooking)

            if !saveFeedback.isEmpty {
                NoticeBanner(
                    message: saveFeedback,
                    isError: saveFeedbackIsError,
                    actionTitle: saveFeedbackIsError ? nil : "去查看",
                    action: saveFeedbackIsError ? nil : { selectedTab = .plansAndOrders }
                )
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            } else if !store.statusMessage.isEmpty {
                NoticeBanner(
                    message: store.statusMessage,
                    isError: store.isError
                )
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            }
        }
    }

    @ViewBuilder
    private var autoSeatContent: some View {
        Text("按顺序优先选座，点右上角「编辑」可拖动排序")
            .font(.caption)
            .foregroundStyle(.secondary)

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
    }

    @ViewBuilder
    private var manualSeatContent: some View {
        Button {
            scheduleSeatRefresh()
        } label: {
            HStack {
                Label("刷新座位", systemImage: "arrow.clockwise")
                Spacer()
                if isLoadingSeats {
                    ProgressView()
                }
            }
        }
        .disabled(isLoading || selectedRoute == nil)

        if bookingMode == .dual {
            Picker("选座账号", selection: $seatTargetSlot) {
                Text("账号 A：\(manualSeatA?.label ?? "未选")").tag(AccountSlot.A)
                Text("账号 B：\(manualSeatB?.label ?? "未选")").tag(AccountSlot.B)
            }
            .pickerStyle(.segmented)
        }

        if selectedRoute == nil {
            EmptyStateRow(
                icon: "bus",
                title: "请先选择班次",
                subtitle: "选定班次后自动加载实时座位"
            )
        } else if !seats.isEmpty {
            SeatMapGrid(
                seats: seats,
                seatA: manualSeatA,
                seatB: manualSeatB,
                activeTarget: bookingMode == .dual ? seatTargetSlot : .A,
                onTap: { seat in
                    guard seat.available else { return }
                    saveFeedback = ""
                    if bookingMode == .dual && seatTargetSlot == .B {
                        if manualSeatA?.seq == seat.seq { return }
                        manualSeatB = manualSeatB?.seq == seat.seq ? nil : seat
                    } else {
                        if bookingMode == .dual && manualSeatB?.seq == seat.seq { return }
                        manualSeatA = manualSeatA?.seq == seat.seq ? nil : seat
                    }
                }
            )

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    SlotAvatar(slot: .A, active: manualSeatA != nil)
                    Text(manualSeatA?.label ?? "未选")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(manualSeatA == nil ? .secondary : .primary)
                }
                if bookingMode == .dual {
                    HStack(spacing: 6) {
                        SlotAvatar(slot: .B, active: manualSeatB != nil)
                        Text(manualSeatB?.label ?? "未选")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(manualSeatB == nil ? .secondary : .primary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            Text("若预选座位被占，将自动按默认偏好顺序退阶选座并提示")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else if isLoadingSeats {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在加载座位…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
        } else {
            EmptyStateRow(
                icon: "square.grid.2x2",
                title: "暂无座位数据",
                subtitle: "点击「刷新座位」重新获取"
            )
        }
    }

    @MainActor
    private func clearDisplayedRoutesAndSeats() {
        seatRequestSeq += 1
        routes = []
        selectedRouteId = ""
        seats = []
        manualSeatA = nil
        manualSeatB = nil
        saveFeedback = ""
    }

    @MainActor
    private func triggerInitialRouteLoadIfNeeded() {
        guard !hasAutoLoadedRoutes, !store.accounts.isEmpty, routes.isEmpty, !selectedAccountAId.isEmpty else {
            return
        }
        hasAutoLoadedRoutes = true
        scheduleRouteRefresh()
    }

    @MainActor
    private func scheduleRouteRefresh() {
        routeRequestSeq += 1
        let currentSeq = routeRequestSeq
        seatRequestSeq += 1
        Task { @MainActor in await refreshRoutes(seq: currentSeq) }
    }

    @MainActor
    private func scheduleSeatRefresh() {
        seatRequestSeq += 1
        let currentSeq = seatRequestSeq
        Task { @MainActor in await refreshSeats(seq: currentSeq) }
    }

    @MainActor
    private func syncAccountSelection() {
        if !store.accounts.contains(where: { $0.id == selectedAccountAId }) {
            selectedAccountAId = store.account(for: .A)?.id ?? store.accounts.first?.id ?? ""
        }
        if !store.accounts.contains(where: { $0.id == selectedAccountBId && $0.id != selectedAccountAId }) {
            selectedAccountBId = store.account(for: .B)?.id ?? store.accounts.first(where: { $0.id != selectedAccountAId })?.id ?? ""
        }
        if selectedAccountBId == selectedAccountAId {
            selectedAccountBId = store.accounts.first(where: { $0.id != selectedAccountAId })?.id ?? ""
        }
    }

    @MainActor
    private func refreshRoutes(seq currentSeq: Int) async {
        syncAccountSelection()
        guard let session = store.session(for: selectedAccountAId) else {
            store.setNotice("请先登录账号", error: true)
            return
        }
        routeLoadingCount += 1
        defer { routeLoadingCount = max(0, routeLoadingCount - 1) }

        let targetDate = dateString
        let targetStartSite = selectedStartSite.isEmpty ? nil : selectedStartSite
        let targetDepartTime = selectedDepartTime.isEmpty ? nil : selectedDepartTime
        let targetRoadSite = selectedRoadSite.isEmpty ? nil : selectedRoadSite

        do {
            let vpnCookie = store.activeWebVPNCookie
            let res = try await store.client.fetchRoutes(
                session: session,
                date: targetDate,
                startSite: targetStartSite,
                departTime: targetDepartTime,
                roadSite: targetRoadSite,
                viaWebVPN: vpnCookie != nil,
                webVPNCookieHeader: vpnCookie,
                onWebVPNCookiesRefreshed: { merged in
                    Task { @MainActor in store.updateWebVPNCookieIfRefreshed(merged) }
                },
                onOfficialCookiesRefreshed: { merged in
                    Task { @MainActor in store.saveOfficialCookieIfRefreshed(accountId: selectedAccountAId, newCookieHeader: merged, expectedCookie: session.cookie) }
                }
            )
            guard currentSeq == routeRequestSeq else { return }
            let previousRouteId = selectedRouteId
            let nextRouteId = res.routes.contains(where: { $0.id == previousRouteId })
                ? previousRouteId
                : (res.routes.first?.id ?? "")

            lastLoadedStartSite = res.selectedStartSite
            lastLoadedDepartTime = res.selectedDepartureTime
            lastLoadedRoadSite = res.selectedRoadSite
            startSites = res.startSites
            departureTimes = res.departureTimes
            roadSites = res.roadSites
            selectedStartSite = res.selectedStartSite
            selectedDepartTime = res.selectedDepartureTime
            selectedRoadSite = res.selectedRoadSite
            routes = res.routes
            selectedRouteId = nextRouteId
            seatRequestSeq += 1
            seats = []
            manualSeatA = nil
            manualSeatB = nil
            saveFeedback = ""
            store.setNotice("已加载 \(res.routes.count) 个班次")

            if seatMode == .manual && !nextRouteId.isEmpty && nextRouteId == previousRouteId {
                scheduleSeatRefresh()
            }
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            if currentSeq == routeRequestSeq {
                if routes.isEmpty {
                    hasAutoLoadedRoutes = false
                }
                store.setNotice(error.localizedDescription, error: true)
            }
        }
    }

    @MainActor
    private func refreshSeats(seq currentSeq: Int) async {
        syncAccountSelection()
        guard let route = selectedRoute, let session = store.session(for: selectedAccountAId) else { return }
        seatLoadingCount += 1
        defer { seatLoadingCount = max(0, seatLoadingCount - 1) }

        do {
            let vpnCookie = store.activeWebVPNCookie
            let loaded = try await store.client.fetchSeats(
                session: session,
                vehicleId: route.vehicleId,
                shiftId: route.shiftId,
                shiftDirection: route.shiftDirection,
                date: route.date,
                startSiteId: route.startSiteId,
                endSiteId: route.endSiteId,
                viaWebVPN: vpnCookie != nil,
                webVPNCookieHeader: vpnCookie,
                onWebVPNCookiesRefreshed: { merged in
                    Task { @MainActor in store.updateWebVPNCookieIfRefreshed(merged) }
                },
                onOfficialCookiesRefreshed: { merged in
                    Task { @MainActor in store.saveOfficialCookieIfRefreshed(accountId: selectedAccountAId, newCookieHeader: merged, expectedCookie: session.cookie) }
                }
            )
            guard currentSeq == seatRequestSeq else { return }
            seats = loaded
            if let seatA = manualSeatA, let updatedA = loaded.first(where: { $0.seq == seatA.seq && $0.available }) {
                manualSeatA = updatedA
            } else {
                manualSeatA = nil
            }
            if let seatB = manualSeatB,
               seatB.seq != manualSeatA?.seq,
               let updatedB = loaded.first(where: { $0.seq == seatB.seq && $0.available }) {
                manualSeatB = updatedB
            } else {
                manualSeatB = nil
            }
            saveFeedback = ""
            store.setNotice("已加载 \(seats.count) 个实时座位")
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            if currentSeq == seatRequestSeq {
                saveFeedback = error.localizedDescription
                saveFeedbackIsError = true
                store.setNotice(error.localizedDescription, error: true)
            }
        }
    }

    @MainActor
    private func savePlan(startMode: BookingStartMode) async {
        guard !isSavingPlan else { return }
        syncAccountSelection()
        guard let route = selectedRoute else {
            saveFeedback = "请先刷新并选择班次"
            saveFeedbackIsError = true
            return
        }
        isSavingPlan = true
        saveFeedback = ""
        defer {
            isSavingPlan = false
        }

        do {
            try await store.createPlan(
                mode: bookingMode,
                seatMode: seatMode,
                seatPreferences: store.defaultSeatPreferences,
                accountAId: selectedAccountAId,
                accountBId: bookingMode == .dual ? selectedAccountBId : nil,
                route: route,
                manualSeatA: manualSeatA,
                manualSeatB: manualSeatB,
                startMode: startMode
            )
            let isNoticeError = store.isError
            let fallbackMessage = startMode == .immediate ? "预约已提交" : "提前抢票计划已保存"
            let msg = store.statusMessage.isEmpty ? fallbackMessage : store.statusMessage
            saveFeedback = msg
            saveFeedbackIsError = isNoticeError
            alertTitle = startMode == .immediate ? "预约结果" : (isNoticeError ? "预约状态提示" : "提前抢票计划已保存")
            alertMessage = msg
            alertShowGoToPlans = true
            showSaveAlert = true
        } catch {
            let msg = error.localizedDescription
            saveFeedback = msg
            saveFeedbackIsError = true
            store.setNotice(msg, error: true)
            alertTitle = startMode == .immediate ? "无法立即预约" : "无法保存提前抢票计划"
            alertMessage = msg
            alertShowGoToPlans = msg.contains("已有待执行计划") || msg.contains("结果未知")
            showSaveAlert = true
        }
    }
}

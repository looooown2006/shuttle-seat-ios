import SwiftUI

enum AppTab: Hashable {
    case booking
    case plansAndOrders
    case settings
}

struct ContentView: View {
    @EnvironmentObject private var store: BookingStore
    @State private var selectedTab: AppTab = .booking
    @State private var loginSlot: AccountSlot?
    @State private var paymentSheetItem: PaymentSheetPayload?
    @State private var editablePreferences: [SeatPreference] = SeatPreference.defaultOrder

    private var pendingBadgeCount: Int {
        let activePlans = store.plans.filter { $0.status == .scheduled || $0.status == .running }.count
        let unpaidOrders = store.tasks.flatMap(\.orders).filter { $0.status == .success && $0.hasPayment }.count
        return activePlans + unpaidOrders
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            BookingView(
                selectedTab: $selectedTab,
                loginSlot: $loginSlot,
                editablePreferences: $editablePreferences
            )
            .tabItem {
                Label("预约", systemImage: "bus.fill")
            }
            .tag(AppTab.booking)

            PlansAndOrdersView(paymentSheetItem: $paymentSheetItem)
                .tabItem {
                    Label("计划与订单", systemImage: "list.bullet.rectangle")
                }
                .badge(pendingBadgeCount > 0 ? pendingBadgeCount : 0)
                .tag(AppTab.plansAndOrders)

            SettingsView(
                loginSlot: $loginSlot,
                editablePreferences: $editablePreferences
            )
            .tabItem {
                Label("设置", systemImage: "gearshape.fill")
            }
            .tag(AppTab.settings)
        }
        .sheet(item: $loginSlot) { slot in
            WebLoginSheet(slot: slot) { session in
                Task {
                    do {
                        _ = try await store.saveLogin(slot: slot, session: session)
                    } catch {
                        store.setNotice(error.localizedDescription, error: true)
                    }
                }
            }
        }
        .sheet(item: $paymentSheetItem) { item in
            PaymentWebSheet(order: item.order, handoff: item.handoff)
        }
    }
}

struct PaymentSheetPayload: Identifiable {
    let id: String
    let order: OrderRecord
    let handoff: PaymentHandoffData
}

// MARK: - Tab 1: 预约

private struct BookingView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var selectedTab: AppTab
    @Binding var loginSlot: AccountSlot?
    @Binding var editablePreferences: [SeatPreference]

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

    @State private var activeLoadingCount = 0
    @State private var isSavingPlan = false
    @State private var saveFeedback: String = ""
    @State private var saveFeedbackIsError = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var alertShowGoToPlans = false
    @State private var showSaveAlert = false
    @State private var lastLoadedDate = ""
    @State private var lastLoadedStartSite = ""
    @State private var lastLoadedDepartTime = ""
    @State private var lastLoadedRoadSite = ""
    @State private var routeRequestSeq = 0
    @State private var seatRequestSeq = 0

    private var isLoading: Bool { activeLoadingCount > 0 }

    private var dateString: String {
        BeijingTime.todayString(now: date)
    }

    private var matchesLoadedFilters: Bool {
        dateString == lastLoadedDate
            && selectedStartSite == lastLoadedStartSite
            && selectedDepartTime == lastLoadedDepartTime
            && selectedRoadSite == lastLoadedRoadSite
    }

    private var selectedRoute: RouteShift? {
        routes.first { $0.id == selectedRouteId }
    }

    private var dualAccountReadinessWarning: String? {
        guard bookingMode == .dual else { return nil }
        if store.accounts.count < 2 {
            return "双账号协同需要登录 2 个不同官方账号，请先前往「设置」登录账号 B。"
        }
        if selectedAccountBId.isEmpty || selectedAccountBId == selectedAccountAId {
            return "请在上方选择协同账号 B。"
        }
        if let accA = store.accounts.first(where: { $0.id == selectedAccountAId }),
           let accB = store.accounts.first(where: { $0.id == selectedAccountBId }),
           accA.userNo == accB.userNo {
            return "账号 A 与账号 B 登录的是同一个官方账号，请在「设置」换登不同账号。"
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            List {
                if store.isKeepingAwake {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: store.isBackgroundKeepAliveRunning ? "waveform.circle.fill" : "sun.max.fill")
                                .foregroundStyle(store.isBackgroundKeepAliveRunning ? .green : .yellow)
                            Text(store.isBackgroundKeepAliveRunning
                                 ? "后台熄屏保活运行中：锁屏或切微信也能准点自动预约。"
                                 : "有待执行计划：已开启防锁屏常亮，请保持前台直到开放。")
                                .font(.footnote)
                        }
                    }
                }

                if store.accounts.isEmpty {
                    Section {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("尚未登录官方账号").font(.subheadline.bold())
                                Text("请先登录账号 A（或双账号 A/B）再查询班次。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("去登录") {
                                selectedTab = .settings
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }

                Section("01 / 模式与班次") {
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
                        .environment(\.timeZone, BeijingTime.timeZone)
                        .onChange(of: date) { _ in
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
                                Task { await refreshRoutes() }
                            }
                        }

                    if !store.accounts.isEmpty {
                        Picker("操作账号 A", selection: $selectedAccountAId) {
                            ForEach(store.accounts) { acc in
                                Text("账号 \(acc.slot.rawValue) · \(acc.displayName)").tag(acc.id)
                            }
                        }
                        .onChange(of: selectedAccountAId) { newValue in
                            if selectedAccountBId == newValue {
                                selectedAccountBId = store.accounts.first(where: { $0.id != newValue })?.id ?? ""
                            }
                        }
                        if bookingMode == .dual {
                            Picker("协同账号 B", selection: $selectedAccountBId) {
                                Text("请选择账号 B").tag("")
                                ForEach(store.accounts.filter { $0.id != selectedAccountAId }) { acc in
                                    Text("账号 \(acc.slot.rawValue) · \(acc.displayName)").tag(acc.id)
                                }
                            }
                            if let warning = dualAccountReadinessWarning {
                                HStack {
                                    Text(warning).font(.caption).foregroundStyle(.orange)
                                    Spacer()
                                    Button("去设置") { selectedTab = .settings }
                                        .font(.caption)
                                }
                            }
                        }
                    }

                    Button {
                        Task { await refreshRoutes() }
                    } label: {
                        HStack {
                            Text("刷新官方班次")
                            Spacer()
                            if isLoading && !isSavingPlan { ProgressView() }
                        }
                    }
                    .disabled(isLoading || store.accounts.isEmpty)

                    if !startSites.isEmpty {
                        Picker("起点", selection: $selectedStartSite) {
                            ForEach(startSites, id: \.self) { Text($0).tag($0) }
                        }
                        .onChange(of: selectedStartSite) { newValue in
                            guard newValue != lastLoadedStartSite else {
                                if isLoading && matchesLoadedFilters { routeRequestSeq += 1 }
                                return
                            }
                            lastLoadedRoadSite = ""
                            selectedRoadSite = ""
                            Task { await refreshRoutes() }
                        }
                    }

                    if !departureTimes.isEmpty {
                        Picker("发车时间", selection: $selectedDepartTime) {
                            ForEach(departureTimes, id: \.self) { Text($0).tag($0) }
                        }
                        .onChange(of: selectedDepartTime) { newValue in
                            guard newValue != lastLoadedDepartTime else {
                                if isLoading && matchesLoadedFilters { routeRequestSeq += 1 }
                                return
                            }
                            lastLoadedRoadSite = ""
                            selectedRoadSite = ""
                            Task { await refreshRoutes() }
                        }
                    }

                    if !roadSites.isEmpty {
                        Picker("途经/终点", selection: $selectedRoadSite) {
                            Text("全部").tag("")
                            ForEach(roadSites, id: \.self) { Text($0).tag($0) }
                        }
                        .onChange(of: selectedRoadSite) { newValue in
                            guard newValue != lastLoadedRoadSite else {
                                if isLoading && matchesLoadedFilters { routeRequestSeq += 1 }
                                return
                            }
                            Task { await refreshRoutes() }
                        }
                    }

                    if !routes.isEmpty {
                        Picker("班次", selection: $selectedRouteId) {
                            ForEach(routes) { route in
                                Text("\(route.label) · \(route.depart) · \(route.statusText)").tag(route.id)
                            }
                        }
                        .onChange(of: selectedRouteId) { _ in
                            seatRequestSeq += 1
                            seats = []
                            manualSeatA = nil
                            manualSeatB = nil
                            saveFeedback = ""
                        }
                    }
                }

                Section("02 / 座位策略与提交") {
                    Picker("选座方式", selection: $seatMode) {
                        ForEach(SeatSelectionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    if seatMode == .auto {
                        Text("按下方顺序自动选座回退（含 21/22、1/2，点右上角「编辑」可拖动调整顺序）：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(editablePreferences) { pref in
                            HStack {
                                Text(pref.label)
                                Spacer()
                                Image(systemName: "line.3.horizontal")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .onMove { indices, newOffset in
                            editablePreferences.move(fromOffsets: indices, toOffset: newOffset)
                        }
                    } else {
                        Button("刷新实时座位") {
                            Task { await refreshSeats() }
                        }
                        .disabled(isLoading || selectedRoute == nil)

                        if bookingMode == .dual {
                            Picker("正在选座账号", selection: $seatTargetSlot) {
                                Text("账号 A：\(manualSeatA?.label ?? "未选")").tag(AccountSlot.A)
                                Text("账号 B：\(manualSeatB?.label ?? "未选")").tag(AccountSlot.B)
                            }
                            .pickerStyle(.segmented)
                        }

                        if !seats.isEmpty {
                            SeatMapGrid(
                                seats: seats,
                                seatA: manualSeatA,
                                seatB: manualSeatB,
                                activeTarget: bookingMode == .dual ? seatTargetSlot : .A,
                                onTap: { seat in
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
                            Text(bookingMode == .dual
                                 ? "当前已选：账号 A \(manualSeatA?.label ?? "未选") · 账号 B \(manualSeatB?.label ?? "未选")"
                                 : "当前已选：账号 A \(manualSeatA?.label ?? "未选")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        Task { await savePlan() }
                    } label: {
                        HStack(spacing: 8) {
                            if isSavingPlan { ProgressView().tint(.white) }
                            Text(isSavingPlan ? "正在校验官方窗口并保存…" : "保存预约计划（开放前 5 秒预检）")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading || selectedRoute == nil)

                    if !saveFeedback.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(saveFeedback)
                                .font(.footnote)
                                .foregroundStyle(saveFeedbackIsError ? .red : .green)
                            if !saveFeedbackIsError {
                                Button("前往「计划与订单」查看 →") {
                                    selectedTab = .plansAndOrders
                                }
                                .font(.caption.bold())
                            }
                        }
                    } else if !store.statusMessage.isEmpty {
                        Text(store.statusMessage)
                            .font(.footnote)
                            .foregroundStyle(store.isError ? .red : .secondary)
                    }
                }
            }
            .navigationTitle("班车预约")
            .toolbar {
                if seatMode == .auto {
                    EditButton()
                }
            }
            .onAppear { syncAccountSelection() }
            .onChange(of: store.accounts) { _ in syncAccountSelection() }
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

    private func refreshRoutes() async {
        guard let session = store.session(for: selectedAccountAId) else {
            store.setNotice("请先在「设置」登录账号", error: true)
            return
        }
        routeRequestSeq += 1
        let currentSeq = routeRequestSeq
        activeLoadingCount += 1
        defer { activeLoadingCount = max(0, activeLoadingCount - 1) }
        do {
            let res = try await store.client.fetchRoutes(
                session: session,
                date: dateString,
                startSite: selectedStartSite.isEmpty ? nil : selectedStartSite,
                departTime: selectedDepartTime.isEmpty ? nil : selectedDepartTime,
                roadSite: selectedRoadSite.isEmpty ? nil : selectedRoadSite
            )
            guard currentSeq == routeRequestSeq else { return }
            lastLoadedDate = dateString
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
            selectedRouteId = res.routes.first?.id ?? ""
            seats = []
            manualSeatA = nil
            manualSeatB = nil
            saveFeedback = ""
            store.setNotice("已加载 \(res.routes.count) 个官方班次")
        } catch {
            if currentSeq == routeRequestSeq {
                store.setNotice(error.localizedDescription, error: true)
            }
        }
    }

    private func refreshSeats() async {
        guard let route = selectedRoute, let session = store.session(for: selectedAccountAId) else { return }
        seatRequestSeq += 1
        let currentSeq = seatRequestSeq
        activeLoadingCount += 1
        defer { activeLoadingCount = max(0, activeLoadingCount - 1) }
        do {
            let loaded = try await store.client.fetchSeats(
                session: session,
                vehicleId: route.vehicleId,
                shiftId: route.shiftId,
                shiftDirection: route.shiftDirection,
                date: route.date,
                startSiteId: route.startSiteId,
                endSiteId: route.endSiteId
            )
            guard currentSeq == seatRequestSeq else { return }
            seats = loaded
            manualSeatA = nil
            manualSeatB = nil
            saveFeedback = ""
            store.setNotice("已加载 \(seats.count) 个实时座位")
        } catch {
            if currentSeq == seatRequestSeq {
                saveFeedback = error.localizedDescription
                saveFeedbackIsError = true
                store.setNotice(error.localizedDescription, error: true)
            }
        }
    }

    private func savePlan() async {
        syncAccountSelection()
        guard let route = selectedRoute else {
            saveFeedback = "请先刷新并选择班次"
            saveFeedbackIsError = true
            return
        }
        isSavingPlan = true
        activeLoadingCount += 1
        saveFeedback = ""
        defer {
            isSavingPlan = false
            activeLoadingCount = max(0, activeLoadingCount - 1)
        }
        do {
            try await store.createPlan(
                mode: bookingMode,
                seatMode: seatMode,
                seatPreferences: editablePreferences,
                accountAId: selectedAccountAId,
                accountBId: bookingMode == .dual ? selectedAccountBId : nil,
                route: route,
                manualSeatA: manualSeatA,
                manualSeatB: manualSeatB
            )
            let msg = store.statusMessage.isEmpty ? "预约计划已保存" : store.statusMessage
            saveFeedback = msg
            saveFeedbackIsError = false
            alertTitle = "预约计划已保存"
            alertMessage = msg
            alertShowGoToPlans = true
            showSaveAlert = true
        } catch {
            let msg = error.localizedDescription
            saveFeedback = msg
            saveFeedbackIsError = true
            store.setNotice(msg, error: true)
            alertTitle = "无法保存预约计划"
            alertMessage = msg
            alertShowGoToPlans = msg.contains("已有待执行计划") || msg.contains("结果未知")
            showSaveAlert = true
        }
    }
}

// MARK: - Tab 2: 计划与订单

private struct PlansAndOrdersView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var paymentSheetItem: PaymentSheetPayload?

    private var activePlans: [BookingPlan] {
        store.plans.filter { $0.status == .scheduled || $0.status == .running }
    }

    private var historyPlans: [BookingPlan] {
        Array(store.plans.filter { $0.status != .scheduled && $0.status != .running }.prefix(15))
    }

    var body: some View {
        NavigationStack {
            List {
                if store.isKeepingAwake {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: store.isBackgroundKeepAliveRunning ? "waveform.circle.fill" : "sun.max.fill")
                                .foregroundStyle(store.isBackgroundKeepAliveRunning ? .green : .yellow)
                            Text(store.isBackgroundKeepAliveRunning
                                 ? "后台熄屏保活运行中：等待官方开放后将自动提交。"
                                 : "防锁屏常亮中：请保持前台等待开放（可在「设置」开启后台保活）。")
                                .font(.footnote)
                        }
                    }
                }

                if !store.statusMessage.isEmpty {
                    Section {
                        Text(store.statusMessage)
                            .font(.footnote)
                            .foregroundStyle(store.isError ? .red : .green)
                    }
                }

                Section("待执行预约计划（\(activePlans.count)）") {
                    if activePlans.isEmpty {
                        Text("暂无待执行计划").foregroundStyle(.secondary)
                    } else {
                        ForEach(activePlans) { plan in
                            planRow(plan)
                        }
                    }
                }

                Section("执行记录与支付") {
                    if store.tasks.isEmpty {
                        Text("暂无预约执行记录").foregroundStyle(.secondary)
                    } else {
                        ForEach(store.tasks) { task in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("\(task.routeLabel)")
                                        .font(.subheadline.bold())
                                    Spacer()
                                    Text(task.status.label)
                                        .font(.caption.bold())
                                        .foregroundStyle(task.status == .paymentPending ? .green : task.status == .failed ? .red : .orange)
                                }
                                Text("\(task.date) \(task.depart) · \(task.mode.title)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                if let taskError = task.error, !taskError.isEmpty {
                                    Text("任务提示：\(taskError)")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }

                                if task.status == .resultUnknown {
                                    Button("已核对官方无订单，解除重约锁定") {
                                        store.acknowledgeUnknownTask(task.id)
                                    }
                                    .font(.caption)
                                }

                                ForEach(task.orders) { order in
                                    Divider()
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text("账号 \(order.slot.rawValue) · \(order.seat.label) · \(order.formattedFare)")
                                                .font(.subheadline.bold())
                                            Spacer()
                                            Text(order.status.label)
                                                .font(.caption.bold())
                                                .foregroundStyle(order.status == .success ? .green : order.status == .failed ? .red : .orange)
                                        }
                                        Text("订单号：\(order.orderId ?? "未生成") · \(order.selectionReason)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if let err = order.error ?? order.paymentError {
                                            Text(err).font(.caption).foregroundStyle(.red)
                                        }
                                        if order.status == .success && order.hasPayment {
                                            Button("打开官方支付（手动确认）") {
                                                if let handoff = store.paymentHandoff(for: order.id) {
                                                    paymentSheetItem = PaymentSheetPayload(id: order.id, order: order, handoff: handoff)
                                                } else {
                                                    store.setNotice("未找到该订单的本地支付信息，请前往官方账号完成支付", error: true)
                                                }
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .padding(.top, 2)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                if !historyPlans.isEmpty {
                    Section("历史计划（最近 \(historyPlans.count) 条）") {
                        ForEach(historyPlans) { plan in
                            planRow(plan)
                        }
                    }
                }
            }
            .navigationTitle("计划与订单")
        }
    }

    @ViewBuilder
    private func planRow(_ plan: BookingPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(plan.routeLabel).font(.subheadline.bold())
                Spacer()
                Text(plan.status.rawValue)
                    .font(.caption.bold())
                    .foregroundStyle(plan.status == .failed ? .red : plan.status == .completed ? .green : .accentColor)
            }
            let seatSummary = plan.seatMode == .auto
                ? "自动选座（\(plan.seatPreferences.prefix(3).map(\.label).joined(separator: " → "))）"
                : "手动选座（\(plan.manualSeats.map(\.label).joined(separator: " / "))）"
            Text("\(plan.date) \(plan.depart) · \(plan.mode.title) · \(seatSummary)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("官方开放：\(BeijingTime.formatDateTime(plan.officialOpenAt))")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let err = plan.error {
                Text(err).font(.caption).foregroundStyle(.red)
            }
            if plan.status == .scheduled {
                Button("取消计划", role: .destructive) {
                    store.cancelPlan(plan.id)
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Tab 3: 设置

private struct SettingsView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var loginSlot: AccountSlot?
    @Binding var editablePreferences: [SeatPreference]

    var body: some View {
        NavigationStack {
            List {
                if !store.statusMessage.isEmpty {
                    Section {
                        Text(store.statusMessage)
                            .font(.footnote)
                            .foregroundStyle(store.isError ? .red : .green)
                    }
                }

                Section("官方账号管理（独立隔离，无需扩展）") {
                    ForEach(AccountSlot.allCases) { slot in
                        HStack {
                            Text(slot.rawValue)
                                .font(.headline)
                                .frame(width: 28, height: 28)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 1))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("账号 \(slot.rawValue)")
                                    .font(.subheadline.bold())
                                if let acc = store.account(for: slot) {
                                    Text("\(acc.displayName) · \(acc.userNo)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("未登录")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if store.account(for: slot) != nil {
                                Button("退出", role: .destructive) {
                                    store.logout(slot: slot)
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button("扫码/导入登录") {
                                    loginSlot = slot
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }

                Section("后台运行与防锁屏") {
                    Toggle("后台熄屏保活（静音音频）", isOn: $store.backgroundKeepAliveEnabled)
                    HStack {
                        Text("当前保活状态")
                        Spacer()
                        Text(store.isBackgroundKeepAliveRunning ? "运行中" : (store.isKeepingAwake ? "前台常亮中" : "待机（无活动计划）"))
                            .foregroundStyle(store.isBackgroundKeepAliveRunning ? .green : .secondary)
                    }
                    Text("开启后，仅在有待执行计划时启用静音音频保活，切微信或锁屏也能准点预检下单；任务完成或取消后立刻停止。不打断听歌和通话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("公网微信支付中转（发给第二个人手机用）") {
                    TextField("Cloudflare Worker HTTPS 地址", text: $store.paymentRelayURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("访问密钥（RELAY_SECRET）", text: $store.paymentRelaySecret)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("配置后生成 10 分钟一次性公网 HTTPS 链接，可直接发给第二个人手机微信付款；留空则仅用本机 127.0.0.1 中转。部署脚本见仓库 cloudflare-worker/。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("选座默认偏好") {
                    Text("当前顺序：\(editablePreferences.map(\.label).joined(separator: " → "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("恢复默认选座顺序（21/22 → 1/2 → 靠窗…）") {
                        editablePreferences = SeatPreference.defaultOrder
                        store.setNotice("已恢复默认选座偏好顺序")
                    }
                }

                Section("运行规则与边界") {
                    LabeledContent("官方开放时间", value: "北京时间发车前 20 分钟")
                    LabeledContent("预检与轮询", value: "提前 5 秒预检 · 开放后 250ms")
                    LabeledContent("双账号机制", value: "不同官方账号 · 顺序提交不同座位")
                    LabeledContent("支付方式", value: "手动确认后拉起官方微信/支付宝")
                    LabeledContent("凭据存储", value: "仅存本机 iOS Keychain")
                }
            }
            .navigationTitle("设置")
        }
    }
}

// MARK: - Seat Map Grid

private struct SeatMapGrid: View {
    let seats: [SeatInfo]
    let seatA: SeatInfo?
    let seatB: SeatInfo?
    let activeTarget: AccountSlot
    let onTap: (SeatInfo) -> Void

    private struct StoryRowKey: Hashable, Comparable {
        let story: Int
        let row: Int
        static func < (lhs: StoryRowKey, rhs: StoryRowKey) -> Bool {
            lhs.story != rhs.story ? lhs.story < rhs.story : lhs.row < rhs.row
        }
    }

    private var storiesCount: Int {
        Set(seats.map(\.effectiveStory)).count
    }

    private var storyRows: [StoryRowKey] {
        Array(Set(seats.map { StoryRowKey(story: $0.effectiveStory, row: $0.row) })).sorted()
    }

    var body: some View {
        VStack(spacing: 6) {
            ForEach(Array(storyRows.enumerated()), id: \.element) { index, key in
                if storiesCount > 1 && (index == 0 || storyRows[index - 1].story != key.story) {
                    Text("第 \(key.story) 层车厢")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, index == 0 ? 0 : 6)
                }
                let rowSeats = seats.filter { $0.effectiveStory == key.story && $0.row == key.row }
                let left = rowSeats.filter { $0.side == "left" }
                let middle = rowSeats.filter { $0.side == "middle" }
                let right = rowSeats.filter { $0.side == "right" }
                HStack(spacing: 6) {
                    HStack(spacing: 4) { ForEach(left) { seatButton($0) } }
                    Spacer(minLength: 10)
                    if !middle.isEmpty {
                        HStack(spacing: 4) { ForEach(middle) { seatButton($0) } }
                        Spacer(minLength: 10)
                    }
                    HStack(spacing: 4) { ForEach(right) { seatButton($0) } }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func seatButton(_ seat: SeatInfo) -> some View {
        let isA = seatA?.seq == seat.seq
        let isB = seatB?.seq == seat.seq
        let heldByOther = (activeTarget == .A && isB) || (activeTarget == .B && isA)
        Button {
            onTap(seat)
        } label: {
            VStack(spacing: 1) {
                Text("\(seat.seq)").font(.caption.bold())
                Text(isA ? "A" : isB ? "B" : seat.available ? "可选" : "已占").font(.system(size: 9))
            }
            .frame(width: 44, height: 36)
            .background(isA ? Color.green.opacity(0.35) : isB ? Color.blue.opacity(0.35) : seat.available ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(isA ? Color.green : isB ? Color.blue : Color.secondary.opacity(0.4), lineWidth: 1))
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
        .disabled(!seat.available || heldByOther)
        .opacity(seat.available ? 1 : 0.35)
    }
}

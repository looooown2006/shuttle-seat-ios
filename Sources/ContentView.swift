import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: BookingStore
    @State private var loginSlot: AccountSlot?
    @State private var paymentSheetItem: PaymentSheetPayload?

    var body: some View {
        TabView {
            WorkbenchView(loginSlot: $loginSlot, paymentSheetItem: $paymentSheetItem)
                .tabItem {
                    Label("工作台", systemImage: "bus.fill")
                }

            OrdersView(paymentSheetItem: $paymentSheetItem)
                .tabItem {
                    Label("订单与支付", systemImage: "list.bullet.rectangle")
                }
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

private struct WorkbenchView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var loginSlot: AccountSlot?
    @Binding var paymentSheetItem: PaymentSheetPayload?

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
    @State private var editablePreferences: [SeatPreference] = SeatPreference.defaultOrder

    @State private var activeLoadingCount = 0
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

    var body: some View {
        NavigationStack {
            List {
                if store.isKeepingAwake {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: store.isBackgroundKeepAliveRunning ? "waveform.circle.fill" : "sun.max.fill")
                                .foregroundStyle(store.isBackgroundKeepAliveRunning ? .green : .yellow)
                            Text(store.isBackgroundKeepAliveRunning
                                 ? "后台熄屏保活运行中：切后台或锁屏也能准点预检并自动下单，完成后自动停止。"
                                 : "有待执行预约计划：当前已开启防锁屏常亮，请保持 App 在前台直到开放完成。")
                                .font(.footnote)
                        }
                    }
                }

                Section {
                    Toggle("后台熄屏保活（静音音频）", isOn: $store.backgroundKeepAliveEnabled)
                        .font(.subheadline)
                    Text("开启后，存在待执行计划时自动静音保活，锁屏或切微信也能准点抢座；计划结束或取消后立刻停止。不打断听歌/通话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !store.statusMessage.isEmpty {
                    Section {
                        Text(store.statusMessage)
                            .font(.footnote)
                            .foregroundStyle(store.isError ? .red : .green)
                    }
                }

                Section("01 / 账号（WebView 独立登录，无需扩展）") {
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
                                    Text("\(acc.displayName) · 已登录")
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
                                Button("登录") {
                                    loginSlot = slot
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }

                Section("02 / 路线与班次") {
                    Picker("预约模式", selection: $bookingMode) {
                        ForEach(BookingMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)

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
                        }
                    }

                    Button {
                        Task { await refreshRoutes() }
                    } label: {
                        HStack {
                            Text("刷新官方班次")
                            Spacer()
                            if isLoading { ProgressView() }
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
                        }
                    }
                }

                Section("03 / 座位策略") {
                    Picker("选座方式", selection: $seatMode) {
                        ForEach(SeatSelectionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    if seatMode == .auto {
                        Text("按下方顺序自动选座回退（含 21/22、1/2，点击右上角「编辑」可拖动调整全部顺序）：")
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
                                    if bookingMode == .dual && seatTargetSlot == .B {
                                        if manualSeatA?.seq == seat.seq { return }
                                        manualSeatB = manualSeatB?.seq == seat.seq ? nil : seat
                                    } else {
                                        if bookingMode == .dual && manualSeatB?.seq == seat.seq { return }
                                        manualSeatA = manualSeatA?.seq == seat.seq ? nil : seat
                                    }
                                }
                            )
                        }
                    }

                    Button {
                        Task { await savePlan() }
                    } label: {
                        Text("保存预约计划（官方开放前 5 秒预检）")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading || selectedRoute == nil)
                }

                Section("04 / 当前预约计划") {
                    let activePlans = store.plans.filter { $0.status == .scheduled || $0.status == .running }
                    let historyPlans = Array(store.plans.filter { $0.status != .scheduled && $0.status != .running }.prefix(10))
                    let visiblePlans = activePlans + historyPlans
                    if visiblePlans.isEmpty {
                        Text("暂无预约计划").foregroundStyle(.secondary)
                    } else {
                        ForEach(visiblePlans) { plan in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(plan.routeLabel).font(.subheadline.bold())
                                    Spacer()
                                    Text(plan.status.rawValue)
                                        .font(.caption.bold())
                                        .foregroundStyle(plan.status == .failed ? .red : .accentColor)
                                }
                                Text("\(plan.date) \(plan.depart) · 官方开放 \(BeijingTime.formatDateTime(plan.officialOpenAt))")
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
        }
    }

    private func syncAccountSelection() {
        if !store.accounts.contains(where: { $0.id == selectedAccountAId }) {
            selectedAccountAId = store.account(for: .A)?.id ?? store.accounts.first?.id ?? ""
        }
        if !store.accounts.contains(where: { $0.id == selectedAccountBId && $0.id != selectedAccountAId }) {
            selectedAccountBId = store.account(for: .B)?.id ?? store.accounts.first(where: { $0.id != selectedAccountAId })?.id ?? ""
        }
    }

    private func refreshRoutes() async {
        guard let session = store.session(for: selectedAccountAId) else {
            store.setNotice("请先登录账号", error: true)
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
            store.setNotice("已加载 \(seats.count) 个实时座位")
        } catch {
            if currentSeq == seatRequestSeq {
                store.setNotice(error.localizedDescription, error: true)
            }
        }
    }

    private func savePlan() async {
        guard let route = selectedRoute else { return }
        activeLoadingCount += 1
        defer { activeLoadingCount = max(0, activeLoadingCount - 1) }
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
        } catch {
            store.setNotice(error.localizedDescription, error: true)
        }
    }
}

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

private struct OrdersView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var paymentSheetItem: PaymentSheetPayload?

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
                if store.tasks.isEmpty {
                    Text("暂无预约执行记录").foregroundStyle(.secondary)
                } else {
                    ForEach(store.tasks) { task in
                        Section("\(task.routeLabel) · \(task.date) \(task.depart) · \(task.status.label)") {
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
                                VStack(alignment: .leading, spacing: 6) {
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
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .navigationTitle("订单与支付")
        }
    }
}

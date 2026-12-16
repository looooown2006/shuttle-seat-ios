import SwiftUI

private enum PlansCategoryFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case shuttle = "班车"
    case library = "图书馆"

    var id: String { rawValue }
}

struct PlansAndOrdersView: View {
    @EnvironmentObject private var store: BookingStore
    @EnvironmentObject private var libraryStore: LibraryStore
    @Binding var paymentSheetItem: PaymentSheetPayload?

    @State private var selectedFilter: PlansCategoryFilter = .all
    @State private var showClearHistoryConfirm = false
    @State private var missingPaymentMessage: String?
    @State private var localNotice: String = ""
    @State private var pendingCancelOrder: (taskId: String, order: OrderRecord)?
    @State private var cancellingOrderIds: Set<String> = []

    private var activePlans: [BookingPlan] {
        store.plans.filter { $0.status == .scheduled || $0.status == .running }
    }

    private var historyPlans: [BookingPlan] {
        Array(store.plans.filter { $0.status != .scheduled && $0.status != .running }.prefix(15))
    }

    private var activeLibraryPlans: [LibraryPlan] {
        libraryStore.plans.filter { [.scheduled, .prewarming, .running].contains($0.status) }
    }

    private var historyLibraryPlans: [LibraryPlan] {
        Array(
            libraryStore.plans
                .filter { ![.scheduled, .prewarming, .running].contains($0.status) }
                .sorted { $0.createdAt > $1.createdAt }
                .prefix(15)
        )
    }

    private var orderedLibraryPlans: [LibraryPlan] {
        activeLibraryPlans + historyLibraryPlans
    }

    private var recentLibraryRecords: [LibraryExecutionRecord] {
        Array(libraryStore.records.reversed().prefix(20))
    }

    private var hasClearableAnyHistory: Bool {
        store.hasClearableHistory || !libraryStore.records.isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("分类", selection: $selectedFilter) {
                        ForEach(PlansCategoryFilter.allCases) { filter in
                            Text(filterTitle(for: filter)).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowBackground(Color.clear)
                }

                if store.isKeepingAwake {
                    Section {
                        KeepAliveBanner(isBackgroundRunning: store.isBackgroundKeepAliveRunning)
                    }
                }

                if !localNotice.isEmpty {
                    Section {
                        NoticeBanner(message: localNotice, isError: false)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                if store.isError && !store.statusMessage.isEmpty {
                    Section {
                        NoticeBanner(
                            message: store.statusMessage,
                            isError: true
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                if libraryStore.isError && !libraryStore.statusMessage.isEmpty {
                    Section {
                        NoticeBanner(
                            message: libraryStore.statusMessage,
                            isError: true
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                if selectedFilter == .all || selectedFilter == .shuttle {
                    shuttleActivePlansSection
                    shuttleOrdersSection
                }
                if selectedFilter == .all || selectedFilter == .library {
                    libraryPlansSection
                    if selectedFilter == .library || !recentLibraryRecords.isEmpty {
                        libraryRecordsSection
                    }
                }
                if selectedFilter == .shuttle || (selectedFilter == .all && !historyPlans.isEmpty) {
                    shuttleHistoryPlansSection
                }
            }
            .navigationTitle("计划与订单")
            .toolbar {
                if hasClearableAnyHistory {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("清理历史") {
                            showClearHistoryConfirm = true
                        }
                    }
                }
            }
            .confirmationDialog(
                "清理历史记录？",
                isPresented: $showClearHistoryConfirm,
                titleVisibility: .visible
            ) {
                Button("清理历史", role: .destructive) {
                    clearAllHistory()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除已完成、已取消、失败及已过期的记录，待执行计划与未过期的待支付订单会保留。")
            }
            .alert(
                "无法打开支付页",
                isPresented: Binding(
                    get: { missingPaymentMessage != nil },
                    set: { if !$0 { missingPaymentMessage = nil } }
                )
            ) {
                Button("知道了", role: .cancel) {
                    missingPaymentMessage = nil
                }
            } message: {
                Text(missingPaymentMessage ?? "")
            }
            .alert(
                "确认取消该订单？",
                isPresented: Binding(
                    get: { pendingCancelOrder != nil },
                    set: { if !$0 { pendingCancelOrder = nil } }
                )
            ) {
                Button("取消订单并释放座位", role: .destructive) {
                    if let target = pendingCancelOrder {
                        pendingCancelOrder = nil
                        performCancelOrder(taskId: target.taskId, order: target.order)
                    }
                }
                Button("返回", role: .cancel) {
                    pendingCancelOrder = nil
                }
            } message: {
                if let target = pendingCancelOrder {
                    Text("将取消账号 \(target.order.slot.rawValue) 的 \(target.order.seat.label)（订单 \(target.order.orderId ?? "")），取消后座位会立即释放。")
                }
            }
        }
    }

    // MARK: - Sections

    private var shuttleActivePlansSection: some View {
        Section(activePlans.isEmpty ? "班车待执行计划" : "班车待执行计划（\(activePlans.count)）") {
            if activePlans.isEmpty {
                EmptyStateRow(
                    icon: "calendar.badge.clock",
                    title: "暂无班车待执行计划",
                    subtitle: "在「班车」页保存计划后会显示在这里"
                )
            } else {
                ForEach(activePlans) { plan in
                    planRow(plan)
                }
            }
        }
    }

    private var shuttleOrdersSection: some View {
        Section(store.tasks.isEmpty ? "班车订单与支付" : "班车订单与支付（\(store.tasks.count)）") {
            if store.tasks.isEmpty {
                EmptyStateRow(
                    icon: "ticket",
                    title: "暂无订单记录",
                    subtitle: "计划执行后将在此展示订单与支付入口"
                )
            } else {
                ForEach(store.tasks) { task in
                    taskRow(task)
                }
            }
        }
    }

    private var libraryPlansSection: some View {
        Section(orderedLibraryPlans.isEmpty ? "图书馆抢座计划" : "图书馆抢座计划（\(orderedLibraryPlans.count)）") {
            if orderedLibraryPlans.isEmpty {
                EmptyStateRow(
                    icon: "books.vertical",
                    title: "暂无图书馆抢座计划",
                    subtitle: "在「图书馆」页保存 0 点抢座计划后会显示在这里"
                )
            } else {
                ForEach(orderedLibraryPlans) { plan in
                    libraryPlanRow(plan)
                }
            }
        }
    }

    private var libraryRecordsSection: some View {
        Section {
            if recentLibraryRecords.isEmpty {
                EmptyStateRow(
                    icon: "clock.badge.checkmark",
                    title: "暂无图书馆预约记录",
                    subtitle: "提交座位或研讨间预约后会显示在这里"
                )
            } else {
                ForEach(recentLibraryRecords) { record in
                    libraryRecordRow(record)
                }

                Button("清空图书馆记录", role: .destructive) {
                    libraryStore.clearCompletedHistory()
                    libraryStore.setNotice("图书馆预约记录已清空")
                }
                .font(.footnote.weight(.medium))
            }
        } header: {
            Text(recentLibraryRecords.isEmpty ? "图书馆预约记录" : "图书馆预约记录（\(recentLibraryRecords.count)）")
        }
    }

    private var shuttleHistoryPlansSection: some View {
        Section(historyPlans.isEmpty ? "班车历史计划" : "班车历史计划（\(historyPlans.count)）") {
            if historyPlans.isEmpty {
                EmptyStateRow(
                    icon: "clock.arrow.circlepath",
                    title: "暂无历史计划",
                    subtitle: "已完成、失败或取消的计划会显示在这里"
                )
            } else {
                ForEach(historyPlans) { plan in
                    planRow(plan)
                }
            }
        }
    }

    // MARK: - Actions

    private func filterTitle(for filter: PlansCategoryFilter) -> String {
        switch filter {
        case .all:
            return "全部"
        case .shuttle:
            let count = activePlans.count + store.tasks.reduce(0) { $0 + $1.activePayableOrderCount() }
            return count > 0 ? "班车 (\(count))" : "班车"
        case .library:
            let count = activeLibraryPlans.count
            return count > 0 ? "图书馆 (\(count))" : "图书馆"
        }
    }

    private func clearAllHistory() {
        let removedShuttle = store.clearHistory()
        let removedLibrary = libraryStore.records.count
        if removedLibrary > 0 {
            libraryStore.clearCompletedHistory()
        }
        let total = removedShuttle + removedLibrary
        if total > 0 {
            localNotice = "已清理 \(total) 条历史记录"
        }
    }

    // MARK: - Shuttle Rows

    @ViewBuilder
    private func planRow(_ plan: BookingPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(plan.routeLabel)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                StatusBadge(text: plan.status.label, tone: AppTheme.planTone(plan.status))
            }

            Text("\(plan.date) \(plan.depart) · \(plan.mode.title) · \(seatSummary(for: plan))")
                .font(.caption)
                .foregroundStyle(.secondary)

            if plan.status == .scheduled {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(spacing: 6) {
                        Image(systemName: "clock.fill")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.accent)
                        Text(BeijingTime.formatCountdown(to: plan.officialOpenAt, now: context.date))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(AppTheme.accent)
                        Spacer(minLength: 0)
                        Text("开放 \(BeijingTime.formatDateTime(plan.officialOpenAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("开放时间：\(BeijingTime.formatDateTime(plan.officialOpenAt))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let err = plan.error, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(AppTheme.danger)
            }

            if plan.status == .scheduled {
                Button("取消计划", role: .destructive) {
                    store.cancelPlan(plan.id)
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.borderless)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func taskRow(_ task: BookingTask) -> some View {
        let paymentExpired = task.isPaymentExpired()
        let showExpiredBadge = paymentExpired && (task.status == .paymentPending || task.status == .partialPaymentPending)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(task.routeLabel)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                if showExpiredBadge {
                    StatusBadge(text: "已过期", tone: .neutral)
                } else {
                    StatusBadge(text: task.status.label, tone: AppTheme.taskTone(task.status))
                }
            }

            Text("\(task.date) \(task.depart) · \(task.mode.title)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let taskError = task.error, !taskError.isEmpty {
                Text(taskError)
                    .font(.caption)
                    .foregroundStyle(AppTheme.danger)
            }

            if task.status == .resultUnknown || task.orders.contains(where: { $0.status == .unknown }) {
                Button {
                    store.acknowledgeUnknownTask(task.id)
                } label: {
                    Text("已核对无订单，解除锁定")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppTheme.warning)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            AppTheme.warning.opacity(0.16),
                            in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                        )
                }
                .buttonStyle(.borderless)
            }

            ForEach(task.orders) { order in
                Divider()
                orderRow(order, taskId: task.id, paymentExpired: paymentExpired)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func orderRow(_ order: OrderRecord, taskId: String, paymentExpired: Bool) -> some View {
        let isCancelling = cancellingOrderIds.contains(order.id)
        let canCancelOrder = order.status == .success
            && !paymentExpired
            && !(order.orderId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                SlotAvatar(slot: order.slot)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(order.seat.label)
                            .font(.subheadline.weight(.semibold))
                        Text(order.formattedFare)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        if order.selectionReason.contains("退阶") {
                            StatusBadge(text: "已退阶", tone: .warning)
                        }
                    }
                    Text(orderSubtitle(order))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                StatusBadge(text: order.status.label, tone: AppTheme.orderTone(order.status))
            }

            let orderError = [order.error, order.paymentError]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })
            if let orderError {
                Text(orderError)
                    .font(.caption)
                    .foregroundStyle(AppTheme.danger)
            }

            if order.status == .success {
                if paymentExpired {
                    if order.hasPayment {
                        Text("已过发车时间，支付入口已关闭")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                    }
                } else if order.hasPayment || canCancelOrder {
                    HStack(spacing: 10) {
                        if order.hasPayment {
                            Button {
                                if let handoff = store.paymentHandoff(for: order.id) {
                                    paymentSheetItem = PaymentSheetPayload(id: order.id, order: order, handoff: handoff)
                                } else {
                                    let message = "未找到该订单的本地支付信息，请前往官方账号完成支付"
                                    store.setNotice(message, error: true)
                                    missingPaymentMessage = message
                                }
                            } label: {
                                PrimaryActionButtonLabel(title: "去支付", icon: "creditcard.fill")
                                    .foregroundStyle(.white)
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 12)
                                    .background(
                                        AppTheme.wechatGreen,
                                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                                    )
                            }
                            .buttonStyle(.borderless)
                            .disabled(isCancelling)
                        }

                        if canCancelOrder {
                            Button(role: .destructive) {
                                pendingCancelOrder = (taskId: taskId, order: order)
                            } label: {
                                HStack(spacing: 4) {
                                    if isCancelling {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    Text(isCancelling ? "取消中…" : "取消订单")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(AppTheme.danger)
                                .padding(.vertical, 8)
                                .padding(.horizontal, 12)
                                .background(
                                    AppTheme.danger.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                                )
                            }
                            .buttonStyle(.borderless)
                            .disabled(isCancelling)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    @MainActor
    private func performCancelOrder(taskId: String, order: OrderRecord) {
        guard !cancellingOrderIds.contains(order.id) else { return }
        cancellingOrderIds.insert(order.id)
        localNotice = ""
        Task { @MainActor in
            defer { cancellingOrderIds.remove(order.id) }
            do {
                try await store.cancelOrder(taskId: taskId, orderRecordId: order.id)
                localNotice = "订单 \(order.orderId ?? "") 已取消，座位已释放"
            } catch {
                store.setNotice("取消订单失败：\(error.localizedDescription)", error: true)
            }
        }
    }

    // MARK: - Library Rows

    @ViewBuilder
    private func libraryPlanRow(_ plan: LibraryPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(libraryPlanTitle(plan))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                StatusBadge(
                    text: AppTheme.libraryStatusLabel(plan.status),
                    tone: AppTheme.libraryTone(plan.status)
                )
            }

            Text(libraryPlanSubtitle(plan))
                .font(.caption)
                .foregroundStyle(.secondary)

            if plan.status == .scheduled || plan.status == .prewarming {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(spacing: 6) {
                        Image(systemName: "clock.fill")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.accent)
                        Text(BeijingTime.formatCountdown(to: plan.plannedOpeningAt, now: context.date))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(AppTheme.accent)
                        Spacer(minLength: 0)
                        Text("开放 \(BeijingTime.formatDateTime(plan.plannedOpeningAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("开放时间：\(BeijingTime.formatDateTime(plan.plannedOpeningAt))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !plan.statusMessage.isEmpty && (plan.status == .failed || plan.status == .completed) {
                Text(plan.statusMessage)
                    .font(.caption)
                    .foregroundStyle(plan.status == .failed ? AppTheme.danger : .secondary)
            }

            if plan.status == .scheduled || plan.status == .prewarming {
                Button("取消计划", role: .destructive) {
                    libraryStore.cancelPlan(id: plan.id)
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.borderless)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func libraryRecordRow(_ record: LibraryExecutionRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Text(libraryRecordTitle(record))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if record.fallbackUsed {
                    StatusBadge(text: "已退阶", tone: .warning)
                }
                Spacer(minLength: 0)
                StatusBadge(
                    text: record.success ? "成功" : "失败",
                    tone: record.success ? .success : .danger
                )
            }

            Text("\(record.targetDate) \(record.timeRange) · \(BeijingTime.formatDateTime(record.createdAt))")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if !record.message.isEmpty {
                Text(record.message)
                    .font(.caption)
                    .foregroundStyle(record.success ? .secondary : AppTheme.danger)
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - Formatting Helpers

    private func libraryPlanTitle(_ plan: LibraryPlan) -> String {
        if plan.kind == .studyRoom {
            return "研讨间 · \(plan.roomName)"
        }
        return plan.labName.isEmpty ? plan.roomName : "\(plan.labName) · \(plan.roomName)"
    }

    private func libraryPlanSubtitle(_ plan: LibraryPlan) -> String {
        var parts = ["\(plan.targetDate) \(plan.startTime)-\(plan.endTime)"]
        if plan.kind == .seat {
            let names = plan.candidateSeats.prefix(3).map(\.devName).joined(separator: "、")
            if !names.isEmpty {
                let extra = plan.candidateSeats.count > 3 ? "等\(plan.candidateSeats.count)座" : ""
                parts.append("候选 \(names)\(extra)")
            }
            if plan.allowSameRoomFallback {
                parts.append("支持同室退阶")
            }
        } else if !plan.memberNames.isEmpty {
            parts.append("同行 \(plan.memberNames.joined(separator: "、"))")
        }
        return parts.joined(separator: " · ")
    }

    private func libraryRecordTitle(_ record: LibraryExecutionRecord) -> String {
        let prefix = record.kind == .studyRoom ? "研讨间" : "座位"
        if record.assignedName.isEmpty {
            return "\(prefix) · \(record.roomName)"
        }
        return "\(record.roomName) · \(record.assignedName)"
    }

    private func seatSummary(for plan: BookingPlan) -> String {
        if plan.seatMode == .auto {
            let top = plan.seatPreferences.prefix(3).map(\.label).joined(separator: "、")
            return top.isEmpty ? "自动选座" : "自动（\(top)）"
        }
        let manual = plan.manualSeats.map(\.label).joined(separator: " / ")
        return manual.isEmpty ? "手动选座" : "手动（\(manual)）"
    }

    private func orderSubtitle(_ order: OrderRecord) -> String {
        var parts: [String] = []
        if let orderId = order.orderId, !orderId.isEmpty {
            parts.append("订单 \(orderId)")
        } else {
            parts.append("未生成订单号")
        }
        if !order.selectionReason.isEmpty {
            parts.append(order.selectionReason)
        }
        return parts.joined(separator: " · ")
    }
}

import SwiftUI

struct PlansAndOrdersView: View {
    @EnvironmentObject private var store: BookingStore
    @Binding var paymentSheetItem: PaymentSheetPayload?

    @State private var showClearHistoryConfirm = false
    @State private var missingPaymentMessage: String?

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
                        KeepAliveBanner(isBackgroundRunning: store.isBackgroundKeepAliveRunning)
                    }
                }

                if !store.statusMessage.isEmpty {
                    Section {
                        NoticeBanner(
                            message: store.statusMessage,
                            isError: store.isError
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                Section(activePlans.isEmpty ? "待执行计划" : "待执行计划（\(activePlans.count)）") {
                    if activePlans.isEmpty {
                        EmptyStateRow(
                            icon: "calendar.badge.clock",
                            title: "暂无待执行计划",
                            subtitle: "在「预约」页保存计划后会显示在这里"
                        )
                    } else {
                        ForEach(activePlans) { plan in
                            planRow(plan)
                        }
                    }
                }

                Section(store.tasks.isEmpty ? "订单与支付" : "订单与支付（\(store.tasks.count)）") {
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

                Section(historyPlans.isEmpty ? "历史计划" : "历史计划（\(historyPlans.count)）") {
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
            .navigationTitle("计划与订单")
            .toolbar {
                if store.hasClearableHistory {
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
                    let removed = store.clearHistory()
                    if removed > 0 {
                        store.setNotice("已清理 \(removed) 条历史记录")
                    }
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
        }
    }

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
                orderRow(order, paymentExpired: paymentExpired)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func orderRow(_ order: OrderRecord, paymentExpired: Bool) -> some View {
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

            if order.status == .success && order.hasPayment {
                if paymentExpired {
                    Text("已过发车时间，支付入口已关闭")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                } else {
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
                    .padding(.top, 2)
                }
            }
        }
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

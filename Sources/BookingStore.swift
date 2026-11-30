import Foundation
import UIKit
import UserNotifications

@MainActor
final class BookingStore: ObservableObject {
    @Published var accounts: [AccountRecord] = []
    @Published var plans: [BookingPlan] = []
    @Published var tasks: [BookingTask] = []
    @Published var statusMessage: String = ""
    @Published var isError: Bool = false
    @Published var isKeepingAwake: Bool = false

    let client = OfficialClient()
    private let keychain = KeychainStore.shared
    private var schedulerTimer: Timer?
    private var runningPlanIds = Set<String>()
    private var retryAfter: [String: Date] = [:]

    private var stateFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("shuttle-seat-state.json")
    }

    init() {
        loadState()
        recoverInterruptedTasks()
        requestNotificationPermission()
        startScheduler()
    }

    deinit {
        schedulerTimer?.invalidate()
    }

    func account(for slot: AccountSlot) -> AccountRecord? {
        accounts.first { $0.slot == slot }
    }

    func session(for accountId: String) -> OfficialSession? {
        keychain.load(OfficialSession.self, key: "session:\(accountId)")
    }

    func paymentHandoff(for orderRecordId: String) -> PaymentHandoffData? {
        keychain.load(PaymentHandoffData.self, key: "payment:\(orderRecordId)")
    }

    func saveLogin(slot: AccountSlot, session: OfficialSession) async throws -> AccountRecord {
        let record = try await client.fetchUserInfo(session: session, slot: slot)
        try keychain.save(session, key: "session:\(record.id)")
        accounts.removeAll { $0.slot == slot || $0.id == record.id }
        accounts.append(record)
        accounts.sort { $0.slot.rawValue < $1.slot.rawValue }
        saveState()
        setNotice("账号 \(slot.rawValue)（\(record.displayName)）登录成功")
        return record
    }

    func logout(slot: AccountSlot) {
        if let acc = account(for: slot) {
            keychain.delete(key: "session:\(acc.id)")
            accounts.removeAll { $0.id == acc.id }
            saveState()
            setNotice("账号 \(slot.rawValue) 已退出")
        }
    }

    func createPlan(
        mode: BookingMode,
        seatMode: SeatSelectionMode,
        seatPreferences: [SeatPreference],
        accountAId: String,
        accountBId: String?,
        route: RouteShift,
        manualSeatA: SeatInfo?,
        manualSeatB: SeatInfo?
    ) async throws {
        guard let accA = accounts.first(where: { $0.id == accountAId }),
              let sessA = session(for: accA.id) else {
            throw GatewayError("请先登录账号 A")
        }
        var accountIds = [accA.id]
        var accountSlots = [accA.slot]
        if mode == .dual {
            guard let bId = accountBId, bId != accA.id,
                  let accB = accounts.first(where: { $0.id == bId }),
                  session(for: accB.id) != nil else {
                throw GatewayError("双账号协同需要两个已登录的不同账号")
            }
            accountIds.append(accB.id)
            accountSlots.append(accB.slot)
        }

        var manualSeats: [SeatInfo] = []
        if seatMode == .manual {
            guard let sA = manualSeatA else { throw GatewayError("请选择账号 A 的座位") }
            manualSeats.append(sA)
            if mode == .dual {
                guard let sB = manualSeatB else { throw GatewayError("请选择账号 B 的座位") }
                guard sB.seq != sA.seq else { throw GatewayError("双账号不能选择同一座位") }
                manualSeats.append(sB)
            }
        }

        guard let openAt = route.officialOpenAt ?? BeijingTime.plannedOpeningDate(date: route.date, depart: route.depart) else {
            throw GatewayError("无法计算官方开放时间，请刷新班次")
        }
        let now = Date()
        var plan = BookingPlan(
            id: "plan_\(UUID().uuidString.prefix(12).lowercased())",
            mode: mode,
            seatMode: seatMode,
            seatPreferences: seatPreferences,
            accountIds: accountIds,
            accountSlots: accountSlots,
            manualSeats: manualSeats,
            routeId: route.id,
            routeLabel: route.label,
            date: route.date,
            depart: route.depart,
            startSite: route.startSite,
            endSite: route.endSite,
            roadSite: route.roadSite,
            vehicleId: route.vehicleId,
            shiftId: route.shiftId,
            shiftDirection: route.shiftDirection,
            canMendCode: route.canMendCode,
            startSiteId: route.startSiteId,
            endSiteId: route.endSiteId,
            startSiteNum: route.startSiteNum,
            endSiteNum: route.endSiteNum,
            officialOpenAt: openAt,
            preflightAt: openAt.addingTimeInterval(-5),
            status: .scheduled,
            error: nil,
            createdAt: now,
            updatedAt: now
        )

        // Pre-validate booking window with official gateway before saving.
        _ = try await client.bookingStatus(session: sessA, plan: &plan)
        plans.insert(plan, at: 0)
        saveState()
        updateIdleTimer()
        scheduleOpeningReminder(for: plan)
        setNotice("预约计划已保存；请于 \(BeijingTime.formatDateTime(plan.officialOpenAt)) 前保持 App 在前台亮屏")
        await tick()
    }

    func cancelPlan(_ planId: String) {
        guard let index = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
        plans[index].status = .cancelled
        plans[index].updatedAt = Date()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["open-\(planId)"])
        saveState()
        updateIdleTimer()
        setNotice("预约计划已取消")
    }

    func setNotice(_ text: String, error: Bool = false) {
        statusMessage = text
        isError = error
    }

    // MARK: - Foreground Scheduler

    private func startScheduler() {
        schedulerTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        schedulerTimer = timer
        updateIdleTimer()
    }

    func updateIdleTimer() {
        let hasActive = plans.contains { $0.status == .scheduled || $0.status == .running }
        UIApplication.shared.isIdleTimerDisabled = hasActive
        isKeepingAwake = hasActive
    }

    private func tick() async {
        let now = Date()
        let duePlans = plans.filter {
            $0.status == .scheduled
                && $0.preflightAt <= now
                && !runningPlanIds.contains($0.id)
                && (retryAfter[$0.id] ?? .distantPast) <= now
        }
        for plan in duePlans {
            await executePlan(plan.id)
        }
    }

    private func executePlan(_ planId: String) async {
        guard !runningPlanIds.contains(planId) else { return }
        runningPlanIds.insert(planId)
        defer {
            runningPlanIds.remove(planId)
            updateIdleTimer()
        }

        guard let planIndex = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
        var plan = plans[planIndex]
        guard let firstAccountId = plan.accountIds.first,
              let firstSession = session(for: firstAccountId) else {
            markPlanFailed(planId, error: "账号会话缺失，请重新登录")
            return
        }

        let preflightStartedAt = Date()
        do {
            let status = try await client.bookingStatus(session: firstSession, plan: &plan)
            updatePlanField(planId) { $0.canMendCode = plan.canMendCode }
            if status == .waiting {
                let delay: TimeInterval = Date() >= plan.officialOpenAt ? 0.25 : 1.0
                retryAfter[planId] = Date().addingTimeInterval(delay)
                return
            }
            retryAfter.removeValue(forKey: planId)
        } catch {
            if let gw = error as? GatewayError, gw.retryable {
                retryAfter[planId] = Date().addingTimeInterval(0.5)
                return
            }
            markPlanFailed(planId, error: error.localizedDescription)
            sendLocalNotification(title: "班车预约未提交", body: error.localizedDescription)
            return
        }

        let openObservedAt = Date()
        let seatReqStartedAt = Date()

        do {
            let seats = try await client.fetchSeats(
                session: firstSession,
                vehicleId: plan.vehicleId,
                shiftId: plan.shiftId,
                shiftDirection: plan.shiftDirection,
                date: plan.date,
                startSiteId: plan.startSiteId,
                endSiteId: plan.endSiteId
            )
            let initialSelected = Array(SeatRanking.rankSeats(seats: seats, plan: plan).prefix(plan.accountIds.count))
            guard initialSelected.count == plan.accountIds.count,
                  initialSelected.allSatisfy(\.available),
                  Set(initialSelected.map(\.seq)).count == initialSelected.count else {
                throw GatewayError(plan.seatMode == .auto ? "没有足够的可用座位完成自动选座" : "预选座位已不可用")
            }

            var preparedList: [PreparedBooking] = []
            for accountId in plan.accountIds {
                guard let acc = accounts.first(where: { $0.id == accountId }),
                      let sess = session(for: accountId) else {
                    throw GatewayError("账号会话缺失，请重新登录")
                }
                preparedList.append(try await client.prepareBooking(session: sess, account: acc, plan: plan))
            }

            updatePlanField(planId) {
                $0.status = .running
                $0.updatedAt = Date()
            }

            var task = BookingTask(
                id: "task_\(UUID().uuidString.prefix(12).lowercased())",
                planId: plan.id,
                routeLabel: plan.routeLabel,
                date: plan.date,
                depart: plan.depart,
                mode: plan.mode,
                status: .running,
                orders: [],
                error: nil,
                preflightStartedAt: preflightStartedAt,
                officialOpenObservedAt: openObservedAt,
                seatRequestStartedAt: seatReqStartedAt,
                createdAt: Date(),
                updatedAt: Date()
            )
            tasks.insert(task, at: 0)
            saveState()

            var usedSeqs = Set<Int>()
            var lastError: Error?

            for (index, accountId) in plan.accountIds.enumerated() {
                guard let acc = accounts.first(where: { $0.id == accountId }),
                      let sess = session(for: accountId) else {
                    lastError = GatewayError("账号会话缺失")
                    continue
                }
                var blocked = usedSeqs
                var currentSeat: SeatInfo? = initialSelected[index]
                if plan.seatMode == .auto {
                    do {
                        let freshSeats = try await client.fetchSeats(
                            session: sess,
                            vehicleId: plan.vehicleId,
                            shiftId: plan.shiftId,
                            shiftDirection: plan.shiftDirection,
                            date: plan.date,
                            startSiteId: plan.startSiteId,
                            endSiteId: plan.endSiteId
                        )
                        currentSeat = SeatRanking.rankSeats(seats: freshSeats, plan: plan, blockedSeqs: blocked).first
                    } catch {
                        lastError = error
                        continue
                    }
                }
                guard var seat = currentSeat else {
                    lastError = GatewayError("没有足够的可用座位完成自动选座")
                    continue
                }

                let orderRecId = "ord_\(UUID().uuidString.prefix(12).lowercased())"
                let reason = plan.seatMode == .auto
                    ? "自动选座：\(seat.selectionPreference?.label ?? "当前可用座位")"
                    : "手动选座：\(seat.label)"
                var orderRecord = OrderRecord(
                    id: orderRecId,
                    accountId: accountId,
                    slot: acc.slot,
                    seat: seat,
                    selectionReason: reason,
                    status: .preparing,
                    orderId: nil,
                    fareFen: preparedList[index].fareFen,
                    hasPayment: false,
                    paymentError: nil,
                    error: nil,
                    submittedAt: nil,
                    createdAt: Date(),
                    updatedAt: Date()
                )
                task.orders.append(orderRecord)
                updateTask(task)

                while true {
                    orderRecord.status = .submitting
                    orderRecord.submittedAt = Date()
                    orderRecord.updatedAt = Date()
                    replaceOrder(in: &task, order: orderRecord)
                    updateTask(task)

                    do {
                        let result = try await client.book(session: sess, account: acc, plan: plan, seat: seat, prepared: preparedList[index])
                        orderRecord.status = .success
                        orderRecord.orderId = result.orderId
                        orderRecord.fareFen = result.fareFen
                        orderRecord.paymentError = result.paymentError
                        if let handoff = result.paymentHandoff {
                            let validUrl = !handoff.paymentUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && URL(string: handoff.paymentUrl) != nil
                            let validForm = handoff.formData.map {
                                !$0.partnerid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && !$0.jsonData.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && !$0.sign.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            } ?? true
                            if !validUrl || !validForm {
                                orderRecord.paymentError = "官方返回的支付表单数据不完整，请前往官方账号核对支付"
                            } else {
                                do {
                                    try keychain.save(handoff, key: "payment:\(orderRecord.id)")
                                    orderRecord.hasPayment = true
                                } catch {
                                    orderRecord.paymentError = "支付信息保存失败，请前往官方账号完成支付"
                                }
                            }
                        }
                        orderRecord.updatedAt = Date()
                        usedSeqs.insert(seat.seq)
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        break
                    } catch {
                        if plan.seatMode == .auto && SeatRanking.isSeatConflict(error) {
                            blocked.insert(seat.seq)
                            if let refreshed = try? await client.fetchSeats(
                                session: sess,
                                vehicleId: plan.vehicleId,
                                shiftId: plan.shiftId,
                                shiftDirection: plan.shiftDirection,
                                date: plan.date,
                                startSiteId: plan.startSiteId,
                                endSiteId: plan.endSiteId
                            ), let nextSeat = SeatRanking.rankSeats(seats: refreshed, plan: plan, blockedSeqs: blocked).first {
                                seat = nextSeat
                                orderRecord.seat = nextSeat
                                orderRecord.selectionReason = "自动选座（冲突回退）：\(nextSeat.selectionPreference?.label ?? "当前可用座位")"
                                orderRecord.updatedAt = Date()
                                continue
                            }
                        }
                        let unknown = (error as? GatewayError)?.resultUnknown == true
                        orderRecord.status = unknown ? .unknown : .failed
                        orderRecord.error = error.localizedDescription
                        orderRecord.updatedAt = Date()
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        lastError = error
                        break
                    }
                }
            }

            let successCount = task.orders.filter { $0.status == .success }.count
            let hasUnknown = task.orders.contains { $0.status == .unknown }
            if hasUnknown {
                task.status = .resultUnknown
            } else if successCount == 0 {
                task.status = .failed
            } else if successCount < plan.accountIds.count {
                task.status = .partialPaymentPending
            } else {
                task.status = .paymentPending
            }
            task.error = lastError?.localizedDescription
            task.updatedAt = Date()
            updateTask(task)

            updatePlanField(planId) {
                $0.status = (successCount > 0 && !hasUnknown) ? .completed : .failed
                $0.error = hasUnknown ? (lastError?.localizedDescription ?? "部分或全部订单结果未知，请前往官方账号核对") : lastError?.localizedDescription
                $0.updatedAt = Date()
            }

            if successCount > 0 {
                let seatsDesc = task.orders.filter { $0.status == .success }.map { "\($0.slot.rawValue):\($0.seat.label)" }.joined(separator: " / ")
                setNotice("预约成功（\(seatsDesc)），请前往“订单与支付”手动付款")
                sendLocalNotification(title: "班车预约成功！", body: "\(plan.routeLabel)（\(seatsDesc)），请立即打开 App 完成支付。")
            } else {
                setNotice("预约失败：\(lastError?.localizedDescription ?? "未知错误")", error: true)
                sendLocalNotification(title: "班车预约失败", body: lastError?.localizedDescription ?? "请检查订单详情")
            }
        } catch {
            markPlanFailed(planId, error: error.localizedDescription)
            sendLocalNotification(title: "班车预约失败", body: error.localizedDescription)
        }
    }

    // MARK: - Persistence & Notifications

    private func replaceOrder(in task: inout BookingTask, order: OrderRecord) {
        if let idx = task.orders.firstIndex(where: { $0.id == order.id }) {
            task.orders[idx] = order
        }
    }

    private func updateTask(_ task: BookingTask) {
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = task
        }
        saveState()
    }

    private func updatePlanField(_ planId: String, mutate: (inout BookingPlan) -> Void) {
        guard let idx = plans.firstIndex(where: { $0.id == planId }) else { return }
        mutate(&plans[idx])
        saveState()
    }

    private func markPlanFailed(_ planId: String, error: String) {
        updatePlanField(planId) {
            $0.status = .failed
            $0.error = error
            $0.updatedAt = Date()
        }
        setNotice(error, error: true)
    }

    private func recoverInterruptedTasks() {
        var changed = false
        for i in plans.indices where plans[i].status == .running {
            plans[i].status = .failed
            plans[i].error = "App 中断重启，请前往官方账号核对是否已下单"
            plans[i].updatedAt = Date()
            changed = true
        }
        for i in tasks.indices where tasks[i].status == .running {
            tasks[i].status = .resultUnknown
            for j in tasks[i].orders.indices where tasks[i].orders[j].status == .submitting || tasks[i].orders[j].status == .preparing {
                tasks[i].orders[j].status = .unknown
                tasks[i].orders[j].error = "App 中断重启，请前往官方账号核对是否已下单"
            }
            changed = true
        }
        if changed { saveState() }
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateFileURL),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else { return }
        accounts = decoded.accounts
        plans = decoded.plans
        tasks = decoded.tasks
    }

    private func saveState() {
        let state = PersistedState(accounts: accounts, plans: plans, tasks: tasks)
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: stateFileURL, options: .atomic)
            var url = stateFileURL
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? url.setResourceValues(resourceValues)
        } catch {
            setNotice("本地状态保存失败：\(error.localizedDescription)", error: true)
        }
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func scheduleOpeningReminder(for plan: BookingPlan) {
        let remindAt = plan.officialOpenAt.addingTimeInterval(-180)
        guard remindAt > Date() else { return }
        let content = UNMutableNotificationContent()
        content.title = "班车即将开放预约"
        content.body = "\(plan.routeLabel) 将于 \(BeijingTime.formatDateTime(plan.officialOpenAt)) 开放，请立即打开 App 保持亮屏等待。"
        content.sound = .default
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: remindAt)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: "open-\(plan.id)", content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    private func sendLocalNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "evt-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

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
    @Published var backgroundKeepAliveEnabled: Bool {
        didSet {
            UserDefaults.standard.set(backgroundKeepAliveEnabled, forKey: Self.bgKeepAlivePrefKey)
            updateIdleTimer()
        }
    }
    @Published var isBackgroundKeepAliveRunning: Bool = false
    @Published var paymentRelayURL: String {
        didSet {
            UserDefaults.standard.set(paymentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.relayURLPrefKey)
        }
    }
    @Published var paymentRelaySecret: String {
        didSet {
            let trimmed = paymentRelaySecret.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                keychain.delete(key: Self.relaySecretKey)
            } else {
                try? keychain.save(trimmed, key: Self.relaySecretKey)
            }
        }
    }

    private static let bgKeepAlivePrefKey = "shuttle_seat_bg_keep_alive_enabled"
    private static let relayURLPrefKey = "shuttle_seat_payment_relay_url"
    private static let relaySecretKey = "relay:secret"

    let client: OfficialClient
    private let keychain: VaultStorage
    private let customStateDir: URL?
    private let enableNotifications: Bool
    private let enableBackgroundAudio: Bool
    private let keepAlive = BackgroundKeepAlive()
    private let handoffServer = LocalPaymentHandoffServer()
    private var handoffKeepAliveUntil: Date?
    private var schedulerTimer: Timer?
    private var tickRunning = false
    private var runningPlanIds = Set<String>()
    private var retryAfter: [String: Date] = [:]
    private var loginSeq: [AccountSlot: Int] = [:]

    private var stateFileURL: URL {
        let dir = customStateDir ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("shuttle-seat-state.json")
    }

    init(
        client: OfficialClient = OfficialClient(),
        vault: VaultStorage = KeychainStore.shared,
        stateDirectory: URL? = nil,
        autoStartScheduler: Bool = true,
        enableNotifications: Bool = true,
        enableBackgroundAudio: Bool = true
    ) {
        self.client = client
        self.keychain = vault
        self.customStateDir = stateDirectory
        self.enableNotifications = enableNotifications
        self.enableBackgroundAudio = enableBackgroundAudio
        if UserDefaults.standard.object(forKey: Self.bgKeepAlivePrefKey) == nil {
            self.backgroundKeepAliveEnabled = true
        } else {
            self.backgroundKeepAliveEnabled = UserDefaults.standard.bool(forKey: Self.bgKeepAlivePrefKey)
        }
        self.paymentRelayURL = UserDefaults.standard.string(forKey: Self.relayURLPrefKey) ?? ""
        self.paymentRelaySecret = vault.load(String.self, key: Self.relaySecretKey) ?? ""
        loadState()
        recoverInterruptedTasks()
        if enableNotifications {
            requestNotificationPermission()
        }
        if autoStartScheduler {
            startScheduler()
        }
    }

    deinit {
        schedulerTimer?.invalidate()
        handoffServer.stop()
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
        let seq = (loginSeq[slot] ?? 0) + 1
        loginSeq[slot] = seq
        let record = try await client.fetchUserInfo(session: session, slot: slot)
        guard loginSeq[slot] == seq else { return record }
        try keychain.save(session, key: "session:\(record.id)")
        accounts.removeAll { $0.slot == slot || $0.id == record.id }
        accounts.append(record)
        accounts.sort { $0.slot.rawValue < $1.slot.rawValue }
        saveState()
        setNotice("账号 \(slot.rawValue)（\(record.displayName)）登录成功")
        return record
    }

    private func verifiedAccount(for plan: BookingPlan, at index: Int) -> (AccountRecord, OfficialSession)? {
        guard index < plan.accountIds.count else { return nil }
        guard let expectedNos = plan.accountUserNos, index < expectedNos.count, !expectedNos[index].isEmpty else {
            return nil
        }
        let accountId = plan.accountIds[index]
        guard let acc = accounts.first(where: { $0.id == accountId }),
              let sess = session(for: accountId),
              acc.userNo == expectedNos[index] else { return nil }
        return (acc, sess)
    }

    func logout(slot: AccountSlot) {
        loginSeq[slot] = (loginSeq[slot] ?? 0) + 1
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
        var accountUserNos = [accA.userNo]
        if mode == .dual {
            guard let bId = accountBId, bId != accA.id,
                  let accB = accounts.first(where: { $0.id == bId }),
                  session(for: accB.id) != nil else {
                throw GatewayError("双账号协同需要两个已登录的不同账号")
            }
            guard accB.userNo != accA.userNo else {
                throw GatewayError("账号 A 与账号 B 登录的是同一个官方账号，不能用于双账号协同")
            }
            accountIds.append(accB.id)
            accountSlots.append(accB.slot)
            accountUserNos.append(accB.userNo)
        }

        let newUserSet = Set(accountUserNos.filter { !$0.isEmpty })
        if hasBlockingPlanOrUnknownTask(date: route.date, shiftId: route.shiftId, userNos: newUserSet, accountIds: Set(accountIds)) {
            throw GatewayError("该账号在当前日期和班次已有待执行计划或未核对的结果未知订单，请先核对后再试")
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
            accountUserNos: accountUserNos,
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
        if hasBlockingPlanOrUnknownTask(date: route.date, shiftId: route.shiftId, userNos: newUserSet, accountIds: Set(accountIds)) {
            throw GatewayError("该账号在当前日期和班次已有待执行计划或未核对的结果未知订单，请先核对后再试")
        }
        plans.insert(plan, at: 0)
        saveState()
        updateIdleTimer()
        scheduleOpeningReminder(for: plan)
        if isBackgroundKeepAliveRunning {
            setNotice("预约计划已保存（开放时间 \(BeijingTime.formatDateTime(plan.officialOpenAt))）；后台熄屏保活已开启，勿手动划掉 App 即可自动预约")
        } else {
            setNotice("预约计划已保存；请于 \(BeijingTime.formatDateTime(plan.officialOpenAt)) 前保持 App 在前台亮屏")
        }
        await tick()
    }

    func cancelPlan(_ planId: String) {
        guard let index = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
        plans[index].status = .cancelled
        plans[index].updatedAt = Date()
        if enableNotifications {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["open-\(planId)"])
        }
        saveState()
        updateIdleTimer()
        setNotice("预约计划已取消")
    }

    func acknowledgeUnknownTask(_ taskId: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId && $0.status == .resultUnknown }) else { return }
        for j in tasks[idx].orders.indices where tasks[idx].orders[j].status == .unknown {
            tasks[idx].orders[j].status = .failed
            tasks[idx].orders[j].error = "用户已核对官方账号，解除重复下单锁定"
        }
        let successCount = tasks[idx].orders.filter { $0.status == .success }.count
        tasks[idx].status = successCount > 0 ? .partialPaymentPending : .failed
        tasks[idx].updatedAt = Date()
        saveState()
        setNotice("已标记核对完成，现在可为该班次重新创建计划")
    }

    private func hasBlockingPlanOrUnknownTask(date: String, shiftId: String, userNos: Set<String>, accountIds: Set<String>) -> Bool {
        let overlaps: (BookingPlan) -> Bool = { existing in
            existing.date == date && existing.shiftId == shiftId && (
                !userNos.isDisjoint(with: Set((existing.accountUserNos ?? []).filter { !$0.isEmpty }))
                    || !accountIds.isDisjoint(with: Set(existing.accountIds))
            )
        }
        if plans.contains(where: { ($0.status == .scheduled || $0.status == .running) && overlaps($0) }) {
            return true
        }
        return tasks.contains { task in
            guard task.status == .resultUnknown || task.orders.contains(where: { $0.status == .unknown }),
                  let relatedPlan = plans.first(where: { $0.id == task.planId }) else { return false }
            return overlaps(relatedPlan)
        }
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

    func issueWeChatHandoffURL(for handoff: PaymentHandoffData) async throws -> (url: URL, isPublic: Bool) {
        let relay = paymentRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !relay.isEmpty {
            let url = try await client.createRemoteHandoffURL(relayBaseURL: relay, secret: paymentRelaySecret, handoff: handoff)
            return (url, true)
        }
        let url = try await handoffServer.issueURL(for: handoff)
        handoffKeepAliveUntil = Date().addingTimeInterval(3 * 60)
        updateIdleTimer()
        return (url, false)
    }

    func updateIdleTimer() {
        let hasActivePlan = plans.contains { $0.status == .scheduled || $0.status == .running }
        let hasActiveHandoff = handoffKeepAliveUntil.map { $0 > Date() } ?? false
        UIApplication.shared.isIdleTimerDisabled = hasActivePlan
        isKeepingAwake = hasActivePlan
        if enableBackgroundAudio && ((backgroundKeepAliveEnabled && hasActivePlan) || hasActiveHandoff) {
            keepAlive.start()
        } else {
            keepAlive.stop()
        }
        isBackgroundKeepAliveRunning = keepAlive.isRunning
    }

    func handleBecomeActive() {
        updateIdleTimer()
        Task { await tick() }
    }

    func tick() async {
        if let until = handoffKeepAliveUntil, until <= Date() {
            handoffKeepAliveUntil = nil
            updateIdleTimer()
        }
        guard !tickRunning else { return }
        tickRunning = true
        defer { tickRunning = false }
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
        guard !runningPlanIds.contains(planId), (retryAfter[planId] ?? .distantPast) <= Date() else { return }
        runningPlanIds.insert(planId)
        defer {
            runningPlanIds.remove(planId)
            updateIdleTimer()
        }

        guard let planIndex = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
        var plan = plans[planIndex]
        let retryDeadline = plan.officialOpenAt.addingTimeInterval(20 * 60)
        guard let (_, firstSession) = verifiedAccount(for: plan, at: 0) else {
            markPlanFailed(planId, error: "原绑定账号已退出、已切换或为旧版未绑定计划，请重新创建计划")
            return
        }

        let preflightStartedAt = Date()
        do {
            let status = try await client.bookingStatus(session: firstSession, plan: &plan)
            guard let liveIdx = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
            if plans[liveIdx].canMendCode != plan.canMendCode {
                updatePlanField(planId) { $0.canMendCode = plan.canMendCode }
            }
            if status == .waiting {
                if Date() >= retryDeadline {
                    let message = "已超过发车时间，官方仍未开放该班次预约"
                    markPlanFailed(planId, error: message)
                    sendLocalNotification(title: "班车预约未提交", body: message)
                    return
                }
                let delay: TimeInterval = Date() >= plan.officialOpenAt ? 0.25 : 1.0
                retryAfter[planId] = Date().addingTimeInterval(delay)
                return
            }
            retryAfter.removeValue(forKey: planId)
        } catch {
            guard plans.contains(where: { $0.id == planId && $0.status == .scheduled }) else { return }
            if let gw = error as? GatewayError, gw.retryable, Date() < retryDeadline {
                retryAfter[planId] = Date().addingTimeInterval(0.5)
                return
            }
            let message = Date() >= retryDeadline ? "已超过发车时间且持续网络异常，未提交预约" : error.localizedDescription
            markPlanFailed(planId, error: message)
            sendLocalNotification(title: "班车预约未提交", body: message)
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
            for index in plan.accountIds.indices {
                guard let (acc, sess) = verifiedAccount(for: plan, at: index) else {
                    throw GatewayError("原绑定账号已退出或已更换，未提交预约")
                }
                let prepared = try await client.prepareBooking(session: sess, account: acc, plan: plan)
                guard prepared.userNo == acc.userNo else {
                    throw GatewayError("当前会话对应的官方账号与计划绑定账号不一致，已中止提交")
                }
                preparedList.append(prepared)
            }

            guard Date() < retryDeadline else {
                throw GatewayError("已超过发车时间，未提交预约")
            }

            // Re-check status synchronously on MainActor right before entering RUNNING to honor user cancellation.
            guard let liveIdx = plans.firstIndex(where: { $0.id == planId && $0.status == .scheduled }) else { return }
            plans[liveIdx].status = .running
            plans[liveIdx].updatedAt = Date()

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

            var cachedSeats = seats
            var didRefreshOnConflict = false
            var usedSeqs = Set<Int>()
            var lastError: Error?

            for (index, accountId) in plan.accountIds.enumerated() {
                guard let (acc, sess) = verifiedAccount(for: plan, at: index) else {
                    lastError = GatewayError("原绑定账号已退出或已更换")
                    continue
                }
                var blocked = usedSeqs
                var currentSeat: SeatInfo?
                if plan.seatMode == .auto {
                    currentSeat = SeatRanking.rankSeats(seats: cachedSeats, plan: plan, blockedSeqs: blocked).first
                    if currentSeat == nil && !didRefreshOnConflict {
                        didRefreshOnConflict = true
                        if let refreshed = try? await client.fetchSeats(
                            session: sess,
                            vehicleId: plan.vehicleId,
                            shiftId: plan.shiftId,
                            shiftDirection: plan.shiftDirection,
                            date: plan.date,
                            startSiteId: plan.startSiteId,
                            endSiteId: plan.endSiteId
                        ) {
                            cachedSeats = refreshed
                            currentSeat = SeatRanking.rankSeats(seats: cachedSeats, plan: plan, blockedSeqs: blocked).first
                        }
                    }
                } else {
                    currentSeat = initialSelected[index]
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

                var conflictRetries = 0
                let maxConflictRetries = 5

                while true {
                    guard Date() < retryDeadline else {
                        let err = GatewayError("已超过发车时间，未提交预约")
                        orderRecord.status = .failed
                        orderRecord.error = err.localizedDescription
                        orderRecord.updatedAt = Date()
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        lastError = err
                        break
                    }
                    guard let (liveAcc, liveSess) = verifiedAccount(for: plan, at: index) else {
                        let err = GatewayError("账号已退出或已更换，已停止提交")
                        orderRecord.status = .failed
                        orderRecord.error = err.localizedDescription
                        orderRecord.updatedAt = Date()
                        replaceOrder(in: &task, order: orderRecord)
                        updateTask(task)
                        lastError = err
                        break
                    }
                    orderRecord.status = .submitting
                    orderRecord.submittedAt = Date()
                    orderRecord.updatedAt = Date()
                    replaceOrder(in: &task, order: orderRecord)
                    updateTask(task)

                    do {
                        let result = try await client.book(session: liveSess, account: liveAcc, plan: plan, seat: seat, prepared: preparedList[index])
                        orderRecord.status = .success
                        orderRecord.orderId = result.orderId
                        orderRecord.fareFen = result.fareFen
                        orderRecord.paymentError = result.paymentError
                        if let handoff = result.paymentHandoff {
                            let validUrl = OfficialClient.isTrustedPaymentURL(handoff.paymentUrl)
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
                        if plan.seatMode == .auto && SeatRanking.isSeatConflict(error) && conflictRetries < maxConflictRetries {
                            conflictRetries += 1
                            blocked.insert(seat.seq)
                            usedSeqs.insert(seat.seq)
                            var nextSeat = SeatRanking.rankSeats(seats: cachedSeats, plan: plan, blockedSeqs: blocked).first
                            if (conflictRetries >= 2 || nextSeat == nil) && !didRefreshOnConflict {
                                didRefreshOnConflict = true
                                if let refreshed = try? await client.fetchSeats(
                                    session: sess,
                                    vehicleId: plan.vehicleId,
                                    shiftId: plan.shiftId,
                                    shiftDirection: plan.shiftDirection,
                                    date: plan.date,
                                    startSiteId: plan.startSiteId,
                                    endSiteId: plan.endSiteId
                                ) {
                                    cachedSeats = refreshed
                                    nextSeat = SeatRanking.rankSeats(seats: cachedSeats, plan: plan, blockedSeqs: blocked).first
                                }
                            }
                            if let nextSeat {
                                seat = nextSeat
                                orderRecord.seat = nextSeat
                                orderRecord.selectionReason = "自动选座（冲突回退）：\(nextSeat.selectionPreference?.label ?? "当前可用座位")"
                                orderRecord.updatedAt = Date()
                                continue
                            }
                        }
                        let unknown = (error as? GatewayError)?.resultUnknown == true
                        if unknown { usedSeqs.insert(seat.seq) }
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
            if let tIdx = tasks.firstIndex(where: { $0.id == task.id }) {
                tasks[tIdx] = task
            }
            if let pIdx = plans.firstIndex(where: { $0.id == planId }) {
                plans[pIdx].status = (successCount > 0 && !hasUnknown) ? .completed : .failed
                plans[pIdx].error = hasUnknown ? (lastError?.localizedDescription ?? "部分或全部订单结果未知，请前往官方账号核对") : lastError?.localizedDescription
                plans[pIdx].updatedAt = Date()
            }
            saveState()

            if successCount > 0 {
                let seatsDesc = task.orders.filter { $0.status == .success }.map { "\($0.slot.rawValue):\($0.seat.label)" }.joined(separator: " / ")
                setNotice("预约成功（\(seatsDesc)），请前往“计划与订单”手动付款")
                sendLocalNotification(title: "班车预约成功！", body: "\(plan.routeLabel)（\(seatsDesc)），请立即打开 App 完成支付。")
            } else {
                setNotice("预约失败：\(lastError?.localizedDescription ?? "未知错误")", error: true)
                sendLocalNotification(title: "班车预约失败", body: lastError?.localizedDescription ?? "请检查订单详情")
            }
        } catch {
            if let current = plans.first(where: { $0.id == planId }), current.status == .scheduled,
               let gw = error as? GatewayError, gw.retryable, Date() < retryDeadline {
                retryAfter[planId] = Date().addingTimeInterval(0.5)
                return
            }
            if plans.contains(where: { $0.id == planId && $0.status != .cancelled }) {
                markPlanFailed(planId, error: error.localizedDescription)
                sendLocalNotification(title: "班车预约失败", body: error.localizedDescription)
            }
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

    func recoverInterruptedTasks() {
        var changed = false
        for i in tasks.indices where tasks[i].status == .running {
            for j in tasks[i].orders.indices {
                if tasks[i].orders[j].status == .submitting {
                    tasks[i].orders[j].status = .unknown
                    tasks[i].orders[j].error = "App 中断重启，请前往官方账号核对是否已下单"
                } else if tasks[i].orders[j].status == .preparing {
                    tasks[i].orders[j].status = .failed
                    tasks[i].orders[j].error = "App 中断重启，预约尚未提交"
                }
            }
            let hasUnknown = tasks[i].orders.contains { $0.status == .unknown }
            let successCount = tasks[i].orders.filter { $0.status == .success }.count
            let expectedCount = plans.first(where: { $0.id == tasks[i].planId })?.accountIds.count ?? max(tasks[i].orders.count, 1)
            if hasUnknown {
                tasks[i].status = .resultUnknown
            } else if successCount == 0 {
                tasks[i].status = .failed
            } else if successCount < expectedCount {
                tasks[i].status = .partialPaymentPending
            } else {
                tasks[i].status = .paymentPending
            }
            tasks[i].updatedAt = Date()
            changed = true
        }
        for i in plans.indices where plans[i].status == .running {
            if let related = tasks.first(where: { $0.planId == plans[i].id }) {
                plans[i].status = (related.status == .paymentPending || related.status == .partialPaymentPending) ? .completed : .failed
                plans[i].error = related.status == .paymentPending ? nil : (related.error ?? "App 中断重启，请前往官方账号核对是否已下单")
            } else {
                plans[i].status = .failed
                plans[i].error = "App 中断重启，预约未完成"
            }
            plans[i].updatedAt = Date()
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
        guard enableNotifications else { return }
        let remindAt = plan.officialOpenAt.addingTimeInterval(-180)
        guard remindAt > Date() else { return }
        let content = UNMutableNotificationContent()
        content.title = "班车即将开放预约"
        content.body = isBackgroundKeepAliveRunning
            ? "\(plan.routeLabel) 将于 \(BeijingTime.formatDateTime(plan.officialOpenAt)) 开放，后台保活运行中，即将自动预约（请勿划掉 App）。"
            : "\(plan.routeLabel) 将于 \(BeijingTime.formatDateTime(plan.officialOpenAt)) 开放，请立即打开 App 保持亮屏等待。"
        content.sound = .default
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: remindAt)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: "open-\(plan.id)", content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    private func sendLocalNotification(title: String, body: String) {
        guard enableNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "evt-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

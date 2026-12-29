import Foundation
import Combine
import UserNotifications

@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var userInfo: LibraryUserInfo?
    @Published private(set) var floors: [LibraryFloor] = []
    @Published var selectedFloorId: Int?
    @Published var selectedRoomId: Int?
    @Published private(set) var seats: [LibrarySeat] = []
    @Published private(set) var floorplanImages: [Int: Data] = [:]
    @Published private(set) var isLoadingFloorplan = false
    @Published private(set) var studyRoomKinds: [LibraryStudyRoomKind] = []
    @Published private(set) var studyRooms: [LibraryStudyRoom] = []
    @Published private(set) var myReservations: [LibraryReservationItem] = []
    @Published private(set) var plans: [LibraryPlan] = []
    @Published private(set) var records: [LibraryExecutionRecord] = []
    @Published private(set) var favoriteSeatKeys: Set<String> = []
    @Published private(set) var companions: [LibraryCompanion] = []
    @Published private(set) var isLoadingMenu = false
    @Published private(set) var isLoadingSeats = false
    @Published private(set) var isLoadingStudyRooms = false
    @Published private(set) var isSubmitting = false
    @Published private(set) var statusMessage = ""
    @Published private(set) var isError = false
    @Published private(set) var needsLibraryAuth = false
    @Published private(set) var serverClockOffsetSeconds: TimeInterval = 0

    let client: LibraryClient
    var onKeepAliveDemandChanged: (() -> Void)?
    var hasPendingScheduledPlan: Bool {
        plans.contains { [.scheduled, .prewarming, .running].contains($0.status) }
    }
    var activePlanCount: Int { plans.filter { [.scheduled, .prewarming, .running].contains($0.status) }.count }

    private let authProvider: WebVPNAuthProviding
    private let stateURL: URL
    private let autoStartScheduler: Bool
    private let enableNotifications: Bool
    private var cachedToken: String?
    private var seatLoadSequence = 0
    private var loadingFloorplanRoomIds = Set<Int>()
    private var timer: Timer?
    private var runningPlanIds = Set<String>()
    private var prewarmTasks: [String: Task<LibraryPublicKey?, Never>] = [:]
    private var prefetchedKeys: [String: LibraryPublicKey] = [:]
    private var activeSubmissionCount = 0
    private var previousPendingState = false
    /// Only one scheduled plan for the signed-in account may be submitting at a
    /// time. The official API rejects a second reservation while the previous
    /// one for the same account is still settling, so back-to-back segments are
    /// queued instead of fired concurrently.
    private var activeSeatSubmissionPlanId: String?

    private struct PersistedState: Codable {
        var plans: [LibraryPlan]
        var records: [LibraryExecutionRecord]
        var favoriteSeatKeys: Set<String>
        var companions: [LibraryCompanion]
    }

    init(authProvider: WebVPNAuthProviding, client: LibraryClient = LibraryClient(), stateDirectory: URL? = nil, autoStartScheduler: Bool = true, enableNotifications: Bool = true) {
        self.authProvider = authProvider
        self.client = client
        self.autoStartScheduler = autoStartScheduler
        self.enableNotifications = enableNotifications
        let directory = stateDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        stateURL = directory.appendingPathComponent("library-workbench-state.json")
        self.client.onCookiesRefreshed = { [weak self] merged in
            Task { @MainActor in
                self?.authProvider.updateWebVPNCookieIfRefreshed(merged)
            }
        }
        if FileManager.default.fileExists(atPath: stateURL.path) {
            if let data = try? Data(contentsOf: stateURL),
               let state = try? JSONDecoder().decode(PersistedState.self, from: data) {
                plans = state.plans
                records = Array(state.records.suffix(100))
                favoriteSeatKeys = state.favoriteSeatKeys
                companions = state.companions
                recoverInterruptedPlans()
            } else {
                let backupName = "library-workbench-state.corrupt-\(Int(Date().timeIntervalSince1970)).json"
                let backupURL = stateURL.deletingLastPathComponent().appendingPathComponent(backupName)
                try? FileManager.default.copyItem(at: stateURL, to: backupURL)
                statusMessage = "图书馆本地记录读取失败，已备份损坏文件并使用空状态"
                isError = true
            }
        }
        previousPendingState = hasPendingScheduledPlan
        if enableNotifications {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        if autoStartScheduler { updateScheduler() }
    }

    deinit {
        timer?.invalidate()
    }

    func ensureSession() async throws -> (cookieHeader: String, user: LibraryUserInfo) {
        if !(await authProvider.refreshWebVPNSessionIfNeeded()) {
            DebugLog.warn("LIB-STORE", "ensureSession: refreshWebVPNSessionIfNeeded=false")
            needsLibraryAuth = true
            throw LibraryError.authRequired
        }
        guard let session = authProvider.webVPNSession, !session.cookieHeader.isEmpty else {
            DebugLog.warn("LIB-STORE", "ensureSession: webVPNSession 为空")
            needsLibraryAuth = true
            throw LibraryError.authRequired
        }
        do {
            let result = try await client.fetchUserInfo(cookieHeader: session.cookieHeader)
            guard !result.user.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                DebugLog.warn("LIB-STORE", "ensureSession: fetchUserInfo 返回空 token，触发 CAS 引导")
                throw LibraryError.tokenExpired
            }
            userInfo = result.user
            cachedToken = result.user.token
            needsLibraryAuth = false
            DebugLog.info("LIB-STORE", "ensureSession: ok accNo=\(result.user.accNo) hasToken=true")
            if let serverDate = result.serverDate {
                serverClockOffsetSeconds = min(30, max(-30, serverDate.timeIntervalSinceNow))
            }
            return (session.cookieHeader, result.user)
        } catch LibraryError.authRequired, LibraryError.tokenExpired {
            DebugLog.warn("LIB-STORE", "ensureSession: fetchUserInfo 需认证，尝试 bootstrapCASLogin")
            // Try silent CAS SSO handshake first so WebVPN users don't have to re-authenticate manually.
            do {
                let bootstrappedCookie = try await client.bootstrapCASLogin(cookieHeader: session.cookieHeader)
                if bootstrappedCookie != session.cookieHeader {
                    authProvider.updateWebVPNCookieIfRefreshed(bootstrappedCookie)
                }
                let result = try await client.fetchUserInfo(cookieHeader: bootstrappedCookie)
                guard !result.user.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    DebugLog.error("LIB-STORE", "ensureSession: CAS 引导后仍返回空 token")
                    throw LibraryError.authRequired
                }
                userInfo = result.user
                cachedToken = result.user.token
                needsLibraryAuth = false
                DebugLog.info("LIB-STORE", "ensureSession: CAS 引导成功 accNo=\(result.user.accNo)")
                if let serverDate = result.serverDate {
                    serverClockOffsetSeconds = min(30, max(-30, serverDate.timeIntervalSinceNow))
                }
                return (bootstrappedCookie, result.user)
            } catch is CancellationError {
                throw CancellationError()
            } catch LibraryError.network(let message) {
                DebugLog.error("LIB-STORE", "ensureSession: CAS 引导网络失败 \(message)")
                throw LibraryError.network(message)
            } catch LibraryError.authRequired, LibraryError.tokenExpired {
                DebugLog.error("LIB-STORE", "ensureSession: CAS 引导后仍需认证")
                needsLibraryAuth = true
                throw LibraryError.authRequired
            } catch {
                DebugLog.error("LIB-STORE", "ensureSession: CAS 引导异常 \(error.localizedDescription)")
                needsLibraryAuth = true
                throw LibraryError.authRequired
            }
        }
    }

    func markLibraryAuthenticated(user: LibraryUserInfo) {
        userInfo = user
        cachedToken = user.token
        needsLibraryAuth = false
        setNotice("图书馆已授权登录")
    }

    func refreshOverview() async {
        isLoadingMenu = true
        defer { isLoadingMenu = false }
        do {
            let auth = try await ensureSession()
            let range = Self.reservationQueryDateRange()
            async let floorResult = client.fetchSeatMenu(cookieHeader: auth.cookieHeader, token: auth.user.token)
            async let kindResult = client.fetchRoomMenu(cookieHeader: auth.cookieHeader, token: auth.user.token)
            async let reservationResult = client.fetchMyReservations(beginDate: range.begin, endDate: range.end, cookieHeader: auth.cookieHeader, token: auth.user.token)
            floors = try await floorResult
            studyRoomKinds = try await kindResult
            myReservations = (try? await reservationResult) ?? []
            if selectedFloorId == nil { selectedFloorId = floors.first?.id }
            if selectedRoomId == nil { selectedRoomId = floors.first?.children.first?.id }
            setNotice("图书馆信息已更新")
        } catch {
            if Self.isCancellation(error) { return }
            setNotice(error.localizedDescription, error: true)
        }
    }

    func loadSeats(roomId: Int, date: String) async {
        seatLoadSequence += 1
        let sequence = seatLoadSequence
        isLoadingSeats = true
        async let floorplanTask: Void = loadFloorplan(roomId: roomId)
        do {
            let auth = try await ensureSession()
            let result = try await client.fetchSeats(roomId: roomId, date: date, cookieHeader: auth.cookieHeader, token: auth.user.token)
            if sequence == seatLoadSequence {
                seats = result
                if isError { setNotice("") }
            }
        } catch {
            if sequence == seatLoadSequence && !Self.isCancellation(error) {
                setNotice(error.localizedDescription, error: true)
            }
        }
        _ = await floorplanTask
        if sequence == seatLoadSequence { isLoadingSeats = false }
    }

    func loadFloorplan(roomId: Int) async {
        guard floorplanImages[roomId] == nil, loadingFloorplanRoomIds.insert(roomId).inserted else { return }
        isLoadingFloorplan = true
        defer {
            loadingFloorplanRoomIds.remove(roomId)
            isLoadingFloorplan = !loadingFloorplanRoomIds.isEmpty
        }
        do {
            let auth = try await ensureSession()
            floorplanImages[roomId] = try await client.fetchFloorplanImageData(roomId: roomId, cookieHeader: auth.cookieHeader, token: auth.user.token)
        } catch { }
    }

    func loadStudyRooms(kindId: Int, date: String) async {
        isLoadingStudyRooms = true
        defer { isLoadingStudyRooms = false }
        do {
            let auth = try await ensureSession()
            studyRooms = try await client.fetchStudyRooms(kindId: kindId, date: date, cookieHeader: auth.cookieHeader, token: auth.user.token)
            if isError { setNotice("") }
        } catch {
            if Self.isCancellation(error) { return }
            setNotice(error.localizedDescription, error: true)
        }
    }

    func searchMembers(keyword: String) async throws -> [LibraryMemberCandidate] {
        let auth = try await ensureSession()
        return try await client.searchMembers(keyword: keyword, cookieHeader: auth.cookieHeader, token: auth.user.token)
    }

    func addCompanion(_ member: LibraryMemberCandidate) {
        guard !companions.contains(where: { $0.accNo == member.accNo }) else { return }
        companions.append(LibraryCompanion(accNo: member.accNo, logonName: member.logonName, trueName: member.trueName))
        persist()
    }

    func removeCompanion(accNo: Int) { companions.removeAll { $0.accNo == accNo }; persist() }
    func toggleFavoriteSeat(roomId: Int, devId: Int) {
        let key = "\(roomId):\(devId)"
        if !favoriteSeatKeys.insert(key).inserted { favoriteSeatKeys.remove(key) }
        persist()
    }
    func isFavoriteSeat(roomId: Int, devId: Int) -> Bool { favoriteSeatKeys.contains("\(roomId):\(devId)") }

    func bookSeatNow(roomId: Int, roomName: String, labName: String, date: String, startTime: String, endTime: String, candidateSeats: [LibrarySeatCandidate], allowSameRoomFallback: Bool, memo: String = "") async -> LibraryExecutionRecord {
        let record = await executeSeat(roomId: roomId, roomName: roomName, labName: labName, date: date, startTime: startTime, endTime: endTime, candidates: candidateSeats, allowFallback: allowSameRoomFallback, memo: memo, planId: nil, publicKey: nil)
        append(record)
        return record
    }

    func bookSeatSegmentsNow(roomId: Int, roomName: String, labName: String, date: String, segments: [LibraryTimeSegment], candidateSeats: [LibrarySeatCandidate], allowSameRoomFallback: Bool, memo: String = "") async -> [LibraryExecutionRecord] {
        guard !segments.isEmpty else { return [] }
        var results: [LibraryExecutionRecord] = []
        for segment in segments {
            let record = await executeSeat(roomId: roomId, roomName: roomName, labName: labName, date: date, startTime: segment.startTime, endTime: segment.endTime, candidates: candidateSeats, allowFallback: allowSameRoomFallback, memo: memo, planId: nil, publicKey: nil)
            append(record)
            results.append(record)
        }
        let okCount = results.filter(\.success).count
        if okCount == results.count {
            setNotice("已完成全部 \(okCount) 段连续预约")
        } else if okCount > 0 {
            let firstErr = results.first(where: { !$0.success })?.message ?? "部分时段未成功"
            setNotice("已成功 \(okCount)/\(results.count) 段：\(firstErr)", error: true)
        } else if let firstErr = results.first?.message {
            setNotice(firstErr, error: true)
        }
        return results
    }

    func scheduleSeatPlan(roomId: Int, roomName: String, labName: String, targetDate: String, startTime: String, endTime: String, candidateSeats: [LibrarySeatCandidate], allowSameRoomFallback: Bool, memo: String = "") throws -> LibraryPlan {
        let plan = try newPlan(kind: .seat, targetDate: targetDate, startTime: startTime, endTime: endTime, roomId: roomId, roomName: roomName, labName: labName, candidateSeats: candidateSeats, allowSameRoomFallback: allowSameRoomFallback, memo: memo)
        plans.append(plan); persist(); notifyPendingChange(); return plan
    }

    func scheduleSeatPlans(roomId: Int, roomName: String, labName: String, targetDate: String, segments: [LibraryTimeSegment], candidateSeats: [LibrarySeatCandidate], allowSameRoomFallback: Bool, memo: String = "") throws -> [LibraryPlan] {
        guard !segments.isEmpty else { return [] }
        let created = try segments.map { segment in
            try newPlan(kind: .seat, targetDate: targetDate, startTime: segment.startTime, endTime: segment.endTime, roomId: roomId, roomName: roomName, labName: labName, candidateSeats: candidateSeats, allowSameRoomFallback: allowSameRoomFallback, memo: memo)
        }
        plans.append(contentsOf: created)
        persist()
        notifyPendingChange()
        return created
    }

    func bookStudyRoomNow(kindId: Int, room: LibraryStudyRoom, date: String, startTime: String, endTime: String, memberAccNos: [Int], memberNames: [String], theme: String, memo: String) async -> LibraryExecutionRecord {
        let record = await executeStudyRoom(room: room, date: date, startTime: startTime, endTime: endTime, memberAccNos: memberAccNos, memberNames: memberNames, theme: theme, memo: memo, planId: nil)
        append(record); return record
    }

    func scheduleStudyRoomPlan(kindId: Int, room: LibraryStudyRoom, targetDate: String, startTime: String, endTime: String, memberAccNos: [Int], memberNames: [String], theme: String, memo: String) throws -> LibraryPlan {
        var plan = try newPlan(kind: .studyRoom, targetDate: targetDate, startTime: startTime, endTime: endTime, roomId: room.devId, roomName: room.roomName, labName: room.labName, candidateSeats: [], allowSameRoomFallback: false, memo: memo)
        plan.studyKindId = kindId; plan.memberAccNos = memberAccNos; plan.memberNames = memberNames; plan.theme = theme
        plans.append(plan); persist(); notifyPendingChange(); return plan
    }

    func cancelPlan(id: String) {
        guard let index = plans.firstIndex(where: { $0.id == id }), plans[index].status == .scheduled || plans[index].status == .prewarming else { return }
        plans[index].status = .cancelled; plans[index].statusMessage = "已取消"; persist(); notifyPendingChange()
    }
    func clearCompletedHistory() { records.removeAll(); persist() }
    func refreshMyReservations() async {
        do {
            let auth = try await ensureSession()
            let range = Self.reservationQueryDateRange()
            myReservations = try await client.fetchMyReservations(beginDate: range.begin, endDate: range.end, cookieHeader: auth.cookieHeader, token: auth.user.token)
            if isError { setNotice("") }
        } catch {
            if Self.isCancellation(error) { return }
            setNotice(error.localizedDescription, error: true)
        }
    }
    func endReservationEarly(uuid: String) async { await reservationAction(uuid: uuid, early: true) }
    func cancelReservation(uuid: String) async { await reservationAction(uuid: uuid, early: false) }
    func handleBecomeActive() { tickScheduler() }
    func setNotice(_ text: String, error: Bool = false) { statusMessage = text; isError = error }

    private func newPlan(kind: LibraryPlanKind, targetDate: String, startTime: String, endTime: String, roomId: Int, roomName: String, labName: String, candidateSeats: [LibrarySeatCandidate], allowSameRoomFallback: Bool, memo: String) throws -> LibraryPlan {
        guard let opening = LibraryOpeningRule.openingDate(forTargetDate: targetDate) else {
            throw LibraryError.invalidResponse(detail: "开放时间解析失败")
        }
        return LibraryPlan(id: UUID().uuidString, kind: kind, targetDate: targetDate, startTime: startTime, endTime: endTime, roomId: roomId, roomName: roomName, labName: labName, studyKindId: nil, candidateSeats: candidateSeats, memberAccNos: [], memberNames: [], theme: "", memo: memo, allowSameRoomFallback: allowSameRoomFallback, plannedOpeningAt: opening, status: .scheduled, statusMessage: "等待开放", createdAt: Date())
    }

    private func updateScheduler() {
        guard autoStartScheduler else { return }
        if hasPendingScheduledPlan {
            guard timer == nil else { return }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tickScheduler() }
            }
        } else { timer?.invalidate(); timer = nil }
    }
    private func tickScheduler() {
        let now = Date().addingTimeInterval(serverClockOffsetSeconds)
        var startedOne = false
        for plan in plans where plan.status == .scheduled || plan.status == .prewarming {
            let remaining = plan.plannedOpeningAt.timeIntervalSince(now)
            if remaining <= 120 && plan.status == .scheduled { prewarm(planId: plan.id) }
            // Same account: serialize submissions so multi-segment plans do not
            // race each other into "已有预约" rejections at 00:00. Prewarming for
            // the remaining segments still runs; only `run` is queued.
            if !startedOne, remaining <= -0.05, !runningPlanIds.contains(plan.id), activeSeatSubmissionPlanId == nil {
                run(planId: plan.id)
                startedOne = true
            }
        }
    }
    private func prewarm(planId: String) {
        guard prewarmTasks[planId] == nil,
              let index = plans.firstIndex(where: { $0.id == planId }) else { return }
        plans[index].status = .prewarming; plans[index].statusMessage = "正在预热"; persist(); notifyPendingChange()
        prewarmTasks[planId] = Task { @MainActor [weak self] in
            guard let self else { return nil }
            defer { self.prewarmTasks.removeValue(forKey: planId) }
            guard await self.authProvider.refreshWebVPNSessionIfNeeded(),
                  let auth = try? await self.ensureSession() else { return nil }
            if let key = try? await self.client.fetchPublicKey(cookieHeader: auth.cookieHeader, token: auth.user.token) {
                self.prefetchedKeys[planId] = key.key
                if let date = key.serverDate { self.serverClockOffsetSeconds = min(30, max(-30, date.timeIntervalSinceNow)) }
                return key.key
            }
            return nil
        }
    }
    private func run(planId: String) {
        guard runningPlanIds.insert(planId).inserted, let index = plans.firstIndex(where: { $0.id == planId }) else { return }
        activeSeatSubmissionPlanId = planId
        plans[index].status = .running; plans[index].statusMessage = "执行中"; persist(); notifyPendingChange()
        let plan = plans[index]
        Task {
            var resolvedKey = prefetchedKeys[plan.id]
            if resolvedKey == nil, let prewarmTask = prewarmTasks[plan.id] {
                resolvedKey = await prewarmTask.value
            }
            let record: LibraryExecutionRecord
            if plan.kind == .seat {
                record = await executeSeat(roomId: plan.roomId, roomName: plan.roomName, labName: plan.labName, date: plan.targetDate, startTime: plan.startTime, endTime: plan.endTime, candidates: plan.candidateSeats, allowFallback: plan.allowSameRoomFallback, memo: plan.memo, planId: plan.id, publicKey: resolvedKey)
            } else {
                let room = await scheduledStudyRoom(for: plan)
                if let room = room {
                    record = await executeStudyRoom(room: room, date: plan.targetDate, startTime: plan.startTime, endTime: plan.endTime, memberAccNos: plan.memberAccNos, memberNames: plan.memberNames, theme: plan.theme, memo: plan.memo, planId: plan.id)
                } else {
                    record = makeRecord(planId: plan.id, kind: plan.kind, date: plan.targetDate, start: plan.startTime, end: plan.endTime, room: plan.roomName, assigned: "", success: false, message: "研讨间信息已失效")
                }
            }
            append(record)
            if let current = plans.firstIndex(where: { $0.id == planId }) { plans[current].status = record.success ? .completed : .failed; plans[current].statusMessage = record.message }
            runningPlanIds.remove(planId); prefetchedKeys.removeValue(forKey: planId); prewarmTasks.removeValue(forKey: planId)
            if activeSeatSubmissionPlanId == planId { activeSeatSubmissionPlanId = nil }
            persist(); notifyPendingChange()
            // Let the next queued segment start immediately instead of waiting for the timer tick.
            tickScheduler()
            await refreshMyReservations()
        }
    }

    private func beginSubmission() {
        activeSubmissionCount += 1
        isSubmitting = true
    }

    private func endSubmission() {
        activeSubmissionCount = max(0, activeSubmissionCount - 1)
        isSubmitting = activeSubmissionCount > 0
    }

    /// Official reservation endpoint rejects a second request while the previous
    /// one for the same account is still settling, or when the account already
    /// has a reservation in the same window. When booking several segments for
    /// one account, retry the same candidate briefly before giving up.
    static func isTransientExistingReservation(_ error: Error) -> Bool {
        guard let libraryError = error as? LibraryError else { return false }
        let message: String
        switch libraryError {
        case .apiError(_, let value), .seatUnavailable(let value): message = value
        default: return false
        }
        let keywords = ["已有预约", "已经有预约", "已有有效预约", "已存在预约", "已有未结束", "已有未完成", "操作频繁", "请求过于频繁", "稍后再试"]
        return keywords.contains { message.contains($0) }
    }

    private static let transientReservationRetryLimit = 4
    private static let transientReservationRetryDelayNanoseconds: UInt64 = 350_000_000

    private func executeSeat(roomId: Int, roomName: String, labName: String, date: String, startTime: String, endTime: String, candidates: [LibrarySeatCandidate], allowFallback: Bool, memo: String, planId: String?, publicKey: LibraryPublicKey?) async -> LibraryExecutionRecord {
        beginSubmission(); defer { endSubmission() }
        let beginTimestamp = Self.formatTimestamp(date: date, time: startTime)
        let endTimestamp = Self.formatTimestamp(date: date, time: endTime)
        do {
            let auth = try await ensureSession()
            var key = publicKey
            var tried = Set<Int>()
            var lastConflict = "预约冲突"
            for candidate in candidates {
                tried.insert(candidate.devId)
                var retries = 0
                while true {
                    do {
                        if key == nil { key = try await client.fetchPublicKey(cookieHeader: auth.cookieHeader, token: auth.user.token).key }
                        let response = try await client.reserveSeat(accNo: auth.user.accNo, devId: candidate.devId, beginTime: beginTimestamp, endTime: endTimestamp, memo: memo, publicKey: key, cookieHeader: auth.cookieHeader, token: auth.user.token)
                        return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: candidate.devName, success: true, uuid: response.uuid, message: response.message, reason: "优先座位")
                    } catch let error as LibraryError where error.isRetryableSeatConflict {
                        lastConflict = error.localizedDescription
                        break
                    } catch let error as LibraryError where Self.isTransientExistingReservation(error) && retries < Self.transientReservationRetryLimit {
                        // Previous segment for this account may still be settling.
                        retries += 1
                        try? await Task.sleep(nanoseconds: Self.transientReservationRetryDelayNanoseconds)
                        if Task.isCancelled {
                            return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: candidate.devName, success: false, message: "已取消")
                        }
                        continue
                    } catch {
                        return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: candidate.devName, success: false, message: error.localizedDescription)
                    }
                }
            }
            if allowFallback {
                let fresh = try await client.fetchSeats(roomId: roomId, date: date, cookieHeader: auth.cookieHeader, token: auth.user.token)
                let anchor = candidates.first
                let fallback = LibraryOpeningRule.nearestFallbackSeats(from: fresh, excludingDevIds: tried, anchorX: anchor?.xPercent, anchorY: anchor?.yPercent, anchorName: anchor?.devName, beginTime: beginTimestamp, endTime: endTimestamp)
                for seat in fallback.prefix(4) {
                    var retries = 0
                    while true {
                        do {
                            if key == nil { key = try await client.fetchPublicKey(cookieHeader: auth.cookieHeader, token: auth.user.token).key }
                            let response = try await client.reserveSeat(accNo: auth.user.accNo, devId: seat.devId, beginTime: beginTimestamp, endTime: endTimestamp, memo: memo, publicKey: key, cookieHeader: auth.cookieHeader, token: auth.user.token)
                            return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: seat.devName, success: true, uuid: response.uuid, message: response.message, fallback: true, reason: "同室最近空位")
                        } catch let error as LibraryError where error.isRetryableSeatConflict {
                            lastConflict = error.localizedDescription
                            break
                        } catch let error as LibraryError where Self.isTransientExistingReservation(error) && retries < Self.transientReservationRetryLimit {
                            retries += 1
                            try? await Task.sleep(nanoseconds: Self.transientReservationRetryDelayNanoseconds)
                            if Task.isCancelled {
                                return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: seat.devName, success: false, message: "已取消", fallback: true, reason: "同室最近空位")
                            }
                            continue
                        } catch {
                            return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: seat.devName, success: false, message: error.localizedDescription, fallback: true, reason: "同室最近空位")
                        }
                    }
                }
            }
            return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: "", success: false, message: lastConflict)
        } catch { return makeRecord(planId: planId, kind: .seat, date: date, start: startTime, end: endTime, room: roomName, assigned: "", success: false, message: error.localizedDescription) }
    }

    private func executeStudyRoom(room: LibraryStudyRoom, date: String, startTime: String, endTime: String, memberAccNos: [Int], memberNames: [String], theme: String, memo: String, planId: String?) async -> LibraryExecutionRecord {
        beginSubmission(); defer { endSubmission() }
        let beginTimestamp = Self.formatTimestamp(date: date, time: startTime)
        let endTimestamp = Self.formatTimestamp(date: date, time: endTime)
        do {
            let auth = try await ensureSession()
            let response = try await client.reserveStudyRoom(accNo: auth.user.accNo, memberAccNos: memberAccNos, devId: room.devId, beginTime: beginTimestamp, endTime: endTimestamp, theme: theme, memo: memo, cookieHeader: auth.cookieHeader, token: auth.user.token)
            return makeRecord(planId: planId, kind: .studyRoom, date: date, start: startTime, end: endTime, room: room.roomName, assigned: memberNames.joined(separator: "、"), success: true, uuid: response.uuid, message: response.message)
        } catch { return makeRecord(planId: planId, kind: .studyRoom, date: date, start: startTime, end: endTime, room: room.roomName, assigned: memberNames.joined(separator: "、"), success: false, message: error.localizedDescription) }
    }

    private func recoverInterruptedPlans(now: Date = Date()) {
        var changed = false
        for index in plans.indices {
            if plans[index].status == .running {
                plans[index].status = .failed
                plans[index].statusMessage = "应用中断，请核实官方预约记录"
                changed = true
            } else if plans[index].status == .prewarming {
                if plans[index].plannedOpeningAt > now {
                    plans[index].status = .scheduled
                    plans[index].statusMessage = "等待开放"
                } else {
                    plans[index].status = .failed
                    plans[index].statusMessage = "预热中断，请核实官方预约记录"
                }
                changed = true
            }
        }
        if changed { persist() }
    }

    private static func formatTimestamp(date: String, time: String) -> String {
        let trimmedTime = time.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTime.contains(" ") { return trimmedTime }
        let parts = trimmedTime.split(separator: ":")
        let normalizedTime: String
        if parts.count == 2 {
            normalizedTime = "\(trimmedTime):00"
        } else {
            normalizedTime = trimmedTime
        }
        return "\(date.trimmingCharacters(in: .whitespacesAndNewlines)) \(normalizedTime)"
    }

    private static func reservationQueryDateRange(now: Date = Date()) -> (begin: String, end: String) {
        let begin = BeijingTime.todayString(now: now.addingTimeInterval(-2 * 86_400))
        let end = BeijingTime.todayString(now: now.addingTimeInterval(3 * 86_400))
        return (begin, end)
    }

    private func scheduledStudyRoom(for plan: LibraryPlan) async -> LibraryStudyRoom? {
        if let room = studyRooms.first(where: { $0.devId == plan.roomId }) { return room }
        guard let kindId = plan.studyKindId, let auth = try? await ensureSession(),
              let rooms = try? await client.fetchStudyRooms(kindId: kindId, date: plan.targetDate, cookieHeader: auth.cookieHeader, token: auth.user.token) else { return nil }
        return rooms.first { $0.devId == plan.roomId }
    }

    private func makeRecord(planId: String?, kind: LibraryPlanKind, date: String, start: String, end: String, room: String, assigned: String, success: Bool, uuid: String? = nil, message: String, fallback: Bool = false, reason: String = "") -> LibraryExecutionRecord {
        LibraryExecutionRecord(id: UUID().uuidString, planId: planId, kind: kind, targetDate: date, timeRange: "\(start)-\(end)", roomName: room, assignedName: assigned, fallbackUsed: fallback, selectionReason: reason, success: success, resvUUID: uuid, message: message, createdAt: Date())
    }
    private func append(_ record: LibraryExecutionRecord) { records.append(record); records = Array(records.suffix(100)); persist(); setNotice(record.message, error: !record.success); postNotification(record) }
    private func postNotification(_ record: LibraryExecutionRecord) {
        guard enableNotifications else { return }
        let content = UNMutableNotificationContent(); content.title = record.success ? "图书馆预约成功" : "图书馆预约失败"; content.body = record.message; content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: record.id, content: content, trigger: nil))
    }
    private func reservationAction(uuid: String, early: Bool) async {
        do {
            let auth = try await ensureSession()
            if early { try await client.endReservationEarly(uuid: uuid, cookieHeader: auth.cookieHeader, token: auth.user.token) }
            else { try await client.cancelReservation(uuid: uuid, cookieHeader: auth.cookieHeader, token: auth.user.token) }
            await refreshMyReservations()
        } catch {
            if Self.isCancellation(error) { return }
            setNotice(error.localizedDescription, error: true)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }
    private func persist() {
        let state = PersistedState(plans: plans, records: Array(records.suffix(100)), favoriteSeatKeys: favoriteSeatKeys, companions: companions)
        do {
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        } catch { setNotice("本地状态保存失败", error: true) }
    }
    private func notifyPendingChange() {
        let changed = previousPendingState != hasPendingScheduledPlan
        previousPendingState = hasPendingScheduledPlan
        updateScheduler()
        if changed { onKeepAliveDemandChanged?() }
    }
}


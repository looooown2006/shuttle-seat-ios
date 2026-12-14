import SwiftUI

// MARK: - Workbench Mode & Time Helpers

private enum LibraryWorkbenchMode: String, CaseIterable, Identifiable {
    case seat = "普通座位"
    case studyRoom = "研讨间"
    case myPlans = "我的预约与计划"

    var id: String { rawValue }
}

private enum LibraryViewTimeHelper {
    static let minStartMinutes = 8 * 60
    static let maxStartMinutes = 21 * 60 + 30
    static let maxEndMinutes = 22 * 60
    static let minDurationMinutes = 30
    static let stepMinutes = 5

    static func defaultWindow(for date: String, now: Date = Date()) -> (start: Int, end: Int) {
        let today = BeijingTime.todayString(now: now)
        if date == today {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = BeijingTime.timeZone
            let comps = cal.dateComponents([.hour, .minute], from: now)
            let raw = (comps.hour ?? 9) * 60 + (comps.minute ?? 0)
            let rounded = ((raw + stepMinutes - 1) / stepMinutes) * stepMinutes
            if rounded >= minStartMinutes && rounded <= maxStartMinutes {
                let end = clampedEnd(forStart: rounded, desiredEnd: rounded + 180)
                return (rounded, end)
            }
        }
        return (9 * 60, 12 * 60)
    }

    static func clampedEnd(
        forStart start: Int,
        desiredEnd: Int,
        openEndMinutes: Int = maxEndMinutes,
        maxDurationMinutes: Int? = nil
    ) -> Int {
        let upperBound = min(maxEndMinutes, max(start + minDurationMinutes, openEndMinutes))
        let minEnd = min(upperBound, start + minDurationMinutes)
        let maxEnd = maxDurationMinutes.map { min(upperBound, start + max(minDurationMinutes, $0)) } ?? upperBound
        return min(maxEnd, max(minEnd, desiredEnd))
    }

    static func startOptions(openStartMinutes: Int = minStartMinutes, openEndMinutes: Int = maxEndMinutes) -> [Int] {
        let low = max(minStartMinutes, openStartMinutes)
        let high = min(maxStartMinutes, max(low, openEndMinutes - minDurationMinutes))
        guard low <= high else { return [low] }
        return Array(stride(from: low, through: high, by: stepMinutes))
    }

    static func endOptions(
        forStart start: Int,
        openEndMinutes: Int = maxEndMinutes,
        maxDurationMinutes: Int? = nil
    ) -> [Int] {
        let upperBound = min(maxEndMinutes, max(start + minDurationMinutes, openEndMinutes))
        let minEnd = min(upperBound, start + minDurationMinutes)
        let maxEnd = maxDurationMinutes.map { min(upperBound, start + max(minDurationMinutes, $0)) } ?? upperBound
        guard minEnd <= maxEnd else { return [upperBound] }
        return Array(stride(from: minEnd, through: maxEnd, by: stepMinutes))
    }

    static func formatHHmm(_ totalMinutes: Int) -> String {
        let clamped = min(24 * 60, max(0, totalMinutes))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    static func formatHHmmss(_ totalMinutes: Int) -> String {
        "\(formatHHmm(totalMinutes)):00"
    }

    static func formatDuration(_ minutes: Int) -> String {
        let hours = minutes / 60
        let mins = minutes % 60
        if hours > 0 && mins > 0 { return "\(hours)小时\(mins)分" }
        if hours > 0 { return "\(hours)小时" }
        return "\(mins)分钟"
    }

    static func shortTime(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = trimmed.lastIndex(of: " ") {
            return String(trimmed[trimmed.index(after: idx)...].prefix(5))
        }
        return String(trimmed.prefix(5))
    }

    static func shortDateLabel(_ isoDate: String) -> String {
        let parts = isoDate.split(separator: "-")
        guard parts.count == 3 else { return isoDate }
        return "\(parts[1])-\(parts[2])"
    }

    static func relativeDayTitle(index: Int, isoDate: String) -> String {
        switch index {
        case 0: return "今天"
        case 1: return "明天"
        case 2: return "后天"
        default: return shortDateLabel(isoDate)
        }
    }

    static func openingTag(for targetDate: String, now: Date) -> (text: String, isOpen: Bool) {
        if LibraryOpeningRule.isAlreadyOpen(targetDate: targetDate, now: now) {
            return ("已开放", true)
        }
        guard let opening = LibraryOpeningRule.openingDate(forTargetDate: targetDate) else {
            return ("未开放", false)
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = BeijingTime.timeZone
        let todayStart = cal.startOfDay(for: now)
        let tomorrowStart = cal.date(byAdding: .day, value: 1, to: todayStart)
        let openingStart = cal.startOfDay(for: opening)
        if let tomorrowStart, openingStart == tomorrowStart {
            return ("今晚 00:00 开放", false)
        }
        return ("明天 00:00 开放", false)
    }
}

// MARK: - Main Library View

struct LibraryView: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var webVPNStore: WebVPNStore
    @Binding var showWebVPNLogin: Bool

    @State private var selectedMode: LibraryWorkbenchMode = .seat
    @State private var selectedDate: String
    @State private var startMinutes: Int
    @State private var endMinutes: Int

    @State private var selectedSeatIds: [Int] = []
    @State private var allowSameRoomFallback: Bool = true
    @State private var autoSplitLongBooking: Bool = true
    @State private var splitChunkMinutes: Int = 240

    @State private var selectedStudyKindId: Int?
    @State private var selectedCompanionAccNos: Set<Int> = []
    @State private var studyTheme: String = ""
    @State private var studyMemo: String = ""

    @State private var showClearHistoryConfirm = false
    @State private var showLibraryLogin = false

    init(showWebVPNLogin: Binding<Bool>) {
        self._showWebVPNLogin = showWebVPNLogin
        let initialDate = LibraryOpeningRule.availableTargetDates().first ?? BeijingTime.todayString()
        let window = LibraryViewTimeHelper.defaultWindow(for: initialDate)
        self._selectedDate = State(initialValue: initialDate)
        self._startMinutes = State(initialValue: window.start)
        self._endMinutes = State(initialValue: window.end)
    }

    private var adjustedNow: Date {
        Date().addingTimeInterval(libraryStore.serverClockOffsetSeconds)
    }

    private var availableDates: [String] {
        LibraryOpeningRule.availableTargetDates(now: adjustedNow)
    }

    private var isTargetDateOpen: Bool {
        LibraryOpeningRule.isAlreadyOpen(targetDate: selectedDate, now: adjustedNow)
    }

    private var startTimeString: String {
        LibraryViewTimeHelper.formatHHmmss(startMinutes)
    }

    private var endTimeString: String {
        LibraryViewTimeHelper.formatHHmmss(endMinutes)
    }

    private var beginDateTimeString: String {
        "\(selectedDate) \(startTimeString)"
    }

    private var endDateTimeString: String {
        "\(selectedDate) \(endTimeString)"
    }

    private var referenceSeat: LibrarySeat? {
        if let firstId = selectedSeatIds.first,
           let match = libraryStore.seats.first(where: { $0.devId == firstId }) {
            return match
        }
        return libraryStore.seats.first
    }

    private var roomOpenStartMinutes: Int {
        if let raw = referenceSeat?.openStart,
           let parsed = LibraryTimeSlotSplitter.parseMinutes(raw) {
            return max(LibraryViewTimeHelper.minStartMinutes, parsed)
        }
        return LibraryViewTimeHelper.minStartMinutes
    }

    private var roomOpenEndMinutes: Int {
        if let raw = referenceSeat?.openEnd,
           let parsed = LibraryTimeSlotSplitter.parseMinutes(raw) {
            return min(LibraryViewTimeHelper.maxEndMinutes, max(roomOpenStartMinutes + LibraryViewTimeHelper.minDurationMinutes, parsed))
        }
        return LibraryViewTimeHelper.maxEndMinutes
    }

    private var serverRuleMaxMinutes: Int? {
        guard let maxTime = referenceSeat?.resvRule?.maxResvTime, maxTime >= LibraryViewTimeHelper.minDurationMinutes else {
            return nil
        }
        return maxTime
    }

    private var effectiveSplitLimitMinutes: Int? {
        guard autoSplitLongBooking else { return nil }
        if let ruleMax = serverRuleMaxMinutes, ruleMax > 0 {
            return min(ruleMax, splitChunkMinutes)
        }
        return splitChunkMinutes
    }

    private var activeSeatSegments: [LibraryTimeSegment] {
        LibraryTimeSlotSplitter.split(
            startMinutes: startMinutes,
            endMinutes: endMinutes,
            maxSegmentMinutes: effectiveSplitLimitMinutes,
            minSegmentMinutes: referenceSeat?.resvRule?.minResvTime ?? LibraryViewTimeHelper.minDurationMinutes
        )
    }

    private var currentFloor: LibraryFloor? {
        if let id = libraryStore.selectedFloorId,
           let match = libraryStore.floors.first(where: { $0.id == id }) {
            return match
        }
        return libraryStore.floors.first
    }

    private var currentRoom: LibraryRoom? {
        guard let floor = currentFloor else { return nil }
        if let id = libraryStore.selectedRoomId,
           let match = floor.children.first(where: { $0.id == id }) {
            return match
        }
        return floor.children.first
    }

    private var currentRoomFavoriteSeatIds: Set<Int> {
        guard let roomId = currentRoom?.id else { return [] }
        let prefix = "\(roomId):"
        var ids = Set<Int>()
        for key in libraryStore.favoriteSeatKeys where key.hasPrefix(prefix) {
            if let devId = Int(key.dropFirst(prefix.count)) {
                ids.insert(devId)
            }
        }
        return ids
    }

    private var pendingAndActiveBadgeCount: Int {
        libraryStore.activePlanCount + libraryStore.myReservations.filter(\.isActive).count
    }

    private var isRefreshingAny: Bool {
        libraryStore.isLoadingMenu || libraryStore.isLoadingSeats || libraryStore.isLoadingStudyRooms
    }

    var body: some View {
        NavigationStack {
            Group {
                if !webVPNStore.isWebVPNAuthenticated {
                    unauthenticatedPromptView
                } else {
                    authenticatedContentView
                }
            }
            .navigationTitle("图书馆预约")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if webVPNStore.isWebVPNAuthenticated {
                    if libraryStore.needsLibraryAuth || libraryStore.userInfo == nil {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button("授权登录") {
                                showLibraryLogin = true
                            }
                            .font(.subheadline.weight(.semibold))
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            Task { await refreshCurrentMode() }
                        } label: {
                            if isRefreshingAny {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(isRefreshingAny)
                    }
                }
            }
            .sheet(isPresented: $showLibraryLogin, onDismiss: {
                guard webVPNStore.isWebVPNAuthenticated else { return }
                Task {
                    await libraryStore.refreshOverview()
                    await syncInitialSelectionsAndLoad()
                }
            }) {
                LibraryLoginSheet()
            }
            .confirmationDialog(
                "确认清理所有历史记录？",
                isPresented: $showClearHistoryConfirm,
                titleVisibility: .visible
            ) {
                Button("清理历史", role: .destructive) {
                    libraryStore.clearCompletedHistory()
                }
                Button("取消", role: .cancel) {}
            }
        }
        .task(id: webVPNStore.isWebVPNAuthenticated) {
            guard webVPNStore.isWebVPNAuthenticated else { return }
            if libraryStore.floors.isEmpty {
                await libraryStore.refreshOverview()
            }
            await syncInitialSelectionsAndLoad()
        }
        .onChange(of: selectedDate) { newDate in
            let window = LibraryViewTimeHelper.defaultWindow(for: newDate, now: adjustedNow)
            if newDate == BeijingTime.todayString(now: adjustedNow) && startMinutes < window.start {
                startMinutes = window.start
                endMinutes = LibraryViewTimeHelper.clampedEnd(forStart: window.start, desiredEnd: endMinutes)
            }
            guard webVPNStore.isWebVPNAuthenticated else { return }
            Task { await reloadActiveCatalog(for: newDate) }
        }
        .onChange(of: selectedMode) { newMode in
            guard webVPNStore.isWebVPNAuthenticated else { return }
            Task {
                switch newMode {
                case .seat:
                    if let roomId = currentRoom?.id, libraryStore.seats.isEmpty {
                        await libraryStore.loadSeats(roomId: roomId, date: selectedDate)
                    }
                case .studyRoom:
                    if selectedStudyKindId == nil {
                        selectedStudyKindId = libraryStore.studyRoomKinds.first?.kindId
                    }
                    if let kindId = selectedStudyKindId {
                        await libraryStore.loadStudyRooms(kindId: kindId, date: selectedDate)
                    }
                case .myPlans:
                    await libraryStore.refreshMyReservations()
                }
            }
        }
        .onChange(of: libraryStore.selectedRoomId) { _ in
            selectedSeatIds = []
        }
    }

    // MARK: - Unauthenticated View

    private var unauthenticatedPromptView: some View {
        ScrollView {
            VStack(spacing: 16) {
                if !libraryStore.statusMessage.isEmpty {
                    NoticeBanner(
                        message: libraryStore.statusMessage,
                        isError: libraryStore.isError
                    )
                }

                VStack(spacing: 14) {
                    Image(systemName: "building.columns.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 68, height: 68)
                        .background(
                            AppTheme.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                        )

                    Text("图书馆座位与研讨间")
                        .font(.headline.weight(.bold))

                    Text("登录校园 WebVPN 后可查看图书馆实时平面图并预约座位")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)

                    Button {
                        showWebVPNLogin = true
                    } label: {
                        PrimaryActionButtonLabel(
                            title: "登录 WebVPN",
                            icon: "person.badge.key.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .padding(.top, 4)
                }
                .padding(22)
                .frame(maxWidth: .infinity)
                .background(
                    Color.secondary.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                        .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                )
            }
            .padding(16)
        }
    }

    // MARK: - Authenticated Main Container

    private var libraryAuthPromptCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.shield.checkmark.fill")
                    .font(.title2)
                    .foregroundStyle(AppTheme.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要完成图书馆单点登录")
                        .font(.subheadline.weight(.semibold))
                    Text("已登录 WebVPN，但图书馆系统尚未绑定会话，点击下方按钮即可一键授权进入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                Button {
                    showLibraryLogin = true
                } label: {
                    PrimaryActionButtonLabel(
                        title: "登录 / 授权图书馆",
                        icon: "building.columns.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)

                Button {
                    showWebVPNLogin = true
                } label: {
                    Text("重登 WebVPN")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AppTheme.warning.opacity(0.10),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(AppTheme.warning.opacity(0.32), lineWidth: 1)
        )
    }

    private var authenticatedContentView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                modeSelectorBar

                if !libraryStore.statusMessage.isEmpty {
                    NoticeBanner(
                        message: libraryStore.statusMessage,
                        isError: libraryStore.isError,
                        actionTitle: libraryStore.needsLibraryAuth ? "去登录图书馆" : nil,
                        action: libraryStore.needsLibraryAuth ? { showLibraryLogin = true } : nil
                    )
                }

                if libraryStore.needsLibraryAuth
                    || (libraryStore.userInfo == nil && !libraryStore.isLoadingMenu && libraryStore.floors.isEmpty) {
                    libraryAuthPromptCard
                }

                switch selectedMode {
                case .seat:
                    seatBookingModeContent
                case .studyRoom:
                    studyRoomModeContent
                case .myPlans:
                    plansAndReservationsContent
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var modeSelectorBar: some View {
        HStack(spacing: 4) {
            ForEach(LibraryWorkbenchMode.allCases) { mode in
                let active = selectedMode == mode
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        selectedMode = mode
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(mode.rawValue)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        if mode == .myPlans && pendingAndActiveBadgeCount > 0 {
                            Text("\(pendingAndActiveBadgeCount)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    active ? AppTheme.accent : AppTheme.warning,
                                    in: Capsule()
                                )
                        }
                    }
                    .foregroundStyle(active ? AppTheme.accent : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 4)
                    .background(
                        active ? AppTheme.accent.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(active ? AppTheme.accent.opacity(0.55) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
        )
    }

    // MARK: - Mode 1: Seat Booking

    private var seatBookingModeContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            LibraryDateSelectorCard(
                dates: availableDates,
                selectedDate: $selectedDate,
                clockOffsetSeconds: libraryStore.serverClockOffsetSeconds
            )

            LibraryTimeSelectorCard(
                startMinutes: $startMinutes,
                endMinutes: $endMinutes,
                openStartMinutes: roomOpenStartMinutes,
                openEndMinutes: roomOpenEndMinutes,
                serverRuleMaxMinutes: serverRuleMaxMinutes,
                autoSplitLongBooking: $autoSplitLongBooking,
                splitChunkMinutes: $splitChunkMinutes,
                segments: activeSeatSegments,
                showSegmentControls: true
            )

            LibraryFloorZoneCard(
                floors: libraryStore.floors,
                selectedFloorId: currentFloor?.id,
                selectedRoomId: currentRoom?.id,
                isLoading: libraryStore.isLoadingMenu || libraryStore.isLoadingSeats,
                onSelectFloor: { floor in
                    libraryStore.selectedFloorId = floor.id
                    let nextRoomId = floor.children.first?.id
                    libraryStore.selectedRoomId = nextRoomId
                    selectedSeatIds = []
                    if let roomId = nextRoomId {
                        Task { await libraryStore.loadSeats(roomId: roomId, date: selectedDate) }
                    }
                },
                onSelectRoom: { room in
                    libraryStore.selectedRoomId = room.id
                    selectedSeatIds = []
                    Task { await libraryStore.loadSeats(roomId: room.id, date: selectedDate) }
                }
            )

            LibrarySeatMapView(
                roomTitle: currentRoom?.name ?? "",
                seats: libraryStore.seats,
                floorplanData: currentRoom.flatMap { libraryStore.floorplanImages[$0.id] },
                isLoadingFloorplan: libraryStore.isLoadingFloorplan,
                beginTime: beginDateTimeString,
                endTime: endDateTimeString,
                selectedSeatIds: selectedSeatIds,
                favoriteSeatIds: currentRoomFavoriteSeatIds,
                onSelectSeat: { seat in
                    toggleSeatCandidate(seat.devId)
                },
                onToggleFavorite: { seat in
                    libraryStore.toggleFavoriteSeat(roomId: seat.roomId, devId: seat.devId)
                },
                onBookSeatNow: isTargetDateOpen ? { seat in
                    Task { await quickBookSingleSeat(seat) }
                } : nil
            )
            .padding(12)
            .background(
                Color.secondary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
            )

            LibrarySeatSubmitCard(
                seats: libraryStore.seats,
                selectedSeatIds: selectedSeatIds,
                allowSameRoomFallback: $allowSameRoomFallback,
                isTargetDateOpen: isTargetDateOpen,
                hasUnopenedFutureDate: nextUnopenedDate != nil,
                isSubmitting: libraryStore.isSubmitting,
                hasRoomSelected: currentRoom != nil,
                segmentCount: activeSeatSegments.count,
                onRemoveSeat: { devId in
                    selectedSeatIds.removeAll { $0 == devId }
                },
                onClearSelection: {
                    selectedSeatIds = []
                },
                onPrimaryAction: {
                    if isTargetDateOpen {
                        Task { await submitSeatBookingNow() }
                    } else {
                        saveScheduledSeatPlan()
                    }
                },
                onSwitchToFuturePlan: {
                    if let futureDate = nextUnopenedDate {
                        withAnimation(.easeOut(duration: 0.16)) {
                            selectedDate = futureDate
                        }
                    }
                }
            )
        }
    }

    // MARK: - Mode 2: Study Rooms

    private var studyRoomModeContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            LibraryStudyKindBar(
                kinds: libraryStore.studyRoomKinds,
                selectedKindId: selectedStudyKindId ?? libraryStore.studyRoomKinds.first?.kindId,
                isLoading: libraryStore.isLoadingStudyRooms,
                onSelectKind: { kind in
                    selectedStudyKindId = kind.kindId
                    Task { await libraryStore.loadStudyRooms(kindId: kind.kindId, date: selectedDate) }
                }
            )

            LibraryDateSelectorCard(
                dates: availableDates,
                selectedDate: $selectedDate,
                clockOffsetSeconds: libraryStore.serverClockOffsetSeconds
            )

            LibraryTimeSelectorCard(
                startMinutes: $startMinutes,
                endMinutes: $endMinutes,
                openStartMinutes: LibraryViewTimeHelper.minStartMinutes,
                openEndMinutes: LibraryViewTimeHelper.maxEndMinutes,
                serverRuleMaxMinutes: nil,
                autoSplitLongBooking: .constant(false),
                splitChunkMinutes: .constant(240),
                segments: [],
                showSegmentControls: false
            )

            LibraryCompanionManagerCard(
                companions: libraryStore.companions,
                selectedAccNos: $selectedCompanionAccNos,
                onSearchMembers: { keyword in
                    try await libraryStore.searchMembers(keyword: keyword)
                },
                onAddCompanion: { member in
                    libraryStore.addCompanion(member)
                    selectedCompanionAccNos.insert(member.accNo)
                },
                onRemoveCompanion: { accNo in
                    selectedCompanionAccNos.remove(accNo)
                    libraryStore.removeCompanion(accNo: accNo)
                }
            )

            studyRoomThemeCard

            if libraryStore.isLoadingStudyRooms && libraryStore.studyRooms.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("加载研讨间中...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            } else if libraryStore.studyRooms.isEmpty {
                EmptyStateRow(
                    icon: "person.3",
                    title: "暂无可预约研讨间",
                    subtitle: "可切换研讨间类型或刷新重试"
                )
                .padding(12)
                .background(
                    Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                )
            } else {
                VStack(spacing: 10) {
                    ForEach(libraryStore.studyRooms) { room in
                        LibraryStudyRoomCard(
                            room: room,
                            beginTime: beginDateTimeString,
                            endTime: endDateTimeString,
                            totalParticipants: 1 + selectedCompanionAccNos.count,
                            isTargetDateOpen: isTargetDateOpen,
                            isSubmitting: libraryStore.isSubmitting,
                            onAction: {
                                if isTargetDateOpen {
                                    Task { await submitStudyRoomNow(room) }
                                } else {
                                    saveScheduledStudyRoomPlan(room)
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    private var studyRoomThemeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("预约信息")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            TextField("预约主题（选填）", text: $studyTheme)
                .font(.subheadline)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    Color.secondary.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                )

            TextField("备注（选填）", text: $studyMemo)
                .font(.subheadline)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    Color.secondary.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                )
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }

    // MARK: - Mode 3: Plans & Reservations

    private var plansAndReservationsContent: some View {
        let activePlans = libraryStore.plans.filter {
            $0.status == .scheduled || $0.status == .prewarming || $0.status == .running
        }
        let finishedPlans = Array(libraryStore.plans.filter {
            $0.status != .scheduled && $0.status != .prewarming && $0.status != .running
        }.reversed().prefix(10))

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader(
                    title: activePlans.isEmpty ? "00:00 抢座计划" : "00:00 抢座计划（\(activePlans.count)）"
                )
                if activePlans.isEmpty {
                    EmptyStateRow(
                        icon: "calendar.badge.clock",
                        title: "暂无待执行计划",
                        subtitle: "选择尚未开放的日期并保存计划后显示在此"
                    )
                    .padding(12)
                    .background(
                        Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    )
                } else {
                    ForEach(activePlans) { plan in
                        LibraryPlanCard(
                            plan: plan,
                            clockOffsetSeconds: libraryStore.serverClockOffsetSeconds,
                            onCancel: { libraryStore.cancelPlan(id: plan.id) }
                        )
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader(
                        title: libraryStore.myReservations.isEmpty
                            ? "我的有效预约"
                            : "我的有效预约（\(libraryStore.myReservations.count)）"
                    )
                    Spacer(minLength: 0)
                    Button("刷新") {
                        Task { await libraryStore.refreshMyReservations() }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .buttonStyle(.plain)
                }

                if libraryStore.myReservations.isEmpty {
                    EmptyStateRow(
                        icon: "ticket",
                        title: "暂无官方预约记录",
                        subtitle: "预约成功后可在此提前结束或取消"
                    )
                    .padding(12)
                    .background(
                        Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    )
                } else {
                    ForEach(libraryStore.myReservations) { item in
                        LibraryReservationCard(
                            item: item,
                            onEndEarly: {
                                Task { await libraryStore.endReservationEarly(uuid: item.uuid) }
                            },
                            onCancel: {
                                Task { await libraryStore.cancelReservation(uuid: item.uuid) }
                            }
                        )
                    }
                }
            }

            if !finishedPlans.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    sectionHeader(title: "历史计划")
                    ForEach(finishedPlans) { plan in
                        LibraryPlanCard(
                            plan: plan,
                            clockOffsetSeconds: libraryStore.serverClockOffsetSeconds,
                            onCancel: nil
                        )
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader(
                        title: libraryStore.records.isEmpty
                            ? "近期执行记录"
                            : "近期执行记录（\(libraryStore.records.count)）"
                    )
                    Spacer(minLength: 0)
                    if !libraryStore.records.isEmpty {
                        Button("清理历史") {
                            showClearHistoryConfirm = true
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.danger)
                        .buttonStyle(.plain)
                    }
                }

                if libraryStore.records.isEmpty {
                    EmptyStateRow(
                        icon: "clock.arrow.circlepath",
                        title: "暂无执行记录",
                        subtitle: "立即预约或定时抢座的执行结果将展示在此"
                    )
                    .padding(12)
                    .background(
                        Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    )
                } else {
                    ForEach(Array(libraryStore.records.reversed().prefix(20))) { record in
                        LibraryRecordCard(record: record)
                    }
                }
            }
        }
    }

    private func sectionHeader(title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.primary)
    }

    // MARK: - Actions & Helpers

    private var nextUnopenedDate: String? {
        availableDates.first { !LibraryOpeningRule.isAlreadyOpen(targetDate: $0, now: adjustedNow) }
    }

    private func toggleSeatCandidate(_ devId: Int) {
        if let index = selectedSeatIds.firstIndex(of: devId) {
            selectedSeatIds.remove(at: index)
        } else {
            selectedSeatIds.append(devId)
        }
    }

    private func buildSeatCandidates() -> [LibrarySeatCandidate] {
        let seatById = Dictionary(libraryStore.seats.map { ($0.devId, $0) }, uniquingKeysWith: { first, _ in first })
        return selectedSeatIds.compactMap { devId in
            guard let seat = seatById[devId] else { return nil }
            return LibrarySeatCandidate(
                devId: seat.devId,
                devName: seat.devName,
                xPercent: seat.xPercent,
                yPercent: seat.yPercent
            )
        }
    }

    private func selectedMemberPayload() -> (accNos: [Int], names: [String]) {
        let selected = libraryStore.companions.filter { selectedCompanionAccNos.contains($0.accNo) }
        return (selected.map(\.accNo), selected.map(\.trueName))
    }

    private func syncInitialSelectionsAndLoad() async {
        if libraryStore.selectedFloorId == nil {
            libraryStore.selectedFloorId = libraryStore.floors.first?.id
        }
        if libraryStore.selectedRoomId == nil {
            libraryStore.selectedRoomId = currentFloor?.children.first?.id
        }
        if selectedStudyKindId == nil {
            selectedStudyKindId = libraryStore.studyRoomKinds.first?.kindId
        }
        await reloadActiveCatalog(for: selectedDate)
    }

    private func reloadActiveCatalog(for date: String) async {
        switch selectedMode {
        case .seat:
            if let roomId = currentRoom?.id {
                await libraryStore.loadSeats(roomId: roomId, date: date)
            }
        case .studyRoom:
            if let kindId = selectedStudyKindId ?? libraryStore.studyRoomKinds.first?.kindId {
                selectedStudyKindId = kindId
                await libraryStore.loadStudyRooms(kindId: kindId, date: date)
            }
        case .myPlans:
            await libraryStore.refreshMyReservations()
        }
    }

    private func refreshCurrentMode() async {
        await libraryStore.refreshOverview()
        await syncInitialSelectionsAndLoad()
    }

    private func quickBookSingleSeat(_ seat: LibrarySeat) async {
        let candidate = LibrarySeatCandidate(
            devId: seat.devId,
            devName: seat.devName,
            xPercent: seat.xPercent,
            yPercent: seat.yPercent
        )
        let segments = activeSeatSegments
        let anySuccess: Bool
        if segments.count > 1 {
            let records = await libraryStore.bookSeatSegmentsNow(
                roomId: seat.roomId,
                roomName: seat.roomName,
                labName: seat.labName,
                date: selectedDate,
                segments: segments,
                candidateSeats: [candidate],
                allowSameRoomFallback: false
            )
            anySuccess = records.contains(where: \.success)
        } else {
            let record = await libraryStore.bookSeatNow(
                roomId: seat.roomId,
                roomName: seat.roomName,
                labName: seat.labName,
                date: selectedDate,
                startTime: startTimeString,
                endTime: endTimeString,
                candidateSeats: [candidate],
                allowSameRoomFallback: false
            )
            anySuccess = record.success
        }
        if anySuccess {
            await libraryStore.loadSeats(roomId: seat.roomId, date: selectedDate)
            await libraryStore.refreshMyReservations()
        }
    }

    private func submitSeatBookingNow() async {
        guard let room = currentRoom, let floor = currentFloor else {
            libraryStore.setNotice("请先选择阅览室", error: true)
            return
        }
        let candidates = buildSeatCandidates()
        if candidates.isEmpty && !allowSameRoomFallback {
            libraryStore.setNotice("请至少选择一个座位或开启同区自动退阶", error: true)
            return
        }
        let segments = activeSeatSegments
        let anySuccess: Bool
        if segments.count > 1 {
            let records = await libraryStore.bookSeatSegmentsNow(
                roomId: room.id,
                roomName: room.name,
                labName: floor.name,
                date: selectedDate,
                segments: segments,
                candidateSeats: candidates,
                allowSameRoomFallback: allowSameRoomFallback
            )
            anySuccess = records.contains(where: \.success)
        } else {
            let record = await libraryStore.bookSeatNow(
                roomId: room.id,
                roomName: room.name,
                labName: floor.name,
                date: selectedDate,
                startTime: startTimeString,
                endTime: endTimeString,
                candidateSeats: candidates,
                allowSameRoomFallback: allowSameRoomFallback
            )
            anySuccess = record.success
        }
        if anySuccess {
            await libraryStore.loadSeats(roomId: room.id, date: selectedDate)
            await libraryStore.refreshMyReservations()
        }
    }

    private func saveScheduledSeatPlan() {
        guard let room = currentRoom, let floor = currentFloor else {
            libraryStore.setNotice("请先选择阅览室", error: true)
            return
        }
        let candidates = buildSeatCandidates()
        if candidates.isEmpty && !allowSameRoomFallback {
            libraryStore.setNotice("请先在平面图选定首选座，或开启同区自动退阶", error: true)
            return
        }
        do {
            let segments = activeSeatSegments
            if segments.count > 1 {
                let created = try libraryStore.scheduleSeatPlans(
                    roomId: room.id,
                    roomName: room.name,
                    labName: floor.name,
                    targetDate: selectedDate,
                    segments: segments,
                    candidateSeats: candidates,
                    allowSameRoomFallback: allowSameRoomFallback
                )
                libraryStore.setNotice("已保存 \(created.count) 段 00:00 并行抢座计划")
            } else {
                _ = try libraryStore.scheduleSeatPlan(
                    roomId: room.id,
                    roomName: room.name,
                    labName: floor.name,
                    targetDate: selectedDate,
                    startTime: startTimeString,
                    endTime: endTimeString,
                    candidateSeats: candidates,
                    allowSameRoomFallback: allowSameRoomFallback
                )
                libraryStore.setNotice("已保存 00:00 抢座计划，保持应用运行将准点提交")
            }
        } catch {
            libraryStore.setNotice(error.localizedDescription, error: true)
        }
    }

    private func validateStudyRoomParticipants(_ room: LibraryStudyRoom) -> Bool {
        let total = 1 + selectedCompanionAccNos.count
        if total < room.minUser {
            libraryStore.setNotice("该研讨间至少需 \(room.minUser) 人，请再选 \(room.minUser - total) 位同行人", error: true)
            return false
        }
        if room.maxUser > 0 && total > room.maxUser {
            libraryStore.setNotice("该研讨间最多容纳 \(room.maxUser) 人，当前共 \(total) 人", error: true)
            return false
        }
        return true
    }

    private func submitStudyRoomNow(_ room: LibraryStudyRoom) async {
        guard let kindId = selectedStudyKindId ?? libraryStore.studyRoomKinds.first?.kindId else {
            libraryStore.setNotice("请先选择研讨间类型", error: true)
            return
        }
        guard validateStudyRoomParticipants(room) else { return }
        let members = selectedMemberPayload()
        let record = await libraryStore.bookStudyRoomNow(
            kindId: kindId,
            room: room,
            date: selectedDate,
            startTime: startTimeString,
            endTime: endTimeString,
            memberAccNos: members.accNos,
            memberNames: members.names,
            theme: studyTheme.trimmingCharacters(in: .whitespacesAndNewlines),
            memo: studyMemo.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if record.success {
            await libraryStore.loadStudyRooms(kindId: kindId, date: selectedDate)
            await libraryStore.refreshMyReservations()
        }
    }

    private func saveScheduledStudyRoomPlan(_ room: LibraryStudyRoom) {
        guard let kindId = selectedStudyKindId ?? libraryStore.studyRoomKinds.first?.kindId else {
            libraryStore.setNotice("请先选择研讨间类型", error: true)
            return
        }
        guard validateStudyRoomParticipants(room) else { return }
        let members = selectedMemberPayload()
        do {
            _ = try libraryStore.scheduleStudyRoomPlan(
                kindId: kindId,
                room: room,
                targetDate: selectedDate,
                startTime: startTimeString,
                endTime: endTimeString,
                memberAccNos: members.accNos,
                memberNames: members.names,
                theme: studyTheme.trimmingCharacters(in: .whitespacesAndNewlines),
                memo: studyMemo.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            libraryStore.setNotice("已保存研讨间 00:00 抢座计划，保持应用运行将准点提交")
        } catch {
            libraryStore.setNotice(error.localizedDescription, error: true)
        }
    }
}

// MARK: - Date Selector & Live Countdown Card

private struct LibraryDateSelectorCard: View {
    let dates: [String]
    @Binding var selectedDate: String
    let clockOffsetSeconds: TimeInterval

    var body: some View {
        let now = Date().addingTimeInterval(clockOffsetSeconds)
        let isOpen = LibraryOpeningRule.isAlreadyOpen(targetDate: selectedDate, now: now)
        let openingDate = LibraryOpeningRule.openingDate(forTargetDate: selectedDate)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(Array(dates.enumerated()), id: \.offset) { index, date in
                    let active = selectedDate == date
                    let tag = LibraryViewTimeHelper.openingTag(for: date, now: now)
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            selectedDate = date
                        }
                    } label: {
                        VStack(spacing: 3) {
                            HStack(spacing: 4) {
                                Text(LibraryViewTimeHelper.relativeDayTitle(index: index, isoDate: date))
                                    .font(.caption.weight(.bold))
                                Text(LibraryViewTimeHelper.shortDateLabel(date))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(tag.text)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(tag.isOpen ? AppTheme.success : AppTheme.warning)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(active ? AppTheme.accent : Color.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 6)
                        .background(
                            active ? AppTheme.accent.opacity(0.16) : Color.secondary.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                                .stroke(active ? AppTheme.accent : Color.secondary.opacity(0.22), lineWidth: active ? 1.5 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if !isOpen, let openingDate {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let liveNow = context.date.addingTimeInterval(clockOffsetSeconds)
                    HStack(spacing: 8) {
                        Image(systemName: "clock.badge.exclamationmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(BeijingTime.formatCountdown(to: openingDate, now: liveNow))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(AppTheme.warning)
                            Text("该日期尚未开放，可保存 00:00 定时抢座计划")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        AppTheme.warning.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    )
                }
            }
        }
    }
}

// MARK: - Time Selector Card

private struct LibraryTimeSelectorCard: View {
    @Binding var startMinutes: Int
    @Binding var endMinutes: Int
    let openStartMinutes: Int
    let openEndMinutes: Int
    let serverRuleMaxMinutes: Int?
    @Binding var autoSplitLongBooking: Bool
    @Binding var splitChunkMinutes: Int
    let segments: [LibraryTimeSegment]
    let showSegmentControls: Bool

    private let quickDurations: [(label: String, minutes: Int)] = [
        ("2小时", 120),
        ("4小时", 240),
        ("6小时", 360),
        ("8小时", 480)
    ]

    private var startOptions: [Int] {
        LibraryViewTimeHelper.startOptions(
            openStartMinutes: openStartMinutes,
            openEndMinutes: openEndMinutes
        )
    }

    private var endOptions: [Int] {
        LibraryViewTimeHelper.endOptions(
            forStart: startMinutes,
            openEndMinutes: openEndMinutes
        )
    }

    private var isFullDaySelected: Bool {
        startMinutes == openStartMinutes && endMinutes == openEndMinutes
    }

    var body: some View {
        let duration = max(0, endMinutes - startMinutes)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("预约时段")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let ruleMax = serverRuleMaxMinutes {
                    Text("单次上限 \(LibraryViewTimeHelper.formatDuration(ruleMax))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                StatusBadge(
                    text: LibraryViewTimeHelper.formatDuration(duration),
                    tone: .accent
                )
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(startOptions, id: \.self) { value in
                        Button(LibraryViewTimeHelper.formatHHmm(value)) {
                            startMinutes = value
                            endMinutes = LibraryViewTimeHelper.clampedEnd(
                                forStart: value,
                                desiredEnd: endMinutes,
                                openEndMinutes: openEndMinutes
                            )
                        }
                    }
                } label: {
                    timePickerChip(title: "开始", value: LibraryViewTimeHelper.formatHHmm(startMinutes))
                }

                Image(systemName: "arrow.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Menu {
                    ForEach(endOptions, id: \.self) { value in
                        Button(LibraryViewTimeHelper.formatHHmm(value)) {
                            endMinutes = value
                        }
                    }
                } label: {
                    timePickerChip(title: "结束", value: LibraryViewTimeHelper.formatHHmm(endMinutes))
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickDurations, id: \.minutes) { item in
                        let targetEnd = LibraryViewTimeHelper.clampedEnd(
                            forStart: startMinutes,
                            desiredEnd: startMinutes + item.minutes,
                            openEndMinutes: openEndMinutes
                        )
                        let active = !isFullDaySelected && endMinutes == targetEnd && (endMinutes - startMinutes) == item.minutes
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                endMinutes = targetEnd
                            }
                        } label: {
                            Text(item.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(active ? AppTheme.accent : Color.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    active ? AppTheme.accent.opacity(0.18) : Color.secondary.opacity(0.10),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .stroke(active ? AppTheme.accent.opacity(0.6) : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            startMinutes = openStartMinutes
                            endMinutes = openEndMinutes
                        }
                    } label: {
                        Text("全天")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(isFullDaySelected ? AppTheme.accent : Color.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                isFullDaySelected ? AppTheme.accent.opacity(0.18) : Color.secondary.opacity(0.10),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .stroke(isFullDaySelected ? AppTheme.accent.opacity(0.6) : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            if showSegmentControls && duration > (serverRuleMaxMinutes ?? 240) {
                Divider()
                HStack(spacing: 8) {
                    Toggle(isOn: $autoSplitLongBooking) {
                        Text("超长自动分段连约")
                            .font(.caption.weight(.medium))
                    }
                    .tint(AppTheme.accent)
                }

                if autoSplitLongBooking {
                    HStack(spacing: 6) {
                        Text("每段上限")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ForEach([180, 240, 360], id: \.self) { chunk in
                            let selected = splitChunkMinutes == chunk
                            Button {
                                splitChunkMinutes = chunk
                            } label: {
                                Text("\(chunk / 60)小时")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(selected ? AppTheme.accent : Color.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        selected ? AppTheme.accent.opacity(0.16) : Color.secondary.opacity(0.08),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }

                    if segments.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(segments) { seg in
                                    Text(seg.label)
                                        .font(.caption2.monospacedDigit().weight(.medium))
                                        .foregroundStyle(AppTheme.accent)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(AppTheme.accent.opacity(0.12), in: Capsule())
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }

    private func timePickerChip(title: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
        )
    }
}

// MARK: - Floor & Zone Selector Card

private struct LibraryFloorZoneCard: View {
    let floors: [LibraryFloor]
    let selectedFloorId: Int?
    let selectedRoomId: Int?
    let isLoading: Bool
    let onSelectFloor: (LibraryFloor) -> Void
    let onSelectRoom: (LibraryRoom) -> Void

    private var activeFloor: LibraryFloor? {
        if let selectedFloorId, let match = floors.first(where: { $0.id == selectedFloorId }) {
            return match
        }
        return floors.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("楼层与区域")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if isLoading {
                    ProgressView()
                        .scaleEffect(0.75)
                }
            }

            if floors.isEmpty {
                Text(isLoading ? "正在加载楼层信息..." : "暂无楼层数据，请点击右上角刷新")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(floors) { floor in
                            let active = activeFloor?.id == floor.id
                            Button {
                                onSelectFloor(floor)
                            } label: {
                                Text(floor.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(active ? Color.white : Color.primary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(
                                        active ? AppTheme.accent : Color.secondary.opacity(0.12),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let floor = activeFloor, !floor.children.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(floor.children) { room in
                                let active = selectedRoomId == room.id
                                Button {
                                    onSelectRoom(room)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(room.name)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(active ? AppTheme.accent : Color.primary)
                                        Text("\(room.remainCount)/\(room.totalCount)")
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(
                                                room.remainCount > 0 ? AppTheme.success : Color.secondary
                                            )
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        active ? AppTheme.accent.opacity(0.18) : Color.secondary.opacity(0.10),
                                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                                            .stroke(
                                                active ? AppTheme.accent : Color.secondary.opacity(0.22),
                                                lineWidth: active ? 1.5 : 1
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }
}

// MARK: - Seat Candidates & Submit Card

private struct LibrarySeatSubmitCard: View {
    let seats: [LibrarySeat]
    let selectedSeatIds: [Int]
    @Binding var allowSameRoomFallback: Bool
    let isTargetDateOpen: Bool
    let hasUnopenedFutureDate: Bool
    let isSubmitting: Bool
    let hasRoomSelected: Bool
    let segmentCount: Int
    let onRemoveSeat: (Int) -> Void
    let onClearSelection: () -> Void
    let onPrimaryAction: () -> Void
    let onSwitchToFuturePlan: () -> Void

    private var seatNameById: [Int: String] {
        Dictionary(seats.map { ($0.devId, $0.devName) }, uniquingKeysWith: { first, _ in first })
    }

    private var canSubmit: Bool {
        !isSubmitting && hasRoomSelected && (!selectedSeatIds.isEmpty || allowSameRoomFallback)
    }

    var body: some View {
        let names = seatNameById

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已选优先座位")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !selectedSeatIds.isEmpty {
                    Button("清空", action: onClearSelection)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.danger)
                        .buttonStyle(.plain)
                }
            }

            if selectedSeatIds.isEmpty {
                Text(allowSameRoomFallback
                     ? "未指定具体座位，提交时将自动匹配当前区域空位"
                     : "请在上方平面图或列表中点选首选与备选座位")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(selectedSeatIds.enumerated()), id: \.offset) { index, devId in
                            let label = index == 0 ? "首选" : "备选\(index + 1)"
                            let seatName = names[devId] ?? "#\(devId)"
                            Button {
                                onRemoveSeat(devId)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(label)
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Color.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(AppTheme.accent, in: Capsule())
                                    Text(seatName)
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.primary)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.leading, 4)
                                .padding(.trailing, 8)
                                .padding(.vertical, 4)
                                .background(
                                    AppTheme.accent.opacity(0.14),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Toggle(isOn: $allowSameRoomFallback) {
                Text("首选座被占时自动同区就近退阶")
                    .font(.subheadline)
            }
            .tint(AppTheme.accent)

            HStack(spacing: 8) {
                Button(action: onPrimaryAction) {
                    PrimaryActionButtonLabel(
                        title: isTargetDateOpen
                            ? (segmentCount > 1 ? "立即连约 \(segmentCount) 段" : "立即预约座位")
                            : (segmentCount > 1 ? "保存 \(segmentCount) 段 00:00 计划" : "保存 00:00 抢座计划"),
                        icon: isTargetDateOpen ? "checkmark.circle.fill" : "alarm.fill",
                        isLoading: isSubmitting
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(isTargetDateOpen ? AppTheme.accent : AppTheme.warning)
                .disabled(!canSubmit)

                if isTargetDateOpen && hasUnopenedFutureDate {
                    Button(action: onSwitchToFuturePlan) {
                        Text("定时抢座")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.accent)
                }
            }

            if !isTargetDateOpen {
                Text("保存后请保持应用运行或后台保活，00:00 到点将自动按序提交")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }
}

// MARK: - Study Room Kind Bar

private struct LibraryStudyKindBar: View {
    let kinds: [LibraryStudyRoomKind]
    let selectedKindId: Int?
    let isLoading: Bool
    let onSelectKind: (LibraryStudyRoomKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("研讨间类型")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if isLoading {
                    ProgressView().scaleEffect(0.75)
                }
            }

            if kinds.isEmpty {
                Text(isLoading ? "正在加载研讨间类型..." : "暂无研讨间类型")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(kinds) { kind in
                            let active = selectedKindId == kind.kindId
                            Button {
                                onSelectKind(kind)
                            } label: {
                                Text(kind.kindName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(active ? Color.white : Color.primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(
                                        active ? AppTheme.accent : Color.secondary.opacity(0.12),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }
}

// MARK: - Companion Manager Card

private struct LibraryCompanionManagerCard: View {
    let companions: [LibraryCompanion]
    @Binding var selectedAccNos: Set<Int>
    let onSearchMembers: (String) async throws -> [LibraryMemberCandidate]
    let onAddCompanion: (LibraryMemberCandidate) -> Void
    let onRemoveCompanion: (Int) -> Void

    @State private var keyword: String = ""
    @State private var searchResults: [LibraryMemberCandidate] = []
    @State private var isSearching = false
    @State private var searchError: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("同行人管理")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text("已选 \(selectedAccNos.count) 人（含本人共 \(1 + selectedAccNos.count) 人）")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(AppTheme.accent)
            }

            if companions.isEmpty {
                Text("尚未保存常用同行人，可在下方搜索并添加")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(companions) { companion in
                            let active = selectedAccNos.contains(companion.accNo)
                            HStack(spacing: 5) {
                                Button {
                                    if active {
                                        selectedAccNos.remove(companion.accNo)
                                    } else {
                                        selectedAccNos.insert(companion.accNo)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                            .font(.caption2)
                                        Text(companion.trueName)
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(active ? AppTheme.accent : Color.primary)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    onRemoveCompanion(companion.accNo)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                active ? AppTheme.accent.opacity(0.18) : Color.secondary.opacity(0.10),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .stroke(active ? AppTheme.accent.opacity(0.6) : Color.secondary.opacity(0.22), lineWidth: 1)
                            )
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("按姓名或学号搜同行人", text: $keyword)
                        .font(.subheadline)
                        .disableAutocorrection(true)
                        .onSubmit {
                            Task { await performSearch() }
                        }
                    if !keyword.isEmpty {
                        Button {
                            keyword = ""
                            searchResults = []
                            searchError = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    Color.secondary.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                )

                Button {
                    Task { await performSearch() }
                } label: {
                    if isSearching {
                        ProgressView()
                            .frame(width: 44, height: 32)
                    } else {
                        Text("搜索")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.white)
                            .frame(width: 52, height: 34)
                            .background(
                                AppTheme.accent,
                                in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                            )
                    }
                }
                .buttonStyle(.plain)
                .disabled(isSearching || keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !searchError.isEmpty {
                Text(searchError)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.danger)
            }

            if !searchResults.isEmpty {
                VStack(spacing: 6) {
                    ForEach(searchResults) { member in
                        let saved = companions.contains(where: { $0.accNo == member.accNo })
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.trueName)
                                    .font(.subheadline.weight(.semibold))
                                Text(member.logonName)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Button {
                                onAddCompanion(member)
                            } label: {
                                Text(saved ? "已添加" : "+ 加为常用")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(saved ? Color.secondary : AppTheme.accent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        saved ? Color.secondary.opacity(0.12) : AppTheme.accent.opacity(0.16),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(saved)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    }
                }
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }

    private func performSearch() async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        searchError = ""
        defer { isSearching = false }
        do {
            let results = try await onSearchMembers(trimmed)
            searchResults = results
            if results.isEmpty {
                searchError = "未找到匹配同学"
            }
        } catch {
            searchError = error.localizedDescription
        }
    }
}

// MARK: - Study Room Card

private struct LibraryStudyRoomCard: View {
    let room: LibraryStudyRoom
    let beginTime: String
    let endTime: String
    let totalParticipants: Int
    let isTargetDateOpen: Bool
    let isSubmitting: Bool
    let onAction: () -> Void

    private var peopleRequirementText: String {
        if room.maxUser > 0 && room.maxUser != room.minUser {
            return "\(room.minUser)-\(room.maxUser)人"
        }
        return "\(max(1, room.minUser))人"
    }

    private var meetsParticipantRule: Bool {
        let meetsMin = totalParticipants >= max(1, room.minUser)
        let meetsMax = room.maxUser <= 0 || totalParticipants <= room.maxUser
        return meetsMin && meetsMax
    }

    private var occupiedText: String? {
        guard !room.resvInfo.isEmpty else { return nil }
        return room.resvInfo.map {
            "\(LibraryViewTimeHelper.shortTime($0.startTime))-\(LibraryViewTimeHelper.shortTime($0.endTime))"
        }.joined(separator: "、")
    }

    private var locationSubtitle: String {
        [room.labName, room.roomName]
            .filter { !$0.isEmpty && $0 != room.devName }
            .joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(room.devName)
                        .font(.subheadline.weight(.bold))
                    if !locationSubtitle.isEmpty {
                        Text(locationSubtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                StatusBadge(
                    text: peopleRequirementText,
                    tone: meetsParticipantRule ? .success : .warning
                )
            }

            LibrarySeatTimelineBar(
                openStart: room.openStart,
                openEnd: room.openEnd,
                resvInfo: room.resvInfo,
                beginTime: beginTime,
                endTime: endTime
            )

            if let occupiedText {
                Text("已占时段：\(occupiedText)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Button(action: onAction) {
                PrimaryActionButtonLabel(
                    title: isTargetDateOpen ? "立即预约" : "保存 00:00 抢座计划",
                    icon: isTargetDateOpen ? "checkmark.circle.fill" : "alarm.fill",
                    isLoading: isSubmitting
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(isTargetDateOpen ? AppTheme.accent : AppTheme.warning)
            .disabled(isSubmitting)
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }
}

// MARK: - Plan, Reservation & Record Cards

private struct LibraryPlanCard: View {
    let plan: LibraryPlan
    let clockOffsetSeconds: TimeInterval
    let onCancel: (() -> Void)?

    private var statusBadgeInfo: (text: String, tone: StatusTone) {
        switch plan.status {
        case .scheduled: return ("待执行", .accent)
        case .prewarming: return ("预热中", .warning)
        case .running: return ("执行中", .warning)
        case .completed: return ("已完成", .success)
        case .failed: return ("失败", .danger)
        case .cancelled: return ("已取消", .neutral)
        }
    }

    private var canCancel: Bool {
        (plan.status == .scheduled || plan.status == .prewarming) && onCancel != nil
    }

    var body: some View {
        let badge = statusBadgeInfo
        let start = LibraryViewTimeHelper.shortTime(plan.startTime)
        let end = LibraryViewTimeHelper.shortTime(plan.endTime)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                StatusBadge(
                    text: plan.kind == .seat ? "座位" : "研讨间",
                    tone: .neutral
                )
                Text(plan.roomName)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                StatusBadge(text: badge.text, tone: badge.tone)
            }

            HStack(spacing: 8) {
                Text("\(plan.targetDate) \(start)-\(end)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
                if !plan.labName.isEmpty {
                    Text(plan.labName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if plan.kind == .seat {
                HStack(spacing: 6) {
                    if !plan.candidateSeats.isEmpty {
                        Text("候选：\(plan.candidateSeats.map(\.devName).joined(separator: "、"))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if plan.allowSameRoomFallback {
                        Text("自动匹配同区空位")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if plan.allowSameRoomFallback {
                        StatusBadge(text: "同区退阶", tone: .accent)
                    }
                }
            } else if !plan.memberNames.isEmpty {
                Text("同行人：\(plan.memberNames.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if plan.status == .scheduled || plan.status == .prewarming {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let liveNow = context.date.addingTimeInterval(clockOffsetSeconds)
                    HStack {
                        Image(systemName: "clock")
                            .font(.caption2)
                            .foregroundStyle(AppTheme.warning)
                        Text(BeijingTime.formatCountdown(to: plan.plannedOpeningAt, now: liveNow))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(AppTheme.warning)
                        Spacer(minLength: 0)
                        if canCancel, let onCancel {
                            Button("取消计划", action: onCancel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.danger)
                                .buttonStyle(.plain)
                        }
                    }
                }
            } else if !plan.statusMessage.isEmpty {
                Text(plan.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }
}

private struct LibraryReservationCard: View {
    let item: LibraryReservationItem
    let onEndEarly: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(item.devName)
                    .font(.subheadline.weight(.bold).monospacedDigit())
                Text(item.roomName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                StatusBadge(
                    text: item.isActive ? "生效中" : "已结束",
                    tone: item.isActive ? .success : .neutral
                )
            }

            Text("\(item.resvBeginTime) - \(LibraryViewTimeHelper.shortTime(item.resvEndTime))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)

            if !item.memberNames.isEmpty {
                Text("成员：\(item.memberNames.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if item.endEarly || item.isCancellable {
                HStack(spacing: 8) {
                    if item.endEarly {
                        Button("提前结束", action: onEndEarly)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.warning)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                AppTheme.warning.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                            )
                            .buttonStyle(.plain)
                    }
                    if item.isCancellable {
                        Button("取消预约", action: onCancel)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                AppTheme.danger.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                            )
                            .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }
}

private struct LibraryRecordCard: View {
    let record: LibraryExecutionRecord

    private var formattedTimeRange: String {
        let parts = record.timeRange.split(separator: "-")
        if parts.count == 2 {
            let s = LibraryViewTimeHelper.shortTime(String(parts[0]))
            let e = LibraryViewTimeHelper.shortTime(String(parts[1]))
            return "\(s)-\(e)"
        }
        return record.timeRange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(record.assignedName.isEmpty ? record.roomName : "\(record.roomName) · \(record.assignedName)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if record.fallbackUsed {
                    StatusBadge(text: "已退阶", tone: .warning)
                }
                StatusBadge(
                    text: record.success ? "成功" : "失败",
                    tone: record.success ? .success : .danger
                )
            }

            HStack(spacing: 8) {
                Text("\(record.targetDate) \(formattedTimeRange)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(BeijingTime.formatDateTime(record.createdAt))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if !record.message.isEmpty {
                Text(record.message)
                    .font(.caption)
                    .foregroundStyle(record.success ? Color.secondary : AppTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(Color.secondary.opacity(0.20), lineWidth: 1)
        )
    }
}

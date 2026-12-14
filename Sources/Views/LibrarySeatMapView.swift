import SwiftUI
import UIKit

// MARK: - Time Helpers

private enum LibrarySeatTimeParser {
    static let defaultOpenStartMinutes: Double = 8 * 60
    static let defaultOpenEndMinutes: Double = 22 * 60

    static func minutesSinceMidnight(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let timePart: Substring
        if let spaceIdx = trimmed.lastIndex(of: " ") {
            timePart = trimmed[trimmed.index(after: spaceIdx)...]
        } else {
            timePart = trimmed[...]
        }
        let parts = timePart.split(separator: ":")
        guard parts.count >= 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0...24).contains(hour),
              (0..<60).contains(minute) else { return nil }
        if hour == 24 && minute != 0 { return nil }
        var secondsFraction: Double = 0
        if parts.count >= 3, let second = Int(parts[2]), (0..<60).contains(second) {
            if hour == 24 && second != 0 { return nil }
            secondsFraction = Double(second) / 60.0
        }
        return Double(hour * 60 + minute) + secondsFraction
    }

    static func shortClockString(_ raw: String) -> String {
        guard let mins = minutesSinceMidnight(raw) else {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let spaceIdx = trimmed.lastIndex(of: " ") {
                let tail = trimmed[trimmed.index(after: spaceIdx)...]
                return String(tail.prefix(5))
            }
            return String(trimmed.prefix(5))
        }
        return formatMinutes(mins)
    }

    static func formatMinutes(_ totalMinutes: Double) -> String {
        let rounded = Int(round(totalMinutes))
        let clamped = min(24 * 60, max(0, rounded))
        let hour = clamped / 60
        let minute = clamped % 60
        return String(format: "%02d:%02d", hour, minute)
    }
}

// MARK: - Reusable Day Occupation Timeline Bar

struct LibrarySeatTimelineBar: View {
    let openStart: String
    let openEnd: String
    let resvInfo: [LibrarySeatResvSlot]
    let beginTime: String
    let endTime: String
    var height: CGFloat = 14
    var showTimeLabels: Bool = true

    private var openRange: (start: Double, end: Double) {
        let parsedStart = LibrarySeatTimeParser.minutesSinceMidnight(openStart)
            ?? LibrarySeatTimeParser.defaultOpenStartMinutes
        let parsedEnd = LibrarySeatTimeParser.minutesSinceMidnight(openEnd)
            ?? LibrarySeatTimeParser.defaultOpenEndMinutes
        if parsedEnd > parsedStart {
            return (parsedStart, parsedEnd)
        }
        return (
            LibrarySeatTimeParser.defaultOpenStartMinutes,
            LibrarySeatTimeParser.defaultOpenEndMinutes
        )
    }

    private var chosenWindow: (start: Double, end: Double)? {
        guard let begin = LibrarySeatTimeParser.minutesSinceMidnight(beginTime),
              let end = LibrarySeatTimeParser.minutesSinceMidnight(endTime),
              end > begin else { return nil }
        return (begin, end)
    }

    private var tickLabels: [String] {
        let range = openRange
        let span = range.end - range.start
        let mid = range.start + span * 0.5
        return [
            LibrarySeatTimeParser.formatMinutes(range.start),
            LibrarySeatTimeParser.formatMinutes(mid),
            LibrarySeatTimeParser.formatMinutes(range.end)
        ]
    }

    var body: some View {
        let range = openRange
        let span = max(1, range.end - range.start)

        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                let totalWidth = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.secondary.opacity(0.16))

                    tickMarks(totalWidth: totalWidth, range: range, span: span)

                    ForEach(resvInfo) { slot in
                        occupiedSegment(
                            slot: slot,
                            totalWidth: totalWidth,
                            range: range,
                            span: span
                        )
                    }

                    if let window = chosenWindow {
                        chosenWindowOverlay(
                            window: window,
                            totalWidth: totalWidth,
                            range: range,
                            span: span
                        )
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 0.75)
                )
            }
            .frame(height: height)

            if showTimeLabels {
                HStack {
                    Text(tickLabels[0])
                    Spacer(minLength: 0)
                    Text(tickLabels[1])
                    Spacer(minLength: 0)
                    Text(tickLabels[2])
                }
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func tickMarks(totalWidth: CGFloat, range: (start: Double, end: Double), span: Double) -> some View {
        let firstHour = Int(ceil(range.start / 120.0)) * 120
        let lastHour = Int(floor(range.end / 120.0)) * 120
        if firstHour <= lastHour {
            let marks = Array(stride(from: firstHour, through: lastHour, by: 120))
            ForEach(marks, id: \.self) { mark in
                let ratio = (Double(mark) - range.start) / span
                if ratio > 0.03 && ratio < 0.97 {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.25))
                        .frame(width: 1)
                        .offset(x: CGFloat(ratio) * totalWidth)
                }
            }
        }
    }

    @ViewBuilder
    private func occupiedSegment(
        slot: LibrarySeatResvSlot,
        totalWidth: CGFloat,
        range: (start: Double, end: Double),
        span: Double
    ) -> some View {
        if let rawStart = LibrarySeatTimeParser.minutesSinceMidnight(slot.startTime),
           let rawEnd = LibrarySeatTimeParser.minutesSinceMidnight(slot.endTime),
           rawEnd > rawStart {
            let clampedStart = max(range.start, min(range.end, rawStart))
            let clampedEnd = max(range.start, min(range.end, rawEnd))
            if clampedEnd > clampedStart {
                let xOffset = CGFloat((clampedStart - range.start) / span) * totalWidth
                let width = max(2, CGFloat((clampedEnd - clampedStart) / span) * totalWidth)
                let isConflicting: Bool = {
                    guard let window = chosenWindow else { return false }
                    return window.start < rawEnd && rawStart < window.end
                }()
                let fill = isConflicting ? AppTheme.danger.opacity(0.86) : AppTheme.warning.opacity(0.76)

                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(fill)
                    .frame(width: width, height: height)
                    .offset(x: xOffset)
            }
        }
    }

    @ViewBuilder
    private func chosenWindowOverlay(
        window: (start: Double, end: Double),
        totalWidth: CGFloat,
        range: (start: Double, end: Double),
        span: Double
    ) -> some View {
        let clampedStart = max(range.start, min(range.end, window.start))
        let clampedEnd = max(range.start, min(range.end, window.end))
        if clampedEnd > clampedStart {
            let xOffset = CGFloat((clampedStart - range.start) / span) * totalWidth
            let width = max(4, CGFloat((clampedEnd - clampedStart) / span) * totalWidth)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(AppTheme.accent.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .stroke(AppTheme.accent, lineWidth: 1.5)
                )
                .frame(width: width, height: height)
                .offset(x: xOffset)
        }
    }
}

// MARK: - Visual Styling Helpers

private enum LibrarySeatVisualStyle {
    static func pinColor(for availability: LibrarySeatAvailability) -> Color {
        switch availability {
        case .available: return AppTheme.success
        case .partiallyOccupied: return AppTheme.warning
        case .conflict: return AppTheme.danger
        case .unavailable: return Color.gray.opacity(0.55)
        }
    }

    static func badgeTone(for availability: LibrarySeatAvailability) -> StatusTone {
        switch availability {
        case .available: return .success
        case .partiallyOccupied: return .warning
        case .conflict: return .danger
        case .unavailable: return .neutral
        }
    }

    static func statusText(for availability: LibrarySeatAvailability) -> String {
        switch availability {
        case .available: return "空闲"
        case .partiallyOccupied: return "部分占用"
        case .conflict: return "冲突"
        case .unavailable: return "不可用"
        }
    }

    static func compactStatusText(for availability: LibrarySeatAvailability) -> String {
        switch availability {
        case .available: return "空闲"
        case .partiallyOccupied: return "部分"
        case .conflict: return "冲突"
        case .unavailable: return "不可用"
        }
    }

    static func compactSeatLabel(for devName: String) -> String {
        let trimmed = devName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 4 { return trimmed }
        if let digits = trimmed.split(whereSeparator: { !$0.isNumber }).last, !digits.isEmpty {
            return String(digits)
        }
        return String(trimmed.suffix(4))
    }
}

private enum LibraryMapDisplayMode: String, CaseIterable, Identifiable {
    case floorplan = "平面图"
    case list = "列表"

    var id: String { rawValue }
}

private enum LibrarySeatListFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case availableOnly = "仅空闲"
    case favoriteOnly = "仅收藏"

    var id: String { rawValue }
}

// MARK: - Main Interactive Seat Map View

struct LibrarySeatMapView: View {
    var roomTitle: String = ""
    let seats: [LibrarySeat]
    let floorplanData: Data?
    let isLoadingFloorplan: Bool
    let beginTime: String
    let endTime: String
    let selectedSeatIds: [Int]
    let favoriteSeatIds: Set<Int>
    let onSelectSeat: (LibrarySeat) -> Void
    let onToggleFavorite: (LibrarySeat) -> Void
    var onBookSeatNow: ((LibrarySeat) -> Void)? = nil

    @State private var displayMode: LibraryMapDisplayMode = .floorplan
    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var inspectedSeatId: Int?
    @State private var searchText: String = ""
    @State private var listFilter: LibrarySeatListFilter = .all
    @State private var cachedFloorplanImage: UIImage?
    @State private var isFullScreenPresented = false

    private let minZoom: CGFloat = 1.0
    private let maxZoom: CGFloat = 3.5

    init(
        roomTitle: String = "",
        seats: [LibrarySeat],
        floorplanData: Data?,
        isLoadingFloorplan: Bool,
        beginTime: String,
        endTime: String,
        selectedSeatIds: [Int],
        favoriteSeatIds: Set<Int>,
        onSelectSeat: @escaping (LibrarySeat) -> Void,
        onToggleFavorite: @escaping (LibrarySeat) -> Void,
        onBookSeatNow: ((LibrarySeat) -> Void)? = nil
    ) {
        self.roomTitle = roomTitle
        self.seats = seats
        self.floorplanData = floorplanData
        self.isLoadingFloorplan = isLoadingFloorplan
        self.beginTime = beginTime
        self.endTime = endTime
        self.selectedSeatIds = selectedSeatIds
        self.favoriteSeatIds = favoriteSeatIds
        self.onSelectSeat = onSelectSeat
        self.onToggleFavorite = onToggleFavorite
        self.onBookSeatNow = onBookSeatNow
        self._cachedFloorplanImage = State(initialValue: floorplanData.flatMap(UIImage.init(data:)))
    }

    private var inspectedSeat: LibrarySeat? {
        guard let inspectedSeatId else { return nil }
        return seats.first { $0.devId == inspectedSeatId }
    }

    private var selectedRankMap: [Int: Int] {
        var map: [Int: Int] = [:]
        for (index, devId) in selectedSeatIds.enumerated() {
            map[devId] = index + 1
        }
        return map
    }

    private var availabilityByDevId: [Int: LibrarySeatAvailability] {
        var map: [Int: LibrarySeatAvailability] = [:]
        for seat in seats {
            map[seat.devId] = seat.availability(from: beginTime, to: endTime)
        }
        return map
    }

    private var availableSeatCount: Int {
        availabilityByDevId.values.filter { $0 == .available || $0 == .partiallyOccupied }.count
    }

    var body: some View {
        let rankMap = selectedRankMap
        let availabilityMap = availabilityByDevId

        VStack(alignment: .leading, spacing: 10) {
            topToolbar
            legendStrip

            if !selectedSeatIds.isEmpty {
                selectedOrderStrip(rankMap: rankMap)
            }

            if displayMode == .floorplan {
                LibraryFloorplanCanvas(
                    seats: seats,
                    floorplanImage: cachedFloorplanImage,
                    isLoadingFloorplan: isLoadingFloorplan,
                    availabilityByDevId: availabilityMap,
                    selectedRankMap: rankMap,
                    favoriteSeatIds: favoriteSeatIds,
                    inspectedSeatId: inspectedSeatId,
                    zoomScale: $zoomScale,
                    panOffset: $panOffset,
                    minZoom: minZoom,
                    maxZoom: maxZoom,
                    onTapSeat: { seat in
                        withAnimation(.easeOut(duration: 0.18)) {
                            inspectedSeatId = seat.devId
                        }
                    },
                    onSwitchToList: {
                        withAnimation(.easeOut(duration: 0.18)) {
                            displayMode = .list
                        }
                    },
                    onRequestFullScreen: {
                        isFullScreenPresented = true
                    }
                )
            } else {
                LibrarySeatListPanel(
                    seats: seats,
                    availabilityByDevId: availabilityMap,
                    selectedRankMap: rankMap,
                    favoriteSeatIds: favoriteSeatIds,
                    inspectedSeatId: inspectedSeatId,
                    searchText: $searchText,
                    listFilter: $listFilter,
                    onTapSeat: { seat in
                        withAnimation(.easeOut(duration: 0.18)) {
                            inspectedSeatId = seat.devId
                        }
                    }
                )
            }

            if let seat = inspectedSeat {
                let state = availabilityMap[seat.devId] ?? seat.availability(from: beginTime, to: endTime)
                LibrarySeatInspectorCard(
                    seat: seat,
                    availability: state,
                    beginTime: beginTime,
                    endTime: endTime,
                    selectionRank: rankMap[seat.devId],
                    hasAnySelection: !selectedSeatIds.isEmpty,
                    isFavorite: favoriteSeatIds.contains(seat.devId),
                    onToggleFavorite: { onToggleFavorite(seat) },
                    onSelectSeat: { onSelectSeat(seat) },
                    onBookSeatNow: onBookSeatNow.map { handler in { handler(seat) } },
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.16)) {
                            inspectedSeatId = nil
                        }
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            if cachedFloorplanImage == nil, let data = floorplanData {
                cachedFloorplanImage = UIImage(data: data)
            }
        }
        .onChange(of: floorplanData) { newData in
            cachedFloorplanImage = newData.flatMap(UIImage.init(data:))
            zoomScale = minZoom
            panOffset = .zero
        }
        .onChange(of: seats) { newSeats in
            if let id = inspectedSeatId, !newSeats.contains(where: { $0.devId == id }) {
                inspectedSeatId = nil
            }
        }
        .fullScreenCover(isPresented: $isFullScreenPresented) {
            LibraryFloorplanFullScreenView(
                roomTitle: roomTitle.isEmpty ? (seats.first?.roomName ?? "座位平面图") : roomTitle,
                seats: seats,
                floorplanImage: cachedFloorplanImage,
                isLoadingFloorplan: isLoadingFloorplan,
                beginTime: beginTime,
                endTime: endTime,
                selectedSeatIds: selectedSeatIds,
                favoriteSeatIds: favoriteSeatIds,
                inspectedSeatId: $inspectedSeatId,
                onSelectSeat: onSelectSeat,
                onToggleFavorite: onToggleFavorite,
                onBookSeatNow: onBookSeatNow
            )
        }
    }

    // MARK: - Top Toolbar & Legend

    private var topToolbar: some View {
        HStack(spacing: 8) {
            modeSegmentedControl
            Spacer(minLength: 4)
            if displayMode == .floorplan {
                zoomControls
                Button {
                    isFullScreenPresented = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.bold))
                        Text("全屏选座")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(AppTheme.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(
                        AppTheme.accent.opacity(0.16),
                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                            .stroke(AppTheme.accent.opacity(0.45), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(seats.isEmpty && cachedFloorplanImage == nil)
            } else {
                Text("可用 \(availableSeatCount)/\(seats.count)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var modeSegmentedControl: some View {
        HStack(spacing: 3) {
            ForEach(LibraryMapDisplayMode.allCases) { mode in
                let active = displayMode == mode
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        displayMode = mode
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode == .floorplan ? "map" : "square.grid.2x2")
                            .font(.caption2.weight(.semibold))
                        Text(mode.rawValue)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(active ? AppTheme.accent : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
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

    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button {
                adjustZoom(by: -0.5)
            } label: {
                Image(systemName: "minus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .disabled(zoomScale <= minZoom + 0.01)
            .opacity(zoomScale <= minZoom + 0.01 ? 0.35 : 1)

            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    zoomScale = minZoom
                    panOffset = .zero
                }
            } label: {
                Text("\(Int(round(zoomScale * 100)))%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 40, minHeight: 26)
            }
            .buttonStyle(.plain)

            Button {
                adjustZoom(by: 0.5)
            } label: {
                Image(systemName: "plus")
                    .font(.caption2.weight(.bold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .disabled(zoomScale >= maxZoom - 0.01)
            .opacity(zoomScale >= maxZoom - 0.01 ? 0.35 : 1)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
        )
    }

    private var legendStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                legendDot(label: "空闲", color: AppTheme.success)
                legendDot(label: "部分占用", color: AppTheme.warning)
                legendDot(label: "冲突", color: AppTheme.danger)
                legendRing(label: "已选", color: AppTheme.accent)
                legendStar(label: "收藏")
            }
            .padding(.vertical, 1)
        }
    }

    private func legendDot(label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func legendRing(label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color.opacity(0.24))
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(color, lineWidth: 1.5))
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func legendStar(label: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "star.fill")
                .font(.system(size: 9))
                .foregroundStyle(Color.yellow)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func selectedOrderStrip(rankMap: [Int: Int]) -> some View {
        let seatById = Dictionary(seats.map { ($0.devId, $0) }, uniquingKeysWith: { first, _ in first })
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("已选")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(selectedSeatIds.enumerated()), id: \.offset) { index, devId in
                    let rank = rankMap[devId] ?? (index + 1)
                    let name = seatById[devId]?.devName ?? "#\(devId)"
                    let isInspected = inspectedSeatId == devId
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            inspectedSeatId = devId
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("\(rank)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .frame(width: 15, height: 15)
                                .background(AppTheme.accent, in: Circle())
                            Text(name)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                        .padding(.leading, 4)
                        .padding(.trailing, 8)
                        .padding(.vertical, 3)
                        .background(
                            AppTheme.accent.opacity(isInspected ? 0.24 : 0.12),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .stroke(AppTheme.accent.opacity(isInspected ? 0.9 : 0.35), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func adjustZoom(by delta: CGFloat) {
        let next = min(maxZoom, max(minZoom, zoomScale + delta))
        withAnimation(.easeOut(duration: 0.2)) {
            zoomScale = next
            if next <= minZoom + 0.01 {
                panOffset = .zero
            }
        }
    }
}

// MARK: - Interactive Floorplan Canvas

private struct LibraryFloorplanCanvas: View {
    let seats: [LibrarySeat]
    let floorplanImage: UIImage?
    let isLoadingFloorplan: Bool
    let availabilityByDevId: [Int: LibrarySeatAvailability]
    let selectedRankMap: [Int: Int]
    let favoriteSeatIds: Set<Int>
    let inspectedSeatId: Int?
    @Binding var zoomScale: CGFloat
    @Binding var panOffset: CGSize
    let minZoom: CGFloat
    let maxZoom: CGFloat
    let onTapSeat: (LibrarySeat) -> Void
    let onSwitchToList: () -> Void
    var isFullScreen: Bool = false
    var onRequestFullScreen: (() -> Void)? = nil

    @GestureState private var gestureScale: CGFloat = 1.0
    @GestureState private var gestureDrag: CGSize = .zero

    private var imageAspect: CGFloat {
        if let image = floorplanImage, image.size.height > 0, image.size.width > 0 {
            return image.size.width / image.size.height
        }
        return 16.0 / 10.0
    }

    private var clampedCardAspect: CGFloat {
        min(2.1, max(0.85, imageAspect))
    }

    private var mappableSeats: [LibrarySeat] {
        seats.filter { $0.xPercent != nil && $0.yPercent != nil }
    }

    private var roomWatermark: String {
        seats.first?.roomName ?? ""
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: isFullScreen ? 0 : AppTheme.cardRadius, style: .continuous)
                .fill(Color(red: 0.08, green: 0.10, blue: 0.14))

            if seats.isEmpty && floorplanImage == nil && !isLoadingFloorplan {
                VStack(spacing: 6) {
                    Image(systemName: "map")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text("暂无座位数据")
                        .font(.subheadline.weight(.medium))
                    Text("选择阅览室后即可查看座位分布")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
            } else {
                GeometryReader { geo in
                    let viewport = geo.size
                    let canvasSize = fittedCanvasSize(in: viewport, aspect: imageAspect)
                    let effectiveScale = clampScale(zoomScale * gestureScale)
                    let rawOffset = CGSize(
                        width: panOffset.width + gestureDrag.width,
                        height: panOffset.height + gestureDrag.height
                    )
                    let effectiveOffset = clampOffset(
                        rawOffset,
                        scale: effectiveScale,
                        viewport: viewport,
                        canvas: canvasSize
                    )

                    ZStack {
                        ZStack(alignment: .topLeading) {
                            floorplanSurface(size: canvasSize)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    toggleDoubleTapZoom()
                                }
                                .onTapGesture(count: 1) {
                                    if !isFullScreen, let onRequestFullScreen {
                                        onRequestFullScreen()
                                    }
                                }

                            seatPinsLayer(
                                canvasSize: canvasSize,
                                effectiveScale: effectiveScale
                            )
                        }
                        .frame(width: canvasSize.width, height: canvasSize.height)
                        .scaleEffect(effectiveScale, anchor: .center)
                        .offset(effectiveOffset)
                    }
                    .frame(width: viewport.width, height: viewport.height)
                    .clipped()
                    .gesture(panGesture(viewport: viewport, canvas: canvasSize))
                    .simultaneousGesture(magnificationGesture(viewport: viewport, canvas: canvasSize))
                    .onChange(of: zoomScale) { newScale in
                        panOffset = clampOffset(
                            panOffset,
                            scale: newScale,
                            viewport: viewport,
                            canvas: canvasSize
                        )
                    }
                }
            }

            statusOverlays
        }
        .modifier(FloorplanContainerModifier(isFullScreen: isFullScreen, aspect: clampedCardAspect))
    }

    @ViewBuilder
    private func floorplanSurface(size: CGSize) -> some View {
        if let image = floorplanImage {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
                .overlay(Color.black.opacity(0.08).allowsHitTesting(false))
        } else {
            ArchitecturalGridFallback(roomName: roomWatermark)
                .frame(width: size.width, height: size.height)
        }
    }

    private func seatPinsLayer(canvasSize: CGSize, effectiveScale: CGFloat) -> some View {
        let counterScale = 1.0 / pow(effectiveScale, 0.78)
        let showLabel = effectiveScale >= 1.6

        return ZStack(alignment: .topLeading) {
            ForEach(mappableSeats) { seat in
                if let xPct = seat.xPercent, let yPct = seat.yPercent {
                    let posX = CGFloat(xPct / 100.0) * canvasSize.width
                    let posY = CGFloat(yPct / 100.0) * canvasSize.height
                    let state = availabilityByDevId[seat.devId] ?? .unavailable
                    let rank = selectedRankMap[seat.devId]
                    let isFav = favoriteSeatIds.contains(seat.devId)
                    let isInspected = inspectedSeatId == seat.devId

                    LibrarySeatPin(
                        seat: seat,
                        availability: state,
                        selectionRank: rank,
                        isFavorite: isFav,
                        isInspected: isInspected,
                        showLabel: showLabel,
                        onTap: { onTapSeat(seat) }
                    )
                    .scaleEffect(counterScale, anchor: .center)
                    .position(x: posX, y: posY)
                    .zIndex(isInspected ? 3 : (rank != nil ? 2 : 1))
                }
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    @ViewBuilder
    private var statusOverlays: some View {
        VStack {
            HStack {
                Spacer(minLength: 0)
                if isLoadingFloorplan {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.72)
                            .tint(.white)
                        Text("加载平面图中...")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                }
            }
            Spacer(minLength: 0)
            if !seats.isEmpty && mappableSeats.isEmpty {
                HStack(spacing: 8) {
                    Text("当前区域无平面坐标")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                    Button("切到列表", action: onSwitchToList)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
            } else if !isFullScreen, let onRequestFullScreen, (!mappableSeats.isEmpty || floorplanImage != nil) {
                HStack {
                    Spacer(minLength: 0)
                    Button(action: onRequestFullScreen) {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.weight(.bold))
                            Text("点击展开全屏选座")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AppTheme.accent.opacity(0.90), in: Capsule())
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
    }

    // MARK: - Gestures & Geometry Math

    private func fittedCanvasSize(in viewport: CGSize, aspect: CGFloat) -> CGSize {
        guard viewport.width > 0, viewport.height > 0, aspect > 0 else { return viewport }
        let viewportAspect = viewport.width / viewport.height
        if aspect > viewportAspect {
            let width = viewport.width
            return CGSize(width: width, height: width / aspect)
        } else {
            let height = viewport.height
            return CGSize(width: height * aspect, height: height)
        }
    }

    private func clampScale(_ scale: CGFloat) -> CGFloat {
        min(maxZoom, max(minZoom, scale))
    }

    private func clampOffset(
        _ offset: CGSize,
        scale: CGFloat,
        viewport: CGSize,
        canvas: CGSize
    ) -> CGSize {
        let maxX = max(0, (canvas.width * scale - viewport.width) * 0.5)
        let maxY = max(0, (canvas.height * scale - viewport.height) * 0.5)
        return CGSize(
            width: min(maxX, max(-maxX, offset.width)),
            height: min(maxY, max(-maxY, offset.height))
        )
    }

    private func panGesture(viewport: CGSize, canvas: CGSize) -> some Gesture {
        DragGesture(minimumDistance: zoomScale > minZoom + 0.01 ? 4 : 10_000)
            .updating($gestureDrag) { value, state, _ in
                state = value.translation
            }
            .onEnded { value in
                let proposed = CGSize(
                    width: panOffset.width + value.translation.width,
                    height: panOffset.height + value.translation.height
                )
                panOffset = clampOffset(proposed, scale: zoomScale, viewport: viewport, canvas: canvas)
            }
    }

    private func magnificationGesture(viewport: CGSize, canvas: CGSize) -> some Gesture {
        MagnificationGesture()
            .updating($gestureScale) { value, state, _ in
                state = value
            }
            .onEnded { value in
                let nextScale = clampScale(zoomScale * value)
                zoomScale = nextScale
                panOffset = clampOffset(panOffset, scale: nextScale, viewport: viewport, canvas: canvas)
            }
    }

    private func toggleDoubleTapZoom() {
        withAnimation(.easeOut(duration: 0.22)) {
            if zoomScale > 1.15 {
                zoomScale = minZoom
                panOffset = .zero
            } else {
                zoomScale = 2.2
            }
        }
    }
}

// MARK: - Architectural Blueprint Grid Fallback

private struct ArchitecturalGridFallback: View {
    let roomName: String

    var body: some View {
        ZStack {
            Canvas { context, size in
                let minorStepX = size.width / 10
                let minorStepY = size.height / 10
                var minorPath = Path()
                for idx in 1..<10 {
                    let x = CGFloat(idx) * minorStepX
                    minorPath.move(to: CGPoint(x: x, y: 0))
                    minorPath.addLine(to: CGPoint(x: x, y: size.height))
                    let y = CGFloat(idx) * minorStepY
                    minorPath.move(to: CGPoint(x: 0, y: y))
                    minorPath.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(minorPath, with: .color(.white.opacity(0.05)), lineWidth: 0.75)

                var majorPath = Path()
                for fraction in [0.25, 0.5, 0.75] as [CGFloat] {
                    let x = size.width * fraction
                    majorPath.move(to: CGPoint(x: x, y: 0))
                    majorPath.addLine(to: CGPoint(x: x, y: size.height))
                    let y = size.height * fraction
                    majorPath.move(to: CGPoint(x: 0, y: y))
                    majorPath.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(majorPath, with: .color(AppTheme.accent.opacity(0.16)), lineWidth: 1)

                let insetRect = CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8)
                context.stroke(
                    Path(roundedRect: insetRect, cornerRadius: 6),
                    with: .color(AppTheme.accent.opacity(0.22)),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
            }

            VStack {
                HStack {
                    Text("0%")
                    Spacer()
                    Text("25%")
                    Spacer()
                    Text("50%")
                    Spacer()
                    Text("75%")
                    Spacer()
                    Text("100%")
                }
                .font(.system(size: 8, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.28))
                .padding(.horizontal, 12)
                .padding(.top, 10)

                Spacer()

                if !roomName.isEmpty {
                    HStack {
                        Text(roomName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.32))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Interactive Seat Pin

private struct LibrarySeatPin: View {
    let seat: LibrarySeat
    let availability: LibrarySeatAvailability
    let selectionRank: Int?
    let isFavorite: Bool
    let isInspected: Bool
    let showLabel: Bool
    let onTap: () -> Void

    private var pinFill: Color {
        LibrarySeatVisualStyle.pinColor(for: availability)
    }

    private var isSelected: Bool {
        selectionRank != nil
    }

    private var dotDiameter: CGFloat {
        if isInspected || isSelected { return 15 }
        return 12
    }

    var body: some View {
        Button(action: onTap) {
            ZStack {
                if isInspected {
                    Circle()
                        .fill(AppTheme.accent.opacity(0.28))
                        .frame(width: 24, height: 24)
                }

                Circle()
                    .fill(pinFill)
                    .frame(width: dotDiameter, height: dotDiameter)
                    .overlay(
                        Circle()
                            .stroke(
                                isSelected ? AppTheme.accent : (isInspected ? Color.white : Color.black.opacity(0.55)),
                                lineWidth: isSelected ? 2.2 : (isInspected ? 1.8 : 1)
                            )
                    )
                    .shadow(color: Color.black.opacity(0.45), radius: 2, x: 0, y: 1)
            }
            .frame(width: 24, height: 24)
            .contentShape(Circle())
            .overlay(alignment: .topLeading) {
                if let rank = selectionRank {
                    Text("\(rank)")
                        .font(.system(size: 8, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(width: 12, height: 12)
                        .background(AppTheme.accent, in: Circle())
                        .overlay(Circle().stroke(Color.black.opacity(0.5), lineWidth: 0.6))
                        .offset(x: -1, y: -1)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 7.5))
                        .foregroundStyle(Color.yellow)
                        .shadow(color: .black.opacity(0.85), radius: 1, x: 0, y: 0.5)
                        .offset(x: 1, y: -1)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                if showLabel {
                    Text(LibrarySeatVisualStyle.compactSeatLabel(for: seat.devName))
                        .font(.system(size: 8, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            Color.black.opacity(0.76),
                            in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                        )
                        .offset(y: 20)
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(seat.devName) \(LibrarySeatVisualStyle.statusText(for: availability))")
    }
}

// MARK: - List / Search Mode

private struct LibrarySeatListPanel: View {
    let seats: [LibrarySeat]
    let availabilityByDevId: [Int: LibrarySeatAvailability]
    let selectedRankMap: [Int: Int]
    let favoriteSeatIds: Set<Int>
    let inspectedSeatId: Int?
    @Binding var searchText: String
    @Binding var listFilter: LibrarySeatListFilter
    let onTapSeat: (LibrarySeat) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    private var filteredSeats: [LibrarySeat] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return seats.filter { seat in
            switch listFilter {
            case .all:
                break
            case .availableOnly:
                let state = availabilityByDevId[seat.devId] ?? .unavailable
                if state != .available && state != .partiallyOccupied { return false }
            case .favoriteOnly:
                if !favoriteSeatIds.contains(seat.devId) { return false }
            }
            if !query.isEmpty {
                return seat.devName.lowercased().contains(query)
            }
            return true
        }.sorted { lhs, rhs in
            let order = lhs.devName.compare(rhs.devName, options: [.numeric], locale: BeijingTime.posixLocale)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.devId < rhs.devId
        }
    }

    var body: some View {
        let displayed = filteredSeats

        VStack(alignment: .leading, spacing: 8) {
            searchBar
            filterBar

            Group {
                if displayed.isEmpty {
                    VStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text("未找到匹配座位")
                            .font(.subheadline.weight(.medium))
                        Text("请调整搜索词或切换筛选条件")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 140)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(displayed) { seat in
                                LibrarySeatListChip(
                                    seat: seat,
                                    availability: availabilityByDevId[seat.devId] ?? .unavailable,
                                    selectionRank: selectedRankMap[seat.devId],
                                    isFavorite: favoriteSeatIds.contains(seat.devId),
                                    isInspected: inspectedSeatId == seat.devId,
                                    onTap: { onTapSeat(seat) }
                                )
                            }
                        }
                        .padding(10)
                    }
                    .frame(minHeight: 160, maxHeight: 330)
                }
            }
            .background(
                Color.secondary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
            )
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("搜座位号，如 2N183", text: $searchText)
                .font(.subheadline)
                .textInputAutocapitalization(.characters)
                .disableAutocorrection(true)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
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
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            ForEach(LibrarySeatListFilter.allCases) { filter in
                let active = listFilter == filter
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        listFilter = filter
                    }
                } label: {
                    Text(filterTitle(filter))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(active ? AppTheme.accent : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            active ? AppTheme.accent.opacity(0.18) : Color.secondary.opacity(0.1),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .stroke(active ? AppTheme.accent.opacity(0.6) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }

    private func filterTitle(_ filter: LibrarySeatListFilter) -> String {
        switch filter {
        case .all:
            return "全部 \(seats.count)"
        case .availableOnly:
            let count = availabilityByDevId.values.filter { $0 == .available || $0 == .partiallyOccupied }.count
            return "仅空闲 \(count)"
        case .favoriteOnly:
            let count = seats.filter { favoriteSeatIds.contains($0.devId) }.count
            return "仅收藏 \(count)"
        }
    }
}

private struct LibrarySeatListChip: View {
    let seat: LibrarySeat
    let availability: LibrarySeatAvailability
    let selectionRank: Int?
    let isFavorite: Bool
    let isInspected: Bool
    let onTap: () -> Void

    private var isSelected: Bool { selectionRank != nil }

    private var dotColor: Color {
        LibrarySeatVisualStyle.pinColor(for: availability)
    }

    private var fillColor: Color {
        if isSelected { return AppTheme.accent.opacity(0.22) }
        if isInspected { return Color.secondary.opacity(0.22) }
        return availability == .unavailable ? Color.secondary.opacity(0.06) : Color.secondary.opacity(0.13)
    }

    private var strokeColor: Color {
        if isSelected { return AppTheme.accent }
        if isInspected { return Color.primary.opacity(0.55) }
        return Color.secondary.opacity(0.28)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 4) {
                HStack(spacing: 3) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                    Spacer(minLength: 0)
                    if isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color.yellow)
                    }
                    if let rank = selectionRank {
                        Text("\(rank)")
                            .font(.system(size: 9, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(width: 14, height: 14)
                            .background(AppTheme.accent, in: Circle())
                    }
                }

                Text(seat.devName)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(isSelected ? AppTheme.accent : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text(subLabel)
                    .font(.system(size: 9, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? AppTheme.accent : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(
                fillColor,
                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius + 2, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.badgeRadius + 2, style: .continuous)
                    .stroke(strokeColor, lineWidth: (isSelected || isInspected) ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .opacity(availability == .unavailable && !isSelected ? 0.52 : 1)
    }

    private var subLabel: String {
        if let rank = selectionRank {
            return rank == 1 ? "主选" : "备选\(rank)"
        }
        return LibrarySeatVisualStyle.compactStatusText(for: availability)
    }
}

// MARK: - Inline Bottom Seat Inspector Card

private struct LibrarySeatInspectorCard: View {
    let seat: LibrarySeat
    let availability: LibrarySeatAvailability
    let beginTime: String
    let endTime: String
    let selectionRank: Int?
    let hasAnySelection: Bool
    let isFavorite: Bool
    let onToggleFavorite: () -> Void
    let onSelectSeat: () -> Void
    let onBookSeatNow: (() -> Void)?
    let onDismiss: () -> Void

    private var isSelected: Bool { selectionRank != nil }

    private var selectButtonTitle: String {
        if isSelected { return "移出已选" }
        return hasAnySelection ? "加入备选" : "设为首选"
    }

    private var selectButtonIcon: String {
        if isSelected { return "minus.circle" }
        return hasAnySelection ? "plus.circle.fill" : "checkmark.circle.fill"
    }

    private var canQuickBook: Bool {
        availability == .available || availability == .partiallyOccupied
    }

    private var chosenWindowText: String {
        let start = LibrarySeatTimeParser.shortClockString(beginTime)
        let end = LibrarySeatTimeParser.shortClockString(endTime)
        return "\(start)-\(end)"
    }

    private var occupiedSummaryText: String? {
        guard !seat.resvInfo.isEmpty else { return nil }
        let items = seat.resvInfo.map { slot in
            let s = LibrarySeatTimeParser.shortClockString(slot.startTime)
            let e = LibrarySeatTimeParser.shortClockString(slot.endTime)
            return "\(s)-\(e)"
        }
        return items.joined(separator: "、")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            timelineSection
            actionRow
        }
        .padding(12)
        .background(
            Color.secondary.opacity(0.11),
            in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .stroke(
                    isSelected ? AppTheme.accent.opacity(0.6) : Color.secondary.opacity(0.28),
                    lineWidth: 1
                )
        )
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(seat.devName)
                        .font(.headline.weight(.bold).monospacedDigit())
                    StatusBadge(
                        text: LibrarySeatVisualStyle.statusText(for: availability),
                        tone: LibrarySeatVisualStyle.badgeTone(for: availability)
                    )
                    if let rank = selectionRank {
                        StatusBadge(
                            text: rank == 1 ? "首选 #1" : "备选 #\(rank)",
                            tone: .accent
                        )
                    }
                }
                if !seat.roomName.isEmpty {
                    Text(seat.roomName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button(action: onToggleFavorite) {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isFavorite ? Color.yellow : Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color.secondary.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFavorite ? "取消收藏" : "收藏座位")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.secondary.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭详情")
        }
    }

    private var timelineSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("当日占用")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text("所选 \(chosenWindowText)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(AppTheme.accent)
            }

            LibrarySeatTimelineBar(
                openStart: seat.openStart,
                openEnd: seat.openEnd,
                resvInfo: seat.resvInfo,
                beginTime: beginTime,
                endTime: endTime
            )

            if let occupiedSummaryText {
                Text("已占时段：\(occupiedSummaryText)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button(action: onSelectSeat) {
                HStack(spacing: 5) {
                    Image(systemName: selectButtonIcon)
                        .font(.caption.weight(.semibold))
                    Text(selectButtonTitle)
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(isSelected ? AppTheme.danger : .white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    isSelected ? AppTheme.danger.opacity(0.16) : AppTheme.accent,
                    in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                        .stroke(isSelected ? AppTheme.danger.opacity(0.45) : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            if let onBookSeatNow {
                Button(action: onBookSeatNow) {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.fill")
                            .font(.caption.weight(.semibold))
                        Text("立即预约此座")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        canQuickBook ? AppTheme.success : Color.secondary.opacity(0.35),
                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canQuickBook)
                .opacity(canQuickBook ? 1 : 0.6)
            }
        }
    }
}

// MARK: - Full-Screen Floorplan Container & Viewer

private struct FloorplanContainerModifier: ViewModifier {
    let isFullScreen: Bool
    let aspect: CGFloat

    func body(content: Content) -> some View {
        if isFullScreen {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content
                .aspectRatio(aspect, contentMode: .fit)
                .frame(minHeight: 220, maxHeight: 400)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                        .stroke(Color.secondary.opacity(0.28), lineWidth: 1)
                )
        }
    }
}

private struct LibraryFloorplanFullScreenView: View {
    @Environment(\.dismiss) private var dismiss

    let roomTitle: String
    let seats: [LibrarySeat]
    let floorplanImage: UIImage?
    let isLoadingFloorplan: Bool
    let beginTime: String
    let endTime: String
    let selectedSeatIds: [Int]
    let favoriteSeatIds: Set<Int>
    @Binding var inspectedSeatId: Int?
    let onSelectSeat: (LibrarySeat) -> Void
    let onToggleFavorite: (LibrarySeat) -> Void
    let onBookSeatNow: ((LibrarySeat) -> Void)?

    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var isRotatedLandscape: Bool

    private let minZoom: CGFloat = 1.0
    private let maxZoom: CGFloat = 6.0

    init(
        roomTitle: String,
        seats: [LibrarySeat],
        floorplanImage: UIImage?,
        isLoadingFloorplan: Bool,
        beginTime: String,
        endTime: String,
        selectedSeatIds: [Int],
        favoriteSeatIds: Set<Int>,
        inspectedSeatId: Binding<Int?>,
        onSelectSeat: @escaping (LibrarySeat) -> Void,
        onToggleFavorite: @escaping (LibrarySeat) -> Void,
        onBookSeatNow: ((LibrarySeat) -> Void)?
    ) {
        self.roomTitle = roomTitle
        self.seats = seats
        self.floorplanImage = floorplanImage
        self.isLoadingFloorplan = isLoadingFloorplan
        self.beginTime = beginTime
        self.endTime = endTime
        self.selectedSeatIds = selectedSeatIds
        self.favoriteSeatIds = favoriteSeatIds
        self._inspectedSeatId = inspectedSeatId
        self.onSelectSeat = onSelectSeat
        self.onToggleFavorite = onToggleFavorite
        self.onBookSeatNow = onBookSeatNow
        let defaultLandscape: Bool = {
            if let image = floorplanImage, image.size.height > 0 {
                return (image.size.width / image.size.height) > 1.15
            }
            return true
        }()
        self._isRotatedLandscape = State(initialValue: defaultLandscape)
    }

    private var selectedRankMap: [Int: Int] {
        var map: [Int: Int] = [:]
        for (index, devId) in selectedSeatIds.enumerated() {
            map[devId] = index + 1
        }
        return map
    }

    private var availabilityByDevId: [Int: LibrarySeatAvailability] {
        var map: [Int: LibrarySeatAvailability] = [:]
        for seat in seats {
            map[seat.devId] = seat.availability(from: beginTime, to: endTime)
        }
        return map
    }

    private var availableSeatCount: Int {
        availabilityByDevId.values.filter { $0 == .available || $0 == .partiallyOccupied }.count
    }

    private var inspectedSeat: LibrarySeat? {
        guard let inspectedSeatId else { return nil }
        return seats.first { $0.devId == inspectedSeatId }
    }

    var body: some View {
        let rankMap = selectedRankMap
        let availabilityMap = availabilityByDevId

        ZStack {
            Color(red: 0.06, green: 0.08, blue: 0.11)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                legendAndSelectionBar(rankMap: rankMap)

                ZStack(alignment: .bottom) {
                    GeometryReader { fullGeo in
                        let rotated = isRotatedLandscape
                        LibraryFloorplanCanvas(
                            seats: seats,
                            floorplanImage: floorplanImage,
                            isLoadingFloorplan: isLoadingFloorplan,
                            availabilityByDevId: availabilityMap,
                            selectedRankMap: rankMap,
                            favoriteSeatIds: favoriteSeatIds,
                            inspectedSeatId: inspectedSeatId,
                            zoomScale: $zoomScale,
                            panOffset: $panOffset,
                            minZoom: minZoom,
                            maxZoom: maxZoom,
                            onTapSeat: { seat in
                                withAnimation(.easeOut(duration: 0.18)) {
                                    inspectedSeatId = seat.devId
                                }
                            },
                            onSwitchToList: { dismiss() },
                            isFullScreen: true
                        )
                        .frame(
                            width: rotated ? fullGeo.size.height : fullGeo.size.width,
                            height: rotated ? fullGeo.size.width : fullGeo.size.height
                        )
                        .rotationEffect(rotated ? .degrees(90) : .zero)
                        .position(x: fullGeo.size.width / 2, y: fullGeo.size.height / 2)
                    }
                    .ignoresSafeArea(edges: .bottom)

                    if let seat = inspectedSeat {
                        let state = availabilityMap[seat.devId] ?? seat.availability(from: beginTime, to: endTime)
                        LibrarySeatInspectorCard(
                            seat: seat,
                            availability: state,
                            beginTime: beginTime,
                            endTime: endTime,
                            selectionRank: rankMap[seat.devId],
                            hasAnySelection: !selectedSeatIds.isEmpty,
                            isFavorite: favoriteSeatIds.contains(seat.devId),
                            onToggleFavorite: { onToggleFavorite(seat) },
                            onSelectSeat: { onSelectSeat(seat) },
                            onBookSeatNow: onBookSeatNow.map { handler in
                                {
                                    handler(seat)
                                    dismiss()
                                }
                            },
                            onDismiss: {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    inspectedSeatId = nil
                                }
                            }
                        )
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .shadow(color: .black.opacity(0.45), radius: 14, y: 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(roomTitle)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("空闲 \(availableSeatCount)/\(seats.count) · 双指缩放或双击放大")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            HStack(spacing: 2) {
                Button {
                    adjustZoom(by: -0.6)
                } label: {
                    Image(systemName: "minus")
                        .font(.caption2.weight(.bold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(zoomScale <= minZoom + 0.01)
                .opacity(zoomScale <= minZoom + 0.01 ? 0.35 : 1)

                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        zoomScale = minZoom
                        panOffset = .zero
                    }
                } label: {
                    Text("\(Int(round(zoomScale * 100)))%")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .frame(minWidth: 42, minHeight: 28)
                }
                .buttonStyle(.plain)

                Button {
                    adjustZoom(by: 0.6)
                } label: {
                    Image(systemName: "plus")
                        .font(.caption2.weight(.bold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(zoomScale >= maxZoom - 0.01)
                .opacity(zoomScale >= maxZoom - 0.01 ? 0.35 : 1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))

            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    isRotatedLandscape.toggle()
                    zoomScale = minZoom
                    panOffset = .zero
                }
            } label: {
                Image(systemName: isRotatedLandscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
            }
            .buttonStyle(.plain)

            Button("完成") {
                dismiss()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(AppTheme.accent, in: Capsule())
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.35))
    }

    private func legendAndSelectionBar(rankMap: [Int: Int]) -> some View {
        let seatById = Dictionary(seats.map { ($0.devId, $0) }, uniquingKeysWith: { first, _ in first })
        return VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    fullScreenLegendDot("空闲", color: AppTheme.success)
                    fullScreenLegendDot("部分占用", color: AppTheme.warning)
                    fullScreenLegendDot("冲突", color: AppTheme.danger)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(AppTheme.accent.opacity(0.24))
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(AppTheme.accent, lineWidth: 1.5))
                        Text("已选 \(selectedSeatIds.count)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .padding(.horizontal, 14)
            }

            if !selectedSeatIds.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(selectedSeatIds.enumerated()), id: \.offset) { index, devId in
                            let rank = rankMap[devId] ?? (index + 1)
                            let name = seatById[devId]?.devName ?? "#\(devId)"
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    inspectedSeatId = devId
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\(rank)")
                                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .frame(width: 15, height: 15)
                                        .background(AppTheme.accent, in: Circle())
                                    Text(name)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                }
                                .padding(.leading, 4)
                                .padding(.trailing, 8)
                                .padding(.vertical, 3)
                                .background(AppTheme.accent.opacity(0.28), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.22))
    }

    private func fullScreenLegendDot(_ label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.75))
        }
    }

    private func adjustZoom(by delta: CGFloat) {
        let next = min(maxZoom, max(minZoom, zoomScale + delta))
        withAnimation(.easeOut(duration: 0.2)) {
            zoomScale = next
            if next <= minZoom + 0.01 {
                panOffset = .zero
            }
        }
    }
}

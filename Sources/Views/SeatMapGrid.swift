import SwiftUI

struct SeatMapGrid: View {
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

    private var maxSeatsInRow: Int {
        storyRows.map { key in
            seats.filter { $0.effectiveStory == key.story && $0.row == key.row }.count
        }.max() ?? 4
    }

    private var seatWidth: CGFloat {
        if maxSeatsInRow >= 7 { return 34 }
        if maxSeatsInRow == 6 { return 38 }
        if maxSeatsInRow == 5 { return 42 }
        return 44
    }

    private var groupSpacing: CGFloat {
        maxSeatsInRow >= 6 ? 3 : 4
    }

    private var showSlotBLegend: Bool {
        activeTarget == .B || seatB != nil
    }

    var body: some View {
        VStack(spacing: 10) {
            legendBar
            frontIndicator

            VStack(spacing: 6) {
                ForEach(Array(storyRows.enumerated()), id: \.element) { index, key in
                    if storiesCount > 1 && (index == 0 || storyRows[index - 1].story != key.story) {
                        HStack(spacing: 6) {
                            Text("第 \(key.story) 层车厢")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Rectangle()
                                .fill(Color.secondary.opacity(0.2))
                                .frame(height: 1)
                        }
                        .padding(.top, index == 0 ? 2 : 8)
                        .padding(.bottom, 2)
                    }

                    let rowSeats = seats.filter { $0.effectiveStory == key.story && $0.row == key.row }
                    let left = rowSeats.filter { $0.side == "left" }
                    let middle = rowSeats.filter { $0.side == "middle" }
                    let right = rowSeats.filter { $0.side == "right" }

                    HStack(spacing: middle.isEmpty ? 6 : groupSpacing) {
                        HStack(spacing: groupSpacing) {
                            ForEach(left) { seatButton($0) }
                        }
                        Spacer(minLength: middle.isEmpty ? 10 : groupSpacing)
                        if !middle.isEmpty {
                            HStack(spacing: groupSpacing) {
                                ForEach(middle) { seatButton($0) }
                            }
                            Spacer(minLength: groupSpacing)
                        }
                        HStack(spacing: groupSpacing) {
                            ForEach(right) { seatButton($0) }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var legendBar: some View {
        HStack(spacing: 12) {
            legendItem(
                label: "可选",
                fill: Color.secondary.opacity(0.18),
                stroke: Color.secondary.opacity(0.45)
            )
            legendItem(
                label: "账号 A",
                fill: AppTheme.slotA.opacity(0.28),
                stroke: AppTheme.slotA
            )
            if showSlotBLegend {
                legendItem(
                    label: "账号 B",
                    fill: AppTheme.slotB.opacity(0.28),
                    stroke: AppTheme.slotB
                )
            }
            legendItem(
                label: "已占",
                fill: Color.secondary.opacity(0.06),
                stroke: Color.secondary.opacity(0.22)
            )
            Spacer(minLength: 0)
        }
    }

    private func legendItem(label: String, fill: Color, stroke: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(fill)
                .frame(width: 12, height: 12)
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .stroke(stroke, lineWidth: 1)
                )
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var frontIndicator: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Color.secondary.opacity(0.2))
                .frame(height: 1)
            HStack(spacing: 4) {
                Image(systemName: "arrow.up")
                Text("车头方向")
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(
                Color.secondary.opacity(0.1),
                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
            )
            Rectangle()
                .fill(Color.secondary.opacity(0.2))
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func seatButton(_ seat: SeatInfo) -> some View {
        let isA = seatA?.seq == seat.seq
        let isB = seatB?.seq == seat.seq
        let heldByOther = (activeTarget == .A && isB) || (activeTarget == .B && isA)

        let fillColor: Color = {
            if isA { return AppTheme.slotA.opacity(0.28) }
            if isB { return AppTheme.slotB.opacity(0.28) }
            return seat.available ? Color.secondary.opacity(0.16) : Color.secondary.opacity(0.06)
        }()

        let strokeColor: Color = {
            if isA { return AppTheme.slotA }
            if isB { return AppTheme.slotB }
            return seat.available ? Color.secondary.opacity(0.38) : Color.secondary.opacity(0.18)
        }()

        let textColor: Color = {
            if isA { return AppTheme.slotA }
            if isB { return AppTheme.slotB }
            return seat.available ? .primary : .secondary
        }()

        Button {
            onTap(seat)
        } label: {
            VStack(spacing: 2) {
                Text("\(seat.seq)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(isA ? "A" : isB ? "B" : seat.available ? "可选" : "已占")
                    .font(.system(size: 9, weight: (isA || isB) ? .bold : .regular))
                    .foregroundStyle((isA || isB) ? textColor : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(width: seatWidth, height: 40)
            .background(
                fillColor,
                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                    .stroke(strokeColor, lineWidth: (isA || isB) ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!seat.available || heldByOther)
        .opacity(!seat.available ? 0.38 : (heldByOther ? 0.65 : 1))
    }
}

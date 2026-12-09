import Foundation

enum SeatRanking {
    static func matches(_ seat: SeatInfo, preference: SeatPreference) -> Bool {
        switch preference {
        case .largeSpace: return seat.seq == 21 || seat.seq == 22
        case .frontRow: return seat.seq == 1 || seat.seq == 2
        case .window: return seat.isWindow
        case .aisle: return seat.isAisle
        case .door: return seat.nearDoor
        case .emergencyExit: return seat.nearEmergencyExit
        case .random: return true
        }
    }

    static func rankSeats(seats: [SeatInfo], plan: BookingPlan, blockedSeqs: Set<Int> = []) -> [SeatInfo] {
        if plan.seatMode == .manual {
            return plan.manualSeats.compactMap { choice in
                seats.first { $0.seq == choice.seq && !blockedSeqs.contains($0.seq) }
            }
        }
        return rankByPreferences(seats: seats, preferences: plan.seatPreferences, blockedSeqs: blockedSeqs)
    }

    static func rankByPreferences(seats: [SeatInfo], preferences: [SeatPreference], blockedSeqs: Set<Int> = []) -> [SeatInfo] {
        let baseOrder = preferences.isEmpty ? SeatPreference.defaultOrder : preferences
        var orderedPresets: [SeatPreference] = []
        for pref in baseOrder where !orderedPresets.contains(pref) {
            orderedPresets.append(pref)
        }
        if !orderedPresets.contains(.random) {
            orderedPresets.append(.random)
        }

        var used = Set<Int>()
        var ranked: [SeatInfo] = []

        for pref in orderedPresets {
            var candidates = seats.filter {
                $0.available && !blockedSeqs.contains($0.seq) && !used.contains($0.seq) && matches($0, preference: pref)
            }
            switch pref {
            case .largeSpace:
                let order = [21: 0, 22: 1]
                candidates.sort { (order[$0.seq] ?? Int.max, $0.seq) < (order[$1.seq] ?? Int.max, $1.seq) }
            case .frontRow:
                let order = [1: 0, 2: 1]
                candidates.sort { (order[$0.seq] ?? Int.max, $0.seq) < (order[$1.seq] ?? Int.max, $1.seq) }
            case .random:
                candidates.shuffle()
            default:
                candidates.sort { ($0.effectiveStory, $0.row, $0.seq) < ($1.effectiveStory, $1.row, $1.seq) }
            }
            for var seat in candidates {
                used.insert(seat.seq)
                seat.selectionPreference = pref
                ranked.append(seat)
            }
        }
        return ranked
    }

    static func isSeatConflict(_ error: Error) -> Bool {
        if let gw = error as? GatewayError, gw.resultUnknown { return false }
        let msg = error.localizedDescription.lowercased()
        let keywords = ["占", "已被预约", "不可用", "booked", "unavailable"]
        return keywords.contains { msg.contains($0) }
    }
}

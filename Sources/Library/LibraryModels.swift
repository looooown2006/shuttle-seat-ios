import Foundation

struct LibraryUserInfo: Codable, Equatable {
    var accNo: Int
    var pid: String?
    var logonName: String
    var trueName: String
    var deptName: String?
    var token: String
}

struct LibraryRoom: Codable, Identifiable, Equatable {
    var id: Int
    var name: String
    var totalCount: Int
    var remainCount: Int
}

struct LibraryFloor: Codable, Identifiable, Equatable {
    var id: Int
    var name: String
    var totalCount: Int
    var remainCount: Int
    var children: [LibraryRoom]
}

struct LibrarySeatResvSlot: Codable, Equatable, Identifiable {
    var id: String
    var uuid: String?
    var resvId: Int?
    var startTime: String
    var endTime: String
    var resvStatus: Int?
}

struct LibraryResvRule: Codable, Equatable {
    var minResvTime: Int
    var maxResvTime: Int
    var timeInterval: Int
    var earliestResvTime: Int?
}

enum LibrarySeatAvailability: Equatable {
    case available
    case partiallyOccupied
    case conflict
    case unavailable
}

struct LibrarySeat: Codable, Identifiable, Equatable {
    var devId: Int
    var devSn: Int
    var devName: String
    var devStatus: Int
    var openState: Int
    var roomId: Int
    var roomName: String
    var labId: Int
    var labName: String
    var coordinate: String?
    var openStart: String
    var openEnd: String
    var resvRule: LibraryResvRule?
    var resvInfo: [LibrarySeatResvSlot]

    var id: Int { devId }
    var xPercent: Double? { coordinateComponent(at: 0) }
    var yPercent: Double? { coordinateComponent(at: 1) }

    private func coordinateComponent(at index: Int) -> Double? {
        guard let coordinate = coordinate else { return nil }
        let parts = coordinate.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let value = Double(parts[index].trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite else { return nil }
        return min(100, max(0, value))
    }

    func availability(from beginTime: String, to endTime: String) -> LibrarySeatAvailability {
        guard devStatus == 0, openState != 0 else { return .unavailable }
        // Time-only inputs share the date of the first dated endpoint.
        let endpoints = [beginTime, endTime] + resvInfo.flatMap { [$0.startTime, $0.endTime] }
        let anchorDate = endpoints.first(where: { $0.count == 19 }).map { String($0.prefix(10)) }
            ?? "2000-01-01"
        guard let begin = Self.parseTime(beginTime, anchorDate: anchorDate),
              let end = Self.parseTime(endTime, anchorDate: anchorDate),
              begin < end else { return .unavailable }

        for slot in resvInfo {
            guard let slotBegin = Self.parseTime(slot.startTime, anchorDate: anchorDate),
                  let slotEnd = Self.parseTime(slot.endTime, anchorDate: anchorDate),
                  slotBegin < slotEnd else { return .unavailable }
            if begin < slotEnd && slotBegin < end { return .conflict }
        }
        return resvInfo.isEmpty ? .available : .partiallyOccupied
    }

    func isAvailable(from beginTime: String, to endTime: String) -> Bool {
        let state = availability(from: beginTime, to: endTime)
        return state == .available || state == .partiallyOccupied
    }

    private static func parseTime(_ value: String, anchorDate: String) -> Date? {
        let format: String
        let input: String
        switch value.count {
        case 5:
            format = "yyyy-MM-dd HH:mm"
            input = anchorDate + " " + value
        case 19:
            format = "yyyy-MM-dd HH:mm:ss"
            input = value
        default:
            return nil
        }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = BeijingTime.posixLocale
        formatter.timeZone = BeijingTime.timeZone
        formatter.dateFormat = format
        formatter.isLenient = false
        guard let date = formatter.date(from: input),
              formatter.string(from: date) == input else { return nil }
        return date
    }
}

struct LibrarySeatCandidate: Codable, Identifiable, Equatable {
    var id: Int { devId }
    var devId: Int
    var devName: String
    var xPercent: Double?
    var yPercent: Double?
}

struct LibraryStudyRoomKind: Codable, Identifiable, Equatable {
    var id: Int { kindId }
    var kindId: Int
    var kindName: String
    var orderNum: Int
}

struct LibraryStudyRoom: Codable, Identifiable, Equatable {
    var id: Int { devId }
    var devId: Int
    var devSn: Int
    var devName: String
    var minUser: Int
    var maxUser: Int
    var roomSn: String?
    var roomName: String
    var labName: String
    var openStart: String
    var openEnd: String
    var resvInfo: [LibrarySeatResvSlot]
}

struct LibraryMemberCandidate: Codable, Identifiable, Equatable {
    var id: Int { accNo }
    var accNo: Int
    var pid: String?
    var logonName: String
    var trueName: String
}

struct LibraryCompanion: Codable, Identifiable, Equatable {
    var id: Int { accNo }
    var accNo: Int
    var logonName: String
    var trueName: String
}

struct LibraryReservationItem: Codable, Identifiable, Equatable {
    var id: String { uuid }
    var uuid: String
    var resvId: Int
    var classKind: Int
    var resvDate: Int
    var resvBeginTime: String
    var resvEndTime: String
    var resvStatus: Int
    var endEarly: Bool
    var devName: String
    var roomName: String
    var labName: String
    var memberNames: [String]
    var isCancellable: Bool
    var isActive: Bool
}

enum LibraryPlanKind: String, Codable, Equatable {
    case seat
    case studyRoom
}

enum LibraryPlanStatus: String, Codable, Equatable {
    case scheduled
    case prewarming
    case running
    case completed
    case failed
    case cancelled
}

struct LibraryPlan: Codable, Identifiable, Equatable {
    var id: String
    var kind: LibraryPlanKind
    var targetDate: String
    var startTime: String
    var endTime: String
    var roomId: Int
    var roomName: String
    var labName: String
    var studyKindId: Int?
    var candidateSeats: [LibrarySeatCandidate]
    var memberAccNos: [Int]
    var memberNames: [String]
    var theme: String
    var memo: String
    var allowSameRoomFallback: Bool
    var plannedOpeningAt: Date
    var status: LibraryPlanStatus
    var statusMessage: String
    var createdAt: Date
}

struct LibraryExecutionRecord: Codable, Identifiable, Equatable {
    var id: String
    var planId: String?
    var kind: LibraryPlanKind
    var targetDate: String
    var timeRange: String
    var roomName: String
    var assignedName: String
    var fallbackUsed: Bool
    var selectionReason: String
    var success: Bool
    var resvUUID: String?
    var message: String
    var createdAt: Date
}

enum LibraryOpeningRule {
    static func openingDate(forTargetDate targetDate: String) -> Date? {
        guard let target = BeijingTime.departureDate(date: targetDate, depart: "00:00") else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = BeijingTime.timeZone
        return calendar.date(byAdding: .day, value: -1, to: target)
    }

    static func isAlreadyOpen(targetDate: String, now: Date = Date()) -> Bool {
        guard let opening = openingDate(forTargetDate: targetDate) else { return false }
        return now >= opening
    }

    static func availableTargetDates(now: Date = Date()) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = BeijingTime.timeZone
        return (0...2).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: now) else {
                return nil
            }
            return BeijingTime.todayString(now: date)
        }
    }

    static func compactDateString(from isoDate: String) -> String {
        return isoDate.replacingOccurrences(of: "-", with: "")
    }

    static func nearestFallbackSeats(
        from seats: [LibrarySeat],
        excludingDevIds: Set<Int>,
        anchorX: Double?,
        anchorY: Double?,
        anchorName: String?,
        beginTime: String,
        endTime: String
    ) -> [LibrarySeat] {
        let anchorNumber = anchorName.flatMap { name in
            name.split(whereSeparator: { !$0.isNumber }).last.flatMap { Double(String($0)) }
        }
        let ranked = seats.filter {
            !excludingDevIds.contains($0.devId) && $0.isAvailable(from: beginTime, to: endTime)
        }.map { seat -> (seat: LibrarySeat, distance: Double, nameDistance: Double) in
            var distance = Double.infinity
            if let x = anchorX, let y = anchorY, x.isFinite, y.isFinite,
               let seatX = seat.xPercent, let seatY = seat.yPercent {
                distance = hypot(seatX - x, seatY - y)
            }
            var nameDistance = Double.infinity
            if let number = anchorNumber,
               let suffix = seat.devName.split(whereSeparator: { !$0.isNumber }).last,
               let seatNumber = Double(String(suffix)) {
                nameDistance = abs(seatNumber - number)
            }
            return (seat, distance, nameDistance)
        }
        return ranked.sorted { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.nameDistance != rhs.nameDistance { return lhs.nameDistance < rhs.nameDistance }
            let nameOrder = lhs.seat.devName.compare(
                rhs.seat.devName, options: [.numeric], locale: BeijingTime.posixLocale
            )
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.seat.devId < rhs.seat.devId
        }.map { $0.seat }
    }
}

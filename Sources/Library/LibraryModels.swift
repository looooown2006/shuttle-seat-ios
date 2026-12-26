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

    init(
        id: String,
        uuid: String? = nil,
        resvId: Int? = nil,
        startTime: String,
        endTime: String,
        resvStatus: Int? = nil
    ) {
        self.id = id
        self.uuid = uuid
        self.resvId = resvId
        self.startTime = startTime
        self.endTime = endTime
        self.resvStatus = resvStatus
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uuid = try? c.decodeIfPresent(String.self, forKey: .uuid)
        resvId = (try? c.decodeIfPresent(Int.self, forKey: .resvId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .resvId)).flatMap(Int.init)
        let rawId = (try? c.decodeIfPresent(String.self, forKey: .id))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let intId = (try? c.decodeIfPresent(Int.self, forKey: .id)).map(String.init)
        id = (rawId?.isEmpty == false ? rawId : nil) ?? intId ?? uuid ?? resvId.map(String.init) ?? ""
        startTime = (try? c.decodeIfPresent(String.self, forKey: .startTime)) ?? ""
        endTime = (try? c.decodeIfPresent(String.self, forKey: .endTime)) ?? ""
        resvStatus = (try? c.decodeIfPresent(Int.self, forKey: .resvStatus))
            ?? (try? c.decodeIfPresent(String.self, forKey: .resvStatus)).flatMap(Int.init)
    }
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

    init(
        devId: Int,
        devSn: Int,
        devName: String,
        devStatus: Int,
        openState: Int,
        roomId: Int,
        roomName: String,
        labId: Int,
        labName: String,
        coordinate: String? = nil,
        openStart: String,
        openEnd: String,
        resvRule: LibraryResvRule? = nil,
        resvInfo: [LibrarySeatResvSlot] = []
    ) {
        self.devId = devId
        self.devSn = devSn
        self.devName = devName
        self.devStatus = devStatus
        self.openState = openState
        self.roomId = roomId
        self.roomName = roomName
        self.labId = labId
        self.labName = labName
        self.coordinate = coordinate
        self.openStart = openStart
        self.openEnd = openEnd
        self.resvRule = resvRule
        self.resvInfo = resvInfo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intId = try? c.decode(Int.self, forKey: .devId) {
            devId = intId
        } else if let strId = try? c.decode(String.self, forKey: .devId),
                  let parsed = Int(strId.trimmingCharacters(in: .whitespacesAndNewlines)) {
            devId = parsed
        } else {
            throw DecodingError.dataCorruptedError(forKey: .devId, in: c, debugDescription: "Missing or invalid devId")
        }
        devSn = (try? c.decodeIfPresent(Int.self, forKey: .devSn))
            ?? (try? c.decodeIfPresent(String.self, forKey: .devSn)).flatMap(Int.init)
            ?? 0
        devName = (try? c.decodeIfPresent(String.self, forKey: .devName)) ?? ""
        devStatus = (try? c.decodeIfPresent(Int.self, forKey: .devStatus))
            ?? (try? c.decodeIfPresent(String.self, forKey: .devStatus)).flatMap(Int.init)
            ?? 0
        openState = (try? c.decodeIfPresent(Int.self, forKey: .openState))
            ?? (try? c.decodeIfPresent(String.self, forKey: .openState)).flatMap(Int.init)
            ?? 0
        roomId = (try? c.decodeIfPresent(Int.self, forKey: .roomId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .roomId)).flatMap(Int.init)
            ?? 0
        roomName = (try? c.decodeIfPresent(String.self, forKey: .roomName)) ?? ""
        labId = (try? c.decodeIfPresent(Int.self, forKey: .labId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .labId)).flatMap(Int.init)
            ?? 0
        labName = (try? c.decodeIfPresent(String.self, forKey: .labName)) ?? ""
        coordinate = try? c.decodeIfPresent(String.self, forKey: .coordinate)
        openStart = (try? c.decodeIfPresent(String.self, forKey: .openStart)) ?? ""
        openEnd = (try? c.decodeIfPresent(String.self, forKey: .openEnd)) ?? ""
        resvRule = try? c.decodeIfPresent(LibraryResvRule.self, forKey: .resvRule)
        resvInfo = (try? c.decodeIfPresent([LibrarySeatResvSlot].self, forKey: .resvInfo)) ?? []
    }

    var id: Int { devId }
    var xPercent: Double? { parsedCoordinate?.0 }
    var yPercent: Double? { parsedCoordinate?.1 }

    private var parsedCoordinate: (Double, Double)? {
        guard let coordinate = coordinate else { return nil }
        let parts = coordinate.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let x = Double(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let y = Double(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
              x.isFinite, y.isFinite else { return nil }
        return (min(100, max(0, x)), min(100, max(0, y)))
    }

    func availability(from beginTime: String, to endTime: String) -> LibrarySeatAvailability {
        guard devStatus == 0, openState != 0 else { return .unavailable }
        // Time-only inputs share the date of the first dated endpoint.
        let anchorDate: String = {
            if beginTime.count == 19 { return String(beginTime.prefix(10)) }
            if endTime.count == 19 { return String(endTime.prefix(10)) }
            for slot in resvInfo {
                if slot.startTime.count == 19 { return String(slot.startTime.prefix(10)) }
                if slot.endTime.count == 19 { return String(slot.endTime.prefix(10)) }
            }
            return "2000-01-01"
        }()
        guard let begin = Self.parseTimestampKey(beginTime, anchorDate: anchorDate),
              let end = Self.parseTimestampKey(endTime, anchorDate: anchorDate),
              begin < end else { return .unavailable }

        for slot in resvInfo {
            guard let slotBegin = Self.parseTimestampKey(slot.startTime, anchorDate: anchorDate),
                  let slotEnd = Self.parseTimestampKey(slot.endTime, anchorDate: anchorDate),
                  slotBegin < slotEnd else { return .unavailable }
            if begin < slotEnd && slotBegin < end { return .conflict }
        }
        return resvInfo.isEmpty ? .available : .partiallyOccupied
    }

    func isAvailable(from beginTime: String, to endTime: String) -> Bool {
        let state = availability(from: beginTime, to: endTime)
        return state == .available || state == .partiallyOccupied
    }

    /// Zero-allocation monotonic Beijing timestamp key (`YYYYMMDDHHMMSS`) with strict calendar validation.
    private static func parseTimestampKey(_ value: String, anchorDate: String) -> Int64? {
        let b = Array(value.utf8)
        let year: Int
        let month: Int
        let day: Int
        let hour: Int
        let minute: Int
        let second: Int
        if b.count == 19 {
            guard b[4] == 45, b[7] == 45, b[10] == 32, b[13] == 58, b[16] == 58,
                  let y = parseDigits(b, 0, 4),
                  let m = parseDigits(b, 5, 2),
                  let d = parseDigits(b, 8, 2),
                  let hh = parseDigits(b, 11, 2),
                  let mm = parseDigits(b, 14, 2),
                  let ss = parseDigits(b, 17, 2) else { return nil }
            year = y; month = m; day = d; hour = hh; minute = mm; second = ss
        } else if b.count == 5 {
            let a = Array(anchorDate.utf8)
            guard a.count == 10, a[4] == 45, a[7] == 45, b[2] == 58,
                  let y = parseDigits(a, 0, 4),
                  let m = parseDigits(a, 5, 2),
                  let d = parseDigits(a, 8, 2),
                  let hh = parseDigits(b, 0, 2),
                  let mm = parseDigits(b, 3, 2) else { return nil }
            year = y; month = m; day = d; hour = hh; minute = mm; second = 0
        } else {
            return nil
        }
        guard (1...12).contains(month),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second),
              day >= 1, day <= daysInMonth(year: year, month: month) else { return nil }
        let dateKey = Int64(year) * 10_000 + Int64(month) * 100 + Int64(day)
        let timeKey = Int64(hour) * 10_000 + Int64(minute) * 100 + Int64(second)
        return dateKey * 1_000_000 + timeKey
    }

    private static func parseDigits(_ bytes: [UInt8], _ start: Int, _ length: Int) -> Int? {
        var acc = 0
        for idx in start..<(start + length) {
            let ch = bytes[idx]
            guard ch >= 48 && ch <= 57 else { return nil }
            acc = acc * 10 + Int(ch - 48)
        }
        return acc
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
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

    init(
        devId: Int,
        devSn: Int,
        devName: String,
        minUser: Int,
        maxUser: Int,
        roomSn: String? = nil,
        roomName: String,
        labName: String,
        openStart: String,
        openEnd: String,
        resvInfo: [LibrarySeatResvSlot] = []
    ) {
        self.devId = devId
        self.devSn = devSn
        self.devName = devName
        self.minUser = minUser
        self.maxUser = maxUser
        self.roomSn = roomSn
        self.roomName = roomName
        self.labName = labName
        self.openStart = openStart
        self.openEnd = openEnd
        self.resvInfo = resvInfo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intId = try? c.decode(Int.self, forKey: .devId) {
            devId = intId
        } else if let strId = try? c.decode(String.self, forKey: .devId),
                  let parsed = Int(strId.trimmingCharacters(in: .whitespacesAndNewlines)) {
            devId = parsed
        } else {
            throw DecodingError.dataCorruptedError(forKey: .devId, in: c, debugDescription: "Missing or invalid devId")
        }
        devSn = (try? c.decodeIfPresent(Int.self, forKey: .devSn))
            ?? (try? c.decodeIfPresent(String.self, forKey: .devSn)).flatMap(Int.init)
            ?? 0
        devName = (try? c.decodeIfPresent(String.self, forKey: .devName)) ?? ""
        minUser = (try? c.decodeIfPresent(Int.self, forKey: .minUser))
            ?? (try? c.decodeIfPresent(String.self, forKey: .minUser)).flatMap(Int.init)
            ?? 0
        maxUser = (try? c.decodeIfPresent(Int.self, forKey: .maxUser))
            ?? (try? c.decodeIfPresent(String.self, forKey: .maxUser)).flatMap(Int.init)
            ?? 0
        roomSn = try? c.decodeIfPresent(String.self, forKey: .roomSn)
        roomName = (try? c.decodeIfPresent(String.self, forKey: .roomName)) ?? ""
        labName = (try? c.decodeIfPresent(String.self, forKey: .labName)) ?? ""
        openStart = (try? c.decodeIfPresent(String.self, forKey: .openStart)) ?? ""
        openEnd = (try? c.decodeIfPresent(String.self, forKey: .openEnd)) ?? ""
        resvInfo = (try? c.decodeIfPresent([LibrarySeatResvSlot].self, forKey: .resvInfo)) ?? []
    }
}

struct LibraryMemberCandidate: Codable, Identifiable, Equatable {
    var id: Int { accNo }
    var accNo: Int
    var pid: String?
    var logonName: String
    var trueName: String
    var isDisabled: Bool

    init(accNo: Int, pid: String? = nil, logonName: String, trueName: String, isDisabled: Bool = false) {
        self.accNo = accNo
        self.pid = pid
        self.logonName = logonName
        self.trueName = trueName
        self.isDisabled = isDisabled
    }

    private enum CodingKeys: String, CodingKey {
        case accNo, pid, logonName, trueName, name, userName, localstatus, status, isDisabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let intAcc = try? container.decode(Int.self, forKey: .accNo) {
            accNo = intAcc
        } else if let strAcc = try? container.decode(String.self, forKey: .accNo),
                  let parsed = Int(strAcc.trimmingCharacters(in: .whitespacesAndNewlines)) {
            accNo = parsed
        } else {
            throw DecodingError.dataCorruptedError(forKey: .accNo, in: container, debugDescription: "Missing or invalid accNo")
        }

        if let strPid = try? container.decodeIfPresent(String.self, forKey: .pid) {
            let trimmed = strPid.trimmingCharacters(in: .whitespacesAndNewlines)
            pid = trimmed.isEmpty ? nil : trimmed
        } else if let intPid = try? container.decodeIfPresent(Int.self, forKey: .pid) {
            pid = String(intPid)
        } else {
            pid = nil
        }

        let rawLogon = (try? container.decodeIfPresent(String.self, forKey: .logonName))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLogon = (rawLogon?.isEmpty == false ? rawLogon : nil) ?? pid ?? String(accNo)
        logonName = resolvedLogon

        let rawTrueName = (try? container.decodeIfPresent(String.self, forKey: .trueName))
            ?? (try? container.decodeIfPresent(String.self, forKey: .name))
            ?? (try? container.decodeIfPresent(String.self, forKey: .userName))
        let trimmedTrueName = rawTrueName?.trimmingCharacters(in: .whitespacesAndNewlines)
        trueName = (trimmedTrueName?.isEmpty == false ? trimmedTrueName : nil) ?? resolvedLogon

        if let flag = try? container.decodeIfPresent(Bool.self, forKey: .isDisabled) {
            isDisabled = flag
        } else {
            let localStatus = (try? container.decodeIfPresent(Int.self, forKey: .localstatus))
                ?? (try? container.decodeIfPresent(String.self, forKey: .localstatus)).flatMap(Int.init)
            let accountStatus = (try? container.decodeIfPresent(Int.self, forKey: .status))
                ?? (try? container.decodeIfPresent(String.self, forKey: .status)).flatMap(Int.init)
            isDisabled = (localStatus == 2 || accountStatus == 2)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accNo, forKey: .accNo)
        try container.encodeIfPresent(pid, forKey: .pid)
        try container.encode(logonName, forKey: .logonName)
        try container.encode(trueName, forKey: .trueName)
        try container.encode(isDisabled, forKey: .isDisabled)
    }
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

    init(
        uuid: String, resvId: Int, classKind: Int, resvDate: Int,
        resvBeginTime: String, resvEndTime: String, resvStatus: Int, endEarly: Bool,
        devName: String, roomName: String, labName: String, memberNames: [String],
        isCancellable: Bool, isActive: Bool
    ) {
        self.uuid = uuid
        self.resvId = resvId
        self.classKind = classKind
        self.resvDate = resvDate
        self.resvBeginTime = resvBeginTime
        self.resvEndTime = resvEndTime
        self.resvStatus = resvStatus
        self.endEarly = endEarly
        self.devName = devName
        self.roomName = roomName
        self.labName = labName
        self.memberNames = memberNames
        self.isCancellable = isCancellable
        self.isActive = isActive
    }

    private struct DevInfoEntry: Decodable {
        var devName: String?
        var roomName: String?
        var labName: String?
    }

    private struct MemberInfoEntry: Decodable {
        var trueName: String?
        var logonName: String?
    }

    private enum CodingKeys: String, CodingKey {
        case uuid, resvId, classKind, resvDate, resvBeginTime, resvEndTime, resvStatus, endEarly
        case devName, roomName, labName, memberNames, isCancellable, isActive
        case resvDevInfoList, resvMemberInfoList, resvDelTime, resvEndRealTime
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let intResvId = (try? c.decodeIfPresent(Int.self, forKey: .resvId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .resvId)).flatMap(Int.init)
            ?? 0
        resvId = intResvId
        let rawUuid = (try? c.decodeIfPresent(String.self, forKey: .uuid))?.trimmingCharacters(in: .whitespacesAndNewlines)
        uuid = (rawUuid?.isEmpty == false ? rawUuid : nil) ?? String(intResvId)
        classKind = (try? c.decodeIfPresent(Int.self, forKey: .classKind))
            ?? (try? c.decodeIfPresent(String.self, forKey: .classKind)).flatMap(Int.init)
            ?? 8
        resvDate = (try? c.decodeIfPresent(Int.self, forKey: .resvDate))
            ?? (try? c.decodeIfPresent(String.self, forKey: .resvDate)).flatMap(Int.init)
            ?? 0
        resvBeginTime = (try? c.decodeIfPresent(String.self, forKey: .resvBeginTime)) ?? ""
        resvEndTime = (try? c.decodeIfPresent(String.self, forKey: .resvEndTime)) ?? ""
        resvStatus = (try? c.decodeIfPresent(Int.self, forKey: .resvStatus))
            ?? (try? c.decodeIfPresent(String.self, forKey: .resvStatus)).flatMap(Int.init)
            ?? 0
        if let flag = try? c.decodeIfPresent(Bool.self, forKey: .endEarly) {
            endEarly = flag
        } else if let num = try? c.decodeIfPresent(Int.self, forKey: .endEarly) {
            endEarly = num != 0
        } else {
            endEarly = false
        }

        let devList = (try? c.decodeIfPresent([DevInfoEntry].self, forKey: .resvDevInfoList)) ?? []
        let firstDev = devList.first
        let rawDevName = (try? c.decodeIfPresent(String.self, forKey: .devName))?.trimmingCharacters(in: .whitespacesAndNewlines)
        devName = (rawDevName?.isEmpty == false ? rawDevName : nil) ?? firstDev?.devName ?? ""
        let rawRoomName = (try? c.decodeIfPresent(String.self, forKey: .roomName))?.trimmingCharacters(in: .whitespacesAndNewlines)
        roomName = (rawRoomName?.isEmpty == false ? rawRoomName : nil) ?? firstDev?.roomName ?? ""
        let rawLabName = (try? c.decodeIfPresent(String.self, forKey: .labName))?.trimmingCharacters(in: .whitespacesAndNewlines)
        labName = (rawLabName?.isEmpty == false ? rawLabName : nil) ?? firstDev?.labName ?? ""

        if let names = try? c.decodeIfPresent([String].self, forKey: .memberNames), !names.isEmpty {
            memberNames = names
        } else {
            let members = (try? c.decodeIfPresent([MemberInfoEntry].self, forKey: .resvMemberInfoList)) ?? []
            memberNames = members.compactMap { entry in
                let trueName = entry.trueName?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let trueName, !trueName.isEmpty { return trueName }
                let logonName = entry.logonName?.trimmingCharacters(in: .whitespacesAndNewlines)
                return logonName?.isEmpty == false ? logonName : nil
            }
        }

        let delTime = try? c.decodeIfPresent(String.self, forKey: .resvDelTime)
        let endRealTime = try? c.decodeIfPresent(String.self, forKey: .resvEndRealTime)
        let notFinished = (delTime == nil || delTime?.isEmpty == true) && (endRealTime == nil || endRealTime?.isEmpty == true)
        if let active = try? c.decodeIfPresent(Bool.self, forKey: .isActive) {
            isActive = active
        } else {
            isActive = notFinished
        }
        if let cancellable = try? c.decodeIfPresent(Bool.self, forKey: .isCancellable) {
            isCancellable = cancellable
        } else {
            isCancellable = notFinished && !endEarly
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(uuid, forKey: .uuid)
        try c.encode(resvId, forKey: .resvId)
        try c.encode(classKind, forKey: .classKind)
        try c.encode(resvDate, forKey: .resvDate)
        try c.encode(resvBeginTime, forKey: .resvBeginTime)
        try c.encode(resvEndTime, forKey: .resvEndTime)
        try c.encode(resvStatus, forKey: .resvStatus)
        try c.encode(endEarly, forKey: .endEarly)
        try c.encode(devName, forKey: .devName)
        try c.encode(roomName, forKey: .roomName)
        try c.encode(labName, forKey: .labName)
        try c.encode(memberNames, forKey: .memberNames)
        try c.encode(isCancellable, forKey: .isCancellable)
        try c.encode(isActive, forKey: .isActive)
    }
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

struct LibraryTimeSegment: Equatable, Identifiable {
    var startMinutes: Int
    var endMinutes: Int

    var id: String { "\(startMinutes)-\(endMinutes)" }
    var durationMinutes: Int { max(0, endMinutes - startMinutes) }
    var startTime: String { LibraryTimeSlotSplitter.formatHHmmss(startMinutes) }
    var endTime: String { LibraryTimeSlotSplitter.formatHHmmss(endMinutes) }
    var label: String {
        "\(LibraryTimeSlotSplitter.formatHHmm(startMinutes))-\(LibraryTimeSlotSplitter.formatHHmm(endMinutes))"
    }
}

enum LibraryTimeSlotSplitter {
    static func parseMinutes(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let timePart = trimmed.split(separator: " ").last.map(String.init) ?? trimmed
        let parts = timePart.split(separator: ":")
        guard parts.count >= 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0...24).contains(hour),
              (0..<60).contains(minute) else { return nil }
        let total = hour * 60 + minute
        return total <= 24 * 60 ? total : nil
    }

    static func formatHHmm(_ totalMinutes: Int) -> String {
        let clamped = min(24 * 60, max(0, totalMinutes))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    static func formatHHmmss(_ totalMinutes: Int) -> String {
        "\(formatHHmm(totalMinutes)):00"
    }

    static func split(
        startMinutes: Int,
        endMinutes: Int,
        maxSegmentMinutes: Int?,
        minSegmentMinutes: Int = 30
    ) -> [LibraryTimeSegment] {
        guard endMinutes > startMinutes else { return [] }
        let total = endMinutes - startMinutes
        let safeMin = max(5, minSegmentMinutes)
        guard let limit = maxSegmentMinutes, limit >= safeMin, total > limit else {
            return [LibraryTimeSegment(startMinutes: startMinutes, endMinutes: endMinutes)]
        }

        var segments: [LibraryTimeSegment] = []
        var cursor = startMinutes
        while cursor < endMinutes {
            let nextEnd = min(endMinutes, cursor + limit)
            let remainingAfter = endMinutes - nextEnd
            if remainingAfter > 0 && remainingAfter < safeMin {
                let combined = endMinutes - cursor
                if combined >= safeMin * 2 {
                    let firstHalf = min(limit, max(safeMin, combined - safeMin))
                    let splitPoint = cursor + firstHalf
                    segments.append(LibraryTimeSegment(startMinutes: cursor, endMinutes: splitPoint))
                    segments.append(LibraryTimeSegment(startMinutes: splitPoint, endMinutes: endMinutes))
                    break
                }
            }
            if nextEnd - cursor >= safeMin || segments.isEmpty {
                segments.append(LibraryTimeSegment(startMinutes: cursor, endMinutes: nextEnd))
            }
            cursor = nextEnd
        }
        return segments
    }
}

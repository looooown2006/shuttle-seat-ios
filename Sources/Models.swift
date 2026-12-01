import Foundation

enum AccountSlot: String, Codable, CaseIterable, Identifiable {
    case A
    case B
    var id: String { rawValue }
}

struct AccountRecord: Codable, Identifiable, Equatable {
    let id: String
    let slot: AccountSlot
    var displayName: String
    var userNo: String
    var phone: String
    var loggedInAt: Date
}

struct OfficialSession: Codable, Equatable {
    let sid: String
    let cookie: String
}

enum BookingMode: String, Codable, CaseIterable {
    case single
    case dual

    var title: String {
        switch self {
        case .single: return "单账号"
        case .dual: return "双账号协同"
        }
    }
}

enum SeatSelectionMode: String, Codable, CaseIterable {
    case manual
    case auto

    var title: String {
        switch self {
        case .manual: return "手动选座"
        case .auto: return "自动选座"
        }
    }
}

enum SeatPreference: String, Codable, CaseIterable, Identifiable {
    case largeSpace = "large-space"
    case frontRow = "front-row"
    case window
    case aisle
    case door
    case emergencyExit = "emergency-exit"
    case random

    var id: String { rawValue }

    var isFixed: Bool {
        self == .largeSpace || self == .frontRow
    }

    var label: String {
        switch self {
        case .largeSpace: return "大空间 · 21、22"
        case .frontRow: return "前排 · 1、2"
        case .window: return "靠窗"
        case .aisle: return "靠过道"
        case .door: return "靠车门"
        case .emergencyExit: return "靠安全出口"
        case .random: return "随机空座"
        }
    }

    static var defaultOrder: [SeatPreference] {
        [.largeSpace, .frontRow, .window, .aisle, .door, .emergencyExit, .random]
    }
}

struct RouteShift: Codable, Identifiable, Equatable {
    let id: String
    let shiftId: String
    let vehicleId: String
    let shiftDirection: Int
    var canMendCode: String
    let date: String
    let depart: String
    let label: String
    let startSite: String
    let endSite: String
    let roadSite: String
    let startSiteId: String
    let endSiteId: String
    let startSiteNum: Int
    let endSiteNum: Int
    let vehicleName: String
    let availableCount: Int
    let canBook: Bool
    let officialOpenAt: Date?
    let bookingWindowNotOpen: Bool
    let bookingWindowClosed: Bool
    let shiftEnableBookToday: Bool
    let shiftExpired: Bool
    let shiftBookedUp: Bool

    var statusText: String {
        if !canBook { return "官方已禁用" }
        if shiftBookedUp { return "已约满" }
        if shiftExpired { return "已过期" }
        if bookingWindowClosed { return "预约窗口已关闭" }
        if bookingWindowNotOpen { return "等待官方开放" }
        if !shiftEnableBookToday { return "今日不可约" }
        return "可预约 / 开放前复核"
    }
}

struct RouteQueryResult {
    let startSites: [String]
    let departureTimes: [String]
    let roadSites: [String]
    let selectedStartSite: String
    let selectedDepartureTime: String
    let selectedRoadSite: String
    let routes: [RouteShift]
}

struct SeatInfo: Codable, Identifiable, Equatable {
    var id: Int { seq }
    let seq: Int
    let label: String
    let officialSeatDesc: String
    let available: Bool
    let row: Int
    let storySeq: Int?
    let side: String
    let isWindow: Bool
    let isAisle: Bool
    let nearDoor: Bool
    let nearEmergencyExit: Bool
    var selectionPreference: SeatPreference?

    var effectiveStory: Int { storySeq ?? 1 }
}

enum PlanStatus: String, Codable {
    case scheduled = "SCHEDULED"
    case running = "RUNNING"
    case completed = "COMPLETED"
    case failed = "FAILED"
    case cancelled = "CANCELLED"
}

struct BookingPlan: Codable, Identifiable, Equatable {
    let id: String
    let mode: BookingMode
    let seatMode: SeatSelectionMode
    let seatPreferences: [SeatPreference]
    let accountIds: [String]
    let accountSlots: [AccountSlot]
    let accountUserNos: [String]?
    let manualSeats: [SeatInfo]
    let routeId: String
    let routeLabel: String
    let date: String
    let depart: String
    let startSite: String
    let endSite: String
    let roadSite: String
    let vehicleId: String
    let shiftId: String
    let shiftDirection: Int
    var canMendCode: String
    let startSiteId: String
    let endSiteId: String
    let startSiteNum: Int
    let endSiteNum: Int
    let officialOpenAt: Date
    let preflightAt: Date
    var status: PlanStatus
    var error: String?
    let createdAt: Date
    var updatedAt: Date
}

enum TaskStatus: String, Codable {
    case running = "RUNNING"
    case paymentPending = "PAYMENT_PENDING"
    case partialPaymentPending = "PARTIAL_PAYMENT_PENDING"
    case failed = "FAILED"
    case resultUnknown = "RESULT_UNKNOWN"

    var label: String {
        switch self {
        case .running: return "执行中"
        case .paymentPending: return "待付款"
        case .partialPaymentPending: return "部分成功·待付款"
        case .failed: return "失败"
        case .resultUnknown: return "结果未知"
        }
    }
}

enum OrderStatus: String, Codable {
    case preparing = "PREPARING"
    case submitting = "SUBMITTING"
    case success = "SUCCESS"
    case failed = "FAILED"
    case unknown = "UNKNOWN"

    var label: String {
        switch self {
        case .preparing: return "准备中"
        case .submitting: return "提交中"
        case .success: return "预约成功"
        case .failed: return "失败"
        case .unknown: return "结果未知"
        }
    }
}

struct GatewayFormFields: Codable, Equatable {
    let partnerid: String
    let jsonData: String
    let sign: String
}

struct PaymentHandoffData: Codable, Equatable {
    let paymentUrl: String
    let formData: GatewayFormFields?
}

struct OrderRecord: Codable, Identifiable, Equatable {
    let id: String
    let accountId: String
    let slot: AccountSlot
    var seat: SeatInfo
    var selectionReason: String
    var status: OrderStatus
    var orderId: String?
    var fareFen: Int?
    var hasPayment: Bool
    var paymentError: String?
    var error: String?
    var submittedAt: Date?
    let createdAt: Date
    var updatedAt: Date

    var formattedFare: String {
        guard let fen = fareFen, fen >= 0 else { return "金额待确认" }
        return String(format: "￥%.2f", Double(fen) / 100.0)
    }
}

struct BookingTask: Codable, Identifiable, Equatable {
    let id: String
    let planId: String
    let routeLabel: String
    let date: String
    let depart: String
    let mode: BookingMode
    var status: TaskStatus
    var orders: [OrderRecord]
    var error: String?
    var preflightStartedAt: Date?
    var officialOpenObservedAt: Date?
    var seatRequestStartedAt: Date?
    let createdAt: Date
    var updatedAt: Date
}

struct PersistedState: Codable {
    var accounts: [AccountRecord] = []
    var plans: [BookingPlan] = []
    var tasks: [BookingTask] = []
}

enum BeijingTime {
    static let timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!

    static func todayString(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now)
    }

    static func formatDateTime(_ date: Date?) -> String {
        guard let date else { return "未记录" }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    /// Official booking window opens 20 minutes before departure in Beijing time.
    static func plannedOpeningDate(date: String, depart: String) -> Date? {
        let trimmedDate = date.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = depart.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard trimmedDate.count == 10, parts.count >= 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]) else { return nil }
        let second = parts.count >= 3 ? (Int(parts[2].prefix(2)) ?? 0) : 0
        let iso = String(format: "%@T%02d:%02d:%02d+08:00", trimmedDate, hour, minute, second)
        let formatter = ISO8601DateFormatter()
        guard let departure = formatter.date(from: iso) else { return nil }
        return departure.addingTimeInterval(-20 * 60)
    }
}

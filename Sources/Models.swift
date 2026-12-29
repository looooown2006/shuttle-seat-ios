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

/// How a booking attempt is started from the booking screen.
/// - `immediate`: official window already reports OPEN; submit now.
/// - `scheduled`: official window is not open yet; keep checking and submit as soon as it opens.
enum BookingStartMode: String {
    case immediate
    case scheduled
}

enum ShuttleBookingTiming {
    /// Start the early-grab plan this long before the calculated official opening
    /// (i.e. 10 minutes earlier than the usual departure-minus-20-minutes point).
    static let earlyGrabLeadTime: TimeInterval = 10 * 60
    /// Near the predicted opening, use second-level polling before switching to fast polling.
    static let preflightLeadTime: TimeInterval = 5
    /// While still far from the official opening, poll the official gateway this often.
    static let earlyPollInterval: TimeInterval = 5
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
        if shiftExpired { return "已过期" }
        if shiftBookedUp { return "已约满" }
        if bookingWindowClosed { return "预约窗口已关闭" }
        if bookingWindowNotOpen { return "等待官方开放" }
        if !canBook { return "官方已禁用" }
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

    var label: String {
        switch self {
        case .scheduled: return "待执行"
        case .running: return "执行中"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }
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
    case cancelled = "CANCELLED"
    case resultUnknown = "RESULT_UNKNOWN"

    var label: String {
        switch self {
        case .running: return "执行中"
        case .paymentPending: return "待付款"
        case .partialPaymentPending: return "部分成功·待付款"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        case .resultUnknown: return "结果未知"
        }
    }
}

enum OrderStatus: String, Codable {
    case preparing = "PREPARING"
    case submitting = "SUBMITTING"
    case success = "SUCCESS"
    case failed = "FAILED"
    case cancelled = "CANCELLED"
    case unknown = "UNKNOWN"

    var label: String {
        switch self {
        case .preparing: return "准备中"
        case .submitting: return "提交中"
        case .success: return "预约成功"
        case .failed: return "失败"
        case .cancelled: return "已取消"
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
        return String(format: "￥%.2f", locale: BeijingTime.posixLocale, Double(fen) / 100.0)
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

    func isPaymentExpired(now: Date = Date()) -> Bool {
        if let departure = BeijingTime.departureDate(date: date, depart: depart) {
            return departure <= now
        }
        return now.timeIntervalSince(createdAt) >= 2 * 3600
    }

    func activePayableOrderCount(now: Date = Date()) -> Int {
        guard !isPaymentExpired(now: now) else { return 0 }
        return orders.filter { $0.status == .success && $0.hasPayment }.count
    }
}

struct PersistedState: Codable {
    var accounts: [AccountRecord] = []
    var plans: [BookingPlan] = []
    var tasks: [BookingTask] = []
}

enum BeijingTime {
    static let timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!
    static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let lock = NSLock()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = posixLocale
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = posixLocale
        f.timeZone = timeZone
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    static func todayString(now: Date = Date()) -> String {
        lock.lock()
        defer { lock.unlock() }
        return dayFormatter.string(from: now)
    }

    static func formatDateTime(_ date: Date?) -> String {
        guard let date else { return "未记录" }
        lock.lock()
        defer { lock.unlock() }
        return dateTimeFormatter.string(from: date)
    }

    static func formatCountdown(to target: Date, now: Date = Date()) -> String {
        let diff = target.timeIntervalSince(now)
        if diff <= 0 { return "已到开放时间" }
        let remaining = Int(ceil(min(diff, Double(Int.max / 2))))
        if remaining < 60 { return "\(remaining) 秒后开放" }
        let hours = remaining / 3600
        let minutes = (remaining % 3600) / 60
        let seconds = remaining % 60
        if hours > 0 {
            return String(format: "%d小时 %02d分后开放", locale: posixLocale, hours, minutes)
        }
        return String(format: "%02d:%02d 后开放", locale: posixLocale, minutes, seconds)
    }

    static func departureDate(date: String, depart: String) -> Date? {
        let trimmedDate = date.trimmingCharacters(in: .whitespacesAndNewlines)
        let dateParts = trimmedDate.split(separator: "-", omittingEmptySubsequences: false)
        let timeParts = depart.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard dateParts.count == 3,
              dateParts[0].count == 4, dateParts[1].count == 2, dateParts[2].count == 2,
              let year = Int(dateParts[0]), let month = Int(dateParts[1]), let day = Int(dateParts[2]),
              timeParts.count >= 2,
              let hour = Int(timeParts[0]), let minute = Int(timeParts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        let second = timeParts.count >= 3 ? (Int(timeParts[2].prefix(2)) ?? 0) : 0
        guard (0...59).contains(second) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard comps.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: comps)
    }

    /// Official booking window opens 20 minutes before departure in Beijing time.
    static func plannedOpeningDate(date: String, depart: String) -> Date? {
        departureDate(date: date, depart: depart)?.addingTimeInterval(-20 * 60)
    }
}

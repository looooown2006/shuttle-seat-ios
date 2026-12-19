import Foundation

enum CampusEntryRoute: String, Codable {
    case direct
    case webVPN
}

enum CampusLocation: String, Codable, CaseIterable, Identifiable {
    case hepingjie
    case liangxiang
    case wangjing

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hepingjie: return "和平街"
        case .liangxiang: return "良乡"
        case .wangjing: return "望京"
        }
    }

    var formValue: String {
        switch self {
        case .hepingjie: return "2"
        case .liangxiang: return "1"
        case .wangjing: return "3"
        }
    }

    static func normalized(_ list: [CampusLocation]) -> [CampusLocation] {
        var result: [CampusLocation] = []
        for campus in allCases where list.contains(campus) {
            result.append(campus)
        }
        return result.isEmpty ? [.hepingjie] : result
    }

    static func formattedSummary(_ list: [CampusLocation]) -> String {
        let ordered = normalized(list)
        if ordered.count == allCases.count {
            return "全部三校区"
        }
        if ordered.count == 1 {
            return "\(ordered[0].title)校区"
        }
        return ordered.map(\.title).joined(separator: " / ")
    }
}

struct CampusEntryProfile: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var label: String = ""
    var name: String = ""
    var idCardType: String = "身份证"
    var idCard: String = ""
    var mobile: String = ""
    var genderValue: String = "1"
    var campuses: [CampusLocation] = [.liangxiang]
    var licensePlate: String = ""
    var reason: String = "入校办事"
    var isDefault: Bool = false

    var campus: CampusLocation {
        get { campuses.first ?? .liangxiang }
        set { campuses = [newValue] }
    }

    enum CodingKeys: String, CodingKey {
        case id, label, name, idCardType, idCard, mobile, genderValue, campuses, campus, licensePlate, reason, isDefault
    }

    init(
        id: String = UUID().uuidString,
        label: String = "",
        name: String = "",
        idCardType: String = "身份证",
        idCard: String = "",
        mobile: String = "",
        genderValue: String = "1",
        campus: CampusLocation = .liangxiang,
        campuses: [CampusLocation]? = nil,
        licensePlate: String = "",
        reason: String = "入校办事",
        isDefault: Bool = false
    ) {
        self.id = id
        self.label = label
        self.name = name
        self.idCardType = idCardType
        self.idCard = idCard
        self.mobile = mobile
        self.genderValue = genderValue
        self.campuses = CampusLocation.normalized(campuses ?? [campus])
        self.licensePlate = licensePlate
        self.reason = reason
        self.isDefault = isDefault
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        idCardType = try c.decodeIfPresent(String.self, forKey: .idCardType) ?? "身份证"
        idCard = try c.decodeIfPresent(String.self, forKey: .idCard) ?? ""
        mobile = try c.decodeIfPresent(String.self, forKey: .mobile) ?? ""
        genderValue = try c.decodeIfPresent(String.self, forKey: .genderValue) ?? "1"
        if let decodedList = try c.decodeIfPresent([CampusLocation].self, forKey: .campuses), !decodedList.isEmpty {
            campuses = CampusLocation.normalized(decodedList)
        } else if let legacy = try c.decodeIfPresent(CampusLocation.self, forKey: .campus) {
            campuses = [legacy]
        } else {
            campuses = [.liangxiang]
        }
        licensePlate = try c.decodeIfPresent(String.self, forKey: .licensePlate) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? "入校办事"
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let normalized = CampusLocation.normalized(campuses)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(name, forKey: .name)
        try c.encode(idCardType, forKey: .idCardType)
        try c.encode(idCard, forKey: .idCard)
        try c.encode(mobile, forKey: .mobile)
        try c.encode(genderValue, forKey: .genderValue)
        try c.encode(normalized, forKey: .campuses)
        try c.encode(normalized[0], forKey: .campus)
        try c.encode(licensePlate, forKey: .licensePlate)
        try c.encode(reason, forKey: .reason)
        try c.encode(isDefault, forKey: .isDefault)
    }
}

struct CampusEntryRecord: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var profileId: String
    var campuses: [CampusLocation]
    var day: String
    var submittedAt: Date
    var sessionId: String?
    var route: CampusEntryRoute
    var source: CampusEntrySource
    var status: CampusEntryRecordStatus

    var campus: CampusLocation {
        get { campuses.first ?? .hepingjie }
        set { campuses = [newValue] }
    }

    enum CodingKeys: String, CodingKey {
        case id, profileId, campuses, campus, day, submittedAt, sessionId, route, source, status
    }

    init(
        id: String = UUID().uuidString,
        profileId: String,
        campus: CampusLocation,
        day: String,
        submittedAt: Date,
        sessionId: String?,
        route: CampusEntryRoute,
        source: CampusEntrySource,
        status: CampusEntryRecordStatus
    ) {
        self.init(
            id: id, profileId: profileId, campuses: [campus], day: day,
            submittedAt: submittedAt, sessionId: sessionId, route: route, source: source, status: status
        )
    }

    init(
        id: String = UUID().uuidString,
        profileId: String,
        campuses: [CampusLocation],
        day: String,
        submittedAt: Date,
        sessionId: String?,
        route: CampusEntryRoute,
        source: CampusEntrySource,
        status: CampusEntryRecordStatus
    ) {
        self.id = id
        self.profileId = profileId
        self.campuses = CampusLocation.normalized(campuses)
        self.day = day
        self.submittedAt = submittedAt
        self.sessionId = sessionId
        self.route = route
        self.source = source
        self.status = status
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        profileId = try c.decode(String.self, forKey: .profileId)
        if let decodedList = try c.decodeIfPresent([CampusLocation].self, forKey: .campuses), !decodedList.isEmpty {
            campuses = CampusLocation.normalized(decodedList)
        } else if let legacy = try c.decodeIfPresent(CampusLocation.self, forKey: .campus) {
            campuses = [legacy]
        } else {
            campuses = [.hepingjie]
        }
        day = try c.decode(String.self, forKey: .day)
        submittedAt = try c.decode(Date.self, forKey: .submittedAt)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        route = try c.decode(CampusEntryRoute.self, forKey: .route)
        source = try c.decode(CampusEntrySource.self, forKey: .source)
        status = try c.decode(CampusEntryRecordStatus.self, forKey: .status)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let normalized = CampusLocation.normalized(campuses)
        try c.encode(id, forKey: .id)
        try c.encode(profileId, forKey: .profileId)
        try c.encode(normalized, forKey: .campuses)
        try c.encode(normalized[0], forKey: .campus)
        try c.encode(day, forKey: .day)
        try c.encode(submittedAt, forKey: .submittedAt)
        try c.encodeIfPresent(sessionId, forKey: .sessionId)
        try c.encode(route, forKey: .route)
        try c.encode(source, forKey: .source)
        try c.encode(status, forKey: .status)
    }
}

enum CampusEntrySource: String, Codable {
    case app
    case shortcut
    case deepLink
}

enum CampusEntryRecordStatus: String, Codable {
    case submitted
    case unknown
}

enum CampusEntryOutcome: Equatable {
    case success(CampusEntryRecord)
    case alreadySubmitted(CampusEntryRecord)
    case failure(String)
    case resultUnknown(String)

    var message: String {
        switch self {
        case .success: return "入校申请已提交，请在官方平台查看审核结果。"
        case .alreadySubmitted: return "该人员当日已有提交记录。"
        case .failure(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "入校申请未完成，请打开应用检查登录和申请信息。" : trimmed
        case .resultUnknown: return "提交结果待确认，请先在官方平台核实记录。"
        }
    }

    var isSuccess: Bool {
        switch self {
        case .success, .alreadySubmitted: return true
        case .failure, .resultUnknown: return false
        }
    }
}

struct CampusEntryStartData {
    var formId: String
    var departmentId: Int
    var departmentName: String
    var name: String
    var idCardType: String
    var idCard: String
    var mobile: String
    var genderOptions: [CampusEntryFormOption]
    var campusOptions: [CampusEntryFormOption]
}

struct CampusEntryBaseInfo {
    var name: String
    var idCardType: String
    var idCard: String
    var mobile: String
}

// Preserve server option fields and scalar types when submitting the selected option.
struct CampusEntryFormOption: Codable, Equatable {
    private var fields: [String: CampusEntryJSONValue]

    var _id: String { fields["_id"]?.stringValue ?? fields["id"]?.stringValue ?? "" }
    var name: String { fields["name"]?.stringValue ?? fields["label"]?.stringValue ?? "" }
    var value: String { fields["value"]?.stringValue ?? "" }

    init(_id: String, name: String, value: String) {
        fields = ["_id": .string(_id), "name": .string(name), "value": .string(value)]
    }

    init(_id: String, name: String, intValue: Int64) {
        fields = ["_id": .string(_id), "name": .string(name), "value": .int(intValue)]
    }

    init(json: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        fields = try JSONDecoder().decode([String: CampusEntryJSONValue].self, from: data)
        guard !_id.isEmpty, !value.isEmpty else {
            throw CampusEntryError.invalidResponse(detail: "表单选项格式无效")
        }
    }

    init(from decoder: Decoder) throws {
        fields = try decoder.singleValueContainer().decode([String: CampusEntryJSONValue].self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(fields)
    }

    func selectedJSON() throws -> [String: Any] {
        let data = try JSONEncoder().encode(fields)
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CampusEntryError.invalidResponse(detail: "表单选项序列化失败")
        }
        json["imgSrc"] = ""
        json["disabled"] = false
        json["defaultChecked"] = true
        return json
    }

    static let fallbackGenderOptions = [
        CampusEntryFormOption(_id: "iElvb2q93sxA7LPrJukFp", name: "男", value: "1"),
        CampusEntryFormOption(_id: "rTiU7bUQq29l0UamMHCjH", name: "女", value: "2")
    ]

    static let fallbackCampusOptions = [
        CampusEntryFormOption(_id: "q3WAcCAAKWABYEc8K9iWR", name: "良乡", value: "1"),
        CampusEntryFormOption(_id: "7F3tMGu8nVjAnMEH6S7rl", name: "和平街", value: "2"),
        CampusEntryFormOption(_id: "S8dpsLrPNjNDkQkONZ2Mo", name: "望京", intValue: 3)
    ]
}

private indirect enum CampusEntryJSONValue: Codable, Equatable {
    case string(String)
    case int(Int64)
    case number(Double)
    case bool(Bool)
    case object([String: CampusEntryJSONValue])
    case array([CampusEntryJSONValue])
    case null

    var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .number(let value): return NSNumber(value: value).stringValue
        default: return nil
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Int64.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode([String: CampusEntryJSONValue].self) { self = .object(value) }
        else { self = .array(try container.decode([CampusEntryJSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

struct VisitorQRLoginSession: Identifiable, Equatable {
    var id: String { sessionId }
    var sessionId: String
    var qrURL: String
    var expiresAt: Date
    var route: CampusEntryRoute
}

enum VisitorQRPollResult: Equatable {
    case pending
    case expired
    case authenticated(CampusVisitorSession)
}

enum CampusEntryError: Error, LocalizedError, Equatable {
    case authenticationRequired
    case transport
    case invalidResponse(detail: String? = nil)
    case applicationUnavailable(detail: String? = nil)
    case invalidProfile
    case invalidDateRange
    case submissionUnknown(sessionId: String?)

    var errorDescription: String? {
        switch self {
        case .authenticationRequired: return "访客登录已失效，请重新扫码登录。"
        case .transport: return "入校平台连接失败，请检查网络。"
        case .invalidResponse(let detail):
            let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                return "入校平台响应异常（\(trimmed)），请稍后重试。"
            }
            return "入校平台响应异常，请稍后重试。"
        case .applicationUnavailable(let detail):
            let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                return "入校平台未接受此申请：\(trimmed)"
            }
            return "入校平台暂未接受此申请，请在官方平台确认。"
        case .invalidProfile: return "申请信息不完整或选项已变更，请检查后重试。"
        case .invalidDateRange: return "入校时间范围无效。"
        case .submissionUnknown: return "提交结果待确认，请先在官方平台核实记录。"
        }
    }

    var allowsRouteFallback: Bool {
        switch self {
        case .authenticationRequired, .transport, .invalidResponse: return true
        default: return false
        }
    }
}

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
}

struct CampusEntryProfile: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var label: String = ""
    var name: String = ""
    var idCardType: String = "身份证"
    var idCard: String = ""
    var mobile: String = ""
    var genderValue: String = "1"
    var campus: CampusLocation = .liangxiang
    var licensePlate: String = ""
    var reason: String = "入校办事"
    var isDefault: Bool = false
}

struct CampusEntryRecord: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var profileId: String
    var campus: CampusLocation
    var day: String
    var submittedAt: Date
    var sessionId: String?
    var route: CampusEntryRoute
    var source: CampusEntrySource
    var status: CampusEntryRecordStatus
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
        case .failure: return "入校申请未完成，请打开应用检查登录和申请信息。"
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

    var _id: String { fields["_id"]?.stringValue ?? "" }
    var name: String { fields["name"]?.stringValue ?? fields["label"]?.stringValue ?? "" }
    var value: String { fields["value"]?.stringValue ?? "" }

    init(_id: String, name: String, value: String) {
        fields = ["_id": .string(_id), "name": .string(name), "value": .string(value)]
    }

    init(json: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        fields = try JSONDecoder().decode([String: CampusEntryJSONValue].self, from: data)
        guard !_id.isEmpty, !value.isEmpty else { throw CampusEntryError.invalidResponse }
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
            throw CampusEntryError.invalidResponse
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
        CampusEntryFormOption(_id: "S8dpsLrPNjNDkQkONZ2Mo", name: "望京", value: "3")
    ]
}

private indirect enum CampusEntryJSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: CampusEntryJSONValue])
    case array([CampusEntryJSONValue])
    case null

    var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .number(let value): return NSNumber(value: value).stringValue
        default: return nil
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode([String: CampusEntryJSONValue].self) { self = .object(value) }
        else { self = .array(try container.decode([CampusEntryJSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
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

enum CampusEntryError: Error, LocalizedError {
    case authenticationRequired
    case transport
    case invalidResponse
    case applicationUnavailable
    case invalidProfile
    case invalidDateRange
    case submissionUnknown(sessionId: String?)

    var errorDescription: String? {
        switch self {
        case .authenticationRequired: return "访客登录已失效，请重新扫码登录。"
        case .transport: return "入校平台连接失败，请检查网络。"
        case .invalidResponse: return "入校平台响应异常，请稍后重试。"
        case .applicationUnavailable: return "入校平台暂未接受此申请，请在官方平台确认。"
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

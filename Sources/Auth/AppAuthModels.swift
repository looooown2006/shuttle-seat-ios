import Foundation

struct AppAuthSession: Codable, Equatable {
    let username: String
    let deviceId: String
    let appId: String
    let accessToken: String
    let refreshToken: String
    let accessExpiresAt: TimeInterval
    var lastVerifiedAt: TimeInterval
}

struct AppAuthResponse: Decodable {
    let ok: Bool?
    let username: String?
    let deviceId: String?
    let appId: String?
    let accessToken: String?
    let refreshToken: String?
    let expiresAt: TimeInterval?
    let error: String?
}

struct AppAuthJWTPayload: Decodable, Equatable {
    let sub: String?
    let did: String?
    let app: String?
    let exp: TimeInterval?
}

enum AppAuthError: Error, LocalizedError, Equatable {
    case invalidBaseURL
    case invalidCredentials
    case rateLimited
    case deviceLimitReached
    case appNotAllowed
    case sessionRevoked
    case integrityViolation
    case serverError(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL: return "认证地址无效"
        case .invalidCredentials: return "账号或密码错误"
        case .rateLimited: return "尝试次数过多，请稍后再试"
        case .deviceLimitReached: return "已绑定设备达到上限"
        case .appNotAllowed: return "该账号未授权此应用"
        case .sessionRevoked: return "会话已失效，请重新登录"
        case .integrityViolation: return "运行环境异常，已锁定"
        case .serverError(let msg): return msg
        case .networkError(let msg): return msg
        }
    }

    var isFatalAuthFailure: Bool {
        switch self {
        case .invalidCredentials, .appNotAllowed, .sessionRevoked, .integrityViolation:
            return true
        case .invalidBaseURL, .rateLimited, .deviceLimitReached, .serverError, .networkError:
            return false
        }
    }
}

enum AppAuthJWTDecoder {
    static func decodePayload(_ jwt: String) -> AppAuthJWTPayload? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONDecoder().decode(AppAuthJWTPayload.self, from: data)
    }
}

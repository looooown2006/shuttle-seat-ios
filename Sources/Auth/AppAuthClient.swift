import Foundation

final class AppAuthClient {
    private let baseURLString: String
    private let appId: String
    private let session: URLSession

    init(
        baseURLString: String = ObfuscatedStrings.authBaseURL,
        appId: String = ObfuscatedStrings.appId,
        session: URLSession? = nil
    ) {
        self.baseURLString = baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self.appId = appId
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 12
            config.timeoutIntervalForResource = 15
            config.httpCookieStorage = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    func login(
        username: String,
        password: String,
        deviceId: String,
        devicePublicKeyB64: String,
        deviceName: String,
        now: Date = Date()
    ) async throws -> AppAuthSession {
        let body: [String: Any] = [
            "username": username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "password": password,
            "deviceId": deviceId,
            "devicePublicKeyB64": devicePublicKeyB64,
            "deviceName": deviceName,
            "appId": appId
        ]
        let (status, parsed) = try await requestJSON(method: "POST", path: "/auth/login", body: body)
        guard status == 200,
              let access = parsed.accessToken,
              let refresh = parsed.refreshToken,
              let exp = parsed.expiresAt,
              let user = parsed.username else {
            throw mapError(status: status, code: parsed.error)
        }
        return AppAuthSession(
            username: user,
            deviceId: parsed.deviceId ?? deviceId,
            appId: parsed.appId ?? appId,
            accessToken: access,
            refreshToken: refresh,
            accessExpiresAt: exp,
            lastVerifiedAt: now.timeIntervalSince1970
        )
    }

    func refresh(
        session current: AppAuthSession,
        timestamp: Int,
        nonce: String,
        signatureB64: String,
        now: Date = Date()
    ) async throws -> AppAuthSession {
        let body: [String: Any] = [
            "username": current.username,
            "deviceId": current.deviceId,
            "refreshToken": current.refreshToken,
            "timestamp": timestamp,
            "nonce": nonce,
            "signatureB64": signatureB64,
            "appId": appId
        ]
        let (status, parsed) = try await requestJSON(method: "POST", path: "/auth/refresh", body: body)
        guard status == 200,
              let access = parsed.accessToken,
              let refresh = parsed.refreshToken,
              let exp = parsed.expiresAt else {
            throw mapError(status: status, code: parsed.error)
        }
        return AppAuthSession(
            username: parsed.username ?? current.username,
            deviceId: parsed.deviceId ?? current.deviceId,
            appId: parsed.appId ?? appId,
            accessToken: access,
            refreshToken: refresh,
            accessExpiresAt: exp,
            lastVerifiedAt: now.timeIntervalSince1970
        )
    }

    func verify(accessToken: String) async throws {
        let (status, parsed) = try await requestJSON(method: "GET", path: "/auth/verify", bearer: accessToken)
        guard status == 200, parsed.ok == true else {
            throw mapError(status: status, code: parsed.error)
        }
    }

    func logout(accessToken: String) async {
        _ = try? await requestJSON(method: "POST", path: "/auth/logout", body: [:], bearer: accessToken)
    }

    private func requestJSON(
        method: String,
        path: String,
        body: [String: Any]? = nil,
        bearer: String? = nil
    ) async throws -> (Int, AppAuthResponse) {
        guard let url = URL(string: baseURLString + path),
              url.scheme?.lowercased() == "https" else {
            throw AppAuthError.invalidBaseURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = (try? JSONDecoder().decode(AppAuthResponse.self, from: data)) ?? AppAuthResponse(
                ok: false, username: nil, deviceId: nil, appId: nil,
                accessToken: nil, refreshToken: nil, expiresAt: nil, error: nil
            )
            return (status, parsed)
        } catch let err as AppAuthError {
            throw err
        } catch {
            throw AppAuthError.networkError("网络异常，请稍后重试")
        }
    }

    private func mapError(status: Int, code: String?) -> AppAuthError {
        switch (status, code) {
        case (401, "invalid_credentials"):
            return .invalidCredentials
        case (429, _):
            return .rateLimited
        case (403, "device_limit_reached"):
            return .deviceLimitReached
        case (403, "app_not_allowed"):
            return .appNotAllowed
        case (401, _):
            return .sessionRevoked
        default:
            return .serverError(code ?? "认证失败 (\(status))")
        }
    }
}

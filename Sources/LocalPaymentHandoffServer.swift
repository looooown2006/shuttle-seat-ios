import Foundation
import Network
import Security

final class LocalPaymentHandoffServer {
    private struct Entry {
        let handoff: PaymentHandoffData
        let createdAt: Date
        var used: Bool
    }

    private final class ConnectionState {
        let connection: NWConnection
        var buffer = Data()
        var timeoutWorkItem: DispatchWorkItem?
        var responseSent = false

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    enum ParsedHTTPRequest: Equatable {
        case incomplete
        case complete(method: String, target: String)
        case badRequest
        case payloadTooLarge
    }

    static let maxRequestBytes = 16_384
    private static let maxEntries = 100
    private static let startTimeoutSeconds: TimeInterval = 5
    private static let readTimeoutSeconds: TimeInterval = 10
    private static let closeGraceSeconds: TimeInterval = 1
    private static let headerDelimiterCRLF = Data("\r\n\r\n".utf8)
    private static let headerDelimiterLF = Data("\n\n".utf8)

    private let ttl: TimeInterval = 10 * 60
    private let queue = DispatchQueue(label: "com.shuttleseat.ios.handoff-server")
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var startTimeoutWorkItem: DispatchWorkItem?
    private var pendingStart: [CheckedContinuation<UInt16, Error>] = []
    private var activeConnections: [ObjectIdentifier: ConnectionState] = [:]
    private var entries: [String: Entry] = [:]

    deinit {
        startTimeoutWorkItem?.cancel()
        listener?.cancel()
        for state in activeConnections.values {
            state.timeoutWorkItem?.cancel()
            state.connection.cancel()
        }
        let waiters = pendingStart
        pendingStart.removeAll()
        waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接服务已释放")) }
    }

    @discardableResult
    func warmUp() async throws -> UInt16 {
        try await ensureListening()
    }

    func issueURL(for handoff: PaymentHandoffData) async throws -> URL {
        guard Self.isSafeTrustedPaymentURL(handoff.paymentUrl) else {
            throw GatewayError("支付链接未通过域名校验")
        }
        if let form = handoff.formData {
            guard Self.hasValidFormFields(form) else {
                throw GatewayError("支付表单字段不完整")
            }
        }
        let port = try await ensureListening()
        let token = Self.randomToken()
        try await registerEntry(token: token, handoff: handoff, expectedPort: port)
        guard let url = URL(string: "http://127.0.0.1:\(port)/pay/\(token)") else {
            throw GatewayError("无法生成本地支付交接链接")
        }
        return url
    }

    func stop() {
        queue.sync {
            startTimeoutWorkItem?.cancel()
            startTimeoutWorkItem = nil
            let currentListener = listener
            listener = nil
            boundPort = nil
            entries.removeAll()
            let connections = Array(activeConnections.values)
            activeConnections.removeAll()
            let waiters = pendingStart
            pendingStart.removeAll()
            currentListener?.cancel()
            for state in connections {
                state.timeoutWorkItem?.cancel()
                state.connection.cancel()
            }
            waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接服务已停止")) }
        }
    }

    private func registerEntry(token: String, handoff: PaymentHandoffData, expectedPort: UInt16) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: GatewayError("本地支付交接服务已释放"))
                    return
                }
                guard self.listener != nil, self.boundPort == expectedPort else {
                    continuation.resume(throwing: GatewayError("本地支付交接服务已停止"))
                    return
                }
                let now = Date()
                self.entries = self.entries.filter { !$0.value.used && now.timeIntervalSince($0.value.createdAt) <= self.ttl }
                if self.entries.count >= Self.maxEntries {
                    let overflow = self.entries.count - Self.maxEntries + 1
                    let oldestKeys = self.entries
                        .sorted { $0.value.createdAt < $1.value.createdAt }
                        .prefix(overflow)
                        .map(\.key)
                    for key in oldestKeys {
                        self.entries.removeValue(forKey: key)
                    }
                }
                self.entries[token] = Entry(handoff: handoff, createdAt: now, used: false)
                continuation.resume(returning: ())
            }
        }
    }

    private func ensureListening() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: GatewayError("本地支付交接服务已释放"))
                    return
                }
                if let existing = self.boundPort, self.listener != nil {
                    continuation.resume(returning: existing)
                    return
                }
                self.pendingStart.append(continuation)
                guard self.listener == nil else { return }

                do {
                    let params = NWParameters.tcp
                    params.allowLocalEndpointReuse = true
                    params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                    let newListener = try NWListener(using: params)
                    self.listener = newListener

                    let timeout = DispatchWorkItem { [weak self, weak newListener] in
                        guard let self, let newListener, self.listener === newListener, self.boundPort == nil else { return }
                        self.startTimeoutWorkItem = nil
                        self.listener = nil
                        self.boundPort = nil
                        newListener.cancel()
                        let waiters = self.pendingStart
                        self.pendingStart.removeAll()
                        waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接服务启动超时")) }
                    }
                    self.startTimeoutWorkItem?.cancel()
                    self.startTimeoutWorkItem = timeout
                    self.queue.asyncAfter(deadline: .now() + Self.startTimeoutSeconds, execute: timeout)

                    newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                        guard let self, let newListener, self.listener === newListener else { return }
                        switch state {
                        case .ready:
                            self.startTimeoutWorkItem?.cancel()
                            self.startTimeoutWorkItem = nil
                            let waiters = self.pendingStart
                            self.pendingStart.removeAll()
                            if let port = newListener.port?.rawValue, port > 0 {
                                self.boundPort = port
                                waiters.forEach { $0.resume(returning: port) }
                            } else {
                                self.listener = nil
                                self.boundPort = nil
                                newListener.cancel()
                                waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接端口分配失败")) }
                            }
                        case .waiting:
                            // If a previously ready listener loses readiness (e.g. iOS background socket reclamation),
                            // tear it down so the next issueURL() cleanly binds a fresh listening socket.
                            if self.boundPort != nil {
                                self.startTimeoutWorkItem?.cancel()
                                self.startTimeoutWorkItem = nil
                                self.listener = nil
                                self.boundPort = nil
                                newListener.cancel()
                                let waiters = self.pendingStart
                                self.pendingStart.removeAll()
                                waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接服务已中断，请重试")) }
                            }
                        case .failed(let error):
                            self.startTimeoutWorkItem?.cancel()
                            self.startTimeoutWorkItem = nil
                            self.listener = nil
                            self.boundPort = nil
                            newListener.cancel()
                            let waiters = self.pendingStart
                            self.pendingStart.removeAll()
                            waiters.forEach { $0.resume(throwing: error) }
                        case .cancelled:
                            self.startTimeoutWorkItem?.cancel()
                            self.startTimeoutWorkItem = nil
                            self.listener = nil
                            self.boundPort = nil
                            let waiters = self.pendingStart
                            self.pendingStart.removeAll()
                            waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接服务已停止")) }
                        case .setup:
                            break
                        @unknown default:
                            break
                        }
                    }

                    newListener.newConnectionHandler = { [weak self] connection in
                        self?.handleConnection(connection)
                    }
                    newListener.start(queue: self.queue)
                } catch {
                    self.startTimeoutWorkItem?.cancel()
                    self.startTimeoutWorkItem = nil
                    self.listener = nil
                    self.boundPort = nil
                    let waiters = self.pendingStart
                    self.pendingStart.removeAll()
                    waiters.forEach { $0.resume(throwing: error) }
                }
            }
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let state = ConnectionState(connection: connection)
        activeConnections[id] = state

        scheduleConnectionTimeout(for: state, after: Self.readTimeoutSeconds)
        connection.stateUpdateHandler = { [weak self] connState in
            switch connState {
            case .failed, .cancelled:
                self?.cleanupConnection(id: id)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext(state: state)
    }

    private func scheduleConnectionTimeout(for state: ConnectionState, after seconds: TimeInterval) {
        let id = ObjectIdentifier(state.connection)
        state.timeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.closeConnection(id: id)
        }
        state.timeoutWorkItem = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func cleanupConnection(id: ObjectIdentifier) {
        if let state = activeConnections.removeValue(forKey: id) {
            state.timeoutWorkItem?.cancel()
            state.timeoutWorkItem = nil
        }
    }

    private func closeConnection(id: ObjectIdentifier) {
        guard let state = activeConnections.removeValue(forKey: id) else { return }
        state.timeoutWorkItem?.cancel()
        state.timeoutWorkItem = nil
        state.connection.cancel()
    }

    private func receiveNext(state: ConnectionState) {
        let id = ObjectIdentifier(state.connection)
        let remaining = max(1, Self.maxRequestBytes + 1 - state.buffer.count)
        state.connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
            guard let self, self.activeConnections[id] === state, !state.responseSent else { return }
            if let error {
                _ = error
                self.closeConnection(id: id)
                return
            }
            if let data, !data.isEmpty {
                state.buffer.append(data)
            }
            switch Self.parseHTTPRequest(from: state.buffer) {
            case .complete(let method, let target):
                let result = self.route(method: method, target: target)
                self.sendResponse(
                    state: state,
                    status: result.status,
                    html: result.html,
                    isHead: method == "HEAD",
                    allowHeader: result.allowHeader
                )
            case .badRequest:
                self.sendResponse(
                    state: state,
                    status: "400 Bad Request",
                    html: "<!doctype html><meta charset=\"utf-8\"><title>Bad Request</title><p>Bad Request</p>",
                    isHead: false,
                    allowHeader: nil
                )
            case .payloadTooLarge:
                self.sendResponse(
                    state: state,
                    status: "413 Payload Too Large",
                    html: "<!doctype html><meta charset=\"utf-8\"><title>Payload Too Large</title><p>Payload Too Large</p>",
                    isHead: false,
                    allowHeader: nil
                )
            case .incomplete:
                if isComplete {
                    if state.buffer.isEmpty {
                        self.closeConnection(id: id)
                    } else {
                        self.sendResponse(
                            state: state,
                            status: "400 Bad Request",
                            html: "<!doctype html><meta charset=\"utf-8\"><title>Bad Request</title><p>Bad Request</p>",
                            isHead: false,
                            allowHeader: nil
                        )
                    }
                    return
                }
                self.receiveNext(state: state)
            }
        }
    }

    private func sendResponse(state: ConnectionState, status: String, html: String, isHead: Bool, allowHeader: String?) {
        let id = ObjectIdentifier(state.connection)
        state.responseSent = true
        let bodyData = Data(html.utf8)
        var header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(bodyData.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Referrer-Policy: no-referrer\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "X-Frame-Options: DENY\r\n"
        if let allowHeader {
            header += "Allow: \(allowHeader)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        var response = Data(header.utf8)
        if !isHead {
            response.append(bodyData)
        }

        state.connection.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, self.activeConnections[id] === state else { return }
            if error != nil {
                self.closeConnection(id: id)
                return
            }
            // Wait briefly for the client to finish reading and close cleanly instead of sending an immediate TCP RST.
            self.scheduleConnectionTimeout(for: state, after: Self.closeGraceSeconds)
            state.connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] _, _, _, _ in
                self?.closeConnection(id: id)
            }
        })
    }

    static func parseHTTPRequest(from buffer: Data) -> ParsedHTTPRequest {
        let delimiterRange = buffer.range(of: headerDelimiterCRLF) ?? buffer.range(of: headerDelimiterLF)
        guard let delimiterRange else {
            return buffer.count > maxRequestBytes ? .payloadTooLarge : .incomplete
        }
        let headerData = buffer[..<delimiterRange.lowerBound]
        if headerData.count > maxRequestBytes {
            return .payloadTooLarge
        }
        let headerText = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) ?? ""
        let lines = headerText.split(whereSeparator: \.isNewline)
        guard let firstLine = lines.first else { return .badRequest }
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2 || (parts.count == 3 && parts[2].hasPrefix("HTTP/")) else {
            return .badRequest
        }
        let method = String(parts[0])
        let target = String(parts[1])

        var declaredContentLength: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                let rawValue = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard let parsed = Int(rawValue), parsed >= 0 else { return .badRequest }
                if let existing = declaredContentLength, existing != parsed {
                    return .badRequest
                }
                if parsed > maxRequestBytes {
                    return .payloadTooLarge
                }
                declaredContentLength = parsed
            }
        }

        let bodyOffset = buffer.distance(from: buffer.startIndex, to: delimiterRange.upperBound)
        if let contentLength = declaredContentLength {
            if bodyOffset + contentLength > maxRequestBytes {
                return .payloadTooLarge
            }
            if buffer.count - bodyOffset < contentLength {
                return .incomplete
            }
        }
        return .complete(method: method, target: target)
    }

    static func extractPath(from rawTarget: String) -> String? {
        guard !rawTarget.isEmpty,
              !rawTarget.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        if rawTarget.hasPrefix("/") {
            let withoutQuery = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget
            let withoutFragment = withoutQuery.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutQuery
            return withoutFragment.removingPercentEncoding
        }
        guard let components = URLComponents(string: rawTarget),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return components.path
    }

    static func extractPayToken(from path: String) -> String? {
        guard path.hasPrefix("/pay/") else { return nil }
        var rest = String(path.dropFirst("/pay/".count))
        if rest.hasSuffix("/") {
            rest.removeLast()
        }
        guard !rest.isEmpty, rest.count <= 128 else { return nil }
        let valid = rest.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar.value == 0x2D
                || scalar.value == 0x5F
        }
        return valid ? rest : nil
    }

    private func route(method: String, target: String) -> (status: String, html: String, allowHeader: String?) {
        guard let path = Self.extractPath(from: target) else {
            return ("400 Bad Request", "<!doctype html><meta charset=\"utf-8\"><title>Bad Request</title><p>Bad Request</p>", nil)
        }
        guard let token = Self.extractPayToken(from: path) else {
            return ("404 Not Found", "<!doctype html><meta charset=\"utf-8\"><title>Not Found</title><p>Not Found</p>", nil)
        }
        guard ["GET", "HEAD", "POST"].contains(method) else {
            return ("405 Method Not Allowed", "<!doctype html><meta charset=\"utf-8\"><title>Method Not Allowed</title><p>Method Not Allowed</p>", "GET, HEAD, POST")
        }
        guard var entry = entries[token], !entry.used,
              Date().timeIntervalSince(entry.createdAt) <= ttl else {
            if method != "HEAD" {
                entries.removeValue(forKey: token)
            }
            return ("410 Gone", Self.pageHTML(
                title: "支付链接已失效",
                body: "<h2>支付链接已失效或已使用</h2><p>请返回班车预约 App 重新生成。</p>"
            ), nil)
        }
        if method == "HEAD" || method == "GET" {
            let safePath = "/pay/\(token)"
            return ("200 OK", Self.pageHTML(
                title: "微信支付交接",
                body: """
                <h2>官方微信支付交接</h2>
                <p>确认后将前往官方收银台，付款由你本人完成。</p>
                <form method="post" action="\(safePath)" onsubmit="var b=this.querySelector('button');if(b.disabled)return false;b.disabled=true;b.textContent='正在打开官方支付…';"><button type="submit">继续到官方微信支付</button></form>
                """
            ), nil)
        }
        entry.used = true
        entries.removeValue(forKey: token)
        guard Self.isSafeTrustedPaymentURL(entry.handoff.paymentUrl) else {
            return ("400 Bad Request", Self.pageHTML(
                title: "无效支付目标",
                body: "<h2>支付目标未通过校验</h2><p>请返回班车预约 App 重新核对。</p>"
            ), nil)
        }
        let action = Self.escapeHtml(entry.handoff.paymentUrl)
        if let form = entry.handoff.formData {
            guard Self.hasValidFormFields(form) else {
                return ("400 Bad Request", Self.pageHTML(
                    title: "支付数据不完整",
                    body: "<h2>支付表单数据不完整</h2><p>请返回班车预约 App 重新核对。</p>"
                ), nil)
            }
            return ("200 OK", Self.pageHTML(
                title: "正在前往官方支付",
                body: """
                <p>正在打开官方支付页…</p>
                <form id="f" method="post" action="\(action)">
                  <input type="hidden" name="partnerid" value="\(Self.escapeHtml(form.partnerid))">
                  <input type="hidden" name="jsonData" value="\(Self.escapeHtml(form.jsonData))">
                  <input type="hidden" name="sign" value="\(Self.escapeHtml(form.sign))">
                  <noscript><button type="submit">继续前往官方支付页</button></noscript>
                </form>
                <script>document.getElementById('f').submit();</script>
                """
            ), nil)
        }
        return ("200 OK", "<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta name=\"color-scheme\" content=\"light dark\"><meta http-equiv=\"refresh\" content=\"0;url=\(action)\"><title>正在前往官方支付</title><p><a href=\"\(action)\">继续前往官方支付页</a></p>", nil)
    }

    private static func isSafeTrustedPaymentURL(_ urlString: String) -> Bool {
        guard !urlString.isEmpty, urlString.count <= 4096,
              !urlString.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            return false
        }
        return OfficialClient.isTrustedPaymentURL(urlString)
    }

    private static func hasValidFormFields(_ form: GatewayFormFields) -> Bool {
        !form.partnerid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !form.jsonData.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !form.sign.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func pageHTML(title: String, body: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark">
        <title>\(escapeHtml(title))</title>
        <style>:root{color-scheme:light dark;--bg:#f5f6f8;--card:#fff;--fg:#111827;--muted:#6b7280;--border:#e5e7eb;--btn:#07c160;--btn-active:#06ad56}@media(prefers-color-scheme:dark){:root{--bg:#0f1115;--card:#181b20;--fg:#f3f4f6;--muted:#9ca3af;--border:#2b303a}}*{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:center;padding:20px;background:var(--bg);color:var(--fg);font-family:-apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif}main{width:100%;max-width:420px;background:var(--card);border:1px solid var(--border);border-radius:16px;padding:28px 22px;text-align:center}h2{margin:0 0 10px;font-size:20px;line-height:1.35}p{margin:0 0 22px;font-size:14px;line-height:1.6;color:var(--muted)}p:last-child{margin-bottom:0}button{width:100%;padding:14px 16px;font-size:17px;font-weight:600;background:var(--btn);color:#fff;border:0;border-radius:10px;cursor:pointer;-webkit-tap-highlight-color:transparent}button:active{background:var(--btn-active)}button:disabled{opacity:.65;cursor:default}</style>
        <main>\(body)</main>
        """
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func escapeHtml(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}

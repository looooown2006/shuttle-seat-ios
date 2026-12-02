import Foundation
import Network
import Security

final class LocalPaymentHandoffServer {
    private struct Entry {
        let handoff: PaymentHandoffData
        let createdAt: Date
        var used: Bool
    }

    private let ttl: TimeInterval = 10 * 60
    private let queue = DispatchQueue(label: "com.shuttleseat.ios.handoff-server")
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var pendingStart: [CheckedContinuation<UInt16, Error>] = []
    private var entries: [String: Entry] = [:]

    deinit {
        listener?.cancel()
    }

    func issueURL(for handoff: PaymentHandoffData) async throws -> URL {
        guard OfficialClient.isTrustedPaymentURL(handoff.paymentUrl) else {
            throw GatewayError("支付链接未通过域名校验")
        }
        let port = try await ensureListening()
        let token = Self.randomToken()
        queue.sync {
            let now = Date()
            entries = entries.filter { !$0.value.used && now.timeIntervalSince($0.value.createdAt) <= ttl }
            entries[token] = Entry(handoff: handoff, createdAt: now, used: false)
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/pay/\(token)") else {
            throw GatewayError("无法生成本地支付交接链接")
        }
        return url
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            boundPort = nil
            entries.removeAll()
            let waiters = pendingStart
            pendingStart.removeAll()
            waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接服务已停止")) }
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
                    params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                    let newListener = try NWListener(using: params)
                    self.listener = newListener

                    newListener.stateUpdateHandler = { [weak self] state in
                        guard let self, self.listener === newListener else { return }
                        switch state {
                        case .ready:
                            let waiters = self.pendingStart
                            self.pendingStart.removeAll()
                            if let port = newListener.port?.rawValue {
                                self.boundPort = port
                                waiters.forEach { $0.resume(returning: port) }
                            } else {
                                self.listener = nil
                                self.boundPort = nil
                                newListener.cancel()
                                waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接端口分配失败")) }
                            }
                        case .failed(let error):
                            self.listener = nil
                            self.boundPort = nil
                            let waiters = self.pendingStart
                            self.pendingStart.removeAll()
                            waiters.forEach { $0.resume(throwing: error) }
                        case .cancelled:
                            self.listener = nil
                            self.boundPort = nil
                            let waiters = self.pendingStart
                            self.pendingStart.removeAll()
                            waiters.forEach { $0.resume(throwing: GatewayError("本地支付交接服务已停止")) }
                        default:
                            break
                        }
                    }

                    newListener.newConnectionHandler = { [weak self] connection in
                        self?.handleConnection(connection)
                    }
                    newListener.start(queue: self.queue)
                } catch {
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
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self else {
                connection.cancel()
                return
            }
            let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = raw.split(whereSeparator: \.isNewline).first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? ""
            let rawPath = parts.dropFirst().first.map(String.init) ?? ""
            let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""

            let (status, html) = self.route(method: method, path: path)
            let bodyData = Data(html.utf8)
            let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
            var response = Data(header.utf8)
            response.append(bodyData)

            connection.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private func route(method: String, path: String) -> (String, String) {
        guard path.hasPrefix("/pay/"), ["GET", "POST"].contains(method) else {
            return ("404 Not Found", "<!doctype html><meta charset=\"utf-8\"><title>Not Found</title><p>Not Found</p>")
        }
        let token = String(path.dropFirst("/pay/".count))
        guard !token.isEmpty, var entry = entries[token], !entry.used,
              Date().timeIntervalSince(entry.createdAt) <= ttl else {
            entries.removeValue(forKey: token)
            return ("410 Gone", "<!doctype html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>支付链接已失效</title><main style=\"font-family:-apple-system,sans-serif;padding:28px\"><h2>支付链接已失效或已使用</h2><p>请返回班车预约 App 重新生成。</p></main>")
        }
        if method == "GET" {
            let safePath = Self.escapeHtml(path)
            return ("200 OK", """
            <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>微信支付交接</title>
            <main style="font-family:-apple-system,sans-serif;max-width:480px;margin:36px auto;padding:0 20px;text-align:center">
            <h2>官方微信支付交接</h2>
            <p style="color:#666">确认后将把订单表单提交至官方收银台，付款仍由你本人确认。</p>
            <form method="post" action="\(safePath)" onsubmit="var b=this.querySelector('button');if(b.disabled)return false;b.disabled=true;b.textContent='正在打开官方支付…';"><button type="submit" style="width:100%;padding:14px;font-size:17px;background:#07c160;color:#fff;border:0;border-radius:8px">继续到官方微信支付</button></form>
            </main>
            """)
        }
        entry.used = true
        entries.removeValue(forKey: token)
        let action = Self.escapeHtml(entry.handoff.paymentUrl)
        if let form = entry.handoff.formData {
            return ("200 OK", """
            <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>正在前往官方支付</title>
            <main style="font-family:-apple-system,sans-serif;padding:28px;text-align:center">
            <p>正在打开官方支付页…</p>
            <form id="f" method="post" action="\(action)">
              <input type="hidden" name="partnerid" value="\(Self.escapeHtml(form.partnerid))">
              <input type="hidden" name="jsonData" value="\(Self.escapeHtml(form.jsonData))">
              <input type="hidden" name="sign" value="\(Self.escapeHtml(form.sign))">
            </form>
            <script>document.getElementById('f').submit();</script>
            </main>
            """)
        }
        return ("200 OK", "<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"refresh\" content=\"0;url=\(action)\"><p><a href=\"\(action)\">继续前往官方支付页</a></p>")
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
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

import Foundation
import Network
import Combine

struct DebugLogEntry: Codable, Identifiable, Equatable {
    let id: Int
    let timestamp: String
    let level: String
    let module: String
    let message: String
}

enum DebugLog {
    static func info(_ module: String, _ message: String) {
        DebugLogStore.shared.append(level: "INFO", module: module, message: message)
    }

    static func warn(_ module: String, _ message: String) {
        DebugLogStore.shared.append(level: "WARN", module: module, message: message)
    }

    static func error(_ module: String, _ message: String) {
        DebugLogStore.shared.append(level: "ERROR", module: module, message: message)
    }
}

final class DebugLogStore: ObservableObject {
    static let shared = DebugLogStore()

    private static let enabledKey = "debug_lan_log_enabled"
    private static let maxEntries = 500
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    @Published private(set) var entryCount: Int = 0
    @Published var isEnabled: Bool {
        didSet {
            lock.lock()
            enabledMirror = isEnabled
            lock.unlock()
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                LANLogServer.shared.startIfEnabled()
                append(level: "INFO", module: "LOG", message: "局域网详细日志已开启")
            } else {
                LANLogServer.shared.stop()
            }
        }
    }

    private let lock = NSLock()
    private var enabledMirror: Bool
    private var entries: [DebugLogEntry] = []
    private var nextId = 1

    private init() {
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
        }
        let initial = UserDefaults.standard.bool(forKey: Self.enabledKey)
        self.enabledMirror = initial
        self.isEnabled = initial
    }

    func append(level: String, module: String, message: String) {
        lock.lock()
        guard enabledMirror else {
            lock.unlock()
            return
        }
        let safeMessage = Self.redact(message)
        let ts = Self.timeFormatter.string(from: Date())
        let entry = DebugLogEntry(id: nextId, timestamp: ts, level: level, module: module, message: safeMessage)
        nextId += 1
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        let count = entries.count
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.entryCount = count
        }
    }

    func snapshot() -> [DebugLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func plainText() -> String {
        snapshot().map { "[\($0.timestamp)] [\($0.level)] [\($0.module)] \($0.message)" }.joined(separator: "\n")
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.entryCount = 0
        }
    }

    static func redact(_ raw: String) -> String {
        var text = raw.count > 1200 ? String(raw.prefix(1200)) + "…" : raw
        let patterns: [(String, String)] = [
            ("(?i)(authorization)\\s*[:=]\\s*(?:bearer\\s+|basic\\s+)?[^\\r\\n,;]+", "$1=[REDACTED]"),
            ("(?i)(cookie|token|password|low_code_jwt|wengine_vpn_ticket[^=\\s]*)\\s*[:=]\\s*[^;\\s,\"']+", "$1=[REDACTED]"),
            ("\\b\\d{17}[0-9Xx]\\b", "[IDCARD]"),
            ("\\b1[3-9]\\d{9}\\b", "[PHONE]")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
            }
        }
        return text
    }
}

final class LANLogServer: ObservableObject {
    static let shared = LANLogServer()
    static let defaultPort: UInt16 = 18788

    @Published private(set) var isRunning = false
    @Published private(set) var boundPort: UInt16 = defaultPort
    @Published private(set) var lanURL: String = ""
    @Published private(set) var lastError: String = ""

    private let queue = DispatchQueue(label: "com.shuttleseat.ios.lan-log-server")
    private var listener: NWListener?
    private var didFallbackPort = false

    private init() {}

    func startIfEnabled() {
        guard DebugLogStore.shared.isEnabled else { return }
        start(port: Self.defaultPort)
    }

    func refreshAddress() {
        let port = boundPort
        let ip = Self.localWiFiIPv4() ?? "127.0.0.1"
        DispatchQueue.main.async { [weak self] in
            self?.lanURL = "http://\(ip):\(port)/"
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            DispatchQueue.main.async {
                self.isRunning = false
                self.lanURL = ""
            }
        }
    }

    private func start(port: UInt16) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.listener != nil { return }
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
                let newListener = try NWListener(using: params, on: nwPort)
                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let actualPort = newListener.port?.rawValue ?? port
                        let ip = Self.localWiFiIPv4() ?? "127.0.0.1"
                        DispatchQueue.main.async {
                            self.isRunning = true
                            self.boundPort = actualPort
                            self.lanURL = "http://\(ip):\(actualPort)/"
                            self.lastError = ""
                        }
                        DebugLog.info("LOG", "局域网日志服务已就绪: http://\(ip):\(actualPort)/")
                    case .failed(let error):
                        newListener.cancel()
                        self.listener = nil
                        if !self.didFallbackPort && port != 0 {
                            self.didFallbackPort = true
                            self.start(port: 0)
                            return
                        }
                        DispatchQueue.main.async {
                            self.isRunning = false
                            self.lastError = error.localizedDescription
                        }
                    case .cancelled:
                        DispatchQueue.main.async {
                            self.isRunning = false
                        }
                    default:
                        break
                    }
                }
                newListener.newConnectionHandler = { [weak self] connection in
                    self?.handle(connection)
                }
                self.listener = newListener
                newListener.start(queue: self.queue)
            } catch {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            let requestLine = data.flatMap { String(data: $0, encoding: .utf8) }?
                .components(separatedBy: "\r\n").first ?? ""
            let parts = requestLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            let rawPath = parts.dropFirst().first.map(String.init) ?? "/"
            let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

            let response: Data
            if method == "POST" && path == "/clear" {
                DebugLogStore.shared.clear()
                response = Self.httpResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":true}".utf8))
            } else if path == "/logs.json" {
                let body = (try? JSONEncoder().encode(DebugLogStore.shared.snapshot())) ?? Data("[]".utf8)
                response = Self.httpResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: body)
            } else if path == "/logs.txt" {
                let body = Data(DebugLogStore.shared.plainText().utf8)
                response = Self.httpResponse(status: "200 OK", contentType: "text/plain; charset=utf-8", body: body)
            } else {
                let body = Data(Self.viewerHTML.utf8)
                response = Self.httpResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: body)
            }
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private static func httpResponse(status: String, contentType: String, body: Data) -> Data {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        var data = Data(header.utf8)
        data.append(body)
        return data
    }

    static func localWiFiIPv4() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            guard addrFamily == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            guard name == "en0" || name == "en1" else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST
            ) == 0 {
                let ip = String(cString: hostname)
                if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                    address = ip
                    if name == "en0" { break }
                }
            }
        }
        return address
    }

    private static let viewerHTML = """
    <!doctype html>
    <html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>北中医工作台 · 实时日志</title>
    <style>
      body{margin:0;background:#0d1117;color:#e6edf3;font:13px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace}
      header{position:sticky;top:0;background:#161b22;border-bottom:1px solid #30363d;padding:10px 14px;display:flex;gap:8px;flex-wrap:wrap;align-items:center}
      input,select,button,a{background:#21262d;color:#e6edf3;border:1px solid #30363d;border-radius:6px;padding:5px 10px;font-size:12px;text-decoration:none}
      button:hover,a:hover{background:#30363d;cursor:pointer}
      #list{padding:10px 14px}
      .row{padding:4px 8px;border-bottom:1px solid #21262d;white-space:pre-wrap;word-break:break-word}
      .INFO{color:#8b949e}.WARN{color:#d29922}.ERROR{color:#f85149;background:rgba(248,81,73,.08)}
      .mod{color:#58a6ff;font-weight:600}.ts{color:#6e7681}
    </style></head><body>
    <header>
      <strong>实时诊断日志</strong>
      <input id="q" placeholder="筛选关键字..." />
      <select id="lv"><option value="">全部级别</option><option>INFO</option><option>WARN</option><option>ERROR</option></select>
      <button id="pause">暂停</button>
      <button id="clear">清空</button>
      <a href="/logs.txt" download="shuttleseat-logs.txt">导出 TXT</a>
      <span id="stat" style="color:#8b949e;margin-left:auto">0 条</span>
    </header>
    <div id="list"></div>
    <script>
      let paused=false,data=[];
      const list=document.getElementById('list'),q=document.getElementById('q'),lv=document.getElementById('lv'),stat=document.getElementById('stat');
      function esc(s){return s.replace(/[&<>]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;'}[c]))}
      function render(){
        const kw=q.value.trim().toLowerCase(),l=lv.value;
        const rows=data.filter(x=>(!l||x.level===l)&&(!kw||(x.module+' '+x.message).toLowerCase().includes(kw))).slice().reverse();
        stat.textContent=rows.length+' / '+data.length+' 条';
        list.innerHTML=rows.map(x=>`<div class="row ${x.level}"><span class="ts">[${x.timestamp}]</span> <span>[${x.level}]</span> <span class="mod">[${esc(x.module)}]</span> ${esc(x.message)}</div>`).join('')||'<div class="row ts">暂无日志</div>';
      }
      async function pull(){if(paused)return;try{const r=await fetch('/logs.json',{cache:'no-store'});data=await r.json();render();}catch(e){}}
      q.oninput=render;lv.onchange=render;
      document.getElementById('pause').onclick=e=>{paused=!paused;e.target.textContent=paused?'继续':'暂停';};
      document.getElementById('clear').onclick=async()=>{await fetch('/clear',{method:'POST'});data=[];render();};
      pull();setInterval(pull,1500);
    </script></body></html>
    """
}

import Foundation

// MARK: - 单个代理

struct LVProxy: Equatable {
    let host: String
    let port: Int
    let user: String?
    let pass: String?

    var key: String { "\(host):\(port)" }

    var display: String {
        user == nil ? "\(host):\(port)" : "\(host):\(port)(带认证)"
    }

    /// 配到 URLSession 上的代理字典
    func dictionary(socks: Bool) -> [AnyHashable: Any] {
        let p = NSNumber(value: port)
        if socks {
            return [
                "SOCKSEnable": NSNumber(value: 1),
                "SOCKSProxy": host,
                "SOCKSPort": p,
            ]
        }
        return [
            "HTTPEnable": NSNumber(value: 1),
            "HTTPProxy": host,
            "HTTPPort": p,
            "HTTPSEnable": NSNumber(value: 1),
            "HTTPSProxy": host,
            "HTTPSPort": p,
        ]
    }
}

// MARK: - 代理池（ipzan）

/// 一个账号领一个 IP，整条流水线都用它；不通就换一个，绝不回退直连
final class LVProxyPool {

    private let apiURL: String
    private let socks: Bool
    private let maxTotal: Int          // 0 = 不限
    private let autoAuth: Bool         // true = 自动补 format=json 拿账密，免白名单
    private(set) var authMode = ""     // "auth" 账密 / "ip" 白名单
    private let lock = NSLock()
    private let fetchLock = NSLock()
    private var pool: [LVProxy] = []
    private var bad = Set<String>()
    private var fetched = 0
    private var lastError = ""

    init(apiURL: String, socks: Bool = false, maxTotal: Int = 0, autoAuth: Bool = true) {
        self.apiURL = apiURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.socks = socks
        self.maxTotal = max(0, maxTotal)
        self.autoAuth = autoAuth
    }

    var enabled: Bool { !apiURL.isEmpty }

    var fetchedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return fetched
    }

    var availableCount: Int {
        lock.lock(); defer { lock.unlock() }
        return pool.count
    }

    var errorText: String {
        lock.lock(); defer { lock.unlock() }
        return lastError
    }

    // MARK: 领取

    /// 领一个可用代理；领不到就抛错（启用代理时不走直连）
    func acquire() async throws -> LVProxy {
        if let p = takeFromPool() { return p }

        if maxTotal > 0 && fetchedCount >= maxTotal {
            throw LVError.net("代理额度已用完（已取 \(fetchedCount)/\(maxTotal)）")
        }
        _ = try await refill(1)
        if let p = takeFromPool() { return p }
        throw LVError.net("领不到可用代理：\(errorText)")
    }

    private func takeFromPool() -> LVProxy? {
        lock.lock(); defer { lock.unlock() }
        while let p = pool.popLast() {
            if !bad.contains(p.key) { return p }
        }
        return nil
    }

    /// 预热：池里至少留 n 个
    func ensure(_ n: Int) async {
        guard enabled, n > 0 else { return }
        let need = n - availableCount
        if need <= 0 { return }
        _ = try? await refill(need)
    }

    func reportBad(_ p: LVProxy) {
        lock.lock()
        bad.insert(p.key)
        lock.unlock()
    }

    // MARK: 补货

    @discardableResult
    func refill(_ want: Int) async throws -> Int {
        guard enabled else { throw LVError.net("未配置代理 API") }

        fetchLock.lock()
        defer { fetchLock.unlock() }

        var n = max(1, want)
        if maxTotal > 0 {
            let left = maxTotal - fetchedCount
            if left <= 0 { return 0 }
            n = min(n, left)
        }

        let url = buildURL(n)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)

        var text = ""
        do {
            let req = URLRequest(url: URL(string: url) ?? URL(string: "https://127.0.0.1")!)
            let r = try await session.data(for: req)
            text = String(data: r.0, encoding: .utf8) ?? ""
        } catch {
            lock.lock(); lastError = "请求代理 API 失败：\(error.localizedDescription)"; lock.unlock()
            throw LVError.net(lastError)
        }

        let list = Self.parse(text, socks: socks)
        guard !list.isEmpty else {
            lock.lock()
            lastError = "代理 API 没返回 IP：" + String(text.prefix(120))
            lock.unlock()
            throw LVError.net(lastError)
        }

        var added = 0
        lock.lock()
        for p in list {
            if maxTotal > 0 && fetched >= maxTotal { break }
            if bad.contains(p.key) || pool.contains(where: { $0.key == p.key }) { continue }
            pool.append(p)
            fetched += 1
            added += 1
        }
        lock.unlock()
        return added
    }

    /// 把 num= 换成实际缺口；没有就补一个。
    /// autoAuth 时如果 URL 里没写 format 参数，自动补 format=json —— 让 ipzan 返回
    /// 带 account/password 的 JSON，走账密认证，就**不需要把本机公网 IP 加白名单**。
    private func buildURL(_ n: Int) -> String {
        var u = apiURL
        if autoAuth {
            let hasFmt = u.range(of: "[?&](format|type|fmt)=", options: [.regularExpression, .caseInsensitive])
            if hasFmt == nil { u += (u.contains("?") ? "&" : "?") + "format=json" }
        }
        if let r = u.range(of: "num=\\d+", options: .regularExpression) {
            u.replaceSubrange(r, with: "num=\(n)")
        } else {
            u += (u.contains("?") ? "&" : "?") + "num=\(n)"
        }
        return u
    }

    // MARK: 解析

    /// 按候选键名取第一个非空字符串（大小写不敏感）
    static func pickStr(_ d: [String: Any], _ keys: [String]) -> String {
        for k in keys {
            for (kk, vv) in d where kk.lowercased() == k {
                let s = LVClient.str(vv)
                if !s.isEmpty { return s }
            }
        }
        return ""
    }

    /// 支持三种返回：
    ///   1. 纯文本，一行一个 ip:port
    ///   2. JSON {"data":{"list":[{"ip":..,"port":..}]}}
    ///   3. JSON {"data":["ip:port", ...]}
    static func parse(_ text: String, socks: Bool) -> [LVProxy] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return [] }

        if t.hasPrefix("{") || t.hasPrefix("[") {
            guard let d = t.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) else { return [] }
            var items: [Any] = []
            if let root = obj as? [String: Any] {
                if let data = root["data"] as? [String: Any] {
                    items = (data["list"] as? [Any]) ?? (data["proxy_list"] as? [Any]) ?? []
                } else if let data = root["data"] as? [Any] {
                    items = data
                } else if let list = root["list"] as? [Any] {
                    items = list
                }
            } else if let arr = obj as? [Any] {
                items = arr
            }

            var out: [LVProxy] = []
            for it in items {
                if let s = it as? String {
                    if let p = single(s) { out.append(p) }
                } else if let d = it as? [String: Any] {
                    var host = Self.pickStr(d, ["ip", "host", "server", "addr", "address"])
                    var port = LVClient.int(d["port"]) ?? (LVClient.int(d["sport"]) ?? 0)
                    // server 字段本身可能就是 "1.2.3.4:8080"
                    if port == 0, host.contains(":") {
                        let parts = host.split(separator: ":")
                        if parts.count == 2, let pp = Int(parts[1]) { host = String(parts[0]); port = pp }
                    }
                    if !host.isEmpty && port > 0 {
                        let u = Self.pickStr(d, ["account", "username", "user", "user_name", "usr", "login"])
                        let pw = Self.pickStr(d, ["password", "passwd", "pwd", "pass", "secret"])
                        out.append(LVProxy(host: host, port: port,
                                           user: u.isEmpty ? nil : u,
                                           pass: pw.isEmpty ? nil : pw))
                    }
                }
            }
            return out
        }

        // 纯文本
        var out: [LVProxy] = []
        for line in t.components(separatedBy: .newlines) {
            let s = line.trimmingCharacters(in: CharacterSet(charactersIn: " ,\t\r"))
            if let p = single(s) { out.append(p) }
        }
        return out
    }

    private static func single(_ raw: String) -> LVProxy? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.contains("://") { s = s.components(separatedBy: "://").last ?? s }
        let parts = s.components(separatedBy: ":")
        guard parts.count == 2,
              let port = Int(parts[1]), port > 0, port < 65536,
              parts[0].filter({ $0 == "." }).count == 3 else { return nil }
        return LVProxy(host: parts[0], port: port, user: nil, pass: nil)
    }
}

// MARK: - 代理认证（带账号密码的代理才用得到）

final class LVProxyAuth: NSObject, URLSessionDelegate {
    private let user: String
    private let pass: String

    init(user: String, pass: String) {
        self.user = user
        self.pass = pass
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodHTTPBasic
            || method == NSURLAuthenticationMethodHTTPDigest
            || method == NSURLAuthenticationMethodDefault {
            let cred = URLCredential(user: user, password: pass, persistence: .forSession)
            completionHandler(.useCredential, cred)
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

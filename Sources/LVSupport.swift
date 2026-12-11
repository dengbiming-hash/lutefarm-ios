import Foundation

// MARK: - 配置（全量持久化，关掉再开原样恢复）

struct LVSettings: Codable, Equatable {
    var inviteCode: String = ""
    var provider: String = "tempmail_plus"
    var count: Int = 10
    var threads: Int = 6
    var prefix: String = "Lut"
    var digits: Int = 8
    var phonePrefix: String = "+86138"
    var mailTimeout: Int = 30
    var redeemVIP: Bool = false
    var autoNode: Bool = true
    var node: String = ""
    var maxRetries: Int = 3

    // 代理
    var proxyEnabled: Bool = false
    var proxyAPI: String = ""
    var proxyMax: Int = 0          // 0 = 按需取，不设上限
    var proxySocks: Bool = false   // true = socks5，false = http

    static func load() -> LVSettings {
        guard let d = UserDefaults.standard.data(forKey: "lv.settings"),
              let s = try? JSONDecoder().decode(LVSettings.self, from: d) else {
            return LVSettings()
        }
        return s
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(d, forKey: "lv.settings")
        }
    }
}

// MARK: - 单条结果

struct LVAccount: Codable, Identifiable {
    var id = UUID()
    var email: String
    var password: String
    var uid: String
    var phone: String
    var points: Int
    var isVIP: Bool
    var ownCode: String
    var provider: String
    var filled: String
    var seconds: Double
    var time: String

    var line: String { "\(email)----\(password)" }

    var csv: String {
        let cols = [email, password, uid, phone, "\(points)", isVIP ? "1" : "0",
                    ownCode, provider, filled, String(format: "%.1f", seconds), time]
        return cols.map { c in
            c.contains(",") ? "\"\(c.replacingOccurrences(of: "\"", with: "\"\""))\"" : c
        }.joined(separator: ",")
    }
}

// MARK: - 本地存储

enum LVStore {
    static var dir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if !FileManager.default.fileExists(atPath: d.path) {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        return d
    }

    static var accountsURL: URL { dir.appendingPathComponent("accounts.txt") }
    static var detailURL: URL { dir.appendingPathComponent("accounts_detail.csv") }

    static func ensureCSVHeader() {
        if !FileManager.default.fileExists(atPath: detailURL.path) {
            let head = "邮箱,密码,UID,手机,点数,VIP,自己的邀请码,邮箱平台,填的邀请码,耗时秒,时间\n"
            try? head.data(using: .utf8)?.write(to: detailURL)
        }
    }

    static func append(_ a: LVAccount) {
        appendText(a.line + "\n", to: accountsURL)
        ensureCSVHeader()
        appendText(a.csv + "\n", to: detailURL)
    }

    static func appendText(_ text: String, to url: URL) {
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path),
           let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    static func loadAll() -> [LVAccount] {
        guard let text = try? String(contentsOf: accountsURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: "----")
            guard parts.count >= 2 else { return nil }
            return LVAccount(email: parts[0], password: parts[1], uid: "", phone: "",
                             points: 0, isVIP: false, ownCode: "", provider: "",
                             filled: "", seconds: 0, time: "")
        }
    }

    static func clear() {
        try? FileManager.default.removeItem(at: accountsURL)
        try? FileManager.default.removeItem(at: detailURL)
    }
}

// MARK: - 生成器

enum LVGen {
    static func password(prefix: String, digits: Int) -> String {
        let d = max(0, min(digits, 16))
        if d == 0 { return prefix.isEmpty ? "Pw" + randDigits(8) : prefix }
        return prefix + randDigits(d)
    }

    static func randDigits(_ n: Int) -> String {
        String((0..<n).map { _ in Character(String(Int.random(in: 0...9))) })
    }

    /// +86 之后凑满 11 位
    static func phone(_ prefix: String) -> String {
        var body = prefix
        if body.hasPrefix("+") { body.removeFirst() }
        let need = max(0, 13 - body.count)
        return "+" + body + randDigits(need)
    }
}

// MARK: - 停止标志（跨并发任务共享）

final class StopFlag {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }

    func stop() {
        lock.lock(); flag = true; lock.unlock()
    }

    func reset() {
        lock.lock(); flag = false; lock.unlock()
    }
}

// MARK: - 节点（发现 + 测速 + 缓存，和电脑版同一套配置源）

enum LVNodes {

    /// 前端配置源：撸撸换域名时这里会先更新，所以从这里拉 = 永远拿到最新节点
    static let configBases = [
        "https://i.lojna.cloud",
        "https://iq.axisa.cloud",
        "https://i.baf8.store",
        "https://i.cocodea.live",
        "https://iq.jfkpcu.com",
        "https://i.jfkpcu.com",
        "https://i.lojna.store",
    ]
    static let configFiles = ["web1.txt", "web2.txt", "light1.txt", "pwa.txt", "web-dev.txt"]

    /// 拉不到时用内置的
    static let builtin = [
        "https://pwc-aws.ghdl.work",
        "https://pwc-aws.qjwlsc.online",
        "https://pwc-aws.djkda.fun",
        "https://pwc-aws.huapai.fun",
        "https://pwc-aws.iplay01.com",
        "https://pwc-aws.dingdongzhh.net",
        "https://pwc-aws.shixianzixun.net",
        "https://pwc-aws.xiangyaoshenmo.xyz",
    ]

    struct Probe: Codable, Identifiable {
        var id: String { node }
        let node: String
        let ms: Int?
        var alive: Bool { ms != nil }
        var short: String { node.replacingOccurrences(of: "https://", with: "") }
    }

    struct Result: Codable {
        var ts: Int = 0
        var api: [String] = []
        var img: [String] = []
        var stream: [String] = []
        var probed: [Probe] = []
    }

    // MARK: 缓存

    static var cacheURL: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("nodes.json")
    }

    static func save(_ r: Result) {
        var copy = r
        copy.ts = Int(Date().timeIntervalSince1970)
        if let d = try? JSONEncoder().encode(copy) {
            try? d.write(to: cacheURL)
        }
    }

    static func loadCache(maxAge: TimeInterval = 3600) -> Result? {
        guard let d = try? Data(contentsOf: cacheURL),
              let r = try? JSONDecoder().decode(Result.self, from: d) else { return nil }
        if maxAge > 0, Date().timeIntervalSince1970 - Double(r.ts) > maxAge { return nil }
        return r
    }

    // MARK: 发现

    private static func trimSlash(_ s: String) -> String {
        var x = s
        while x.hasSuffix("/") { x.removeLast() }
        return x
    }

    private static func fetchConfig(_ url: String) async -> [String: [String]] {
        guard let u = URL(string: url) else { return [:] }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)

        var req = URLRequest(url: u)
        req.setValue(LVClient.chromeUA, forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await session.data(for: req)
            guard data.count > 64 else { return [:] }
            var text = String(data: data, encoding: .utf8) ?? ""
            if let vtag = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "x-vtag"),
               !vtag.isEmpty,
               let plain = LVClient.decrypt(text, vtag) {
                text = plain
            }
            guard let jd = text.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: jd)) as? [String: Any] else { return [:] }

            var out: [String: [String]] = [:]
            for kind in ["api", "img", "stream"] {
                guard let arr = obj[kind] as? [[String: Any]] else { continue }
                var urls: [String] = []
                for it in arr {
                    let n = LVClient.str(it["name"])
                    let v = n.isEmpty ? LVClient.str(it["url"]) : n
                    if !v.isEmpty { urls.append(trimSlash(v)) }
                }
                if !urls.isEmpty { out[kind] = urls }
            }
            return out
        } catch {
            return [:]
        }
    }

    /// 并发拉所有配置源
    static func discover() async -> Result {
        var jobs: [String] = []
        for b in configBases {
            for f in configFiles { jobs.append(b + "/" + f) }
        }

        var api = Set<String>()
        var img = Set<String>()
        var stream = Set<String>()
        var okSources = 0

        await withTaskGroup(of: [String: [String]].self) { group in
            for u in jobs {
                group.addTask { await fetchConfig(u) }
            }
            for await r in group {
                if r.isEmpty { continue }
                okSources += 1
                for (k, vs) in r {
                    switch k {
                    case "api": vs.forEach { api.insert($0) }
                    case "img": vs.forEach { img.insert($0) }
                    default: vs.forEach { stream.insert($0) }
                    }
                }
            }
        }

        var out = Result()
        out.api = api.sorted()
        out.img = img.sorted()
        out.stream = stream.sorted()
        if out.api.isEmpty {
            out.api = builtin
        }
        _ = okSources
        return out
    }

    // MARK: 测速

    static func probeAll(_ nodes: [String]? = nil) async -> [Probe] {
        let list = (nodes?.isEmpty == false ? nodes! : builtin)
        return await withTaskGroup(of: Probe.self) { group in
            for n in list {
                group.addTask {
                    let c = LVClient(base: n)
                    let ms = await c.probe()
                    return Probe(node: n, ms: ms)
                }
            }
            var out: [Probe] = []
            for await p in group { out.append(p) }
            return out.sorted { a, b in
                if a.alive != b.alive { return a.alive }
                return (a.ms ?? 999999) < (b.ms ?? 999999)
            }
        }
    }

    /// 发现 + 测速 + 落缓存（一小时有效）
    static func refresh() async -> Result {
        var r = await discover()
        r.probed = await probeAll(r.api)
        let alive = r.probed.filter { $0.alive }.map { $0.node }
        if !alive.isEmpty { r.api = alive } else { r.api = builtin }
        save(r)
        return r
    }

    static func fastest() async -> String? {
        if let c = loadCache(), let first = c.api.first, !first.isEmpty {
            return first
        }
        let r = await refresh()
        return r.api.first ?? builtin.first
    }
}

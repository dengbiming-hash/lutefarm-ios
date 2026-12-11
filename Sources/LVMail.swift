import Foundation

// MARK: - 验证码提取

enum MailCode {
    // 撸撸视频的信正文形如：您的验证码为： 169782
    static let patterns = [
        "验证码[^0-9]{0,8}([0-9]{4,8})",
        "verification\\s*code[^0-9]{0,10}([0-9]{4,8})",
        "code[^0-9]{0,6}([0-9]{6})",
        ">\\s*([0-9]{6})\\s*<",
        "\\b([0-9]{6})\\b",
    ]

    static func extract(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let m = re.firstMatch(in: text, options: [], range: range),
               m.numberOfRanges > 1,
               let r = Range(m.range(at: 1), in: text) {
                return String(text[r])
            }
        }
        return nil
    }
}

// MARK: - 邮箱基类

class MailBox {
    let address: String
    var label: String { "mail" }

    let session: URLSession
    var seen = Set<String>()

    static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    init(address: String) {
        self.address = address
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpShouldSetCookies = false
        self.session = URLSession(configuration: c)
    }

    /// 子类实现：拉一次新邮件，返回纯文本片段
    func fetchNew() async throws -> [String] { [] }

    /// 轮询到验证码或超时
    func waitCode(timeout: TimeInterval, shouldStop: @escaping () -> Bool) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var tries = 0
        while Date() < deadline {
            if shouldStop() { return nil }
            if let texts = try? await fetchNew() {
                for t in texts {
                    if let c = MailCode.extract(t) { return c }
                }
            }
            tries += 1
            // 前 12 次 0.5s，再 1s，之后 2s —— tempmail.plus 一般 3 秒就到
            let wait: UInt64 = tries <= 12 ? 500_000_000 : (tries <= 25 ? 1_000_000_000 : 2_000_000_000)
            try? await Task.sleep(nanoseconds: wait)
        }
        return nil
    }

    // MARK: 小工具

    func get(_ url: String, _ query: [String: String] = [:],
             headers: [String: String] = [:]) async throws -> Data {
        guard var comp = URLComponents(string: url) else { return Data() }
        if !query.isEmpty {
            comp.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let u = comp.url else { return Data() }
        var req = URLRequest(url: u)
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let r = try await session.data(for: req)
        return r.0
    }

    func getJSON(_ url: String, _ query: [String: String] = [:],
                 headers: [String: String] = [:]) async throws -> [String: Any] {
        let d = try await get(url, query, headers: headers)
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
    }

    /// 有的接口直接返回数组
    func getJSONArray(_ url: String, _ query: [String: String] = [:],
                      headers: [String: String] = [:]) async throws -> [[String: Any]] {
        let d = try await get(url, query, headers: headers)
        return (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] ?? []
    }

    func postJSON(_ url: String, _ body: [String: Any],
                  headers: [String: String] = [:]) async throws -> [String: Any] {
        guard let u = URL(string: url) else { return [:] }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let r = try await session.data(for: req)
        return (try? JSONSerialization.jsonObject(with: r.0)) as? [String: Any] ?? [:]
    }

    static func rand(_ n: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<n).map { _ in chars.randomElement()! })
    }
}

// MARK: - tempmail.plus（最快，3 秒，不用建箱）

final class TempMailPlus: MailBox {
    static let domains = ["mailto.plus", "fexpost.com", "fexbox.org", "mailbox.in.ua", "rover.info"]
    static let host = "https://tempmail.plus"

    override var label: String { "tempmail.plus" }

    init() {
        super.init(address: MailBox.rand(10) + "@" + (Self.domains.randomElement() ?? "mailto.plus"))
    }

    override func fetchNew() async throws -> [String] {
        let list = try await getJSON(Self.host + "/api/mails",
                                     ["email": address, "limit": "5", "epin": ""])
        let arr = (list["mail_list"] as? [[String: Any]]) ?? []
        var out: [String] = []
        for m in arr {
            let mid = LVClient.str(m["mail_id"]).isEmpty ? LVClient.str(m["id"]) : LVClient.str(m["mail_id"])
            if mid.isEmpty || seen.contains(mid) { continue }
            seen.insert(mid)
            let one = try await getJSON(Self.host + "/api/mails/" + mid,
                                        ["email": address, "epin": ""])
            let html = LVClient.strip(LVClient.str(one["html"]))
            out.append(LVClient.str(one["subject"]) + " " + html + " " + LVClient.str(one["text"]))
        }
        return out
    }
}

// MARK: - Guerrilla Mail（免建箱，16 秒）

final class GuerrillaMail: MailBox {
    static let api = "https://api.guerrillamail.com/ajax.php"
    private var sid = ""

    override var label: String { "Guerrilla Mail" }

    init(sid: String, address: String) {
        self.sid = sid
        super.init(address: address)
    }

    /// 服务端给一个新地址 + sid_token
    static func create() async throws -> GuerrillaMail {
        let probe = MailBox(address: "pending@guerrillamail.com")
        let j = try await probe.getJSON(api, ["f": "get_email_address",
                                             "ip": "127.0.0.1",
                                             "agent": "web"])
        let addr = LVClient.str(j["email_addr"])
        let sid = LVClient.str(j["sid_token"])
        guard !addr.isEmpty, !sid.isEmpty else {
            throw LVError.api("Guerrilla Mail 建箱失败", retryable: true)
        }
        return GuerrillaMail(sid: sid, address: addr)
    }

    override func fetchNew() async throws -> [String] {
        let j = try await getJSON(Self.api, ["f": "check_email", "seq": "0", "sid_token": sid])
        let arr = (j["list"] as? [[String: Any]]) ?? []
        var out: [String] = []
        for m in arr {
            let mid = LVClient.str(m["mail_id"])
            if mid.isEmpty || seen.contains(mid) { continue }
            seen.insert(mid)
            let one = try await getJSON(Self.api, ["f": "fetch_email",
                                                   "email_id": mid,
                                                   "sid_token": sid])
            out.append(LVClient.str(one["mail_subject"]) + " "
                       + LVClient.strip(LVClient.str(one["mail_body"])))
        }
        return out
    }
}

// MARK: - mail.tm（稳定，20~40 秒）

final class MailTM: MailBox {
    static let api = "https://api.mail.tm"
    private var token = ""

    override var label: String { "mail.tm" }

    init(token: String, address: String) {
        self.token = token
        super.init(address: address)
    }

    static func create() async throws -> MailTM {
        let probe = MailBox(address: "pending@mail.tm")
        let doms = try await probe.getJSON(api + "/domains")
        let list = (doms["hydra:member"] as? [[String: Any]]) ?? []
        let dom = list.isEmpty ? "mail.tm" : LVClient.str(list[0]["domain"])
        let addr = MailBox.rand(10) + "@" + dom
        let pw = "Pw" + MailBox.rand(12) + "!"
        _ = try await probe.postJSON(api + "/accounts", ["address": addr, "password": pw])
        let tok = try await probe.postJSON(api + "/token", ["address": addr, "password": pw])
        let t = LVClient.str(tok["token"])
        guard !t.isEmpty else {
            throw LVError.api("mail.tm 建号失败", retryable: true)
        }
        return MailTM(token: t, address: addr)
    }

    override func fetchNew() async throws -> [String] {
        let h = ["Authorization": "Bearer " + token]
        let j = try await getJSON(Self.api + "/messages", [:], headers: h)
        let arr = (j["hydra:member"] as? [[String: Any]]) ?? []
        var out: [String] = []
        for m in arr {
            let mid = LVClient.str(m["id"])
            if mid.isEmpty || seen.contains(mid) { continue }
            seen.insert(mid)
            let one = try await getJSON(Self.api + "/messages/" + mid, [:], headers: h)
            var txt = (one["text"] as? [String] ?? []).joined()
            if txt.isEmpty {
                txt = LVClient.strip((one["html"] as? [String] ?? []).joined())
            }
            out.append(LVClient.str(one["subject"]) + " " + txt)
        }
        return out
    }
}

// MARK: - temp-mail.io（备选，第 4 个平台）

final class TempMailIO: MailBox {
    static let api = "https://api.internal.temp-mail.io/api/v3"
    private var token = ""

    override var label: String { "temp-mail.io" }

    init(token: String, address: String) {
        self.token = token
        super.init(address: address)
    }

    static func create() async throws -> TempMailIO {
        let probe = MailBox(address: "pending@temp-mail.io")
        let j = try await probe.postJSON(api + "/email/new",
                                         ["min_name_length": 10, "max_name_length": 10])
        let addr = LVClient.str(j["email"])
        let tok = LVClient.str(j["token"])
        guard !addr.isEmpty else {
            throw LVError.api("temp-mail.io 建箱失败", retryable: true)
        }
        return TempMailIO(token: tok, address: addr)
    }

    override func fetchNew() async throws -> [String] {
        let j = try await getJSONArray(Self.api + "/email/" + address + "/messages",
                                       headers: ["X-API-Token": token])
        var out: [String] = []
        for m in j {
            let mid = LVClient.str(m["id"])
            if mid.isEmpty || seen.contains(mid) { continue }
            seen.insert(mid)
            var body = LVClient.str(m["body_text"])
            if body.isEmpty { body = LVClient.strip(LVClient.str(m["body_html"])) }
            out.append(LVClient.str(m["subject"]) + " " + body)
        }
        return out
    }
}

// MARK: - 工厂

struct MailPlatform: Identifiable {
    let id: String
    let label: String
}

enum MailFactory {
    static let platforms: [MailPlatform] = [
        MailPlatform(id: "tempmail_plus", label: "tempmail.plus · 最快 3s"),
        MailPlatform(id: "guerrillamail", label: "Guerrilla Mail · 16s"),
        MailPlatform(id: "mailtm", label: "mail.tm · 稳定 30s"),
        MailPlatform(id: "tempmail_io", label: "temp-mail.io · 备选"),
    ]

    static func make(_ id: String) async throws -> MailBox {
        switch id {
        case "guerrillamail": return try await GuerrillaMail.create()
        case "mailtm": return try await MailTM.create()
        case "tempmail_io": return try await TempMailIO.create()
        default: return TempMailPlus()
        }
    }
}

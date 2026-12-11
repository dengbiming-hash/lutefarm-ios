import Foundation
import CommonCrypto
import CryptoKit

// MARK: - 错误

enum LVError: LocalizedError {
    case net(String)
    case api(String, retryable: Bool)

    var errorDescription: String? {
        switch self {
        case .net(let s): return s
        case .api(let s, _): return s
        }
    }

    var retryable: Bool {
        if case .api(_, let r) = self { return r }
        return true
    }
}

struct LVReply {
    let code: Int?
    let message: String
    let obj: [String: Any]
    var ok: Bool { code == 200 }
}

// MARK: - 客户端

final class LVClient {

    static let origin = "https://web-aws.djkda.fun"
    static let version = "2.2.5"
    static let platform = "3"
    static let chromeUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    static let aesKey = Data("322b63a3be0567ae7cae7a2f368ee38a".utf8)

    private(set) var base: String
    private(set) var token: String?
    let proxy: LVProxy?
    var proxyPool: LVProxyPool?
    private let session: URLSession
    private var authDelegate: LVProxyAuth?

    init(base: String, proxy: LVProxy? = nil, socks: Bool = false) {
        var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        self.base = b
        self.proxy = proxy

        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.timeoutIntervalForResource = 45
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpShouldSetCookies = false

        // 代理：App 级 HTTP 代理，不需要系统 VPN / 特殊 entitlement
        var delegate: URLSessionDelegate? = nil
        if let p = proxy {
            c.connectionProxyDictionary = p.dictionary(socks: socks)
            if let u = p.user, let pw = p.pass {
                let d = LVProxyAuth(user: u, pass: pw)
                self.authDelegate = d
                delegate = d
            }
        }
        self.session = URLSession(configuration: c, delegate: delegate, delegateQueue: nil)
    }

    // MARK: 工具

    static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    static func boolean(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.intValue != 0 }
        if let s = v as? String { return s == "1" || s.lowercased() == "true" }
        return false
    }

    static func json(_ text: String) -> [String: Any]? {
        guard let d = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    static func strip(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    }

    static func statusCode(_ obj: [String: Any]) -> Int? {
        if let d = obj["status"] as? [String: Any] {
            return int(d["code"])
        }
        return int(obj["status"])
    }

    static func message(_ obj: [String: Any]) -> String {
        if let d = obj["status"] as? [String: Any] {
            return str(d["message"])
        }
        return str(obj["message"])
    }

    /// 服务端报错信息，取不到就截断原文
    static func reason(_ text: String) -> String {
        if let j = json(text) {
            let m = message(j)
            if !m.isEmpty { return m }
        }
        return String(text.prefix(100))
    }

    static func esc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func urlencode(_ d: [String: String]) -> String {
        d.map { "\(esc($0.key))=\(esc($0.value))" }.joined(separator: "&")
    }

    /// X-INFO 必须是这个字段顺序，服务端按原始串解码
    static func xinfo(_ cpage: String) -> String {
        let raw = "{\"cpage\":\"\(cpage)\",\"ppage\":\"\",\"version\":\"\(version)\",\"platform\":\"\(platform)\"}"
        return Data(raw.utf8).base64EncodedString()
    }

    // MARK: 解密（AES-256-CBC，IV = MD5(X-VTag)[8:24]）

    static func decrypt(_ body: String, _ vtag: String) -> String? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw = Data(base64Encoded: trimmed) else { return nil }
        let md5 = Insecure.MD5.hash(data: Data(vtag.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        guard md5.count >= 24 else { return nil }
        let s = md5.index(md5.startIndex, offsetBy: 8)
        let e = md5.index(md5.startIndex, offsetBy: 24)
        guard let plain = aesDecrypt(raw, key: aesKey, iv: Data(md5[s..<e].utf8)) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    static func aesDecrypt(_ data: Data, key: Data, iv: Data) -> Data? {
        // kCCBlockSizeAES128 是 Int32，必须转 Int，否则 Int + Int32 编译不过
        let blockSize = Int(kCCBlockSizeAES128)
        let bufSize = data.count + blockSize
        var out = Data(count: bufSize)
        var moved = 0
        // C 函数进 Swift 后没有参数标签，必须按位置传
        let status = out.withUnsafeMutableBytes { outPtr -> CCCryptorStatus in
            guard let outBase = outPtr.baseAddress else { return CCCryptorStatus(kCCMemoryFailure) }
            return data.withUnsafeBytes { inPtr -> CCCryptorStatus in
                guard let inBase = inPtr.baseAddress else { return CCCryptorStatus(kCCMemoryFailure) }
                return key.withUnsafeBytes { keyPtr -> CCCryptorStatus in
                    guard let keyBase = keyPtr.baseAddress else { return CCCryptorStatus(kCCMemoryFailure) }
                    return iv.withUnsafeBytes { ivPtr -> CCCryptorStatus in
                        guard let ivBase = ivPtr.baseAddress else { return CCCryptorStatus(kCCMemoryFailure) }
                        return CCCrypt(CCOperation(kCCDecrypt),
                                       CCAlgorithm(kCCAlgorithmAES),
                                       CCOptions(kCCOptionPKCS7Padding),
                                       keyBase, key.count, ivBase,
                                       inBase, data.count,
                                       outBase, bufSize, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(moved)
    }

    // MARK: 请求

    private func headers(_ cpage: String, extra: [String: String]) -> [String: String] {
        var h: [String: String] = [
            "Origin": Self.origin,
            "Referer": Self.origin + "/",
            "User-Agent": Self.chromeUA,
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9",
            "X-INFO": Self.xinfo(cpage),
        ]
        if let t = token { h["Authorization"] = "Bearer " + t }
        for (k, v) in extra { h[k] = v }
        return h
    }

    private func send(_ method: String,
                      _ path: String,
                      cpage: String,
                      query: [String: String] = [:],
                      form: [String: String]? = nil,
                      json: [String: Any]? = nil,
                      raw: (Data, String)? = nil,
                      extra: [String: String] = [:]) async throws -> (LVReply, String) {

        guard var comp = URLComponents(string: base + path) else {
            throw LVError.net("节点地址不合法：\(base)")
        }
        if !query.isEmpty {
            comp.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = comp.url else { throw LVError.net("URL 组装失败：\(path)") }

        var req = URLRequest(url: url)
        req.httpMethod = method
        for (k, v) in headers(cpage, extra: extra) { req.setValue(v, forHTTPHeaderField: k) }

        if let raw = raw {
            req.setValue(raw.1, forHTTPHeaderField: "Content-Type")
            req.httpBody = raw.0
        } else if let form = form {
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(Self.urlencode(form).utf8)
        } else if let json = json {
            req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }

        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: req)
        } catch {
            // 走代理时出错，把这个 IP 报废，下一次自动换新的
            if proxy != nil { proxyPool?.reportBad(proxy!) }
            throw LVError.net("网络错误 \(path)：\(error.localizedDescription)")
        }

        let data = result.0
        let http = result.1 as? HTTPURLResponse
        var text = String(data: data, encoding: .utf8) ?? ""
        if let vtag = http?.value(forHTTPHeaderField: "x-vtag"), !vtag.isEmpty,
           let plain = Self.decrypt(text, vtag) {
            text = plain
        }
        let obj = Self.json(text) ?? [:]
        return (LVReply(code: Self.statusCode(obj), message: Self.message(obj), obj: obj), text)
    }

    // MARK: 握手

    func guestLogin() async throws {
        let (_, t1) = try await send("GET", "/v1/fastauth", cpage: "member")
        guard let j1 = Self.json(t1),
              let r1 = j1["response"] as? [String: Any] else {
            throw LVError.api("fastauth 失败：\(String(t1.prefix(120)))", retryable: true)
        }
        let code = Self.str(r1["code"])
        guard !code.isEmpty else {
            throw LVError.api("fastauth 无 code：\(String(t1.prefix(120)))", retryable: true)
        }
        let (_, t2) = try await send("GET", "/v1/fastlogin", cpage: "member",
                                     query: ["platform": Self.platform],
                                     extra: ["X-AFDAC809-9AD768A3": code])
        guard let j2 = Self.json(t2),
              let r2 = j2["response"] as? [String: Any] else {
            throw LVError.api("fastlogin 失败：\(String(t2.prefix(120)))", retryable: true)
        }
        let tok = Self.str(r2["token"])
        guard !tok.isEmpty else {
            throw LVError.api("fastlogin 无 token：\(String(t2.prefix(120)))", retryable: true)
        }
        token = tok
    }

    private func ensure() async throws {
        if token == nil || (token ?? "").isEmpty {
            try await guestLogin()
        }
    }

    // MARK: 业务

    func userInfo() async throws -> [String: Any] {
        try await ensure()
        let (_, text) = try await send("POST", "/api/v1/user/info", cpage: "member")
        guard let j = Self.json(text), let d = j["data"] as? [String: Any] else {
            throw LVError.api("user/info 解析失败：\(String(text.prefix(120)))", retryable: true)
        }
        return d
    }

    func sendMailCode(_ mail: String) async throws {
        try await ensure()
        let (r, text) = try await send("POST", "/api/v1/user/register/mail/verify",
                                       cpage: "signup", form: ["mail": mail])
        if !r.ok { throw LVError.api(Self.reason(text), retryable: true) }
    }

    func registerMail(_ mail: String, code: String, password: String) async throws {
        try await ensure()
        let (r, text) = try await send("POST", "/api/v1/user/register/mail",
                                       cpage: "signup",
                                       form: ["mail": mail, "code": code, "password": password])
        if !r.ok { throw LVError.api(Self.reason(text), retryable: true) }
    }

    /// 复用邮箱验证码绑手机：服务端只比对 code 值
    func bindPhone(_ phone: String, code: String) async throws {
        try await ensure()
        let (r, text) = try await send("POST", "/api/v1/user/changereg/phone",
                                       cpage: "member",
                                       form: ["phone": phone, "code": code])
        if !r.ok { throw LVError.api(Self.reason(text), retryable: true) }
    }

    /// v1：纯 JSON，无 Cap，0.3 秒
    func fillInvite(_ code: String) async throws {
        try await ensure()
        let (r, text) = try await send("POST", "/api/v1/user/invite",
                                       cpage: "friend",
                                       json: ["code": code])
        if !r.ok { throw LVError.api(Self.reason(text), retryable: true) }
    }

    /// multipart POST（兑换 VIP 走这个，服务端读 files 而不是 json）
    func redeemVIP(days: Int) async throws {
        try await ensure()
        let boundary = "----LutubeFarm\(UInt32.random(in: 100000...999999))"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"days\"\r\n\r\n".utf8))
        body.append(Data("\(days)\r\n".utf8))
        body.append(Data("--\(boundary)--\r\n".utf8))
        let (r, text) = try await send("POST", "/api/v1/point", cpage: "exchangeVip",
                                       raw: (body, "multipart/form-data; boundary=\(boundary)"))
        if !r.ok { throw LVError.api(Self.reason(text), retryable: true) }
    }

    /// 探活：握手成功就算活着，返回毫秒
    func probe() async -> Int? {
        let t0 = Date()
        do {
            try await guestLogin()
            return Int(Date().timeIntervalSince(t0) * 1000)
        } catch {
            return nil
        }
    }
}

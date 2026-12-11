import Foundation

/// 单账号流水线：邮箱取码 → 注册 → 绑手机 →（可选）填邀请码/兑换 VIP
/// 并发在 run() 里用 TaskGroup 控，单号内部全串行（服务端是单会话 token，不能并发打）。
final class LVEngine {

    private let stop = StopFlag()
    var isStopped: Bool { stop.value }
    func stopAll() { stop.stop() }

    // MARK: 总调度

    func run(settings: LVSettings,
             node: String,
             proxyPool: LVProxyPool? = nil,
             log: @escaping (String) -> Void,
             onAccount: @escaping (LVAccount) -> Void,
             onProgress: @escaping (_ ok: Int, _ fail: Int, _ running: Int) -> Void) async {

        stop.reset()
        let total = max(1, min(settings.count, 2000))
        let threads = max(1, min(settings.threads, 16))
        var ok = 0
        var fail = 0
        var running = 0
        var index = 0

        log("启动 · 目标 \(total) · 并发 \(threads) · 节点 \(node) · 邮箱 \(settings.provider)")
        if settings.inviteCode.isEmpty {
            log("邀请码未填 → 只注册账号，0 点数")
        } else {
            log("邀请码 \(settings.inviteCode) → 每号 +1 点" + (settings.redeemVIP ? "，并兑换 1 天 VIP" : "，点数留着"))
        }
        if let pool = proxyPool, pool.enabled {
            log("代理：每号领 1 个 IP，不通自动换，不直连")
            await pool.ensure(threads)
            log("已取 \(pool.fetchedCount) 个 IP" + (settings.proxyMax > 0 ? "（上限 \(settings.proxyMax)）" : ""))
        } else if settings.proxyEnabled {
            log("代理开关开着但没填提取链接，本次直连")
        }
        onProgress(0, 0, 0)

        await withTaskGroup(of: Result<LVAccount, Error>.self) { group in
            while index < total || running > 0 {
                while running < threads && index < total && !stop.value {
                    index += 1
                    running += 1
                    let myIndex = index
                    onProgress(ok, fail, running)
                    group.addTask { [self] in
                        do {
                            let a = try await makeAccount(index: myIndex,
                                                          settings: settings,
                                                          node: node,
                                                          proxyPool: proxyPool,
                                                          log: log)
                            return .success(a)
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                if running == 0 { break }
                guard let r = await group.next() else { break }
                running -= 1
                switch r {
                case .success(let a):
                    ok += 1
                    LVStore.append(a)
                    onAccount(a)
                    log("#\(ok) \(a.email)----\(a.password)  [\(a.points) 点\(a.isVIP ? " · VIP" : "")]")
                case .failure(let e):
                    fail += 1
                    log("失败：\(e.localizedDescription)")
                }
                onProgress(ok, fail, running)
            }
        }

        if stop.value {
            log("已手动停止 · 成功 \(ok) · 失败 \(fail)")
        } else {
            log("结束 · 成功 \(ok) · 失败 \(fail)")
        }
        onProgress(ok, fail, 0)
    }

    // MARK: 单号（带重试）

    private func makeAccount(index: Int,
                             settings: LVSettings,
                             node: String,
                             proxyPool: LVProxyPool?,
                             log: @escaping (String) -> Void) async throws -> LVAccount {
        let tries = max(1, settings.maxRetries)
        var last: Error = LVError.api("未知错误", retryable: true)
        for attempt in 1...tries {
            if stop.value { throw LVError.api("已停止", retryable: false) }
            do {
                return try await attemptOnce(index: index, settings: settings, node: node,
                                             proxyPool: proxyPool, log: log)
            } catch {
                last = error
                let retryable = (error as? LVError)?.retryable ?? true
                if !retryable || stop.value { throw error }
                if attempt < tries {
                    log("#\(index) 第 \(attempt) 次失败：\(error.localizedDescription) → 换号重来")
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
            }
        }
        throw last
    }

    // MARK: 单号（一次完整流程）

    private func attemptOnce(index: Int,
                             settings: LVSettings,
                             node: String,
                             proxyPool: LVProxyPool?,
                             log: @escaping (String) -> Void) async throws -> LVAccount {

        let t0 = Date()

        // 1) 开信箱
        let box = try await MailFactory.make(settings.provider)
        log("#\(index) 邮箱 \(box.address) [\(box.label)]")

        // 2) 领代理 + 握手
        var proxy: LVProxy? = nil
        if let pool = proxyPool, pool.enabled {
            proxy = try await pool.acquire()
            log("#\(index) 用代理 \(proxy!.display)")
        }
        let client = LVClient(base: node, proxy: proxy, socks: settings.proxySocks)
        client.proxyPool = proxyPool
        try await client.guestLogin()

        // 3) 发码
        try await client.sendMailCode(box.address)

        // 4) 收码（超时直接换号，不死磕）
        guard let code = await box.waitCode(timeout: TimeInterval(max(10, settings.mailTimeout)),
                                            shouldStop: { self.stop.value }) else {
            throw LVError.api("\(settings.mailTimeout)s 内没收到验证码，换号重来", retryable: true)
        }

        // 5) 注册
        let password = LVGen.password(prefix: settings.prefix, digits: settings.digits)
        try await client.registerMail(box.address, code: code, password: password)

        let info = try await client.userInfo()
        let uid = LVClient.str(info["id"])
        guard !uid.isEmpty else {
            throw LVError.api("注册后取不到 user_id", retryable: true)
        }
        let ownCode = LVClient.str(info["invite_code"])

        // 6) 绑手机（复用邮箱验证码）
        let phone = LVGen.phone(settings.phonePrefix)
        try await client.bindPhone(phone, code: code)

        // 7) 邀请码 / 点数
        var points = 0
        var filled = ""
        var isVIP = false

        if !settings.inviteCode.isEmpty {
            let target = settings.inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
            if target == ownCode && !ownCode.isEmpty {
                throw LVError.api("这是自己的邀请码，跳过", retryable: false)
            }
            try await client.fillInvite(target)
            filled = target
            let i2 = try await client.userInfo()
            points = LVClient.int(i2["points"]) ?? 0
            isVIP = LVClient.boolean(i2["is_vip"])

            if settings.redeemVIP && points >= 1 {
                try await client.redeemVIP(days: 1)
                let i3 = try await client.userInfo()
                points = LVClient.int(i3["points"]) ?? 0
                isVIP = LVClient.boolean(i3["is_vip"])
            }
        } else {
            let i0 = try await client.userInfo()
            points = LVClient.int(i0["points"]) ?? 0
        }

        return LVAccount(email: box.address,
                         password: password,
                         uid: uid,
                         phone: phone,
                         points: points,
                         isVIP: isVIP,
                         ownCode: ownCode,
                         provider: box.label,
                         filled: filled,
                         seconds: Date().timeIntervalSince(t0),
                         time: Self.stamp())
    }

    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }
}

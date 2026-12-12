import SwiftUI
import UIKit

// MARK: - 数据模型

@MainActor
final class AppModel: ObservableObject {

    @Published var settings: LVSettings = LVSettings.load() {
        didSet { settings.save() }
    }
    @Published var logs: [String] = []
    @Published var accounts: [LVAccount] = []
    @Published var running = false
    @Published var ok = 0
    @Published var fail = 0
    @Published var active = 0
    @Published var nodeInfo = "未测速"
    @Published var showResults = false
    @Published var showNodes = false
    @Published var nodeBusy = false
    @Published var probes: [LVNodes.Probe] = []
    @Published var toast = ""

    let engine = LVEngine()

    nonisolated init() {}

    var examplePassword: String {
        LVGen.password(prefix: settings.prefix, digits: settings.digits)
    }

    var totalText: String {
        "成功 \(ok) · 失败 \(fail) · 在跑 \(active)"
    }

    func loadFromDisk() {
        accounts = Array(LVStore.loadAll().reversed())
    }

    func refreshNodes() {
        guard !nodeBusy else { return }
        nodeBusy = true
        appendLog("拉取节点配置源…")
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            let r = await LVNodes.refresh()
            let alive = r.probed.filter { $0.alive }
            await MainActor.run {
                self.probes = r.probed
                self.nodeBusy = false
                self.nodeInfo = "可用 \(alive.count)/\(r.probed.count)"
                self.appendLog("节点：发现 \(r.api.count) 个，可用 \(alive.count) 个"
                    + (alive.first.map { "，最快 \($0.short) \($0.ms ?? 0)ms" } ?? ""))
            }
        }
    }

    func pickNode(_ n: String) {
        settings.node = n
        settings.autoNode = false
        nodeInfo = n.replacingOccurrences(of: "https://", with: "")
        appendLog("已选节点 \(nodeInfo)")
    }

    func appendLog(_ line: String) {
        logs.append("[" + Self.hhmmss() + "] " + line)
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }

    func flash(_ s: String) {
        toast = s
        let mark = s
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self.toast == mark { self.toast = "" }
        }
    }

    func copyOne(_ a: LVAccount) {
        UIPasteboard.general.string = a.line
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        flash("已复制 \(a.email)")
    }

    func start() {
        guard !running else { return }
        settings.save()
        logs.removeAll()
        ok = 0
        fail = 0
        active = 0
        running = true
        nodeInfo = "测速中…"

        let cfg = settings
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }

            var node = cfg.node
            if cfg.autoNode || node.isEmpty {
                await MainActor.run { self.appendLog("选节点：先看缓存，过期就重新发现") }
                let cached = LVNodes.loadCache()
                let r: LVNodes.Result
                if let c = cached, !c.api.isEmpty, !c.probed.isEmpty {
                    r = c
                    await MainActor.run { self.appendLog("用缓存节点（1 小时内有效）") }
                } else {
                    r = await LVNodes.refresh()
                }
                let alive = r.probed.filter { $0.alive }
                node = alive.first?.node ?? r.api.first ?? LVNodes.builtin[0]
                await MainActor.run {
                    self.probes = r.probed
                    self.nodeInfo = "可用 \(alive.count)/\(r.probed.count)"
                    self.appendLog("节点：可用 \(alive.count) 个"
                        + (alive.first.map { "，最快 \($0.short) \($0.ms ?? 0)ms" } ?? ""))
                }
            } else {
                await MainActor.run { self.nodeInfo = node.replacingOccurrences(of: "https://", with: "") }
            }

            let pool: LVProxyPool? = (cfg.proxyEnabled && !cfg.proxyAPI.isEmpty)
                ? LVProxyPool(apiURL: cfg.proxyAPI, socks: cfg.proxySocks,
                              maxTotal: cfg.proxyMax, autoAuth: cfg.proxyAuth)
                : nil

            await self.engine.run(
                settings: cfg,
                node: node,
                proxyPool: pool,
                log: { line in
                    Task { @MainActor in self.appendLog(line) }
                },
                onAccount: { a in
                    Task { @MainActor in self.accounts.insert(a, at: 0) }
                },
                onProgress: { ok, fail, run in
                    Task { @MainActor in
                        self.ok = ok
                        self.fail = fail
                        self.active = run
                    }
                }
            )

            await MainActor.run {
                self.running = false
                self.active = 0
                // 跑完直接进剪贴板，省一步手点
                if !self.accounts.isEmpty {
                    UIPasteboard.general.string = self.accounts.reversed()
                        .map { $0.line }.joined(separator: "\n")
                    self.flash("跑完，已复制 \(self.accounts.count) 条到剪贴板")
                }
            }
        }
    }

    func stop() {
        engine.stopAll()
        appendLog("正在停止…（已在跑的号会跑完当前步骤）")
    }

    func copyAll() {
        let text = accounts.reversed().map { $0.line }.joined(separator: "\n")
        guard !text.isEmpty else {
            flash("还没有账号")
            return
        }
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        flash("已复制 \(accounts.count) 条")
    }

    func exportURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("accounts-\(Self.hhmmss().replacingOccurrences(of: ":", with: "")).txt")
        let text = accounts.reversed().map { $0.line }.joined(separator: "\n")
        try? text.data(using: .utf8)?.write(to: url)
        return url
    }

    static func hhmmss() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}

// MARK: - 分享面板

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 主界面

struct ContentView: View {
    @StateObject private var m = AppModel()

    var body: some View {
        NavigationStack {
            Form {
                inviteSection
                mailSection
                passwordSection
                advancedSection
                proxySection
                runSection
                logSection
            }
            .navigationTitle("撸撸助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        m.showResults = true
                    } label: {
                        Label("结果 \(m.accounts.count)", systemImage: "list.bullet")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        m.copyAll()
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .disabled(m.accounts.isEmpty)
                }
            }
            .sheet(isPresented: $m.showResults) {
                ResultsView(model: m)
            }
            .sheet(isPresented: $m.showNodes) {
                NodePickerView(model: m)
            }
            .overlay(alignment: .bottom) {
                if !m.toast.isEmpty {
                    Text(m.toast)
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 18)
                }
            }
            .onAppear { m.loadFromDisk() }
        }
    }

    // MARK: 邀请码

    private var inviteSection: some View {
        Section {
            TextField("留空 = 只注册不填码", text: $m.settings.inviteCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if m.settings.inviteCode.isEmpty {
                Label("没填邀请码 → 每个号 0 点数，不会有 VIP", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Label("每号注册完自动填该码 → +1 点"
                      + (m.settings.redeemVIP ? "，并兑换 1 天 VIP" : "（点数留着）"),
                      systemImage: "checkmark.seal.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("邀请码")
        }
    }

    // MARK: 邮箱与数量

    private var mailSection: some View {
        Section {
            Picker("邮箱平台", selection: $m.settings.provider) {
                ForEach(MailFactory.platforms) { p in
                    Text(p.label).tag(p.id)
                }
            }
            Stepper(value: $m.settings.count, in: 1...500) {
                Text("注册数量  \(m.settings.count)")
            }
            Stepper(value: $m.settings.threads, in: 1...16) {
                Text("并发线程  \(m.settings.threads)")
            }
        } header: {
            Text("邮箱与数量")
        } footer: {
            Text("tempmail.plus 不用建箱，3 秒到信，实测最快。收不到就换一个平台。")
        }
    }

    // MARK: 密码

    private var passwordSection: some View {
        Section {
            TextField("密码前缀", text: $m.settings.prefix)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Stepper(value: $m.settings.digits, in: 0...12) {
                Text("随机数字  \(m.settings.digits) 位")
            }
            Text("示例：\(m.examplePassword)")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("密码")
        }
    }

    // MARK: 高级

    private var advancedSection: some View {
        Section {
            Toggle("自动选最快节点", isOn: $m.settings.autoNode)
            Button {
                m.refreshNodes()
            } label: {
                HStack {
                    Text("刷新节点列表")
                    Spacer()
                    if m.nodeBusy { ProgressView() }
                    else if !m.probes.isEmpty {
                        Text("\(m.probes.filter { $0.alive }.count) 个可用")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Button("从列表手动选…") { m.showNodes = true }
                .disabled(m.probes.isEmpty)
            if !m.settings.autoNode {
                TextField("https://pwc-aws.xxx", text: $m.settings.node)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote)
            }
            Stepper(value: $m.settings.mailTimeout, in: 10...120, step: 5) {
                Text("等信超时  \(m.settings.mailTimeout) 秒")
            }
            Stepper(value: $m.settings.maxRetries, in: 1...6) {
                Text("失败重试  \(m.settings.maxRetries) 次")
            }
            Toggle("自动兑换 1 天 VIP", isOn: $m.settings.redeemVIP)
        } header: {
            Text("高级")
        } footer: {
            Text("超时没收到验证码会自动换号重来，不死磕一个邮箱。节点：\(m.nodeInfo)")
        }
    }

    // MARK: 代理

    private var proxySection: some View {
        Section {
            Toggle("启用代理 IP", isOn: $m.settings.proxyEnabled)
            if m.settings.proxyEnabled {
                TextField("ipzan 提取链接（含 num=）", text: $m.settings.proxyAPI)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote)
                Stepper(value: $m.settings.proxyMax, in: 0...300) {
                    Text(m.settings.proxyMax == 0 ? "IP 数量  按需取" : "IP 数量上限  \(m.settings.proxyMax)")
                }
                Toggle("免白名单（账密认证）", isOn: $m.settings.proxyAuth)
                Toggle("socks5 协议（默认 http）", isOn: $m.settings.proxySocks)
            }
        } header: {
            Text("代理 IP")
        } footer: {
            Text(m.settings.proxyEnabled
                 ? "每号领 1 个 IP，整条流水线都用它；不通自动换一个。启用后不走直连。"
                 : "关掉就是直连。要用 ipzan 就把提取链接贴进来，先去后台把本机公网 IP 加白名单。")
        }
    }

    // MARK: 运行

    private var runSection: some View {
        Section {
            if m.running {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(m.ok + m.fail), total: Double(max(1, m.settings.count)))
                    Text(m.totalText).font(.footnote).foregroundStyle(.secondary)
                }
                Button(role: .destructive) {
                    m.stop()
                } label: {
                    Label("停止", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
            } else {
                Button {
                    m.start()
                } label: {
                    Label("开始注册", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                        .font(.headline)
                }
                .buttonStyle(.borderedProminent)
            }
        } header: {
            Text("运行")
        } footer: {
            Text("账号存到 App 沙盒 Documents/accounts.txt，格式 账号----密码。")
        }
    }

    // MARK: 日志

    private var logSection: some View {
        Section {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(m.logs.indices, id: \.self) { i in
                            Text(m.logs[i])
                                .font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                }
                .frame(height: 220)
                .onChange(of: m.logs.count) { _ in
                    if let last = m.logs.indices.last {
                        withAnimation(.linear(duration: 0.1)) {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }
        } header: {
            Text("日志")
        }
    }
}

// MARK: - 结果页

struct ResultsView: View {
    @ObservedObject var model: AppModel
    @State private var showShare = false
    @State private var shareItems: [Any] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.accounts) { a in
                    Button {
                        model.copyOne(a)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(a.email).font(.callout.monospaced()).lineLimit(1)
                                HStack(spacing: 10) {
                                    Text(a.password).font(.caption.monospaced())
                                    Text("\(a.points) 点")
                                        .font(.caption2)
                                        .foregroundStyle(a.points > 0 ? .green : .secondary)
                                    if a.isVIP {
                                        Text("VIP").font(.caption2).foregroundStyle(.yellow)
                                    }
                                    Text(a.provider).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)
                }
            }
            .navigationTitle("已注册 \(model.accounts.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        model.copyAll()
                    } label: {
                        Label("复制全部", systemImage: "doc.on.doc.fill")
                    }
                    .disabled(model.accounts.isEmpty)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            shareItems = [LVStore.accountsURL]
                            showShare = true
                        } label: {
                            Label("导出 accounts.txt", systemImage: "doc.text")
                        }
                        Button {
                            shareItems = [LVStore.detailURL]
                            showShare = true
                        } label: {
                            Label("导出明细 CSV", systemImage: "tablecells")
                        }
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    .disabled(model.accounts.isEmpty)
                    .sheet(isPresented: $showShare) {
                        ActivityView(items: shareItems)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if !model.toast.isEmpty {
                    Text(model.toast)
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 18)
                }
            }
            .overlay {
                if model.accounts.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
                        Text("还没有账号").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - 节点选择

struct NodePickerView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.probes) { p in
                    Button {
                        model.pickNode(p.node)
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(p.alive ? Color.green : Color.gray.opacity(0.4))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.short).font(.callout).lineLimit(1)
                                Text(p.node).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if p.alive {
                                Text("\(p.ms ?? 0)ms").font(.caption).foregroundStyle(.green)
                            } else {
                                Text("不可用").font(.caption).foregroundStyle(.secondary)
                            }
                            if model.settings.node == p.node {
                                Image(systemName: "checkmark").font(.caption)
                            }
                        }
                    }
                }
            }
            .navigationTitle("节点 \(model.probes.filter { $0.alive }.count)/\(model.probes.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        model.settings.autoNode = true
                        model.settings.node = ""
                        dismiss()
                    } label: {
                        Text("改回自动")
                    }
                }
            }
            .overlay {
                if model.probes.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.largeTitle).foregroundStyle(.secondary)
                        Text("先点「刷新节点列表」").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - 入口

@main
struct LutubeFarmApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

# 出 IPA 的两条路（都不需要 Mac）

Windows 上没有 Swift 工具链，也没有 Xcode，**iOS 二进制只能由 Apple 的工具链编**。
所以出 ipa 的唯一通路是「云编译」——用 GitHub 免费的 macOS 机器。下面两条路，选一条。

---

## 路线 1：双击 `出IPA.bat`（全自动，约 5 分钟）

脚本会自己做完：建私有仓库 → 一次提交传完工程 → 触发编译 → 下载 ipa 到桌面 → 失败自动抓日志。

**只准备一次 Token：**

1. 打开 https://github.com/settings/tokens/new （没账号先注册，30 秒）
2. Note 填 `lutefarm`，Expiration 选 `7 days`
3. 勾选 **`repo`** 和 **`workflow`** 两项（workflow 必须有，否则传不了编译脚本）
4. 拉到最下面 `Generate token`，复制 `ghp_` 开头那串

**然后：**

1. 双击 `出IPA.bat`
2. 粘贴 Token，回车
3. 等 —— 屏幕上会实时打状态：`状态 queued / in_progress / completed`
4. 结束时桌面出现 `LutubeFarm-unsigned.ipa`

只想验证不上传，先跑（在 PowerShell 里）：

```
.\make-ipa.ps1 -DryRun
```

---

## 路线 2：纯网页点 5 下（不需要 Token、不需要 git）

1. 打开 https://github.com/new
   - Repository name 填 `lutefarm-ios`
   - 选 **Private**（想省额度就选 Public）
   - 点 `Create repository`
2. 新仓库页面点 **`uploading an existing file`**
3. 打开本文件夹（`ios`），全选里面的东西 —— **包括 `.github` 这个隐藏文件夹** —— 拖进去
   - Windows 资源管理器要先开「查看 → 隐藏的项目」才看得到 `.github`
   - 拖完点绿色 `Commit changes`
4. 顶部 **Actions** 标签 → 如果提示 `Workflows aren't being run on this repository`，点
   `I understand my workflows, go ahead and enable them`
   → 左边选 `build-ipa` → 右边 `Run workflow` → 绿色按钮
5. 等 3~5 分钟刷新，绿勾后：
   点进这次运行 → 页面最下面 **Artifacts** → 下载 `LutubeFarm-unsigned-ipa`
   → 解压得到 `LutubeFarm-unsigned.ipa`

---

## 编译失败 / 被取消怎么办

`conclusion` 是这几种，含义完全不同：

| 状态 | 意思 |
|---|---|
| `cancelled` | **根本没跑到编译**，被取消了。不是代码错 |
| `failure` | 真的编译报错，日志里有 `error:` |
| `success` | 成了，ipa 在 Artifacts 里 |

`cancelled` 常见原因，按概率排：

1. **私有仓库的 macOS 额度烧完了。** macOS runner 按 **10 倍**扣分钟，
   免费 2000 分钟 → 实际只有 200 分钟 macOS。旧版脚本逐文件上传会连推 9 个 commit，
   而工作流配了 `on: push`，等于一次点了 9 个并发 macOS 构建，一轮就能烧光。
   - 已修：上传改成**单个提交**（blob → tree → commit → ref）
   - 已修：工作流只留 `workflow_dispatch`，并加 `concurrency` 防止堆积
   - 额度确认：https://github.com/settings/billing
   - 想彻底不计费，把仓库改成 Public：

```
.\make-ipa.ps1 -Public
```

2. 手动点了 Cancel，或者排到时被新的一次运行顶掉（`concurrency` 会取消旧的）。
3. 超过 `timeout-minutes: 25`。

### 抓日志

双击 **`抓日志.bat`**：把最近一次运行的每个步骤状态 + 完整日志存到桌面
`编译日志-<runid>.txt`，同时把最后 40 行打在屏幕上。

指定某一次运行（在 PowerShell 里）：

```
.\make-ipa.ps1 -LogsOnly -RunId 48813401069
```

`出IPA.bat` 现在在编译失败/被取消时会**自动**跑这一步，日志直接落桌面，
不用再手动贴。

> 私有仓库我这边读不到（`api.github.com/repos/...` 返回 **404**，已验证），
> 所以日志必须由脚本带着你的 Token 去取。你把桌面那个 txt 发我就行。

---

## 拿到 ipa 之后：全能签签名

1. 全能签 → 「签名」→ 选 `LutubeFarm-unsigned.ipa`
2. Bundle ID 改一个没被占用的，比如 `fun.lutefarm.app1`
3. 选证书 → 签名 → 安装
4. iPhone 设置 → 通用 → VPN 与设备管理 → 信任该证书
5. 桌面出现「撸撸助手」，打开就能用

> 提示「缺少 embedded.mobileprovision」= 用的是开发者证书；
> 换成企业证书 / 全能签里的共享证书再签一次。

---

## 为什么不能在这台电脑上直接生成 ipa

ipa 里的可执行文件是 ARM64 Mach-O，必须用 Apple 的 clang/swift 前端 + iPhoneOS SDK
链接生成。Windows 上：

- 没有 `swiftc` / `xcodebuild`（本机查过，为空）
- WSL 被安全策略禁用；就算能装，Linux 同样缺 Apple SDK，只能编越狱 tweak
- 手工装配 `Payload/LutubeFarm.app` 需要现成的 arm64 二进制，没有编译器就没有

所以这一步只能借云端 macOS。这条路已经封成上面两条：一条双击，一条点 5 下。

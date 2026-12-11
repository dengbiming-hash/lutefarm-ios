# 出 IPA 的两条路（都不需要 Mac）

Windows 上没有 Swift 工具链，也没有 Xcode，**iOS 二进制只能由 Apple 的工具链编**。
所以出 ipa 的唯一通路是「云编译」——用 GitHub 免费的 macOS 机器。下面两条路，选一条。

---

## 路线 1：双击 `出IPA.bat`（全自动，约 5 分钟）

脚本会自己做完：建私有仓库 → 传工程 → 触发编译 → 下载 ipa 到桌面。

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

想只验证不出网，可以先跑：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File make-ipa.ps1 -DryRun
```

（我看到过的情况：公司网络挡 GitHub API 会卡在建仓库那步，换热点重试。）

---

## 路线 2：纯网页点 5 下（不需要 Token、不需要 git）

1. 打开 https://github.com/new
   - Repository name 填 `lutefarm-ios`
   - 选 **Private**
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

编译失败的话，同一次运行的 Artifacts 里还有个 `build-log`，把里面的 `build.log` 发我，
我按报错改代码，不用你猜。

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

- 没有 `swiftc` / `xcodebuild`（本机 `which swift` 为空）
- WSL 被安全策略禁用，装了也编不了 iOS（Linux 同样缺 Apple SDK，只能编越狱 tweak）
- 手工装配 `Payload/LutubeFarm.app` 需要现成的 arm64 二进制，没有编译器就没有

所以这一步只能借云端 macOS。这条路我已经封成上面两条：一条双击，一条点 5 下。

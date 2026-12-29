<div align="center">
  <img src="docs/images/parrot-logo.png" width="88" alt="NanoParrot">

  # NanoParrot

  **极简原生 macOS 菜单栏系统与三层网络健康监控小工具**

  平时只是顶部一只随负载轻轻点头的玄凤鹦鹉；断网、掉代理或内存吃紧时，一眼告诉你卡在哪一层。

  <p>
    <a href="https://github.com/fatoncn/nanoparrot/releases/latest"><img src="https://img.shields.io/github/v/release/fatoncn/nanoparrot?label=Release&color=F59E0B" alt="GitHub Release"></a>
    <img src="https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon%20%26%20Intel)-111827" alt="macOS 14+ Universal">
    <img src="https://img.shields.io/badge/Swift-5.10%2B-F05138" alt="Swift 5.10+">
    <img src="https://img.shields.io/badge/%E4%BE%9D%E8%B5%96-%E9%9B%B6%E7%AC%AC%E4%B8%89%E6%96%B9%E4%BE%9D%E8%B5%96-10B981" alt="零第三方依赖">
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-3B82F6" alt="MIT License"></a>
  </p>

  <p>
    <strong>简体中文</strong> | <a href="./README_EN.md">English</a> | <a href="./CHANGELOG.md">更新日志 (CHANGELOG)</a>
  </p>

  <p>
    <img src="docs/images/menubar-preview.png" width="680" alt="NanoParrot 菜单栏平时静默与异常告警对比">
  </p>

  <p>
    <img src="docs/images/popover-collapsed.png" width="330" alt="NanoParrot 默认极简收起态" valign="top">
    &nbsp;&nbsp;
    <img src="docs/images/popover-expanded.png" width="330" alt="NanoParrot 按需展开细项与故障层自动定位态" valign="top">
  </p>
</div>

---

## 为什么做 NanoParrot

1. **拒绝菜单栏常驻数字焦虑**：多数监控工具把一长串 CPU、内存、上下行速率常年铺满刘海屏右侧。NanoParrot 默认采用**「平时静默、异常露头」**策略——健康时只有一只 `1–30 FPS` 随负载律动的小鹦鹉，出问题时才切换炸毛警示表情（仍随负载点头）并浮现 `代理断`、`内存`、`CPU`、`宽带` 等 2–3 个字符的极简标签。
2. **「网页打不开」一眼定责哪一层**：只看总网速无法区分是路由器 Wi-Fi 抖动、运营商宽带断流，还是本地代理节点超时。NanoParrot 同时独立探测**内网网关 · 直连宽带 · 系统代理**三层，当最高优先级告警归因于某网络层时点开弹窗自动聚焦该层，并配合本地保留 30 天历史、可查看最长 7 天多窗口趋势图回溯抖动与丢包。
3. **纯原生零依赖、收起即低功耗**：100% 基于 macOS 系统内置框架（`AppKit/SwiftUI + Swift Charts + SQLite3 + Darwin/libproc`）编写，无任何第三方包、无 Electron/WebView；Top 3 高占用进程仅在弹窗打开且对应行展开时按需采样，收起弹窗即零额外进程扫描。

## 安装与快速开始

支持 **macOS 14.0（Sonoma）及更高版本**，原生通用二进制同时兼容 **Apple Silicon（M 系列）与 Intel** 芯片。

### 方式一：下载 `.pkg` 免拖拽安装包（推荐，首次安装免编译）

1. 前往官方 [**GitHub Releases**](https://github.com/fatoncn/nanoparrot/releases/latest) 下载最新版本的 **`NanoParrot-v*-macos-universal.pkg`**，双击按向导即可自动安装到 `/Applications` 并后台静默启动，无需手动拖拽文件。
2. **首次打开未公证包说明（macOS 15+ 必读）**：开源发行包采用本地临时签名（Ad-hoc Signing）与 Hardened Runtime，未购买付费 Apple Developer ID 证书与公证（Notarization）。在 **macOS 15（Sequoia）及更高版本** 上，系统不再支持右键「打开」绕过 Gatekeeper：双击 `.pkg` 弹出未验证开发者提示后，请先点击「完成」，随后前往「**系统设置 → 隐私与安全性**」滑到底部，点击 NanoParrot 安装包右侧的「**仍要打开**」并输入登录密码放行（约 1 小时内有效）。
3. 如偏好终端放行，确认来自官方 GitHub Releases 后可移除隔离标记再打开：

```sh
xattr -d com.apple.quarantine NanoParrot-v*-macos-universal.pkg && open NanoParrot-v*-macos-universal.pkg
```

4. **后续一键自更新**：自 `v0.2.0` 起，无需再手动下载安装。可在弹窗「**设置 → 软件更新 → 检查更新**」手动检查，或在 30 天提醒弹窗中点击「**立即更新并重启**」——应用会在解压前使用内置 Ed25519 公钥对官方 `.zip` 与 `.zip.sig` 验签，完成包结构与代码签名校验并预暂存后再平滑替换重启。若因目录权限或 macOS「App 管理」权限受阻，应用会保持运行并引导下载 `.pkg` 或前往「**系统设置 → 隐私与安全性 → App 管理**」授权。

> 如偏好绿色压缩包手动安装，Releases 亦同时提供 `NanoParrot-v*-macos-universal.zip`、`.zip.sha256` 与 `.zip.sig`（可执行 `shasum -a 256 -c NanoParrot-v*-macos-universal.zip.sha256` 校验后解压拖入 `/Applications`）。

### 方式二：从源码编译安装

需安装带 Swift 5.10+ 的 Xcode 或 Command Line Tools：

```sh
git clone https://github.com/fatoncn/nanoparrot.git
cd nanoparrot

# 快速构建当前芯片架构应用包并安装到「应用程序」
./scripts/build-app.sh
cp -R dist/NanoParrot.app /Applications/
open /Applications/NanoParrot.app
```

如需在本机打包与 GitHub Release 一致的双架构通用发行包（`.zip` + `.sha256` + `.pkg`）及运行单元测试：

```sh
swift test
./scripts/build-app.sh --universal
```

## 核心功能一览

- **动态玄凤鹦鹉头与极简外露告警**
  - 朝右实心侧影配镂空大圆眼矢量绘制（警告圆瞪眼配震动短线，严重挤眼配青筋十字），律动帧率按 `1–30 FPS`（`0%` 一秒一动至 `100%` 一秒 5 轮）随 CPU 占用平滑加速并即时抢占响应，告警时同样持续点头；健康状态下每隔 `5–10 秒` 自然眨眼。
  - 默认「**仅异常**」模式零文字打扰；也可在底部设置中一键切换为常驻显示「**延迟**」或「**延迟+网速**」。
- **可折叠 CPU · 内存 · 硬盘主流细项**
  - 默认收起只看三根核心进度条；点击任意一行即可独立展开细项（展开偏好自动记忆）：
    - **CPU**：用户 / 系统 / 空闲占比、`1 / 5 / 15 分钟`系统负载（Load Average）与按需 Top 3 进程。
    - **内存**：应用 / 联动（Wired）/ 压缩、缓存 / 交换（Swap）、结合内核 `100 - kern.memorystatus_level` 与压力等级计算的 **`压力 xx% · 正常/警告/严重`** 状态指示，以及按需 Top 3 物理内存进程。
    - **硬盘**：内置盘实际空闲 / 可清除（Purgeable）/ 可用空间拆解，以及自动识别已挂载的本地外置硬盘容量。
- **三层网络健康定责与本地多窗口趋势图**
  - 同一面板并列展示**内网**、**宽带**、**代理**延迟与状态圆点，自动汇总活动 `en*` 网卡实时上下行速率。
  - 每约 `15 秒` 将独立区间样本写入本地 SQLite WAL 数据库（不跨区间重复涂抹滑窗旧丢包），本地自动滚动保留 `30 天` 历史，可查看最长 `7 天`（`15分 / 1小时 / 24小时 / 7天`）的平均延迟（左轴蓝线）与丢包率（右轴红柱）多窗口趋势图。
  - **故障层自动切层与唤醒隔离**：当当前最高优先级告警归因于某一网络层时，点击菜单栏图标打开弹窗会自动切到该故障层；系统睡眠唤醒、长采样间隙或墙钟回拨时，自动重置对应的探测窗口与资源告警基线。
- **无下拉框顺滑内联设置、开机自启与验签一键更新**
  - 全内联分段控件配置菜单栏显示方式、直连探测目标、系统代理模式（自动 / 手动 HTTP / 关闭）与 `SMAppService` 登录时启动；点击弹窗外部或切换前台应用立即收起弹窗。
  - 支持在设置面板手动「检查更新」及每 `30 天` 最多一次的自动新版本提醒；用户确认后通过无凭据 HTTPS 下载官方发行包，解压前以内置 Ed25519 公钥验签并做全套安全预检与同目录预暂存，一键平滑替换重启。

## 三层探测机制与菜单栏告警口径

### 三层网络探测机制

每 `3 秒` 执行一轮探测（启动首轮、手动刷新及睡眠唤醒时各连续采样 `3 次` 快速建窗；常规周期每轮各 `1 次`，网关与直连错峰顺序发包以避免本地 Wi-Fi 突发队列）：

| 层级 | 探测目标发现方式 | 探测协议与超时预算 | 实时滑窗与状态判定 |
| :--- | :--- | :--- | :--- |
| **内网**（LAN） | 运行时每 `60s` 从系统默认路由（`route -n get default`）动态提取 IPv4 默认网关 | 单包 ICMP（`ping -n -q -c 1 -W 800`，超时 `800ms`），不经过系统代理 | 容量 `20`（约 1 分钟）算丢包率；平均延迟与 `±` 抖动取最近至多 `5` 个成功样本 |
| **宽带**（ISP） | 默认公网地址 `223.5.5.5`（可在弹窗设置中自定义任意主机或 IPv4） | 与内网网关错峰顺序发送单包 ICMP（超时 `800ms`），显式绕过系统代理 | 窗口全败或最近**连续 `3` 次失败**判定`断`；丢包 `>= 20%` 或延迟 `>= 180ms`（内网 `>= 80ms`）判定劣化 |
| **代理**（Proxy） | 通过 `SCDynamicStore` 自动发现系统显式 `HTTPS → HTTP → SOCKS` 代理；支持手动指定 HTTP 代理或关闭 | 复用内存态温连接 `URLSession` 访问 `https://www.gstatic.com/generate_204`（请求超时 `2.2s` / 资源超时 `2.5s`），优先提取 HTTP 事务 RTT（不含冷 TLS 握手，指标缺失时回退单次请求总耗时） | 未开系统代理或仅配 PAC 时自动显示`未开`且不告警；连续 `3` 次失败判`断`，丢包 `>= 20%` 或延迟 `>= 900ms` 判定劣化 |

> 高级自定义：如需将代理层探测网址替换为其他返回 `204` 的 HTTPS 地址（如 `https://cp.cloudflare.com/generate_204`），可执行 `defaults write com.fatoncn.nanoparrot probeURL "https://cp.cloudflare.com/generate_204"`。

### 顶部菜单栏极简告警优先级

菜单栏异常外露文案严格控制在 **2–3 个字符**，按以下优先级从高到低判定：

| 优先级 | 故障类别 | 触发条件 | 恢复 / 滞回条件 | 图标状态 | 菜单栏文案 |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **1** | **网络断开** | 任一已启用层级滑窗丢包 `100%` 或最近连续 `3` 次探测失败（按 内网 → 宽带 → 代理 顺序定责） | 最新探测恢复成功 | 红色炸毛警示 | `内网断` / `宽带断` / `代理断` |
| **2** | **内存严重压力** | 每秒采样连续 `5` 次（约 5 秒）内核压力等级 `kern.memorystatus_vm_pressure_level >= 4` | 内核压力等级回落至 `< 4` | 红色炸毛警示 | `内存` |
| **3** | **CPU 持续满载** | 近 `30 秒` 均值 `>= 92%` **且** 近 `5 秒` 均值 `>= 85%` | 近 `30 秒` 均值 `< 85%` **或** 近 `5 秒` 均值 `< 75%` | 橙色炸毛警示 | `CPU` |
| **4** | **网络劣化** | 任一已启用层级近 1 分钟丢包 `>= 20%`，或平均延迟达到 `80ms`（内网）/ `180ms`（宽带）/ `900ms`（代理） | 丢包 `< 20%` 且平均延迟低于对应阈值 | 橙色炸毛警示 | `内网` / `宽带` / `代理` |

## 架构、版本发版与目录结构

### 纯原生技术栈

- **界面与图表**：`AppKit`（`NSStatusItem` + `NSPopover`、`LSUIElement` 无 Dock 图标常驻）、`SwiftUI`、`Swift Charts`
- **系统采集与持久化**：`Darwin` / `Mach`（`host_processor_info`、`host_statistics64`、`sysctl`、`getifaddrs`）、`libproc`（`proc_listallpids`、`proc_pid_rusage`）、系统内置 `SQLite3`（WAL 模式）、`SystemConfiguration`（`SCDynamicStore`）、`ServiceManagement`（`SMAppService`）

### 目录结构

```text
nanoparrot/
├── VERSION                         # 单一版本号真源（单行 SemVer，如 0.1.0）
├── CHANGELOG.md                    # 版本更新日志（Keep a Changelog 规范）
├── Package.swift                   # 纯原生 SwiftPM 清单（零第三方依赖）
├── Sources/
│   ├── NanoParrotCore/             # 核心监控、三层探测、SQLite 历史与矢量图标渲染库
│   └── NanoParrot/                 # 菜单栏宿主生命周期与 SwiftUI 弹窗视图
├── Tests/
│   └── NanoParrotTests/            # 采样窗口、告警滞回、SQLite 聚合与图标帧单测
├── scripts/
│   ├── generate-icon.swift         # 原生生成 AppIcon.icns 与高清文档图标
│   ├── sign-release.swift          # Ed25519 离线发版签名与验签脚本（CryptoKit）
│   └── build-app.sh                # 本地打包签名与 --universal 通用 .zip / .pkg 构建脚本
└── .github/workflows/release.yml   # Git Tag 触发的自动化测试、签名与 GitHub Release 工作流
```

### 版本与发版约定

仓库以根目录 `VERSION` 作为唯一版本号真源：`scripts/build-app.sh` 自动从中读取版本号写入 `Info.plist`、启用 Hardened Runtime 签名并生成 `AppIcon.icns`。维护者更新 `VERSION` 与 `CHANGELOG.md` 并合入 `main` 后，推送匹配的 `vX.Y.Z` 标签（例如 `git tag v0.2.0 && git push origin v0.2.0`），GitHub Actions 即会自动跑通全套单测、构建 `arm64 + x86_64`（`minos 14.0`）通用 `.zip` / `.sha256` / `.pkg`、使用 `RELEASE_SIGNING_PRIVATE_KEY` 经 `scripts/sign-release.swift` 生成并自验 `.zip.sig`，并提取对应 `CHANGELOG.md` 章节发布 GitHub Release。

## 隐私承诺、本地数据与彻底卸载

- **零遥测、零隐私上传**：NanoParrot 不包含任何统计分析 SDK、崩溃上报或云端同步。应用仅在以下明确场景发起网络请求：
  - 向本机默认网关、所选公网直连地址（默认 `223.5.5.5`）及返回 `204` 的标准连通性探针发起只读网络健康探测；
  - 满足 `30 天` 冷却或用户手动点击「检查更新」时，向 GitHub Releases API 发起无凭据只读最新版本查询；
  - 仅在用户主动点击「立即更新」后，通过无凭据 `ephemeral` 会话（限制重定向仅限 `github.com` / `api.github.com` / `objects.githubusercontent.com` / `release-assets.githubusercontent.com`）下载经 Ed25519 签名的发行包与 `.sig` 文件，绝不自动在后台静默下载或安装。
- **本地存储路径**：
  - 30 天滚动网络采样历史库：`~/Library/Application Support/NanoParrot/history.sqlite3`
  - 界面与探测偏好项：`~/Library/Preferences/com.fatoncn.nanoparrot.plist`
- **三行命令彻底卸载**（注：下方文件清理命令不会显式向 `SMAppService` 注销登录项；若曾开启「登录时启动」，建议先在弹窗「设置」中关闭该开关再执行卸载）：

```sh
osascript -e 'tell application "NanoParrot" to quit' 2>/dev/null || killall NanoParrot 2>/dev/null || true
rm -rf /Applications/NanoParrot.app "$HOME/Library/Application Support/NanoParrot"
defaults delete com.fatoncn.nanoparrot 2>/dev/null || true
```

## 已知边界

- **ICMP 路由与防火墙策略**：内网与宽带层基于系统 `ping` 发送单包 ICMP。若所连网络或目标主机禁用了 ICMP 回显，对应层级会提示断开，可在「设置」中将直连目标改为当前网络允许 ping 的公网地址（如 `1.1.1.1`）。
- **TUN 虚拟网卡与 PAC 自动代理**：当 VPN 或代理客户端开启全局 TUN 模式接管默认路由且未暴露常规 IPv4 网关地址时，内网网关层可能显示无有效路由；代理自动模式读取系统显式配置的 HTTP / HTTPS / SOCKS 代理端口，不执行 PAC 脚本解析（仅使用 PAC 时可在设置中手动填入本地 HTTP 代理端口）。
- **本地临时签名与首次打开提示**：发行包采用本地临时签名（Ad-hoc Signing）且未公证，macOS 15 及更高版本首次打开浏览器下载的 `.pkg` 或 `.zip` 需前往「系统设置 → 隐私与安全性 → 仍要打开」放行（或核对来源后使用 `xattr -d com.apple.quarantine` 移除隔离标记）。应用内自更新独立采用编译内置的 Ed25519 公钥校验发行包完整性与来源。

## 开源协议

本项目基于 [MIT License](./LICENSE) 开源。

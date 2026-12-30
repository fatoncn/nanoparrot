<div align="center">
  <img src="docs/images/parrot-logo.png" width="88" alt="NanoParrot">

  # NanoParrot

  **极简原生 macOS 菜单栏系统与三类网络健康监控小工具**

  平时只是顶部一只随负载轻轻点头的玄凤鹦鹉；断网、掉代理或内存吃紧时，一眼告诉你卡在哪一路。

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

1. **拒绝菜单栏常驻数字焦虑**：多数监控工具把一长串 CPU、内存、上下行速率常年铺满刘海屏右侧。NanoParrot 默认采用**「平时静默、异常露头」**策略——健康时只有一只 `1–30 FPS` 随负载律动的小鹦鹉，出问题时才切换炸毛警示表情（仍随负载点头）并浮现 `断网`、`代理断`、`内存`、`CPU` 等极简标签。
2. **「网页打不开」一眼定责哪一路**：只看总网速无法区分是本地网络断流、海外直连不通，还是代理节点超时。NanoParrot 把网络分成**内网 · 宽带 · 代理**三层同时独立探测，当最高优先级告警归因于某个站点时点开弹窗自动切到它所在的层，并配合本地保留 30 天历史、可查看最长 7 天多窗口趋势图回溯抖动与丢包。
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
- **内网 · 宽带 · 代理三层健康定责与多站点趋势图**
  - 三层分段并列展示延迟与状态圆点，自动汇总活动 `en*` 网卡实时上下行速率；切到某一层即可在同一张图里对比该层各站点的折线，超过 `3` 站时分页。
  - 折线只画均值，纵轴随当前折线自适应；整个时间格全部丢包或连续缺少采样时折线断开；落库时刻会有几秒漂移，`15 分钟`视图因此允许空出单个时间格而不断线。图下的摘要表兼作图例，列出每个站点的当前值、均值、P95 与丢包率。
  - 有丢包的时间格在折线后面画半透明红柱，高度取当前页各站点中最大的丢包率，满高为 `100%`，此时右侧显示 `0%` 与 `100%` 刻度；没有采样的时段（如电脑休眠）留空，不画红柱。
  - 每约 `15 秒` 将独立区间样本写入本地 SQLite WAL 数据库（不跨区间重复涂抹滑窗旧丢包），本地自动滚动保留 `30 天` 历史，可查看最长 `7 天`（`15分 / 1小时 / 24小时 / 7天`）的趋势。
  - **故障站点自动聚焦与唤醒隔离**：当当前最高优先级告警归因于某个站点时，点击菜单栏图标打开弹窗会自动切到该站点所在的层；系统睡眠唤醒、长采样间隙或墙钟回拨时，自动重置对应的探测窗口与资源告警基线。
- **零权限应用快捷键**：默认不设任何快捷键；点击「设置 → 应用快捷键…」，可按中英文名称或 Bundle ID 搜索应用，点一下后直接按键录制 `⌃/⌥/⌘`（可加 `⇧`）加字母、数字、常用符号、方向键或 `F1–F12` 等组合；按一次切到最前、再按一次隐藏（仅当它在最前且当前屏幕有可见窗口时才隐藏，避免误藏），无需辅助功能、输入监控或录屏权限。切到「屏幕共享」、常见远程桌面或虚拟机窗口时，默认自动让出这些快捷键给远端系统，切回其他应用立即恢复，可在同一页关闭。
- **极简内联设置、独立设置窗口、开机自启与验签一键更新**
  - 弹窗内只保留菜单栏显示方式、`SMAppService` 登录时启动与软件更新；探测站点（新增 / 编辑 / 删除 / 启停 / 恢复默认）、系统代理模式（自动 / 手动 HTTP / 关闭）与应用快捷键在独立的「NanoParrot 设置」窗口中管理。点击弹窗外部或切换前台应用立即收起弹窗。底栏始终在内容最下方，「退出 NanoParrot」需在 `3 秒`内再点一次「确认退出？」才会退出。
  - 支持在设置面板手动「检查更新」及每 `30 天` 最多一次的自动新版本提醒；用户确认后通过无凭据 HTTPS 下载官方发行包，解压前以内置 Ed25519 公钥验签并做全套安全预检与同目录预暂存，一键平滑替换重启。

## 三层探测机制与菜单栏告警口径

### 三层探测机制

网关与每个启用的站点各自每 `2 秒` 独立探测一次，互不阻塞；睡眠唤醒后清空窗口重新采样。默认探测对象如下：

| 层 | 站点 | 默认探测地址 | 通道 | 高延迟阈值 |
| :--- | :--- | :--- | :--- | :--- |
| **内网** | 网关 | 自动识别的默认 IPv4 网关 | ICMP | `80ms` |
| **宽带** | 大陆 | `https://connect.rom.miui.com/generate_204` | 直连，显式绕过系统代理 | `300ms` |
| **宽带** | 海外 | `https://detectportal.firefox.com/success.txt` | 直连，显式绕过系统代理 | `500ms` |
| **代理** | Google | `https://www.gstatic.com/generate_204` | 跟随代理：系统 `HTTPS → HTTP → SOCKS` 代理或手动指定的 HTTP 代理 | `500ms` |
| **代理** | GitHub | `https://github.githubassets.com/favicons/favicon.svg` | 同上 | `500ms` |

- **内网网关**：每 `60 秒`、手动刷新、唤醒或时钟回退时重新识别，换网关后重新统计。没有 IPv4 默认路由时显示「未检出」，网关不响应 ICMP 时显示「无响应」；两者只在内网层和提示文字中说明，不影响断网判定。
- **HTTP 站点**：每次新建连接发送 `HEAD` 请求（站点不支持时改用只取首字节的 `GET`），超时 `3s`；`generate_204` 类地址须返回 `204`，其他地址返回 `2xx` 即为成功。直连站点若检测到连接经过代理，该次探测判为失败。
- **统计窗口**：最近 `30` 次探测（约 1 分钟）计算丢包率，最近至多 `5` 个成功样本计算平均延迟与 `±` 抖动。
- **自定义站点**：在「设置 → 站点与代理…」中增删改、启停或恢复默认，宽带与代理每层最多 `4` 个、合计最多 `8` 个，至少启用 `1` 个；自定义站点的高延迟阈值为 `500ms`。若已保存的站点配置无法读取，会暂用默认站点并在设置中提示，原配置保留到你修改站点或恢复默认为止。
- **代理模式设为关闭**时，「跟随代理」的站点改为直连探测；不需要时可单独停用该站点。
- **站点限流（429）**：站点返回 `429` 时显示「限流」并暂停探测该站点，优先遵守 `Retry-After`，缺失或为 `0` 时从约 `15 秒` 起指数退避，基准上限 `15 分钟`，叠加 `±25%` 抖动后最长 `1125 秒`（约 19 分钟）。`7 天`以内的 `Retry-After` 不会提前重试，更长的按 `7 天`处理。限流不计入丢包，也不判为断开。
- **历史统计口径**：历史库每约 `15 秒` 只存一行该区间的平均延迟与丢包率，不保存逐次探测明细。P95 是所选时间窗内这些区间均值从小到大排列后第 `95%` 位的值，不等于逐次探测的 P95；样本少于 `20` 行时等于其中的最大值。

### 顶部菜单栏极简告警优先级

单个站点连续 `3` 次探测失败（或窗口内至少 `2` 次探测且全部失败）判定为断开，连续 `2` 次成功后恢复。菜单栏按以下优先级从高到低显示：

| 优先级 | 故障类别 | 触发条件 | 恢复 / 滞回条件 | 图标状态 | 菜单栏文案 |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **1** | **网络断开** | 全部启用站点断开，或「大陆」站点断开（未启用该站点时，看全部直连站点是否都断开） | 不再满足触发条件 | 红色炸毛警示 | `断网` |
| **2** | **多个站点断开** | 至少 `2` 个站点断开；仅代理站点断开且有直连站点正常时显示`代理断` | 断开站点少于 `2` 个 | 红色炸毛警示 | `多路断` / `代理断` |
| **3** | **内存严重压力** | 每秒采样连续 `5` 次（约 5 秒）内核压力等级 `kern.memorystatus_vm_pressure_level >= 4` | 内核压力等级回落至 `< 4` | 红色炸毛警示 | `内存` |
| **4** | **CPU 满载且热降频** | 满足下方「CPU 持续满载」条件，且系统热状态为 `serious` 或 `critical` | 热状态回落后降为「CPU 持续满载」；CPU 条件失效即解除 | 红色炸毛警示 | `CPU` |
| **5** | **单个站点断开** | 仅 `1` 个站点断开 | 该站点恢复 | 橙色炸毛警示 | 站点名加「断」，如 `海外断` / `Google断` |
| **6** | **CPU 持续满载** | 每秒采样一次，近 `300` 次（约 5 分钟）均值 `>= 95%` **且** 最近连续 `20` 次（约 20 秒）都 `>= 95%` | 任一触发条件失效即解除（单次采样或约 5 分钟均值 `< 95%`）；缺测或非有限值会清空窗口并解除 | 橙色炸毛警示 | `CPU` |
| **7** | **网络劣化** | 窗口内至少 `2` 次失败且丢包 `>= 6.5%`；或近 `5` 次成功样本的平均延迟超过阈值且其中至少 `2` 次超过；或近 `10` 次内至少 `2` 次达到阈值的 `1.5` 倍 | 丢包：连续 `10` 次成功且低于阈值；延迟：连续 `3` 次低于阈值的 `90%` | 橙色炸毛警示 | 站点名，如 `大陆` / `海外` / `Google` |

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
│   ├── NanoParrotCore/             # 核心监控、三层网络探测、SQLite 历史与矢量图标渲染库
│   └── NanoParrot/                 # 菜单栏宿主生命周期、SwiftUI 弹窗与设置窗口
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
  - 向已启用的探测站点（默认 `connect.rom.miui.com`、`detectportal.firefox.com`、`www.gstatic.com`、`github.githubassets.com`，可在设置中修改）发起只读网络健康探测；网关探测只在本地网络内进行；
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

- **探测站点可达性**：探测结果只代表所配置站点的连通性。若所连网络屏蔽了某个默认站点，对应站点会提示断开，可在「设置 → 站点与代理…」中改为当前网络可访问的地址或停用该站点。
- **v0.2.4 之前的历史**：宽带层「大陆」与代理层首个站点沿用原有历史，其中 `v0.2.3` 及更早的宽带数据来自 ICMP 探测，与现在的 HTTPS 延迟不可直接比较。
- **TUN 虚拟网卡与 PAC 自动代理**：「直连」只绕过系统代理设置；VPN 或代理客户端开启全局 TUN 模式接管默认路由时，直连站点的流量仍会经过虚拟网卡。代理自动模式优先读取系统显式配置的 HTTPS / HTTP / SOCKS 代理端口，未配置时（含仅使用 PAC）交由系统网络设置处理，也可在设置中手动填入本地 HTTP 代理端口。
- **本地临时签名与首次打开提示**：发行包采用本地临时签名（Ad-hoc Signing）且未公证，macOS 15 及更高版本首次打开浏览器下载的 `.pkg` 或 `.zip` 需前往「系统设置 → 隐私与安全性 → 仍要打开」放行（或核对来源后使用 `xattr -d com.apple.quarantine` 移除隔离标记）。应用内自更新独立采用编译内置的 Ed25519 公钥校验发行包完整性与来源。

## 开源协议

本项目基于 [MIT License](./LICENSE) 开源。

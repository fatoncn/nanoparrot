# NanoParrot

Minimalist native macOS menu bar app combining an animated cute parrot head with real-time LAN / ISP / Proxy network health monitoring.

极简原生 macOS 顶部菜单栏开源工具：一只随系统节奏律动的可爱风动态鹦鹉头，兼顾本地网关、直连公网与系统代理三层网络健康度实时监控。

## Features / 核心特性

- **Cute Dynamic Parrot Head / 可爱风动态鹦鹉头**：平时在菜单栏仅展示可爱风动态鹦鹉头，律动快慢随 CPU 负载实时变化；当网络异常或系统处于严重级内存压力 / CPU 持续满载时自动切换警示表情，并浮现 2–3 字极简告警。
- **System & 3-Layer Network Health / 系统资源与三层网络健康定位**：弹窗上部实时展示 **CPU、内存、硬盘** 占用与压力，下部统一呈现**内网网关（LAN）**、**直连宽带（ISP）**与**代理出口（Proxy）**三层延迟、抖动、近 1 分钟滑动丢包率与故障定责。
- **Live Throughput & History Charts / 实时速率与历史趋势**：展示网卡实时上下行速率，并提供 `15m / 1h / 24h / 7d` 延迟与丢包历史趋势图；数据存储在本地 SQLite 中，自动保留 30 天滚动清理。
- **Pure Native Swift, Zero Dependencies / 纯原生零依赖**：完全基于 `Swift + AppKit/SwiftUI + Swift Charts + SQLite3` 构建，不引入第三方依赖或 WebView / Electron，轻巧省资源。

## Privacy / 隐私与安全

- 所有探测与统计数据仅保存在本地（`~/Library/Application Support/NanoParrot/`），不上传任何遥测或配置。
- 默认网关与系统代理配置均在运行时动态读取本机网络状态，仓库内不包含任何个人网络地址或凭证。

## 构建与运行

需要 macOS 14 或更新版本，以及带 Swift 5.10 或更新版本的 Xcode 工具链。在仓库根目录执行以下命令。

```sh
swift build
swift test
./scripts/build-app.sh
open dist/NanoParrot.app
```

打包脚本使用本机临时签名。启动后点菜单栏的鹦鹉头查看趋势，展开「设置」调整显示方式、探测目标和登录项。启用登录项前，建议先将应用移到「应用程序」并从那里启动。

## 如何读数

- 每 15 秒分别向默认 IPv4 网关和直连目标（默认 `223.5.5.5`）发送 5 次 ICMP 请求。ICMP 不使用系统 HTTP 或 SOCKS 代理，仍受 VPN 路由和防火墙影响。目标禁用 ICMP 也会显示断连。
- 自动模式依次查找系统 HTTPS、HTTP、SOCKS 代理，手动模式接受 HTTP 代理。仅配置 PAC 或未启用代理时跳过第三层。启用后每轮通过代理并发请求 3 次 `https://www.gstatic.com/generate_204`，以原地址返回 HTTP 204 为成功。可通过 UserDefaults 的 `probeURL` 指定其他返回 204 的 HTTPS 网址。
- 延迟显示本轮成功样本的平均值，± 为标准差。代理丢包率取最近 12 次请求的失败比例，本轮全部失败立即告警。任一层丢包率达到 20%，或网关、宽带、代理延迟分别达到 80、180、900 毫秒，按此顺序显示首个异常层。
- 网速合计活动 en 接口的字节计数，K、M、G 分别表示每秒千、百万、十亿字节。历史图蓝线为平均延迟（毫秒），红柱为丢包率（右轴）。历史库 `history.sqlite3` 只保存时间、层级和测量结果，探测设置保存在本机 UserDefaults。

## License

[MIT](./LICENSE)

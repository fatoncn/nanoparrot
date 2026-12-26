# NanoParrot

Minimalist native macOS menu bar app combining an animated cute parrot head with real-time LAN / ISP / Proxy network health monitoring.

极简原生 macOS 顶部菜单栏开源工具：一只随系统节奏律动的可爱风动态鹦鹉头，兼顾本地网关、直连公网与系统代理三层网络健康度实时监控。

## Features / 核心特性

- **Cute Dynamic Parrot Head / 可爱风动态鹦鹉头**：平时在菜单栏仅展示可爱风动态鹦鹉头，律动快慢随 CPU 负载实时变化；当网络出现异常时自动切换警示表情，并浮现异常层告警。
- **3-Layer Network Health & Fault Isolation / 三层健康度与自动定位**：实时监测**本地网关（LAN）**、**直连公网（ISP）**与**系统代理（Proxy）**三层延迟、抖动与滑动丢包率，自动判断并定位故障所在层级。
- **Live Throughput & History Charts / 实时速率与历史趋势**：展示网卡实时上下行速率，并提供 `15m / 1h / 24h / 7d` 延迟与丢包历史趋势图；数据存储在本地 SQLite 中，自动保留 30 天滚动清理。
- **Pure Native Swift, Zero Dependencies / 纯原生零依赖**：完全基于 `Swift + AppKit/SwiftUI + Swift Charts + SQLite3` 构建，不引入第三方依赖或 WebView / Electron，轻巧省资源。

## Privacy / 隐私与安全

- 所有探测与统计数据仅保存在本地（`~/Library/Application Support/NanoParrot/`），不上传任何遥测或配置。
- 默认网关与系统代理配置均在运行时动态读取本机网络状态，仓库内不包含任何个人网络地址或凭证。

## License

[MIT](./LICENSE)

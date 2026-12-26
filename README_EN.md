<div align="center">
  <img src="docs/images/parrot-logo.png" width="88" alt="NanoParrot">

  # NanoParrot

  **Minimalist native macOS menu bar monitor for system vitals and 3-layer network health**

  A tiny cockatiel nodding gently with your CPU load when everything is fine — and pinpointing the exact failing layer when LAN, ISP, or Proxy degrades.

  <p>
    <a href="https://github.com/fatoncn/nanoparrot/releases/latest"><img src="https://img.shields.io/github/v/release/fatoncn/nanoparrot?label=Release&color=F59E0B" alt="GitHub Release"></a>
    <img src="https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon%20%26%20Intel)-111827" alt="macOS 14+ Universal">
    <img src="https://img.shields.io/badge/Swift-5.10%2B-F05138" alt="Swift 5.10+">
    <img src="https://img.shields.io/badge/Dependencies-Zero-10B981" alt="Zero Dependencies">
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-3B82F6" alt="MIT License"></a>
  </p>

  <p>
    <a href="./README.md">简体中文</a> | <strong>English</strong> | <a href="./CHANGELOG.md">Changelog</a>
  </p>

  <p>
    <img src="docs/images/menubar-preview.png" width="680" alt="NanoParrot calm vs alert menu bar modes">
  </p>

  <p>
    <img src="docs/images/popover-collapsed.png" width="330" alt="NanoParrot collapsed default popover" valign="top">
    &nbsp;&nbsp;
    <img src="docs/images/popover-expanded.png" width="330" alt="NanoParrot expanded details and fault auto-focus" valign="top">
  </p>
</div>

---

## Why NanoParrot

1. **Calm by Default, Loud Only on Faults**: Most menu bar monitors permanently clutter your notch area with constantly ticking numbers. NanoParrot stays silent when healthy — showing only a crisp vector cockatiel nodding at `4–20 FPS` with CPU load — and switches to a spiky-crest alert icon with a short 2–3 character tag only when a real outage or bottleneck occurs.
2. **Instant 3-Layer Network Blame Assignment**: Raw throughput numbers cannot tell you whether a stalled page is caused by Wi-Fi router jitter, an ISP drop, or a dead local proxy node. NanoParrot probes **LAN Gateway · Direct ISP · System Proxy** independently, auto-focuses the failing tab on click, and keeps 30 days of local latency and packet-loss trends.
3. **100% Native Swift, Zero Background Bloat**: Built exclusively with macOS system frameworks (`AppKit/SwiftUI + Swift Charts + SQLite3 + Darwin/libproc`) with zero third-party packages and no Electron/WebView. Expensive per-process rankings run strictly on demand while the popover and corresponding rows are open.

## Installation & Quick Start

Requires **macOS 14.0 (Sonoma) or later**. Distributed as a native Universal Binary supporting both **Apple Silicon** and **Intel** Macs.

### Option 1: Download Prebuilt Release (Recommended)

1. Download the latest `NanoParrot-v*-macos-universal.zip` from [**GitHub Releases**](https://github.com/fatoncn/nanoparrot/releases/latest) (an accompanying `.sha256` checksum file is provided alongside every archive).
2. Unzip and drag `NanoParrot.app` into `/Applications`.
3. **First Launch Note**: Because NanoParrot is open-source software signed ad-hoc without paid Apple Developer notarization, macOS Gatekeeper may block the first launch of a browser-downloaded build. Clear the download quarantine attribute once in Terminal to launch immediately:

```sh
xattr -cr /Applications/NanoParrot.app && open /Applications/NanoParrot.app
```

> Alternatively, open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to NanoParrot. Subsequent launches and Login Item startups work normally without prompts.

### Option 2: Build from Source

Requires Xcode or Command Line Tools with Swift 5.10+:

```sh
git clone https://github.com/fatoncn/nanoparrot.git
cd nanoparrot

# Build native app bundle for current architecture and install
./scripts/build-app.sh
cp -R dist/NanoParrot.app /Applications/
open /Applications/NanoParrot.app
```

To run the unit test suite and package a Universal Binary distribution archive (`.zip` + `.sha256`):

```sh
swift test
./scripts/build-app.sh --universal
```

## Key Features

- **Dynamic Cockatiel Icon & Minimalist Alerts**
  - Custom vector cockatiel head whose animation cadence scales smoothly from `4 FPS` to `20 FPS` with CPU load, complete with natural blinks every `5–10s`.
  - Defaults to **Alert Only** mode in the menu bar, with one-click segmented options for **Latency** or **Latency + Speed**.
- **Collapsible CPU · Memory · Disk Breakdowns**
  - Clean 3-bar summary by default; click any row independently to reveal deeper metrics:
    - **CPU**: User / System / Idle split, `1 / 5 / 15 min` Load Average, and on-demand Top 3 CPU processes.
    - **Memory**: App / Wired / Compressed, Cache / Swap, kernel memory pressure percentage + severity (**`压力 xx% · 正常/警告/严重`**, computed from `100 - kern.memorystatus_level` and `kern.memorystatus_vm_pressure_level`), and on-demand Top 3 memory footprint processes.
    - **Disk**: Internal volume Free / Purgeable / Available space breakdown plus automatic detection of mounted local external drives.
- **3-Layer Network Health & 30-Day Local SQLite Trends**
  - Side-by-side latency and health indicators for **LAN**, **ISP**, and **Proxy**, paired with live `en*` download/upload throughput.
  - Flushes independent `15s` interval buckets into a local SQLite WAL database (never smearing prior sliding-window loss across intervals) with automatic `30-day` rolling retention and `15m / 1h / 24h / 7d` dual-axis charts.
  - **Auto-Focus on Faults & Wake Isolation**: Opening the popover automatically selects the highest-priority failing network layer; sleep/wake transitions and clock jumps automatically clear stale pre-sleep windows and baselines.
- **Inline Dropdown-Free Settings & Login Item**
  - Configure menu bar display mode, direct ISP probe host, proxy discovery mode (Auto / Manual HTTP / Off), and `SMAppService` Launch at Login inline; clicking outside or switching apps cleanly dismisses the popover.

## Probing Mechanics & Alert Thresholds

### 3-Layer Probing Mechanics

Probes run every `3s` (`3` sequential packets per layer on startup, manual refresh, or wake to warm the window; `1` packet per `3s` cycle thereafter, staggering LAN → ISP ICMP packets to avoid local Wi-Fi queue bursts):

| Layer | Target Discovery | Protocol & Timeout Budget | Sliding Window & Thresholds |
| :--- | :--- | :--- | :--- |
| **LAN** (Gateway) | Dynamically parsed from `/sbin/route -n get default` every `60s` | Single-packet ICMP (`ping -n -q -c 1 -W 800`, `800ms` timeout), bypasses system proxy | `20`-sample window (~1 min); avg latency & `±` std-dev jitter use last `<= 5` valid samples |
| **ISP** (Direct) | Defaults to public endpoint `223.5.5.5` (customizable to `1.1.1.1` or any host/IPv4) | Staggered single-packet ICMP (`800ms` timeout), explicitly bypasses system proxy | `100%` window loss or **`3` consecutive failures** = Disconnected; loss `>= 20%` or latency `>= 180ms` (LAN `>= 80ms`) = Degraded |
| **Proxy** (Exit) | Dynamically discovered via `SCDynamicStore` (`HTTPS → HTTP → SOCKS`), or manual HTTP override | Warm ephemeral `URLSession` hitting `https://www.gstatic.com/generate_204` (`2.2s` req / `2.5s` res timeout), extracting pure HTTP transaction RTT via `URLSessionTaskMetrics` | Skipped silently when disabled or PAC-only; `3` consecutive failures = Disconnected; loss `>= 20%` or latency `>= 900ms` = Degraded |

> Custom 204 endpoint: override the proxy HTTPS 204 probe URL via `defaults write com.fatoncn.nanoparrot probeURL "https://cp.cloudflare.com/generate_204"`.

### Menu Bar Alert Priority

| Priority | Category | Trigger Condition | Recovery / Hysteresis | Icon State | Menu Bar Tag |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **1** | **Network Disconnected** | `100%` loss in 20-sample window or `3` consecutive probe failures (checked in LAN → ISP → Proxy order) | Next probe succeeds | Red spiky-crest | `内网断` / `宽带断` / `代理断` |
| **2** | **Critical Memory Pressure** | Kernel `kern.memorystatus_vm_pressure_level >= 4` sustained for `5s` | Kernel pressure drops below `4` | Red spiky-crest | `内存` |
| **3** | **Sustained CPU Saturation** | `30s` average `>= 92%` **and** `5s` average `>= 85%` | `30s` average `< 85%` **or** `5s` average `< 75%` | Orange spiky-crest | `CPU` |
| **4** | **Network Degraded** | 1-min packet loss `>= 20%`, or avg latency `>= 80ms` (LAN) / `>= 180ms` (ISP) / `>= 900ms` (Proxy) | Loss `< 20%` and latency below layer threshold | Orange spiky-crest | `内网` / `宽带` / `代理` |

## Architecture, Release Workflow & Layout

- **Pure Native Frameworks**: `AppKit` (`LSUIElement` menu bar host), `SwiftUI`, `Swift Charts`, built-in `SQLite3` (WAL mode), `Darwin/Mach` & `libproc`, `SystemConfiguration`, and `ServiceManagement`.
- **Repository Layout**:
  - `VERSION` & `CHANGELOG.md`: Single source of truth for semantic versioning and release notes.
  - `Sources/NanoParrotCore/`: Testable core metrics, 3-layer network prober, SQLite store, alert hysteresis, and vector icon renderer.
  - `Sources/NanoParrot/`: Menu bar app lifecycle (`Application.swift`) and SwiftUI popover (`PopoverView.swift`).
  - `scripts/generate-icon.swift` & `scripts/build-app.sh`: Native `AppIcon.icns` generator and local / `--universal` app bundler.
  - `.github/workflows/release.yml`: Tag-driven (`v*`) CI pipeline that validates `VERSION`, runs `swift test`, builds the Universal `.zip` + `.sha256`, extracts `CHANGELOG.md` notes, and publishes the GitHub Release.

## Privacy, Local Data & Uninstall

- **Zero Telemetry**: NanoParrot contains zero analytics, crash reporters, or cloud sync. All history stays strictly on your Mac.
- **Local Paths**:
  - 30-day SQLite history: `~/Library/Application Support/NanoParrot/history.sqlite3`
  - Preferences: `~/Library/Preferences/com.fatoncn.nanoparrot.plist`
- **Complete Uninstall**:

```sh
osascript -e 'tell application "NanoParrot" to quit' 2>/dev/null || killall NanoParrot 2>/dev/null || true
rm -rf /Applications/NanoParrot.app "$HOME/Library/Application Support/NanoParrot"
defaults delete com.fatoncn.nanoparrot 2>/dev/null || true
```

## Known Limitations

- **ICMP Filtering**: LAN and ISP probes rely on single-packet ICMP (`ping`). Networks or hosts blocking ICMP echo requests will report as disconnected; switch the direct target in Settings (e.g. `1.1.1.1`) if needed.
- **TUN Routing & PAC Scripts**: Global TUN virtual interfaces that take over the default route without exposing a standard IPv4 gateway address may cause the LAN gateway layer to show as unavailable. Auto proxy mode reads explicit HTTP/HTTPS/SOCKS proxy settings from `SCDynamicStore` and does not evaluate PAC JavaScript files (configure Manual HTTP proxy in Settings if using PAC-only).
- **UI Localization**: Current in-app UI labels and 2–3 character menu bar alert tags are in concise Simplified Chinese.

## License

Released under the [MIT License](./LICENSE).

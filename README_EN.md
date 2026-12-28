<div align="center">
  <img src="docs/images/parrot-logo.png" width="88" alt="NanoParrot">

  # NanoParrot

  **Minimalist native macOS menu bar monitor for system vitals and 3-layer network health**

  A tiny cockatiel nodding gently with your CPU load when everything is fine — and pinpointing the exact failing layer at a glance when LAN, ISP, or Proxy degrades.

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

1. **Calm by Default, Loud Only on Faults**: Most menu bar monitors permanently clutter your notch area with constantly ticking numbers. NanoParrot stays silent when healthy — showing only a crisp vector cockatiel nodding at `1–30 FPS` with CPU load — and switches to a spiky-crest alert icon (still nodding with load) with a short 2–3 character tag (`代理断`, `内存`, `CPU`, `宽带`) only when a real outage or bottleneck occurs.
2. **At-a-Glance 3-Layer Network Blame Assignment**: Raw throughput numbers cannot tell you whether a stalled page is caused by Wi-Fi router jitter, an ISP drop, or a dead local proxy node. NanoParrot probes **LAN Gateway · Direct ISP · System Proxy** independently, auto-focuses the failing tab whenever the top-priority alert belongs to a network layer, and retains 30 days of local history with multi-window trend charts up to 7 days (`15m / 1h / 24h / 7d`).
3. **100% Native Swift, Zero Background Bloat**: Built exclusively with macOS system frameworks (`AppKit/SwiftUI + Swift Charts + SQLite3 + Darwin/libproc`) with zero third-party packages and no Electron/WebView. Expensive per-process rankings run strictly on demand while the popover and corresponding rows are open.

## Installation & Quick Start

Requires **macOS 14.0 (Sonoma) or later**. Distributed as a native Universal Binary supporting both **Apple Silicon** and **Intel** Macs.

### Option 1: Download the `.pkg` Installer (Recommended, Drag-Free)

1. Download the latest **`NanoParrot-v*-macos-universal.pkg`** from the official [**GitHub Releases**](https://github.com/fatoncn/nanoparrot/releases/latest) page and double-click to install directly into `/Applications` and launch silently in the background — no dragging required.
2. **First-Launch Note for Unnotarized Packages (macOS 15+)**: Release builds use ad-hoc code signing with Hardened Runtime and do not carry a paid Apple Developer ID certificate or notarization. Starting in **macOS 15 (Sequoia)**, Control-click can no longer bypass Gatekeeper: after double-clicking the `.pkg` and dismissing the initial alert, open **System Settings → Privacy & Security**, scroll down, click **Open Anyway** next to the NanoParrot package, and authenticate (approval lasts ~1 hour).
3. If you prefer Terminal after confirming the official GitHub Releases download, you can remove the quarantine attribute before opening:

```sh
xattr -d com.apple.quarantine NanoParrot-v*-macos-universal.pkg && open NanoParrot-v*-macos-universal.pkg
```

4. **One-Click In-App Self-Update**: Starting in `v0.2.0`, future updates can be installed directly inside the app via **Settings → 软件更新 → 检查更新** or by clicking **立即更新并重启** on the 30-day reminder alert. NanoParrot downloads the official `.zip` and `.zip.sig` over a credential-free HTTPS session, verifies the raw archive bytes against its built-in Ed25519 public key before extraction, validates bundle structure/symlinks/code signature/version monotonicity, and pre-stages the new bundle before quitting so that any permission or macOS App Management block leaves the running app intact with guidance to use `.pkg` or grant permission in **System Settings → Privacy & Security → App Management**.

> Prefer manual archive installation? Each release also publishes `NanoParrot-v*-macos-universal.zip`, `.zip.sha256`, and `.zip.sig` (`shasum -a 256 -c NanoParrot-v*-macos-universal.zip.sha256`).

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

To run the unit test suite and package a Universal Binary distribution archive (`.zip` + `.sha256` + `.pkg`):

```sh
swift test
./scripts/build-app.sh --universal
```

## Key Features

- **Dynamic Cockatiel Icon & Minimalist Alerts**
  - Custom vector cockatiel head whose animation cadence scales smoothly from `1 FPS` (`0%` CPU, 1 step/s) to `30 FPS` (`100%` CPU, 5 nod cycles/s) with instant preemption on load spikes, in alert states too, plus natural blinks every `5–10s` while healthy.
  - Defaults to **Alert Only** mode in the menu bar, with one-click segmented options for **Latency** or **Latency + Speed**.
- **Collapsible CPU · Memory · Disk Breakdowns**
  - Clean 3-bar summary by default; click any row independently to reveal deeper metrics:
    - **CPU**: User / System / Idle split, `1 / 5 / 15 min` Load Average, and on-demand Top 3 CPU processes.
    - **Memory**: App / Wired / Compressed, Cache / Swap, kernel memory pressure percentage + severity (**`压力 xx% · 正常/警告/严重`**, computed from `100 - kern.memorystatus_level` and `kern.memorystatus_vm_pressure_level`), and on-demand Top 3 memory footprint processes.
    - **Disk**: Internal volume Free / Purgeable / Available space breakdown plus automatic detection of mounted local external drives.
- **3-Layer Network Health & Multi-Window Local Trends**
  - Side-by-side latency and health indicators for **LAN**, **ISP**, and **Proxy**, paired with live `en*` download/upload throughput.
  - Flushes independent interval buckets approximately every `15s` into a local SQLite WAL database (never smearing prior sliding-window loss across intervals), retaining `30 days` of local history and rendering multi-window dual-axis trend charts up to `7 days` (`15m / 1h / 24h / 7d`).
  - **Auto-Focus on Faults & Wake Isolation**: Opening the popover automatically switches to the failing network tab whenever the current highest-priority alert is attributed to a network layer; sleep/wake transitions, long sampling gaps, or wall-clock rollbacks automatically reset the corresponding probe windows and alert baselines.
- **Inline Dropdown-Free Settings, Login Item & Verified Self-Update**
  - Configure menu bar display mode, direct ISP probe host, proxy discovery mode (Auto / Manual HTTP / Off), and `SMAppService` Launch at Login inline; clicking outside or switching apps cleanly dismisses the popover.
  - Supports manual "Check for Updates" in Settings and a 30-day automatic update reminder; user-confirmed updates download via credential-free HTTPS, verify Ed25519 signatures before extraction, pre-stage safely before exit, and relaunch cleanly.

## Probing Mechanics & Alert Thresholds

### 3-Layer Probing Mechanics

Probes run every `3s` (`3` sequential packets per layer on startup, manual refresh, or wake to warm the window; `1` packet per `3s` cycle thereafter, staggering LAN → ISP ICMP packets to avoid local Wi-Fi queue bursts):

| Layer | Target Discovery | Protocol & Timeout Budget | Sliding Window & Thresholds |
| :--- | :--- | :--- | :--- |
| **LAN** (Gateway) | Dynamically parsed from `/sbin/route -n get default` every `60s` | Single-packet ICMP (`ping -n -q -c 1 -W 800`, `800ms` timeout), bypasses system proxy | `20`-sample window (~1 min) for packet loss; avg latency & `±` std-dev jitter use last `<= 5` valid samples |
| **ISP** (Direct) | Defaults to public endpoint `223.5.5.5` (customizable to `1.1.1.1` or any host/IPv4) | Staggered single-packet ICMP (`800ms` timeout), explicitly bypasses system proxy | `100%` window loss or **`3` consecutive failures** = Disconnected; loss `>= 20%` or latency `>= 180ms` (LAN `>= 80ms`) = Degraded |
| **Proxy** (Exit) | Dynamically discovered via `SCDynamicStore` (`HTTPS → HTTP → SOCKS`), or manual HTTP override | Warm ephemeral `URLSession` hitting `https://www.gstatic.com/generate_204` (`2.2s` req / `2.5s` res timeout), extracting HTTP transaction RTT via `URLSessionTaskMetrics` (falling back to single-request elapsed time if transaction metrics are absent) | Skipped silently when disabled or PAC-only; `3` consecutive failures = Disconnected; loss `>= 20%` or latency `>= 900ms` = Degraded |

> Custom 204 endpoint: override the proxy HTTPS 204 probe URL via `defaults write com.fatoncn.nanoparrot probeURL "https://cp.cloudflare.com/generate_204"`.

### Menu Bar Alert Priority

Menu bar alert tags are fixed to **2–3 characters** and evaluated from highest to lowest priority:

| Priority | Category | Trigger Condition | Recovery / Hysteresis | Icon State | Menu Bar Tag |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **1** | **Network Disconnected** | `100%` loss in 20-sample window or `3` consecutive probe failures (checked in LAN → ISP → Proxy order) | Next probe succeeds | Red spiky-crest | `内网断` / `宽带断` / `代理断` |
| **2** | **Critical Memory Pressure** | Kernel `kern.memorystatus_vm_pressure_level >= 4` for `5` consecutive 1s samples (~5s) | Kernel pressure drops below `4` | Red spiky-crest | `内存` |
| **3** | **Sustained CPU Saturation** | `30s` average `>= 92%` **and** `5s` average `>= 85%` | `30s` average `< 85%` **or** `5s` average `< 75%` | Orange spiky-crest | `CPU` |
| **4** | **Network Degraded** | 1-min packet loss `>= 20%`, or avg latency `>= 80ms` (LAN) / `>= 180ms` (ISP) / `>= 900ms` (Proxy) | Loss `< 20%` and latency below layer threshold | Orange spiky-crest | `内网` / `宽带` / `代理` |

## Architecture, Release Workflow & Layout

- **Pure Native Frameworks**: `AppKit` (`LSUIElement` menu bar host), `SwiftUI`, `Swift Charts`, built-in `SQLite3` (WAL mode), `Darwin/Mach` & `libproc`, `SystemConfiguration`, and `ServiceManagement`.
- **Repository Layout**:
  - `VERSION` & `CHANGELOG.md`: Single source of truth for semantic versioning and release notes.
  - `Sources/NanoParrotCore/`: Testable core metrics, 3-layer network prober, SQLite store, alert hysteresis, and vector icon renderer.
  - `Sources/NanoParrot/`: Menu bar app lifecycle (`Application.swift`) and SwiftUI popover (`PopoverView.swift`).
  - `scripts/generate-icon.swift`, `scripts/sign-release.swift` & `scripts/build-app.sh`: Native `AppIcon.icns` generator, CryptoKit Ed25519 release signer/verifier, and local / `--universal` `.zip` + `.pkg` bundler.
  - `.github/workflows/release.yml`: Tag-driven (`v*`) CI pipeline that validates `VERSION`, runs `swift test`, builds the Hardened-Runtime Universal (`arm64 + x86_64`, `minos 14.0`) `.zip` + `.sha256` + `.pkg`, signs `.zip.sig` via `RELEASE_SIGNING_PRIVATE_KEY`, extracts `CHANGELOG.md` notes, and publishes the GitHub Release.

## Privacy, Local Data & Uninstall

- **Zero Telemetry**: NanoParrot contains zero analytics, crash reporters, or cloud sync. All history stays strictly on your Mac. The only outbound network traffic is:
  - Read-only network health probes to your local gateway, configured direct public host (default `223.5.5.5`), and standard `generate_204` endpoint;
  - Credential-free read-only checks to the GitHub Releases API (automatic checks run after launch and on a daily cadence while displayed automatic reminder alerts are throttled to at most once every 30 days; manual checks are unrestricted);
  - User-initiated, credential-free ephemeral HTTPS downloads of signed release archives (`.zip` and `.zip.sig`) restricted strictly to official GitHub release hosts (`github.com`, `api.github.com`, `objects.githubusercontent.com`, `release-assets.githubusercontent.com`) — never downloading or installing silently in the background.
- **Local Paths**:
  - 30-day rolling SQLite history: `~/Library/Application Support/NanoParrot/history.sqlite3`
  - Preferences: `~/Library/Preferences/com.fatoncn.nanoparrot.plist`
- **Complete Uninstall** (Note: the file-cleanup commands below do not explicitly unregister the `SMAppService` Login Item; if you enabled "Launch at Login", toggle it off in the popover's Settings first):

```sh
osascript -e 'tell application "NanoParrot" to quit' 2>/dev/null || killall NanoParrot 2>/dev/null || true
rm -rf /Applications/NanoParrot.app "$HOME/Library/Application Support/NanoParrot"
defaults delete com.fatoncn.nanoparrot 2>/dev/null || true
```

## Known Limitations

- **ICMP Filtering**: LAN and ISP probes rely on single-packet ICMP (`ping`). Networks or hosts blocking ICMP echo requests will report as disconnected; switch the direct target in Settings (e.g. `1.1.1.1`) if needed.
- **TUN Routing & PAC Scripts**: Global TUN virtual interfaces that take over the default route without exposing a standard IPv4 gateway address may cause the LAN gateway layer to show as unavailable. Auto proxy mode reads explicit HTTP/HTTPS/SOCKS proxy settings from `SCDynamicStore` and does not evaluate PAC JavaScript files (configure Manual HTTP proxy in Settings if using PAC-only).
- **Ad-hoc Signing & First-Launch Prompt**: Release packages use ad-hoc code signing without notarization. On macOS 15+, opening a browser-downloaded `.pkg` or `.zip` for the first time requires approval via **System Settings → Privacy & Security → Open Anyway** (or `xattr -d com.apple.quarantine` after confirming the official source). In-app self-updates independently verify release authenticity and integrity via the built-in Ed25519 public key.
- **UI Localization**: Current in-app UI labels and 2–3 character menu bar alert tags are in concise Simplified Chinese.

## License

Released under the [MIT License](./LICENSE).

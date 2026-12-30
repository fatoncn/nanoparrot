<div align="center">
  <img src="docs/images/parrot-logo.png" width="88" alt="NanoParrot">

  # NanoParrot

  **Minimalist native macOS menu bar monitor for system vitals and three-route network health**

  A tiny cockatiel nodding gently with your CPU load when everything is fine — and pinpointing the failing route at a glance when a direct or proxied connection degrades.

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

1. **Calm by Default, Loud Only on Faults**: Most menu bar monitors permanently clutter your notch area with constantly ticking numbers. NanoParrot stays silent when healthy — showing only a crisp vector cockatiel nodding at `1–30 FPS` with CPU load — and switches to a spiky-crest alert icon (still nodding with load) with a short tag (`断网`, `代理断`, `内存`, `CPU`) only when a real outage or bottleneck occurs.
2. **At-a-Glance Network Blame Assignment**: Raw throughput numbers cannot tell you whether a stalled page is caused by a local network outage, an unreachable overseas route, or a proxy node timing out. NanoParrot probes three layers independently — **LAN · broadband · proxy** — switches to the layer of the failing site whenever the top-priority alert belongs to one, and retains 30 days of local history with multi-window trend charts up to 7 days (`15m / 1h / 24h / 7d`).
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
- **LAN · Broadband · Proxy Health & Multi-Site Trends**
  - Side-by-side latency and health indicators for the three layers **内网** (LAN), **宽带** (broadband), and **代理** (proxy), paired with live `en*` download/upload throughput. Selecting a layer plots all of its sites as separate lines in one chart, paged beyond `3` sites.
  - Lines show averages only, with a y-axis that adapts to the visible lines; they break where every probe in a time slot was lost or where consecutive samples are missing. Because write times drift by a few seconds, the `15m` view tolerates a single empty slot without breaking the line. The table below doubles as the legend and lists current, average, P95, and loss per site.
  - Time slots with packet loss get a translucent red bar behind the lines. Its height is the highest loss among the sites on the current page, a full-height bar means `100%`, and `0%` / `100%` labels appear on the right. Slots without samples (such as while the Mac sleeps) stay blank.
  - Flushes independent interval buckets approximately every `15s` into a local SQLite WAL database (never smearing prior sliding-window loss across intervals), retaining `30 days` of local history and rendering trends up to `7 days` (`15m / 1h / 24h / 7d`).
  - **Auto-Focus on Faults & Wake Isolation**: Opening the popover automatically switches to the layer of the failing site whenever the current highest-priority alert is attributed to one; sleep/wake transitions, long sampling gaps, or wall-clock rollbacks automatically reset the corresponding probe windows and alert baselines.
- **Zero-Permission App Shortcuts**: None are set by default; open **Settings → 应用快捷键…** to search apps by name or Bundle ID, then click and press the keys to record `⌃/⌥/⌘` (optionally with `⇧`) plus a letter, digit, common symbol, arrow key, `F1–F12`, or similar; press once to bring it to the front and again to hide it (only when it is frontmost with a visible window on the current screen, to avoid accidental hiding), with no Accessibility, Input Monitoring, or Screen Recording permission. While Screen Sharing, a common remote desktop client, or a virtual machine window is frontmost, these shortcuts are released to the remote system by default and restored as soon as you switch back; you can turn this off on the same page.
- **Minimal Inline Settings, Separate Settings Window, Login Item & Verified Self-Update**
  - The popover keeps only the menu bar display mode, `SMAppService` Launch at Login, and software updates; probe sites (add / edit / delete / enable / restore defaults), system proxy mode (Auto / Manual HTTP / Off), and app shortcuts live in a separate **NanoParrot 设置** window. Clicking outside or switching apps cleanly dismisses the popover. The footer always sits below all other content, and **退出 NanoParrot** (Quit) only quits after a second click on **确认退出？** within `3s`.
  - Supports manual "Check for Updates" in Settings and a 30-day automatic update reminder; user-confirmed updates download via credential-free HTTPS, verify Ed25519 signatures before extraction, pre-stage safely before exit, and relaunch cleanly.

## Probing Mechanics & Alert Thresholds

### Three-Layer Probing

The gateway and each enabled site are probed independently every `2s`, so a slow target never blocks the others; windows are cleared and resampled after wake. Default targets:

| Layer | Site | Default Target | Route | High-Latency Threshold |
| :--- | :--- | :--- | :--- | :--- |
| **内网** (LAN) | Gateway | Auto-detected default IPv4 gateway | ICMP | `80ms` |
| **宽带** (Broadband) | 大陆 (Mainland China) | `https://connect.rom.miui.com/generate_204` | Direct, explicitly bypasses the system proxy | `300ms` |
| **宽带** (Broadband) | 海外 (Overseas) | `https://detectportal.firefox.com/success.txt` | Direct, explicitly bypasses the system proxy | `500ms` |
| **代理** (Proxy) | Google | `https://www.gstatic.com/generate_204` | Follows the proxy: system `HTTPS → HTTP → SOCKS` proxy, or a manual HTTP proxy | `500ms` |
| **代理** (Proxy) | GitHub | `https://github.githubassets.com/favicons/favicon.svg` | Same as above | `500ms` |

- **LAN gateway**: Re-detected every `60s` and on manual refresh, wake, or clock rollback; statistics restart when the gateway changes. The layer shows `未检出` when there is no IPv4 default route and `无响应` when the gateway does not answer ICMP. Both are reported only in the LAN layer and the tooltip, and never count as an internet outage.
- **HTTP sites**: Each probe opens a new connection and sends a `HEAD` request (falling back to a first-byte-only `GET` if the site does not support it) with a `3s` timeout. `generate_204` URLs must return `204`; any `2xx` counts as success elsewhere. A direct probe fails if its connection is found to have gone through a proxy.
- **Window**: Packet loss covers the latest `30` probes (~1 min); average latency and `±` jitter use up to the `5` most recent successful samples.
- **Custom sites**: Add, edit, delete, enable, or restore defaults under **Settings → 站点与代理…**. Up to `4` sites per layer (broadband and proxy) and `8` in total, with at least `1` enabled; custom sites use a `500ms` high-latency threshold. If the saved site configuration cannot be read, the defaults are used temporarily and Settings shows a notice; the original is kept until you edit a site or restore defaults.
- **When proxy mode is Off**, sites that follow the proxy are probed directly instead; disable the site if you do not need it.
- **Rate limiting (429)**: A site answering `429` is shown as `限流` and paused. `Retry-After` is honored; if it is missing or `0`, NanoParrot backs off exponentially from about `15s`, with a base cap of `15 min` that reaches at most `1125s` (about 19 min) after `±25%` jitter. A `Retry-After` of up to `7 days` is never cut short; longer values are treated as `7 days`. Rate limiting never counts as loss or an outage.
- **How history statistics work**: The history database keeps one row per ~`15s` interval with that interval's average latency and loss, not individual probes. P95 is the 95th-percentile value of those interval averages in the selected window, not a per-probe P95; with fewer than `20` rows it equals the largest one.

### Menu Bar Alert Priority

A site counts as down after `3` consecutive failures (or when every probe in the window has failed, with at least `2` probes), and recovers after `2` consecutive successes. Alerts are shown from highest to lowest priority:

| Priority | Category | Trigger Condition | Recovery / Hysteresis | Icon State | Menu Bar Tag |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **1** | **Network Disconnected** | All enabled sites are down, or the 大陆 site is down (if that site is not enabled: all direct sites are down) | Trigger condition no longer holds | Red spiky-crest | `断网` |
| **2** | **Multiple Sites Down** | At least `2` sites are down; shown as `代理断` when only proxy sites are down and a direct site is healthy | Fewer than `2` sites down | Red spiky-crest | `多路断` / `代理断` |
| **3** | **Critical Memory Pressure** | Kernel `kern.memorystatus_vm_pressure_level >= 4` for `5` consecutive 1s samples (~5s) | Kernel pressure drops below `4` | Red spiky-crest | `内存` |
| **4** | **CPU Saturation with Thermal Throttling** | The Sustained CPU Saturation conditions below hold **and** the system thermal state is `serious` or `critical` | Drops to Sustained CPU Saturation once the thermal state eases; clears when the CPU conditions fail | Red spiky-crest | `CPU` |
| **5** | **Single Site Down** | Exactly `1` site is down | That site recovers | Orange spiky-crest | Site name plus `断`, e.g. `海外断` / `Google断` |
| **6** | **Sustained CPU Saturation** | Sampled once per second: average of the last `300` samples (~5min) `>= 95%` **and** the last `20` consecutive samples (~20s) all `>= 95%` | Clears as soon as any trigger condition fails (a single sample or the ~5min average `< 95%`); a missing or non-finite sample empties the window and clears the alert | Orange spiky-crest | `CPU` |
| **7** | **Network Degraded** | At least `2` failures in the window and loss `>= 6.5%`; or the average of the last `5` successful samples exceeds the threshold with at least `2` of them above it; or at least `2` of the last `10` probes reach `1.5×` the threshold | Loss: `10` consecutive successes below the threshold; latency: `3` consecutive samples below `90%` of the threshold | Orange spiky-crest | Site name, e.g. `大陆` / `海外` / `Google` |

## Architecture, Release Workflow & Layout

- **Pure Native Frameworks**: `AppKit` (`LSUIElement` menu bar host), `SwiftUI`, `Swift Charts`, built-in `SQLite3` (WAL mode), `Darwin/Mach` & `libproc`, `SystemConfiguration`, and `ServiceManagement`.
- **Repository Layout**:
  - `VERSION` & `CHANGELOG.md`: Single source of truth for semantic versioning and release notes.
  - `Sources/NanoParrotCore/`: Testable core metrics, three-layer network probers, SQLite store, alert hysteresis, and vector icon renderer.
  - `Sources/NanoParrot/`: Menu bar app lifecycle (`Application.swift`), SwiftUI popover (`PopoverView.swift`), and settings window (`SettingsWindow.swift`).
  - `scripts/generate-icon.swift`, `scripts/sign-release.swift` & `scripts/build-app.sh`: Native `AppIcon.icns` generator, CryptoKit Ed25519 release signer/verifier, and local / `--universal` `.zip` + `.pkg` bundler.
  - `.github/workflows/release.yml`: Tag-driven (`v*`) CI pipeline that validates `VERSION`, runs `swift test`, builds the Hardened-Runtime Universal (`arm64 + x86_64`, `minos 14.0`) `.zip` + `.sha256` + `.pkg`, signs `.zip.sig` via `RELEASE_SIGNING_PRIVATE_KEY`, extracts `CHANGELOG.md` notes, and publishes the GitHub Release.

## Privacy, Local Data & Uninstall

- **Zero Telemetry**: NanoParrot contains zero analytics, crash reporters, or cloud sync. All history stays strictly on your Mac. The only outbound network traffic is:
  - Read-only network health probes to the enabled probe sites (defaults: `connect.rom.miui.com`, `detectportal.firefox.com`, `www.gstatic.com`, and `github.githubassets.com`; configurable in Settings). Gateway probes stay on the local network;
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

- **Probe Site Reachability**: Results only reflect connectivity to the configured sites. If your network blocks a default site, it will be reported as down; change it to a reachable URL or disable it under **Settings → 站点与代理…**.
- **History before v0.2.4**: The 大陆 site and the first proxy site continue the earlier history. Broadband data from `v0.2.3` and older came from ICMP and is not directly comparable with today's HTTPS latency.
- **TUN Routing & PAC Scripts**: "Direct" only bypasses the system proxy settings; when a VPN or proxy client takes over the default route in global TUN mode, direct probes still travel through the virtual interface. Auto proxy mode prefers explicitly configured HTTPS / HTTP / SOCKS system proxies and otherwise (including PAC-only setups) defers to the system network settings; you can also enter a local HTTP proxy manually in Settings.
- **Ad-hoc Signing & First-Launch Prompt**: Release packages use ad-hoc code signing without notarization. On macOS 15+, opening a browser-downloaded `.pkg` or `.zip` for the first time requires approval via **System Settings → Privacy & Security → Open Anyway** (or `xattr -d com.apple.quarantine` after confirming the official source). In-app self-updates independently verify release authenticity and integrity via the built-in Ed25519 public key.
- **UI Localization**: Current in-app UI labels and menu bar alert tags are in concise Simplified Chinese.

## License

Released under the [MIT License](./LICENSE).

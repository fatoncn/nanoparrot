# AGENTS.md

Repository engineering constraints for **NanoParrot** (`fatoncn/nanoparrot`).

## Architecture & Tech Stack

- Pure native **SwiftPM** project using `Swift + AppKit/SwiftUI + Swift Charts + system built-in SQLite3`.
- **Zero third-party dependencies**: do not add external Swift packages, CocoaPods, WebView, or Electron.
- Runs as an `LSUIElement` menu-bar-only macOS application.

## Public Repository Zero-Privacy Hard Rule

- Never hardcode any personal LAN/gateway IP addresses, private domains, proxy subscriptions, credentials, tokens, port secrets, or machine-specific absolute paths in code, tests, comments, fixtures, or commits.
- **Default gateway**: must be discovered dynamically from the system default route at runtime.
- **System proxy**: must be discovered dynamically via `SCDynamicStore` (with optional local `UserDefaults` override for user customization).
- **Direct ISP probe**: must explicitly bypass system proxy settings.
- **Default public probe endpoints**: restrict defaults to well-known public endpoints only (e.g. `223.5.5.5`, `1.1.1.1`, `gstatic/cloudflare generate_204`).
- **Local persistence**: store SQLite databases exclusively under `~/Library/Application Support/NanoParrot/`.

## Verification

- Every code change must pass both `swift build` and `swift test`.

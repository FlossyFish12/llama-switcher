# LlamaSwitcher v2 — Short Design Doc

Date: 2026-12-26
Status: Approved by user ("do that")
Location: `/Users/abdelaziz/dev/llama-switcher` (builds and installs `/Applications/LlamaSwitcher.app`, managed by existing LaunchAgent `ai.abdelaziz.llama-switcher`)

## Intent & Why

The current `/Applications/LlamaSwitcher.app` (v1.1) works with `llama-swap` v286, but looks and feels dated: it shows a raw `🦙` emoji + raw model ID in the menu bar, opens a plain text-only `NSMenu`, polls `/running` every 5 seconds, and leaves almost all `llama-swap` v286 capabilities unused.

The goal is a modern, native macOS menu-bar popover utility that matches macOS 27's visual polish while surfacing live `llama-swap` v286 status, telemetry, pause/resume, and quick model switching — without disturbing the existing `llama-swap` LaunchAgent or OpenCode / Hermes model wiring.

## Approaches Considered

1. **Llama Swap Launcher** (`alron/llama-swap-mac-launcher`) — Native macOS `llama-swap` companion with pause/resume, logs, and CLI, but still uses a classic text `NSMenu` dropdown and wants to own/launch `llama-swap` itself instead of talking to the existing LaunchAgent.
2. **LlamaDeck** (`brunocasado/LlamaDeck`) — Full desktop control center for `llama-swap` and `llama.cpp`, but it is a cross-platform Avalonia desktop window rather than a quick native menu-bar popover.
3. **LM Switcher / LLM Menubar / LLM Bar** — Modern native SwiftUI menu-bar popovers, but none speak `llama-swap`; adopting one would bypass the gateway OpenCode and Hermes rely on.
4. **Upgrade custom `LlamaSwitcher.app` (Selected)** — Only option that combines a polished native SwiftUI/AppKit menu-bar popover with direct `llama-swap` v286 API/SSE support while keeping the existing LaunchAgent, `~/.config/llama-swap/config.yaml`, and `~/.local/bin/llama-switcher-menubar` launcher intact.

## Goals

- Replace the `🦙` emoji menu bar item with a crisp monochrome native SF Symbol icon that reflects live state (idle, loading, ready, paused, offline/warning), plus an optional compact short model label (e.g. `Qwen4` instead of `qwen4-35b-a3b`).
- Replace the plain `NSMenu` dropdown with a native translucent macOS popover (`NSPopover` hosting SwiftUI).
- **Top status card:** Active model (or `Idle` / `Paused` / `Offline`), live state indicator dot, active in-flight request indicator with a **Cancel** button (`POST /api/inflight/{id}/cancel`), and a compact **Pause / Resume** toggle (`POST /api/models/pause` / `POST /api/models/resume`) to immediately unload and lock local inference when RAM/GPU is needed elsewhere.
- **Live telemetry strip:** Scannable readout powered by `llama-swap`'s `/api/events` SSE stream, `/api/performance`, and `/api/metrics/activity` — system memory usage (and model RSS when loaded) / CPU load, plus last request speed (`tok/s`), updating in real time without 5-second polling lag.
- **Model list:** Grouped cleanly into **Chat**, **Chat with vision**, and **Embeddings**. Interactive rows showing friendly name, subtle capability pills (`Vision`, `Tools`, context size like `64K` / `32K`), one-click load/switch (`GET /upstream/{id}/health`) or unload (`POST /api/models/unload/{id}`), and a subtle/context action to copy the model ID or alias for OpenCode/Hermes.
- **Footer bar:** Compact icon/label actions for **Unload**, **Open Web UI** (`http://127.0.0.1:8080/ui/#/models`), **Edit Config** (`~/.config/llama-swap/config.yaml`), **Logs** (`~/.local/state/llama-swap/`), and **Quit**.

## Non-Goals & Anti-Goals

- Do **not** replace, wrap, or alter the `ai.abdelaziz.llama-swap` LaunchAgent or `~/.config/llama-swap/config.yaml` schema.
- Do **not** spawn `llama-server` directly or build a full YAML config editor inside the popover.
- Do **not** pull in Electron, WebKit webviews, Python runtimes, or third-party package managers; keep a lightweight single-binary native Swift app compiling cleanly with the installed Apple Swift 6.4 CLI toolchain (`swiftc`, no Xcode.app required).
- Do **not** break `/Users/abdelaziz/Documents/Upgrades/llm-stack-update-2026-12-23/` rollback archive; develop v2 cleanly in `/Users/abdelaziz/dev/llama-switcher` and install atomically to `/Applications/LlamaSwitcher.app` (version `2.0`, bundle ID `ai.abdelaziz.llama-switcher`, `LSUIElement = true`).

## Constraints

- Host environment: Apple Silicon Mac (M5 Pro, 24 GB RAM), macOS 27.3.1, Command Line Tools with Swift 6.4.4 (`swiftc`), no full Xcode IDE installed.
- Gateway: `llama-swap` v286 on `http://127.0.0.1:8080`, single-model default swap group (10–11 configured models).
- Single-instance behavior via existing `ai.abdelaziz.llama-switcher` LaunchAgent (`KeepAlive: SuccessfulExit = false`) and `~/.local/bin/llama-switcher-menubar`.
- Automated verification must test state transitions, SSE parsing, offline/pause/error/cancel handling against a local HTTP+SSE fixture server without disturbing or loading live models unnecessarily.

## Left to the Builder

- Swift module/file organization inside `/Users/abdelaziz/dev/llama-switcher`, SwiftUI view hierarchy, typography/spacing/glass styling details, short-label formatting rules for menu bar display, and exact SSE reconnect backoff/fallback logic.

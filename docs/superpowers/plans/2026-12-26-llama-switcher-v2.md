# LlamaSwitcher v2 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build and install LlamaSwitcher v2 — a native macOS SwiftUI/AppKit menu-bar popover app in `/Users/abdelaziz/dev/llama-switcher` that talks directly to `llama-swap` v286 via SSE + HTTP and replaces `/Applications/LlamaSwitcher.app` without altering the existing `llama-swap` LaunchAgent or config.

**Architecture:** Split into a pure-Swift core library (`LlamaSwitcherCore`) containing domain models, an incremental SSE parser, a `URLSession`-based HTTP/SSE `GatewayClient`, a `libproc` `llama-server` RSS reader, and a `@MainActor @Observable` `SwitcherStore`; plus a thin macOS executable (`LlamaSwitcher`) hosting a native `NSStatusItem` + `NSPopover` with SwiftUI views. Because Command Line Tools lacks Xcode's `XCTest` bundle, a zero-dependency executable test runner (`LlamaSwitcherTestRunner`) exercises unit tests and a local Python HTTP+SSE fixture server via `swift run LlamaSwitcherTestRunner`.

**Tech Stack:** Swift 6.4 (SwiftPM, `-swift-version 6`, macOS 14+ target), AppKit (`NSStatusItem`, `NSPopover`, `NSVisualEffectView`), SwiftUI (`@Observable`), Darwin `libproc`, Python 3 (test fixture server), `codesign` + `launchctl`.

**Spec:** `/Users/abdelaziz/dev/llama-switcher/docs/superpowers/specs/2026-12-26-llama-switcher-v2-design.md`

## Global Constraints

- Host environment: Apple Silicon macOS 27.3.1, Swift 6.4.4 Command Line Tools (`swiftc` / `swift`), no Xcode.app.
- Zero third-party dependencies, no Electron, no WebKit webviews, no bundled Python runtime.
- Gateway endpoint defaults to `http://127.0.0.1:8080` (`llama-swap` v286); must not modify `ai.abdelaziz.llama-swap` LaunchAgent or `~/.config/llama-swap/config.yaml`.
- Must not modify `/Users/abdelaziz/Documents/Upgrades/llm-stack-update-2026-12-23/` rollback archive.
- Installed bundle path: `/Applications/LlamaSwitcher.app`, `CFBundleIdentifier = ai.abdelaziz.llama-switcher`, `CFBundleShortVersionString = 2.0`, `CFBundleVersion = 2.0`, `LSUIElement = true`, ad-hoc signed with `codesign --verify --strict`.
- Automated tests must run against local HTTP+SSE fixtures and never load a live model on `127.0.0.1:8080`.

## Review Focus

1. **Chunked SSE frames & mid-stream disconnects:** `llama-swap` restarts or reloads config and drops `/api/events` or splits a `data:` line across chunks — `SSELineParser` must buffer partial frames safely and `SwitcherStore` must mark offline, clear stale in-flight entries, and reconnect with capped backoff without leaking duplicate streams. (Pinned in Tasks 2 & 4)
2. **Paused gateway / 503 race:** Clicking a model while inference is paused (locally or from the web UI) must keep load actions disabled when paused and translate any racing HTTP 503 containing `"inference is paused"` into `"Inference paused in llama-swap"` rather than raw `"HTTP 503"`. (Pinned in Tasks 3 & 4)
3. **Slow model load concurrency & popover close/reopen:** Loading a 35B model takes 5–30s; second clicks during load must be ignored, errors/timeouts must clear `pendingOperation`, and the menu-bar icon must keep reflecting loading/ready state while the popover is closed. (Pinned in Task 4)
4. **Missing/disabled telemetry & non-positive tok/s:** When `/api/performance` has `enabled: false` or empty `series`, or `/api/metrics/activity` is empty or has `tokens_per_second <= 0` (e.g. embeddings), formatting must produce `"—"` with no NaN, divide-by-zero, or `-1.0 tok/s`. (Pinned in Tasks 1 & 4)
5. **Accessory-app popover ergonomics & idle CPU:** Clicking outside or pressing Escape dismisses the popover, right-clicking the status item opens quick actions without opening the popover, and performance polling stops while the popover is closed. (Pinned in Tasks 4 & 5)

---

## File Structure

- `Package.swift` — SwiftPM manifest (`LlamaSwitcherCore`, `LlamaSwitcher`, `LlamaSwitcherTestRunner`).
- `Sources/LlamaSwitcherCore/Models.swift` — Wire + domain models, section grouping, short menu-bar label derivation, telemetry formatting, `MenuBarPresentation`.
- `Sources/LlamaSwitcherCore/SSEParser.swift` — Incremental UTF-8/line SSE frame parser, `GatewayEvent` decoder, and `InflightStateReducer`.
- `Sources/LlamaSwitcherCore/ProcessMemory.swift` — `libproc` resident-memory probe for local `llama-server` processes.
- `Sources/LlamaSwitcherCore/GatewayClient.swift` — `GatewayProtocol` + live `URLSession` HTTP & SSE client for `llama-swap` v286.
- `Sources/LlamaSwitcherCore/SwitcherStore.swift` — `@MainActor @Observable` state machine managing SSE lifecycle, popover-aware telemetry polling, mutations, and error recovery.
- `Sources/LlamaSwitcher/StatusBarController.swift` — `NSStatusItem` monochrome SF Symbol rendering, optional short model label, left-click `NSPopover`, right-click quick menu, outside-click monitor.
- `Sources/LlamaSwitcher/StatusCardView.swift` — Top status header card, state dot, Pause/Resume control, active in-flight rows with Cancel button, dismissible error banner.
- `Sources/LlamaSwitcher/TelemetryStripView.swift` — Compact 3-cell Memory / CPU / Last tok/s readout.
- `Sources/LlamaSwitcher/ModelListView.swift` — Grouped Chat / Chat with vision / Embeddings model list, capability pills, one-click load/unload, copy ID/alias actions.
- `Sources/LlamaSwitcher/FooterBarView.swift` — Unload, Open Web UI, Edit Config, Logs, label toggle, and Quit bar.
- `Sources/LlamaSwitcher/PopoverRootView.swift` — Translucent 340pt SwiftUI container composing the four views.
- `Sources/LlamaSwitcher/LlamaSwitcherApp.swift` — `@main` AppKit entry point (`NSApplicationDelegate`, `.accessory` activation policy).
- `Scripts/fixture_server.py` — Local mock `llama-swap` v286 HTTP + SSE server for integration tests.
- `Scripts/build-and-install.sh` — Build, test, bundle, codesign, install `/Applications/LlamaSwitcher.app`, reload LaunchAgent, verify live idle state.
- `Tests/LlamaSwitcherTestRunner/{main,ModelsAndFormattingTests,SSEParserTests,GatewayAndStoreTests}.swift` — Zero-dependency test suite.

---

### Task 1: Package Scaffold, Domain Models & Formatting Helpers

**Files:**
- Create: `/Users/abdelaziz/dev/llama-switcher/Package.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcherCore/Models.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Tests/LlamaSwitcherTestRunner/main.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Tests/LlamaSwitcherTestRunner/ModelsAndFormattingTests.swift`

**Interfaces:**
- Produces in `LlamaSwitcherCore`:
  - `public enum ModelSection: String, CaseIterable, Sendable` (`.chat = "Chat"`, `.vision = "Chat with vision"`, `.embeddings = "Embeddings"`)
  - `public enum ModelRunState: String, Codable, Equatable, Sendable` (`.stopped`, `.starting`, `.ready`, `.stopping`, `.shutdown`, `.unknown`)
  - `public struct ModelCapabilities: Codable, Equatable, Sendable` (`vision: Bool?`, `functionCalling: Bool?`, `embeddings: Bool?`)
  - `public struct ModelInfo: Identifiable, Codable, Equatable, Sendable` (`id`, `name`, `description`, `state`, `unlisted`, `aliases`, `capabilities`, `contextLength`, computed `displayName`, `shortBarLabel`, `section`, `contextBadge`, `capabilityBadges`, `isLoaded`, `isBusy`)
  - `public struct InflightRequest: Identifiable, Codable, Equatable, Sendable` (`id`, `model`, `reqPath`, `timestamp`, `elapsedMs`)
  - `public struct PauseState: Codable, Equatable, Sendable` (`paused: Bool`, `models: [String: Bool]`)
  - `public struct PerformanceSnapshot: Equatable, Sendable` (`enabled: Bool`, `memoryUsedBytes: UInt64?`, `memoryTotalBytes: UInt64?`, `cpuPercent: Double?`, `modelRSSBytes: UInt64?`)
  - `public struct ActivitySample: Equatable, Sendable` (`id: Int`, `model: String`, `tokensPerSecond: Double?`, `promptPerSecond: Double?`, `outputTokens: Int`, `statusCode: Int`, `timestamp: String`)
  - `public enum MenuBarStatus: Equatable, Sendable` (`.connecting`, `.idle`, `.loading(String)`, `.ready(String)`, `.busy(String)`, `.paused`, `.offline(String)`)
  - `public struct MenuBarPresentation: Equatable, Sendable` (`symbolName: String`, `shortTitle: String?`, `tooltip: String`)
  - `public enum Formatters` (`shortBarLabel(name:id:aliases:) -> String`, `contextBadge(tokens:description:) -> String?`, `memorySummary(used:total:) -> String`, `gigabytes(_ bytes: UInt64) -> String`, `cpuSummary(_ percent: Double?) -> String`, `speedSummary(_ tokPerSec: Double?) -> String`, `menuBarPresentation(status:showModelLabel:) -> MenuBarPresentation`)

- [ ] **Step 1: Initialize git repo and write `Package.swift` + minimal test runner harness**

Create git repo in `/Users/abdelaziz/dev/llama-switcher` (with `.gitignore` ignoring `.build/` and `dist/`), `Package.swift` targeting `.macOS(.v14)` with Swift 6 language mode and targets `LlamaSwitcherCore` (library) and `LlamaSwitcherTestRunner` (executable depending on `LlamaSwitcherCore`), plus `Tests/LlamaSwitcherTestRunner/main.swift` providing `expect(_:_:file:line:)` and running registered suites.

- [ ] **Step 2: Write failing tests in `Tests/LlamaSwitcherTestRunner/ModelsAndFormattingTests.swift`**

Pin these exact assertions:
- Section grouping: `embeddings: true` → `.embeddings`; `vision: true` → `.vision`; neither → `.chat`; `embeddings` wins if both true.
- `shortBarLabel`: `"Qwen4 35B-A3B Standard"` → `"Qwen4"`; `"Qwen4 35B-A3B Cloudroom 3-bit"` → `"Qwen4"`; `"Muse Glimmer 1.5 30B"` → `"Glimmer"`; `"Qwen3.5 4B"` → `"Qwen3.5 4B"`; `"Gemma 4 12B QAT"` → `"Gemma 4"`; `"Nomic Embed Text v1.5"` → `"Nomic"`; fallback with no `name` uses `id` truncated to ≤14 chars.
- `contextBadge`: `65536` → `"64K"`; `32768` → `"32K"`; `24576` → `"24K"`; `2048` → `"2K"`; `nil` with description `"…; 32768-token context."` → `"32K"`; `nil` with no description → `nil`.
- Telemetry edge cases (Review Focus #4): `speedSummary(nil)` → `"—"`; `speedSummary(0)` → `"—"`; `speedSummary(-1)` → `"—"`; `speedSummary(14.94)` → `"14.9 tok/s"`; `cpuSummary(nil)` → `"—"`; `cpuSummary(Double.nan)` → `"—"`; `cpuSummary(16.4)` → `"16%"`; `memorySummary(used: nil, total: nil)` → `"—"`; `memorySummary(used: 19_327_352_832, total: 25_769_803_776)` → `"18.0 / 24 GB"`.
- `menuBarPresentation`: `.idle` → `symbolName == "cpu"`, `shortTitle == nil`; `.ready("Qwen4")` with `showModelLabel: true` → `symbolName == "cpu.fill"`, `shortTitle == "Qwen4"`; `.ready("Qwen4")` with `showModelLabel: false` → `shortTitle == nil`; `.paused` → `symbolName == "pause.circle"`; `.offline("llama-swap offline")` → `symbolName == "exclamationmark.triangle"`.

- [ ] **Step 3: Run test runner to verify compile failure (missing `Models.swift`)**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: FAIL (missing types in `LlamaSwitcherCore`).

- [ ] **Step 4: Implement `Sources/LlamaSwitcherCore/Models.swift`**

Implement all types and `Formatters` matching the exact signatures above. Decode `ModelCapabilities` using CodingKey `"function_calling"` and `ModelInfo` using `"context_length"` with safe defaults (`unlisted = false`, `aliases = []`, unknown `state` strings mapping to `.unknown`).

- [ ] **Step 5: Run tests and verify pass**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: `PASS ModelsAndFormattingTests` and exit 0.

- [ ] **Step 6: Commit**

```bash
git -C /Users/abdelaziz/dev/llama-switcher add .gitignore Package.swift docs/ Sources/LlamaSwitcherCore/Models.swift Tests/
git -C /Users/abdelaziz/dev/llama-switcher commit -m "scaffold package, core models, and telemetry formatters"
```

---

### Task 2: Streaming SSE Parser & Inflight Reducer

**Files:**
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcherCore/SSEParser.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Tests/LlamaSwitcherTestRunner/SSEParserTests.swift`
- Modify: `/Users/abdelaziz/dev/llama-switcher/Tests/LlamaSwitcherTestRunner/main.swift`

**Interfaces:**
- Consumes: `ModelInfo`, `PauseState`, `InflightRequest` from `Models.swift`.
- Produces:
  - `public enum InflightDelta: Equatable, Sendable` (`.snapshot([InflightRequest])`, `.upsert(InflightRequest)`, `.remove(String)`)
  - `public enum GatewayEvent: Equatable, Sendable` (`.modelStatus([ModelInfo])`, `.pauseChanged(PauseState)`, `.inflight(InflightDelta)`, `.activity(Int)`, `.ignored(String)`)
  - `public struct SSELineParser: Sendable` with `public init()`, `public mutating func feed(_ chunk: Data) -> [GatewayEvent]`, `public mutating func finish() -> [GatewayEvent]`
  - `public enum InflightReducer` with `public static func apply(_ delta: InflightDelta, to current: [InflightRequest]) -> [InflightRequest]`

- [ ] **Step 1: Write failing tests in `Tests/LlamaSwitcherTestRunner/SSEParserTests.swift`**

Pin these exact cases (covering Review Focus #1):
- Standard `event:message\ndata:{"type":"modelStatus","data":"[...]"}\n\n` produces `.modelStatus` with decoded `ModelInfo` including `aliases`, `capabilities`, `contextLength`, and `state`.
- `pauseChanged` with `{"paused":true,"models":{}}` and minimal `{"paused":false}` both decode to `PauseState`.
- `inflight` with `"operation":"snapshot"` (both with `requests: [...]` and with omitted `requests`), `"operation":"upsert"` with `request`, and `"operation":"remove"` with `id` produce the corresponding `InflightDelta`; `InflightReducer.apply` maintains oldest-first order by timestamp/id, updates existing IDs in place, and deletes on remove.
- `activity` with `{"id":27}` produces `.activity(27)`; unknown type `"uiConfig"` produces `.ignored("uiConfig")`.
- Chunked delivery & CRLF: feeding a `modelStatus` + `pauseChanged` stream split into arbitrary 7-byte chunks with `\r\n` endings yields the exact same events; malformed JSON `data:` lines are skipped without crashing or corrupting subsequent valid events.

- [ ] **Step 2: Register `SSEParserTests` in `main.swift` and run to verify failure**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: FAIL (missing `SSELineParser`).

- [ ] **Step 3: Implement `Sources/LlamaSwitcherCore/SSEParser.swift`**

Buffer incoming bytes until `\n` (trimming trailing `\r`), accumulate `data:` payload lines for each SSE event block separated by an empty line, decode the outer `{ "type": String, "data": String }` envelope, and decode the inner stringified JSON into `GatewayEvent`.

- [ ] **Step 4: Run tests and verify pass**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: `PASS SSEParserTests` and exit 0.

- [ ] **Step 5: Commit**

```bash
git -C /Users/abdelaziz/dev/llama-switcher add Sources/LlamaSwitcherCore/SSEParser.swift Tests/LlamaSwitcherTestRunner/SSEParserTests.swift Tests/LlamaSwitcherTestRunner/main.swift
git -C /Users/abdelaziz/dev/llama-switcher commit -m "add streaming SSE parser and inflight reducer"
```

---

### Task 3: Gateway HTTP/SSE Client & `llama-server` Memory Probe

**Files:**
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcherCore/ProcessMemory.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcherCore/GatewayClient.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Scripts/fixture_server.py`
- Create: `/Users/abdelaziz/dev/llama-switcher/Tests/LlamaSwitcherTestRunner/GatewayAndStoreTests.swift`
- Modify: `/Users/abdelaziz/dev/llama-switcher/Tests/LlamaSwitcherTestRunner/main.swift`

**Interfaces:**
- Consumes: `ModelInfo`, `PerformanceSnapshot`, `ActivitySample`, `GatewayEvent`, `SSELineParser` from Tasks 1–2.
- Produces:
  - `public enum GatewayError: Error, LocalizedError, Equatable, Sendable` (`.offline`, `.paused`, `.timedOut`, `.httpStatus(Int, String?)`, `.invalidResponse(String)`)
  - `public protocol ProcessMemoryReading: Sendable` with `func llamaServerRSSBytes() -> UInt64?`
  - `public struct DarwinProcessMemoryReader: ProcessMemoryReading` (reads total resident memory across running `llama-server` processes via `Darwin.proc_listallpids` + `proc_pidpath` + `proc_pidinfo(PROC_PIDTASKINFO)`, returning `nil` when none are running)
  - `public protocol GatewayProtocol: Sendable`:
    - `var baseURL: URL { get }`
    - `func eventStream() -> AsyncThrowingStream<GatewayEvent, Error>`
    - `func fetchPerformance() async throws -> PerformanceSnapshot`
    - `func fetchLatestActivity() async throws -> ActivitySample?`
    - `func loadModel(_ id: String) async throws`
    - `func unloadModel(_ id: String) async throws`
    - `func unloadAll() async throws`
    - `func pauseInference() async throws`
    - `func resumeInference() async throws`
    - `func cancelInflight(_ id: String) async throws`
  - `public final class GatewayClient: GatewayProtocol, Sendable` (`init(baseURL: URL = URL(string: "http://127.0.0.1:8080")!, session: URLSession = ...)`)

- [ ] **Step 1: Write `Scripts/fixture_server.py` and failing client tests in `GatewayAndStoreTests.swift`**

Build `Scripts/fixture_server.py` (stdlib `ThreadingHTTPServer`, ephemeral/specified port) simulating `llama-swap` v286:
- `GET /api/events`: real SSE stream pushing initial `modelStatus` (matching all 3 sections + capabilities + aliases + context_length), `pauseChanged`, and `inflight` snapshot, and pushing live SSE updates whenever models load/unload, pause/resume, or inflight requests start/cancel.
- `GET /upstream/{id}/health`: loads `{id}` (unloading previous model, single-slot swap); returns HTTP 503 `{"message":"all inference is paused"}` when paused (or for test ID `paused-test`); returns `{"status":"loading"}` for `bad-health-test`; returns `{"status":"ok"}` otherwise.
- `POST /api/models/unload/{id}` and `POST /api/models/unload`: unloads target/all (returns 409 for `stuck-unload-test`).
- `POST /api/models/pause` and `POST /api/models/resume`: toggles pause state, unloads running model on pause, broadcasts `pauseChanged` + `modelStatus`.
- `POST /api/inflight/{id}/cancel` plus test control routes `/__test/inflight/start`, `/__test/activity`, `/__test/perf_disabled`, `/__test/drop_sse`.
- `GET /api/performance` and `GET /api/metrics/activity`.

Add failing tests in `GatewayAndStoreTests.swift` asserting:
- `GatewayClient.eventStream()` receives initial `modelStatus`, `pauseChanged`, `inflight`.
- `fetchPerformance()` parses `mem.used`, `mem.total`, averages `cpu:*` `cpu.util`, and handles `enabled: false` gracefully.
- `fetchLatestActivity()` parses `tokens_per_second`, `prompt_per_second`, `model`, and handles empty `data: []` returning `nil`.
- `loadModel`, `unloadModel`, `pauseInference`, `resumeInference`, `cancelInflight`, HTTP 503 `"inference is paused"` → `GatewayError.paused` (Review Focus #2), invalid health status → `GatewayError.invalidResponse`, and connection refused → `GatewayError.offline`.
- `DarwinProcessMemoryReader().llamaServerRSSBytes()` executes cleanly without crashing or requiring elevated privileges.

- [ ] **Step 2: Register tests and verify failure**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: FAIL (missing `GatewayClient`, `ProcessMemory`).

- [ ] **Step 3: Implement `Sources/LlamaSwitcherCore/ProcessMemory.swift` and `Sources/LlamaSwitcherCore/GatewayClient.swift`**

In `GatewayClient`, use an ephemeral `URLSession` with `User-Agent: LlamaSwitcher`, `timeoutIntervalForRequest = 10` for quick API calls, `120` for `/upstream/{id}/health`, and `URLSession.bytes(for:)` with an unlimited stream timeout for `/api/events` feeding `SSELineParser` into `AsyncThrowingStream`. Map `URLError.cannotConnectToHost` / `.networkConnectionLost` to `.offline`, `.timedOut` to `.timedOut`, and HTTP 503 containing `"inference is paused"` to `.paused`.

- [ ] **Step 4: Run tests against `Scripts/fixture_server.py` and verify pass**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: `PASS GatewayClientTests` and exit 0.

- [ ] **Step 5: Commit**

```bash
git -C /Users/abdelaziz/dev/llama-switcher add Sources/LlamaSwitcherCore/ProcessMemory.swift Sources/LlamaSwitcherCore/GatewayClient.swift Scripts/fixture_server.py Tests/LlamaSwitcherTestRunner/GatewayAndStoreTests.swift Tests/LlamaSwitcherTestRunner/main.swift
git -C /Users/abdelaziz/dev/llama-switcher commit -m "add llama-swap v286 HTTP/SSE gateway client and memory probe"
```

---

### Task 4: Reactive `SwitcherStore` State Machine

**Files:**
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcherCore/SwitcherStore.swift`
- Modify: `/Users/abdelaziz/dev/llama-switcher/Tests/LlamaSwitcherTestRunner/GatewayAndStoreTests.swift`

**Interfaces:**
- Consumes: `Models.swift`, `SSEParser.swift`, `GatewayProtocol`, `ProcessMemoryReading`.
- Produces:
  - `@MainActor @Observable public final class SwitcherStore`:
    - Published state: `models: [ModelInfo]`, `inflight: [InflightRequest]`, `pauseState: PauseState`, `performance: PerformanceSnapshot`, `latestActivity: ActivitySample?`, `connectionState: ConnectionState` (`.connecting`, `.connected`, `.offline(String)`), `pendingOperation: String?`, `errorMessage: String?`, `copiedFeedback: String?`, `showMenuBarLabel: Bool`
    - Computed properties: `activeModel: ModelInfo?`, `loadedModels: [ModelInfo]`, `groupedModels: [(section: ModelSection, models: [ModelInfo])]`, `canMutateModels: Bool`, `menuBarStatus: MenuBarStatus`, `menuBarPresentation: MenuBarPresentation`
    - Lifecycle & actions:
      - `init(gateway: GatewayProtocol, memoryReader: ProcessMemoryReading = DarwinProcessMemoryReader(), defaults: UserDefaults = .standard, telemetryInterval: Duration = .seconds(2), reconnectBaseDelay: Duration = .milliseconds(250))`
      - `func start()` / `func stop()`
      - `func setPopoverVisible(_ visible: Bool)` (immediately refreshes telemetry on open; stops periodic performance polling on close — Review Focus #5)
      - `func loadModel(_ id: String)`
      - `func unloadModel(_ id: String)`
      - `func unloadActive()`
      - `func togglePause()`
      - `func cancelInflight(_ id: String)`
      - `func retryConnection()`
      - `func dismissError()`
      - `func recordCopied(_ label: String)` (sets `copiedFeedback` briefly and clears after 1.5s)
      - `func toggleMenuBarLabel()`

- [ ] **Step 1: Add failing `SwitcherStore` state machine tests to `GatewayAndStoreTests.swift`**

Test against `Scripts/fixture_server.py` (with fast reconnect/telemetry intervals in tests) pinning:
- Initial connect populates `models` grouped into `[.chat, .vision, .embeddings]`, omits `unlisted == true` models unless running, fetches initial `latestActivity` and `performance`, and sets `menuBarStatus == .idle`.
- `loadModel` sets `pendingOperation`, blocks a second concurrent `loadModel` click (Review Focus #3), updates `activeModel` and `menuBarStatus == .ready(...)` via SSE push, and clears `pendingOperation`.
- `togglePause()` pauses inference, unloads active model, disables `canMutateModels` (Review Focus #2), sets `menuBarStatus == .paused`; calling `togglePause()` again resumes and re-enables `canMutateModels`.
- Active in-flight request pushed over SSE appears in `store.inflight`, sets `menuBarStatus == .busy(...)`, and `cancelInflight(id)` cancels it and clears `store.inflight`.
- Dropping SSE via `/__test/drop_sse` transitions to `.offline`, clears stale `inflight`, and automatically reconnects back to `.connected` without duplicate streams (Review Focus #1).
- `setPopoverVisible(false)` halts periodic `/api/performance` calls; `setPopoverVisible(true)` resumes them immediately (Review Focus #5).
- Performance disabled (`/__test/perf_disabled`) sets `performance.enabled == false` without errors (Review Focus #4).
- Failed unload (409) sets `errorMessage` while keeping `activeModel` intact; `dismissError()` clears it.

- [ ] **Step 2: Run test runner to verify failure**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: FAIL (missing `SwitcherStore`).

- [ ] **Step 3: Implement `Sources/LlamaSwitcherCore/SwitcherStore.swift`**

Implement SSE reconnect loop (exponential backoff from `reconnectBaseDelay` capped at `5s`, reset on healthy stream), event dispatch to `InflightReducer` + activity refresh on `.activity`, popover-gated telemetry loop merging `ProcessMemoryReading`, single-flight mutation guard (`pendingOperation`), `UserDefaults` persistence for `showMenuBarLabel` (default `true`), and clean `Task` cancellation on `stop()`.

- [ ] **Step 4: Run full test suite and verify pass**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: All unit + fixture integration suites PASS, exit 0.

- [ ] **Step 5: Commit**

```bash
git -C /Users/abdelaziz/dev/llama-switcher add Sources/LlamaSwitcherCore/SwitcherStore.swift Tests/LlamaSwitcherTestRunner/GatewayAndStoreTests.swift
git -C /Users/abdelaziz/dev/llama-switcher commit -m "add reactive SwitcherStore with SSE reconnect and telemetry lifecycle"
```

---

### Task 5: Native macOS Menu-Bar Controller & SwiftUI Popover UI

**Files:**
- Modify: `/Users/abdelaziz/dev/llama-switcher/Package.swift` (add executable target `LlamaSwitcher` depending on `LlamaSwitcherCore`)
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcher/StatusCardView.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcher/TelemetryStripView.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcher/ModelListView.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcher/FooterBarView.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcher/PopoverRootView.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcher/StatusBarController.swift`
- Create: `/Users/abdelaziz/dev/llama-switcher/Sources/LlamaSwitcher/LlamaSwitcherApp.swift`

**Interfaces:**
- Consumes: `SwitcherStore`, `ModelInfo`, `ModelSection`, `InflightRequest`, `Formatters`, `MenuBarPresentation` from `LlamaSwitcherCore`.
- Produces: Executable `LlamaSwitcher` (native macOS accessory menu-bar app).

- [ ] **Step 1: Add `LlamaSwitcher` executable target to `Package.swift` and implement the four SwiftUI view components**

Craft native macOS visual polish (translucent `NSVisualEffectView` / `.ultraThinMaterial` surfaces, hairline borders, `11–13pt` SF Pro + monospaced digits `.monospacedDigit()`, crisp SF Symbols, generous breathing room, zero emoji):
- `StatusCardView`: Active model friendly name (or `"Idle · 0 GB in use"`, `"Paused"`, `"Offline"`, `"Connecting…"`), state dot (green/amber/orange/red/gray), compact **Pause / Resume** pill button, inline active in-flight request row(s) with model + live elapsed seconds + **Cancel** button, and dismissible error strip with **Retry** when `errorMessage != nil` or offline.
- `TelemetryStripView`: 3 subtle equal-width cards: **Memory** (`18.0 / 24 GB`, sublabel `Model 11.2 GB` when `modelRSSBytes != nil` else `0 GB model`), **CPU** (`16%`), and **Last Speed** (`14.9 tok/s`, sublabel showing last model short label or `"No runs yet"`).
- `ModelListView`: Scrollable list (`maxHeight: 340`) grouped under crisp uppercase tracking section headers (`Chat`, `Chat with vision`, `Embeddings`). Each row shows: status dot/spinner, friendly name + subtle capability pills (`Vision`, `Tools`, context badge like `64K`), click to load/switch (or inline `Unload` pill on the active row), hover copy-ID button (`doc.on.doc` → brief green checkmark `"Copied"`), and native `.contextMenu` with **Copy Model ID**, **Copy OpenCode ID (`local-gateway/<id>`)**, **Copy Alias** (when aliases exist), and **Load / Unload**.
- `FooterBarView`: Compact bottom bar with **Unload** (when loaded), **Web UI** (`http://127.0.0.1:8080/ui/#/models`), **Config** (`~/.config/llama-swap/config.yaml`), **Logs** (`~/.local/state/llama-swap/llama-swap.log`), and **Quit** (`⌘Q`), plus a subtle toast pill when `store.copiedFeedback != nil`.
- `PopoverRootView`: 348pt-wide root container with `VStack(spacing: 10)` and subtle dividers.

- [ ] **Step 2: Implement `StatusBarController.swift` and `LlamaSwitcherApp.swift`**

In `StatusBarController`:
- Create `NSStatusBar.system.statusItem(withLength: .variableLength)` with monochrome template SF Symbol (`NSImage(systemSymbolName:accessibilityDescription:)` + `isTemplate = true`, `pointSize: 14, weight: .medium`) and optional compact title (`store.menuBarPresentation.shortTitle`) with `NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)`.
- Observe `store` changes via `withObservationTracking` loop on `@MainActor` so the status item updates immediately whenever SSE/state changes, even while the popover is closed.
- Handle left-click to toggle a transient `NSPopover` (`.transient` behavior + global/local mouse-down outside monitor + Escape key handling) hosting `PopoverRootView`, calling `store.setPopoverVisible(true/false)` via `NSPopoverDelegate`.
- Handle right-click (`button.sendAction(on: [.leftMouseUp, .rightMouseUp])`) to show a native quick `NSMenu` with: `Pause / Resume Inference`, `Unload Active Model`, `Show Model Name in Menu Bar` (checkmark toggle), `Open llama-swap Web UI`, `Quit LlamaSwitcher` (Review Focus #5).
- In `LlamaSwitcherApp.swift`: `@main` `NSApplicationDelegate` calling `NSApp.setActivationPolicy(.accessory)`, starting `SwitcherStore`, installing `StatusBarController`, and stopping cleanly in `applicationWillTerminate`.

- [ ] **Step 3: Build both debug and release targets with zero warnings**

Run: `swift build --package-path /Users/abdelaziz/dev/llama-switcher -c release -Xswiftc -warnings-as-errors`
Expected: Build completes cleanly with 0 errors and 0 warnings.

- [ ] **Step 4: Re-run full test suite to confirm no regressions**

Run: `swift run --package-path /Users/abdelaziz/dev/llama-switcher LlamaSwitcherTestRunner`
Expected: All tests PASS, exit 0.

- [ ] **Step 5: Commit**

```bash
git -C /Users/abdelaziz/dev/llama-switcher add Package.swift Sources/LlamaSwitcher/
git -C /Users/abdelaziz/dev/llama-switcher commit -m "build native SwiftUI popover and monochrome menu bar controller"
```

---

### Task 6: App Bundle, Atomic Install, LaunchAgent Reload & Live Verification

**Files:**
- Create: `/Users/abdelaziz/dev/llama-switcher/Scripts/build-and-install.sh`

**Interfaces:**
- Consumes: Release binary `.build/release/LlamaSwitcher` and `LlamaSwitcherTestRunner`.
- Produces: Signed `/Applications/LlamaSwitcher.app` (version `2.0`, `ai.abdelaziz.llama-switcher`, executable `llama-switcher` to match `ai.abdelaziz.llama-switcher.plist`), running under LaunchAgent `ai.abdelaziz.llama-switcher`.

- [ ] **Step 1: Write `Scripts/build-and-install.sh`**

Script performs in strict order (`set -euo pipefail`):
1. Runs `swift run LlamaSwitcherTestRunner` (aborts if any test fails).
2. Builds `swift build -c release -Xswiftc -warnings-as-errors`.
3. Assembles `dist/LlamaSwitcher.app/Contents/{MacOS,Resources}` with `Info.plist` (`CFBundleExecutable = llama-switcher`, `CFBundleIdentifier = ai.abdelaziz.llama-switcher`, `CFBundleName = LlamaSwitcher`, `CFBundleShortVersionString = 2.0`, `CFBundleVersion = 2.0`, `LSUIElement = true`, `NSHighResolutionCapable = true`), validates with `plutil -lint`, copies binary to `Contents/MacOS/llama-switcher`, ad-hoc signs (`codesign --force --sign -`), and verifies (`codesign --verify --strict --verbose=2`).
4. When passed `--install`: backs up current `/Applications/LlamaSwitcher.app` to `dist/LlamaSwitcher-v1.1-backup.app` (if not already backed up), replaces `/Applications/LlamaSwitcher.app`, restarts LaunchAgent via `launchctl kickstart -k "gui/$(id -u)/ai.abdelaziz.llama-switcher"`, waits up to 5s confirming process is running and `switcher.err` has no crash/error, and verifies `http://127.0.0.1:8080/running` stayed idle (`{"running":[]}`).

- [ ] **Step 2: Run build-only dry run first**

Run: `bash /Users/abdelaziz/dev/llama-switcher/Scripts/build-and-install.sh`
Expected: Tests PASS, release build succeeds, `dist/LlamaSwitcher.app` passes `plutil -lint` and `codesign --verify --strict`.

- [ ] **Step 3: Install and reload LaunchAgent, then verify live runtime**

Run: `bash /Users/abdelaziz/dev/llama-switcher/Scripts/build-and-install.sh --install`
Expected: `/Applications/LlamaSwitcher.app` updated to v2.0, `ai.abdelaziz.llama-switcher` running cleanly (`ps aux | grep llama-switcher`), `llama-swap` untouched and idle, and zero errors in `~/.local/state/llama-swap/switcher.err`.

- [ ] **Step 4: Commit**

```bash
git -C /Users/abdelaziz/dev/llama-switcher add Scripts/build-and-install.sh
git -C /Users/abdelaziz/dev/llama-switcher commit -m "add build, sign, install, and LaunchAgent verification script"
```

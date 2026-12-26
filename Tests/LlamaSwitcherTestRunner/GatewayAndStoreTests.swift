import Foundation
import LlamaSwitcherCore

final class FixtureHarness: @unchecked Sendable {
    let process: Process
    let baseURL: URL

    init() throws {
        let scriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Scripts/fixture_server.py")

        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", scriptURL.path, "0"]
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        self.process = proc

        let handle = pipe.fileHandleForReading
        var lineData = Data()
        while true {
            let chunk = handle.readData(ofLength: 1)
            if chunk.isEmpty { break }
            if chunk[0] == 0x0A { break }
            lineData.append(chunk)
        }
        let line = String(decoding: lineData, as: UTF8.self)
        guard line.hasPrefix("READY "), let port = Int(line.dropFirst(6)) else {
            proc.terminate()
            throw TestFailure(message: "fixture_server failed to start: '\(line)'")
        }
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
    }

    func post(_ path: String, body: [String: Any] = [:]) async throws {
        var req = URLRequest(url: baseURL.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw TestFailure(message: "fixture POST \(path) failed")
        }
    }

    func counters() async throws -> [String: Int] {
        let (data, _) = try await URLSession.shared.data(from: baseURL.appending(path: "__test/counters"))
        return try JSONDecoder().decode([String: Int].self, from: data)
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }
}

func runGatewayClientTests() async throws {
    let harness = try FixtureHarness()
    defer { harness.stop() }

    let client = GatewayClient(baseURL: harness.baseURL)

    // 1. SSE initial events
    let streamTask = Task<[GatewayEvent], Error> {
        var events: [GatewayEvent] = []
        for try await event in client.eventStream() {
            events.append(event)
            if events.count >= 3 { break }
        }
        return events
    }
    let received = try await streamTask.value
    try expectEqual(received.count, 3, "initial SSE snapshot events")
    guard case .modelStatus(let models) = received[0] else {
        throw TestFailure(message: "expected modelStatus first, got \(received[0])")
    }
    try expect(models.contains { $0.id == "qwen4-35b-a3b" }, "qwen4 present in SSE modelStatus")
    try expectEqual(received[1], .pauseChanged(PauseState(paused: false)))
    try expectEqual(received[2], .inflight(.snapshot([])))

    // 2. fetchPerformance (enabled + disabled)
    let perf = try await client.fetchPerformance()
    try expect(perf.enabled, "performance enabled")
    try expectEqual(perf.memoryUsedBytes, 19_327_352_832)
    try expectEqual(perf.memoryTotalBytes, 25_769_803_776)
    try expectEqual(perf.cpuPercent, 16.0)

    try await harness.post("__test/perf_disabled", body: ["disabled": true])
    let perfOff = try await client.fetchPerformance()
    try expect(!perfOff.enabled, "performance disabled")
    try await harness.post("__test/perf_disabled", body: ["disabled": false])

    // 3. fetchLatestActivity (populated + empty)
    let act = try await client.fetchLatestActivity()
    try expectEqual(act?.id, 26)
    try expectEqual(act?.model, "qwen4-35b-a3b")
    try expectEqual(act?.tokensPerSecond, 18.4)

    try await harness.post("__test/activity", body: ["clear": true])
    let emptyAct = try await client.fetchLatestActivity()
    try expectEqual(emptyAct, nil, "empty activity returns nil")

    // 4. load, unload, pause, resume, cancelInflight, error mappings
    try await client.loadModel("qwen4-35b-a3b")
    try await client.unloadModel("qwen4-35b-a3b")
    try await client.pauseInference()

    do {
        try await client.loadModel("qwen4-35b-a3b")
        throw TestFailure(message: "expected .paused error on 503")
    } catch let err as GatewayError {
        try expectEqual(err, .paused, "503 inference is paused maps to .paused")
    }

    try await client.resumeInference()

    do {
        try await client.loadModel("bad-health-test")
        throw TestFailure(message: "expected .invalidResponse for non-ok health")
    } catch let err as GatewayError {
        guard case .invalidResponse = err else {
            throw TestFailure(message: "expected .invalidResponse, got \(err)")
        }
    }

    try await harness.post("__test/inflight/start", body: ["id": "77", "model": "qwen4-35b-a3b"])
    try await client.cancelInflight("77")

    // 5. Offline error mapping
    let offlineClient = GatewayClient(baseURL: URL(string: "http://127.0.0.1:1")!)
    do {
        _ = try await offlineClient.fetchPerformance()
        throw TestFailure(message: "expected .offline error")
    } catch let err as GatewayError {
        try expectEqual(err, .offline, "connection refused maps to .offline")
    }

    // 6. DarwinProcessMemoryReader runs safely
    let rss = DarwinProcessMemoryReader().llamaServerRSSBytes()
    if let rss {
        try expect(rss > 0, "positive RSS when llama-server running")
    }
}

private struct StubMemoryReader: ProcessMemoryReading {
    let bytes: UInt64?
    func llamaServerRSSBytes() -> UInt64? { bytes }
}

@MainActor
private func waitUntil(
    timeout: TimeInterval = 5,
    _ description: String,
    _ predicate: @MainActor () -> Bool
) async throws {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !predicate() && Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try expect(predicate(), "Timed out waiting for: \(description)")
}

@MainActor
func runSwitcherStoreTests() async throws {
    let harness = try FixtureHarness()
    defer { harness.stop() }

    let suiteName = "ai.abdelaziz.llama-switcher.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let client = GatewayClient(baseURL: harness.baseURL)
    let store = SwitcherStore(
        gateway: client,
        memoryReader: StubMemoryReader(bytes: 12_884_901_888),
        defaults: defaults,
        telemetryInterval: .milliseconds(80),
        reconnectBaseDelay: .milliseconds(60)
    )
    defer { store.stop() }

    // 1. Initial connect, grouping, unlisted filtering, telemetry & idle state
    store.start()
    try await waitUntil("initial connected state") {
        store.connectionState == .connected && !store.models.isEmpty
    }
    try expectEqual(store.groupedModels.map(\.section), [.chat, .vision, .embeddings], "three sections")
    let visibleIDs = store.groupedModels.flatMap(\.models).map(\.id)
    try expect(!visibleIDs.contains("hidden-model"), "unlisted model filtered out")
    try expectEqual(store.menuBarStatus, .idle, "initial status is idle")

    store.setPopoverVisible(true)
    try await waitUntil("initial telemetry loaded") {
        store.performance.enabled && store.latestActivity?.id == 26
    }
    try expectEqual(store.performance.modelRSSBytes, 12_884_901_888, "model RSS merged into performance")

    // 2. Popover visibility gates periodic performance polling (Review Focus #5)
    store.setPopoverVisible(false)
    try await Task.sleep(for: .milliseconds(50))
    let countClosedStart = (try await harness.counters())["perf_calls"] ?? 0
    try await Task.sleep(for: .milliseconds(240))
    let countClosedEnd = (try await harness.counters())["perf_calls"] ?? 0
    try expectEqual(countClosedEnd, countClosedStart, "no performance polling while popover closed")

    store.setPopoverVisible(true)
    try await Task.sleep(for: .milliseconds(220))
    let countOpenEnd = (try await harness.counters())["perf_calls"] ?? 0
    try expect(countOpenEnd > countClosedEnd, "performance polling resumes when popover visible")

    // 3. Slow load blocks concurrent click and updates menuBarStatus even if popover closes (Review Focus #3)
    try await harness.post("__test/load_delay", body: ["seconds": 0.25])
    store.loadModel("qwen4-35b-a3b")
    try expect(store.pendingOperation != nil, "pendingOperation set immediately")
    try expect(!store.canMutateModels, "cannot mutate while loading")
    // Second concurrent click must be ignored
    store.loadModel("nomic-embed-text")
    store.setPopoverVisible(false)

    try await waitUntil("qwen4-35b-a3b ready via SSE") {
        store.activeModel?.id == "qwen4-35b-a3b" && store.pendingOperation == nil
    }
    try expectEqual(store.menuBarStatus, .ready("Qwen4"), "menuBarStatus updates while popover closed")
    try await harness.post("__test/load_delay", body: ["seconds": 0.0])

    // 4. Active in-flight request pushed over SSE + cancelInflight
    try await harness.post("__test/inflight/start", body: ["id": "88", "model": "qwen4-35b-a3b"])
    try await waitUntil("inflight request visible") {
        store.inflight.count == 1 && store.inflight[0].id == "88"
    }
    try expectEqual(store.menuBarStatus, .busy("Qwen4"), "busy menuBarStatus when inflight active")
    store.cancelInflight("88")
    try await waitUntil("inflight cancelled") {
        store.inflight.isEmpty
    }
    try expectEqual(store.menuBarStatus, .ready("Qwen4"), "returns to ready after cancel")

    // 5. Activity SSE event refreshes latestActivity automatically
    try await harness.post("__test/activity", body: ["id": 101, "model": "qwen4-35b-a3b", "tokens_per_second": 24.7])
    try await waitUntil("activity refreshed on SSE event") {
        store.latestActivity?.id == 101
    }
    try expectEqual(store.latestActivity?.tokensPerSecond, 24.7)

    // 6. Pause / Resume unloads active model and locks mutations (Review Focus #2)
    store.togglePause()
    try await waitUntil("paused state applied") {
        store.pauseState.paused && store.activeModel == nil && store.pendingOperation == nil
    }
    try expect(!store.canMutateModels, "model mutations disabled while paused")
    try expectEqual(store.menuBarStatus, .paused, "menuBarStatus paused")

    store.togglePause()
    try await waitUntil("resumed state applied") {
        !store.pauseState.paused && store.pendingOperation == nil
    }
    try expect(store.canMutateModels, "model mutations re-enabled after resume")

    // 7. SSE drop clears stale inflight and reconnects cleanly without duplicate streams (Review Focus #1)
    try await harness.post("__test/inflight/start", body: ["id": "91", "model": "qwen4-35b-a3b"])
    try await waitUntil("inflight before drop") { store.inflight.count == 1 }
    let sseCountBefore = (try await harness.counters())["sse_connections"] ?? 0
    try await harness.post("__test/drop_sse")
    try await waitUntil("reconnected after SSE drop") {
        store.connectionState == .connected
    }
    try await Task.sleep(for: .milliseconds(150))
    let countersAfterDrop = try await harness.counters()
    try expect((countersAfterDrop["sse_connections"] ?? 0) > sseCountBefore, "reconnected to SSE")
    try expectEqual(countersAfterDrop["active_sse"], 1, "exactly one active SSE stream (no duplicates)")
    // Clean up inflight 91 on server
    try await client.cancelInflight("91")
    try await waitUntil("inflight 91 cleared") { store.inflight.isEmpty }

    // 8. Performance disabled handled cleanly (Review Focus #4)
    try await harness.post("__test/perf_disabled", body: ["disabled": true])
    store.setPopoverVisible(true)
    try await waitUntil("perf disabled reflected") {
        !store.performance.enabled
    }
    try expectEqual(store.errorMessage, nil, "perf disabled does not raise error")

    // 9. Failed unload (409) surfaces error without falsely unloading, dismissError clears
    store.loadModel("stuck-unload-test")
    try await waitUntil("stuck-unload-test ready") {
        store.activeModel?.id == "stuck-unload-test" && store.pendingOperation == nil
    }
    store.unloadModel("stuck-unload-test")
    try await waitUntil("unload error surfaced") {
        store.errorMessage != nil && store.pendingOperation == nil
    }
    try expectEqual(store.activeModel?.id, "stuck-unload-test", "activeModel remains loaded after 409")
    store.dismissError()
    try expectEqual(store.errorMessage, nil, "dismissError clears errorMessage")

    // 10. Menu bar label toggle persists to UserDefaults
    try expectEqual(store.showMenuBarLabel, true, "default showMenuBarLabel is true")
    store.toggleMenuBarLabel()
    try expectEqual(store.showMenuBarLabel, false)
    try expectEqual(defaults.bool(forKey: "showMenuBarLabel"), false)
}

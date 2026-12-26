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

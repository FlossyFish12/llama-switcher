import Foundation
import LlamaSwitcherCore

private func makeSSEFrame(type: String, innerJSON: String, lineEnding: String = "\n") throws -> String {
    let escaped = try JSONEncoder().encode(innerJSON)
    let quotedInner = String(decoding: escaped, as: UTF8.self)
    return "event:message\(lineEnding)data:{\"type\":\"\(type)\",\"data\":\(quotedInner)}\(lineEnding)\(lineEnding)"
}

func runSSEParserTests() async throws {
    // 1. modelStatus decoding
    let modelPayload = #"[{"id":"qwen4-35b-a3b","name":"Qwen4 35B-A3B Standard","description":"","state":"ready","unlisted":false,"aliases":["qwen4-standard"],"capabilities":{"function_calling":true,"vision":true},"context_length":65536}]"#
    let modelFrame = try makeSSEFrame(type: "modelStatus", innerJSON: modelPayload)
    var parser = SSELineParser()
    let modelEvents = parser.feed(Data(modelFrame.utf8))
    try expectEqual(modelEvents.count, 1, "single modelStatus event")
    guard case .modelStatus(let models) = modelEvents[0] else {
        throw TestFailure(message: "expected .modelStatus, got \(modelEvents[0])")
    }
    try expectEqual(models.count, 1)
    try expectEqual(models[0].id, "qwen4-35b-a3b")
    try expectEqual(models[0].state, .ready)
    try expectEqual(models[0].aliases, ["qwen4-standard"])
    try expectEqual(models[0].capabilities?.vision, true)
    try expectEqual(models[0].capabilities?.functionCalling, true)
    try expectEqual(models[0].contextLength, 65536)

    // 2. pauseChanged (full & minimal)
    let pauseFull = try makeSSEFrame(type: "pauseChanged", innerJSON: #"{"paused":true,"models":{"qwen4-35b-a3b":true}}"#)
    let pauseMin = try makeSSEFrame(type: "pauseChanged", innerJSON: #"{"paused":false}"#)
    let pauseEvents = parser.feed(Data((pauseFull + pauseMin).utf8))
    try expectEqual(pauseEvents, [
        .pauseChanged(PauseState(paused: true, models: ["qwen4-35b-a3b": true])),
        .pauseChanged(PauseState(paused: false, models: [:]))
    ])

    // 3. inflight snapshot (with & without requests), upsert, remove + InflightReducer
    let snapEmpty = try makeSSEFrame(type: "inflight", innerJSON: #"{"operation":"snapshot"}"#)
    let snapOne = try makeSSEFrame(type: "inflight", innerJSON: #"{"operation":"snapshot","requests":[{"id":"10","model":"qwen4-35b-a3b","req_path":"/v1/chat/completions","timestamp":"2026-12-26T00:01:00Z","elapsed_ms":500}]}"#)
    let upsertEarlier = try makeSSEFrame(type: "inflight", innerJSON: #"{"operation":"upsert","request":{"id":"9","model":"qwen35-4b","req_path":"/v1/chat/completions","timestamp":"2026-12-26T00:00:50Z","elapsed_ms":1200}}"#)
    let upsertUpdate = try makeSSEFrame(type: "inflight", innerJSON: #"{"operation":"upsert","request":{"id":"10","model":"qwen4-35b-a3b","req_path":"/v1/chat/completions","timestamp":"2026-12-26T00:01:00Z","elapsed_ms":2500}}"#)
    let removeOld = try makeSSEFrame(type: "inflight", innerJSON: #"{"operation":"remove","id":"9"}"#)

    let inflightEvents = parser.feed(Data((snapEmpty + snapOne + upsertEarlier + upsertUpdate + removeOld).utf8))
    try expectEqual(inflightEvents.count, 5)

    var state: [InflightRequest] = []
    for event in inflightEvents {
        if case .inflight(let delta) = event {
            state = InflightReducer.apply(delta, to: state)
        }
    }
    try expectEqual(state.count, 1)
    try expectEqual(state[0].id, "10")
    try expectEqual(state[0].elapsedMs, 2500)

    // Verify oldest-first sorting on upsert
    let ordered = InflightReducer.apply(
        .upsert(InflightRequest(id: "2", model: "a", timestamp: "2026-12-26T00:00:01Z", elapsedMs: 100)),
        to: [InflightRequest(id: "10", model: "b", timestamp: "2026-12-26T00:00:05Z", elapsedMs: 50)]
    )
    try expectEqual(ordered.map(\.id), ["2", "10"], "oldest-first order")

    // 4. activity & ignored
    let actFrame = try makeSSEFrame(type: "activity", innerJSON: #"{"id":27}"#)
    let uiFrame = try makeSSEFrame(type: "uiConfig", innerJSON: #"{"helpagent":{"disable":false}}"#)
    let miscEvents = parser.feed(Data((actFrame + uiFrame).utf8))
    try expectEqual(miscEvents, [.activity(27), .ignored("uiConfig")])

    // 5. Chunked delivery (7-byte chunks) + CRLF + malformed JSON resilience (Review Focus #1)
    let badFrame = "event:message\r\ndata:{not-valid-json\r\n\r\n"
    let combined = try makeSSEFrame(type: "modelStatus", innerJSON: modelPayload, lineEnding: "\r\n")
        + badFrame
        + makeSSEFrame(type: "pauseChanged", innerJSON: #"{"paused":true}"#, lineEnding: "\r\n")
    let rawBytes = Data(combined.utf8)
    var chunkParser = SSELineParser()
    var collected: [GatewayEvent] = []
    var offset = 0
    while offset < rawBytes.count {
        let end = min(offset + 7, rawBytes.count)
        collected.append(contentsOf: chunkParser.feed(rawBytes.subdata(in: offset..<end)))
        offset = end
    }
    collected.append(contentsOf: chunkParser.finish())
    try expectEqual(collected.count, 2, "bad JSON skipped without corrupting stream")
    if case .modelStatus(let list) = collected[0] {
        try expectEqual(list.count, 1)
    } else {
        throw TestFailure(message: "expected modelStatus first, got \(collected[0])")
    }
    try expectEqual(collected[1], .pauseChanged(PauseState(paused: true)))
}

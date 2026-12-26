import Foundation

public enum InflightDelta: Equatable, Sendable {
    case snapshot([InflightRequest])
    case upsert(InflightRequest)
    case remove(String)
}

public enum GatewayEvent: Equatable, Sendable {
    case modelStatus([ModelInfo])
    case pauseChanged(PauseState)
    case inflight(InflightDelta)
    case activity(Int)
    case ignored(String)
}

public enum InflightReducer {
    public static func apply(_ delta: InflightDelta, to current: [InflightRequest]) -> [InflightRequest] {
        var byID: [String: InflightRequest] = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        switch delta {
        case .snapshot(let items):
            byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        case .upsert(let request):
            byID[request.id] = request
        case .remove(let id):
            byID.removeValue(forKey: id)
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp < rhs.timestamp
            }
            if let lNum = UInt64(lhs.id), let rNum = UInt64(rhs.id) {
                return lNum < rNum
            }
            return lhs.id < rhs.id
        }
    }
}

public struct SSELineParser: Sendable {
    private var byteBuffer = Data()
    private var dataLines: [String] = []

    public init() {}

    public mutating func feed(_ chunk: Data) -> [GatewayEvent] {
        guard !chunk.isEmpty else { return [] }
        byteBuffer.append(chunk)
        var events: [GatewayEvent] = []

        while let newlineIndex = byteBuffer.firstIndex(of: 0x0A) {
            var lineData = byteBuffer[..<newlineIndex]
            if lineData.last == 0x0D {
                lineData = lineData.dropLast()
            }
            let line = String(decoding: lineData, as: UTF8.self)
            byteBuffer.removeSubrange(...newlineIndex)

            if let event = processLine(line) {
                events.append(event)
            }
        }
        return events
    }

    public mutating func finish() -> [GatewayEvent] {
        var events: [GatewayEvent] = []
        if !byteBuffer.isEmpty {
            var lineData = byteBuffer[...]
            if lineData.last == 0x0D {
                lineData = lineData.dropLast()
            }
            let line = String(decoding: lineData, as: UTF8.self)
            byteBuffer.removeAll(keepingCapacity: false)
            if let event = processLine(line) {
                events.append(event)
            }
        }
        if let trailing = flushEvent() {
            events.append(trailing)
        }
        return events
    }

    private mutating func processLine(_ line: String) -> GatewayEvent? {
        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") {
            return nil
        }
        if line.hasPrefix("data:") {
            var payload = String(line.dropFirst(5))
            if payload.hasPrefix(" ") {
                payload.removeFirst()
            }
            dataLines.append(payload)
        }
        return nil
    }

    private mutating func flushEvent() -> GatewayEvent? {
        guard !dataLines.isEmpty else { return nil }
        let rawPayload = dataLines.joined(separator: "\n")
        dataLines.removeAll(keepingCapacity: true)
        return Self.decodeEnvelope(rawPayload)
    }

    private struct Envelope: Decodable {
        let type: String
        let data: String
    }

    private struct ActivityPayload: Decodable {
        let id: Int
    }

    private struct InflightPayload: Decodable {
        let operation: String
        let requests: [InflightRequest]?
        let request: InflightRequest?
        let id: String?
    }

    private static func decodeEnvelope(_ raw: String) -> GatewayEvent? {
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: Data(raw.utf8)) else {
            return nil
        }
        let innerData = Data(envelope.data.utf8)

        switch envelope.type {
        case "modelStatus":
            guard let models = try? decoder.decode([ModelInfo].self, from: innerData) else { return nil }
            return .modelStatus(models)
        case "pauseChanged":
            guard let pause = try? decoder.decode(PauseState.self, from: innerData) else { return nil }
            return .pauseChanged(pause)
        case "inflight":
            guard let payload = try? decoder.decode(InflightPayload.self, from: innerData) else { return nil }
            switch payload.operation {
            case "snapshot":
                return .inflight(.snapshot(payload.requests ?? []))
            case "upsert":
                guard let req = payload.request else { return nil }
                return .inflight(.upsert(req))
            case "remove":
                guard let id = payload.id else { return nil }
                return .inflight(.remove(id))
            default:
                return .ignored("inflight:\(payload.operation)")
            }
        case "activity":
            guard let activity = try? decoder.decode(ActivityPayload.self, from: innerData) else { return nil }
            return .activity(activity.id)
        default:
            return .ignored(envelope.type)
        }
    }
}

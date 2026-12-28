import Foundation

public enum GatewayError: Error, LocalizedError, Equatable, Sendable {
    case offline
    case paused
    case modelPaused
    case timedOut
    case httpStatus(Int, String?)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .offline:
            return "llama-swap offline"
        case .paused:
            return "Inference paused in llama-swap"
        case .modelPaused:
            return "Model inference is paused in llama-swap"
        case .timedOut:
            return "Request timed out"
        case .httpStatus(let code, let detail):
            if let detail, !detail.isEmpty {
                return "HTTP \(code) · \(detail)"
            }
            return "HTTP \(code)"
        case .invalidResponse(let message):
            return message
        }
    }
}

public protocol GatewayProtocol: Sendable {
    var baseURL: URL { get }
    func eventStream() -> AsyncThrowingStream<GatewayEvent, Error>
    func fetchRunning() async throws -> [RunningModelEntry]
    func fetchPerformance() async throws -> PerformanceSnapshot
    func fetchLatestActivity() async throws -> ActivitySample?
    func loadModel(_ id: String) async throws
    func unloadModel(_ id: String) async throws
    func unloadAll() async throws
    func pauseInference() async throws
    func resumeInference() async throws
    func cancelInflight(_ id: String) async throws
}

public final class GatewayClient: GatewayProtocol, @unchecked Sendable {
    public let baseURL: URL
    private let session: URLSession
    private let streamSession: URLSession

    public init(
        baseURL: URL = URL(string: "http://127.0.0.1:8080")!,
        session: URLSession? = nil
    ) {
        self.baseURL = baseURL
        if let session {
            self.session = session
            self.streamSession = session
        } else {
            let apiConfig = URLSessionConfiguration.ephemeral
            apiConfig.timeoutIntervalForRequest = 10
            apiConfig.timeoutIntervalForResource = 130
            apiConfig.waitsForConnectivity = false
            self.session = URLSession(configuration: apiConfig)

            let sseConfig = URLSessionConfiguration.ephemeral
            sseConfig.timeoutIntervalForRequest = TimeInterval.greatestFiniteMagnitude
            sseConfig.timeoutIntervalForResource = TimeInterval.greatestFiniteMagnitude
            sseConfig.waitsForConnectivity = false
            self.streamSession = URLSession(configuration: sseConfig)
        }
    }

    public func eventStream() -> AsyncThrowingStream<GatewayEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = URLRequest(url: baseURL.appending(path: "api/events"))
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    req.setValue("LlamaSwitcher/\(LlamaSwitcherVersion.current)", forHTTPHeaderField: "User-Agent")
                    req.cachePolicy = .reloadIgnoringLocalCacheData

                    let (bytes, response) = try await streamSession.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw GatewayError.invalidResponse("Unexpected SSE response")
                    }
                    guard 200..<300 ~= http.statusCode else {
                        throw GatewayError.httpStatus(http.statusCode, nil)
                    }

                    var parser = SSELineParser()
                    var chunk: [UInt8] = []
                    chunk.reserveCapacity(4096)

                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        chunk.append(byte)
                        if byte == 0x0A || chunk.count >= 4096 {
                            let events = parser.feed(Data(chunk))
                            chunk.removeAll(keepingCapacity: true)
                            for event in events {
                                continuation.yield(event)
                            }
                        }
                    }

                    if !chunk.isEmpty {
                        for event in parser.feed(Data(chunk)) {
                            continuation.yield(event)
                        }
                    }
                    for event in parser.finish() {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let urlError as URLError where urlError.code == .cancelled {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.mapError(error))
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func fetchRunning() async throws -> [RunningModelEntry] {
        let data = try await sendRequest(path: "running", method: "GET", timeout: 5)
        do {
            let decoded = try JSONDecoder().decode(RunningResponse.self, from: data)
            return decoded.running
        } catch {
            throw GatewayError.invalidResponse("Unexpected running payload")
        }
    }

    public func fetchPerformance() async throws -> PerformanceSnapshot {
        struct PerfSeries: Decodable {
            let device: String
            let metric: String
            let v: [Double]?
        }
        struct PerfResponse: Decodable {
            let enabled: Bool?
            let series: [PerfSeries]?
        }

        let data = try await sendRequest(path: "api/performance", method: "GET", timeout: 5)
        let decoded: PerfResponse
        do {
            decoded = try JSONDecoder().decode(PerfResponse.self, from: data)
        } catch {
            throw GatewayError.invalidResponse("Unexpected performance payload")
        }

        guard decoded.enabled == true else {
            return PerformanceSnapshot(enabled: false)
        }

        let series = decoded.series ?? []
        var memUsed: UInt64?
        var memTotal: UInt64?
        var cpuSamples: [Double] = []

        for item in series {
            guard let last = item.v?.last, last.isFinite else { continue }
            if item.device == "system" && item.metric == "mem.used" && last >= 0 {
                memUsed = UInt64(last)
            } else if item.device == "system" && item.metric == "mem.total" && last >= 0 {
                memTotal = UInt64(last)
            } else if item.device.hasPrefix("cpu:") && item.metric == "cpu.util" && last >= 0 {
                cpuSamples.append(last)
            }
        }

        let cpuAvg: Double? = cpuSamples.isEmpty ? nil : cpuSamples.reduce(0, +) / Double(cpuSamples.count)
        return PerformanceSnapshot(
            enabled: true,
            memoryUsedBytes: memUsed,
            memoryTotalBytes: memTotal,
            cpuPercent: cpuAvg,
            modelRSSBytes: nil
        )
    }

    public func fetchLatestActivity() async throws -> ActivitySample? {
        struct Tokens: Decodable {
            let output_tokens: Int?
            let prompt_per_second: Double?
            let tokens_per_second: Double?
        }
        struct Row: Decodable {
            let id: Int
            let timestamp: String?
            let model: String?
            let resp_status_code: Int?
            let tokens: Tokens?
        }
        struct ActivityResponse: Decodable {
            let data: [Row]?
        }

        var components = URLComponents(url: baseURL.appending(path: "api/metrics/activity"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: "5")]
        guard let url = components.url else {
            throw GatewayError.invalidResponse("Invalid activity URL")
        }

        let data = try await sendRequest(url: url, method: "GET", timeout: 5)
        let decoded: ActivityResponse
        do {
            decoded = try JSONDecoder().decode(ActivityResponse.self, from: data)
        } catch {
            throw GatewayError.invalidResponse("Unexpected activity payload")
        }

        guard let rows = decoded.data, !rows.isEmpty else { return nil }
        let preferred = rows.first { ($0.tokens?.tokens_per_second ?? 0) > 0 } ?? rows[0]
        return ActivitySample(
            id: preferred.id,
            model: preferred.model ?? "",
            tokensPerSecond: preferred.tokens?.tokens_per_second,
            promptPerSecond: preferred.tokens?.prompt_per_second,
            outputTokens: preferred.tokens?.output_tokens ?? 0,
            statusCode: preferred.resp_status_code ?? 0,
            timestamp: preferred.timestamp ?? ""
        )
    }

    public func loadModel(_ id: String) async throws {
        struct Health: Decodable { let status: String }
        let url = baseURL.appending(path: "upstream").appending(component: id).appending(path: "health")
        let data = try await sendRequest(url: url, method: "GET", timeout: 120)
        guard let health = try? JSONDecoder().decode(Health.self, from: data), health.status == "ok" else {
            throw GatewayError.invalidResponse("Model is not ready")
        }
    }

    public func unloadModel(_ id: String) async throws {
        let url = baseURL.appending(path: "api/models/unload").appending(component: id)
        _ = try await sendRequest(url: url, method: "POST", timeout: 25)
    }

    public func unloadAll() async throws {
        _ = try await sendRequest(path: "api/models/unload", method: "POST", timeout: 25)
    }

    public func pauseInference() async throws {
        _ = try await sendRequest(path: "api/models/pause", method: "POST", timeout: 25)
    }

    public func resumeInference() async throws {
        _ = try await sendRequest(path: "api/models/resume", method: "POST", timeout: 25)
    }

    public func cancelInflight(_ id: String) async throws {
        let url = baseURL.appending(path: "api/inflight").appending(component: id).appending(path: "cancel")
        _ = try await sendRequest(url: url, method: "POST", timeout: 10)
    }

    private func sendRequest(path: String, method: String, timeout: TimeInterval) async throws -> Data {
        try await sendRequest(url: baseURL.appending(path: path), method: method, timeout: timeout)
    }

    private func sendRequest(url: URL, method: String, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("LlamaSwitcher/\(LlamaSwitcherVersion.current)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw Self.mapError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw GatewayError.invalidResponse("Bad server response")
        }
        let bodyPreview = String(decoding: data.prefix(512), as: UTF8.self)
        if http.statusCode == 503 {
            if bodyPreview.localizedCaseInsensitiveContains("model inference is paused") {
                throw GatewayError.modelPaused
            }
            if bodyPreview.localizedCaseInsensitiveContains("inference is paused") {
                throw GatewayError.paused
            }
        }
        guard 200..<300 ~= http.statusCode else {
            throw GatewayError.httpStatus(http.statusCode, nil)
        }
        return data
    }

    private static func mapError(_ error: Error) -> GatewayError {
        if let gatewayError = error as? GatewayError {
            return gatewayError
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                return .offline
            case .timedOut:
                return .timedOut
            default:
                return .invalidResponse(urlError.localizedDescription)
            }
        }
        return .invalidResponse(error.localizedDescription)
    }
}

public protocol PeerHealthProbing: Sendable {
    func probePeer(_ peer: PeerConfig) async -> PeerStatus
}

public final class PeerHealthClient: PeerHealthProbing, @unchecked Sendable {
    private let session: URLSession
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 2.0, session: URLSession? = nil) {
        self.timeout = timeout
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = timeout
            cfg.timeoutIntervalForResource = timeout + 0.5
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    public static func makeRunningRequest(peer: PeerConfig, timeout: TimeInterval = 2.0) -> URLRequest {
        let url = peer.proxyURL.appending(path: "running")
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("LlamaSwitcher/\(LlamaSwitcherVersion.current)", forHTTPHeaderField: "User-Agent")
        if let apiKey = peer.apiKey, !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    public static func decodePeerStatus(data: Data, statusCode: Int) -> PeerStatus {
        guard 200..<300 ~= statusCode else {
            return .offline
        }
        guard let decoded = try? JSONDecoder().decode(RunningResponse.self, from: data) else {
            return .offline
        }
        let activeModels = decoded.running
            .filter { $0.state == .ready || $0.state == .starting || $0.state == .stopping }
            .map(\.model)
        return .online(runningModels: activeModels)
    }

    public func probePeer(_ peer: PeerConfig) async -> PeerStatus {
        let req = Self.makeRunningRequest(peer: peer, timeout: timeout)
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .offline
            }
            return Self.decodePeerStatus(data: data, statusCode: http.statusCode)
        } catch {
            return .offline
        }
    }
}

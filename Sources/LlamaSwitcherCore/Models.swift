import Foundation

public enum LlamaSwitcherVersion {
    public static let current = "2.1.0"
}

public enum ModelSection: Equatable, Hashable, Sendable {
    case localModels
    case embeddings
    case peer(String)

    public var title: String {
        switch self {
        case .localModels:
            return "Local Models"
        case .embeddings:
            return "Embeddings"
        case .peer(let peerID):
            return peerID.isEmpty ? "Remote Peers" : "Peer: \(peerID)"
        }
    }
}

public enum ModelRunState: String, Codable, Equatable, Sendable {
    case stopped
    case starting
    case ready
    case stopping
    case shutdown
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.lowercased() ?? ""
        self = ModelRunState(rawValue: raw) ?? .unknown
    }
}

public struct ModelCapabilities: Codable, Equatable, Sendable {
    public let vision: Bool?
    public let functionCalling: Bool?
    public let embeddings: Bool?

    enum CodingKeys: String, CodingKey {
        case vision
        case functionCalling = "function_calling"
        case embeddings
    }

    public init(vision: Bool? = nil, functionCalling: Bool? = nil, embeddings: Bool? = nil) {
        self.vision = vision
        self.functionCalling = functionCalling
        self.embeddings = embeddings
    }
}

public struct ModelInfo: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String?
    public let description: String?
    public let state: ModelRunState
    public let unlisted: Bool
    public let peerID: String
    public let aliases: [String]
    public let capabilities: ModelCapabilities?
    public let contextLength: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case state
        case unlisted
        case peerID
        case aliases
        case capabilities
        case contextLength = "context_length"
    }

    public init(
        id: String,
        name: String? = nil,
        description: String? = nil,
        state: ModelRunState = .stopped,
        unlisted: Bool = false,
        peerID: String = "",
        aliases: [String] = [],
        capabilities: ModelCapabilities? = nil,
        contextLength: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.state = state
        self.unlisted = unlisted
        self.peerID = peerID
        self.aliases = aliases
        self.capabilities = capabilities
        self.contextLength = contextLength
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        state = try container.decodeIfPresent(ModelRunState.self, forKey: .state) ?? .stopped
        unlisted = try container.decodeIfPresent(Bool.self, forKey: .unlisted) ?? false
        peerID = try container.decodeIfPresent(String.self, forKey: .peerID) ?? ""
        aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        capabilities = try container.decodeIfPresent(ModelCapabilities.self, forKey: .capabilities)
        contextLength = try container.decodeIfPresent(Int.self, forKey: .contextLength)
    }

    public var isPeer: Bool {
        !peerID.isEmpty
    }

    public var remoteModelID: String {
        guard isPeer else { return id }
        let prefix = "\(peerID)/"
        if id.hasPrefix(prefix) {
            return String(id.dropFirst(prefix.count))
        }
        return id
    }

    public var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return id
    }

    public var shortBarLabel: String {
        Formatters.shortBarLabel(name: name, id: id, aliases: aliases)
    }

    public func section(using config: LlamaSwapConfig) -> ModelSection {
        if isPeer { return .peer(peerID) }
        switch config.classifyLocalModel(id: id, capabilities: capabilities) {
        case .embeddings: return .embeddings
        case .llm: return .localModels
        }
    }

    public var section: ModelSection {
        section(using: .empty)
    }

    public func withState(_ newState: ModelRunState) -> ModelInfo {
        ModelInfo(
            id: id,
            name: name,
            description: description,
            state: newState,
            unlisted: unlisted,
            peerID: peerID,
            aliases: aliases,
            capabilities: capabilities,
            contextLength: contextLength
        )
    }

    public static func reconcileRunning(
        _ entries: [RunningModelEntry],
        into models: [ModelInfo]
    ) -> [ModelInfo] {
        var byID: [String: RunningModelEntry] = [:]
        for entry in entries where byID[entry.model] == nil {
            byID[entry.model] = entry
        }

        var updated: [ModelInfo] = []
        updated.reserveCapacity(max(models.count, entries.count))
        var seenIDs: Set<String> = []

        for model in models {
            seenIDs.insert(model.id)
            if model.isPeer {
                updated.append(model)
            } else if let running = byID[model.id] {
                updated.append(model.withState(running.state))
            } else {
                updated.append(model.withState(.stopped))
            }
        }

        for entry in entries where !seenIDs.contains(entry.model) {
            seenIDs.insert(entry.model)
            updated.append(
                ModelInfo(
                    id: entry.model,
                    name: entry.name,
                    description: entry.description,
                    state: entry.state
                )
            )
        }

        return updated
    }

    public var contextBadge: String? {
        Formatters.contextBadge(tokens: contextLength, description: description)
    }

    public var capabilityBadges: [String] {
        var badges: [String] = []
        if isPeer { badges.append(peerID) }
        if capabilities?.vision == true { badges.append("Vision") }
        if capabilities?.functionCalling == true { badges.append("Tools") }
        if let ctx = contextBadge { badges.append(ctx) }
        return badges
    }

    public var isLoaded: Bool {
        state == .ready
    }

    public var isBusy: Bool {
        state == .starting || state == .stopping
    }
}

public struct InflightRequest: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let model: String
    public let reqPath: String
    public let timestamp: String
    public let elapsedMs: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case model
        case reqPath = "req_path"
        case timestamp
        case elapsedMs = "elapsed_ms"
    }

    public init(id: String, model: String, reqPath: String = "", timestamp: String = "", elapsedMs: Int64 = 0) {
        self.id = id
        self.model = model
        self.reqPath = reqPath
        self.timestamp = timestamp
        self.elapsedMs = elapsedMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? ""
        reqPath = try container.decodeIfPresent(String.self, forKey: .reqPath) ?? ""
        timestamp = try container.decodeIfPresent(String.self, forKey: .timestamp) ?? ""
        elapsedMs = try container.decodeIfPresent(Int64.self, forKey: .elapsedMs) ?? 0
    }
}

public struct PauseState: Codable, Equatable, Sendable {
    public let paused: Bool
    public let models: [String: Bool]

    public init(paused: Bool = false, models: [String: Bool] = [:]) {
        self.paused = paused
        self.models = models
    }

    enum CodingKeys: String, CodingKey {
        case paused
        case models
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        paused = try container.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        models = try container.decodeIfPresent([String: Bool].self, forKey: .models) ?? [:]
    }
}

public struct PerformanceSnapshot: Equatable, Sendable {
    public let enabled: Bool
    public let memoryUsedBytes: UInt64?
    public let memoryTotalBytes: UInt64?
    public let cpuPercent: Double?
    public let modelRSSBytes: UInt64?

    public init(
        enabled: Bool = false,
        memoryUsedBytes: UInt64? = nil,
        memoryTotalBytes: UInt64? = nil,
        cpuPercent: Double? = nil,
        modelRSSBytes: UInt64? = nil
    ) {
        self.enabled = enabled
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.cpuPercent = cpuPercent
        self.modelRSSBytes = modelRSSBytes
    }
}

public struct ActivitySample: Equatable, Sendable {
    public let id: Int
    public let model: String
    public let tokensPerSecond: Double?
    public let promptPerSecond: Double?
    public let outputTokens: Int
    public let statusCode: Int
    public let timestamp: String

    public init(
        id: Int,
        model: String,
        tokensPerSecond: Double?,
        promptPerSecond: Double?,
        outputTokens: Int,
        statusCode: Int,
        timestamp: String
    ) {
        self.id = id
        self.model = model
        self.tokensPerSecond = tokensPerSecond
        self.promptPerSecond = promptPerSecond
        self.outputTokens = outputTokens
        self.statusCode = statusCode
        self.timestamp = timestamp
    }
}

public enum PendingOperation: Equatable, Sendable {
    case loading(String)
    case unloading(String)
    case unloadingAll
    case pausing
    case resuming

    public var statusTitle: String {
        switch self {
        case .loading(let label): return "Loading \(label)…"
        case .unloading(let label): return "Unloading \(label)…"
        case .unloadingAll: return "Unloading models…"
        case .pausing: return "Pausing inference…"
        case .resuming: return "Resuming inference…"
        }
    }

    public var statusSubtitle: String {
        switch self {
        case .loading: return "Starting llama-server…"
        case .unloading, .unloadingAll: return "Releasing model memory…"
        case .pausing: return "Unloading & locking local inference…"
        case .resuming: return "Re-enabling local inference…"
        }
    }
}

public struct RunningModelEntry: Codable, Equatable, Sendable {
    public let model: String
    public let state: ModelRunState
    public let name: String?
    public let description: String?
    public let ttl: Int?

    enum CodingKeys: String, CodingKey {
        case model
        case id
        case state
        case name
        case description
        case ttl
    }

    public init(
        model: String,
        state: ModelRunState = .ready,
        name: String? = nil,
        description: String? = nil,
        ttl: Int? = nil
    ) {
        self.model = model
        self.state = state
        self.name = name
        self.description = description
        self.ttl = ttl
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let m = try container.decodeIfPresent(String.self, forKey: .model) {
            model = m
        } else {
            model = try container.decode(String.self, forKey: .id)
        }
        if let rawState = try container.decodeIfPresent(String.self, forKey: .state),
           !rawState.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state = ModelRunState(rawValue: rawState.lowercased()) ?? .unknown
        } else {
            state = .ready
        }
        name = try container.decodeIfPresent(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        ttl = try container.decodeIfPresent(Int.self, forKey: .ttl)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(state.rawValue, forKey: .state)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(ttl, forKey: .ttl)
    }
}

public struct RunningResponse: Codable, Equatable, Sendable {
    public let running: [RunningModelEntry]

    public init(running: [RunningModelEntry] = []) {
        self.running = running
    }

    enum CodingKeys: String, CodingKey {
        case running
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        running = try container.decodeIfPresent([RunningModelEntry].self, forKey: .running) ?? []
    }
}

public enum PeerStatus: Equatable, Sendable {
    case online(runningModels: [String])
    case offline

    public var isOnline: Bool {
        if case .online = self { return true }
        return false
    }

    public var runningModelIDs: Set<String> {
        switch self {
        case .online(let models):
            return Set(models)
        case .offline:
            return []
        }
    }

    public var badgeText: String {
        switch self {
        case .offline:
            return "Offline"
        case .online(let runningModels):
            if runningModels.isEmpty {
                return "Online · Idle"
            } else if runningModels.count == 1 {
                return "Online · \(runningModels[0])"
            } else {
                return "Online · \(runningModels.count) running"
            }
        }
    }
}

public enum StatusBadgeTone: Equatable, Sendable {
    case neutral
    case active
    case onlineIdle
    case offline
}

public struct SectionHeaderBadge: Equatable, Sendable {
    public let text: String
    public let tone: StatusBadgeTone

    public init(text: String, tone: StatusBadgeTone) {
        self.text = text
        self.tone = tone
    }
}

public enum MenuBarStatus: Equatable, Sendable {
    case connecting
    case idle
    case embeddingsOnly(String)
    case loading(String)
    case unloading(String)
    case pausing
    case resuming
    case ready(String)
    case busy(String)
    case paused
    case offline(String)
}

public enum PopoverTogglePolicy {
    public enum ToggleAction: Equatable, Sendable {
        case open
        case close
    }

    public static func actionOnStatusButtonLeftClick(isPopoverShown: Bool) -> ToggleAction {
        isPopoverShown ? .close : .open
    }

    public static func shouldDismissOnLocalMouseDown(
        isPopoverShown: Bool,
        isInsidePopover: Bool,
        isInsideStatusButton: Bool
    ) -> Bool {
        guard isPopoverShown else { return false }
        return !isInsidePopover && !isInsideStatusButton
    }
}

public struct MenuBarPresentation: Equatable, Sendable {
    public let symbolName: String
    public let shortTitle: String?
    public let tooltip: String

    public init(symbolName: String, shortTitle: String?, tooltip: String) {
        self.symbolName = symbolName
        self.shortTitle = shortTitle
        self.tooltip = tooltip
    }
}

public enum Formatters {
    private static let vendorPrefixes: Set<String> = ["muse", "google", "meta", "openai", "alibaba", "mistral"]
    private static let stopWords: Set<String> = ["embed", "instruct", "chat", "standard", "qat", "it", "text"]

    public static func shortBarLabel(name: String?, id: String, aliases: [String] = []) -> String {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedName.isEmpty else {
            return String(id.prefix(14))
        }
        if trimmedName.count <= 11 {
            return trimmedName
        }

        var tokens = trimmedName.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.count > 1, vendorPrefixes.contains(tokens[0].lowercased()) {
            tokens.removeFirst()
        }

        var kept: [String] = []
        for token in tokens {
            let lower = token.lowercased()
            if !kept.isEmpty && (isParamSizeToken(lower) || isVersionToken(lower) || stopWords.contains(lower)) {
                break
            }
            kept.append(token)
        }

        let candidate = kept.isEmpty ? trimmedName : kept.joined(separator: " ")
        return String(candidate.prefix(14))
    }

    private static func isParamSizeToken(_ token: String) -> Bool {
        // Matches forms like "35b", "35b-a3b", "4b", "12b", "0.5b", "270m", "3-bit"
        if token.hasSuffix("-bit") { return true }
        let base = token.split(separator: "-").first.map(String.init) ?? token
        guard base.count >= 2, base.last == "b" || base.last == "m" else { return false }
        let numeric = base.dropLast()
        return !numeric.isEmpty && numeric.allSatisfy { $0.isNumber || $0 == "." }
    }

    private static func isVersionToken(_ token: String) -> Bool {
        // Matches "1.5", "v1.5", "2.0" when following a model name
        let cleaned = token.hasPrefix("v") ? String(token.dropFirst()) : token
        return cleaned.contains(".") && cleaned.allSatisfy { $0.isNumber || $0 == "." }
    }

    public static func contextBadge(tokens: Int?, description: String?) -> String? {
        let resolved: Int?
        if let tokens, tokens > 0 {
            resolved = tokens
        } else if let description, !description.isEmpty {
            resolved = extractContextTokens(from: description)
        } else {
            resolved = nil
        }

        guard let count = resolved, count >= 1024 else { return nil }
        let k = Int((Double(count) / 1024.0).rounded())
        return "\(k)K"
    }

    private static func extractContextTokens(from text: String) -> Int? {
        let pattern = #"(\d{4,7})\s*[- ]?token"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[captureRange])
    }

    public static func gigabytes(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        return String(format: "%.1f GB", gb)
    }

    public static func memorySummary(used: UInt64?, total: UInt64?) -> String {
        guard let used, let total, total > 0 else { return "—" }
        let usedGB = Double(used) / 1_073_741_824.0
        let totalGB = (Double(total) / 1_073_741_824.0).rounded()
        return String(format: "%.1f / %.0f GB", usedGB, totalGB)
    }

    public static func cpuSummary(_ percent: Double?) -> String {
        guard let percent, percent.isFinite, percent >= 0 else { return "—" }
        return "\(Int(percent.rounded()))%"
    }

    public static func speedSummary(_ tokPerSec: Double?) -> String {
        guard let tokPerSec, tokPerSec.isFinite, tokPerSec > 0 else { return "—" }
        return String(format: "%.1f tok/s", tokPerSec)
    }

    public static func liveElapsedSeconds(for request: InflightRequest, now: Date = Date()) -> Double {
        let reported = max(0, Double(request.elapsedMs) / 1000.0)
        guard let started = parseISO8601(request.timestamp) else {
            return reported
        }
        let wall = max(0, now.timeIntervalSince(started))
        return max(reported, wall)
    }

    private static func parseISO8601(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }

    public static func menuBarPresentation(
        status: MenuBarStatus,
        showModelLabel: Bool,
        embeddingsLabel: String? = nil
    ) -> MenuBarPresentation {
        let embSuffix = embeddingsLabel.map { " · Embeddings: \($0) running" } ?? ""
        switch status {
        case .connecting:
            return MenuBarPresentation(symbolName: "cpu", shortTitle: nil, tooltip: "Connecting to llama-swap…")
        case .idle:
            return MenuBarPresentation(symbolName: "cpu", shortTitle: nil, tooltip: "Idle · No model loaded")
        case .embeddingsOnly(let label):
            let title = showModelLabel ? "+emb" : nil
            return MenuBarPresentation(
                symbolName: "cpu",
                shortTitle: title,
                tooltip: "Idle · Embeddings: \(label) running"
            )
        case .loading(let label):
            let title = showModelLabel ? "\(label)…" : nil
            return MenuBarPresentation(symbolName: "arrow.trianglehead.2.clockwise", shortTitle: title, tooltip: "Loading \(label)…")
        case .unloading(let label):
            let title = showModelLabel ? "\(label)…" : nil
            return MenuBarPresentation(symbolName: "arrow.trianglehead.2.clockwise", shortTitle: title, tooltip: "Unloading \(label)…")
        case .pausing:
            return MenuBarPresentation(symbolName: "pause.circle", shortTitle: nil, tooltip: "Pausing inference…")
        case .resuming:
            return MenuBarPresentation(symbolName: "arrow.trianglehead.2.clockwise", shortTitle: nil, tooltip: "Resuming inference…")
        case .ready(let label):
            let title = showModelLabel ? label : nil
            return MenuBarPresentation(symbolName: "cpu.fill", shortTitle: title, tooltip: "Ready · \(label)\(embSuffix)")
        case .busy(let label):
            let title = showModelLabel ? label : nil
            return MenuBarPresentation(symbolName: "bolt.horizontal.circle.fill", shortTitle: title, tooltip: "Generating · \(label)\(embSuffix)")
        case .paused:
            return MenuBarPresentation(symbolName: "pause.circle", shortTitle: nil, tooltip: "Inference paused")
        case .offline(let reason):
            return MenuBarPresentation(symbolName: "exclamationmark.triangle", shortTitle: nil, tooltip: reason)
        }
    }
}

import Foundation
import Observation

public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case offline(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

@MainActor
@Observable
public final class SwitcherStore {
    public private(set) var models: [ModelInfo] = []
    public private(set) var inflight: [InflightRequest] = []
    public private(set) var pauseState = PauseState()
    public private(set) var performance = PerformanceSnapshot()
    public private(set) var latestActivity: ActivitySample?
    public private(set) var connectionState: ConnectionState = .connecting
    public private(set) var pendingOperation: PendingOperation?
    public private(set) var errorMessage: String?
    public private(set) var copiedFeedback: String?
    public private(set) var showMenuBarLabel: Bool
    public private(set) var config: LlamaSwapConfig
    public private(set) var peerStatuses: [String: PeerStatus] = [:]

    public var baseURL: URL { gateway.baseURL }

    private let gateway: GatewayProtocol
    private let memoryReader: ProcessMemoryReading
    private let configLoader: ConfigLoading
    private let peerProber: PeerHealthProbing
    private let defaults: UserDefaults
    private let telemetryInterval: Duration
    private let reconnectBaseDelay: Duration
    private let labelDefaultsKey = "showMenuBarLabel"

    private var sseTask: Task<Void, Never>?
    private var telemetryTask: Task<Void, Never>?
    private var mutationTask: Task<Void, Never>?
    private var activityTask: Task<Void, Never>?
    private var copiedTask: Task<Void, Never>?
    private var peerProbeTask: Task<Void, Never>?
    private var isPopoverVisible = false

    public init(
        gateway: GatewayProtocol = GatewayClient(),
        memoryReader: ProcessMemoryReading = DarwinProcessMemoryReader(),
        configLoader: ConfigLoading = FileLlamaSwapConfigLoader(),
        peerProber: PeerHealthProbing = PeerHealthClient(),
        defaults: UserDefaults = .standard,
        telemetryInterval: Duration = .seconds(2),
        reconnectBaseDelay: Duration = .milliseconds(250)
    ) {
        self.gateway = gateway
        self.memoryReader = memoryReader
        self.configLoader = configLoader
        self.peerProber = peerProber
        self.defaults = defaults
        self.telemetryInterval = telemetryInterval
        self.reconnectBaseDelay = reconnectBaseDelay
        self.config = configLoader.loadConfig()

        if defaults.object(forKey: labelDefaultsKey) == nil {
            self.showMenuBarLabel = true
        } else {
            self.showMenuBarLabel = defaults.bool(forKey: labelDefaultsKey)
        }
    }

    public func groupKind(for model: ModelInfo) -> ModelGroupKind {
        config.classifyLocalModel(id: model.id, capabilities: model.capabilities)
    }

    public var loadedModels: [ModelInfo] {
        models.filter { !$0.isPeer && ($0.state == .ready || $0.state == .starting || $0.state == .stopping) }
    }

    public var activeLLMModel: ModelInfo? {
        let llms = models.filter { !$0.isPeer && groupKind(for: $0) == .llm }
        return llms.first(where: { $0.state == .ready })
            ?? llms.first(where: { $0.state == .starting || $0.state == .stopping })
    }

    public var activeEmbeddingModels: [ModelInfo] {
        models.filter {
            !$0.isPeer
                && groupKind(for: $0) == .embeddings
                && ($0.state == .ready || $0.state == .starting || $0.state == .stopping)
        }
    }

    public var activeModel: ModelInfo? {
        activeLLMModel
    }

    public var groupedModels: [(section: ModelSection, models: [ModelInfo])] {
        let visible = models.filter { !$0.unlisted || $0.isLoaded || $0.isBusy }
        guard !visible.isEmpty else { return [] }

        var result: [(section: ModelSection, models: [ModelInfo])] = []

        let localLLMs = visible
            .filter { !$0.isPeer && groupKind(for: $0) == .llm }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        if !localLLMs.isEmpty {
            result.append((section: .localModels, models: localLLMs))
        }

        let embeddings = visible
            .filter { !$0.isPeer && groupKind(for: $0) == .embeddings }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        if !embeddings.isEmpty {
            result.append((section: .embeddings, models: embeddings))
        }

        var orderedPeerIDs: [String] = []
        for pid in config.peerOrder where !orderedPeerIDs.contains(pid) {
            orderedPeerIDs.append(pid)
        }
        let discoveredPeerIDs = Set(visible.filter(\.isPeer).map(\.peerID)).sorted()
        for pid in discoveredPeerIDs where !orderedPeerIDs.contains(pid) {
            orderedPeerIDs.append(pid)
        }

        for pid in orderedPeerIDs {
            let peerModels = visible
                .filter { $0.isPeer && $0.peerID == pid }
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            if !peerModels.isEmpty || config.peers[pid] != nil {
                result.append((section: .peer(pid), models: peerModels))
            }
        }

        return result
    }

    public func peerStatus(for peerID: String) -> PeerStatus? {
        peerStatuses[peerID]
    }

    public func isPeerModelRunning(_ model: ModelInfo) -> Bool {
        guard model.isPeer, let status = peerStatuses[model.peerID] else { return false }
        let running = status.runningModelIDs
        return running.contains(model.remoteModelID) || running.contains(model.id)
    }

    public func sectionHeaderBadge(for section: ModelSection, models sectionModels: [ModelInfo]) -> SectionHeaderBadge? {
        switch section {
        case .localModels, .embeddings:
            let hasReady = sectionModels.contains(where: { $0.state == .ready })
            return SectionHeaderBadge(text: hasReady ? "Running" : "Idle", tone: hasReady ? .active : .neutral)
        case .peer(let peerID):
            guard let status = peerStatuses[peerID] else { return nil }
            switch status {
            case .offline:
                return SectionHeaderBadge(text: status.badgeText, tone: .offline)
            case .online(let runningModels):
                return SectionHeaderBadge(
                    text: status.badgeText,
                    tone: runningModels.isEmpty ? .onlineIdle : .active
                )
            }
        }
    }

    public func applyRunningEntries(_ entries: [RunningModelEntry]) {
        models = ModelInfo.reconcileRunning(entries, into: models)
    }

    public func reloadConfig() {
        let latest = configLoader.loadConfig()
        if latest != config {
            config = latest
        }
    }

    public var canMutateModels: Bool {
        connectionState.isConnected
            && !pauseState.paused
            && pendingOperation == nil
            && models.allSatisfy { !$0.isBusy }
    }

    public func canLoadModel(_ id: String) -> Bool {
        guard canMutateModels else { return false }
        guard let model = models.first(where: { $0.id == id }) else { return true }
        if model.isPeer { return false }
        if pauseState.models[id] == true { return false }
        if model.state == .ready { return false }
        return true
    }

    public var canUnloadModels: Bool {
        connectionState.isConnected && !loadedModels.isEmpty && pendingOperation == nil
    }

    public var canTogglePause: Bool {
        connectionState.isConnected && pendingOperation == nil
    }

    public var menuBarStatus: MenuBarStatus {
        switch connectionState {
        case .connecting:
            return .connecting
        case .offline(let reason):
            return .offline(reason)
        case .connected:
            break
        }

        if let pending = pendingOperation {
            switch pending {
            case .loading(let label): return .loading(label)
            case .unloading(let label): return .unloading(label)
            case .unloadingAll: return .unloading("models")
            case .pausing: return .pausing
            case .resuming: return .resuming
            }
        }

        if pauseState.paused {
            return .paused
        }

        let llms = models.filter { !$0.isPeer && groupKind(for: $0) == .llm }
        let embeddings = models.filter { !$0.isPeer && groupKind(for: $0) == .embeddings }

        if let startingLLM = llms.first(where: { $0.state == .starting }) {
            return .loading(startingLLM.shortBarLabel)
        }

        if let stoppingLLM = llms.first(where: { $0.state == .stopping }) {
            return .unloading(stoppingLLM.shortBarLabel)
        }

        if let llmInflight = inflight.first(where: { req in
            guard let model = models.first(where: { $0.id == req.model }) else { return true }
            return model.isPeer || groupKind(for: model) == .llm
        }) {
            return .busy(shortLabel(forModelID: llmInflight.model))
        }

        if let readyLLM = llms.first(where: { $0.state == .ready }) {
            return .ready(readyLLM.shortBarLabel)
        }

        if let startingEmb = embeddings.first(where: { $0.state == .starting }) {
            return .loading(startingEmb.shortBarLabel)
        }

        if let stoppingEmb = embeddings.first(where: { $0.state == .stopping }) {
            return .unloading(stoppingEmb.shortBarLabel)
        }

        if let readyEmb = embeddings.first(where: { $0.state == .ready }) {
            return .embeddingsOnly(readyEmb.shortBarLabel)
        }

        if let firstInflight = inflight.first {
            return .busy(shortLabel(forModelID: firstInflight.model))
        }

        return .idle
    }

    public var menuBarPresentation: MenuBarPresentation {
        let embLabel = activeEmbeddingModels.first(where: { $0.state == .ready })?.shortBarLabel
        return Formatters.menuBarPresentation(
            status: menuBarStatus,
            showModelLabel: showMenuBarLabel,
            embeddingsLabel: embLabel
        )
    }

    public func shortLabel(forModelID id: String) -> String {
        if let model = models.first(where: { $0.id == id }) {
            return model.shortBarLabel
        }
        return Formatters.shortBarLabel(name: nil, id: id)
    }

    public func start() {
        guard sseTask == nil else { return }
        reloadConfig()
        schedulePeerRefresh()
        startSSELoop()
    }

    public func stop() {
        sseTask?.cancel()
        sseTask = nil
        telemetryTask?.cancel()
        telemetryTask = nil
        mutationTask?.cancel()
        mutationTask = nil
        activityTask?.cancel()
        activityTask = nil
        copiedTask?.cancel()
        copiedTask = nil
        peerProbeTask?.cancel()
        peerProbeTask = nil
    }

    public func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        telemetryTask?.cancel()
        telemetryTask = nil

        guard visible else { return }
        reloadConfig()
        telemetryTask = Task { [weak self] in
            guard let self else { return }
            async let telem: Void = self.refreshTelemetry(includeActivity: true)
            async let peers: Void = self.refreshPeers()
            _ = await (telem, peers)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: self.telemetryInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isPopoverVisible else { return }
                async let loopTelem: Void = self.refreshTelemetry(includeActivity: false)
                async let loopPeers: Void = self.refreshPeers()
                _ = await (loopTelem, loopPeers)
            }
        }
    }

    public func refreshPeers() async {
        reloadConfig()
        let peers = config.peerOrder.compactMap { config.peers[$0] }
        guard !peers.isEmpty else {
            if !peerStatuses.isEmpty {
                peerStatuses = [:]
            }
            return
        }
        let prober = peerProber
        let results = await withTaskGroup(
            of: (String, PeerStatus).self,
            returning: [String: PeerStatus].self
        ) { group in
            for peer in peers {
                group.addTask {
                    let status = await prober.probePeer(peer)
                    return (peer.id, status)
                }
            }
            var collected: [String: PeerStatus] = [:]
            for await (id, status) in group {
                collected[id] = status
            }
            return collected
        }
        guard !Task.isCancelled else { return }
        peerStatuses = results
    }

    private func schedulePeerRefresh() {
        peerProbeTask?.cancel()
        peerProbeTask = Task { [weak self] in
            await self?.refreshPeers()
        }
    }

    public func loadModel(_ id: String) {
        guard canLoadModel(id) else { return }

        let label = shortLabel(forModelID: id)
        errorMessage = nil
        pendingOperation = .loading(label)

        mutationTask?.cancel()
        mutationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pendingOperation = nil }
            do {
                try await self.gateway.loadModel(id)
                if self.isPopoverVisible {
                    await self.refreshTelemetry(includeActivity: false)
                }
            } catch is CancellationError {
                return
            } catch {
                self.handleMutationError(prefix: "Load failed", target: label, targetID: id, error: error)
            }
        }
    }

    public func unloadModel(_ id: String) {
        guard canUnloadModels else { return }
        let label = shortLabel(forModelID: id)
        errorMessage = nil
        pendingOperation = .unloading(label)

        mutationTask?.cancel()
        mutationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pendingOperation = nil }
            do {
                try await self.gateway.unloadModel(id)
                if self.isPopoverVisible {
                    await self.refreshTelemetry(includeActivity: false)
                }
            } catch is CancellationError {
                return
            } catch {
                self.handleMutationError(prefix: "Unload failed", target: label, targetID: id, error: error)
            }
        }
    }

    public func unloadActive() {
        guard canUnloadModels else { return }
        let loaded = loadedModels
        guard !loaded.isEmpty else { return }

        if loaded.count == 1, let single = loaded.first {
            unloadModel(single.id)
            return
        }

        errorMessage = nil
        pendingOperation = .unloadingAll
        mutationTask?.cancel()
        mutationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pendingOperation = nil }
            do {
                try await self.gateway.unloadAll()
                if self.isPopoverVisible {
                    await self.refreshTelemetry(includeActivity: false)
                }
            } catch is CancellationError {
                return
            } catch {
                self.handleMutationError(prefix: "Unload failed", target: nil, targetID: nil, error: error)
            }
        }
    }

    public func togglePause() {
        guard canTogglePause else { return }
        let shouldPause = !pauseState.paused
        errorMessage = nil
        pendingOperation = shouldPause ? .pausing : .resuming

        mutationTask?.cancel()
        mutationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pendingOperation = nil }
            do {
                if shouldPause {
                    try await self.gateway.pauseInference()
                } else {
                    try await self.gateway.resumeInference()
                }
            } catch is CancellationError {
                return
            } catch {
                let verb = shouldPause ? "Pause failed" : "Resume failed"
                self.handleMutationError(prefix: verb, target: nil, targetID: nil, error: error)
            }
        }
    }

    public func cancelInflight(_ id: String) {
        guard connectionState.isConnected else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.gateway.cancelInflight(id)
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = "Cancel failed · \(error.localizedDescription)"
            }
        }
    }

    public func retryConnection() {
        errorMessage = nil
        connectionState = .connecting
        reloadConfig()
        schedulePeerRefresh()
        sseTask?.cancel()
        sseTask = nil
        startSSELoop()
    }

    public func dismissError() {
        errorMessage = nil
    }

    public func recordCopied(_ label: String) {
        copiedFeedback = label
        copiedTask?.cancel()
        copiedTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1500))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.copiedFeedback = nil
        }
    }

    public func toggleMenuBarLabel() {
        showMenuBarLabel.toggle()
        defaults.set(showMenuBarLabel, forKey: labelDefaultsKey)
    }

    private func startSSELoop() {
        sseTask = Task { [weak self] in
            guard let self else { return }
            var backoff = self.reconnectBaseDelay
            let maxBackoff = Duration.seconds(5)

            while !Task.isCancelled {
                var receivedAnyEvent = false
                do {
                    for try await event in self.gateway.eventStream() {
                        if Task.isCancelled { return }
                        if !receivedAnyEvent {
                            receivedAnyEvent = true
                            backoff = self.reconnectBaseDelay
                            self.connectionState = .connected
                            self.reloadConfig()
                            self.scheduleActivityRefresh()
                            self.schedulePeerRefresh()
                            if self.isPopoverVisible {
                                Task { [weak self] in
                                    await self?.refreshTelemetry(includeActivity: false)
                                }
                            }
                        }
                        self.apply(event)
                    }
                    if Task.isCancelled { return }
                    self.connectionState = .offline("llama-swap disconnected")
                    self.inflight = []
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                    self.connectionState = .offline(error.localizedDescription)
                    self.inflight = []
                }

                do {
                    try await Task.sleep(for: backoff)
                } catch {
                    return
                }
                backoff = min(backoff * 2, maxBackoff)
            }
        }
    }

    private func apply(_ event: GatewayEvent) {
        switch event {
        case .modelStatus(let list):
            models = list
        case .pauseChanged(let pause):
            pauseState = pause
        case .inflight(let delta):
            inflight = InflightReducer.apply(delta, to: inflight)
        case .activity:
            scheduleActivityRefresh()
        case .ignored:
            break
        }
    }

    private func scheduleActivityRefresh() {
        activityTask?.cancel()
        activityTask = Task { [weak self] in
            guard let self else { return }
            if let sample = try? await self.gateway.fetchLatestActivity() {
                if !Task.isCancelled {
                    self.latestActivity = sample
                }
            }
        }
    }

    private func refreshTelemetry(includeActivity: Bool) async {
        let reader = memoryReader
        async let perfResult = try? gateway.fetchPerformance()
        async let rssResult: UInt64? = Task.detached(priority: .utility) {
            reader.llamaServerRSSBytes()
        }.value

        if includeActivity {
            if let sample = try? await gateway.fetchLatestActivity() {
                latestActivity = sample
            }
        }

        let perf = await perfResult
        let rss = await rssResult
        guard !Task.isCancelled else { return }

        if let perf {
            performance = PerformanceSnapshot(
                enabled: perf.enabled,
                memoryUsedBytes: perf.memoryUsedBytes,
                memoryTotalBytes: perf.memoryTotalBytes,
                cpuPercent: perf.cpuPercent,
                modelRSSBytes: rss
            )
        } else if rss != nil {
            performance = PerformanceSnapshot(
                enabled: performance.enabled,
                memoryUsedBytes: performance.memoryUsedBytes,
                memoryTotalBytes: performance.memoryTotalBytes,
                cpuPercent: performance.cpuPercent,
                modelRSSBytes: rss
            )
        }
    }

    private func handleMutationError(prefix: String, target: String?, targetID: String?, error: Error) {
        if let gatewayError = error as? GatewayError {
            switch gatewayError {
            case .paused:
                pauseState = PauseState(paused: true, models: pauseState.models)
                errorMessage = gatewayError.localizedDescription
                return
            case .modelPaused:
                if let targetID {
                    var updated = pauseState.models
                    updated[targetID] = true
                    pauseState = PauseState(paused: pauseState.paused, models: updated)
                }
                errorMessage = target.map { "\($0) is paused in llama-swap" } ?? gatewayError.localizedDescription
                return
            default:
                break
            }
        }
        if let target {
            errorMessage = "\(prefix) · \(target) · \(error.localizedDescription)"
        } else {
            errorMessage = "\(prefix) · \(error.localizedDescription)"
        }
    }
}

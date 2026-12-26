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

    public var baseURL: URL { gateway.baseURL }

    private let gateway: GatewayProtocol
    private let memoryReader: ProcessMemoryReading
    private let defaults: UserDefaults
    private let telemetryInterval: Duration
    private let reconnectBaseDelay: Duration
    private let labelDefaultsKey = "showMenuBarLabel"

    private var sseTask: Task<Void, Never>?
    private var telemetryTask: Task<Void, Never>?
    private var mutationTask: Task<Void, Never>?
    private var activityTask: Task<Void, Never>?
    private var copiedTask: Task<Void, Never>?
    private var isPopoverVisible = false

    public init(
        gateway: GatewayProtocol = GatewayClient(),
        memoryReader: ProcessMemoryReading = DarwinProcessMemoryReader(),
        defaults: UserDefaults = .standard,
        telemetryInterval: Duration = .seconds(2),
        reconnectBaseDelay: Duration = .milliseconds(250)
    ) {
        self.gateway = gateway
        self.memoryReader = memoryReader
        self.defaults = defaults
        self.telemetryInterval = telemetryInterval
        self.reconnectBaseDelay = reconnectBaseDelay

        if defaults.object(forKey: labelDefaultsKey) == nil {
            self.showMenuBarLabel = true
        } else {
            self.showMenuBarLabel = defaults.bool(forKey: labelDefaultsKey)
        }
    }

    public var loadedModels: [ModelInfo] {
        models.filter { $0.state == .ready || $0.state == .starting || $0.state == .stopping }
    }

    public var activeModel: ModelInfo? {
        models.first(where: { $0.state == .ready })
            ?? models.first(where: { $0.state == .starting || $0.state == .stopping })
    }

    public var groupedModels: [(section: ModelSection, models: [ModelInfo])] {
        let visible = models.filter { !$0.unlisted || $0.isLoaded || $0.isBusy }
        return ModelSection.allCases.compactMap { section in
            let sectionModels = visible
                .filter { $0.section == section }
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            guard !sectionModels.isEmpty else { return nil }
            return (section: section, models: sectionModels)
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
        if let model = models.first(where: { $0.id == id }), model.isPeer { return false }
        if pauseState.models[id] == true { return false }
        if activeModel?.id == id && activeModel?.state == .ready { return false }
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

        if let starting = models.first(where: { $0.state == .starting }) {
            return .loading(starting.shortBarLabel)
        }

        if let stopping = models.first(where: { $0.state == .stopping }) {
            return .unloading(stopping.shortBarLabel)
        }

        if let firstInflight = inflight.first {
            let label = shortLabel(forModelID: firstInflight.model)
            return .busy(label)
        }

        if let ready = models.first(where: { $0.state == .ready }) {
            return .ready(ready.shortBarLabel)
        }

        return .idle
    }

    public var menuBarPresentation: MenuBarPresentation {
        Formatters.menuBarPresentation(status: menuBarStatus, showModelLabel: showMenuBarLabel)
    }

    public func shortLabel(forModelID id: String) -> String {
        if let model = models.first(where: { $0.id == id }) {
            return model.shortBarLabel
        }
        return Formatters.shortBarLabel(name: nil, id: id)
    }

    public func start() {
        guard sseTask == nil else { return }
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
    }

    public func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        telemetryTask?.cancel()
        telemetryTask = nil

        guard visible else { return }
        telemetryTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshTelemetry(includeActivity: true)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: self.telemetryInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isPopoverVisible else { return }
                await self.refreshTelemetry(includeActivity: false)
            }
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
                            self.scheduleActivityRefresh()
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

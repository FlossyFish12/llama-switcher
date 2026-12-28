import Foundation
import LlamaSwitcherCore

private struct StubMem: ProcessMemoryReading {
    let bytes: UInt64?
    func llamaServerRSSBytes() -> UInt64? { bytes }
}

@MainActor
private func waitForCondition(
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

func runMultiGroupAndPeerTests() async throws {
    try testYAMLMultiGroupAndPeerParsing()
    try testFileConfigLoaderReloadsOnModification()
    try testPeerHealthRequestAndDecoding()
    try await testSimultaneousRunningReconciliation()
    try await testLiveMultiGroupAndPeerHealthIntegration()
}

private func testYAMLMultiGroupAndPeerParsing() throws {
    let sampleYAML = """
    healthCheckTimeout: 90
    logLevel: warn

    # Multi-group layout: non-swapping embeddings + swapping local LLMs
    groups:
      embeddings:
        swap: false
        exclusive: false
        members:
          - embeddinggemma-2
      llm:
        swap: true
        exclusive: false
        members:
          - qwen35-4b
          - qwen4-35b-a3b
          - muse-glimmer-fast
          - gemma4-12b

    models:
      embeddinggemma-2:
        name: EmbeddingGemma 2 270M Q8_0
        ttl: 900
      qwen4-35b-a3b:
        name: Qwen4 35B-A3B Standard
        ttl: 180

    peers:
      m1-air:
        proxy: http://100.64.0.42:8080/
        apiKey: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" # inline comment
        timeouts:
          connect: 3
          responseHeader: 120
        catalog:
          refresh: 120
        models:
          - lightonocr-3-0.8b
          - lfm3-vl-2b
          - qwen35-4b
      lab-mini:
        proxy: "${LAB_MINI_URL}"
        models: [phi4-mini, whisper-small]
    """

    let parsed = LlamaSwapConfig.parse(
        yaml: sampleYAML,
        environment: ["LAB_MINI_URL": "http://100.64.0.9:8080"]
    )

    try expectEqual(parsed.groupOrder, ["embeddings", "llm"], "group declaration order preserved")
    let embGroup = parsed.groups["embeddings"]
    try expectEqual(embGroup?.swap, false, "groups.embeddings swap: false")
    try expectEqual(embGroup?.exclusive, false, "groups.embeddings exclusive: false")
    try expectEqual(embGroup?.members, ["embeddinggemma-2"])
    try expectEqual(embGroup?.kind, .embeddings)

    let llmGroup = parsed.groups["llm"]
    try expectEqual(llmGroup?.swap, true, "groups.llm swap: true")
    try expectEqual(llmGroup?.exclusive, false, "groups.llm exclusive: false")
    try expectEqual(llmGroup?.members, ["qwen35-4b", "qwen4-35b-a3b", "muse-glimmer-fast", "gemma4-12b"])
    try expectEqual(llmGroup?.kind, .llm)

    // Group classification with config + fallback to capabilities.embeddings / model ID
    try expectEqual(parsed.classifyLocalModel(id: "embeddinggemma-2", capabilities: nil), .embeddings)
    try expectEqual(parsed.classifyLocalModel(id: "qwen4-35b-a3b", capabilities: nil), .llm)
    try expectEqual(
        parsed.classifyLocalModel(
            id: "unlisted-reranker",
            capabilities: ModelCapabilities(embeddings: true)
        ),
        .embeddings,
        "fallback to capabilities.embeddings when model not in groups"
    )
    try expectEqual(
        parsed.classifyLocalModel(id: "bge-embed-small", capabilities: nil),
        .embeddings,
        "fallback to model ID containing embed when not in groups"
    )
    try expectEqual(
        parsed.classifyLocalModel(id: "new-local-chat-7b", capabilities: nil),
        .llm,
        "unlisted non-embedding model falls back to llm"
    )

    // Peer parsing (proxy + apiKey + nested timeouts/catalog ignored + flow list + env expansion)
    try expectEqual(parsed.peerOrder, ["m1-air", "lab-mini"])
    let m1Air = parsed.peers["m1-air"]
    try expectEqual(m1Air?.proxyURL.absoluteString, "http://100.64.0.42:8080", "trailing slash trimmed")
    try expectEqual(m1Air?.apiKey, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
    try expectEqual(m1Air?.models, ["lightonocr-3-0.8b", "lfm3-vl-2b", "qwen35-4b"])

    let labMini = parsed.peers["lab-mini"]
    try expectEqual(labMini?.proxyURL.absoluteString, "http://100.64.0.9:8080")
    try expectEqual(labMini?.apiKey, nil, "omitted apiKey parses as nil")
    try expectEqual(labMini?.models, ["phi4-mini", "whisper-small"])
}

private func testFileConfigLoaderReloadsOnModification() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appending(path: "llama-switcher-cfg-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let cfgURL = tempDir.appending(path: "config.yaml")
    let v1 = """
    groups:
      embeddings:
        swap: false
        members: [embeddinggemma-2]
    peers:
      m1-air:
        proxy: http://100.64.0.42:8080
        apiKey: "key-one"
    """
    try v1.write(to: cfgURL, atomically: true, encoding: .utf8)

    let loader = FileLlamaSwapConfigLoader(configURL: cfgURL)
    let first = loader.loadConfig()
    try expectEqual(first.peers["m1-air"]?.apiKey, "key-one")

    let v2 = """
    groups:
      embeddings:
        swap: false
        members: [embeddinggemma-2]
    peers:
      m1-air:
        proxy: http://100.64.0.42:8080
        apiKey: "key-two"
    """
    try v2.write(to: cfgURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(5)],
        ofItemAtPath: cfgURL.path
    )

    let second = loader.loadConfig()
    try expectEqual(second.peers["m1-air"]?.apiKey, "key-two", "reloads config when file mtime advances")
}

private func testPeerHealthRequestAndDecoding() throws {
    let authedPeer = PeerConfig(
        id: "m1-air",
        proxyURL: URL(string: "http://100.64.0.42:8080")!,
        apiKey: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        models: ["lfm3-vl-2b"]
    )
    let authedReq = PeerHealthClient.makeRunningRequest(peer: authedPeer, timeout: 2.0)
    try expectEqual(authedReq.url?.absoluteString, "http://100.64.0.42:8080/running")
    try expectEqual(authedReq.httpMethod, "GET")
    try expectEqual(authedReq.timeoutInterval, 2.0)
    try expectEqual(
        authedReq.value(forHTTPHeaderField: "Authorization"),
        "Bearer 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "Bearer auth header constructed when apiKey present"
    )
    try expectEqual(authedReq.value(forHTTPHeaderField: "User-Agent"), "LlamaSwitcher/2.1.0")

    let unauthedPeer = PeerConfig(
        id: "open-peer",
        proxyURL: URL(string: "http://127.0.0.1:9090")!,
        apiKey: nil
    )
    let unauthedReq = PeerHealthClient.makeRunningRequest(peer: unauthedPeer)
    try expectEqual(unauthedReq.value(forHTTPHeaderField: "Authorization"), nil, "no Authorization header without apiKey")

    // Decoding & formatting: Online · Idle
    let idleJSON = Data(#"{"running":[]}"#.utf8)
    let idleStatus = PeerHealthClient.decodePeerStatus(data: idleJSON, statusCode: 200)
    try expectEqual(idleStatus, .online(runningModels: []))
    try expectEqual(idleStatus.badgeText, "Online · Idle")
    try expect(idleStatus.isOnline)

    // Decoding & formatting: Online · lfm3-vl-2b
    let activeOneJSON = Data(#"{"running":[{"model":"lfm3-vl-2b","state":"ready","ttl":180}]}"#.utf8)
    let activeOneStatus = PeerHealthClient.decodePeerStatus(data: activeOneJSON, statusCode: 200)
    try expectEqual(activeOneStatus, .online(runningModels: ["lfm3-vl-2b"]))
    try expectEqual(activeOneStatus.badgeText, "Online · lfm3-vl-2b")
    try expectEqual(activeOneStatus.runningModelIDs, ["lfm3-vl-2b"])

    // Decoding & formatting: multiple active models on peer
    let activeTwoJSON = Data(
        #"{"running":[{"model":"lfm3-vl-2b","state":"ready"},{"model":"lightonocr-3-0.8b"}]}"#.utf8
    )
    let activeTwoStatus = PeerHealthClient.decodePeerStatus(data: activeTwoJSON, statusCode: 200)
    try expectEqual(activeTwoStatus.badgeText, "Online · 2 running")

    // Decoding & formatting: 403 forbidden (missing/bad Bearer token) & malformed JSON -> Offline
    let forbiddenJSON = Data(#"{"src":"llama-swap","error":{"message":"forbidden: operator not granted"}}"#.utf8)
    let forbiddenStatus = PeerHealthClient.decodePeerStatus(data: forbiddenJSON, statusCode: 403)
    try expectEqual(forbiddenStatus, .offline)
    try expectEqual(forbiddenStatus.badgeText, "Offline")
    try expect(!forbiddenStatus.isOnline)

    let badJSONStatus = PeerHealthClient.decodePeerStatus(data: Data("not-json".utf8), statusCode: 200)
    try expectEqual(badJSONStatus, .offline)
    try expectEqual(badJSONStatus.badgeText, "Offline")
}

@MainActor
private func testSimultaneousRunningReconciliation() async throws {
    let configYAML = """
    groups:
      embeddings:
        swap: false
        exclusive: false
        members:
          - embeddinggemma-2
      llm:
        swap: true
        exclusive: false
        members:
          - qwen4-35b-a3b
          - muse-glimmer-fast
    """
    let config = LlamaSwapConfig.parse(yaml: configYAML)

    let suiteName = "ai.abdelaziz.llama-switcher.multigroup.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let harness = try FixtureHarness()
    defer { harness.stop() }

    let store = SwitcherStore(
        gateway: GatewayClient(baseURL: harness.baseURL),
        memoryReader: StubMem(bytes: nil),
        configLoader: StaticConfigLoader(config),
        defaults: defaults
    )
    defer { store.stop() }

    store.start()
    try await waitForCondition("connected") {
        store.connectionState == .connected && !store.models.isEmpty
    }

    // Case 1: Simultaneous /running with embeddinggemma-2 AND qwen4-35b-a3b
    let bothRunningData = Data(
        #"""
        {"running":[
          {"model":"embeddinggemma-2","state":"ready","ttl":900,"name":"EmbeddingGemma 2 270M Q8_0"},
          {"model":"qwen4-35b-a3b","state":"ready","ttl":180,"name":"Qwen4 35B-A3B Standard"}
        ]}
        """#.utf8
    )
    let bothDecoded = try JSONDecoder().decode(RunningResponse.self, from: bothRunningData)
    store.applyRunningEntries(bothDecoded.running)

    try expectEqual(store.activeLLMModel?.id, "qwen4-35b-a3b", "LLM prioritized over alphabetical embeddinggemma-2")
    try expectEqual(store.activeModel?.id, "qwen4-35b-a3b", "activeModel prioritizes active LLM")
    try expectEqual(store.activeEmbeddingModels.map(\.id), ["embeddinggemma-2"], "embeddings tracked simultaneously")
    try expectEqual(store.loadedModels.count, 2, "both LLM and embeddings counted as loaded")
    try expectEqual(store.menuBarStatus, .ready("Qwen4"), "menu bar shows Qwen4, not EmbeddingGemma")
    try expectEqual(store.menuBarPresentation.symbolName, "cpu.fill")
    try expectEqual(store.menuBarPresentation.shortTitle, "Qwen4")
    try expectEqual(
        store.menuBarPresentation.tooltip,
        "Ready · Qwen4 · Embeddings: EmbeddingGemma running",
        "tooltip notes both active LLM and running embeddings"
    )
    try expect(!store.canLoadModel("qwen4-35b-a3b"), "already-ready LLM cannot be reloaded")
    try expect(!store.canLoadModel("embeddinggemma-2"), "already-ready embeddings model cannot be reloaded")
    try expect(store.canLoadModel("qwen4-cloudroom"), "stopped LLM remains loadable")

    let groupedBoth = store.groupedModels
    let localSectionBoth = groupedBoth.first { $0.section == .localModels }!
    let embSectionBoth = groupedBoth.first { $0.section == .embeddings }!
    try expectEqual(
        store.sectionHeaderBadge(for: .localModels, models: localSectionBoth.models),
        SectionHeaderBadge(text: "Running", tone: .active)
    )
    try expectEqual(
        store.sectionHeaderBadge(for: .embeddings, models: embSectionBoth.models),
        SectionHeaderBadge(text: "Running", tone: .active)
    )

    // Case 2: /running with embeddinggemma-2 ONLY (warm TTL after LanceDB, no chat LLM loaded)
    let embOnlyData = Data(
        #"""
        {"running":[
          {"model":"embeddinggemma-2","state":"ready","ttl":900,"name":"EmbeddingGemma 2 270M Q8_0"}
        ]}
        """#.utf8
    )
    let embOnlyDecoded = try JSONDecoder().decode(RunningResponse.self, from: embOnlyData)
    store.applyRunningEntries(embOnlyDecoded.running)

    try expectEqual(store.activeLLMModel, nil, "no LLM loaded when only embeddings running")
    try expectEqual(store.activeModel, nil, "activeModel nil when only embeddings running")
    try expectEqual(store.activeEmbeddingModels.map(\.id), ["embeddinggemma-2"])
    try expectEqual(store.menuBarStatus, .embeddingsOnly("EmbeddingGemma"))
    try expectEqual(store.menuBarPresentation.symbolName, "cpu", "outline cpu icon indicates idle LLM slot")
    try expectEqual(store.menuBarPresentation.shortTitle, "+emb", "subtle +emb indicator instead of chat LLM title")
    try expectEqual(store.menuBarPresentation.tooltip, "Idle · Embeddings: EmbeddingGemma running")
    try expect(store.canLoadModel("qwen4-35b-a3b"), "can load an LLM while embeddings is warm")
    try expect(!store.canLoadModel("embeddinggemma-2"), "running embeddings cannot be double-loaded")
    try expect(store.canUnloadModels, "can unload warm embeddings model")

    let groupedEmbOnly = store.groupedModels
    let localSectionIdle = groupedEmbOnly.first { $0.section == .localModels }!
    let embSectionWarm = groupedEmbOnly.first { $0.section == .embeddings }!
    try expectEqual(
        store.sectionHeaderBadge(for: .localModels, models: localSectionIdle.models),
        SectionHeaderBadge(text: "Idle", tone: .neutral)
    )
    try expectEqual(
        store.sectionHeaderBadge(for: .embeddings, models: embSectionWarm.models),
        SectionHeaderBadge(text: "Running", tone: .active)
    )

    // Case 3: Empty /running
    let emptyDecoded = try JSONDecoder().decode(RunningResponse.self, from: Data(#"{"running":[]}"#.utf8))
    store.applyRunningEntries(emptyDecoded.running)

    try expectEqual(store.activeLLMModel, nil)
    try expect(store.activeEmbeddingModels.isEmpty)
    try expectEqual(store.menuBarStatus, .idle)
    try expectEqual(store.menuBarPresentation.symbolName, "cpu")
    try expectEqual(store.menuBarPresentation.shortTitle, nil)
    try expect(!store.canUnloadModels)
}

@MainActor
private func testLiveMultiGroupAndPeerHealthIntegration() async throws {
    let localHarness = try FixtureHarness()
    defer { localHarness.stop() }

    let peerHarness = try FixtureHarness()
    defer { peerHarness.stop() }

    // Require Bearer token on mock M1 Air peer /running endpoint (matches live HTTP 403 behavior)
    let peerToken = "peer-bearer-token-m1-air"
    try await peerHarness.post("__test/require_auth", body: ["token": peerToken])

    let validConfig = LlamaSwapConfig(
        groups: [
            "embeddings": ModelGroupConfig(
                id: "embeddings",
                swap: false,
                exclusive: false,
                members: ["embeddinggemma-2", "nomic-embed-text"]
            ),
            "llm": ModelGroupConfig(
                id: "llm",
                swap: true,
                exclusive: false,
                members: ["qwen4-35b-a3b", "qwen4-cloudroom"]
            )
        ],
        groupOrder: ["embeddings", "llm"],
        peers: [
            "m1-air": PeerConfig(
                id: "m1-air",
                proxyURL: peerHarness.baseURL,
                apiKey: peerToken,
                models: ["lfm3-vl-2b"]
            )
        ],
        peerOrder: ["m1-air"]
    )

    // Verify PeerHealthClient rejects missing/wrong Bearer token as Offline
    let peerClient = PeerHealthClient(timeout: 1.5)
    let badPeer = PeerConfig(id: "m1-air", proxyURL: peerHarness.baseURL, apiKey: "wrong-key")
    let badStatus = await peerClient.probePeer(badPeer)
    try expectEqual(badStatus, .offline, "403 without valid Bearer key reports Offline")

    let suiteName = "ai.abdelaziz.llama-switcher.livepeer.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let localClient = GatewayClient(baseURL: localHarness.baseURL)
    let store = SwitcherStore(
        gateway: localClient,
        memoryReader: StubMem(bytes: 536_870_912),
        configLoader: StaticConfigLoader(validConfig),
        peerProber: peerClient,
        defaults: defaults,
        telemetryInterval: .milliseconds(100)
    )
    defer { store.stop() }

    store.start()
    try await waitForCondition("connected and initial peer probe completed") {
        store.connectionState == .connected && store.peerStatus(for: "m1-air") == .online(runningModels: [])
    }

    let peerSectionModels = store.groupedModels.first { $0.section == .peer("m1-air") }?.models ?? []
    try expect(!peerSectionModels.isEmpty, "Peer: m1-air models present")
    try expectEqual(
        store.sectionHeaderBadge(for: .peer("m1-air"), models: peerSectionModels),
        SectionHeaderBadge(text: "Online · Idle", tone: .onlineIdle)
    )

    // Load embeddinggemma-2 first, then qwen4-35b-a3b: both remain ready simultaneously on server & client
    store.loadModel("embeddinggemma-2")
    try await waitForCondition("embeddinggemma-2 ready") {
        store.activeEmbeddingModels.first?.id == "embeddinggemma-2" && store.pendingOperation == nil
    }
    try expectEqual(store.menuBarStatus, .embeddingsOnly("EmbeddingGemma"))

    store.loadModel("qwen4-35b-a3b")
    try await waitForCondition("qwen4-35b-a3b ready alongside embeddinggemma-2") {
        store.activeLLMModel?.id == "qwen4-35b-a3b" && store.pendingOperation == nil
    }
    try expectEqual(store.activeEmbeddingModels.map(\.id), ["embeddinggemma-2"], "embeddings NOT swapped out by LLM load")
    try expectEqual(store.menuBarStatus, .ready("Qwen4"))

    // Verify GatewayClient.fetchRunning() decodes both running entries from /running
    let runningNow = try await localClient.fetchRunning()
    try expectEqual(Set(runningNow.map(\.model)), ["embeddinggemma-2", "qwen4-35b-a3b"])

    // Unload only qwen4-35b-a3b -> menu bar falls back to .embeddingsOnly("EmbeddingGemma")
    store.unloadModel("qwen4-35b-a3b")
    try await waitForCondition("qwen4 unloaded while embeddings stays warm") {
        store.activeLLMModel == nil && store.pendingOperation == nil
    }
    try expectEqual(store.activeEmbeddingModels.map(\.id), ["embeddinggemma-2"])
    try expectEqual(store.menuBarStatus, .embeddingsOnly("EmbeddingGemma"))

    // Simulate lfm3-vl-2b becoming active on M1 Air peer -> badge transitions to Online · lfm3-vl-2b
    try await peerHarness.post(
        "__test/set_running",
        body: ["running": [["model": "lfm3-vl-2b", "state": "ready"]]]
    )
    await store.refreshPeers()
    try expectEqual(store.peerStatus(for: "m1-air"), .online(runningModels: ["lfm3-vl-2b"]))
    try expectEqual(
        store.sectionHeaderBadge(for: .peer("m1-air"), models: peerSectionModels),
        SectionHeaderBadge(text: "Online · lfm3-vl-2b", tone: .active)
    )
    let peerModel = try {
        guard let found = store.models.first(where: { $0.id == "m1-air/lfm3-vl-2b" }) else {
            throw TestFailure(message: "m1-air/lfm3-vl-2b missing")
        }
        return found
    }()
    try expect(store.isPeerModelRunning(peerModel), "m1-air/lfm3-vl-2b matched against peer /running lfm3-vl-2b")

    // Stop peer server -> badge transitions to Offline within 2s probe timeout
    peerHarness.stop()
    await store.refreshPeers()
    try expectEqual(store.peerStatus(for: "m1-air"), .offline)
    try expectEqual(
        store.sectionHeaderBadge(for: .peer("m1-air"), models: peerSectionModels),
        SectionHeaderBadge(text: "Offline", tone: .offline)
    )
    try expect(!store.isPeerModelRunning(peerModel), "offline peer clears running highlight")
}

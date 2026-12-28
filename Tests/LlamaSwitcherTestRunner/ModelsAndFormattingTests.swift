import Foundation
import LlamaSwitcherCore

func runModelsAndFormattingTests() async throws {
    // Section grouping
    let embedModel = ModelInfo(
        id: "nomic-embed-text",
        name: "Nomic Embed Text v1.5",
        description: "",
        state: .stopped,
        unlisted: false,
        aliases: [],
        capabilities: ModelCapabilities(vision: true, functionCalling: false, embeddings: true),
        contextLength: 2048
    )
    try expectEqual(embedModel.section, .embeddings, "embeddings wins over vision")

    let visionModel = ModelInfo(
        id: "qwen4-35b-a3b",
        name: "Qwen4 35B-A3B Standard",
        description: "",
        state: .ready,
        unlisted: false,
        aliases: ["qwen4-standard"],
        capabilities: ModelCapabilities(vision: true, functionCalling: true, embeddings: false),
        contextLength: 65536
    )
    try expectEqual(visionModel.section, .localModels, "vision LLM belongs to Local Models section")
    try expectEqual(visionModel.section.title, "Local Models")
    try expectEqual(visionModel.capabilityBadges, ["Vision", "Tools", "64K"], "vision+tools+64K badges")
    try expect(visionModel.isLoaded, "ready model isLoaded")
    try expect(!visionModel.isBusy, "ready model not busy")

    let chatModel = ModelInfo(
        id: "qwen4-cloudroom",
        name: "Qwen4 35B-A3B Cloudroom 3-bit",
        description: "Cloudroom IQ3_S weights; 65536-token text context; Q4_0 KV cache.",
        state: .starting,
        unlisted: false,
        aliases: ["qwen4", "cloudroom"],
        capabilities: ModelCapabilities(vision: false, functionCalling: true, embeddings: false),
        contextLength: nil
    )
    try expectEqual(chatModel.section, .localModels, "chat LLM belongs to Local Models section")
    try expectEqual(chatModel.contextBadge, "64K", "context fallback from description")
    try expect(chatModel.isBusy, "starting model isBusy")

    // shortBarLabel
    try expectEqual(Formatters.shortBarLabel(name: "Qwen4 35B-A3B Standard", id: "qwen4-35b-a3b", aliases: ["qwen4-standard"]), "Qwen4")
    try expectEqual(Formatters.shortBarLabel(name: "Qwen4 35B-A3B Cloudroom 3-bit", id: "qwen4-cloudroom", aliases: ["qwen4", "cloudroom"]), "Qwen4")
    try expectEqual(Formatters.shortBarLabel(name: "Muse Glimmer 1.5 30B", id: "muse-glimmer-1.5-30b", aliases: ["glimmer"]), "Glimmer")
    try expectEqual(Formatters.shortBarLabel(name: "Qwen3.5 4B", id: "qwen35-4b", aliases: ["fast"]), "Qwen3.5 4B")
    try expectEqual(Formatters.shortBarLabel(name: "Gemma 4 12B QAT", id: "gemma4-12b", aliases: []), "Gemma 4")
    try expectEqual(Formatters.shortBarLabel(name: "Nomic Embed Text v1.5", id: "nomic-embed-text", aliases: []), "Nomic")
    try expectEqual(Formatters.shortBarLabel(name: "EmbeddingGemma 2 270M Q8_0", id: "embeddinggemma-2", aliases: []), "EmbeddingGemma")
    try expectEqual(Formatters.shortBarLabel(name: nil, id: "very-long-custom-model-identifier", aliases: []), "very-long-cust")
    try expect(Formatters.shortBarLabel(name: nil, id: "very-long-custom-model-identifier", aliases: []).count <= 14)

    // contextBadge
    try expectEqual(Formatters.contextBadge(tokens: 65536, description: nil), "64K")
    try expectEqual(Formatters.contextBadge(tokens: 32768, description: nil), "32K")
    try expectEqual(Formatters.contextBadge(tokens: 24576, description: nil), "24K")
    try expectEqual(Formatters.contextBadge(tokens: 2048, description: nil), "2K")
    try expectEqual(Formatters.contextBadge(tokens: nil, description: "Qwen3.5-9B Q4_K_M with F16 vision projector; 32768-token context."), "32K")
    try expectEqual(Formatters.contextBadge(tokens: nil, description: ""), nil)

    // Telemetry edge cases (Review Focus #4)
    try expectEqual(Formatters.speedSummary(nil), "—")
    try expectEqual(Formatters.speedSummary(0), "—")
    try expectEqual(Formatters.speedSummary(-1), "—")
    try expectEqual(Formatters.speedSummary(.nan), "—")
    try expectEqual(Formatters.speedSummary(14.94), "14.9 tok/s")

    try expectEqual(Formatters.cpuSummary(nil), "—")
    try expectEqual(Formatters.cpuSummary(.nan), "—")
    try expectEqual(Formatters.cpuSummary(16.4), "16%")

    try expectEqual(Formatters.memorySummary(used: nil, total: nil), "—")
    try expectEqual(Formatters.memorySummary(used: 19_327_352_832, total: 25_769_803_776), "18.0 / 24 GB")
    try expectEqual(Formatters.gigabytes(12_884_901_888), "12.0 GB")

    // MenuBarPresentation
    let idlePres = Formatters.menuBarPresentation(status: .idle, showModelLabel: true)
    try expectEqual(idlePres.symbolName, "cpu")
    try expectEqual(idlePres.shortTitle, nil)

    let readyWithLabel = Formatters.menuBarPresentation(status: .ready("Qwen4"), showModelLabel: true)
    try expectEqual(readyWithLabel.symbolName, "cpu.fill")
    try expectEqual(readyWithLabel.shortTitle, "Qwen4")

    let readyNoLabel = Formatters.menuBarPresentation(status: .ready("Qwen4"), showModelLabel: false)
    try expectEqual(readyNoLabel.symbolName, "cpu.fill")
    try expectEqual(readyNoLabel.shortTitle, nil)

    let pausedPres = Formatters.menuBarPresentation(status: .paused, showModelLabel: true)
    try expectEqual(pausedPres.symbolName, "pause.circle")
    try expectEqual(pausedPres.shortTitle, nil)

    let offlinePres = Formatters.menuBarPresentation(status: .offline("llama-swap offline"), showModelLabel: true)
    try expectEqual(offlinePres.symbolName, "exclamationmark.triangle")
    try expectEqual(offlinePres.tooltip, "llama-swap offline")

    // Final Review Important #2: distinct tooltips for unloading, pausing, resuming
    let unloadPres = Formatters.menuBarPresentation(status: .unloading("Qwen4"), showModelLabel: true)
    try expectEqual(unloadPres.tooltip, "Unloading Qwen4…")
    let pausingPres = Formatters.menuBarPresentation(status: .pausing, showModelLabel: true)
    try expectEqual(pausingPres.tooltip, "Pausing inference…")
    let resumingPres = Formatters.menuBarPresentation(status: .resuming, showModelLabel: true)
    try expectEqual(resumingPres.tooltip, "Resuming inference…")

    // Final Review Important #4: live elapsed seconds advances from timestamp even when elapsedMs == 0
    let startDate = Date(timeIntervalSince1970: 1_798_270_000)
    let iso = ISO8601DateFormatter()
    let reqWithZeroElapsed = InflightRequest(
        id: "r1",
        model: "qwen4-35b-a3b",
        reqPath: "/v1/chat/completions",
        timestamp: iso.string(from: startDate),
        elapsedMs: 0
    )
    let liveSecs = Formatters.liveElapsedSeconds(
        for: reqWithZeroElapsed,
        now: startDate.addingTimeInterval(4.5)
    )
    try expect(liveSecs >= 4.4 && liveSecs <= 4.6, "live elapsed advances from timestamp, got \(liveSecs)")

    // Final Review Critical #1: popover dismissal policy for .applicationDefined popover
    try expectEqual(
        PopoverTogglePolicy.actionOnStatusButtonLeftClick(isPopoverShown: true),
        .close,
        "clicking menu bar icon while popover shown closes it without reopening"
    )
    try expectEqual(
        PopoverTogglePolicy.actionOnStatusButtonLeftClick(isPopoverShown: false),
        .open,
        "clicking menu bar icon while popover hidden opens it"
    )
    try expectEqual(
        PopoverTogglePolicy.shouldDismissOnLocalMouseDown(isPopoverShown: true, isInsidePopover: false, isInsideStatusButton: false),
        true,
        "clicking outside popover and status button dismisses"
    )
    try expectEqual(
        PopoverTogglePolicy.shouldDismissOnLocalMouseDown(isPopoverShown: true, isInsidePopover: false, isInsideStatusButton: true),
        false,
        "clicking status button lets button action toggle cleanly without double-bounce"
    )
    try expectEqual(
        PopoverTogglePolicy.shouldDismissOnLocalMouseDown(isPopoverShown: true, isInsidePopover: true, isInsideStatusButton: false),
        false,
        "clicking inside popover stays open"
    )

    // Unknown state decodes safely
    let rawJSON = #"{"id":"m1","name":"Test","state":"weird_new_state","capabilities":{"function_calling":true},"context_length":32768}"#
    let decoded = try JSONDecoder().decode(ModelInfo.self, from: Data(rawJSON.utf8))
    try expectEqual(decoded.state, .unknown)
    try expectEqual(decoded.unlisted, false)
    try expectEqual(decoded.aliases, [])
    try expectEqual(decoded.capabilities?.functionCalling, true)
    try expectEqual(decoded.contextLength, 32768)
    try expectEqual(decoded.isPeer, false, "local model isPeer == false")

    // Remote peer model decoding & grouping (v2.0.1 / v2.1.0)
    let peerJSON = #"{"id":"m1-air/lfm3-vl-2b","name":"LFM3-VL 2B","state":"","peerID":"m1-air","capabilities":{"vision":true},"context_length":16384}"#
    let peerModel = try JSONDecoder().decode(ModelInfo.self, from: Data(peerJSON.utf8))
    try expectEqual(peerModel.peerID, "m1-air")
    try expectEqual(peerModel.remoteModelID, "lfm3-vl-2b")
    try expectEqual(peerModel.isPeer, true, "remote peer detected")
    try expectEqual(peerModel.section, .peer("m1-air"), "peer models group into per-peer section")
    try expectEqual(peerModel.section.title, "Peer: m1-air")
    try expectEqual(peerModel.capabilityBadges, ["m1-air", "Vision", "16K"], "peer badge leads capability badges")
    try expectEqual(LlamaSwitcherVersion.current, "2.1.0")
}

import LlamaSwitcherCore
import SwiftUI

struct StatusCardView: View {
    let store: SwitcherStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                stateIndicator
                VStack(alignment: .leading, spacing: 2) {
                    Text(primaryTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if store.connectionState.isConnected {
                    pauseButton
                } else {
                    retryButton
                }
            }

            if !store.inflight.isEmpty {
                VStack(spacing: 6) {
                    ForEach(store.inflight) { request in
                        InflightRowView(
                            request: request,
                            modelLabel: store.shortLabel(forModelID: request.model),
                            onCancel: { store.cancelInflight(request.id) }
                        )
                    }
                }
            }

            if let error = store.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        store.dismissError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.5)
                )
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private var stateIndicator: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(dotColor.opacity(0.16))
                .frame(width: 22, height: 22)
            if isAnimatingProgress {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
            }
        }
    }

    private var isAnimatingProgress: Bool {
        if case .connecting = store.connectionState { return true }
        if store.pendingOperation != nil { return true }
        return store.models.contains(where: { $0.isBusy })
    }

    private var dotColor: Color {
        switch store.connectionState {
        case .connecting:
            return .secondary
        case .offline:
            return .red
        case .connected:
            if store.pauseState.paused { return .orange }
            if !store.inflight.isEmpty || store.pendingOperation != nil || store.models.contains(where: { $0.isBusy }) {
                return .orange
            }
            if store.activeLLMModel?.isLoaded == true { return .green }
            if store.activeEmbeddingModels.contains(where: \.isLoaded) { return .teal }
            return .secondary
        }
    }

    private var primaryTitle: String {
        switch store.connectionState {
        case .connecting:
            return "Connecting to llama-swap…"
        case .offline:
            return "Gateway Offline"
        case .connected:
            if let op = store.pendingOperation {
                return op.statusTitle
            }
            if store.pauseState.paused {
                return "Inference Paused"
            }
            if let active = store.activeLLMModel {
                return active.displayName
            }
            if !store.activeEmbeddingModels.isEmpty {
                return "Local Models · Idle"
            }
            return "Idle · 0 GB in use"
        }
    }

    private var subtitle: String {
        switch store.connectionState {
        case .connecting:
            return store.baseURL.host() ?? "127.0.0.1"
        case .offline(let reason):
            return reason
        case .connected:
            if let op = store.pendingOperation {
                return op.statusSubtitle
            }
            if store.pauseState.paused {
                return "Local models unloaded & locked"
            }
            let embeddingsReady = store.activeEmbeddingModels.contains(where: \.isLoaded)
            if let active = store.activeLLMModel {
                if active.state == .starting { return "Loading into memory…" }
                if active.state == .stopping { return "Unloading…" }
                if !store.inflight.isEmpty {
                    let count = store.inflight.count
                    return count == 1 ? "Generating · 1 active request" : "Generating · \(count) active requests"
                }
                let embNote = embeddingsReady ? " · Embeddings running" : ""
                if let rss = store.performance.modelRSSBytes {
                    return "Ready · \(Formatters.gigabytes(rss)) model RAM\(embNote)"
                }
                return "Ready · \(active.id)\(embNote)"
            }
            if let emb = store.activeEmbeddingModels.first {
                if emb.state == .starting { return "Embeddings · Loading \(emb.shortBarLabel)…" }
                if emb.state == .stopping { return "Embeddings · Unloading \(emb.shortBarLabel)…" }
                if let rss = store.performance.modelRSSBytes, rss > 0 {
                    return "Embeddings: \(emb.shortBarLabel) · Running (\(Formatters.gigabytes(rss)))"
                }
                return "Embeddings: \(emb.shortBarLabel) · Running"
            }
            let total = store.groupedModels.reduce(0) { $0 + $1.models.count }
            return total == 0 ? "No models configured" : "\(total) models ready on demand"
        }
    }

    private var pauseButton: some View {
        let isPaused = store.pauseState.paused
        return Button {
            store.togglePause()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 9, weight: .semibold))
                Text(isPaused ? "Resume" : "Pause")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .foregroundStyle(isPaused ? Color.white : Color.primary)
            .background(
                isPaused ? Color.orange : Color.primary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .disabled(!store.canTogglePause)
        .opacity(store.canTogglePause ? 1 : 0.45)
        .help(isPaused ? "Resume local inference in llama-swap" : "Unload models and pause local inference")
    }

    private var retryButton: some View {
        Button {
            store.retryConnection()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                Text("Retry")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Color.primary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct InflightRowView: View {
    let request: InflightRequest
    let modelLabel: String
    let onCancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(modelLabel)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    Text(elapsedText(at: context.date))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Button("Cancel", action: onCancel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Color.red.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                    )
                    .buttonStyle(.plain)
                    .help("Cancel in-flight request \(request.id)")
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }

    private func elapsedText(at now: Date) -> String {
        let secs = Formatters.liveElapsedSeconds(for: request, now: now)
        if request.reqPath.isEmpty {
            return String(format: "%.1fs elapsed", secs)
        }
        return String(format: "%@ · %.1fs", request.reqPath, secs)
    }
}

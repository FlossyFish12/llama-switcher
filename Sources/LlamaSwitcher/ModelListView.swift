import AppKit
import LlamaSwitcherCore
import Observation
import SwiftUI

@MainActor
@Observable
final class ModelHoverState {
    var hoveredModelID: String?
}

struct ModelListView: View {
    let store: SwitcherStore
    let hoverState: ModelHoverState

    var body: some View {
        let groups = store.groupedModels
        if groups.isEmpty {
            VStack(spacing: 4) {
                Text(store.connectionState.isConnected ? "No models configured" : "Waiting for gateway")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                if !store.connectionState.isConnected {
                    Text(store.baseURL.absoluteString)
                        .font(.system(size: 10).monospaced())
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(groups, id: \.section) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .center, spacing: 6) {
                                Text(group.section.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                if let badge = store.sectionHeaderBadge(for: group.section, models: group.models) {
                                    SectionStatusBadgeView(badge: badge)
                                }
                            }
                            .padding(.horizontal, 6)

                            if !group.models.isEmpty {
                                VStack(spacing: 2) {
                                    ForEach(group.models) { model in
                                        ModelRowView(model: model, store: store, hoverState: hoverState)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 336)
        }
    }
}

private struct ModelRowView: View {
    let model: ModelInfo
    let store: SwitcherStore
    let hoverState: ModelHoverState

    private var isHovered: Bool { hoverState.hoveredModelID == model.id }
    private var isActive: Bool { model.state == .ready }
    private var isStarting: Bool { model.state == .starting }
    private var isStopping: Bool { model.state == .stopping }
    private var isModelPaused: Bool { store.pauseState.models[model.id] == true }
    private var isPeerRunning: Bool { store.isPeerModelRunning(model) }
    private var isPeerOffline: Bool { model.isPeer && store.peerStatus(for: model.peerID) == .offline }

    private var canClickLoad: Bool {
        store.canLoadModel(model.id)
    }

    var body: some View {
        HStack(spacing: 8) {
            statusGlyph
                .frame(width: 14, height: 14)

            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName)
                    .font(.system(size: 12.5, weight: (isActive || isPeerRunning) ? .semibold : .regular))
                    .foregroundStyle(titleForeground)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !model.capabilityBadges.isEmpty || !model.aliases.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(model.capabilityBadges, id: \.self) { badge in
                            CapabilityBadge(label: badge, isPeerBadge: model.isPeer && badge == model.peerID)
                        }
                        if let firstAlias = model.aliases.first {
                            Text(firstAlias)
                                .font(.system(size: 9.5).monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }

            Spacer(minLength: 6)

            if isHovered {
                Button {
                    copyToPasteboard(model.id, label: "Copied \(model.id)")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .help("Copy model ID (\(model.id))")
            }

            if model.isPeer {
                if isHovered {
                    Text("Copy ID")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Color.teal.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                        )
                } else if isPeerRunning {
                    Text("Running")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Color.green.opacity(0.13),
                            in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                        )
                }
            } else if isActive {
                Button("Unload") {
                    store.unloadModel(model.id)
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                )
                .buttonStyle(.plain)
                .disabled(!store.canUnloadModels)
                .opacity(store.canUnloadModels ? 1 : 0.45)
            } else if isModelPaused {
                Text("Paused")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Color.orange.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                    )
            } else if isHovered && canClickLoad {
                Text("Load")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Color.accentColor.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                    )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder((isActive || isPeerRunning) ? Color.green.opacity(0.28) : Color.clear, lineWidth: 0.5)
        )
        .onHover { hovering in
            if hovering {
                hoverState.hoveredModelID = model.id
            } else if hoverState.hoveredModelID == model.id {
                hoverState.hoveredModelID = nil
            }
        }
        .onTapGesture {
            if model.isPeer {
                copyToPasteboard(model.id, label: "Copied \(model.id)")
            } else if canClickLoad {
                store.loadModel(model.id)
            }
        }
        .contextMenu {
            if !model.isPeer {
                if isActive {
                    Button("Unload \(model.displayName)") {
                        store.unloadModel(model.id)
                    }
                    .disabled(!store.canUnloadModels)
                } else {
                    Button("Load \(model.displayName)") {
                        store.loadModel(model.id)
                    }
                    .disabled(!canClickLoad)
                }
                Divider()
            }
            Button("Copy Model ID (\(model.id))") {
                copyToPasteboard(model.id, label: "Copied \(model.id)")
            }
            Button("Copy OpenCode ID (local-gateway/\(model.id))") {
                let openCodeID = "local-gateway/\(model.id)"
                copyToPasteboard(openCodeID, label: "Copied OpenCode ID")
            }
            ForEach(model.aliases, id: \.self) { alias in
                Button("Copy Alias (\(alias))") {
                    copyToPasteboard(alias, label: "Copied alias \(alias)")
                }
            }
        }
        .help(rowTooltip)
    }

    private var titleForeground: Color {
        if model.isPeer {
            return isPeerOffline ? .secondary : .primary
        }
        return (isActive || canClickLoad) ? .primary : .secondary
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if model.isPeer {
            if isPeerRunning {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
            } else if isPeerOffline {
                Image(systemName: "network.slash")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "network")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.teal)
            }
        } else if isStarting || isStopping {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.65)
        } else if isActive {
            Circle()
                .fill(Color.green)
                .frame(width: 7, height: 7)
        } else {
            Circle()
                .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1)
                .frame(width: 7, height: 7)
        }
    }

    private var rowBackground: Color {
        if isActive || isPeerRunning {
            return Color.green.opacity(isHovered ? 0.14 : 0.09)
        }
        if isHovered && (canClickLoad || model.isPeer) {
            return Color.primary.opacity(0.07)
        }
        return Color.clear
    }

    private var rowTooltip: String {
        var parts = [model.id]
        if let desc = model.description, !desc.isEmpty {
            parts.append(desc)
        }
        return parts.joined(separator: " — ")
    }

    private func copyToPasteboard(_ text: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        store.recordCopied(label)
    }
}

private struct SectionStatusBadgeView: View {
    let badge: SectionHeaderBadge

    var body: some View {
        Text(badge.text)
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(foreground)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(background, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.5)
            )
            .lineLimit(1)
    }

    private var foreground: Color {
        switch badge.tone {
        case .active: return .green
        case .onlineIdle: return .teal
        case .offline: return .red
        case .neutral: return .secondary
        }
    }

    private var background: Color {
        switch badge.tone {
        case .active: return Color.green.opacity(0.13)
        case .onlineIdle: return Color.teal.opacity(0.13)
        case .offline: return Color.red.opacity(0.11)
        case .neutral: return Color.primary.opacity(0.06)
        }
    }

    private var border: Color {
        switch badge.tone {
        case .active: return Color.green.opacity(0.28)
        case .onlineIdle: return Color.teal.opacity(0.28)
        case .offline: return Color.red.opacity(0.24)
        case .neutral: return Color.primary.opacity(0.09)
        }
    }
}

private struct CapabilityBadge: View {
    let label: String
    var isPeerBadge: Bool = false

    var body: some View {
        Text(label)
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(foreground)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(background, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
    }

    private var foreground: Color {
        if isPeerBadge { return .teal }
        switch label {
        case "Vision": return .blue
        case "Tools": return .purple
        default: return .secondary
        }
    }

    private var background: Color {
        if isPeerBadge { return Color.teal.opacity(0.14) }
        switch label {
        case "Vision": return Color.blue.opacity(0.12)
        case "Tools": return Color.purple.opacity(0.12)
        default: return Color.primary.opacity(0.07)
        }
    }
}

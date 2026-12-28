import AppKit
import LlamaSwitcherCore
import SwiftUI

struct FooterBarView: View {
    let store: SwitcherStore
    let onOpenWebUI: () -> Void
    let onEditConfig: () -> Void
    let onOpenLogs: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            if let feedback = store.copiedFeedback {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.green)
                    Text(feedback)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Color.green.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
                .transition(.opacity)
            }

            HStack(spacing: 4) {
                if !store.loadedModels.isEmpty {
                    footerAction(
                        icon: "eject",
                        label: store.loadedModels.count > 1 ? "Unload All" : "Unload",
                        disabled: !store.canUnloadModels,
                        action: { store.unloadActive() }
                    )
                }

                footerAction(icon: "globe", label: "Web UI", action: onOpenWebUI)
                footerAction(icon: "slider.horizontal.3", label: "Config", action: onEditConfig)
                footerAction(icon: "doc.text", label: "Logs", action: onOpenLogs)

                Spacer(minLength: 4)

                Button {
                    store.toggleMenuBarLabel()
                } label: {
                    Image(systemName: store.showMenuBarLabel ? "tag.fill" : "tag")
                        .font(.system(size: 11))
                        .foregroundStyle(store.showMenuBarLabel ? Color.primary : Color.secondary)
                        .padding(5)
                        .background(
                            Color.primary.opacity(store.showMenuBarLabel ? 0.08 : 0.0),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(store.showMenuBarLabel ? "Hide model name in menu bar" : "Show model name in menu bar")

                Button(action: onQuit) {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(5)
                }
                .buttonStyle(.plain)
                .help("Quit LlamaSwitcher")
            }
        }
    }

    private func footerAction(
        icon: String,
        label: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

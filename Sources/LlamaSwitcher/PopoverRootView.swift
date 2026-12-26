import LlamaSwitcherCore
import SwiftUI

struct PopoverRootView: View {
    let store: SwitcherStore
    let hoverState: ModelHoverState
    let onOpenWebUI: () -> Void
    let onEditConfig: () -> Void
    let onOpenLogs: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            StatusCardView(store: store)
            TelemetryStripView(store: store)

            Divider()
                .opacity(0.5)

            ModelListView(store: store, hoverState: hoverState)

            Divider()
                .opacity(0.5)

            FooterBarView(
                store: store,
                onOpenWebUI: onOpenWebUI,
                onEditConfig: onEditConfig,
                onOpenLogs: onOpenLogs,
                onQuit: onQuit
            )
        }
        .padding(12)
        .frame(width: 348)
    }
}

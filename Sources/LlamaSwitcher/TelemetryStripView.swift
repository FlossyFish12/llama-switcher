import LlamaSwitcherCore
import SwiftUI

struct TelemetryStripView: View {
    let store: SwitcherStore

    var body: some View {
        HStack(spacing: 6) {
            metricCard(
                label: "Memory",
                value: Formatters.memorySummary(
                    used: store.performance.enabled ? store.performance.memoryUsedBytes : nil,
                    total: store.performance.enabled ? store.performance.memoryTotalBytes : nil
                ),
                sublabel: modelRSSSublabel
            )
            metricCard(
                label: "CPU",
                value: Formatters.cpuSummary(store.performance.enabled ? store.performance.cpuPercent : nil),
                sublabel: store.performance.enabled ? "Host avg" : "Monitor off"
            )
            metricCard(
                label: "Last Speed",
                value: Formatters.speedSummary(store.latestActivity?.tokensPerSecond),
                sublabel: speedSublabel
            )
        }
    }

    private var modelRSSSublabel: String {
        if let rss = store.performance.modelRSSBytes, rss > 0 {
            return "Model \(Formatters.gigabytes(rss))"
        }
        return "0 GB model"
    }

    private var speedSublabel: String {
        guard let sample = store.latestActivity, !sample.model.isEmpty else {
            return "No runs yet"
        }
        let name = store.shortLabel(forModelID: sample.model)
        if let pp = sample.promptPerSecond, pp.isFinite, pp > 0 {
            return "\(name) · \(Int(pp.rounded())) pp/s"
        }
        return name
    }

    private func metricCard(label: String, value: String, sublabel: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(sublabel)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }
}

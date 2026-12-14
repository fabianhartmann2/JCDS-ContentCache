import SwiftUI
import WidgetKit

struct CacheMetricWidgetView: View {
    let entry: CacheWidgetEntry<CacheWidgetMetric>

    var body: some View {
        let choice = entry.choice
        let value = entry.snapshot.flatMap { choice.value($0) }
        VStack(alignment: .leading, spacing: 3) {
            CacheWidgetGlyph(symbol: choice.icon, compact: false)
            Spacer(minLength: 3)
            Text(choice.rawValue)
                .font(.caption.weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.8)
            Text(value ?? "—")
                .font(.system(size: 30, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.55)
            Text(choice.context)
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 3)
            if choice.usesPeriod, value != nil {
                Text(entry.period.label)
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if value == nil, entry.snapshot != nil {
                Text("Keine Messwerte")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            WidgetFreshnessLabel(text: entry.freshness, stale: entry.stale)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(choice.rawValue)
        .accessibilityValue([value ?? "Keine Messwerte", choice.context,
                             choice.usesPeriod ? entry.period.label : nil, entry.freshness]
            .compactMap { $0 }.joined(separator: ", "))
    }
}

struct CacheWidgetBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(.background)
            .overlay {
                LinearGradient(colors: [.blue.opacity(colorScheme == .dark ? 0.10 : 0.055), .clear],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
            }
    }
}

struct CacheWidgetGlyph: View {
    let symbol: String
    var compact = true

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: compact ? 12 : 15, weight: .semibold))
            .foregroundStyle(.blue)
            .widgetAccentable()
            .frame(width: compact ? 24 : 28, height: compact ? 24 : 28)
            .background(.blue.opacity(0.12), in: .rect(cornerRadius: 7))
            .accessibilityHidden(true)
    }
}

struct WidgetFreshnessLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    let stale: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(stale ? warning : .secondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.85)
    }

    private var warning: Color {
        colorScheme == .dark ? .orange : Color(red: 0.58, green: 0.29, blue: 0.02)
    }
}

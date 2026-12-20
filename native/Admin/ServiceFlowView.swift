import SwiftUI

enum ServiceNode: String, CaseIterable, Identifiable {
    case clients, gateway, cache, helper, api, cloud

    var id: Self { self }

    var title: String {
        switch self {
        case .clients: "Verwaltete Macs"
        case .gateway: "Gateway"
        case .cache: "Lokaler Cache"
        case .helper: "Helper"
        case .api: "Jamf Pro API"
        case .cloud: "Jamf Cloud (JCDS)"
        }
    }

    var symbol: String {
        switch self {
        case .clients: "laptopcomputer"
        case .gateway: "network"
        case .cache: "internaldrive"
        case .helper: "arrow.down.to.line"
        case .api: "link"
        case .cloud: "icloud.and.arrow.down"
        }
    }

    var role: String {
        switch self {
        case .clients: "Paketabrufe über HTTPS"
        case .gateway: "Liefert Pakete an Clients"
        case .cache: "Verifizierte lokale Pakete"
        case .helper: "Löst Pakete auf und lädt sie nach"
        case .api: "Liefert die signierte Paket-URL"
        case .cloud: "Quelle der Paketdateien"
        }
    }
}

struct ServiceReading {
    let text: String
    var state: ServiceStateLabel.State? = nil
}

struct ServiceFlowView: View {
    @Binding var selection: ServiceNode
    let reading: (ServiceNode) -> ServiceReading
    let acceptsClients: Bool
    let helperAvailable: Bool
    let hasActiveFill: Bool
    let jamfObserved: Bool

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        GeometryReader { proxy in
            let layout = FlowLayout(width: proxy.size.width - 36)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    drawConnections(in: context, layout: layout)
                }
                .accessibilityHidden(true)
                ForEach(FlowLayout.Route.allCases, id: \.self) { route in
                    routeLabel(route, at: layout.label(route))
                }

                ForEach(ServiceNode.allCases) { node in
                    let box = layout.box(node)
                    FlowNodeButton(node: node, reading: reading(node), compact: box.width < 167,
                                   selected: selection == node) {
                        selection = node
                    }
                    .frame(width: box.width, height: box.height)
                    .position(x: box.midX, y: box.midY)
                }
            }
            .padding(.horizontal, 18)
        }
        .frame(height: 304)
        .background(.quaternary.opacity(0.22), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Paketverteilung. Das Gateway liefert lokale Treffer über HTTPS. Bei einem Cache-Miss fragt der Helper die Jamf Pro API ab, lädt das Paket von JCDS und speichert es nach der Prüfung.")
    }

    private enum RouteStyle {
        case local, upstream

        var color: Color {
            switch self {
            case .local: .blue
            case .upstream: .indigo
            }
        }
    }

    private func routeLabel(_ route: FlowLayout.Route, at location: CGPoint) -> some View {
        Text(route.title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(6)
            .contentShape(.rect)
            .help(route.explanation)
            .fixedSize()
            .position(location)
            .accessibilityHidden(true)
    }

    private func drawConnections(in context: GraphicsContext, layout: FlowLayout) {
        let clients = layout.box(.clients)
        let gateway = layout.box(.gateway)
        let cache = layout.box(.cache)
        let helper = layout.box(.helper)
        let api = layout.box(.api)
        let cloud = layout.box(.cloud)

        func draw(_ path: Path, style: RouteStyle, active: Bool, bidirectional: Bool = false,
                  from start: CGPoint, to end: CGPoint, startAngle: Double = 0, endAngle: Double = 0) {
            let tint = active ? style.color.opacity(0.8) : Color.secondary.opacity(0.37)
            let width = differentiateWithoutColor && active ? 2.0 : 1.35
            context.stroke(path, with: .color(tint),
                           style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round,
                                              dash: style == .upstream ? [4, 3] : []))
            func arrow(at tip: CGPoint, angle: Double) {
                let length: Double = 6
                let feather: Double = .pi / 5
                let a = CGPoint(x: tip.x - length * cos(angle - feather), y: tip.y - length * sin(angle - feather))
                let b = CGPoint(x: tip.x - length * cos(angle + feather), y: tip.y - length * sin(angle + feather))
                let head = Path { path in
                    path.move(to: a)
                    path.addLine(to: tip)
                    path.addLine(to: b)
                }
                context.stroke(head, with: .color(tint), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            arrow(at: end, angle: endAngle)
            if bidirectional { arrow(at: start, angle: startAngle + .pi) }
        }

        func straight(from start: CGPoint, to end: CGPoint, style: RouteStyle, active: Bool,
                      bidirectional: Bool = false, angle: Double = 0) {
            let line = Path {
                $0.move(to: start)
                $0.addLine(to: end)
            }
            draw(line, style: style, active: active, bidirectional: bidirectional, from: start, to: end,
                 startAngle: angle, endAngle: angle)
        }

        straight(from: CGPoint(x: clients.maxX + 4, y: clients.midY), to: CGPoint(x: gateway.minX - 4, y: gateway.midY),
                 style: .local, active: acceptsClients, bidirectional: true)
        straight(from: CGPoint(x: gateway.maxX + 4, y: gateway.midY), to: CGPoint(x: cache.minX - 4, y: cache.midY),
                 style: .local, active: acceptsClients, bidirectional: true)
        straight(from: CGPoint(x: gateway.midX, y: gateway.maxY + 4), to: CGPoint(x: helper.midX, y: helper.minY - 4),
                 style: .upstream, active: acceptsClients && helperAvailable, angle: .pi / 2)

        let storeStart = CGPoint(x: layout.storeStartX, y: helper.minY - 3)
        let storeEnd = CGPoint(x: cache.midX - 12, y: cache.maxY + 5)
        let publishY: Double = 127
        let store = Path { path in
            path.move(to: storeStart)
            path.addLine(to: CGPoint(x: storeStart.x, y: publishY + 13))
            path.addQuadCurve(to: CGPoint(x: storeStart.x + 13, y: publishY),
                              control: CGPoint(x: storeStart.x, y: publishY))
            path.addLine(to: CGPoint(x: storeEnd.x - 13, y: publishY))
            path.addQuadCurve(to: CGPoint(x: storeEnd.x, y: publishY - 13),
                              control: CGPoint(x: storeEnd.x, y: publishY))
            path.addLine(to: storeEnd)
        }
        draw(store, style: .upstream, active: hasActiveFill,
             from: storeStart, to: storeEnd, endAngle: -.pi / 2)

        let apiStart = CGPoint(x: helper.maxX + 4, y: helper.midY - 12)
        let apiEnd = CGPoint(x: api.minX - 4, y: api.midY)
        let apiRoute = curve(from: apiStart, to: apiEnd)
        draw(apiRoute, style: .upstream, active: helperAvailable && jamfObserved, bidirectional: true,
             from: apiStart, to: apiEnd)

        let downloadStart = CGPoint(x: cloud.minX - 4, y: cloud.midY)
        let downloadEnd = CGPoint(x: helper.maxX + 4, y: helper.midY + 12)
        draw(curve(from: downloadStart, to: downloadEnd), style: .upstream,
             active: hasActiveFill, from: downloadStart, to: downloadEnd,
             startAngle: .pi, endAngle: .pi)
    }

    private func curve(from start: CGPoint, to end: CGPoint) -> Path {
        let mid = (start.x + end.x) / 2
        return Path { path in
            path.move(to: start)
            path.addCurve(to: end, control1: CGPoint(x: mid, y: start.y),
                          control2: CGPoint(x: mid, y: end.y))
        }
    }
}

struct ServiceFlowHelp: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Datenfluss").font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(FlowLayout.Route.allCases, id: \.self) { route in
                VStack(alignment: .leading, spacing: 3) {
                    Text(route.title).fontWeight(.medium)
                    Text(route.explanation).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            Link("Datenfluss in der Dokumentation", destination: AppLinks.services)
        }
        .padding(18)
        .frame(width: 330, alignment: .leading)
    }
}

private struct FlowLayout {
    enum Route: CaseIterable {
        case https, hit, miss, store, url, download

        var title: String {
            switch self {
            case .https: "HTTPS"
            case .hit: "Treffer"
            case .miss: "Cache-Miss"
            case .store: "Prüfen und speichern"
            case .url: "Paket-URL"
            case .download: "Download"
            }
        }

        var explanation: String {
            switch self {
            case .https: "Verwaltete Macs rufen Pakete beim Gateway über HTTPS ab."
            case .hit: "Das Gateway liefert die verifizierte Kopie aus dem Cache."
            case .miss: "Fehlt ein Paket, beauftragt das Gateway den Helper."
            case .store: "Der Helper prüft das Paket und veröffentlicht es im Cache."
            case .url: "Der Helper fragt Jamf Pro nach der signierten Paket-URL."
            case .download: "Der Helper lädt die Paketdatei von JCDS."
            }
        }
    }

    let width: CGFloat
    var cardWidth: CGFloat { min(238, (width - 132) / 3) }
    var column: CGFloat { (width - cardWidth) / 2 }
    var storeStartX: CGFloat { box(.helper).maxX - 17 }

    func box(_ node: ServiceNode) -> CGRect {
        let slot: (column: CGFloat, y: CGFloat, height: CGFloat)
        switch node {
        case .clients: slot = (0, 18, 75)
        case .gateway: slot = (1, 18, 75)
        case .cache: slot = (2, 18, 75)
        case .helper: slot = (1, 186, 75)
        case .api: slot = (2, 151, 61)
        case .cloud: slot = (2, 230, 61)
        }
        return CGRect(x: slot.column * column, y: slot.y, width: cardWidth, height: slot.height)
    }

    func label(_ route: Route) -> CGPoint {
        let gapCenter = (box(.gateway).maxX + box(.cache).minX) / 2
        switch route {
        case .https: return CGPoint(x: (box(.clients).maxX + box(.gateway).minX) / 2, y: 42)
        case .hit: return CGPoint(x: gapCenter, y: 42)
        case .miss: return CGPoint(x: box(.gateway).midX - 48, y: 147)
        case .store: return CGPoint(x: (storeStartX + box(.cache).midX - 12) / 2, y: 114)
        case .url: return CGPoint(x: gapCenter, y: 168)
        case .download: return CGPoint(x: gapCenter, y: 269)
        }
    }
}

private struct FlowNodeButton: View {
    let node: ServiceNode
    let reading: ServiceReading
    let compact: Bool
    let selected: Bool
    let action: () -> Void

    private var title: String {
        if compact && node == .clients { return "Client-Macs" }
        if compact && node == .cloud { return "JCDS" }
        return node.title
    }

    private var tint: Color {
        if let state = reading.state, state == .blocked || state == .warning { return state.color }
        return selected ? .accentColor : .secondary
    }

    var body: some View {
        Button(action: action) {
            Group {
                if compact {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            icon
                            Text(title).font(.caption.weight(.semibold))
                            Spacer(minLength: 0)
                            signal
                        }
                        subtitle
                    }
                } else {
                    HStack(spacing: 8) {
                        icon
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title).font(.callout.weight(.semibold))
                            subtitle
                        }
                        Spacer(minLength: 0)
                        signal
                    }
                }
            }
            .padding(.horizontal, compact ? 8 : 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: .controlBackgroundColor))
                if selected {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.accentColor.opacity(0.08))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.20),
                                  lineWidth: selected ? 1.45 : 1)
            }
            .contentShape(.rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(node.title)
        .accessibilityValue(reading.text)
        .accessibilityHint("Zeigt die Details für diese Station")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(node.role)
    }

    private var icon: some View {
        Image(systemName: node.symbol)
            .font(.system(size: compact ? 12 : 16, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: compact ? 20 : 29, height: compact ? 20 : 29)
            .background(tint.opacity(0.11), in: .rect(cornerRadius: 7))
            .accessibilityHidden(true)
    }

    private var subtitle: some View {
        Text(reading.text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(2)
    }

    @ViewBuilder private var signal: some View {
        if let state = reading.state {
            Image(systemName: state.symbol)
                .font(.caption2.weight(.medium))
                .foregroundStyle(state.color)
                .accessibilityHidden(true)
        }
    }

}

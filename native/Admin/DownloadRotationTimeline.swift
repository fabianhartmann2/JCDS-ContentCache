import PlatformIPC
import SwiftUI

enum DownloadRotationPhase {
    case prepared
    case overlap(until: Date, verifiedAt: Date?)

    init?(_ status: DownloadAuthenticationStatus) {
        if status.replacementPrepared {
            self = .prepared
        } else if let end = status.overlapEnds {
            self = .overlap(until: end, verifiedAt: status.replacementVerifiedAt)
        } else {
            return nil
        }
    }

    private var verification: Date? {
        switch self {
        case .prepared: nil
        case .overlap(_, let date): date
        }
    }

    private var verificationTime: String? { verification?.formatted(date: .omitted, time: .shortened) }

    fileprivate var steps: [Step] {
        switch self {
        case .prepared:
            return [
                Step("Vorbereitung", "Neues Paar erzeugt", .active),
                Step("Übergangsfrist", "Noch offen", .pending),
                Step("Paketabruf", "Ausstehend", .pending),
                Step("Widerruf", "Gesperrt", .pending),
            ]
        case .overlap(let end, _):
            return [
                Step("Vorbereitung", "Erledigt", .done),
                Step("Übergangsfrist", verification == nil ? "Läuft" : "Bis \(Self.time(end))", verification == nil ? .active : .done),
                Step("Paketabruf", verificationTime.map { "Bestätigt · \($0)" } ?? "Ausstehend", verification == nil ? .pending : .done),
                Step("Widerruf", verification == nil ? "Gesperrt" : "Möglich", verification == nil ? .pending : .active),
            ]
        }
    }

    fileprivate var evidence: Evidence {
        switch self {
        case .prepared:
            return .init("Neues Paar vorbereitet", "Öffne die Jamf-Einträge, bevor du die Übergangsfrist startest.", "clock", .accentColor)
        case .overlap(_, nil):
            return .init("Wartet auf vollständigen Paketabruf", "Führe mit dem neuen Paar eine Jamf-Richtlinie aus.", "clock", .accentColor)
        case .overlap(_, let date?):
            return .init("Paketabruf mit neuem Paar bestätigt",
                         "Das Gateway hat das Paket um \(date.formatted(date: .omitted, time: .standard)) Uhr vollständig ausgeliefert.",
                         "checkmark.circle.fill", .green)
        }
    }

    fileprivate var previousCredential: String {
        switch self {
        case .prepared: "Gültig"
        case .overlap(let end, _): "Gültig bis \(Self.time(end)) Uhr"
        }
    }

    fileprivate var replacementCredential: String {
        switch self {
        case .prepared: "Vorbereitet · noch ungültig"
        case .overlap where verification == nil: "Gültig · Paketabruf ausstehend"
        default: "Gültig · Paketabruf bestätigt"
        }
    }

    fileprivate var nextStep: String {
        switch self {
        case .prepared: "Die Übergangsfrist beginnt erst nach deiner Bestätigung."
        case .overlap(let end, nil): "Das bisherige Paar läuft um \(Self.time(end)) Uhr automatisch ab."
        case .overlap(_, .some): "Prüfe vor dem Widerruf, ob alle Jamf-Einträge aktualisiert sind."
        }
    }

    private static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}

struct DownloadRotationTimeline<Actions: View>: View {
    let phase: DownloadRotationPhase
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Zugangsdaten-Rotation").font(.headline).accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                horizontalSteps
                verticalSteps
            }
            evidence
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    pair("Bisheriges Paar", value: phase.previousCredential).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 16)
                    pair("Neues Paar", value: phase.replacementCredential).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    pair("Bisheriges Paar", value: phase.previousCredential)
                    pair("Neues Paar", value: phase.replacementCredential)
                }
            }
            Divider()
            Text(phase.nextStep).font(.caption).foregroundStyle(.secondary)
            actions()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }

    private var horizontalSteps: some View {
        let steps = phase.steps
        return HStack(alignment: .top, spacing: 8) {
            ForEach(steps.indices, id: \.self) { index in
                let step = steps[index]
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        marker(step, index: index)
                        if index < steps.count - 1 {
                            Capsule()
                                .fill(step.state == .done ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.22))
                                .frame(height: 2)
                        }
                    }
                    stepLabel(step).fixedSize(horizontal: true, vertical: false)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(index + 1). \(step.name)")
                .accessibilityValue(step.detail)
            }
        }
    }

    private var verticalSteps: some View {
        let steps = phase.steps
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(steps.indices, id: \.self) { index in
                let step = steps[index]
                HStack(spacing: 8) {
                    marker(step, index: index)
                    stepLabel(step)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(index + 1). \(step.name)")
                .accessibilityValue(step.detail)
            }
        }
    }

    private func marker(_ step: Step, index: Int) -> some View {
        ZStack {
            Circle().fill(step.state.tint.opacity(0.14))
            if step.state == .done {
                Image(systemName: "checkmark")
            } else {
                Text("\(index + 1)").monospacedDigit()
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(step.state.tint)
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }

    private func stepLabel(_ step: Step) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(step.name).font(.caption.weight(.semibold))
            Text(step.detail).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var evidence: some View {
        let signal = phase.evidence
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: signal.symbol).foregroundStyle(signal.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(signal.title).font(.callout.weight(.semibold))
                Text(signal.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(signal.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func pair(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

fileprivate struct Step {
    enum State {
        case pending, active, done

        var tint: Color {
            switch self {
            case .pending: .secondary
            case .active: .accentColor
            case .done: .green
            }
        }
    }

    let name: String
    let detail: String
    let state: State

    init(_ name: String, _ detail: String, _ state: State) {
        self.name = name
        self.detail = detail
        self.state = state
    }
}

fileprivate struct Evidence {
    let title: String
    let detail: String
    let symbol: String
    let tint: Color

    init(_ title: String, _ detail: String, _ symbol: String, _ tint: Color) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.tint = tint
    }
}

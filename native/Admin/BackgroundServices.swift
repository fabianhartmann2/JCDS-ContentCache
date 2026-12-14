import Foundation
import PlatformIPC
import ServiceManagement
import SwiftUI

enum BackgroundServices {
    static let services: [Service] = [.gateway, .helper]
    private static let registrar = Bundle.main.bundleURL.appendingPathComponent(
        "Contents/Helpers/JCDS Asset Cache Services.app/Contents/MacOS/JCDSServiceRegistration"
    )

    static var isBundled: Bool { FileManager.default.isExecutableFile(atPath: registrar.path) }

    enum State: String, Sendable {
        case enabled, requiresApproval = "requires-approval", notRegistered = "not-registered", notFound = "not-found"
    }

    static func status() throws -> [Service: State] {
        let command = Process()
        let output = Pipe()
        command.executableURL = registrar
        command.arguments = ["status"]
        command.standardOutput = output
        try command.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        guard command.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        var result: [Service: State] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ")
            guard fields.count == 2, let service = Service(rawValue: String(fields[0])),
                  let state = State(rawValue: String(fields[1])) else { continue }
            result[service] = state
        }
        return result
    }
}

struct BackgroundServicesSection: View {
    @State private var status: [Service: BackgroundServices.State]?
    @State private var unavailable = false

    var body: some View {
        GroupBox {
            DisclosureGroup("Hintergrundobjekte") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(BackgroundServices.services) { service in
                        ServiceStatusRow(title: service == .gateway ? "Gateway" : "Helper", status: statusLabel(status?[service]))
                    }
                    if status?.values.contains(.requiresApproval) == true {
                        Text("Erlaube «JCDS Asset Cache Services» in den Systemeinstellungen, damit macOS die Dienste im Hintergrund starten kann.")
                            .foregroundStyle(.secondary)
                        Button("Anmeldeobjekte öffnen", action: SMAppService.openSystemSettingsLoginItems)
                    }
                    if status?.values.contains(.notRegistered) == true || status?.values.contains(.notFound) == true {
                        Text("Installiere das signierte Paket, um die Hintergrunddienste zu registrieren.")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .padding(.top, 8)
            }
            .padding(5)
        }
        .task {
            while !Task.isCancelled {
                let latest = try? await Task.detached(priority: .utility) { try BackgroundServices.status() }.value
                guard !Task.isCancelled else { return }
                status = latest
                unavailable = latest == nil
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
    }

    private func statusLabel(_ state: BackgroundServices.State?) -> ServiceStateLabel {
        if unavailable { return ServiceStateLabel("Status nicht verfügbar", .unknown) }
        return switch state {
        case .enabled: ServiceStateLabel("Erlaubt", .available)
        case .requiresApproval: ServiceStateLabel("Freigabe erforderlich", .warning)
        case .notRegistered: ServiceStateLabel("Nicht registriert", .warning)
        case .notFound: ServiceStateLabel("Nicht installiert", .warning)
        case nil: status == nil ? ServiceStateLabel("Wird geprüft …", .waiting) :
            ServiceStateLabel("Status nicht verfügbar", .unknown)
        }
    }
}

struct ServiceStateLabel: View {
    enum State {
        case available, warning, blocked, waiting, paused, unknown

        var symbol: String {
            switch self {
            case .available: "checkmark.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .blocked: "xmark.circle.fill"
            case .waiting: "clock"
            case .paused: "pause.circle"
            case .unknown: "questionmark.circle"
            }
        }

        var color: Color {
            switch self {
            case .available: .green
            case .warning: .orange
            case .blocked: .red
            case .waiting, .paused, .unknown: .secondary
            }
        }
    }

    let title: LocalizedStringKey
    let state: State

    init(_ title: LocalizedStringKey, _ state: State) {
        self.title = title
        self.state = state
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: state.symbol)
                .foregroundStyle(state.color)
                .accessibilityHidden(true)
        }
    }
}

struct ServiceStatusRow: View {
    let title: LocalizedStringKey
    var icon: String?
    let status: ServiceStateLabel

    var body: some View {
        LabeledContent {
            status
        } label: {
            if let icon {
                Label(title, systemImage: icon)
            } else {
                Text(title)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(status.title))
    }
}

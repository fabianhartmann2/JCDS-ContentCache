import AppKit
import Darwin
import PlatformIPC
import SwiftUI

enum AppLinks {
    static let repository = URL(string: "https://github.com/fabianhartmann2/JCDS-ContentCache")!
    static let documentation = URL(string: "https://fabianhartmann2.github.io/JCDS-ContentCache/")!
    static let troubleshooting = documentation.appending(path: "operate/troubleshooting/")
    static let services = URL(string: "operate/cache/#follow-delivery-in-services", relativeTo: documentation)!.absoluteURL
}

@main
enum PlatformAdmin {
    @MainActor static func main() {
        #if DEBUG
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--session-proof", let service = Service(rawValue: args[2]) {
            Task.detached {
                do {
                    let status = try await StatusClient.readSessionProof(service, expectedCDHash: args[3])
                    let encoded = try JSONEncoder().encode(status)
                    print(String(decoding: encoded, as: UTF8.self))
                    exit(EXIT_SUCCESS)
                } catch {
                    let nsError = error as NSError
                    let message = "\(nsError.domain) \(nsError.code): \(nsError.localizedDescription)\n"
                    FileHandle.standardError.write(Data(message.utf8))
                    exit(EXIT_FAILURE)
                }
            }
            dispatchMain()
        }
        #endif
        PlatformWindow.main()
    }
}

private struct PlatformWindow: App {
    @State private var monitor = LiveMeasurements()
    @State private var preferences = AdminPreferences()
    @State private var navigation = AdminNavigation()

    var body: some Scene {
        Window("JCDS Asset Cache", id: "monitor") {
            MonitorView(model: monitor, preferences: preferences, navigation: navigation)
                .environment(\.locale, Locale(identifier: "de_CH"))
                .frame(minWidth: 750, minHeight: 545)
                .task { await monitor.poll() }
        }
        .defaultSize(width: 990, height: 650)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("Über JCDS Asset Cache", action: showAbout)
            }
            CommandGroup(replacing: .help) {
                Button("JCDS Asset Cache Hilfe") {
                    NSWorkspace.shared.open(AppLinks.documentation)
                }
                Divider()
                OpenSetupAssistantCommand(navigation: navigation)
                Button("Fehlerbehebung") {
                    NSWorkspace.shared.open(AppLinks.troubleshooting)
                }
            }
        }

        Settings {
            SettingsView(model: preferences, navigation: navigation)
                .environment(\.locale, Locale(identifier: "de_CH"))
                .task { await preferences.poll() }
        }
        .windowResizability(.contentMinSize)
    }

    private func showAbout() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
        let credits = NSMutableAttributedString(
            string: "Lokaler Cache für Jamf Cloud-Pakete\n\nEntwickelt von Fabian Hartmann\nMit KI-Unterstützung entwickelt\n\n",
            attributes: style
        )
        credits.append(NSAttributedString(string: "GitHub-Repository", attributes: style.merging([.link: AppLinks.repository]) { _, link in link }))
        credits.append(NSAttributedString(string: "  ·  ", attributes: style))
        credits.append(NSAttributedString(string: "Dokumentation", attributes: style.merging([.link: AppLinks.documentation]) { _, link in link }))
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: "JCDS Asset Cache", .credits: credits
        ])
    }
}

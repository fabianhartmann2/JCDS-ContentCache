import Darwin
import PlatformIPC
import SwiftUI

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
        Window("JCDS Cacher", id: "monitor") {
            MonitorView(model: monitor, preferences: preferences, navigation: navigation)
                .environment(\.locale, Locale(identifier: "de_CH"))
                .frame(minWidth: 750, minHeight: 545)
                .task { await monitor.poll() }
        }
        .defaultSize(width: 990, height: 650)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .help) {
                OpenSetupAssistantCommand(navigation: navigation)
            }
        }

        Settings {
            SettingsView(model: preferences, navigation: navigation)
                .environment(\.locale, Locale(identifier: "de_CH"))
                .task { await preferences.poll() }
        }
        .windowResizability(.contentMinSize)
    }
}

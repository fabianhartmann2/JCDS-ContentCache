import AppKit
import SwiftUI

@main
struct JCDSAdminPreview: App {
    @State private var preferences = Preferences()
    @State private var feedState = FeedState.live
    private var appearance: ColorScheme? {
        if ProcessInfo.processInfo.arguments.contains("--dark") { return .dark }
        if ProcessInfo.processInfo.arguments.contains("--light") { return .light }
        return nil
    }

    private let compact = ProcessInfo.processInfo.arguments.contains("--compact")
    private let standard = ProcessInfo.processInfo.arguments.contains("--standard")

    var body: some Scene {
        Window("JCDS Cache – Vorschau", id: "monitor") {
            MonitorView(
                preferences: preferences,
                feedState: $feedState
            )
            .preferredColorScheme(appearance)
            .environment(\.locale, Locale(identifier: "de_CH"))
            .frame(minWidth: 750, minHeight: 545)
            .background {
                if compact || standard {
                    PreviewWindowSize(width: compact ? 750 : 990, height: compact ? 545 : 650)
                }
            }
        }
        .defaultSize(width: compact ? 750 : 990, height: compact ? 545 : 650)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Demo") {
                Section("Monitoring") {
                    Button("Beispielmesswerte anzeigen") { feedState = .live }
                    Button("Ladevorgang zeigen") { feedState = .loading }
                    Button("Helper-Ausfall zeigen") { feedState = .offline }
                    Button("Leeren Messverlauf zeigen") { feedState = .empty }
                }
                Section("Konfigurationsprofile") {
                    Button("Profil «Standort Zürich» anwenden") { preferences.changeProfile(.valid) }
                    Button("Debug-Profil anwenden") { preferences.changeProfile(.debug) }
                    Button("Ungültiges Profil anwenden") { preferences.changeProfile(.invalid) }
                    Button("Profil entfernen") { preferences.changeProfile(nil) }
                        .disabled(preferences.profile == nil)
                }
            }
        }

        Settings {
            SettingsView(model: preferences)
                .preferredColorScheme(appearance)
                .environment(\.locale, Locale(identifier: "de_CH"))
                .background {
                    if compact || standard {
                        PreviewWindowSize(width: compact ? 640 : 740, height: compact ? 480 : 600)
                    }
                }
        }
        .windowResizability(.contentMinSize)
    }
}

/// Applies the explicit QA size even when macOS restores a previous window frame.
private struct PreviewWindowSize: NSViewRepresentable {
    let width: CGFloat
    let height: CGFloat

    func makeNSView(context: Context) -> SizingView {
        let view = SizingView()
        view.target = NSSize(width: width, height: height)
        return view
    }

    func updateNSView(_ view: SizingView, context: Context) {}

    final class SizingView: NSView {
        var target = NSSize.zero
        private var sized = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !sized else { return }
            sized = true
            DispatchQueue.main.async { [weak window, target] in
                window?.setContentSize(target)
            }
        }
    }
}

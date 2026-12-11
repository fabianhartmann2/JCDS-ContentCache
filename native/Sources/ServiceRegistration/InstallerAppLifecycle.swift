import AppKit
import Darwin
import Foundation

enum InstallerAppLifecycle {
    @MainActor
    static func quitRunningApp(at path: String) async throws -> Bool {
        guard geteuid() != 0 else { throw POSIXError(.EPERM) }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        guard let identifier = Bundle(url: url)?.bundleIdentifier else { throw POSIXError(.EINVAL) }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { app in
            !app.isTerminated && app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == url
        }
        guard !apps.isEmpty else { return false }

        for app in apps {
            guard app.isTerminated || app.terminate() else { throw POSIXError(.EBUSY) }
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while apps.contains(where: { !$0.isTerminated && kill($0.processIdentifier, 0) == 0 }) {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
}

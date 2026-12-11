import Darwin
import Foundation
import PlatformIPC
import ServiceManagement

private let errorDomain = "SMAppServiceErrorDomain"

private func unregister(_ item: SMAppService) async throws {
    do {
        try await item.unregister()
    } catch {
        let failure = error as NSError
        guard failure.domain == errorDomain, failure.code == Int(kSMErrorJobNotFound) else { throw error }
    }
}

private func register(_ item: SMAppService, afterUnregister: Bool) async throws {
    // Some macOS versions take a short time to clear the previous registration
    // even after the completion handler has fired.
    let delays: [Duration] = afterUnregister ? [.milliseconds(500), .seconds(1), .seconds(2)] : []
    for attempt in 0...delays.count {
        do {
            try item.register()
            return
        } catch {
            let failure = error as NSError
            guard failure.domain == errorDomain else { throw error }
            let current = item.status
            let alreadyRegistered = failure.code == Int(kSMErrorAlreadyRegistered)
            let denied = failure.code == Int(kSMErrorLaunchDeniedByUser) || failure.code == Int(EPERM)
            if denied && current == .requiresApproval { return }
            if !afterUnregister && alreadyRegistered && [.enabled, .requiresApproval].contains(current) { return }
            guard attempt < delays.count, alreadyRegistered || denied else { throw error }
            try await Task.sleep(for: delays[attempt])
        }
    }
}

private func statusName(_ item: SMAppService) -> String {
    switch item.status {
    case .enabled: "enabled"
    case .requiresApproval: "requires-approval"
    case .notRegistered: "not-registered"
    case .notFound: "not-found"
    @unknown default: "unknown"
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.count == 2, arguments[0] == "quit-running-app" {
    do {
        let closed = try await InstallerAppLifecycle.quitRunningApp(at: arguments[1])
        print(closed ? "closed" : "not-running")
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("Cannot close running app: \(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}
guard arguments.count == 1, let command = arguments.first,
      ["status", "register", "unregister", "refresh"].contains(command) else {
    FileHandle.standardError.write(Data("Usage: JCDSServiceRegistration status|register|unregister|refresh\n".utf8))
    exit(EXIT_FAILURE)
}
guard command == "status" || geteuid() == 0 else {
    FileHandle.standardError.write(Data("Updating background services requires administrator privileges.\n".utf8))
    exit(EXIT_FAILURE)
}

let services: [Service] = command == "unregister" ? [.gateway, .helper] : [.helper, .gateway]
var failed = false
for service in services {
    let item = SMAppService.daemon(plistName: "\(service.signingIdentifier).plist")
    do {
        switch command {
        case "refresh":
            try await unregister(item)
            try await register(item, afterUnregister: true)
        case "unregister":
            try await unregister(item)
        case "register":
            try await register(item, afterUnregister: false)
        default:
            break
        }
        print("\(service.rawValue) \(statusName(item))")
    } catch {
        let failure = error as NSError
        FileHandle.standardError.write(Data("\(service.rawValue) \(command): \(failure.localizedDescription) (\(failure.domain) \(failure.code))\n".utf8))
        failed = true
    }
}
exit(failed ? EXIT_FAILURE : EXIT_SUCCESS)

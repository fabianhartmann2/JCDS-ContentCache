import Darwin
import Foundation
import PlatformIPC
import Testing
@testable import CacheTransfer
@testable import PlatformDaemon

@Test func developerRequirementAcceptsOnlySafeInputs() throws {
    let requirement = try PeerRequirement.developer(team: "A1B2C3D4E5", identifier: Prototype.appIdentifier)
    #expect(requirement.contains(Prototype.appIdentifier))
    #expect(throws: PlatformError.invalidSigningRequirement) {
        try PeerRequirement.developer(team: "A1B2C3D4E5", identifier: "invalid identifier")
    }
    #expect(throws: PlatformError.invalidSigningRequirement) {
        try PeerRequirement.developer(team: "short", identifier: Prototype.appIdentifier)
    }
}

@Test func listenerRejectsRuntimeDirectoryWithLoosePermissions() throws {
    let path = "/tmp/jcds-unit-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(atPath: path) }
    try #require(chmod(path, 0o755) == 0)
    let socket = StatusSocket(directory: path)
    #expect(throws: POSIXError(.EACCES)) { try socket.makeListener() }
    #expect(!socket.isResponsive())
}

@Test func jamfObjectPolicyRequiresExactHTTPSHost() throws {
    let policy = DownloadPolicy.https(["distribution.example"])
    let allowed = try #require(URL(string: "https://distribution.example/object?Signature=fixture"))
    #expect(policy.allows(allowed))
    for value in [
        "https://other.distribution.example/object",
        "https://distribution.example:8443/object",
        "https://user@distribution.example/object",
        "https://distribution.example/object#fragment",
        "http://distribution.example/object",
    ] {
        let url = try #require(URL(string: value))
        #expect(!policy.allows(url))
    }
    let local = try #require(URL(string: "https://127.0.0.1/object"))
    #expect(throws: JamfAPIError.self) {
        try DownloadPolicy.https(["127.0.0.1"]).validateDestination(local)
    }
}

@Test func cacheFolderRepairRemovesWriteRulesAndPreservesReadAccess() throws {
    let root = "/private/tmp/jcds-permissions-\(UUID())"
    _ = try CacheStore(root: root)
    defer { try? FileManager.default.removeItem(atPath: root) }
    let index = root + "/index"
    let witness = index + "/retained-data"
    try Data([42]).write(to: URL(fileURLWithPath: witness))

    func chmodACL(_ arguments: [String]) throws {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/chmod")
        command.arguments = arguments
        try command.run()
        command.waitUntilExit()
        try #require(command.terminationStatus == 0)
    }

    try chmodACL(["+a", "\(NSUserName()) allow list,search,add_file,delete_child", index])
    let expected = CacheFolderIssue(path: index, reason: .permissions, repairable: true)
    #expect(throws: expected) { _ = try CacheStore(root: root) }

    try CacheDirectoryPermissions.repair(index, cacheRoot: root)
    _ = try CacheStore(root: root)
    let fd = open(index, O_RDONLY | O_DIRECTORY)
    try #require(fd >= 0)
    defer { close(fd) }
    let acl = try #require(acl_get_fd_np(fd, ACL_TYPE_EXTENDED))
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    var entry: acl_entry_t?
    try #require(acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0)
    var permissions: acl_permset_t?
    try #require(acl_get_permset(try #require(entry), &permissions) == 0)
    let allowed = try #require(permissions)
    #expect(acl_get_perm_np(allowed, ACL_LIST_DIRECTORY) == 1)
    #expect(acl_get_perm_np(allowed, ACL_SEARCH) == 1)
    #expect(acl_get_perm_np(allowed, ACL_ADD_FILE) == 0)
    #expect(acl_get_perm_np(allowed, ACL_DELETE_CHILD) == 0)
    #expect(try Data(contentsOf: URL(fileURLWithPath: witness)) == Data([42]))

    try #require(chmod(index, 0o705) == 0)
    #expect(throws: expected) { _ = try CacheStore(root: root) }
    try CacheDirectoryPermissions.repair(index, cacheRoot: root)
    _ = try CacheStore(root: root)
    #expect(throws: CacheSettingsError.folderRepair) {
        try CacheDirectoryPermissions.repair(root + "/index/retained-data", cacheRoot: root)
    }
}

@Test func cacheFolderMigrationPreservesPublishedPackagesAndTheSource() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("jcds-migration-\(UUID())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: base) }
    let source = try CacheStore(root: base.appendingPathComponent("source").path)
    let destination = try CacheStore(root: base.appendingPathComponent("destination").path)
    let bytes = Data("package fixture".utf8)
    let package = try PackageSpec(name: "Example.pkg", length: Int64(bytes.count), sha3: String(repeating: "1", count: 128))
    let id = UUID()
    let file = try source.createPart(id)
    try file.write(contentsOf: bytes)
    try file.close()
    try source.publish(id, as: package)

    struct Interrupted: Error {}
    var checkpoints = 0
    #expect(throws: Interrupted.self) {
        try destination.migratePublishedFiles(from: source) {
            checkpoints += 1
            if checkpoints == 2 { throw Interrupted() }
        }
    }
    #expect(try destination.openCached(name: package.name) == nil)
    try destination.migratePublishedFiles(from: source) {}
    try destination.migratePublishedFiles(from: source) {}

    for store in [source, destination] {
        let copy = try #require(try store.openCached(name: package.name))
        defer { try? copy.1.close() }
        #expect(copy.0 == package)
        #expect(try copy.1.readToEnd() == bytes)
    }
}

@Test func raisingTheFillLimitAdmitsQueuedWorkBeforeAnActiveFillFinishes() async throws {
    let path = "/tmp/jcds-fill-limit-\(UUID().uuidString)"
    let store = try CacheStore(root: path)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let (release, gate) = AsyncStream<Void>.makeStream()
    let coordinator = FillCoordinator(store: store, staticCatalog: nil, policy: .standard) { name in
        if name == "First.pkg" {
            for await _ in release { break }
        }
        return nil
    }
    defer { gate.finish() }
    await coordinator.applyFillLimit(1)
    let first = Task { try await coordinator.request("First.pkg") }
    try await waitForFillMetrics(coordinator) { $0.active == 1 }
    let second = Task { try await coordinator.request("Second.pkg") }
    try await waitForFillMetrics(coordinator) { $0.queued == 1 }
    #expect(await coordinator.metrics().activeDownloads == 0)
    await coordinator.applyFillLimit(2)
    try await waitForFillMetrics(coordinator) { $0.queueAdmissions == 1 && $0.active == 1 && $0.queued == 0 }
    if case .missing = try await second.value {} else { Issue.record("Expected the queued package to resolve.") }
    gate.finish()
    _ = try await first.value
}

private func waitForFillMetrics(_ coordinator: FillCoordinator, _ condition: (FillMetrics) -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    repeat {
        if condition(await coordinator.metrics()) { return }
        try await Task.sleep(for: .milliseconds(10))
    } while ContinuousClock.now < deadline
    try #require(condition(await coordinator.metrics()))
}

#if DEBUG
@Test func preflightUsesTheConfiguredOAuthPathAndRequiresOneAPIOrigin() throws {
    let config = """
    JAMF_TOKEN_URL=https://tenant.example/api/oauth/token
    JAMF_CLIENT_ID=fixture-client
    JAMF_CLIENT_SECRET='fixture value &=+'
    JAMF_CATALOG_URL=https://tenant.example/api/v1/jcds/files
    JAMF_RESOLVER_URL_TEMPLATE=https://tenant.example/api/v1/jcds/files/{filename}
    JAMF_DOWNLOAD_URL_FIELD=uri
    JCDS_ALLOWED_HOSTS=distribution.example
    JCDS_ALLOW_HTTP=false
    """
    let parsed = try PrivateJamfEnvironment.parse(config)
    #expect(parsed.connection.tokenPath == "/api/oauth/token")
    #expect(parsed.clientSecret == "fixture value &=+")
    #expect(throws: JamfAPIError.self) {
        try PrivateJamfEnvironment.parse(config.replacingOccurrences(
            of: "JAMF_CATALOG_URL=https://tenant.example", with: "JAMF_CATALOG_URL=https://another.example"
        ))
    }
}
#endif

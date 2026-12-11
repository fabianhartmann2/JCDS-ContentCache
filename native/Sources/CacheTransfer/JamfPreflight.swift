#if DEBUG
import Darwin
import Foundation

public enum JamfPreflight {
    public static func run(environmentPath: String) async throws -> String {
        let inputs = try PrivateJamfEnvironment.load(path: environmentPath)
        let client = JamfClient(config: inputs.connection) { inputs.clientSecret }
        let result = try await client.preflight()
        return "OAuth and JCDS catalog verified. Catalog entries: \(result.total). Usable package metadata records: \(result.packages)."
    }
}

struct PrivateJamfEnvironment: Sendable {
    let connection: JamfConnection
    let clientSecret: String

    static func load(path: String) throws -> Self {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw JamfAPIError.invalidConfiguration }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw JamfAPIError.invalidConfiguration }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0, info.st_size <= 65_536,
              let data = try? file.read(upToCount: 65_537), data.count <= 65_536,
              let text = String(data: data, encoding: .utf8) else { throw JamfAPIError.invalidConfiguration }
        return try parse(text)
    }

    static func parse(_ text: String) throws -> Self {
        let relevant = Set([
            "JAMF_TOKEN_URL", "JAMF_CLIENT_ID", "JAMF_CLIENT_SECRET", "JAMF_CATALOG_URL",
            "JAMF_RESOLVER_URL_TEMPLATE", "JAMF_DOWNLOAD_URL_FIELD", "JCDS_ALLOWED_HOSTS", "JCDS_ALLOW_HTTP",
        ])
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            guard relevant.contains(key) else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "'" || quote == "\"" {
                guard value.count >= 2, value.last == quote else { throw JamfAPIError.invalidConfiguration }
                value = String(value.dropFirst().dropLast())
            } else if let comment = value.range(of: " #") {
                value = String(value[..<comment.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            guard result[key] == nil, !value.isEmpty, !value.utf8.contains(0) else {
                throw JamfAPIError.invalidConfiguration
            }
            result[key] = value
        }

        guard let token = result["JAMF_TOKEN_URL"].flatMap(URL.init(string:)),
              let catalog = result["JAMF_CATALOG_URL"].flatMap(URL.init(string:)),
              let template = result["JAMF_RESOLVER_URL_TEMPLATE"],
              template.components(separatedBy: "{filename}").count == 2,
              let resolver = URL(string: template.replacingOccurrences(of: "{filename}", with: "Probe.pkg")),
              let host = token.host?.lowercased(), [token, catalog, resolver].allSatisfy({
                  DownloadPolicy.https([host]).allows($0) && $0.query == nil
              }),
              catalog.path == "/api/v1/jcds/files", resolver.path == "/api/v1/jcds/files/Probe.pkg",
              result["JAMF_DOWNLOAD_URL_FIELD"] == "uri", result["JCDS_ALLOW_HTTP"] == "false",
              let hosts = result["JCDS_ALLOWED_HOSTS"], let clientID = result["JAMF_CLIENT_ID"],
              let secret = result["JAMF_CLIENT_SECRET"], !secret.hasPrefix("REPLACE"),
              !clientID.hasPrefix("REPLACE") else { throw JamfAPIError.invalidConfiguration }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host
        guard let baseURL = origin.url else { throw JamfAPIError.invalidConfiguration }
        let connection = try JamfConnection(baseURL: baseURL, clientID: clientID, tokenPath: token.path,
                                            allowedHosts: hosts.split(separator: ",").map {
                                                $0.trimmingCharacters(in: .whitespaces)
                                            }, fixture: false)
        return Self(connection: connection, clientSecret: secret)
    }
}
#endif

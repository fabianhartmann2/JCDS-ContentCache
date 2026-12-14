import Foundation
import PlatformIPC

enum JamfAPIError: Error, LocalizedError, Sendable {
    case invalidConfiguration
    case credentials
    case unavailable
    case timeout
    case invalidResponse
    case rejectedDestination

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Invalid Jamf cache configuration."
        case .credentials: "Jamf credentials unavailable or rejected."
        case .unavailable: "Jamf service unavailable."
        case .timeout: "Jamf request timed out."
        case .invalidResponse: "Invalid Jamf API response."
        case .rejectedDestination: "JCDS download destination rejected."
        }
    }
}

actor JamfClient {
    private struct Token: Sendable {
        let bearer: String
        let refreshAt: ContinuousClock.Instant
    }

    private struct Catalog: Sendable {
        let entries: [Entry]
        let refreshAt: ContinuousClock.Instant
    }

    private struct Entry: Decodable, Sendable {
        let fileName: String?
        let length: Int64?
        let sha3: String?
    }

    private struct CatalogEnvelope: Decodable {
        let totalCount: Int?
        let results: [Entry]?
        let files: [Entry]?
    }

    private let config: JamfConnection
    private let maximumDownloadBytes: Int64?
    private let retryAttempts: Int
    private let observePackageRequest: (@Sendable (JamfPackageActivity) -> Void)?
    private let readSecret: @Sendable () throws -> String
    private let session: URLSession
    private var token: Token?
    private var refreshingToken: Task<Token, Error>?
    private var catalog: Catalog?
    private var refreshingCatalog: Task<Catalog, Error>?

    init(config: JamfConnection, maximumDownloadBytes: Int64? = nil, retryAttempts: Int = 0,
         observePackageRequest: (@Sendable (JamfPackageActivity) -> Void)? = nil,
         readSecret: @escaping @Sendable () throws -> String) {
        self.config = config
        self.maximumDownloadBytes = maximumDownloadBytes
        self.retryAttempts = retryAttempts
        self.readSecret = readSecret
        self.observePackageRequest = observePackageRequest
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 10
        sessionConfig.timeoutIntervalForResource = 12
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.urlCache = nil
        sessionConfig.urlCredentialStorage = nil
        session = URLSession(configuration: sessionConfig, delegate: RejectAPIRedirects(), delegateQueue: nil)
    }

    func resolve(_ filename: String) async throws -> ResolvedPackage? {
        for attempt in 0...retryAttempts {
            do { return try await resolveOnce(filename) }
            catch JamfAPIError.timeout where attempt < retryAttempts {
                try await Task.sleep(for: .milliseconds(250 * (attempt + 1)))
            }
        }
        throw JamfAPIError.timeout
    }

    private func resolveOnce(_ filename: String) async throws -> ResolvedPackage? {
        guard PackagePath.isValidFilename(filename) else { throw JamfAPIError.invalidResponse }
        let entries = try await catalogEntries()
        let matches = entries.filter { $0.fileName == filename }
        guard let entry = matches.first else { return nil }
        guard matches.count == 1, let length = entry.length, let sha3 = entry.sha3,
              let package = try? PackageSpec(name: filename, length: length, sha3: sha3)
        else { throw JamfAPIError.invalidResponse }
        if let maximumDownloadBytes, package.length > maximumDownloadBytes { throw JamfAPIError.rejectedDestination }
        let url = endpoint("api", "v1", "jcds", "files", filename)
        return try await packageRequest(.packageURL, url: url, limit: 1_048_576) { status, bytes in
            if status == 404 { return nil }
            try checkStatus(status)
            struct Link: Decodable { let uri: URL }
            guard let link = try? JSONDecoder().decode(Link.self, from: bytes) else {
                throw JamfAPIError.invalidResponse
            }
            try config.downloadPolicy.validateDestination(link.uri)
            return ResolvedPackage(spec: package, upstream: link.uri)
        }
    }

    private func catalogEntries() async throws -> [Entry] {
        if let catalog, ContinuousClock.now < catalog.refreshAt { return catalog.entries }
        if let refreshingCatalog { return try await refreshingCatalog.value.entries }
        let task = Task {
            defer { refreshingCatalog = nil }
            let result = try await fetchCatalog()
            catalog = result
            return result
        }
        refreshingCatalog = task
        return try await task.value.entries
    }

    private func fetchCatalog() async throws -> Catalog {
        let url = endpoint("api", "v1", "jcds", "files")
        return try await packageRequest(.catalog, url: url, limit: 64 * 1024 * 1024) { status, bytes in
            try checkStatus(status)
            let decoder = JSONDecoder()
            let entries: [Entry]
            if let list = try? decoder.decode([Entry].self, from: bytes) {
                entries = list
            } else if let response = try? decoder.decode(CatalogEnvelope.self, from: bytes),
                      let list = response.results ?? response.files,
                      (response.totalCount ?? list.count) == list.count {
                entries = list
            } else {
                throw JamfAPIError.invalidResponse
            }
            return Catalog(entries: entries, refreshAt: .now + .seconds(30))
        }
    }

    func verifyAuthentication() async throws {
        var authentication: JamfPackageActivity.Authentication?
        _ = try await accessToken(authentication: &authentication)
    }

    private func accessToken(authentication: inout JamfPackageActivity.Authentication?) async throws -> Token {
        if let token, ContinuousClock.now < token.refreshAt {
            authentication = .reusedToken
            return token
        }
        authentication = .requestedToken
        if let refreshingToken { return try await refreshingToken.value }
        let task = Task {
            defer { refreshingToken = nil }
            let result = try await fetchToken()
            token = result
            return result
        }
        refreshingToken = task
        return try await task.value
    }

    private func fetchToken() async throws -> Token {
        guard let secret = try? readSecret(), !secret.isEmpty, secret.utf8.count <= 16_384 else {
            throw JamfAPIError.credentials
        }
        let values = [
            ("grant_type", "client_credentials"), ("client_id", config.clientID), ("client_secret", secret),
        ]
        let form = try values.map { key, value in
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw JamfAPIError.credentials
            }
            return key + "=" + encoded
        }.joined(separator: "&")
        let tokenEndpoint = config.tokenPath.split(separator: "/").reduce(config.baseURL) {
            $0.appending(component: String($1), directoryHint: .notDirectory)
        }
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.utf8)
        let (status, bytes) = try await send(request, limit: 1_048_576)
        if [400, 401, 403].contains(status) { throw JamfAPIError.credentials }
        try checkStatus(status)

        struct Response: Decodable {
            let access_token: String
            let token_type: String?
            let expires_in: Int
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: bytes),
              !response.access_token.isEmpty, response.access_token.utf8.count <= 16_384,
              response.access_token.utf8.allSatisfy({ (33...126).contains($0) }),
              (response.token_type?.lowercased() ?? "bearer") == "bearer",
              (1...1_209_600).contains(response.expires_in) else { throw JamfAPIError.invalidResponse }
        let ttl = Double(response.expires_in)
        return Token(bearer: response.access_token, refreshAt: .now + .seconds(ttl - min(30, ttl / 5)))
    }

    func readDistributionPointJSON(_ path: [String], query: [URLQueryItem] = [],
                                   permission: JamfDistributionPointReport.Problem,
                                   limit: Int) async throws -> Data {
        var components = URLComponents(url: path.reduce(config.baseURL) {
            $0.appending(component: $1, directoryHint: .notDirectory)
        }, resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw JamfAPIError.invalidConfiguration }
        var authentication: JamfPackageActivity.Authentication?
        let (status, response) = try await authenticated(url, limit: limit, authentication: &authentication)
        switch status {
        case 403: throw permission
        case 404, 405, 501: throw JamfDistributionPointReport.Problem.unsupported
        default: try checkStatus(status)
        }
        return response
    }

    private func packageRequest<Value>(
        _ operation: JamfPackageActivity.Operation, url: URL, limit: Int,
        decode: (Int, Data) throws -> Value
    ) async throws -> Value {
        var authentication: JamfPackageActivity.Authentication?
        func record(_ result: JamfPackageActivity.Result) {
            observePackageRequest?(JamfPackageActivity(observedAt: .now, operation: operation,
                                                       result: result, authentication: authentication))
        }
        do {
            let (status, data) = try await authenticated(url, limit: limit, authentication: &authentication)
            let value = try decode(status, data)
            record(status == 404 ? .notFound : .succeeded)
            return value
        } catch {
            if !Task.isCancelled {
                let result: JamfPackageActivity.Result = switch error as? JamfAPIError {
                case .credentials: .accessDenied
                case .timeout: .timedOut
                case .invalidConfiguration, .invalidResponse: .invalidResponse
                case .rejectedDestination: .rejectedDestination
                default: .unavailable
                }
                record(result)
            }
            throw error
        }
    }

    private func authenticated(
        _ url: URL, limit: Int, authentication: inout JamfPackageActivity.Authentication?
    ) async throws -> (Int, Data) {
        var request = URLRequest(url: url)
        let first = try await accessToken(authentication: &authentication)
        request.setValue("Bearer " + first.bearer, forHTTPHeaderField: "Authorization")
        let firstReply = try await send(request, limit: limit)
        guard firstReply.0 == 401 else { return firstReply }
        if token?.bearer == first.bearer { token = nil }
        let replacement = try await accessToken(authentication: &authentication)
        request.setValue("Bearer " + replacement.bearer, forHTTPHeaderField: "Authorization")
        return try await send(request, limit: limit)
    }

    private func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw JamfAPIError.invalidResponse }
            guard status == 200 else { return (status, Data()) }
            guard response.expectedContentLength <= limit else { throw JamfAPIError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw JamfAPIError.invalidResponse }
                data.append(byte)
            }
            return (status, data)
        } catch let error as JamfAPIError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw JamfAPIError.timeout
        } catch {
            throw JamfAPIError.unavailable
        }
    }

    private func checkStatus(_ status: Int) throws {
        switch status {
        case 200: return
        case 401, 403: throw JamfAPIError.credentials
        case 408, 504: throw JamfAPIError.timeout
        default: throw JamfAPIError.unavailable
        }
    }

    private func endpoint(_ components: String...) -> URL {
        components.reduce(config.baseURL) { $0.appending(component: $1, directoryHint: .notDirectory) }
    }

    #if DEBUG
    func preflight() async throws -> (total: Int, packages: Int) {
        let entries = try await catalogEntries()
        let packages = entries.filter {
            guard let name = $0.fileName, let length = $0.length, let sha3 = $0.sha3 else { return false }
            return (try? PackageSpec(name: name, length: length, sha3: sha3)) != nil
        }.count
        return (entries.count, packages)
    }
    #endif
}

private final class RejectAPIRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

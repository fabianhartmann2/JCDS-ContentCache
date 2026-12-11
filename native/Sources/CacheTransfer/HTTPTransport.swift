import Foundation
import Network
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOTransportServices
import PlatformIPC
import Synchronization

struct ResponseWriter: Sendable {
    let channel: any Channel
    let measurement: MeasuredResponse?

    func write(_ part: HTTPServerResponsePart) async throws {
        // In particular, a Network.framework channel can still have queued TLS
        // records after an async writer accepts data. Wait for the write promise
        // before closing this one-request connection.
        measurement?.starting(part)
        try await channel.writeAndFlush(part).get()
        measurement?.written(part)
    }
}

/// Close the listening socket at once and give admitted requests time to finish.
public final class GatewayListenerControl: Sendable {
    private struct Connection {
        let channel: any Channel
        var admitted = false
    }

    private struct State {
        var stopped = false
        var listener: (any Channel)?
        var connections: [ObjectIdentifier: Connection] = [:]
    }

    private let state = Mutex(State())
    public init() {}

    public var isStopped: Bool { state.withLock { $0.stopped } }

    public func stop(grace: Duration = .seconds(30)) {
        let closing = state.withLock { state -> (listener: (any Channel)?, idle: [any Channel])? in
            guard !state.stopped else { return nil }
            state.stopped = true
            let idle = state.connections.values.filter { !$0.admitted }.map(\.channel)
            let listener = state.listener
            state.listener = nil
            return (listener, idle)
        }
        guard let closing else { return }
        closing.listener?.close(promise: nil)
        for channel in closing.idle { channel.close(promise: nil) }
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            let remaining = self?.state.withLock { $0.connections.values.map(\.channel) } ?? []
            for channel in remaining { channel.close(promise: nil) }
        }
    }

    fileprivate func attach(_ listener: any Channel) -> Bool {
        state.withLock {
            guard !$0.stopped else { return false }
            $0.listener = listener
            return true
        }
    }

    fileprivate func track(_ channel: any Channel) -> Bool {
        state.withLock {
            guard !$0.stopped else { return false }
            $0.connections[ObjectIdentifier(channel)] = Connection(channel: channel)
            return true
        }
    }

    fileprivate func admit(_ channel: any Channel) -> Bool {
        state.withLock {
            guard !$0.stopped else { return false }
            $0.connections[ObjectIdentifier(channel)]?.admitted = true
            return true
        }
    }

    fileprivate func remove(_ channel: any Channel) {
        _ = state.withLock { $0.connections.removeValue(forKey: ObjectIdentifier(channel)) }
    }

    fileprivate func detach() {
        state.withLock { $0.listener = nil }
    }
}

enum HTTPTransport {
    private typealias Connection = NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>

    static func serve(
        at address: SocketAddress, tls: NWProtocolTLS.Options? = nil, traffic: GatewayTraffic? = nil,
        control: GatewayListenerControl? = nil, onReady: @Sendable (SocketAddress) throws -> Void,
        handle: @escaping @Sendable (HTTPRequestHead, ResponseWriter) async throws -> Void
    ) async throws {
        if let tls {
            let group = NIOTSEventLoopGroup()
            do {
                let server = try await NIOTSListenerBootstrap(group: group)
                    .tlsOptions(tls)
                    .bind(to: address, childChannelInitializer: configureConnection)
                try await receiveConnections(server, traffic: traffic, control: control, onReady: onReady, handle: handle)
            } catch {
                try? await group.shutdownGracefully()
                throw error
            }
            try await group.shutdownGracefully()
        } else {
            let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(ChannelOptions.backlog, value: 64)
                .bind(to: address, childChannelInitializer: configureConnection)
            try await receiveConnections(server, traffic: traffic, control: control, onReady: onReady, handle: handle)
        }
    }

    private static func configureConnection(_ channel: any Channel) -> EventLoopFuture<Connection> {
        channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.configureHTTPServerPipeline(withPipeliningAssistance: false)
            return try Connection(wrappingChannelSynchronously: channel)
        }
    }

    private static func receiveConnections(
        _ server: NIOAsyncChannel<Connection, Never>, traffic: GatewayTraffic?, control: GatewayListenerControl?,
        onReady: @Sendable (SocketAddress) throws -> Void,
        handle: @escaping @Sendable (HTTPRequestHead, ResponseWriter) async throws -> Void
    ) async throws {
        defer { control?.detach() }
        try await server.executeThenClose { connections in
            guard control?.attach(server.channel) != false else { return }
            guard let address = server.channel.localAddress else { throw CacheError.invalidStore }
            try onReady(address)
            try await withThrowingDiscardingTaskGroup { group in
                do {
                    for try await connection in connections {
                        let channel = connection.channel
                        guard control?.track(channel) != false else {
                            channel.close(promise: nil)
                            continue
                        }
                        group.addTask {
                            defer { control?.remove(channel) }
                            do {
                                try await connection.executeThenClose { inbound, _ in
                                    if let control {
                                        let (closed, signal) = AsyncStream<Void>.makeStream()
                                        channel.closeFuture.whenComplete { _ in signal.finish() }
                                        try await withThrowingTaskGroup(of: Void.self) { tasks in
                                            tasks.addTask {
                                                try await respond(inbound, channel: channel, traffic: traffic, control: control, handle: handle)
                                            }
                                            tasks.addTask { for await _ in closed {} }
                                            defer { tasks.cancelAll() }
                                            _ = try await tasks.next()
                                        }
                                    } else {
                                        try await respond(inbound, channel: channel, traffic: traffic, control: nil, handle: handle)
                                    }
                                }
                            } catch {
                                // Client failures do not stop the listener or the upstream fill.
                            }
                        }
                    }
                } catch where control?.isStopped == true {
                    // The socket is closed intentionally. Let the active child requests finish.
                }
            }
        }
    }

    private static func respond(
        _ inbound: NIOAsyncChannelInboundStream<HTTPServerRequestPart>, channel: any Channel,
        traffic: GatewayTraffic?, control: GatewayListenerControl?,
        handle: @escaping @Sendable (HTTPRequestHead, ResponseWriter) async throws -> Void
    ) async throws {
        var iterator = inbound.makeAsyncIterator()
        guard case .head(let request)? = try await iterator.next(), control?.admit(channel) != false else { return }
        let measurement = traffic?.response(for: request, peer: channel.remoteAddress?.ipAddress)
        if let measurement {
            channel.closeFuture.whenComplete { _ in measurement.finishDownload() }
        }
        defer {
            if let traffic, let measurement { traffic.record(measurement) }
        }
        let outbound = ResponseWriter(channel: channel, measurement: measurement)
        guard request.headers.first(name: "Transfer-Encoding") == nil,
              request.headers.first(name: "Content-Length").map({ $0 == "0" }) ?? true else {
            try await sendStatus(.badRequest, to: outbound)
            return
        }
        try await handle(request, outbound)
    }

    static func sendStatus(
        _ status: HTTPResponseStatus, headers: HTTPHeaders = .init(), to writer: ResponseWriter
    ) async throws {
        try await sendHead(status, length: 0, headers: headers, to: writer)
        try await writer.write(.end(nil))
    }

    static func sendHead(
        _ status: HTTPResponseStatus, length: Int64, headers: HTTPHeaders, to writer: ResponseWriter
    ) async throws {
        var headers = headers
        headers.add(name: "Connection", value: "close")
        headers.add(name: "Content-Length", value: String(length))
        try await writer.write(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers)))
    }

    static func sendJSON<Value: Encodable>(
        _ value: Value, status: HTTPResponseStatus = .ok, headOnly: Bool = false,
        headers: HTTPHeaders = .init(), to writer: ResponseWriter
    ) async throws {
        try await sendJSONData(JSONEncoder().encode(value), status: status, headOnly: headOnly, headers: headers, to: writer)
    }

    static func sendJSONData(
        _ data: Data, status: HTTPResponseStatus = .ok, headOnly: Bool = false,
        headers: HTTPHeaders = .init(), to writer: ResponseWriter
    ) async throws {
        var headers = headers
        headers.add(name: "Content-Type", value: "application/json")
        headers.add(name: "Cache-Control", value: "no-store")
        try await sendHead(status, length: Int64(data.count), headers: headers, to: writer)
        if !headOnly { try await writer.write(.body(.byteBuffer(ByteBuffer(bytes: data)))) }
        try await writer.write(.end(nil))
    }

    static func requestFill(name: String, socket: String, timeout: Duration) async throws -> FillResult {
        guard let target = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw CacheError.invalidPackagePath
        }
        let (reply, _) = try await controlRequest(socket: socket, method: .POST, path: "/fills/\(target)", timeout: timeout)
        switch reply.status {
        case .notFound: return .missing
        case .serviceUnavailable: return .busy
        case .insufficientStorage: return .insufficientStorage
        case .gatewayTimeout: return .upstreamTimeout
        case .badGateway: return .upstreamError
        case .ok, .accepted:
            guard let length = reply.headers.first(name: "X-Cache-Length").flatMap(Int64.init),
                  let digest = reply.headers.first(name: "X-Cache-SHA3") else { throw CacheError.fillFailed }
            let package = try PackageSpec(name: name, length: length, sha3: digest)
            if reply.status == .ok { return .local(package) }
            guard let value = reply.headers.first(name: "X-Cache-Flight"),
                  let id = UUID(uuidString: value),
                  let origin = reply.headers.first(name: "X-Package-Source"),
                  let source = PackageSource(rawValue: origin), source != .local else { throw CacheError.fillFailed }
            return .accepted(package, id, source)
        default: throw CacheError.fillFailed
        }
    }

    static func helperMetrics(socket: String) async throws -> FillMetrics {
        let (reply, data) = try await controlRequest(socket: socket, method: .GET, path: "/status", timeout: .seconds(2),
                                                     bodyLimit: 4_096)
        guard reply.status == .ok else { throw CacheError.invalidStore }
        return try JSONDecoder().decode(FillMetrics.self, from: data)
    }

    private static func controlRequest(
        socket: String, method: HTTPMethod, path: String, timeout: Duration, bodyLimit: Int = 0
    ) async throws -> (HTTPResponseHead, Data) {
        try await withThrowingTaskGroup(of: (HTTPResponseHead, Data).self) { group in
            group.addTask { try await performControlRequest(socket: socket, method: method, path: path, bodyLimit: bodyLimit) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CacheError.fillTimedOut
            }
            defer { group.cancelAll() }
            guard let response = try await group.next() else { throw CacheError.fillFailed }
            return response
        }
    }

    private static func performControlRequest(
        socket: String, method: HTTPMethod, path: String, bodyLimit: Int
    ) async throws -> (HTTPResponseHead, Data) {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(2))
            .connect(to: SocketAddress(unixDomainSocketPath: socket)) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    return try NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>(
                        wrappingChannelSynchronously: channel
                    )
                }
            }
        return try await channel.executeThenClose { inbound, outbound in
            let headers: HTTPHeaders = ["Host": "localhost", "Connection": "close", "Content-Length": "0"]
            try await outbound.write(.head(HTTPRequestHead(version: .http1_1, method: method, uri: path, headers: headers)))
            try await outbound.write(.end(nil))
            var iterator = inbound.makeAsyncIterator()
            guard case .head(let reply)? = try await iterator.next() else { throw CacheError.fillFailed }
            if bodyLimit == 0 { return (reply, Data()) }
            var data = Data()
            while let part = try await iterator.next() {
                switch part {
                case .body(let buffer):
                    guard buffer.readableBytes <= bodyLimit - data.count else { throw CacheError.invalidStore }
                    data.append(contentsOf: buffer.readableBytesView)
                case .end: return (reply, data)
                case .head: throw CacheError.invalidStore
                }
            }
            throw CacheError.invalidStore
        }
    }
}

import Darwin
import Foundation
import NIOHTTP1
import PlatformIPC

struct PackageTelemetry: Sendable {
    let id = UUID().uuidString.lowercased()
    let filename: String?
    let subnet: String?
    let clientIP: String?
    let method: String
    let range: String?
    let clientKind: String

    init(request: HTTPRequestHead, peer: String?, debug: Bool) {
        filename = try? PackagePath.filename(from: request.uri)
        let address = peer.flatMap(Self.networkAddress)
        subnet = address?.subnet ?? "Unbekannt"
        clientIP = debug ? address?.host : nil
        method = request.method == .GET ? "GET" : request.method == .HEAD ? "HEAD" : "OTHER"
        range = Self.safeRange(request.headers.first(name: "Range"))
        let agent = String((request.headers.first(name: "User-Agent") ?? "").prefix(256)).lowercased()
        if agent.contains("jamf") { clientKind = "Jamf" }
        else if ["storedownloadd", "softwareupdated", "nsurlsessiond"].contains(where: agent.contains) { clientKind = "macOS" }
        else if agent.contains("installer") { clientKind = "macOS Installer" }
        else if agent.contains("curl") { clientKind = "curl" }
        else if agent.contains("mozilla") { clientKind = "Browser" }
        else { clientKind = agent.isEmpty ? "Unbekannt" : "Andere" }
    }

    func event(result: MeasuredResponse.Result, at time: Date, debug: Bool) -> ObservedEvent {
        let issue = Self.failureReason(result)
        var event = observation(id: id, time: time, level: issue == nil ? .success : .error,
                                title: issue ?? "Paket ausgeliefert", result: result, debug: debug)
        event.bytes = result.bytes
        event.milliseconds = Int(result.seconds * 1_000)
        event.incomplete = !result.complete
        return event
    }

    func startEvent(result: MeasuredResponse.Result, debug: Bool) -> ObservedEvent {
        var event = observation(id: id + "-start", time: .now, level: .success,
                                title: "Paketübertragung gestartet", result: result, debug: debug)
        event.startedDownload = true
        return event
    }

    private func observation(id: String, time: Date, level: EventLevel, title: String,
                             result: MeasuredResponse.Result, debug: Bool) -> ObservedEvent {
        var event = ObservedEvent(id: id, time: time, kind: .request, level: level, title: title)
        event.filename = filename
        event.subnet = subnet
        event.clientIP = debug ? clientIP : nil
        event.origin = (result.telemetrySource ?? result.source).map(PackageOrigin.init)
        event.servedFrom = result.source.map(PackageOrigin.init)
        event.status = result.status
        event.method = method
        event.range = range
        event.contentRange = result.contentRange
        event.clientKind = clientKind
        event.upstreamMilliseconds = result.upstreamMilliseconds
        event.upstreamStatus = result.upstreamStatus
        event.correlation = result.flight?.uuidString.lowercased()
        return event
    }

    static func safeRange(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 96 else { return nil }
        let valid = value.hasPrefix("bytes=") || value.hasPrefix("bytes ")
        guard valid, value.utf8.dropFirst(6).allSatisfy({ (48...57).contains($0) || [45, 44, 47, 42, 32].contains($0) }) else { return nil }
        return value
    }

    static func networkAddress(_ value: String) -> (host: String, subnet: String)? {
        let unscoped = value.split(separator: "%", maxSplits: 1).first.map(String.init) ?? value
        var ipv4 = in_addr()
        if inet_pton(AF_INET, unscoped, &ipv4) == 1 {
            return withUnsafeBytes(of: ipv4) {
                let host = "\($0[0]).\($0[1]).\($0[2]).\($0[3])"
                return (host, $0[0] == 127 ? "Lokal" : "\($0[0]).\($0[1]).\($0[2]).0/24")
            }
        }
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET6, unscoped, &ipv6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
        if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10...11] == [255, 255] {
            return networkAddress(bytes[12...15].map(String.init).joined(separator: "."))
        }
        if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes.last == 1 { return ("::1", "Lokal") }
        var address = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &ipv6, &address, socklen_t(address.count)) != nil else { return nil }
        let host = String(decoding: address.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        _ = withUnsafeMutableBytes(of: &ipv6) { $0[8..<16].initializeMemory(as: UInt8.self, repeating: 0) }
        guard inet_ntop(AF_INET6, &ipv6, &address, socklen_t(address.count)) != nil else { return nil }
        let prefix = String(decoding: address.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return (host, prefix + "/64")
    }

    private static func failureReason(_ result: MeasuredResponse.Result) -> String? {
        switch result.status {
        case 400: return "Ungültige Paketanfrage"
        case 404: return "Paket nicht verfügbar oder nicht freigegeben"
        case 405: return "HTTP-Methode nicht unterstützt"
        case 416: return "Angeforderter Bytebereich nicht verfügbar"
        case 499: return "Verbindung vor der Antwort beendet"
        case 502: return "Upstream-Abruf fehlgeschlagen"
        case 503: return "Dienst oder Fill-Kapazität vorübergehend nicht verfügbar"
        case 504: return "Upstream-Zeitüberschreitung"
        case 507: return "Zu wenig Cache-Speicher"
        case 400...: return "Paketanfrage fehlgeschlagen"
        default: return result.complete ? nil : "Übertragung vorzeitig beendet"
        }
    }
}

private extension PackageOrigin {
    init(_ source: PackageSource) {
        switch source {
        case .local: self = .local
        case .upstream: self = .jcds
        case .inFlight: self = .shared
        }
    }
}

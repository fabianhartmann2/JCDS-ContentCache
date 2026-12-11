import Darwin
import Foundation
import PlatformIPC
import SystemConfiguration

struct NetworkCounters: Sendable {
    let interface: LinkInterface
    let received: UInt64
    let sent: UInt64
}

enum InterfaceTelemetry {
    static func sample() -> [NetworkCounters] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_UNSPEC, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0, size < 8_000_000 else { return [] }
        var data = Data(count: size + 16_384)
        size = data.count
        let status = data.withUnsafeMutableBytes { sysctl(&mib, u_int(mib.count), $0.baseAddress, &size, nil, 0) }
        guard status == 0 else { return [] }

        let known = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return data.withUnsafeBytes { bytes in
            var result: [NetworkCounters] = []
            var offset = 0
            while offset + 4 <= size {
                let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4, offset + length <= size else { break }
                defer { offset += length }
                guard Int32(bytes[offset + 3]) == RTM_IFINFO2, length >= MemoryLayout<if_msghdr2>.size else { continue }
                let header = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                guard header.ifm_flags & IFF_UP != 0, header.ifm_flags & IFF_LOOPBACK == 0 else { continue }
                var nameBytes = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                guard if_indextoname(UInt32(header.ifm_index), &nameBytes) != nil else { continue }
                let name = String(decoding: nameBytes.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                let interface = known.first { SCNetworkInterfaceGetBSDName($0) as String? == name }
                guard interface != nil || name.hasPrefix("en") || name.hasPrefix("bond") || name.hasPrefix("bridge") else { continue }
                let label = interface.flatMap { SCNetworkInterfaceGetLocalizedDisplayName($0) as String? } ?? name
                let link = LinkInterface(id: name, label: label, megabitsPerSecond: interface.flatMap(activeEthernetSpeed))
                result.append(NetworkCounters(interface: link, received: header.ifm_data.ifi_ibytes, sent: header.ifm_data.ifi_obytes))
            }
            return result
        }
    }

    private static func activeEthernetSpeed(_ interface: SCNetworkInterface) -> Double? {
        guard SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeEthernet else { return nil }
        var active: Unmanaged<CFDictionary>?
        guard SCNetworkInterfaceCopyMediaOptions(interface, nil, &active, nil, false),
              let properties = active?.takeRetainedValue() as? [String: Any],
              let media = properties[kSCPropNetEthernetMediaSubType as String] as? String else { return nil }
        return ethernetMegabits(media: media)
    }

    static func ethernetMegabits(media: String) -> Double? {
        let media = media.lowercased()
        guard let base = media.range(of: "base") else { return nil }
        let headline = media[..<base.lowerBound]
        if headline.hasSuffix("g"), let rate = Double(headline.dropLast()), rate > 0 { return rate * 1_000 }
        if let rate = Double(headline), rate > 0 { return rate }
        return nil
    }
}

struct NetworkSampler {
    private struct Baseline {
        let monotonic: ContinuousClock.Instant
        let counters: NetworkCounters
    }

    private var previous: [String: Baseline] = [:]
    private var episodes: [String: LinkIncident] = [:]
    private let threshold = ObservabilityStore.networkThreshold / 100

    mutating func ingest(_ sample: [NetworkCounters], at now: Date, tick: ContinuousClock.Instant,
                         reading: (LinkInterface, LinkSample) -> Void, incident: (LinkIncident) -> Void) {
        let active = Set(sample.map { $0.interface.id })
        previous = previous.filter { active.contains($0.key) }
        episodes = episodes.filter { active.contains($0.value.interface) }
        for current in sample {
            let name = current.interface.id
            let earlier = previous.updateValue(Baseline(monotonic: tick, counters: current), forKey: name)
            guard let earlier,
                  current.received >= earlier.counters.received, current.sent >= earlier.counters.sent else {
                reset(name)
                continue
            }
            let duration = earlier.monotonic.duration(to: tick).components
            let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            guard elapsed >= 1, elapsed <= 15 else { reset(name); continue }
            let receive = Double(current.received - earlier.counters.received) * 8 / 1_000_000 / elapsed
            let send = Double(current.sent - earlier.counters.sent) * 8 / 1_000_000 / elapsed
            reading(current.interface, LinkSample(time: now, receive: receive, send: send))
            guard let speed = current.interface.megabitsPerSecond, speed > 0,
                  speed == earlier.counters.interface.megabitsPerSecond else { reset(name); continue }
            for (direction, throughput) in [(LinkDirection.rx, receive), (.tx, send)] {
                let key = name + direction.rawValue
                guard throughput > speed * threshold else { episodes[key] = nil; continue }
                var event = episodes[key] ?? LinkIncident(interface: name, started: now.addingTimeInterval(-elapsed),
                                                          ended: now, direction: direction, peak: throughput, capacity: speed)
                event.ended = now
                event.peak = max(event.peak, throughput)
                episodes[key] = event
                if event.duration >= 60 { incident(event) }
            }
        }
    }

    private mutating func reset(_ name: String) {
        for direction in LinkDirection.allCases { episodes[name + direction.rawValue] = nil }
    }
}

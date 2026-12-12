import Foundation
import Darwin
import SystemConfiguration

struct HotspotRule: Codable, Identifiable, Equatable {
    var id: String
    var label: String
    var gatewayMac: String?
    var gatewayIP: String?
    var subnetCIDR: String?
    var interfaceName: String?
    var ssid: String?
    var matchBySubnetOnly: Bool = false

    init(
        id: String,
        label: String,
        gatewayMac: String? = nil,
        gatewayIP: String? = nil,
        subnetCIDR: String? = nil,
        interfaceName: String? = nil,
        ssid: String? = nil,
        matchBySubnetOnly: Bool = false
    ) {
        self.id = id
        self.label = label
        self.gatewayMac = gatewayMac
        self.gatewayIP = gatewayIP
        self.subnetCIDR = subnetCIDR
        self.interfaceName = interfaceName
        self.ssid = ssid
        self.matchBySubnetOnly = matchBySubnetOnly
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        gatewayMac = try c.decodeIfPresent(String.self, forKey: .gatewayMac)
        gatewayIP = try c.decodeIfPresent(String.self, forKey: .gatewayIP)
        subnetCIDR = try c.decodeIfPresent(String.self, forKey: .subnetCIDR)
        interfaceName = try c.decodeIfPresent(String.self, forKey: .interfaceName)
        ssid = try c.decodeIfPresent(String.self, forKey: .ssid)
        matchBySubnetOnly = try c.decodeIfPresent(Bool.self, forKey: .matchBySubnetOnly) ?? false
    }
}

struct NetworkSnapshot: Equatable {
    var primaryInterface: String?
    var localIP: String?
    var subnetCIDR: String?
    var gatewayIP: String?
    var gatewayMac: String?
    var ssid: String?
    var activeSubnets: [String]

    static let empty = NetworkSnapshot(
        primaryInterface: nil,
        localIP: nil,
        subnetCIDR: nil,
        gatewayIP: nil,
        gatewayMac: nil,
        ssid: nil,
        activeSubnets: []
    )

    var hasUsableNetwork: Bool {
        !(localIP ?? "").isEmpty || !(gatewayIP ?? "").isEmpty || !activeSubnets.isEmpty
    }

    var networkIdentityKey: String {
        [
            primaryInterface ?? "",
            subnetCIDR ?? "",
            gatewayIP ?? "",
            gatewayMac ?? "",
            ssid ?? "",
            activeSubnets.sorted().joined(separator: ",")
        ].joined(separator: "|")
    }

    var summaryText: String {
        guard hasUsableNetwork else { return "当前未连接可用的局域网或热点" }
        var parts: [String] = []
        if let ssid = ssid, !ssid.isEmpty {
            parts.append("Wi-Fi: \(ssid)")
        } else if let iface = primaryInterface, !iface.isEmpty {
            parts.append("网卡: \(iface)")
        }
        if let localIP = localIP, !localIP.isEmpty {
            parts.append("本机 \(localIP)")
        }
        if let subnetCIDR = subnetCIDR, !subnetCIDR.isEmpty {
            parts.append("网段 \(subnetCIDR)")
        }
        if let gatewayIP = gatewayIP, !gatewayIP.isEmpty {
            if let gatewayMac = gatewayMac, !gatewayMac.isEmpty {
                parts.append("网关 \(gatewayIP) (\(gatewayMac))")
            } else {
                parts.append("网关 \(gatewayIP)")
            }
        }
        return parts.joined(separator: " · ")
    }
}

enum HotspotEvaluation: Equatable {
    case disabled
    case overrideActive
    case matched(HotspotRule)
    case standby(reason: String)

    var isStandby: Bool {
        if case .standby = self { return true }
        return false
    }

    var matchedRule: HotspotRule? {
        if case .matched(let rule) = self { return rule }
        return nil
    }
}

enum HotspotPolicy {
    static func normalizeMac(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let cleaned = raw.replacingOccurrences(of: "-", with: ":").lowercased()
        let parts = cleaned.split(separator: ":")
        guard parts.count == 6 else { return nil }
        var octets: [String] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 2, let byte = UInt8(part, radix: 16) else { return nil }
            octets.append(String(format: "%02x", byte))
        }
        let normalized = octets.joined(separator: ":")
        if normalized == "00:00:00:00:00:00" || normalized == "ff:ff:ff:ff:ff:ff" {
            return nil
        }
        return normalized
    }

    static func subnetCIDR(ip: String, netmask: String) -> String? {
        var ipAddr = in_addr()
        var maskAddr = in_addr()
        guard inet_pton(AF_INET, ip, &ipAddr) == 1,
              inet_pton(AF_INET, netmask, &maskAddr) == 1 else {
            return nil
        }
        let ipHost = UInt32(bigEndian: ipAddr.s_addr)
        let maskHost = UInt32(bigEndian: maskAddr.s_addr)
        guard maskHost != 0 else { return nil }
        let prefix = maskHost.nonzeroBitCount
        var netAddr = in_addr(s_addr: (ipHost & maskHost).bigEndian)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &netAddr, &buf, socklen_t(buf.count)) != nil else { return nil }
        return "\(String(cString: buf))/\(prefix)"
    }

    static func isIgnoredInterface(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("lo")
            || lower.hasPrefix("utun")
            || lower.hasPrefix("awdl")
            || lower.hasPrefix("llw")
            || lower.hasPrefix("gif")
            || lower.hasPrefix("stf")
            || lower.hasPrefix("ap")
            || lower.hasPrefix("p2p")
    }

    static func isUsableIPv4(_ ip: String) -> Bool {
        !ip.isEmpty
            && !ip.hasPrefix("127.")
            && !ip.hasPrefix("169.254.")
            && !ip.hasPrefix("198.18.")
            && !ip.hasPrefix("198.19.")
            && ip != "0.0.0.0"
    }

    static func makeRule(from snapshot: NetworkSnapshot) -> HotspotRule? {
        guard snapshot.hasUsableNetwork else { return nil }
        let mac = normalizeMac(snapshot.gatewayMac)
        let gw = snapshot.gatewayIP?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cidr = snapshot.subnetCIDR?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ssid = snapshot.ssid?.trimmingCharacters(in: .whitespacesAndNewlines)
        let iface = snapshot.primaryInterface?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mac != nil || !(gw ?? "").isEmpty || !(cidr ?? "").isEmpty || !(ssid ?? "").isEmpty else {
            return nil
        }
        var titleParts: [String] = []
        if let ssid = ssid, !ssid.isEmpty {
            titleParts.append(ssid)
        } else if let cidr = cidr, !cidr.isEmpty {
            titleParts.append("热点 \(cidr)")
        } else if let gw = gw, !gw.isEmpty {
            titleParts.append("网关 \(gw)")
        }
        if let mac = mac {
            titleParts.append("MAC \(String(mac.suffix(8)).uppercased())")
        } else if let gw = gw, !gw.isEmpty, !(titleParts.first?.contains(gw) ?? false) {
            titleParts.append("网关 \(gw)")
        }
        let isWindowsHotspotSubnet = cidr == "192.168.137.0/24" || gw == "192.168.137.1"
        return HotspotRule(
            id: UUID().uuidString.lowercased(),
            label: titleParts.joined(separator: " · "),
            gatewayMac: mac,
            gatewayIP: (gw?.isEmpty ?? true) ? nil : gw,
            subnetCIDR: (cidr?.isEmpty ?? true) ? nil : cidr,
            interfaceName: (iface?.isEmpty ?? true) ? nil : iface,
            ssid: (ssid?.isEmpty ?? true) ? nil : ssid,
            matchBySubnetOnly: isWindowsHotspotSubnet
        )
    }

    static func isDuplicateRule(_ candidate: HotspotRule, in existing: [HotspotRule]) -> Bool {
        let candMac = normalizeMac(candidate.gatewayMac)
        return existing.contains { rule in
            let ruleMac = normalizeMac(rule.gatewayMac)
            if let cm = candMac, let rm = ruleMac {
                return cm == rm && rule.subnetCIDR == candidate.subnetCIDR
            }
            if let cs = candidate.ssid, !cs.isEmpty, rule.ssid == cs {
                return true
            }
            return rule.gatewayIP == candidate.gatewayIP && rule.subnetCIDR == candidate.subnetCIDR
        }
    }

    static func matches(rule: HotspotRule, snapshot: NetworkSnapshot) -> Bool {
        let ruleMac = normalizeMac(rule.gatewayMac)
        let snapMac = normalizeMac(snapshot.gatewayMac)
        if !rule.matchBySubnetOnly, let rMac = ruleMac, let sMac = snapMac {
            if rMac == sMac { return true }
            // 双方都已明确拿到网关 MAC 且不同，说明不是同一台热点/路由器（防同网段误触发）
            return false
        }
        if let rSsid = rule.ssid, !rSsid.isEmpty, let sSsid = snapshot.ssid, !sSsid.isEmpty {
            if rSsid == sSsid { return true }
        }
        if let rCidr = rule.subnetCIDR, !rCidr.isEmpty {
            let subnetMatched = snapshot.subnetCIDR == rCidr || snapshot.activeSubnets.contains(rCidr)
            if subnetMatched {
                if let rGw = rule.gatewayIP, !rGw.isEmpty {
                    if let sGw = snapshot.gatewayIP, !sGw.isEmpty {
                        return rGw == sGw
                    }
                    return false
                }
                return true
            }
        }
        if (rule.matchBySubnetOnly || ruleMac == nil), rule.subnetCIDR == nil, let rGw = rule.gatewayIP, !rGw.isEmpty {
            return snapshot.gatewayIP == rGw
        }
        return false
    }

    static func evaluate(enabled: Bool, rules: [HotspotRule], temporaryOverride: Bool, snapshot: NetworkSnapshot) -> HotspotEvaluation {
        guard enabled else { return .disabled }
        if temporaryOverride { return .overrideActive }
        guard !rules.isEmpty else {
            return .standby(reason: "已开启热点自动启停，请先连接台式机热点并“一键添加当前热点”")
        }
        if let matched = rules.first(where: { matches(rule: $0, snapshot: snapshot) }) {
            return .matched(matched)
        }
        if snapshot.hasUsableNetwork {
            return .standby(reason: "当前网络未匹配已保存的热点，已进入低占用待机")
        }
        return .standby(reason: "等待连接台式机热点或局域网")
    }
}

final class HotspotMonitor {
    private let queue = DispatchQueue(label: "LinkDesk.HotspotMonitor")
    private let onChange: (NetworkSnapshot) -> Void
    private var store: SCDynamicStore?
    private var debounceWork: DispatchWorkItem?
    private var arpRetryWork: DispatchWorkItem?
    private var arpSecondRetryWork: DispatchWorkItem?
    private var lastArpProbeIP: String?
    private var stopped = false

    init(onChange: @escaping (NetworkSnapshot) -> Void) {
        self.onChange = onChange
    }

    func start() {
        queue.async { [weak self] in
            guard let self = self, !self.stopped else { return }
            var context = SCDynamicStoreContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            let callback: SCDynamicStoreCallBack = { _, _, info in
                guard let info = info else { return }
                let monitor = Unmanaged<HotspotMonitor>.fromOpaque(info).takeUnretainedValue()
                monitor.scheduleSnapshot(delay: 0.35)
            }
            guard let dynamicStore = SCDynamicStoreCreate(nil, "local.linkdesk.hotspot" as CFString, callback, &context) else {
                self.emitSnapshot(Self.captureSnapshot())
                return
            }
            let patterns = [
                "State:/Network/Global/IPv4",
                "State:/Network/Interface/[^/]+/IPv4",
                "State:/Network/Interface/[^/]+/AirPort"
            ] as CFArray
            SCDynamicStoreSetNotificationKeys(dynamicStore, nil, patterns)
            SCDynamicStoreSetDispatchQueue(dynamicStore, self.queue)
            self.store = dynamicStore
            self.emitSnapshot(Self.captureSnapshot())
        }
    }

    func refreshNow() {
        scheduleSnapshot(delay: 0.0)
    }

    func stop() {
        queue.sync {
            stopped = true
            debounceWork?.cancel(); debounceWork = nil
            arpRetryWork?.cancel(); arpRetryWork = nil
            arpSecondRetryWork?.cancel(); arpSecondRetryWork = nil
            if let dynamicStore = store {
                SCDynamicStoreSetDispatchQueue(dynamicStore, nil)
                store = nil
            }
        }
    }

    deinit {
        stop()
    }

    private func scheduleSnapshot(delay: TimeInterval) {
        queue.async { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.debounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.stopped else { return }
                self.emitSnapshot(Self.captureSnapshot())
            }
            self.debounceWork = work
            if delay <= 0 {
                work.perform()
            } else {
                self.queue.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    private func emitSnapshot(_ snapshot: NetworkSnapshot) {
        if let gw = snapshot.gatewayIP, !gw.isEmpty, snapshot.gatewayMac == nil, lastArpProbeIP != gw {
            lastArpProbeIP = gw
            Self.triggerArpResolution(for: gw)
            arpRetryWork?.cancel()
            arpSecondRetryWork?.cancel()
            let retry = DispatchWorkItem { [weak self] in
                guard let self = self, !self.stopped else { return }
                let updated = Self.captureSnapshot()
                DispatchQueue.main.async { self.onChange(updated) }
                if updated.gatewayMac == nil, updated.gatewayIP == gw {
                    Self.triggerArpResolution(for: gw)
                    let second = DispatchWorkItem { [weak self] in
                        guard let self = self, !self.stopped else { return }
                        let secondUpdated = Self.captureSnapshot()
                        DispatchQueue.main.async { self.onChange(secondUpdated) }
                    }
                    self.arpSecondRetryWork = second
                    self.queue.asyncAfter(deadline: .now() + 1.05, execute: second)
                }
            }
            arpRetryWork = retry
            queue.asyncAfter(deadline: .now() + 0.45, execute: retry)
        } else if snapshot.gatewayMac != nil || snapshot.gatewayIP == nil {
            lastArpProbeIP = snapshot.gatewayIP
        }
        DispatchQueue.main.async { [onChange] in
            onChange(snapshot)
        }
    }

    static func captureSnapshot() -> NetworkSnapshot {
        let globalDict = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let primaryIf = globalDict?["PrimaryInterface"] as? String
        let router = globalDict?["Router"] as? String

        var head: UnsafeMutablePointer<ifaddrs>?
        var primaryIP: String?
        var primaryCIDR: String?
        var activeSubnets: [String] = []
        var fallbackIf: String?
        var fallbackIP: String?
        var fallbackCIDR: String?

        if getifaddrs(&head) == 0, let first = head {
            defer { freeifaddrs(first) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let item = cursor {
                defer { cursor = item.pointee.ifa_next }
                let name = String(cString: item.pointee.ifa_name)
                guard !HotspotPolicy.isIgnoredInterface(name),
                      (item.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                      let addr = item.pointee.ifa_addr,
                      addr.pointee.sa_family == UInt8(AF_INET) else { continue }
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
                let ip = String(cString: hostBuf)
                guard HotspotPolicy.isUsableIPv4(ip) else { continue }

                var cidr: String?
                if let mask = item.pointee.ifa_netmask, mask.pointee.sa_family == UInt8(AF_INET) {
                    var maskBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(mask, socklen_t(mask.pointee.sa_len), &maskBuf, socklen_t(maskBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        cidr = HotspotPolicy.subnetCIDR(ip: ip, netmask: String(cString: maskBuf))
                    }
                }
                if let cidr = cidr, !activeSubnets.contains(cidr) {
                    activeSubnets.append(cidr)
                }
                if name == primaryIf {
                    primaryIP = ip
                    primaryCIDR = cidr
                } else if fallbackIP == nil || name.hasPrefix("en") && !(fallbackIf ?? "").hasPrefix("en") {
                    fallbackIf = name
                    fallbackIP = ip
                    fallbackCIDR = cidr
                }
            }
        }

        let chosenIf = primaryIP != nil ? primaryIf : fallbackIf
        let chosenIP = primaryIP ?? fallbackIP
        let chosenCIDR = primaryCIDR ?? fallbackCIDR
        let gwMac = router.flatMap { lookupArpMac(for: $0) }
        var ssid: String?
        if let iface = chosenIf,
           let airport = SCDynamicStoreCopyValue(nil, "State:/Network/Interface/\(iface)/AirPort" as CFString) as? [String: Any] {
            ssid = (airport["SSID_STR"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if ssid?.isEmpty == true { ssid = nil }
        }

        return NetworkSnapshot(
            primaryInterface: chosenIf,
            localIP: chosenIP,
            subnetCIDR: chosenCIDR,
            gatewayIP: router,
            gatewayMac: gwMac,
            ssid: ssid,
            activeSubnets: activeSubnets.sorted()
        )
    }

    private static func triggerArpResolution(for gatewayIP: String) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(9).bigEndian
        guard inet_pton(AF_INET, gatewayIP, &addr.sin_addr) == 1 else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                var empty: UInt8 = 0
                _ = Darwin.sendto(fd, &empty, 0, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func lookupArpMac(for gatewayIP: String) -> String? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var needed = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: needed)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &needed, nil, 0) == 0 else { return nil }

        let sdlFamily = UInt8(AF_LINK)
        let inetFamily = UInt8(AF_INET)
        return buffer.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            var offset = 0
            while offset + MemoryLayout<rt_msghdr>.size <= needed {
                let rtm = base.advanced(by: offset).assumingMemoryBound(to: rt_msghdr.self).pointee
                let msgLen = Int(rtm.rtm_msglen)
                guard msgLen >= MemoryLayout<rt_msghdr>.size, offset + msgLen <= needed else { break }
                let saPtr = base.advanced(by: offset + MemoryLayout<rt_msghdr>.size)
                let sin = saPtr.assumingMemoryBound(to: sockaddr_in.self).pointee
                if sin.sin_family == inetFamily {
                    var addr = sin.sin_addr
                    var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &text, socklen_t(text.count)) != nil,
                       String(cString: text) == gatewayIP {
                        let sinLen = max(Int(sin.sin_len), MemoryLayout<sockaddr>.size)
                        let roundedSinLen = (sinLen + MemoryLayout<UInt32>.size - 1) & ~(MemoryLayout<UInt32>.size - 1)
                        let sdlOffset = offset + MemoryLayout<rt_msghdr>.size + roundedSinLen
                        if sdlOffset + MemoryLayout<sockaddr_dl>.size <= offset + msgLen {
                            let sdlPtr = base.advanced(by: sdlOffset)
                            let sdl = sdlPtr.assumingMemoryBound(to: sockaddr_dl.self).pointee
                            if sdl.sdl_family == sdlFamily && sdl.sdl_alen == 6 {
                                let nameOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) ?? 8
                                let llOffset = sdlOffset + nameOffset + Int(sdl.sdl_nlen)
                                if llOffset + 6 <= offset + msgLen {
                                    let macBytes = (0..<6).map { i in
                                        String(format: "%02x", base.advanced(by: llOffset + i).load(as: UInt8.self))
                                    }.joined(separator: ":")
                                    if let valid = HotspotPolicy.normalizeMac(macBytes) {
                                        return valid
                                    }
                                }
                            }
                        }
                    }
                }
                offset += msgLen
            }
            return nil
        }
    }
}

import Foundation
import Darwin

struct FlowPeerInfo: Identifiable, Equatable, Codable {
    var id: String // machineId
    var name: String
    var platform: String
    var address: String
    var lastSeen: Double

    var online: Bool {
        Date().timeIntervalSince1970 - lastSeen < 20
    }
}

private struct FlowBeacon: Codable {
    var magic = "linkdesk-beacon-v1"
    let id: String
    let name: String
    let platform: String
}

final class FlowDiscovery {
    private let queue = DispatchQueue(label: "LinkDesk.Discovery", qos: .utility)
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var stopped = true
    private var lowPower = false
    private let ownId: String
    private let ownName: String
    private let onPeer: (FlowPeerInfo) -> Void

    init(ownId: String, ownName: String, onPeer: @escaping (FlowPeerInfo) -> Void) {
        self.ownId = ownId
        self.ownName = ownName
        self.onPeer = onPeer
    }

    func setLowPower(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self = self, self.lowPower != enabled else { return }
            self.lowPower = enabled
            guard !self.stopped, let t = self.timer else { return }
            let interval: TimeInterval = enabled ? 15.0 : 3.0
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(500))
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self = self, self.stopped else { return }
            let sock = socket(AF_INET, SOCK_DGRAM, 0)
            guard sock >= 0 else { return }
            var one: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(sock, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK) }

            var bindAddr = sockaddr_in()
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = FlowConstants.udpDiscoveryPort.bigEndian
            bindAddr.sin_addr.s_addr = INADDR_ANY
            let bound = withUnsafePointer(to: &bindAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound != 0 {
                bindAddr.sin_port = 0
                _ = withUnsafePointer(to: &bindAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            self.fd = sock
            self.stopped = false

            let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: self.queue)
            source.setEventHandler { [weak self] in
                self?.drainReadable()
            }
            source.setCancelHandler {
                Darwin.close(sock)
            }
            source.resume()
            self.readSource = source

            let t = DispatchSource.makeTimerSource(queue: self.queue)
            let interval: TimeInterval = self.lowPower ? 15.0 : 3.0
            t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(300))
            t.setEventHandler { [weak self] in
                self?.sendBeacon()
            }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            timer?.cancel()
            timer = nil
            readSource?.cancel()
            readSource = nil
            fd = -1
        }
    }

    func refreshNow() {
        queue.async { [weak self] in
            self?.sendBeacon()
        }
    }

    private func sendBeacon() {
        guard !stopped, fd >= 0 else { return }
        let beacon = FlowBeacon(id: ownId, name: ownName, platform: "macOS")
        guard let payload = try? JSONEncoder().encode(beacon) else { return }
        for target in Self.broadcastTargets() {
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = FlowConstants.udpDiscoveryPort.bigEndian
            guard inet_pton(AF_INET, target, &dest.sin_addr) == 1 else { continue }
            _ = payload.withUnsafeBytes { bytes in
                withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private func drainReadable() {
        guard !stopped, fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            var sender = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(fd, &buf, buf.count, 0, $0, &len)
                }
            }
            if count <= 0 { break }
            guard let beacon = try? JSONDecoder().decode(FlowBeacon.self, from: Data(buf.prefix(count))),
                  beacon.magic == "linkdesk-beacon-v1",
                  beacon.id != ownId else { continue }
            var ipAddr = sender.sin_addr
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &ipAddr, &ipBuf, socklen_t(ipBuf.count)) != nil else { continue }
            let ip = String(cString: ipBuf)
            let info = FlowPeerInfo(id: beacon.id, name: beacon.name, platform: beacon.platform, address: ip, lastSeen: Date().timeIntervalSince1970)
            DispatchQueue.main.async { [onPeer] in
                onPeer(info)
            }
        }
    }

    static func localIPv4Addresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }
        var enList: [String] = []
        var otherList: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let name = String(cString: item.pointee.ifa_name).lowercased()
            if name.hasPrefix("lo") || name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
            guard (item.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  let addr = item.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostBuf)
                if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") || ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") { continue }
                if name.hasPrefix("en") {
                    if !enList.contains(ip) { enList.append(ip) }
                } else if !otherList.contains(ip) && !enList.contains(ip) {
                    otherList.append(ip)
                }
            }
        }
        return enList + otherList
    }

    private static func broadcastTargets() -> [String] {
        var targets = Set(["255.255.255.255"])
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return Array(targets) }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let name = String(cString: item.pointee.ifa_name).lowercased()
            if name.hasPrefix("lo") || name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
            guard (item.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  let addr = item.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let mask = item.pointee.ifa_netmask else { continue }
            let ipVal = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let maskVal = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if maskVal == 0 { continue }
            var bcast = in_addr(s_addr: ipVal | ~maskVal)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &bcast, &buf, socklen_t(buf.count)) != nil {
                targets.insert(String(cString: buf))
            }
        }
        return Array(targets)
    }

    deinit { stop() }
}

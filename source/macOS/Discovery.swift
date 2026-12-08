import Foundation
import Darwin
import CryptoKit
import Security

struct DiscoveryQuery: Codable {
    let magic: String
    let version: Int
    let nonce: String
    let name: String
    var valid: Bool {
        magic == "linkdesk-discover" && [1, 2].contains(version) &&
        (version == 2 ? (name.isEmpty || LinkConfiguration.validName(name)) : LinkConfiguration.validName(name)) &&
        nonce.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
    }
}
struct DiscoveryOffer: Codable {
    var magic = "linkdesk-offer"
    var version = 2
    let nonce: String
    let name: String
    let address: String
    var port = 24800
    var platform = "macOS"
    var role = "server"
    var layout: String? = nil
    let certificate: String
    let signature: String
    static func signedMessage(nonce: String, name: String, address: String, platform: String = "macOS", role: String = "server", version: Int = 1) -> Data {
        let base = "LinkDesk/\(version)\n\(nonce)\n\(name)\n\(address)\n24800\n"
        return Data((base + (version == 2 ? "\(platform)\n\(role)\n" : "")).utf8)
    }
}
enum DiscoveryVerifier {
    static func authenticate(_ offer: DiscoveryOffer, nonce: String, source: String) -> PairedDevice? {
        guard offer.magic == "linkdesk-offer", offer.version == 2, offer.nonce == nonce,
              nonce.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              LinkConfiguration.validName(offer.name), offer.address == source, offer.port == 24800,
              ["macOS", "Windows"].contains(offer.platform), ["server", "client"].contains(offer.role),
              offer.certificate.count <= 6000, offer.signature.count <= 1500,
              let raw = Data(base64Encoded: offer.certificate), raw.count <= 4096,
              let signature = Data(base64Encoded: offer.signature),
              let cert = SecCertificateCreateWithData(nil, raw as CFData), let key = SecCertificateCopyKey(cert) else { return nil }
        var address = in_addr()
        guard inet_pton(AF_INET, source, &address) == 1 else { return nil }
        let message = DiscoveryOffer.signedMessage(nonce: nonce, name: offer.name, address: offer.address, platform: offer.platform, role: offer.role, version: 2)
        let algorithm: SecKeyAlgorithm = SecKeyIsAlgorithmSupported(key, .verify, .rsaSignatureMessagePKCS1v15SHA256) ? .rsaSignatureMessagePKCS1v15SHA256 : .ecdsaSignatureMessageX962SHA256
        guard SecKeyVerifySignature(key, algorithm, message as CFData, signature as CFData, nil) else { return nil }
        let pin = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let peerLayout = offer.layout.flatMap { LinkConfiguration.validLayout($0) ? $0 : nil }
        return PairedDevice(fingerprint: pin, name: offer.name, address: offer.address, platform: offer.platform, role: offer.role, lastSeen: Date().timeIntervalSince1970, peerLayout: peerLayout)
    }
}

struct LayoutSyncPacket: Codable {
    var magic = "linkdesk-layout"
    var version = 1
    let nonce: String
    let timestamp: Int64
    let senderRole: String
    let layout: String
    let certificate: String
    let signature: String

    static func signedMessage(nonce: String, timestamp: Int64, senderRole: String, layout: String) -> Data {
        Data("LinkDeskLayout/1\n\(nonce)\n\(timestamp)\n\(senderRole)\n\(layout)\n".utf8)
    }
}

enum LayoutSyncCodec {
    static func authenticate(_ packet: LayoutSyncPacket, now: Int64 = Int64(Date().timeIntervalSince1970)) -> (fingerprint: String, senderRole: String, layout: String, nonce: String)? {
        guard packet.magic == "linkdesk-layout",
              packet.version == 1,
              packet.nonce.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              abs(now - packet.timestamp) <= 120,
              ["server", "client"].contains(packet.senderRole),
              LinkConfiguration.validLayout(packet.layout),
              packet.certificate.count <= 6000,
              packet.signature.count <= 1500,
              let raw = Data(base64Encoded: packet.certificate), raw.count <= 4096,
              let signature = Data(base64Encoded: packet.signature),
              let cert = SecCertificateCreateWithData(nil, raw as CFData),
              let key = SecCertificateCopyKey(cert) else {
            return nil
        }
        let message = LayoutSyncPacket.signedMessage(nonce: packet.nonce, timestamp: packet.timestamp, senderRole: packet.senderRole, layout: packet.layout)
        let algorithm: SecKeyAlgorithm = SecKeyIsAlgorithmSupported(key, .verify, .rsaSignatureMessagePKCS1v15SHA256) ? .rsaSignatureMessagePKCS1v15SHA256 : .ecdsaSignatureMessageX962SHA256
        guard SecKeyVerifySignature(key, algorithm, message as CFData, signature as CFData, nil) else { return nil }
        let fp = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        return (fp, packet.senderRole, packet.layout, packet.nonce)
    }

    static func send(layout: String, senderRole: String, identity: URL, targets: [String], port: UInt16 = 24801) {
        guard LinkConfiguration.validLayout(layout), ["server", "client"].contains(senderRole) else { return }
        let uniqueTargets = Array(Set(targets.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
        guard !uniqueTargets.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            let loaded = PemCredentialLoader.loadSigningKey(from: identity)
            let certData: Data
            if let loaded = loaded, loaded.certDER.count <= 4096 {
                certData = loaded.certDER
            } else {
                return
            }
            let nonce = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
            let timestamp = Int64(Date().timeIntervalSince1970)
            let message = LayoutSyncPacket.signedMessage(nonce: nonce, timestamp: timestamp, senderRole: senderRole, layout: layout)
            guard let sig = SecKeyCreateSignature(loaded!.privateKey, loaded!.algorithm, message as CFData, nil) as Data?,
                  sig.count <= 1024 else { return }
            let packet = LayoutSyncPacket(
                nonce: nonce,
                timestamp: timestamp,
                senderRole: senderRole,
                layout: layout,
                certificate: certData.base64EncodedString(),
                signature: sig.base64EncodedString()
            )
            guard let payload = try? JSONEncoder().encode(packet), payload.count <= 8192 else { return }
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            for target in uniqueTargets {
                guard var dest = DiscoveryNetwork.endpoint(target, port: port) else { continue }
                _ = payload.withUnsafeBytes { bytes in
                    withUnsafePointer(to: &dest) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }
}
enum DiscoveryNetwork {
    static func endpoint(_ address: String, port: UInt16) -> sockaddr_in? {
        var value = sockaddr_in(); value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET); value.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &value.sin_addr) == 1 else { return nil }
        return value
    }
    static func text(_ value: sockaddr_in) -> String? {
        var address = value.sin_addr; var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &text, socklen_t(text.count)) != nil else { return nil }
        return String(cString: text)
    }
    static func route(to peer: sockaddr_in) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0); guard fd >= 0 else { return nil }; defer { Darwin.close(fd) }
        var peer = peer
        guard withUnsafePointer(to: &peer, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { return nil }
        var own = sockaddr_in(); var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &own, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }) == 0 else { return nil }
        return text(own)
    }
    static func preferredLocalAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }
        var prioritized: [String] = []
        var secondary: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let ifName = String(cString: item.pointee.ifa_name)
            guard !HotspotPolicy.isIgnoredInterface(ifName),
                  (item.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  let address = item.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: name)
                guard HotspotPolicy.isUsableIPv4(value) else { continue }
                if ifName.hasPrefix("en") {
                    if !prioritized.contains(value) { prioritized.append(value) }
                } else if !secondary.contains(value) && !prioritized.contains(value) {
                    secondary.append(value)
                }
            }
        }
        return prioritized + secondary
    }
    static func broadcasts() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return ["255.255.255.255"] }; defer { freeifaddrs(head) }
        var addresses = Set(["255.255.255.255"]); var current = head
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let ifName = String(cString: item.pointee.ifa_name)
            guard !HotspotPolicy.isIgnoredInterface(ifName),
                  item.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  item.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let mask = item.pointee.ifa_netmask else { continue }
            let addrStruct = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            guard let ipText = Self.text(addrStruct), HotspotPolicy.isUsableIPv4(ipText) else { continue }
            let ip = addrStruct.sin_addr.s_addr
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard netmask != 0 else { continue }
            var endpoint = sockaddr_in(); endpoint.sin_addr.s_addr = ip | ~netmask
            if let text = Self.text(endpoint) { addresses.insert(text) }
        }
        return Array(addresses)
    }
}

private enum PemCredentialLoader {
    static func extractPemBlock(from pemText: String, markers: [(begin: String, end: String)]) -> (label: String, der: Data)? {
        for (begin, end) in markers {
            guard let startRange = pemText.range(of: begin),
                  let endRange = pemText.range(of: end, range: startRange.upperBound..<pemText.endIndex) else {
                continue
            }
            let body = pemText[startRange.upperBound..<endRange.lowerBound]
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if let der = Data(base64Encoded: body), !der.isEmpty {
                return (begin, der)
            }
        }
        return nil
    }

    static func loadSigningKey(from pemURL: URL) -> (certDER: Data, privateKey: SecKey, algorithm: SecKeyAlgorithm)? {
        guard let pemText = try? String(contentsOf: pemURL, encoding: .utf8),
              let certBlock = extractPemBlock(from: pemText, markers: [("-----BEGIN CERTIFICATE-----", "-----END CERTIFICATE-----")]),
              let cert = SecCertificateCreateWithData(nil, certBlock.der as CFData),
              let pubKey = SecCertificateCopyKey(cert),
              let pubAttrs = SecKeyCopyAttributes(pubKey) as? [String: Any],
              let keyType = pubAttrs[kSecAttrKeyType as String] else {
            return nil
        }

        guard let keyBlock = extractPemBlock(from: pemText, markers: [
            ("-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----"),
            ("-----BEGIN RSA PRIVATE KEY-----", "-----END RSA PRIVATE KEY-----"),
            ("-----BEGIN EC PRIVATE KEY-----", "-----END EC PRIVATE KEY-----")
        ]) else {
            return nil
        }

        // 支持直接 DER（PKCS#1 RSA）以及剥离 PKCS#8 PrivateKeyInfo 外壳
        var candidates: [Data] = [keyBlock.der]
        if keyBlock.label == "-----BEGIN PRIVATE KEY-----", let inner = unwrapPKCS8PrivateKey(keyBlock.der) {
            candidates.insert(inner, at: 0)
        }

        let attrs: [String: Any] = [
            kSecAttrKeyType as String: keyType,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        for candidate in candidates {
            if let secKey = SecKeyCreateWithData(candidate as CFData, attrs as CFDictionary, nil) {
                let algorithm: SecKeyAlgorithm = SecKeyIsAlgorithmSupported(secKey, .sign, .rsaSignatureMessagePKCS1v15SHA256)
                    ? .rsaSignatureMessagePKCS1v15SHA256
                    : .ecdsaSignatureMessageX962SHA256
                if SecKeyIsAlgorithmSupported(secKey, .sign, algorithm) {
                    return (certBlock.der, secKey, algorithm)
                }
            }
        }
        return nil
    }

    // 最小化 ASN.1 DER 解析：仅用于从 PKCS#8 PrivateKeyInfo 提取内部 OCTET STRING 私钥
    private static func readDerLength(_ bytes: [UInt8], offset: inout Int) -> Int? {
        guard offset < bytes.count else { return nil }
        let first = bytes[offset]; offset += 1
        if first & 0x80 == 0 { return Int(first) }
        let count = Int(first & 0x7f)
        guard count > 0, count <= 4, offset + count <= bytes.count else { return nil }
        var len = 0
        for _ in 0..<count {
            len = (len << 8) | Int(bytes[offset])
            offset += 1
        }
        return len
    }

    private static func unwrapPKCS8PrivateKey(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        var idx = 0
        guard idx < bytes.count, bytes[idx] == 0x30 else { return nil }
        idx += 1
        guard let seqLen = readDerLength(bytes, offset: &idx), idx + seqLen <= bytes.count else { return nil }
        let seqEnd = idx + seqLen
        // version INTEGER
        guard idx < seqEnd, bytes[idx] == 0x02 else { return nil }
        idx += 1
        guard let verLen = readDerLength(bytes, offset: &idx), idx + verLen <= seqEnd else { return nil }
        idx += verLen
        // algorithmIdentifier SEQUENCE
        guard idx < seqEnd, bytes[idx] == 0x30 else { return nil }
        idx += 1
        guard let algLen = readDerLength(bytes, offset: &idx), idx + algLen <= seqEnd else { return nil }
        idx += algLen
        // privateKey OCTET STRING
        guard idx < seqEnd, bytes[idx] == 0x04 else { return nil }
        idx += 1
        guard let keyLen = readDerLength(bytes, offset: &idx), idx + keyLen <= seqEnd else { return nil }
        return Data(bytes[idx..<(idx + keyLen)])
    }
}

final class DiscoveryResponder {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "LinkDesk.DiscoveryResponder", qos: .utility)
    private var stopped = true
    private var descriptor: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var closedSemaphore: DispatchSemaphore?
    private let trace: (String) -> Void
    init(trace: @escaping (String) -> Void = { _ in }) { self.trace = trace }

    private static func openssl(_ arguments: [String], input: Data? = nil) -> Data? {
        // Fallback only when SecKey cannot parse a non-standard PEM key.
        return autoreleasepool {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl"); p.arguments = arguments
            let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
            let incoming = Pipe(); p.standardInput = incoming
            do {
                try p.run(); if let input = input { incoming.fileHandleForWriting.write(input) }
                try? incoming.fileHandleForWriting.close()
                let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
                return p.terminationStatus == 0 ? data : nil
            } catch { return nil }
        }
    }

    func start(
        name: String,
        identity: URL,
        role: String = "server",
        port: UInt16 = 24801,
        layoutProvider: @escaping () -> String? = { nil },
        onLayoutSync: @escaping (String, String, String) -> Void = { _, _, _ in }
    ) -> Bool {
        stop()
        guard LinkConfiguration.validName(name), ["server", "client"].contains(role) else { return false }

        let loaded = PemCredentialLoader.loadSigningKey(from: identity)
        let certData: Data
        if let loaded = loaded, loaded.certDER.count <= 4096 {
            certData = loaded.certDER
        } else if let fallbackCert = Self.openssl(["x509", "-in", identity.path, "-outform", "DER"]), fallbackCert.count <= 4096 {
            certData = fallbackCert
        } else {
            return false
        }

        let fd = socket(AF_INET, SOCK_DGRAM, 0); guard fd >= 0 else { return false }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var endpoint = DiscoveryNetwork.endpoint("0.0.0.0", port: port)!
        guard withUnsafePointer(to: &endpoint, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }) == 0 else {
            Darwin.close(fd)
            return false
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let closed = DispatchSemaphore(value: 0)
        var lastReply = Date.distantPast
        var recent: [String: Date] = [:]
        var seenLayoutNonces: Set<String> = []

        lock.lock()
        descriptor = fd
        readSource = source
        closedSemaphore = closed
        stopped = false
        lock.unlock()

        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); let done = self.stopped; self.lock.unlock()
            if done { return }
            while true {
                var sender = sockaddr_in(); var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                var bytes = [UInt8](repeating: 0, count: 8192)
                let count = withUnsafeMutablePointer(to: &sender) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(fd, &bytes, bytes.count, 0, $0, &length)
                    }
                }
                if count <= 0 { break }
                guard count < bytes.count,
                      let sourceIP = DiscoveryNetwork.text(sender) else { continue }
                let rawPacket = Data(bytes.prefix(count))
                if let layoutPacket = try? JSONDecoder().decode(LayoutSyncPacket.self, from: rawPacket),
                   layoutPacket.magic == "linkdesk-layout" {
                    if let parsed = LayoutSyncCodec.authenticate(layoutPacket),
                       seenLayoutNonces.insert(parsed.nonce).inserted {
                        if seenLayoutNonces.count > 512 { seenLayoutNonces.removeAll() }
                        onLayoutSync(parsed.fingerprint, parsed.senderRole, parsed.layout)
                    }
                    continue
                }
                guard count <= 1024,
                      let query = try? JSONDecoder().decode(DiscoveryQuery.self, from: rawPacket),
                      query.valid,
                      query.version == 2 || (query.name == name && role == "server"),
                      let address = DiscoveryNetwork.route(to: sender) else { continue }
                let now = Date()
                guard now.timeIntervalSince(lastReply) >= 0.125, now.timeIntervalSince(recent[sourceIP] ?? .distantPast) >= 1 else { continue }
                if recent.count > 256 { recent.removeAll() }
                recent[sourceIP] = now; lastReply = now

                let message = DiscoveryOffer.signedMessage(nonce: query.nonce, name: name, address: address, role: role, version: query.version)
                let signature: Data
                if let loaded = loaded,
                   let sig = SecKeyCreateSignature(loaded.privateKey, loaded.algorithm, message as CFData, nil) as Data?,
                   sig.count <= 1024 {
                    signature = sig
                } else if let fallbackSig = Self.openssl(["dgst", "-sha256", "-sign", identity.path], input: message),
                          fallbackSig.count <= 1024 {
                    signature = fallbackSig
                } else {
                    continue
                }
                let offer = DiscoveryOffer(
                    version: query.version,
                    nonce: query.nonce,
                    name: name,
                    address: address,
                    role: role,
                    layout: role == "server" ? layoutProvider() : nil,
                    certificate: certData.base64EncodedString(),
                    signature: signature.base64EncodedString()
                )
                guard let response = try? JSONEncoder().encode(offer), response.count <= 8192 else { continue }
                _ = response.withUnsafeBytes { buffer in
                    withUnsafePointer(to: &sender) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.sendto(fd, buffer.baseAddress, buffer.count, 0, $0, length)
                        }
                    }
                }
                self.trace("Responded to discovery query")
            }
        }
        source.setCancelHandler { [weak self] in
            Darwin.close(fd)
            closed.signal()
            guard let self = self else { return }
            self.lock.lock()
            if self.descriptor == fd { self.descriptor = -1 }
            self.readSource = nil
            self.lock.unlock()
        }
        source.resume()
        return true
    }

    func stop() {
        lock.lock()
        stopped = true
        let source = readSource
        let closed = closedSemaphore
        readSource = nil
        closedSemaphore = nil
        lock.unlock()
        source?.cancel()
        if let closed = closed {
            _ = closed.wait(timeout: .now() + 2)
        }
    }

    deinit { stop() }
}

final class DiscoveryClient {
    private let lock = NSLock()
    private let wakeup = DispatchSemaphore(value: 0)
    private var cancelled = false
    private func done() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func refresh() { wakeup.signal() }
    func stop() {
        lock.lock(); cancelled = true; lock.unlock()
        wakeup.signal()
    }
    init(
        ownPin: String,
        lastAddress: @escaping () -> String,
        extraTargets: @escaping () -> [String] = { [] },
        intervalProvider: @escaping () -> TimeInterval = { 5.0 },
        found: @escaping (PairedDevice) -> Void,
        status: @escaping (String) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async { [self] in
            while !done() {
                // 清空积压信号，准备本轮扫描
                while wakeup.wait(timeout: .now()) == .success {}
                let targets = DiscoveryNetwork.broadcasts() + [lastAddress()] + extraTargets()
                let devices = Self.probe(addresses: targets, ownPin: ownPin, cancelled: { self.done() })
                if done() { break }
                for device in devices { found(device) }
                status("局域网发现已开启 · 本轮发现 \(devices.count) 台电脑")
                let baseInterval = max(3.0, intervalProvider())
                let waitSeconds = baseInterval + Double.random(in: 0...1.5)
                _ = wakeup.wait(timeout: .now() + waitSeconds)
            }
        }
    }
    static func probe(addresses: [String], ownPin: String, port: UInt16 = 24801, cancelled: () -> Bool = { false }) -> [PairedDevice] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0); guard fd >= 0 else { return [] }; defer { Darwin.close(fd) }
        var one: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 100_000); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var local = DiscoveryNetwork.endpoint("0.0.0.0", port: 0)!
        guard withUnsafePointer(to: &local, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { return [] }
        let nonce = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        guard let data = try? JSONEncoder().encode(DiscoveryQuery(magic: "linkdesk-discover", version: 2, nonce: nonce, name: "")) else { return [] }
        for address in Set(addresses.filter { !$0.isEmpty }) {
            guard var destination = DiscoveryNetwork.endpoint(address, port: port) else { continue }
            _ = data.withUnsafeBytes { bytes in withUnsafePointer(to: &destination) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
        }
        let deadline = Date().addingTimeInterval(2.2); var devices: [String: PairedDevice] = [:]
        while Date() < deadline && !cancelled() {
            var sender = sockaddr_in(); var length = socklen_t(MemoryLayout<sockaddr_in>.size); var bytes = [UInt8](repeating: 0, count: 8192)
            let count = withUnsafeMutablePointer(to: &sender) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.recvfrom(fd, &bytes, bytes.count, 0, $0, &length) } }
            guard count > 0, count < bytes.count, let source = DiscoveryNetwork.text(sender),
                  let offer = try? JSONDecoder().decode(DiscoveryOffer.self, from: Data(bytes.prefix(count))),
                  let device = DiscoveryVerifier.authenticate(offer, nonce: nonce, source: source), device.id != ownPin, devices.count < 128 else { continue }
            devices[device.id] = device
        }
        return Array(devices.values)
    }
    deinit { stop() }
}

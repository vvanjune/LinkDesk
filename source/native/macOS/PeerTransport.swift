import Foundation
import AppKit
import Darwin

final class FlowTransport {
    private let queue = DispatchQueue(label: "LinkDesk.Transport", qos: .userInteractive)
    private let clipQueue = DispatchQueue(label: "LinkDesk.Clipboard", qos: .utility)

    private var udpFD: Int32 = -1
    private var udpSource: DispatchSourceRead?
    private var heartbeatTimer: DispatchSourceTimer?
    private var tcpListenFD: Int32 = -1
    private var tcpAcceptSource: DispatchSourceRead?
    private var clipTimer: DispatchSourceTimer?

    private var motionWriter = MotionWriter()
    private var motionReader = MotionReader()
    private var tailTimer: DispatchSourceTimer?
    private var cipher: FlowCipher
    private var peerAddr: sockaddr_in?
    private var peerIPString: String = ""
    private var lastSenderAddrRaw: in_addr_t = 0
    private var running = false
    private var lastPeerRxNs: UInt64 = 0
    private var lastMoveRxNs: UInt64 = 0
    private var maxMoveGapUs: UInt64 = 0
    private var peerAlive = false
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var lastInjectedClipboard: String = ""
    private var rxBuffer = [UInt8](repeating: 0, count: 512)

    var clipboardEnabled: Bool = true
    var suspendClipboardPolling: Bool = false
    var clipboardMaxBytes: Int = 2 * 1024 * 1024

    var onPacket: ((FlowPacket) -> Void)?
    var onConnectionState: ((Bool) -> Void)?
    var onPeerIPChanged: ((String) -> Void)?
    var onRttMs: ((Double) -> Void)?
    var onMaxRxGapMs: ((Double) -> Void)?
    var onLog: ((String) -> Void)?

    init(secret: String) {
        self.cipher = FlowCipher(secret: secret)
    }

    func start(peerIP: String, secret: String) {
        stop()
        queue.sync {
            self.cipher = FlowCipher(secret: secret)
            self.motionReader = MotionReader()
            self.motionWriter = MotionWriter()
            self.peerIPString = peerIP.trimmingCharacters(in: .whitespacesAndNewlines)
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = FlowConstants.udpInputPort.bigEndian
            if inet_pton(AF_INET, self.peerIPString, &dest.sin_addr) == 1 {
                self.peerAddr = dest
            } else {
                self.peerAddr = nil
            }

            let sock = socket(AF_INET, SOCK_DGRAM, 0)
            guard sock >= 0 else {
                self.emitLog("无法创建 UDP 传输套接字")
                return
            }
            var one: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var tos: Int32 = 0xB8 // DSCP EF (WMM VO low-latency Wi-Fi queue)
            setsockopt(sock, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
            var bufSize: Int32 = 262144
            setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(sock, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK) }

            var bindAddr = sockaddr_in()
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = FlowConstants.udpInputPort.bigEndian
            bindAddr.sin_addr.s_addr = INADDR_ANY
            let rc = withUnsafePointer(to: &bindAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else {
                Darwin.close(sock)
                self.emitLog("UDP 端口 \(FlowConstants.udpInputPort) 绑定失败（可能已有实例运行）")
                return
            }

            self.udpFD = sock
            self.running = true
            self.lastPeerRxNs = 0
            self.lastSenderAddrRaw = 0
            self.peerAlive = false

            let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: self.queue)
            source.setEventHandler { [weak self] in self?.drainUDP() }
            source.setCancelHandler { Darwin.close(sock) }
            source.resume()
            self.udpSource = source

            let tail = DispatchSource.makeTimerSource(queue: self.queue)
            tail.setEventHandler { [weak self] in
                self?.sendSync(.mouseRel(dx: 0, dy: 0))
            }
            tail.resume()
            self.tailTimer = tail

            let hb = DispatchSource.makeTimerSource(queue: self.queue)
            hb.schedule(deadline: .now(), repeating: 1.0, leeway: .milliseconds(100))
            hb.setEventHandler { [weak self] in self?.tickHeartbeat() }
            hb.resume()
            self.heartbeatTimer = hb
        }

        startClipboardChannel()
        emitLog("加密 UDP 实时通道已启动（端口 \(FlowConstants.udpInputPort) → \(peerIP)）")
    }

    func updatePeerIP(_ ip: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let clean = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = FlowConstants.udpInputPort.bigEndian
            if inet_pton(AF_INET, clean, &dest.sin_addr) == 1 {
                self.peerIPString = clean
                self.peerAddr = dest
            }
        }
    }

    func stop() {
        queue.sync {
            running = false
            tailTimer?.cancel()
            tailTimer = nil
            heartbeatTimer?.cancel()
            heartbeatTimer = nil
            udpSource?.cancel()
            udpSource = nil
            udpFD = -1
            if peerAlive {
                peerAlive = false
                DispatchQueue.main.async { [onConnectionState] in onConnectionState?(false) }
            }
        }
        clipQueue.sync {
            clipTimer?.cancel()
            clipTimer = nil
            tcpAcceptSource?.cancel()
            tcpAcceptSource = nil
            tcpListenFD = -1
        }
    }

    func send(_ packet: FlowPacket, repeatCount: Int = 1) {
        queue.async { [weak self] in
            self?.sendSync(packet, repeatCount: repeatCount)
        }
    }

    private func sendSync(_ packet: FlowPacket, repeatCount: Int = 1) {
        guard running, udpFD >= 0, var dest = peerAddr else { return }
        // One zero-delta checkpoint after a pause repairs a lost final move.
        switch packet {
        case .mouseRel(let dx, let dy) where dx != 0 || dy != 0:
            tailTimer?.schedule(deadline: .now() + .milliseconds(16))
        case .enter, .leave, .releaseAll:
            tailTimer?.schedule(deadline: .distantFuture)
        default: break
        }
        let plain = motionWriter.encode(packet)
        for _ in 0..<max(1, repeatCount) {
            guard let frame = cipher.seal(plain) else { return }
            _ = frame.withUnsafeBytes { raw in
                withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.sendto(udpFD, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private static func nowUs() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000)
    }

    private func tickHeartbeat() {
        guard running else { return }
        if peerAddr != nil {
            sendSync(.ping(timestampUs: Self.nowUs()), repeatCount: 1)
        }
        let gapUs = maxMoveGapUs
        maxMoveGapUs = 0
        if gapUs > 0 {
            let gapMs = Double(gapUs) / 1000.0
            DispatchQueue.main.async { [onMaxRxGapMs] in onMaxRxGapMs?(gapMs) }
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let aliveNow = lastPeerRxNs > 0 && (nowNs &- lastPeerRxNs) < 4_500_000_000
        if aliveNow != peerAlive {
            peerAlive = aliveNow
            DispatchQueue.main.async { [onConnectionState] in onConnectionState?(aliveNow) }
            emitLog(aliveNow ? "已与对端建立加密直连（<1ms 实时通道）" : "与对端心跳超时，等待恢复…")
        }
    }

    private func drainUDP() {
        guard running, udpFD >= 0 else { return }
        var sumDx: Int32 = 0
        var sumDy: Int32 = 0

        func flushMove() {
            guard sumDx != 0 || sumDy != 0 else { return }
            let cdx = Int16(clamping: sumDx)
            let cdy = Int16(clamping: sumDy)
            sumDx = 0
            sumDy = 0
            if cdx != 0 || cdy != 0 {
                onPacket?(.mouseRel(dx: cdx, dy: cdy))
            }
        }

        // Bound each drain so a long backlog cannot starve outgoing input.
        for _ in 0..<32 {
            var sender = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(udpFD, &rxBuffer, rxBuffer.count, 0, $0, &len)
                }
            }
            if count <= 0 { break }
            let pkt = rxBuffer.withUnsafeMutableBytes { raw -> FlowPacket? in
                let frame = Data(bytesNoCopy: raw.baseAddress!, count: count, deallocator: .none)
                guard let plain = cipher.open(frame), let packet = FlowPacket.decode(plain),
                      motionReader.accept(packet, plain: plain, frame: frame, dx: &sumDx, dy: &sumDy)
                else { return nil }
                return packet
            }
            guard let pkt = pkt else { continue }
            lastPeerRxNs = DispatchTime.now().uptimeNanoseconds

            let rawAddr = sender.sin_addr.s_addr
            if rawAddr != lastSenderAddrRaw {
                lastSenderAddrRaw = rawAddr
                var replyAddr = sender
                replyAddr.sin_port = FlowConstants.udpInputPort.bigEndian
                peerAddr = replyAddr
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sinAddr = sender.sin_addr
                if inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(ipBuf.count)) != nil {
                    let learned = String(cString: ipBuf)
                    if learned != peerIPString {
                        peerIPString = learned
                        DispatchQueue.main.async { [onPeerIPChanged] in onPeerIPChanged?(learned) }
                    }
                }
            }
            if !peerAlive {
                peerAlive = true
                DispatchQueue.main.async { [onConnectionState] in onConnectionState?(true) }
                emitLog("已与对端建立加密直连（\(peerIPString)）")
            }

            switch pkt {
            case .heartbeat:
                continue
            case .ping(let ts):
                sendSync(.pong(timestampUs: ts), repeatCount: 1)
                continue
            case .pong(let ts):
                let rtt = max(0.1, Double(Self.nowUs() - ts) / 1000.0)
                if rtt < 2000 {
                    DispatchQueue.main.async { [onRttMs] in onRttMs?(rtt) }
                }
                continue
            case .mouseRel(let dx, let dy):
                if dx == 0 && dy == 0 { continue }
                let rxNow = DispatchTime.now().uptimeNanoseconds
                if lastMoveRxNs > 0 {
                    let gapUs = (rxNow &- lastMoveRxNs) / 1_000
                    if gapUs < 150_000 && gapUs > maxMoveGapUs {
                        maxMoveGapUs = gapUs
                    }
                }
                lastMoveRxNs = rxNow
            default:
                flushMove()
                onPacket?(pkt)
            }
        }
        flushMove()
    }

    // MARK: - Independent Encrypted TCP Clipboard Channel (Port 24902)
    private func startClipboardChannel() {
        clipQueue.async { [weak self] in
            guard let self = self else { return }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = FlowConstants.tcpClipboardPort.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 8) == 0 else {
                Darwin.close(fd)
                return
            }
            self.tcpListenFD = fd
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.clipQueue)
            src.setEventHandler { [weak self] in self?.acceptClipboardClient() }
            src.setCancelHandler { Darwin.close(fd) }
            src.resume()
            self.tcpAcceptSource = src

            let t = DispatchSource.makeTimerSource(queue: self.clipQueue)
            t.schedule(deadline: .now() + 0.8, repeating: 0.8, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.pollLocalClipboard() }
            t.resume()
            self.clipTimer = t
        }
    }

    private func acceptClipboardClient() {
        guard tcpListenFD >= 0 else { return }
        while true {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(tcpListenFD, $0, &len)
                }
            }
            if clientFD < 0 { break }
            var tv = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer { Darwin.close(clientFD) }
                guard let self = self, self.clipboardEnabled else { return }
                guard let lenData = Self.readExact(fd: clientFD, count: 4) else { return }
                let frameLen = Int(UInt32(lenData[0]) | (UInt32(lenData[1]) << 8) | (UInt32(lenData[2]) << 16) | (UInt32(lenData[3]) << 24))
                guard frameLen >= 30, frameLen <= self.clipboardMaxBytes + 64 else { return }
                guard let frame = Self.readExact(fd: clientFD, count: frameLen),
                      let plain = self.cipher.open(frame),
                      plain.count >= 1, plain[0] == 0x01 else { return }
                let text = String(decoding: plain.dropFirst(), as: UTF8.self)
                DispatchQueue.main.async {
                    self.lastInjectedClipboard = text
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    self.lastPasteboardChangeCount = pb.changeCount
                }
            }
        }
    }

    private func pollLocalClipboard() {
        guard clipboardEnabled, peerAlive, !suspendClipboardPolling else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let pb = NSPasteboard.general
            let currentCount = pb.changeCount
            guard currentCount != self.lastPasteboardChangeCount else { return }
            self.lastPasteboardChangeCount = currentCount
            guard let text = pb.string(forType: .string), !text.isEmpty, text != self.lastInjectedClipboard else { return }
            let utf8 = Data(text.utf8)
            guard utf8.count <= self.clipboardMaxBytes else { return }
            self.pushClipboardText(utf8)
        }
    }

    private func pushClipboardText(_ utf8: Data) {
        clipQueue.async { [weak self] in
            guard let self = self, !self.peerIPString.isEmpty else { return }
            var plain = Data(capacity: 1 + utf8.count)
            plain.append(0x01)
            plain.append(utf8)
            guard let sealed = self.cipher.seal(plain) else { return }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = FlowConstants.tcpClipboardPort.bigEndian
            guard inet_pton(AF_INET, self.peerIPString, &dest.sin_addr) == 1 else { return }
            let rc = withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else { return }
            var frameLen = UInt32(sealed.count).littleEndian
            var packet = Data(capacity: 4 + sealed.count)
            withUnsafeBytes(of: &frameLen) { packet.append(contentsOf: $0) }
            packet.append(sealed)
            _ = packet.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress, raw.count, 0)
            }
        }
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { raw -> Int in
                Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if n <= 0 { return nil }
            offset += n
        }
        return data
    }

    private func emitLog(_ msg: String) {
        DispatchQueue.main.async { [onLog] in onLog?(msg) }
    }

    deinit { stop() }
}

import Foundation
import CryptoKit

enum FlowEdge: UInt8, Codable, CaseIterable {
    case left = 0
    case right = 1
    case top = 2
    case bottom = 3

    var opposite: FlowEdge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }

    var displayName: String {
        switch self {
        case .left: return "左侧"
        case .right: return "右侧"
        case .top: return "上方"
        case .bottom: return "下方"
        }
    }

    var wireName: String {
        switch self {
        case .left: return "left"
        case .right: return "right"
        case .top: return "top"
        case .bottom: return "bottom"
        }
    }

    static func fromWire(_ s: String) -> FlowEdge {
        switch s {
        case "left": return .left
        case "top", "up": return .top
        case "bottom", "down": return .bottom
        default: return .right
        }
    }
}

enum FlowPacket {
    case heartbeat
    case enter(entryEdge: FlowEdge, fraction: Float, senderEdge: FlowEdge)
    case leave(exitEdge: FlowEdge, fraction: Float)
    case mouseRel(dx: Int16, dy: Int16)
    case mouseBtn(button: UInt8, down: Bool)
    case mouseWheel(dx: Int16, dy: Int16, isTrackpad: Bool)
    case keyEvent(hidUsage: UInt16, down: Bool)
    case releaseAll
    case layoutSync(peerEdgeFromSender: FlowEdge)
    case ping(timestampUs: Int64)
    case pong(timestampUs: Int64)

    func encode() -> Data {
        var d = Data()
        switch self {
        case .heartbeat:
            d.append(0x01)
        case .enter(let entryEdge, let fraction, let senderEdge):
            d.append(0x02)
            d.append(entryEdge.rawValue)
            var bits = fraction.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { d.append(contentsOf: $0) }
            d.append(senderEdge.rawValue)
        case .leave(let exitEdge, let fraction):
            d.append(0x03)
            d.append(exitEdge.rawValue)
            var bits = fraction.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { d.append(contentsOf: $0) }
        case .mouseRel(let dx, let dy):
            d.append(0x04)
            var x = dx.littleEndian
            var y = dy.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: &y) { d.append(contentsOf: $0) }
        case .mouseBtn(let button, let down):
            d.append(0x05)
            d.append(button)
            d.append(down ? 1 : 0)
        case .mouseWheel(let dx, let dy, let isTrackpad):
            d.append(0x06)
            var x = dx.littleEndian
            var y = dy.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: &y) { d.append(contentsOf: $0) }
            d.append(isTrackpad ? 1 : 0)
        case .keyEvent(let hidUsage, let down):
            d.append(0x07)
            var u = hidUsage.littleEndian
            withUnsafeBytes(of: &u) { d.append(contentsOf: $0) }
            d.append(down ? 1 : 0)
        case .releaseAll:
            d.append(0x08)
        case .layoutSync(let peerEdge):
            d.append(0x09)
            d.append(peerEdge.rawValue)
        case .ping(let ts):
            d.append(0x0A)
            var v = ts.littleEndian
            withUnsafeBytes(of: &v) { d.append(contentsOf: $0) }
        case .pong(let ts):
            d.append(0x0B)
            var v = ts.littleEndian
            withUnsafeBytes(of: &v) { d.append(contentsOf: $0) }
        }
        return d
    }

    static func decode(_ data: Data) -> FlowPacket? {
        return data.withUnsafeBytes { raw -> FlowPacket? in
            guard let b = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else { return nil }
            switch b[0] {
            case 0x01:
                return .heartbeat
            case 0x02:
                guard raw.count >= 7,
                      let entry = FlowEdge(rawValue: b[1]),
                      let sender = FlowEdge(rawValue: b[6]) else { return nil }
                let bits = UInt32(b[2]) | (UInt32(b[3]) << 8) | (UInt32(b[4]) << 16) | (UInt32(b[5]) << 24)
                let frac = min(max(Float(bitPattern: bits), 0.0), 1.0)
                return .enter(entryEdge: entry, fraction: frac, senderEdge: sender)
            case 0x03:
                guard raw.count >= 6, let edge = FlowEdge(rawValue: b[1]) else { return nil }
                let bits = UInt32(b[2]) | (UInt32(b[3]) << 8) | (UInt32(b[4]) << 16) | (UInt32(b[5]) << 24)
                let frac = min(max(Float(bitPattern: bits), 0.0), 1.0)
                return .leave(exitEdge: edge, fraction: frac)
            case 0x04:
                guard raw.count >= 5 else { return nil }
                let dx = Int16(bitPattern: UInt16(b[1]) | (UInt16(b[2]) << 8))
                let dy = Int16(bitPattern: UInt16(b[3]) | (UInt16(b[4]) << 8))
                return .mouseRel(dx: dx, dy: dy)
            case 0x05:
                guard raw.count >= 3 else { return nil }
                return .mouseBtn(button: b[1], down: b[2] != 0)
            case 0x06:
                guard raw.count >= 6 else { return nil }
                let dx = Int16(bitPattern: UInt16(b[1]) | (UInt16(b[2]) << 8))
                let dy = Int16(bitPattern: UInt16(b[3]) | (UInt16(b[4]) << 8))
                return .mouseWheel(dx: dx, dy: dy, isTrackpad: (b[5] & 1) != 0)
            case 0x07:
                guard raw.count >= 4 else { return nil }
                let usage = UInt16(b[1]) | (UInt16(b[2]) << 8)
                return .keyEvent(hidUsage: usage, down: b[3] != 0)
            case 0x08:
                return .releaseAll
            case 0x09:
                guard raw.count >= 2, let edge = FlowEdge(rawValue: b[1]) else { return nil }
                return .layoutSync(peerEdgeFromSender: edge)
            case 0x0A:
                guard raw.count >= 9 else { return nil }
                var val: Int64 = 0
                for i in 0..<8 { val |= Int64(b[1 + i]) << (i * 8) }
                return .ping(timestampUs: val)
            case 0x0B:
                guard raw.count >= 9 else { return nil }
                var val: Int64 = 0
                for i in 0..<8 { val |= Int64(b[1 + i]) << (i * 8) }
                return .pong(timestampUs: val)
            default:
                return nil
            }
        }
    }
}

final class FlowCipher {
    private let key: SymmetricKey
    private let lock = NSLock()
    private let salt: UInt32
    private var counter: UInt64 = 1

    init(secret: String) {
        let material = Data(("LinkDesk/v1/Key:" + secret.trimmingCharacters(in: .whitespacesAndNewlines)).utf8)
        let digest = SHA256.hash(data: material)
        self.key = SymmetricKey(data: digest)
        self.salt = UInt32.random(in: 1...UInt32.max)
    }

    func seal(_ plaintext: Data) -> Data? {
        lock.lock()
        let seq = counter
        counter &+= 1
        lock.unlock()

        var nonceBytes = Data(capacity: 12)
        var s = salt.littleEndian
        var c = seq.littleEndian
        withUnsafeBytes(of: &s) { nonceBytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &c) { nonceBytes.append(contentsOf: $0) }

        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let sealed = try? AES.GCM.seal(plaintext, using: key, nonce: nonce) else {
            return nil
        }
        return sealed.combined
    }

    func open(_ frame: Data) -> Data? {
        guard frame.count >= 29,
              let box = try? AES.GCM.SealedBox(combined: frame),
              let plain = try? AES.GCM.open(box, using: key) else {
            return nil
        }
        return plain
    }
}

enum FlowConstants {
    static let udpInputPort: UInt16 = 24900
    static let udpDiscoveryPort: UInt16 = 24901
    static let tcpClipboardPort: UInt16 = 24902
    static let injectedMagic: Int64 = 0x464C4E4B // "FLNK"
}

// Authenticated v1 suffix. The transport serializes access per direction.
struct MotionWriter {
    private var stream: UInt32 = 0
    private var x: Int32 = 0
    private var y: Int32 = 0

    mutating func encode(_ packet: FlowPacket) -> Data {
        var data = packet.encode()
        switch packet {
        case .enter:
            stream &+= 1
            x = 0
            y = 0
        case .mouseRel(let dx, let dy):
            x &+= Int32(dx)
            y &+= Int32(dy)
        case .mouseBtn, .mouseWheel: break
        default: return data
        }
        withUnsafeBytes(of: stream.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: x.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: y.littleEndian) { data.append(contentsOf: $0) }
        return data
    }
}

struct MotionReader {
    private var salt: UInt32?
    private var stream: UInt32 = 0
    private var sequence: UInt64 = 0
    private var x: Int32 = 0
    private var y: Int32 = 0

    // Call only after GCM authentication. Older control packets still carry
    // button/wheel actions, but their positions must never rewind the cursor.
    mutating func accept(_ packet: FlowPacket, plain: Data, frame: Data,
                         dx: inout Int32, dy: inout Int32) -> Bool {
        let size: Int
        switch packet {
        case .enter: size = 7
        case .mouseRel: size = 5
        case .mouseBtn: size = 3
        case .mouseWheel: size = 6
        default: return true
        }
        guard plain.count == size + 12 else {
            if case .enter = packet { salt = nil }
            if case .mouseRel(let a, let b) = packet { dx += Int32(a); dy += Int32(b) }
            return true
        }
        let (sender, seq) = frame.withUnsafeBytes {
            (UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)),
             UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self)))
        }
        return plain.withUnsafeBytes { bytes in
            let id = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: size, as: UInt32.self))
            if case .enter = packet {
                if salt == sender && (stream == id || seq <= sequence) { return false }
                salt = sender
                stream = id
                sequence = seq
                x = 0
                y = 0
                return true
            }
            guard salt == sender, stream == id else { return false }
            if seq <= sequence {
                if case .mouseRel = packet { return false }
                return true
            }
            sequence = seq
            let nx = Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: size + 4, as: Int32.self))
            let ny = Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: size + 8, as: Int32.self))
            dx &+= nx &- x
            dy &+= ny &- y
            x = nx
            y = ny
            return true
        }
    }
}

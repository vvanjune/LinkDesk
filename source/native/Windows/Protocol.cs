using System;
using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace LinkDesk;

public enum FlowEdge : byte
{
    Left = 0,
    Right = 1,
    Top = 2,
    Bottom = 3
}

public static class FlowEdgeExtensions
{
    public static FlowEdge Opposite(this FlowEdge edge) => edge switch
    {
        FlowEdge.Left => FlowEdge.Right,
        FlowEdge.Right => FlowEdge.Left,
        FlowEdge.Top => FlowEdge.Bottom,
        FlowEdge.Bottom => FlowEdge.Top,
        _ => FlowEdge.Left
    };

    public static string DisplayName(this FlowEdge edge) => edge switch
    {
        FlowEdge.Left => "左侧",
        FlowEdge.Right => "右侧",
        FlowEdge.Top => "上方",
        FlowEdge.Bottom => "下方",
        _ => "左侧"
    };

    public static string WireName(this FlowEdge edge) => edge switch
    {
        FlowEdge.Left => "left",
        FlowEdge.Right => "right",
        FlowEdge.Top => "top",
        FlowEdge.Bottom => "bottom",
        _ => "left"
    };

    public static FlowEdge FromWire(string? s) => s switch
    {
        "right" => FlowEdge.Right,
        "top" or "up" => FlowEdge.Top,
        "bottom" or "down" => FlowEdge.Bottom,
        _ => FlowEdge.Left
    };
}

public static class FlowConstants
{
    public const int UdpInputPort = 24900;
    public const int UdpDiscoveryPort = 24901;
    public const int TcpClipboardPort = 24902;
    public const long InjectedMagic = 0x464C4E4B; // "FLNK"
}

public enum FlowPacketType : byte
{
    Heartbeat = 0x01,
    Enter = 0x02,
    Leave = 0x03,
    MouseRel = 0x04,
    MouseBtn = 0x05,
    MouseWheel = 0x06,
    KeyEvent = 0x07,
    ReleaseAll = 0x08,
    LayoutSync = 0x09,
    Ping = 0x0A,
    Pong = 0x0B
}

public readonly struct FlowPacket
{
    public FlowPacketType Type { get; init; }
    public FlowEdge Edge { get; init; }
    public FlowEdge SenderEdge { get; init; }
    public float Fraction { get; init; }
    public short DX { get; init; }
    public short DY { get; init; }
    public byte Button { get; init; }
    public bool Down { get; init; }
    public bool IsTrackpad { get; init; }
    public ushort HidUsage { get; init; }
    public long TimestampUs { get; init; }

    public static FlowPacket Heartbeat() => new() { Type = FlowPacketType.Heartbeat };
    public static FlowPacket Enter(FlowEdge entryEdge, float fraction, FlowEdge senderEdge) =>
        new() { Type = FlowPacketType.Enter, Edge = entryEdge, Fraction = fraction, SenderEdge = senderEdge };
    public static FlowPacket Leave(FlowEdge exitEdge, float fraction) =>
        new() { Type = FlowPacketType.Leave, Edge = exitEdge, Fraction = fraction };
    public static FlowPacket MouseRel(short dx, short dy) =>
        new() { Type = FlowPacketType.MouseRel, DX = dx, DY = dy };
    public static FlowPacket MouseBtn(byte button, bool down) =>
        new() { Type = FlowPacketType.MouseBtn, Button = button, Down = down };
    public static FlowPacket MouseWheel(short dx, short dy, bool isTrackpad) =>
        new() { Type = FlowPacketType.MouseWheel, DX = dx, DY = dy, IsTrackpad = isTrackpad };
    public static FlowPacket KeyEvent(ushort hidUsage, bool down) =>
        new() { Type = FlowPacketType.KeyEvent, HidUsage = hidUsage, Down = down };
    public static FlowPacket ReleaseAll() => new() { Type = FlowPacketType.ReleaseAll };
    public static FlowPacket LayoutSync(FlowEdge peerEdgeFromSender) =>
        new() { Type = FlowPacketType.LayoutSync, Edge = peerEdgeFromSender };
    public static FlowPacket Ping(long timestampUs) =>
        new() { Type = FlowPacketType.Ping, TimestampUs = timestampUs };
    public static FlowPacket Pong(long timestampUs) =>
        new() { Type = FlowPacketType.Pong, TimestampUs = timestampUs };

    public int EncodeInto(Span<byte> b)
    {
        switch (Type)
        {
            case FlowPacketType.Heartbeat:
                b[0] = 0x01;
                return 1;
            case FlowPacketType.Enter:
                b[0] = 0x02;
                b[1] = (byte)Edge;
                BinaryPrimitives.WriteInt32LittleEndian(b.Slice(2, 4), BitConverter.SingleToInt32Bits(Fraction));
                b[6] = (byte)SenderEdge;
                return 7;
            case FlowPacketType.Leave:
                b[0] = 0x03;
                b[1] = (byte)Edge;
                BinaryPrimitives.WriteInt32LittleEndian(b.Slice(2, 4), BitConverter.SingleToInt32Bits(Fraction));
                return 6;
            case FlowPacketType.MouseRel:
                b[0] = 0x04;
                BinaryPrimitives.WriteInt16LittleEndian(b.Slice(1, 2), DX);
                BinaryPrimitives.WriteInt16LittleEndian(b.Slice(3, 2), DY);
                return 5;
            case FlowPacketType.MouseBtn:
                b[0] = 0x05;
                b[1] = Button;
                b[2] = (byte)(Down ? 1 : 0);
                return 3;
            case FlowPacketType.MouseWheel:
                b[0] = 0x06;
                BinaryPrimitives.WriteInt16LittleEndian(b.Slice(1, 2), DX);
                BinaryPrimitives.WriteInt16LittleEndian(b.Slice(3, 2), DY);
                b[5] = (byte)(IsTrackpad ? 1 : 0);
                return 6;
            case FlowPacketType.KeyEvent:
                b[0] = 0x07;
                BinaryPrimitives.WriteUInt16LittleEndian(b.Slice(1, 2), HidUsage);
                b[3] = (byte)(Down ? 1 : 0);
                return 4;
            case FlowPacketType.ReleaseAll:
                b[0] = 0x08;
                return 1;
            case FlowPacketType.LayoutSync:
                b[0] = 0x09;
                b[1] = (byte)Edge;
                return 2;
            case FlowPacketType.Ping:
                b[0] = 0x0A;
                BinaryPrimitives.WriteInt64LittleEndian(b.Slice(1, 8), TimestampUs);
                return 9;
            case FlowPacketType.Pong:
                b[0] = 0x0B;
                BinaryPrimitives.WriteInt64LittleEndian(b.Slice(1, 8), TimestampUs);
                return 9;
            default:
                b[0] = 0x01;
                return 1;
        }
    }

    public static bool TryDecode(ReadOnlySpan<byte> b, out FlowPacket packet)
    {
        packet = default;
        if (b.Length == 0) return false;
        switch (b[0])
        {
            case 0x01:
                packet = Heartbeat();
                return true;
            case 0x02:
                if (b.Length < 7 || b[1] > 3 || b[6] > 3) return false;
                var ef = Math.Clamp(BitConverter.Int32BitsToSingle(BinaryPrimitives.ReadInt32LittleEndian(b.Slice(2, 4))), 0f, 1f);
                packet = Enter((FlowEdge)b[1], ef, (FlowEdge)b[6]);
                return true;
            case 0x03:
                if (b.Length < 6 || b[1] > 3) return false;
                var lf = Math.Clamp(BitConverter.Int32BitsToSingle(BinaryPrimitives.ReadInt32LittleEndian(b.Slice(2, 4))), 0f, 1f);
                packet = Leave((FlowEdge)b[1], lf);
                return true;
            case 0x04:
                if (b.Length < 5) return false;
                packet = MouseRel(BinaryPrimitives.ReadInt16LittleEndian(b.Slice(1, 2)), BinaryPrimitives.ReadInt16LittleEndian(b.Slice(3, 2)));
                return true;
            case 0x05:
                if (b.Length < 3) return false;
                packet = MouseBtn(b[1], b[2] != 0);
                return true;
            case 0x06:
                if (b.Length < 6) return false;
                packet = MouseWheel(BinaryPrimitives.ReadInt16LittleEndian(b.Slice(1, 2)), BinaryPrimitives.ReadInt16LittleEndian(b.Slice(3, 2)), (b[5] & 1) != 0);
                return true;
            case 0x07:
                if (b.Length < 4) return false;
                packet = KeyEvent(BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(1, 2)), b[3] != 0);
                return true;
            case 0x08:
                packet = ReleaseAll();
                return true;
            case 0x09:
                if (b.Length < 2 || b[1] > 3) return false;
                packet = LayoutSync((FlowEdge)b[1]);
                return true;
            case 0x0A:
                if (b.Length < 9) return false;
                packet = Ping(BinaryPrimitives.ReadInt64LittleEndian(b.Slice(1, 8)));
                return true;
            case 0x0B:
                if (b.Length < 9) return false;
                packet = Pong(BinaryPrimitives.ReadInt64LittleEndian(b.Slice(1, 8)));
                return true;
            default:
                return false;
        }
    }
}

public sealed class FlowCipher : IDisposable
{
    private readonly AesGcm _aes;
    private readonly object _lock = new();
    private readonly uint _salt;
    private ulong _counter = 1;

    public FlowCipher(string secret)
    {
        var material = Encoding.UTF8.GetBytes("LinkDesk/v1/Key:" + (secret ?? "").Trim());
        var key = SHA256.HashData(material);
        _aes = new AesGcm(key, 16);
        _salt = (uint)RandomNumberGenerator.GetInt32(1, int.MaxValue);
    }

    public int SealInto(ReadOnlySpan<byte> plaintext, Span<byte> output)
    {
        ulong seq;
        lock (_lock)
        {
            seq = _counter++;
        }
        int totalLen = 12 + plaintext.Length + 16;
        var nonce = output.Slice(0, 12);
        BinaryPrimitives.WriteUInt32LittleEndian(nonce.Slice(0, 4), _salt);
        BinaryPrimitives.WriteUInt64LittleEndian(nonce.Slice(4, 8), seq);
        var ciphertext = output.Slice(12, plaintext.Length);
        var tag = output.Slice(12 + plaintext.Length, 16);
        _aes.Encrypt(nonce, plaintext, ciphertext, tag);
        return totalLen;
    }

    public byte[] Seal(ReadOnlySpan<byte> plaintext)
    {
        var output = new byte[12 + plaintext.Length + 16];
        SealInto(plaintext, output);
        return output;
    }

    public int OpenInto(ReadOnlySpan<byte> frame, Span<byte> plaintextDest)
    {
        if (frame.Length < 29) return -1;
        var nonce = frame.Slice(0, 12);
        int cipherLen = frame.Length - 28;
        if (plaintextDest.Length < cipherLen) return -1;
        var ciphertext = frame.Slice(12, cipherLen);
        var tag = frame.Slice(12 + cipherLen, 16);
        try
        {
            _aes.Decrypt(nonce, ciphertext, tag, plaintextDest.Slice(0, cipherLen));
            return cipherLen;
        }
        catch
        {
            return -1;
        }
    }

    public byte[]? Open(ReadOnlySpan<byte> frame)
    {
        if (frame.Length < 29) return null;
        int cipherLen = frame.Length - 28;
        var plaintext = new byte[cipherLen];
        return OpenInto(frame, plaintext) >= 0 ? plaintext : null;
    }

    public void Dispose() => _aes.Dispose();
}

// Authenticated v1 suffix. The transport serializes access per direction.
internal struct MotionWriter
{
    private uint _stream;
    private int _x, _y;

    public int Encode(FlowPacket packet, Span<byte> bytes)
    {
        int size = packet.EncodeInto(bytes);
        switch (packet.Type)
        {
            case FlowPacketType.Enter:
                _stream++;
                _x = _y = 0;
                break;
            case FlowPacketType.MouseRel:
                _x = unchecked(_x + packet.DX);
                _y = unchecked(_y + packet.DY);
                break;
            case FlowPacketType.MouseBtn:
            case FlowPacketType.MouseWheel:
                break;
            default: return size;
        }
        BinaryPrimitives.WriteUInt32LittleEndian(bytes[size..], _stream);
        BinaryPrimitives.WriteInt32LittleEndian(bytes[(size + 4)..], _x);
        BinaryPrimitives.WriteInt32LittleEndian(bytes[(size + 8)..], _y);
        return size + 12;
    }
}

internal struct MotionReader
{
    private uint? _salt;
    private uint _stream;
    private ulong _sequence;
    private int _x, _y;

    // Call only after GCM authentication. Stale positions must not cancel
    // button/wheel actions or rewind the cursor.
    public bool Accept(FlowPacket packet, ReadOnlySpan<byte> plain, ReadOnlySpan<byte> frame,
                       ref int dx, ref int dy)
    {
        int size = packet.Type switch
        {
            FlowPacketType.Enter => 7, FlowPacketType.MouseRel => 5,
            FlowPacketType.MouseBtn => 3, FlowPacketType.MouseWheel => 6,
            _ => 0
        };
        if (size == 0) return true;
        if (plain.Length != size + 12)
        {
            if (packet.Type == FlowPacketType.Enter) _salt = null;
            if (packet.Type == FlowPacketType.MouseRel) { dx += packet.DX; dy += packet.DY; }
            return true;
        }
        uint sender = BinaryPrimitives.ReadUInt32LittleEndian(frame);
        ulong seq = BinaryPrimitives.ReadUInt64LittleEndian(frame[4..]);
        uint id = BinaryPrimitives.ReadUInt32LittleEndian(plain[size..]);
        if (packet.Type == FlowPacketType.Enter)
        {
            if (_salt == sender && (_stream == id || seq <= _sequence)) return false;
            _salt = sender;
            _stream = id;
            _sequence = seq;
            _x = _y = 0;
            return true;
        }
        if (_salt != sender || _stream != id) return false;
        if (seq <= _sequence) return packet.Type != FlowPacketType.MouseRel;
        _sequence = seq;
        int nx = BinaryPrimitives.ReadInt32LittleEndian(plain[(size + 4)..]);
        int ny = BinaryPrimitives.ReadInt32LittleEndian(plain[(size + 8)..]);
        dx = unchecked(dx + nx - _x);
        dy = unchecked(dy + ny - _y);
        _x = nx;
        _y = ny;
        return true;
    }
}

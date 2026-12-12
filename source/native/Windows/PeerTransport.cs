using System;
using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;

namespace LinkDesk;

public sealed class FlowTransport : IDisposable
{
    private CancellationTokenSource? _cts;
    private UdpClient? _udp;
    private TcpListener? _clipListener;
    private FlowCipher? _cipher;
    private volatile IPEndPoint? _peerEndpoint;
    private volatile string _peerIP = "";
    private DateTime _lastPeerRx = DateTime.MinValue;
    private volatile bool _peerAlive;
    private string _lastClipboard = "";
    private string _lastInjectedClipboard = "";
    private readonly object _sendLock = new();
    private MotionWriter _motionWriter;
    private readonly byte[] _sendPlainBuf = new byte[32];
    private readonly byte[] _sendFrameBuf = new byte[64];
    private Thread? _rxThread;
    private long _lastMoveRxStamp;
    private long _maxMoveGapUs;

    public bool ClipboardEnabled { get; set; } = true;
    public volatile bool SuspendClipboardPolling;
    public int ClipboardMaxBytes { get; set; } = 2 * 1024 * 1024;

    public Action<FlowPacket>? OnPacket { get; set; }
    public Action<bool>? OnConnectionState { get; set; }
    public Action<string>? OnPeerIPChanged { get; set; }
    public Action<double>? OnRttMs { get; set; }
    public Action<double>? OnMaxRxGapMs { get; set; }
    public Action<string>? OnLog { get; set; }

    public void Start(string peerIP, string secret)
    {
        Stop();
        _cts = new CancellationTokenSource();
        _cipher = new FlowCipher(secret);
        UpdatePeerIP(peerIP);

        var udp = new UdpClient(AddressFamily.InterNetwork);
        udp.ExclusiveAddressUse = false;
        udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        try { udp.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.TypeOfService, 0xB8); } catch { }
        udp.Client.SendBufferSize = 262144;
        udp.Client.ReceiveBufferSize = 262144;
        udp.Client.Bind(new IPEndPoint(IPAddress.Any, FlowConstants.UdpInputPort));
        _udp = udp;
        _lastPeerRx = DateTime.MinValue;
        _peerAlive = false;
        _lastMoveRxStamp = 0;
        Interlocked.Exchange(ref _maxMoveGapUs, 0);

        var token = _cts.Token;
        var rxThread = new Thread(() => ReceiveUdpLoop(udp, token))
        {
            IsBackground = true,
            Priority = ThreadPriority.AboveNormal,
            Name = "LinkDesk.UdpRx"
        };
        _rxThread = rxThread;
        rxThread.Start();
        _ = HeartbeatLoop(token);
        _ = StartClipboardServer(token);
        _ = PollClipboardLoop(token);
        OnLog?.Invoke($"加密 UDP 实时通道已启动（端口 {FlowConstants.UdpInputPort} → {_peerIP}）");
    }

    public void UpdatePeerIP(string peerIP)
    {
        var clean = (peerIP ?? "").Trim();
        _peerIP = clean;
        if (IPAddress.TryParse(clean, out var ip) && ip.AddressFamily == AddressFamily.InterNetwork)
        {
            _peerEndpoint = new IPEndPoint(ip, FlowConstants.UdpInputPort);
        }
        else
        {
            _peerEndpoint = null;
        }
    }

    public void Send(FlowPacket packet, int repeatCount = 1)
    {
        var udp = _udp;
        var cipher = _cipher;
        var ep = _peerEndpoint;
        if (udp is null || cipher is null || ep is null) return;

        lock (_sendLock)
        {
            int plainLen = _motionWriter.Encode(packet, _sendPlainBuf);
            var plainSpan = _sendPlainBuf.AsSpan(0, plainLen);
            for (int i = 0; i < Math.Max(1, repeatCount); i++)
            {
                try
                {
                    int frameLen = cipher.SealInto(plainSpan, _sendFrameBuf);
                    udp.Send(_sendFrameBuf, frameLen, ep);
                }
                catch { }
            }
        }
    }

    private static long NowUs() => (long)(Stopwatch.GetTimestamp() * 1_000_000.0 / Stopwatch.Frequency);

    private async Task HeartbeatLoop(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            Send(FlowPacket.Ping(NowUs()), 1);
            long gapUs = Interlocked.Exchange(ref _maxMoveGapUs, 0);
            if (gapUs > 0) OnMaxRxGapMs?.Invoke(gapUs / 1000.0);
            bool alive = (DateTime.UtcNow - _lastPeerRx).TotalSeconds < 4.5;
            if (alive != _peerAlive)
            {
                _peerAlive = alive;
                OnConnectionState?.Invoke(alive);
                OnLog?.Invoke(alive ? "已与对端建立加密直连（<1ms 实时通道）" : "与对端心跳超时，等待恢复…");
            }
            try { await Task.Delay(1000, token); } catch (OperationCanceledException) { break; }
        }
    }

    private void ReceiveUdpLoop(UdpClient udp, CancellationToken token)
    {
        var motionReader = new MotionReader();
        var rxBuf = new byte[512];
        var plainBuf = new byte[128];
        EndPoint remoteEp = new IPEndPoint(IPAddress.Any, 0);
        IPAddress? lastRemoteIp = null;

        while (!token.IsCancellationRequested)
        {
            try
            {
                int sumDx = 0, sumDy = 0;
                int budget = 32;

                void FlushMove()
                {
                    if (sumDx == 0 && sumDy == 0) return;
                    short cdx = (short)Math.Clamp(sumDx, short.MinValue, short.MaxValue);
                    short cdy = (short)Math.Clamp(sumDy, short.MinValue, short.MaxValue);
                    sumDx = 0;
                    sumDy = 0;
                    if (cdx != 0 || cdy != 0) OnPacket?.Invoke(FlowPacket.MouseRel(cdx, cdy));
                }

                do
                {
                    int rxLen = udp.Client.ReceiveFrom(rxBuf, SocketFlags.None, ref remoteEp);
                    if (rxLen <= 0) break;
                    var cipher = _cipher;
                    if (cipher is null) break;
                    int plainLen = cipher.OpenInto(rxBuf.AsSpan(0, rxLen), plainBuf);
                    if (plainLen <= 0 || !FlowPacket.TryDecode(plainBuf.AsSpan(0, plainLen), out var pkt)) continue;

                    if (!motionReader.Accept(pkt, plainBuf.AsSpan(0, plainLen), rxBuf.AsSpan(0, rxLen),
                                             ref sumDx, ref sumDy)) continue;
                    _lastPeerRx = DateTime.UtcNow;
                    if (remoteEp is IPEndPoint rEp)
                    {
                        var ip = rEp.Address;
                        if (lastRemoteIp is null || !ip.Equals(lastRemoteIp))
                        {
                            lastRemoteIp = ip;
                            var ipStr = ip.ToString();
                            if (!string.Equals(_peerIP, ipStr, StringComparison.Ordinal))
                            {
                                _peerIP = ipStr;
                                _peerEndpoint = new IPEndPoint(ip, FlowConstants.UdpInputPort);
                                OnPeerIPChanged?.Invoke(ipStr);
                            }
                            else if (_peerEndpoint is null)
                            {
                                _peerEndpoint = new IPEndPoint(ip, FlowConstants.UdpInputPort);
                            }
                        }
                    }

                    if (!_peerAlive)
                    {
                        _peerAlive = true;
                        OnConnectionState?.Invoke(true);
                        OnLog?.Invoke($"已与对端建立加密直连（{_peerIP}）");
                    }
                    if (pkt.Type == FlowPacketType.Heartbeat) continue;
                    if (pkt.Type == FlowPacketType.Ping)
                    {
                        Send(FlowPacket.Pong(pkt.TimestampUs), 1);
                        continue;
                    }
                    if (pkt.Type == FlowPacketType.Pong)
                    {
                        double rtt = Math.Max(0.1, (NowUs() - pkt.TimestampUs) / 1000.0);
                        if (rtt < 2000) OnRttMs?.Invoke(rtt);
                        continue;
                    }
                    if (pkt.Type == FlowPacketType.MouseRel)
                    {
                        if (pkt.DX == 0 && pkt.DY == 0) continue;
                        long rxStamp = Stopwatch.GetTimestamp();
                        if (_lastMoveRxStamp > 0)
                        {
                            long gapUs = (long)((rxStamp - _lastMoveRxStamp) * 1_000_000.0 / Stopwatch.Frequency);
                            if (gapUs < 150_000 && gapUs > Interlocked.Read(ref _maxMoveGapUs))
                            {
                                Interlocked.Exchange(ref _maxMoveGapUs, gapUs);
                            }
                        }
                        _lastMoveRxStamp = rxStamp;
                    }
                    else
                    {
                        FlushMove();
                        OnPacket?.Invoke(pkt);
                    }
                }
                while (--budget > 0 && !token.IsCancellationRequested && udp.Client.Available > 0);

                FlushMove();
            }
            catch (SocketException) { if (token.IsCancellationRequested) break; }
            catch (ObjectDisposedException) { break; }
            catch { }
        }
    }

    private async Task StartClipboardServer(CancellationToken token)
    {
        try
        {
            var listener = new TcpListener(IPAddress.Any, FlowConstants.TcpClipboardPort);
            listener.Start();
            _clipListener = listener;
            while (!token.IsCancellationRequested)
            {
                var client = await listener.AcceptTcpClientAsync(token);
                _ = HandleClipboardClient(client, token);
            }
        }
        catch { }
    }

    private async Task HandleClipboardClient(TcpClient client, CancellationToken token)
    {
        using (client)
        {
            try
            {
                if (!ClipboardEnabled) return;
                client.ReceiveTimeout = 3000;
                var stream = client.GetStream();
                var lenBuf = new byte[4];
                if (!await ReadExactAsync(stream, lenBuf, token)) return;
                int frameLen = (int)BinaryPrimitives.ReadUInt32LittleEndian(lenBuf);
                if (frameLen < 30 || frameLen > ClipboardMaxBytes + 64) return;
                var frame = new byte[frameLen];
                if (!await ReadExactAsync(stream, frame, token)) return;
                var plain = _cipher?.Open(frame);
                if (plain is null || plain.Length < 1 || plain[0] != 0x01) return;
                var text = Encoding.UTF8.GetString(plain, 1, plain.Length - 1);
                await Application.Current.Dispatcher.InvokeAsync(() =>
                {
                    try
                    {
                        _lastInjectedClipboard = text;
                        _lastClipboard = text;
                        Clipboard.SetText(text);
                    }
                    catch { }
                });
            }
            catch { }
        }
    }

    private async Task PollClipboardLoop(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            int delayMs = (_peerAlive && ClipboardEnabled && !SuspendClipboardPolling) ? 700 : 2500;
            try { await Task.Delay(delayMs, token); } catch (OperationCanceledException) { break; }
            if (!ClipboardEnabled || !_peerAlive || SuspendClipboardPolling || string.IsNullOrEmpty(_peerIP)) continue;
            string? text = null;
            try
            {
                await Application.Current.Dispatcher.InvokeAsync(() =>
                {
                    try
                    {
                        if (Clipboard.ContainsText())
                        {
                            var t = Clipboard.GetText();
                            if (!string.IsNullOrEmpty(t) && t != _lastClipboard && t != _lastInjectedClipboard)
                            {
                                _lastClipboard = t;
                                text = t;
                            }
                        }
                    }
                    catch { }
                });
            }
            catch { }
            if (text is not null)
            {
                var utf8 = Encoding.UTF8.GetBytes(text);
                if (utf8.Length <= ClipboardMaxBytes)
                {
                    _ = PushClipboardAsync(utf8, token);
                }
            }
        }
    }

    private async Task PushClipboardAsync(byte[] utf8, CancellationToken token)
    {
        try
        {
            var cipher = _cipher;
            var ipStr = _peerIP;
            if (cipher is null || string.IsNullOrEmpty(ipStr)) return;
            var plain = new byte[1 + utf8.Length];
            plain[0] = 0x01;
            Buffer.BlockCopy(utf8, 0, plain, 1, utf8.Length);
            var sealedFrame = cipher.Seal(plain);
            using var client = new TcpClient();
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeoutCts.CancelAfter(2000);
            await client.ConnectAsync(ipStr, FlowConstants.TcpClipboardPort, timeoutCts.Token);
            var stream = client.GetStream();
            var header = new byte[4];
            BinaryPrimitives.WriteUInt32LittleEndian(header, (uint)sealedFrame.Length);
            await stream.WriteAsync(header, timeoutCts.Token);
            await stream.WriteAsync(sealedFrame, timeoutCts.Token);
            await stream.FlushAsync(timeoutCts.Token);
        }
        catch { }
    }

    private static async Task<bool> ReadExactAsync(NetworkStream stream, byte[] buffer, CancellationToken token)
    {
        int offset = 0;
        while (offset < buffer.Length)
        {
            int n = await stream.ReadAsync(buffer.AsMemory(offset, buffer.Length - offset), token);
            if (n <= 0) return false;
            offset += n;
        }
        return true;
    }

    public void Stop()
    {
        try { _cts?.Cancel(); } catch { }
        try { _udp?.Dispose(); } catch { }
        try { _clipListener?.Stop(); } catch { }
        try { _cipher?.Dispose(); } catch { }
        _cts = null;
        _udp = null;
        _clipListener = null;
        _cipher = null;
        if (_peerAlive)
        {
            _peerAlive = false;
            OnConnectionState?.Invoke(false);
        }
    }

    public void Dispose() => Stop();
}

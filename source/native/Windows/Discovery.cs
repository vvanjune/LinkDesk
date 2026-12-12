using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace LinkDesk;

public sealed class FlowPeerInfo
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Platform { get; set; } = "";
    public string Address { get; set; } = "";
    public double LastSeen { get; set; }
    public string Label => $"{Name} · {Address}";
    public string PlatformBadge => string.IsNullOrWhiteSpace(Platform) ? "设备" : Platform;
}

internal sealed class FlowBeacon
{
    public string magic { get; set; } = "linkdesk-beacon-v1";
    public string id { get; set; } = "";
    public string name { get; set; } = "";
    public string platform { get; set; } = "Windows";
}

public sealed class FlowDiscovery : IDisposable
{
    private readonly string _ownId;
    private readonly string _ownName;
    private readonly Action<FlowPeerInfo> _onPeer;
    private readonly CancellationTokenSource _cts = new();
    private UdpClient? _udp;
    private volatile bool _lowPowerMode;

    public bool LowPowerMode { get => _lowPowerMode; set => _lowPowerMode = value; }

    public FlowDiscovery(string ownId, string ownName, Action<FlowPeerInfo> onPeer)
    {
        _ownId = ownId;
        _ownName = ownName;
        _onPeer = onPeer;
    }

    public void Start()
    {
        try
        {
            var udp = new UdpClient(AddressFamily.InterNetwork);
            udp.EnableBroadcast = true;
            udp.ExclusiveAddressUse = false;
            udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            try { udp.Client.Bind(new IPEndPoint(IPAddress.Any, FlowConstants.UdpDiscoveryPort)); }
            catch { udp.Client.Bind(new IPEndPoint(IPAddress.Any, 0)); }
            _udp = udp;
            _ = ReceiveLoop(udp, _cts.Token);
            _ = BeaconLoop(udp, _cts.Token);
        }
        catch { }
    }

    public void RefreshNow()
    {
        if (_udp is { } udp) _ = SendBeaconAsync(udp, _cts.Token);
    }

    private async Task BeaconLoop(UdpClient udp, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            await SendBeaconAsync(udp, token);
            int intervalMs = _lowPowerMode ? 15000 : 3000;
            try { await Task.Delay(intervalMs, token); } catch (OperationCanceledException) { break; }
        }
    }

    private async Task SendBeaconAsync(UdpClient udp, CancellationToken token)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(new FlowBeacon { id = _ownId, name = _ownName, platform = "Windows" });
        foreach (var target in BroadcastTargets())
        {
            try { await udp.SendAsync(bytes, new IPEndPoint(target, FlowConstants.UdpDiscoveryPort), token); }
            catch { }
        }
    }

    private async Task ReceiveLoop(UdpClient udp, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                var res = await udp.ReceiveAsync(token);
                var b = JsonSerializer.Deserialize<FlowBeacon>(res.Buffer);
                if (b is null || b.magic != "linkdesk-beacon-v1" || b.id == _ownId) continue;
                var peer = new FlowPeerInfo
                {
                    Id = b.id,
                    Name = b.name,
                    Platform = b.platform,
                    Address = res.RemoteEndPoint.Address.ToString(),
                    LastSeen = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                };
                _onPeer(peer);
            }
            catch (OperationCanceledException) { break; }
            catch (ObjectDisposedException) { break; }
            catch { }
        }
    }

    public static bool IsVirtualAdapter(NetworkInterface n)
    {
        var desc = (n.Description ?? "").ToLowerInvariant();
        var name = (n.Name ?? "").ToLowerInvariant();
        if (desc.Contains("wi-fi direct virtual adapter")) return false;
        return desc.Contains("vmware") || desc.Contains("virtualbox") || desc.Contains("hyper-v")
            || desc.Contains("vethernet") || desc.Contains("tap-") || desc.Contains("wintun")
            || desc.Contains("wireguard") || desc.Contains("tailscale") || desc.Contains("zerotier")
            || desc.Contains("loopback") || desc.Contains("bluetooth") || name.Contains("wsl");
    }

    public static bool IsUsableIPv4(string ip) =>
        !string.IsNullOrWhiteSpace(ip) && !ip.StartsWith("127.") && !ip.StartsWith("169.254.")
        && !ip.StartsWith("198.18.") && !ip.StartsWith("198.19.") && ip != "0.0.0.0";

    public static string[] LocalIPv4Addresses()
    {
        var all = NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType is not (NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel))
            .ToArray();
        var physical = all.Where(n => !IsVirtualAdapter(n)).ToArray();
        var source = physical.Length > 0 ? physical : all;
        return source.SelectMany(n =>
        {
            try
            {
                return n.GetIPProperties().UnicastAddresses
                    .Where(a => a.Address.AddressFamily == AddressFamily.InterNetwork && IsUsableIPv4(a.Address.ToString()))
                    .Select(a => a.Address.ToString());
            }
            catch { return Array.Empty<string>(); }
        }).Distinct().ToArray();
    }

    private static IEnumerable<IPAddress> BroadcastTargets()
    {
        var set = new HashSet<IPAddress> { IPAddress.Broadcast };
        var all = NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType is not (NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel))
            .ToArray();
        var physical = all.Where(n => !IsVirtualAdapter(n)).ToArray();
        var source = physical.Length > 0 ? physical : all;
        foreach (var n in source)
        {
            try
            {
                foreach (var u in n.GetIPProperties().UnicastAddresses)
                {
                    if (u.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    var ipStr = u.Address.ToString();
                    if (!IsUsableIPv4(ipStr)) continue;
                    var ip = u.Address.GetAddressBytes();
                    var mask = u.IPv4Mask.GetAddressBytes();
                    if (ip.Length == 4 && mask.Length == 4 && mask.Any(b => b != 0))
                    {
                        set.Add(new IPAddress(new[]
                        {
                            (byte)(ip[0] | ~mask[0]), (byte)(ip[1] | ~mask[1]),
                            (byte)(ip[2] | ~mask[2]), (byte)(ip[3] | ~mask[3])
                        }));
                    }
                }
            }
            catch { }
        }
        return set;
    }

    public void Dispose()
    {
        _cts.Cancel();
        try { _udp?.Dispose(); } catch { }
        _cts.Dispose();
    }
}

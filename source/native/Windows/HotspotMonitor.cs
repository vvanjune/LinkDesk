using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading;

namespace LinkDesk;

public sealed class HotspotRule {
 public string Id { get; set; } = Guid.NewGuid().ToString("D");
 public string Label { get; set; } = "";
 public string? GatewayMac { get; set; }
 public string? GatewayIP { get; set; }
 public string? SubnetCIDR { get; set; }
 public string? InterfaceName { get; set; }
 public bool IsLocalHotspot { get; set; }
 public bool MatchBySubnetOnly { get; set; }
 public string MatchModeLabel => IsLocalHotspot ? "本机移动热点" : (MatchBySubnetOnly ? "宽松 · 忽略 MAC 变化" : "严格 · 校验网关 MAC");
 public string ToggleMatchModeText => MatchBySubnetOnly ? "改用严格 MAC" : "忽略 MAC";
 public bool CanToggleMatchMode => !IsLocalHotspot;
 public string Summary {
  get {
   var parts = new List<string>();
   if (IsLocalHotspot) parts.Add("本机移动热点");
   if (!string.IsNullOrWhiteSpace(SubnetCIDR)) parts.Add("网段 " + SubnetCIDR);
   if (!string.IsNullOrWhiteSpace(GatewayIP)) parts.Add("网关 " + GatewayIP);
   if (!string.IsNullOrWhiteSpace(GatewayMac)) parts.Add("MAC " + GatewayMac);
   return string.Join(" · ", parts);
  }
 }
}

public sealed record NetworkSnapshot(
 string? PrimaryInterface,
 string? LocalIP,
 string? SubnetCIDR,
 string? GatewayIP,
 string? GatewayMac,
 bool HasLocalMobileHotspot,
 string? LocalHotspotSubnet,
 IReadOnlyList<string> ActiveSubnets
) {
 public static readonly NetworkSnapshot Empty = new(null, null, null, null, null, false, null, Array.Empty<string>());

 public bool HasUsableNetwork =>
  HasLocalMobileHotspot ||
  !string.IsNullOrWhiteSpace(LocalIP) ||
  !string.IsNullOrWhiteSpace(GatewayIP) ||
  ActiveSubnets.Count > 0;

 public string NetworkIdentityKey => string.Join("|",
  PrimaryInterface ?? "",
  SubnetCIDR ?? "",
  GatewayIP ?? "",
  GatewayMac ?? "",
  HasLocalMobileHotspot ? "hotspot1" : "hotspot0",
  LocalHotspotSubnet ?? "",
  string.Join(",", ActiveSubnets.OrderBy(s => s, StringComparer.Ordinal)));

 public string SummaryText {
  get {
   if (!HasUsableNetwork) return "当前未连接可用的局域网或热点";
   var parts = new List<string>();
   if (HasLocalMobileHotspot) {
    parts.Add("本机移动热点已开启" + (string.IsNullOrWhiteSpace(LocalHotspotSubnet) ? "" : $" ({LocalHotspotSubnet})"));
   }
   if (!string.IsNullOrWhiteSpace(PrimaryInterface)) parts.Add("网卡: " + PrimaryInterface);
   if (!string.IsNullOrWhiteSpace(LocalIP)) parts.Add("本机 " + LocalIP);
   if (!string.IsNullOrWhiteSpace(SubnetCIDR)) parts.Add("网段 " + SubnetCIDR);
   if (!string.IsNullOrWhiteSpace(GatewayIP)) {
    parts.Add(string.IsNullOrWhiteSpace(GatewayMac) ? $"网关 {GatewayIP}" : $"网关 {GatewayIP} ({GatewayMac})");
   }
   return string.Join(" · ", parts);
  }
 }
}

public enum HotspotEvaluationKind { Disabled, OverrideActive, Matched, Standby }

public readonly record struct HotspotEvaluation(HotspotEvaluationKind Kind, HotspotRule? MatchedRule, string Reason) {
 public bool IsStandby => Kind == HotspotEvaluationKind.Standby;
}

public static class HotspotPolicy {
 public static string? NormalizeMac(string? value) {
  if (string.IsNullOrWhiteSpace(value)) return null;
  var parts = value.Trim().Replace('-', ':').ToLowerInvariant().Split(':');
  if (parts.Length != 6) return null;
  var octets = new string[6];
  for (int i = 0; i < 6; i++) {
   if (parts[i].Length is < 1 or > 2 || !byte.TryParse(parts[i], System.Globalization.NumberStyles.HexNumber, null, out var b)) return null;
   octets[i] = b.ToString("x2");
  }
  var normalized = string.Join(":", octets);
  return normalized is "00:00:00:00:00:00" or "ff:ff:ff:ff:ff:ff" ? null : normalized;
 }

 public static string? SubnetCIDR(IPAddress ip, IPAddress mask) {
  if (ip.AddressFamily != AddressFamily.InterNetwork || mask.AddressFamily != AddressFamily.InterNetwork) return null;
  var ipBytes = ip.GetAddressBytes();
  var maskBytes = mask.GetAddressBytes();
  if (ipBytes.Length != 4 || maskBytes.Length != 4) return null;
  int prefix = 0;
  var net = new byte[4];
  for (int i = 0; i < 4; i++) {
   net[i] = (byte)(ipBytes[i] & maskBytes[i]);
   prefix += System.Numerics.BitOperations.PopCount(maskBytes[i]);
  }
  if (prefix == 0) return null;
  return $"{new IPAddress(net)}/{prefix}";
 }

 public static bool IsUsableIPv4(string? ip) {
  if (string.IsNullOrWhiteSpace(ip)) return false;
  return !ip.StartsWith("127.", StringComparison.Ordinal)
   && !ip.StartsWith("169.254.", StringComparison.Ordinal)
   && !ip.StartsWith("198.18.", StringComparison.Ordinal)
   && !ip.StartsWith("198.19.", StringComparison.Ordinal)
   && ip != "0.0.0.0";
 }

 public static bool IsLocalHotspotAdapter(NetworkInterface adapter, string ip, string? cidr) {
  if (cidr == "192.168.137.0/24" || ip == "192.168.137.1") return true;
  var desc = adapter.Description ?? "";
  return desc.Contains("Wi-Fi Direct Virtual Adapter", StringComparison.OrdinalIgnoreCase) && IsUsableIPv4(ip);
 }

 public static bool IsVirtualAdapter(NetworkInterface adapter) {
  var name = adapter.Name ?? "";
  var desc = adapter.Description ?? "";
  if (desc.Contains("Wi-Fi Direct Virtual Adapter", StringComparison.OrdinalIgnoreCase)) return false;
  string[] keywords = {
   "hyper-v", "vethernet", "vmware", "virtualbox", "vbox", "wsl", "docker",
   "tailscale", "zerotier", "wintun", "wireguard", "clash", "mihomo", "sing-box",
   "tap-windows", "npcap", "bluetooth", "teredo", "isatap"
  };
  return keywords.Any(k => name.Contains(k, StringComparison.OrdinalIgnoreCase) || desc.Contains(k, StringComparison.OrdinalIgnoreCase));
 }

 public static HotspotRule? MakeRule(NetworkSnapshot snapshot) {
  if (!snapshot.HasUsableNetwork) return null;
  if (snapshot.HasLocalMobileHotspot) {
   var subnet = string.IsNullOrWhiteSpace(snapshot.LocalHotspotSubnet) ? "192.168.137.0/24" : snapshot.LocalHotspotSubnet;
   return new HotspotRule {
    Id = Guid.NewGuid().ToString("D"),
    Label = $"本机移动热点 ({subnet})",
    SubnetCIDR = subnet,
    IsLocalHotspot = true
   };
  }
  var mac = NormalizeMac(snapshot.GatewayMac);
  var gw = string.IsNullOrWhiteSpace(snapshot.GatewayIP) ? null : snapshot.GatewayIP.Trim();
  var cidr = string.IsNullOrWhiteSpace(snapshot.SubnetCIDR) ? null : snapshot.SubnetCIDR.Trim();
  var iface = string.IsNullOrWhiteSpace(snapshot.PrimaryInterface) ? null : snapshot.PrimaryInterface.Trim();
  if (mac is null && gw is null && cidr is null) return null;
  var labelParts = new List<string>();
  if (cidr is not null) labelParts.Add("热点 " + cidr);
  else if (gw is not null) labelParts.Add("网关 " + gw);
  if (mac is not null) labelParts.Add("MAC " + mac[^8..].ToUpperInvariant());
  var isWindowsHotspot = cidr == "192.168.137.0/24" || gw == "192.168.137.1";
  return new HotspotRule {
   Id = Guid.NewGuid().ToString("D"),
   Label = string.Join(" · ", labelParts),
   GatewayMac = mac,
   GatewayIP = gw,
   SubnetCIDR = cidr,
   InterfaceName = iface,
   IsLocalHotspot = false,
   MatchBySubnetOnly = isWindowsHotspot
  };
 }

 public static bool IsDuplicateRule(HotspotRule candidate, IEnumerable<HotspotRule> existing) {
  var candMac = NormalizeMac(candidate.GatewayMac);
  return existing.Any(rule => {
   if (candidate.IsLocalHotspot && rule.IsLocalHotspot) {
    return string.Equals(rule.SubnetCIDR, candidate.SubnetCIDR, StringComparison.OrdinalIgnoreCase);
   }
   var ruleMac = NormalizeMac(rule.GatewayMac);
   if (candMac is not null && ruleMac is not null) {
    return candMac == ruleMac && rule.SubnetCIDR == candidate.SubnetCIDR;
   }
   return rule.IsLocalHotspot == candidate.IsLocalHotspot && rule.GatewayIP == candidate.GatewayIP && rule.SubnetCIDR == candidate.SubnetCIDR;
  });
 }

 public static bool Matches(HotspotRule rule, NetworkSnapshot snapshot) {
  if (rule.IsLocalHotspot) {
   if (!snapshot.HasLocalMobileHotspot) return false;
   if (string.IsNullOrWhiteSpace(rule.SubnetCIDR)) return true;
   return string.Equals(snapshot.LocalHotspotSubnet, rule.SubnetCIDR, StringComparison.OrdinalIgnoreCase)
    || snapshot.ActiveSubnets.Contains(rule.SubnetCIDR);
  }
  var ruleMac = NormalizeMac(rule.GatewayMac);
  var snapMac = NormalizeMac(snapshot.GatewayMac);
  if (!rule.MatchBySubnetOnly && ruleMac is not null && snapMac is not null) {
   return ruleMac == snapMac;
  }
  if (!string.IsNullOrWhiteSpace(rule.SubnetCIDR)) {
   bool subnetMatched = snapshot.SubnetCIDR == rule.SubnetCIDR || snapshot.ActiveSubnets.Contains(rule.SubnetCIDR);
   if (subnetMatched) {
    if (!string.IsNullOrWhiteSpace(rule.GatewayIP)) {
     return !string.IsNullOrWhiteSpace(snapshot.GatewayIP) && snapshot.GatewayIP == rule.GatewayIP;
    }
    return true;
   }
  }
  if ((rule.MatchBySubnetOnly || ruleMac is null) && string.IsNullOrWhiteSpace(rule.SubnetCIDR) && !string.IsNullOrWhiteSpace(rule.GatewayIP)) {
   return snapshot.GatewayIP == rule.GatewayIP;
  }
  return false;
 }

 public static HotspotEvaluation Evaluate(bool enabled, IEnumerable<HotspotRule> rules, bool temporaryOverride, NetworkSnapshot snapshot) {
  if (!enabled) return new(HotspotEvaluationKind.Disabled, null, "已关闭热点自动启停（常驻运行模式）");
  if (temporaryOverride) return new(HotspotEvaluationKind.OverrideActive, null, "临时开启中（切换网络后自动恢复热点限制）");
  var list = rules as IList<HotspotRule> ?? rules.ToList();
  if (list.Count == 0) return new(HotspotEvaluationKind.Standby, null, "已开启热点自动启停，请先打开移动热点或连上目标网络并点击“一键添加”");
  var matched = list.FirstOrDefault(r => Matches(r, snapshot));
  if (matched is not null) return new(HotspotEvaluationKind.Matched, matched, $"已命中热点：{matched.Label}");
  return new(HotspotEvaluationKind.Standby, null, snapshot.HasUsableNetwork ? "当前网络未匹配已保存的热点，已进入低占用待机" : "等待开启移动热点或连接局域网");
 }
}

public sealed class HotspotMonitor : IDisposable {
 [DllImport("iphlpapi.dll", ExactSpelling = true)]
 private static extern int SendARP(uint destIp, uint srcIp, byte[] macAddr, ref uint phyAddrLen);

 private readonly Action<NetworkSnapshot> onChange;
 private readonly object gate = new();
 private Timer? debounce;
 private bool disposed;

 public HotspotMonitor(Action<NetworkSnapshot> onChange) {
  this.onChange = onChange;
 }

 public void Start() {
  NetworkChange.NetworkAddressChanged += OnNetworkEvent;
  NetworkChange.NetworkAvailabilityChanged += OnAvailabilityEvent;
  ScheduleCapture(0);
 }

 public void RefreshNow() => ScheduleCapture(0);

 private void OnNetworkEvent(object? sender, EventArgs e) => ScheduleCapture(500);
 private void OnAvailabilityEvent(object? sender, NetworkAvailabilityEventArgs e) => ScheduleCapture(500);

 private void ScheduleCapture(int delayMs) {
  lock (gate) {
   if (disposed) return;
   debounce?.Dispose();
   debounce = new Timer(_ => {
    if (disposed) return;
    try { onChange(CaptureSnapshot()); } catch { }
   }, null, delayMs, Timeout.Infinite);
  }
 }

 public static NetworkSnapshot CaptureSnapshot() {
  try {
   string? primaryIf = null;
   string? primaryIP = null;
   string? primaryCIDR = null;
   string? gatewayIP = null;
   bool hasLocalHotspot = false;
   string? localHotspotSubnet = null;
   var subnets = new HashSet<string>(StringComparer.Ordinal);

   foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces()) {
    if (adapter.OperationalStatus != OperationalStatus.Up) continue;
    if (adapter.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) continue;
    if (HotspotPolicy.IsVirtualAdapter(adapter)) continue;
    IPInterfaceProperties props;
    try { props = adapter.GetIPProperties(); } catch { continue; }
    var gw = props.GatewayAddresses
     .Select(g => g.Address)
     .FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork && HotspotPolicy.IsUsableIPv4(a.ToString()));

    foreach (var uni in props.UnicastAddresses) {
     if (uni.Address.AddressFamily != AddressFamily.InterNetwork) continue;
     var ip = uni.Address.ToString();
     if (!HotspotPolicy.IsUsableIPv4(ip)) continue;
     var cidr = HotspotPolicy.SubnetCIDR(uni.Address, uni.IPv4Mask);
     if (cidr is not null) subnets.Add(cidr);

     if (HotspotPolicy.IsLocalHotspotAdapter(adapter, ip, cidr)) {
      hasLocalHotspot = true;
      localHotspotSubnet ??= cidr ?? "192.168.137.0/24";
     }

     if (gw is not null && primaryIP is null) {
      primaryIf = adapter.Name;
      primaryIP = ip;
      primaryCIDR = cidr;
      gatewayIP = gw.ToString();
     } else if (primaryIP is null && !HotspotPolicy.IsLocalHotspotAdapter(adapter, ip, cidr)) {
      primaryIf = adapter.Name;
      primaryIP = ip;
      primaryCIDR = cidr;
     }
    }
   }

   string? gwMac = gatewayIP is not null ? LookupArpMac(gatewayIP) : null;
   return new NetworkSnapshot(
    primaryIf,
    primaryIP,
    primaryCIDR,
    gatewayIP,
    gwMac,
    hasLocalHotspot,
    localHotspotSubnet,
    subnets.OrderBy(s => s, StringComparer.Ordinal).ToArray()
   );
  } catch {
   return NetworkSnapshot.Empty;
  }
 }

 private static string? LookupArpMac(string gatewayIP) {
  if (!OperatingSystem.IsWindows()) return null;
  if (!IPAddress.TryParse(gatewayIP, out var addr) || addr.AddressFamily != AddressFamily.InterNetwork) return null;
  try {
   uint dest = BitConverter.ToUInt32(addr.GetAddressBytes(), 0);
   var mac = new byte[6];
   uint len = (uint)mac.Length;
   if (SendARP(dest, 0, mac, ref len) == 0 && len == 6) {
    return HotspotPolicy.NormalizeMac(string.Join(":", mac.Select(b => b.ToString("x2"))));
   }
  } catch { }
  return null;
 }

 public void Dispose() {
  lock (gate) {
   if (disposed) return;
   disposed = true;
   debounce?.Dispose();
   debounce = null;
  }
  NetworkChange.NetworkAddressChanged -= OnNetworkEvent;
  NetworkChange.NetworkAvailabilityChanged -= OnAvailabilityEvent;
 }
}

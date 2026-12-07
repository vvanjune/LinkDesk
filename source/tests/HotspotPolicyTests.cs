using System;
using System.Collections.Generic;
using System.Net;
using LinkDesk;

static void Check(bool ok, string msg) { if (!ok) throw new Exception(msg); }

Check(HotspotPolicy.NormalizeMac("AA-BB-CC-DD-EE-FF") == "aa:bb:cc:dd:ee:ff", "mac normalize failed");
Check(HotspotPolicy.NormalizeMac("00:00:00:00:00:00") is null, "zero mac accepted");
Check(!HotspotPolicy.IsUsableIPv4("169.254.1.2"), "apipa accepted");
Check(!HotspotPolicy.IsUsableIPv4("198.18.0.1"), "benchmark range accepted");
Check(HotspotPolicy.SubnetCIDR(IPAddress.Parse("192.168.137.42"), IPAddress.Parse("255.255.255.0")) == "192.168.137.0/24", "cidr mismatch");

// 1. 本机 Windows 移动热点识别 (192.168.137.0/24)
var localHotspotSnap = new NetworkSnapshot(
 "WLAN",
 "192.168.1.50",
 "192.168.1.0/24",
 "192.168.1.1",
 "11:22:33:44:55:66",
 true,
 "192.168.137.0/24",
 new[] { "192.168.1.0/24", "192.168.137.0/24" }
);
var hotspotRule = HotspotPolicy.MakeRule(localHotspotSnap) ?? throw new Exception("local hotspot rule missing");
Check(hotspotRule.IsLocalHotspot && hotspotRule.SubnetCIDR == "192.168.137.0/24", "local hotspot rule properties mismatch");
Check(HotspotPolicy.Matches(hotspotRule, localHotspotSnap), "local hotspot did not match");

var noHotspotSnap = new NetworkSnapshot(
 "WLAN",
 "192.168.1.50",
 "192.168.1.0/24",
 "192.168.1.1",
 "11:22:33:44:55:66",
 false,
 null,
 new[] { "192.168.1.0/24" }
);
Check(HotspotPolicy.Evaluate(true, new[] { hotspotRule }, false, noHotspotSnap).IsStandby, "should standby when hotspot is off");
Check(HotspotPolicy.Evaluate(true, new[] { hotspotRule }, true, noHotspotSnap).Kind == HotspotEvaluationKind.OverrideActive, "override failed");

// 2. 外部热点网关 MAC 宽松/严格模式测试（192.168.137.0/24 默认宽松，切回严格时拒绝不同 MAC）
var extHotspot = new NetworkSnapshot("WLAN", "192.168.137.8", "192.168.137.0/24", "192.168.137.1", "aa:bb:cc:11:22:33", false, null, new[] { "192.168.137.0/24" });
var extRule = HotspotPolicy.MakeRule(extHotspot) ?? throw new Exception("ext rule missing");
var sameSubnetDiffMac = new NetworkSnapshot("WLAN", "192.168.137.9", "192.168.137.0/24", "192.168.137.1", "de:ad:be:ef:00:01", false, null, new[] { "192.168.137.0/24" });
Check(extRule.MatchBySubnetOnly, "192.168.137.0/24 should default to loose subnet match");
Check(HotspotPolicy.Matches(extRule, extHotspot), "ext rule failed on real match");
Check(HotspotPolicy.Matches(extRule, sameSubnetDiffMac), "loose mode did not tolerate gateway MAC change");
extRule.MatchBySubnetOnly = false;
Check(!HotspotPolicy.Matches(extRule, sameSubnetDiffMac), "strict mode matched different gateway MAC");
Check(HotspotPolicy.IsDuplicateRule(extRule, new[] { extRule }), "duplicate detection failed");

Console.WriteLine("Windows HotspotPolicy checks passed.");

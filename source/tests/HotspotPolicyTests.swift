import Foundation
import CryptoKit

@main struct HotspotPolicyTests {
    static func runLoop(_ time: Double) { RunLoop.main.run(until: Date().addingTimeInterval(time)) }
    static func until(_ check: () -> Bool, seconds: Double = 8, line: UInt = #line) {
        let end = Date().addingTimeInterval(seconds)
        while !check() {
            precondition(Date() < end, "hotspot wait timed out at line \(line)")
            runLoop(0.05)
        }
    }

    static func main() throws {
        // 1. 纯策略单元测试
        precondition(HotspotPolicy.normalizeMac("AA-BB-CC-DD-EE-FF") == "aa:bb:cc:dd:ee:ff")
        precondition(HotspotPolicy.normalizeMac("00:00:00:00:00:00") == nil)
        precondition(HotspotPolicy.normalizeMac("invalid") == nil)
        precondition(HotspotPolicy.subnetCIDR(ip: "192.168.137.42", netmask: "255.255.255.0") == "192.168.137.0/24")
        precondition(!HotspotPolicy.isUsableIPv4("169.254.1.2"))
        precondition(!HotspotPolicy.isUsableIPv4("198.18.0.1"))
        precondition(HotspotPolicy.isIgnoredInterface("utun4"))
        precondition(!HotspotPolicy.isIgnoredInterface("en0"))

        let hotspotSnap = NetworkSnapshot(
            primaryInterface: "en0",
            localIP: "192.168.137.18",
            subnetCIDR: "192.168.137.0/24",
            gatewayIP: "192.168.137.1",
            gatewayMac: "12:34:56:78:9a:bc",
            ssid: "DESKTOP-HOTSPOT",
            activeSubnets: ["192.168.137.0/24"]
        )
        let rule = HotspotPolicy.makeRule(from: hotspotSnap)!
        // 192.168.137.0/24 默认启用宽松网段匹配（防台式机热点 MAC 变化）
        precondition(rule.matchBySubnetOnly)
        precondition(HotspotPolicy.matches(rule: rule, snapshot: hotspotSnap))

        // 相同网段和网关 IP 但网关 MAC 改变：宽松模式仍匹配，切回严格模式后拒绝误匹配
        let spoofedSameSubnet = NetworkSnapshot(
            primaryInterface: "en0",
            localIP: "192.168.137.22",
            subnetCIDR: "192.168.137.0/24",
            gatewayIP: "192.168.137.1",
            gatewayMac: "aa:aa:aa:bb:bb:bb",
            ssid: "OTHER-NET",
            activeSubnets: ["192.168.137.0/24"]
        )
        precondition(HotspotPolicy.matches(rule: rule, snapshot: spoofedSameSubnet))
        var strictRule = rule
        strictRule.matchBySubnetOnly = false
        precondition(!HotspotPolicy.matches(rule: strictRule, snapshot: spoofedSameSubnet))

        // 普通网段默认采用严格网关 MAC 匹配
        let normalRouterSnap = NetworkSnapshot(
            primaryInterface: "en0",
            localIP: "192.168.50.10",
            subnetCIDR: "192.168.50.0/24",
            gatewayIP: "192.168.50.1",
            gatewayMac: "11:22:33:44:55:66",
            ssid: "HomeWiFi",
            activeSubnets: ["192.168.50.0/24"]
        )
        let normalRule = HotspotPolicy.makeRule(from: normalRouterSnap)!
        precondition(!normalRule.matchBySubnetOnly)

        // 办公网不同网段 -> 进入待机
        let officeSnap = NetworkSnapshot(
            primaryInterface: "en0",
            localIP: "10.0.1.55",
            subnetCIDR: "10.0.1.0/24",
            gatewayIP: "10.0.1.1",
            gatewayMac: "99:88:77:66:55:44",
            ssid: "OfficeWiFi",
            activeSubnets: ["10.0.1.0/24"]
        )
        precondition(!HotspotPolicy.matches(rule: rule, snapshot: officeSnap))

        // 2. LinkModel 状态机集成测试（含 FakeMacCore 真实子进程）
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("LinkDeskHotspot-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = UserDefaults(suiteName: "local.linkdesk.hotspot.tests." + UUID().uuidString)!
        defaults.set("FixtureMac", forKey: "localName")
        defaults.set(true, forKey: "autoConnect")
        defaults.set(false, forKey: "allowDiscovery")
        defaults.set(false, forKey: "server")

        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let core = root.appendingPathComponent("fixture-core")
        try FileManager.default.copyItem(at: fixture, to: core)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: core.path)
        let hash = SHA256.hash(data: try Data(contentsOf: core)).map { String(format: "%02x", $0) }.joined()
        try JSONSerialization.data(withJSONObject: ["displaySafetyVersion": 1, "sha256": hash]).write(to: root.appendingPathComponent("linkdesk-core.json"))

        let store = try PeerStore(profile: root)
        let pin = String(repeating: "a", count: 64)
        _ = try store.observe(PairedDevice(fingerprint: pin, name: "FixturePeer", address: "192.168.137.1", platform: "Windows", role: "server", lastSeen: 0))
        try store.pair(pin)

        func launches() -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)) ?? "")
                .split(separator: "\n")
                .map(String.init)
        }

        // 先在 session 目录放一个超过 2MB 的旧 core log 验证轮转
        let coreLog = root.appendingPathComponent("connections/\(pin)/linkdesk-core.log")
        try FileManager.default.createDirectory(at: coreLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 65, count: 2_200_000).write(to: coreLog)

        let model = LinkModel(
            defaults: defaults,
            profile: root,
            engine: core,
            observeSystemEvents: false,
            hasDeviceControl: { true },
            desktopState: { MacDesktopSnapshot(ready: true, signature: "fixture-display") },
            foreignCore: { false },
            recoveryDelay: 0.03,
            ipcPath: root.appendingPathComponent("socket").path,
            hotspotAutoStartDelay: 0.05
        )
        defer { model.shutdown() }

        // 先在办公网环境下开启热点自动启停 + 添加台式机热点规则 -> 应立刻进入低占用待机，不启动 core
        model.applyNetworkSnapshot(officeSnap)
        model.hotspotAutoEnabled = true
        model.applyNetworkSnapshot(hotspotSnap)
        model.addCurrentHotspotRule()
        until({ model.running && model.connected })
        precondition(launches().count == 1, "expected hotspot match to auto-start core")
        // 验证核心日志已被轮转
        precondition(FileManager.default.fileExists(atPath: coreLog.appendingPathExtension("1").path), "core log rotation failed")

        // 切到办公网 -> 应自动停止核心并进入低占用待机
        model.applyNetworkSnapshot(officeSnap)
        until({ !model.running && model.hotspotStandby })
        precondition(launches().count == 1)

        // 再次连回热点 -> 自动退出待机并拉起核心
        model.applyNetworkSnapshot(hotspotSnap)
        until({ model.running && model.connected && !model.hotspotStandby })
        precondition(launches().count == 2)

        // 用户在当前热点下手动停止 -> 不得在同一热点周期内立即抢启
        model.stop()
        until({ !model.running })
        runLoop(0.25)
        precondition(!model.running && launches().count == 2, "manual stop was overridden on same hotspot")

        // 离开到无网/办公网再回来，或者在办公网点击临时开启
        model.applyNetworkSnapshot(officeSnap)
        until({ model.hotspotStandby })
        model.enableHotspotTemporaryOverride()
        until({ model.running && model.connected && model.hotspotTemporaryOverride && !model.hotspotStandby })
        precondition(launches().count == 3)

        // 从临时开启切换到新网络时自动清除临时开启并回归待机
        var cafeSnap = officeSnap
        cafeSnap.subnetCIDR = "172.20.10.0/24"
        cafeSnap.gatewayIP = "172.20.10.1"
        cafeSnap.activeSubnets = ["172.20.10.0/24"]
        model.applyNetworkSnapshot(cafeSnap)
        until({ !model.running && model.hotspotStandby && !model.hotspotTemporaryOverride })

        print("Hotspot policy & standby lifecycle tests passed: 3 auto/override starts, log rotation and standby verified.")
    }
}

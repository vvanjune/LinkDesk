import SwiftUI
import AppKit
import Combine
import ServiceManagement
import ApplicationServices

// Google Material 3 / Workspace Color System
private let flInk = Color(red: 0.12, green: 0.12, blue: 0.12)          // #1F1F1F
private let flSubtle = Color(red: 0.37, green: 0.39, blue: 0.41)       // #5F6368
private let flBlue = Color(red: 0.043, green: 0.341, blue: 0.816)      // #0B57D0
private let flBlueTint = Color(red: 0.91, green: 0.94, blue: 0.996)    // #E8F0FE
private let flNavActive = Color(red: 0.827, green: 0.890, blue: 0.992) // #D3E3FD
private let flNavInk = Color(red: 0.016, green: 0.118, blue: 0.286)    // #041E49
private let flSidebar = Color(red: 0.933, green: 0.953, blue: 0.988)   // #EEF3FC
private let flCanvas = Color(red: 0.973, green: 0.980, blue: 0.992)    // #F8FAFD
private let flCardBorder = Color(red: 0.886, green: 0.906, blue: 0.941)// #E2E7F0
private let flGreenBg = Color(red: 0.902, green: 0.957, blue: 0.918)   // #E6F4EA
private let flGreenFg = Color(red: 0.075, green: 0.451, blue: 0.200)   // #137333
private let flGreenDot = Color(red: 0.118, green: 0.557, blue: 0.243)  // #1E8E3E
private let flAmberBg = Color(red: 0.996, green: 0.969, blue: 0.878)   // #FEF7E0
private let flAmberFg = Color(red: 0.690, green: 0.376, blue: 0.000)   // #B06000
private let flDanger = Color(red: 0.702, green: 0.149, blue: 0.118)    // #B3261E

private let sharedLogFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss"
    return df
}()

final class FlowAppModel: ObservableObject {
    @Published var tab = "connection"
    @Published var running = false
    @Published var connected = false {
        didSet {
            discovery?.setLowPower(connected)
        }
    }
    @Published var controlState: FlowControlState = .idle
    @Published var rttMs: Int? = nil
    @Published var perfBadgeText: String? = nil
    @Published var edgeSwitchLocked: Bool = false {
        didSet { engine.edgeSwitchLocked = edgeSwitchLocked }
    }
    @Published var accessibilityTrusted: Bool = AXIsProcessTrusted()
    @Published var peerIP: String = "" {
        didSet {
            let clean = peerIP.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean != peerIP { peerIP = clean; return }
            defaults.set(clean, forKey: "fl.peerIP")
            transport?.updatePeerIP(clean)
        }
    }
    @Published var peerName: String = "" { didSet { defaults.set(peerName, forKey: "fl.peerName") } }
    @Published var pairingCode: String = "" { didSet { defaults.set(pairingCode, forKey: "fl.pairingCode") } }
    @Published var peerEdge: FlowEdge = .right {
        didSet {
            defaults.set(peerEdge.wireName, forKey: "fl.peerEdge")
            engine.peerEdge = peerEdge
            if running && connected {
                transport?.send(.layoutSync(peerEdgeFromSender: peerEdge), repeatCount: 2)
            }
        }
    }
    @Published var switchDelayMs: Int = 0 { didSet { defaults.set(switchDelayMs, forKey: "fl.switchDelay"); engine.switchDelayMs = switchDelayMs } }
    @Published var swapCmdCtrl: Bool = true { didSet { defaults.set(swapCmdCtrl, forKey: "fl.swapCmdCtrl"); engine.swapCmdCtrl = swapCmdCtrl } }
    @Published var invertTrackpadY: Bool = false { didSet { defaults.set(invertTrackpadY, forKey: "fl.invTY"); engine.invertTrackpadY = invertTrackpadY } }
    @Published var invertTrackpadX: Bool = false { didSet { defaults.set(invertTrackpadX, forKey: "fl.invTX"); engine.invertTrackpadX = invertTrackpadX } }
    @Published var invertMouseWheelY: Bool = false { didSet { defaults.set(invertMouseWheelY, forKey: "fl.invMWY"); engine.invertMouseWheelY = invertMouseWheelY } }
    @Published var invertMouseWheelX: Bool = false { didSet { defaults.set(invertMouseWheelX, forKey: "fl.invMWX"); engine.invertMouseWheelX = invertMouseWheelX } }
    @Published var invertRemoteWheelY: Bool = false { didSet { defaults.set(invertRemoteWheelY, forKey: "fl.invRWY"); engine.invertRemoteWheelY = invertRemoteWheelY } }
    @Published var invertRemoteWheelX: Bool = false { didSet { defaults.set(invertRemoteWheelX, forKey: "fl.invRWX"); engine.invertRemoteWheelX = invertRemoteWheelX } }
    @Published var trackpadSpeedY: Double = 1.0 { didSet { defaults.set(trackpadSpeedY, forKey: "fl.spdTY"); engine.trackpadSpeedY = trackpadSpeedY } }
    @Published var mouseWheelSpeed: Double = 1.0 { didSet { defaults.set(mouseWheelSpeed, forKey: "fl.spdMW"); engine.mouseWheelSpeed = mouseWheelSpeed } }
    @Published var remoteWheelSpeed: Double = 1.0 { didSet { defaults.set(remoteWheelSpeed, forKey: "fl.spdRW"); engine.remoteWheelSpeed = remoteWheelSpeed } }
    @Published var pointerSpeed: Double = 1.0 { didSet { defaults.set(pointerSpeed, forKey: "fl.spdPtr"); engine.pointerSpeed = pointerSpeed } }
    @Published var clipboardEnabled: Bool = true { didSet { defaults.set(clipboardEnabled, forKey: "fl.clip"); transport?.clipboardEnabled = clipboardEnabled } }

    // 开机自启、后台常驻、自动启动
    @Published var loginEnabled: Bool = false
    @Published var keepBackground: Bool = true { didSet { defaults.set(keepBackground, forKey: "fl.keepBg") } }
    @Published var autoStartOnLaunch: Bool = false { didSet { defaults.set(autoStartOnLaunch, forKey: "fl.autoStart") } }

    // 热点自动启停 & 静默低占用休眠
    @Published var hotspotAutoEnabled: Bool = false {
        didSet {
            defaults.set(hotspotAutoEnabled, forKey: "fl.hotspotAuto")
            if !hotspotAutoEnabled {
                hotspotTemporaryOverride = false
                stoppedManuallyOnCurrentNetwork = false
            }
            evaluateHotspotState(reason: "热点开关变更")
        }
    }
    @Published var hotspotRules: [HotspotRule] = []
    @Published var hotspotTemporaryOverride: Bool = false
    @Published var hotspotStandby: Bool = false
    @Published var currentNetwork: NetworkSnapshot = .empty
    @Published var hotspotStatusText: String = "已关闭热点自动启停（常驻模式）"

    @Published var discoveredPeers: [FlowPeerInfo] = []
    @Published var localAddresses: [String] = []
    @Published var logs: [String] = []
    @Published var issue: String?

    let localName: String
    private let machineId: String
    private var trackedPeerId: String = ""
    private let defaults = UserDefaults.standard
    private let engine = FlowInputEngine()
    private var transport: FlowTransport?
    private var discovery: FlowDiscovery?
    private var hotspotMonitor: HotspotMonitor?
    private var hotspotAutoStartWork: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lastNetworkIdentityKey: String = ""
    private var stoppedManuallyOnCurrentNetwork = false
    private var sleeping = false
    private var resumeAfterWake = false
    private var initialized = false

    var peerDisplayName: String {
        peerName.isEmpty ? "Windows / 对方电脑" : peerName
    }

    var statusHeadline: String {
        if hotspotStandby { return "静默低占用待机中" }
        if connected { return "已直连 · \(controlState.rawValue)" }
        if running { return "等待对端响应（UDP 24900）" }
        return "未启动"
    }

    var statusShortBadge: String {
        if hotspotStandby { return "静默待机" }
        if connected {
            switch controlState {
            case .controlling: return "控制对方中"
            case .controlled: return "被对方控制"
            case .idle: return "已直连"
            }
        }
        return running ? "等待连接" : "未启动"
    }

    var rttBadgeText: String? {
        guard connected, let ms = rttMs else { return nil }
        return "\(ms) ms"
    }

    var lockButtonText: String {
        edgeSwitchLocked ? "已锁定边缘 (⌃⌥L)" : "锁定当前屏幕 (⌃⌥L)"
    }

    init() {
        let host = ProcessInfo.processInfo.hostName.components(separatedBy: ".")[0]
        localName = host.isEmpty ? "Mac" : host
        if let savedId = defaults.string(forKey: "fl.machineId"), !savedId.isEmpty {
            machineId = savedId
        } else {
            let id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: "fl.machineId")
            machineId = id
        }

        trackedPeerId = defaults.string(forKey: "fl.peerId") ?? ""
        peerName = defaults.string(forKey: "fl.peerName") ?? ""
        peerIP = defaults.string(forKey: "fl.peerIP") ?? ""
        pairingCode = defaults.string(forKey: "fl.pairingCode") ?? ""
        peerEdge = FlowEdge.fromWire(defaults.string(forKey: "fl.peerEdge") ?? "right")
        switchDelayMs = defaults.integer(forKey: "fl.switchDelay")
        swapCmdCtrl = defaults.object(forKey: "fl.swapCmdCtrl") as? Bool ?? true
        invertTrackpadY = defaults.bool(forKey: "fl.invTY")
        invertTrackpadX = defaults.bool(forKey: "fl.invTX")
        invertMouseWheelY = defaults.bool(forKey: "fl.invMWY")
        invertMouseWheelX = defaults.bool(forKey: "fl.invMWX")
        invertRemoteWheelY = defaults.bool(forKey: "fl.invRWY")
        invertRemoteWheelX = defaults.bool(forKey: "fl.invRWX")
        trackpadSpeedY = defaults.object(forKey: "fl.spdTY") as? Double ?? 1.0
        mouseWheelSpeed = defaults.object(forKey: "fl.spdMW") as? Double ?? 1.0
        remoteWheelSpeed = defaults.object(forKey: "fl.spdRW") as? Double ?? 1.0
        pointerSpeed = defaults.object(forKey: "fl.spdPtr") as? Double ?? 1.0
        clipboardEnabled = defaults.object(forKey: "fl.clip") as? Bool ?? true
        keepBackground = defaults.object(forKey: "fl.keepBg") as? Bool ?? true
        autoStartOnLaunch = defaults.bool(forKey: "fl.autoStart")
        if let rawRules = defaults.data(forKey: "fl.hotspotRules"),
           let decoded = try? JSONDecoder().decode([HotspotRule].self, from: rawRules) {
            hotspotRules = decoded
        }
        hotspotAutoEnabled = defaults.bool(forKey: "fl.hotspotAuto")

        engine.peerEdge = peerEdge
        engine.switchDelayMs = switchDelayMs
        engine.swapCmdCtrl = swapCmdCtrl
        engine.invertTrackpadY = invertTrackpadY
        engine.invertTrackpadX = invertTrackpadX
        engine.invertMouseWheelY = invertMouseWheelY
        engine.invertMouseWheelX = invertMouseWheelX
        engine.invertRemoteWheelY = invertRemoteWheelY
        engine.invertRemoteWheelX = invertRemoteWheelX
        engine.trackpadSpeedY = trackpadSpeedY
        engine.mouseWheelSpeed = mouseWheelSpeed
        engine.remoteWheelSpeed = remoteWheelSpeed
        engine.pointerSpeed = pointerSpeed

        engine.onSendPacket = { [weak self] pkt, repeatCount in
            self?.transport?.send(pkt, repeatCount: repeatCount)
        }
        engine.onStateChanged = { [weak self] newState in
            self?.controlState = newState
            self?.transport?.suspendClipboardPolling = (newState != .idle)
        }
        engine.onToggleLockRequested = { [weak self] in
            self?.toggleEdgeSwitchLock()
        }
        engine.onLog = { [weak self] msg in
            self?.appendLog(msg)
        }

        initialized = true
        syncLogin()
        observeSystemPowerEvents()
        refreshAddresses()
        startDiscoveryIfAllowed()

        let monitor = HotspotMonitor { [weak self] snap in
            self?.applyNetworkSnapshot(snap)
        }
        hotspotMonitor = monitor
        monitor.start()

        appendLog("LinkDesk 对等双工引擎就绪（无主从、双向切换）")
        if autoStartOnLaunch && !hotspotAutoEnabled && !peerIP.isEmpty && AXIsProcessTrusted() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self, !self.running, !self.hotspotStandby, !self.sleeping else { return }
                self.startInternal(automatic: true)
            }
        }
    }

    func refreshAccessibility() {
        accessibilityTrusted = AXIsProcessTrusted()
    }

    private func observeSystemPowerEvents() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleSleep(reason: "系统休眠")
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleSleep(reason: "屏幕熄屏")
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(reason: "系统唤醒")
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(reason: "屏幕唤醒")
        })
    }

    private func handleSleep(reason: String) {
        guard !sleeping else { return }
        sleeping = true
        hotspotAutoStartWork?.cancel(); hotspotAutoStartWork = nil
        resumeAfterWake = running
        if running {
            stopInternal(bySystemStandby: true)
            appendLog("\(reason)：已静默暂停直连与捕获，进入零占用休眠")
        }
        stopDiscovery()
    }

    private func handleWake(reason: String) {
        guard sleeping else { return }
        sleeping = false
        let shouldRestore = resumeAfterWake
        resumeAfterWake = false
        hotspotMonitor?.refreshNow()
        if !hotspotStandby {
            startDiscoveryIfAllowed()
            if shouldRestore && !running && !peerIP.isEmpty && AXIsProcessTrusted() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self = self, !self.sleeping, !self.hotspotStandby, !self.running else { return }
                    self.startInternal(automatic: true)
                    self.appendLog("\(reason)：已自动恢复双向直连")
                }
            }
        }
    }

    func syncLogin() {
        loginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    func setLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            syncLogin()
            if value && !loginEnabled {
                issue = "请在系统设置的「登录项与扩展」中批准 LinkDesk。"
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            syncLogin()
            issue = "自启动设置未生效：\(error.localizedDescription)。请确认 LinkDesk 位于「应用程序」目录。"
        }
    }

    private func startDiscoveryIfAllowed() {
        guard !hotspotStandby, !sleeping else { return }
        if discovery == nil {
            let disc = FlowDiscovery(ownId: machineId, ownName: localName) { [weak self] peer in
                self?.observePeer(peer)
            }
            disc.setLowPower(connected)
            discovery = disc
            disc.start()
        }
    }

    private func stopDiscovery() {
        discovery?.stop()
        discovery = nil
    }

    func refreshAddresses() {
        localAddresses = FlowDiscovery.localIPv4Addresses()
        accessibilityTrusted = AXIsProcessTrusted()
        discovery?.refreshNow()
    }

    private func observePeer(_ peer: FlowPeerInfo) {
        // Prune stale offline peers (>25s) to prevent stale UI clutter
        let now = Date().timeIntervalSince1970
        discoveredPeers.removeAll { now - $0.lastSeen > 25 && $0.id != peer.id }

        if let idx = discoveredPeers.firstIndex(where: { $0.id == peer.id }) {
            discoveredPeers[idx] = peer
        } else {
            discoveredPeers.append(peer)
        }

        // Smart IP tracking across hotspot/network transitions
        let isTracked = !trackedPeerId.isEmpty && trackedPeerId == peer.id
        if peerIP.isEmpty || (isTracked && peerIP != peer.address) {
            let changed = peerIP != peer.address
            trackedPeerId = peer.id
            defaults.set(peer.id, forKey: "fl.peerId")
            peerName = peer.name
            peerIP = peer.address
            if changed {
                appendLog("已自动追踪对端设备地址：\(peer.name)（\(peer.address)）")
            }
        }

        if hotspotAutoEnabled && !hotspotStandby && !running && !sleeping && !stoppedManuallyOnCurrentNetwork && !peerIP.isEmpty && AXIsProcessTrusted() {
            scheduleHotspotAutoStart()
        }
    }

    func selectPeer(_ peer: FlowPeerInfo) {
        trackedPeerId = peer.id
        defaults.set(peer.id, forKey: "fl.peerId")
        peerName = peer.name
        peerIP = peer.address
        appendLog("已选择对端设备：\(peer.name)（\(peer.address)）")
    }

    // MARK: - Hotspot Auto-Start & Low-Power Standby
    func refreshHotspotSnapshot() {
        hotspotMonitor?.refreshNow()
    }

    func addCurrentHotspotRule() {
        let latest = HotspotMonitor.captureSnapshot()
        if latest.hasUsableNetwork { currentNetwork = latest }
        guard let candidate = HotspotPolicy.makeRule(from: currentNetwork) else {
            issue = "当前尚未检测到有效的局域网或热点。请先连上目标热点后再点击添加。"
            return
        }
        if HotspotPolicy.isDuplicateRule(candidate, in: hotspotRules) {
            issue = "该热点规则已存在（\(candidate.label)）。"
            return
        }
        hotspotRules.append(candidate)
        persistHotspotRules()
        appendLog("已添加热点规则：\(candidate.label)")
        evaluateHotspotState(reason: "新增热点规则")
    }

    func removeHotspotRule(_ id: String) {
        hotspotRules.removeAll { $0.id == id }
        persistHotspotRules()
        evaluateHotspotState(reason: "移除热点规则")
    }

    func toggleHotspotRuleLooseMatch(_ id: String) {
        guard let idx = hotspotRules.firstIndex(where: { $0.id == id }) else { return }
        hotspotRules[idx].matchBySubnetOnly.toggle()
        persistHotspotRules()
        evaluateHotspotState(reason: "切换热点匹配模式")
    }

    func enableHotspotTemporaryOverride() {
        hotspotTemporaryOverride = true
        stoppedManuallyOnCurrentNetwork = false
        appendLog("已临时开启直连（切换网络后自动恢复热点策略）")
        evaluateHotspotState(reason: "临时开启")
        if !running && !peerIP.isEmpty {
            startInternal(automatic: false)
        }
    }

    private func persistHotspotRules() {
        if let data = try? JSONEncoder().encode(hotspotRules) {
            defaults.set(data, forKey: "fl.hotspotRules")
        }
    }

    private func applyNetworkSnapshot(_ snap: NetworkSnapshot) {
        let oldKey = lastNetworkIdentityKey
        let newKey = snap.networkIdentityKey
        currentNetwork = snap
        localAddresses = FlowDiscovery.localIPv4Addresses()
        if !oldKey.isEmpty && oldKey != newKey {
            if hotspotTemporaryOverride {
                hotspotTemporaryOverride = false
                appendLog("网络已切换，自动清除「临时开启」恢复热点策略")
            }
            stoppedManuallyOnCurrentNetwork = false
        }
        lastNetworkIdentityKey = newKey
        evaluateHotspotState(reason: oldKey != newKey ? "网络切换" : "状态刷新")
    }

    private func scheduleHotspotAutoStart() {
        hotspotAutoStartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.hotspotAutoEnabled, !self.hotspotStandby, !self.sleeping,
                  !self.stoppedManuallyOnCurrentNetwork, !self.running, !self.peerIP.isEmpty else { return }
            self.startInternal(automatic: true)
        }
        hotspotAutoStartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func evaluateHotspotState(reason: String) {
        guard initialized else { return }
        let eval = HotspotPolicy.evaluate(
            enabled: hotspotAutoEnabled,
            rules: hotspotRules,
            temporaryOverride: hotspotTemporaryOverride,
            snapshot: currentNetwork
        )
        switch eval {
        case .disabled:
            hotspotStatusText = "已关闭热点自动启停（常驻模式）"
            if hotspotStandby {
                hotspotStandby = false
                startDiscoveryIfAllowed()
            }
        case .overrideActive:
            hotspotStatusText = "临时开启中（下次切换网络后恢复热点限制）"
            if hotspotStandby {
                hotspotStandby = false
                startDiscoveryIfAllowed()
            }
        case .standby(let standReason):
            hotspotStatusText = standReason
            hotspotAutoStartWork?.cancel(); hotspotAutoStartWork = nil
            if !hotspotStandby {
                hotspotStandby = true
                appendLog("进入静默低占用待机：\(standReason)")
            }
            stopDiscovery()
            if running {
                stopInternal(bySystemStandby: true)
            }
        case .matched(let rule):
            hotspotStatusText = "已命中热点：\(rule.label)"
            if hotspotStandby {
                hotspotStandby = false
                appendLog("检测到目标热点（\(rule.label)），退出静默待机")
                startDiscoveryIfAllowed()
            }
            if !running && !sleeping && !stoppedManuallyOnCurrentNetwork && !peerIP.isEmpty && AXIsProcessTrusted() {
                scheduleHotspotAutoStart()
            }
        }
    }

    // MARK: - Start / Stop
    func toggle() {
        if running { stop() } else { start() }
    }

    func start() {
        startInternal(automatic: false)
    }

    private func startInternal(automatic: Bool) {
        hotspotAutoStartWork?.cancel(); hotspotAutoStartWork = nil
        guard !running else { return }
        if !automatic {
            stoppedManuallyOnCurrentNetwork = false
            if hotspotStandby {
                hotspotTemporaryOverride = true
                hotspotStandby = false
                startDiscoveryIfAllowed()
            }
        }
        let trusted = AXIsProcessTrusted()
        accessibilityTrusted = trusted
        guard trusted else {
            if !automatic {
                issue = "请在「系统设置 → 隐私与安全 → 辅助功能」中允许 LinkDesk，然后重试。"
            }
            return
        }
        let ip = peerIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else {
            if !automatic { issue = "请先从局域网列表选择一台设备，或手动输入对方 IP 地址。" }
            return
        }
        guard pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).count >= 4 else {
            if !automatic { issue = "请设置至少 4 位的共享配对码（两端填写相同配对码即可加密直连）。" }
            return
        }

        let tx = FlowTransport(secret: pairingCode)
        tx.clipboardEnabled = clipboardEnabled
        tx.onLog = { [weak self] msg in self?.appendLog(msg) }
        tx.onPeerIPChanged = { [weak self] newIp in
            guard let self = self else { return }
            if self.peerIP != newIp { self.peerIP = newIp }
        }
        tx.onRttMs = { [weak self] ms in
            DispatchQueue.main.async {
                self?.rttMs = Int(ms.rounded())
            }
        }
        tx.onMaxRxGapMs = { [weak self] gapMs in
            guard let self = self else { return }
            let injMs = self.engine.consumeMaxInjectMs()
            DispatchQueue.main.async {
                self.perfBadgeText = String(format: "抖动 %.0fms · 注入 %.1fms", gapMs, injMs)
            }
        }
        tx.onConnectionState = { [weak self] alive in
            guard let self = self else { return }
            self.connected = alive
            self.engine.peerConnected = alive
            if !alive {
                self.rttMs = nil
                self.perfBadgeText = nil
                self.engine.handleConnectionLost()
            } else {
                self.transport?.send(.layoutSync(peerEdgeFromSender: self.peerEdge), repeatCount: 2)
            }
        }
        tx.onPacket = { [weak self] pkt in
            guard let self = self else { return }
            if case .layoutSync(let remoteEdgeToMe) = pkt {
                let desiredLocal = remoteEdgeToMe.opposite
                DispatchQueue.main.async {
                    if self.peerEdge != desiredLocal {
                        self.peerEdge = desiredLocal
                        self.appendLog("已自动同步屏幕位置：对方在本机\(desiredLocal.displayName)")
                    }
                }
                return
            }
            self.engine.handleRemotePacket(pkt)
        }

        guard engine.start() else {
            if !automatic { issue = "无法创建事件捕获通道，请确认已在系统设置中授予 LinkDesk 辅助功能权限。" }
            return
        }

        transport = tx
        tx.start(peerIP: ip, secret: pairingCode)
        running = true
        appendLog(automatic ? "热点/唤醒自动启动双向直连" : "已启动双向直连：任意一端鼠标滑向边缘即可 低延迟接管")
    }

    func stop() {
        stopInternal(bySystemStandby: false)
    }

    private func stopInternal(bySystemStandby: Bool) {
        hotspotAutoStartWork?.cancel(); hotspotAutoStartWork = nil
        if !bySystemStandby && hotspotAutoEnabled && !hotspotStandby {
            stoppedManuallyOnCurrentNetwork = true
        }
        engine.stop()
        transport?.stop()
        transport = nil
        running = false
        connected = false
        rttMs = nil
        perfBadgeText = nil
        controlState = .idle
        if !bySystemStandby {
            appendLog("已停止 LinkDesk")
        }
    }

    func toggleEdgeSwitchLock() {
        edgeSwitchLocked.toggle()
        appendLog(edgeSwitchLocked ? "已锁定当前屏幕边缘（按 ⌃⌥L 解锁）" : "已解锁屏幕边缘切换")
    }

    func toggleControlViaHotkey() {
        engine.toggleControlViaHotkey()
    }

    func appendLog(_ msg: String) {
        logs.append("\(sharedLogFormatter.string(from: Date()))  \(msg)")
        if logs.count > 150 { logs.removeFirst(logs.count - 150) }
    }

    func shutdown() {
        stopInternal(bySystemStandby: true)
        stopDiscovery()
        hotspotMonitor?.stop()
        for o in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        workspaceObservers.removeAll()
    }
}

final class FlowAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    static weak var sharedModel: FlowAppModel?
    weak var mainWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []
    private let statusMenuItem = NSMenuItem(title: "状态：未启动", action: nil, keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "启动直连", action: #selector(toggleConn), keyEquivalent: "")
    private let lockMenuItem = NSMenuItem(title: "锁定当前屏幕 (⌃⌥L)", action: #selector(toggleLock), keyEquivalent: "")
    private let switchMenuItem = NSMenuItem(title: "立即切换控制 (⌃⌥\\)", action: #selector(hotkeySwitch), keyEquivalent: "")
    private let overrideMenuItem = NSMenuItem(title: "临时开启直连", action: #selector(tempOverride), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let existing = others.first {
                existing.activate(options: [.activateIgnoringOtherApps])
                NSApp.terminate(nil)
                return
            }
        }
        if let url = Bundle.main.url(forResource: "LinkDesk", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        let openItem = NSMenuItem(title: "打开 LinkDesk", action: #selector(showWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)
        lockMenuItem.target = self
        menu.addItem(lockMenuItem)
        switchMenuItem.target = self
        menu.addItem(switchMenuItem)
        overrideMenuItem.target = self
        menu.addItem(overrideMenuItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 LinkDesk", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem?.menu = menu

        if let m = Self.sharedModel {
            Publishers.CombineLatest3(m.$connected, m.$running, m.$hotspotStandby)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] connected, running, standby in
                    self?.updateIcon(connected: connected, running: running, standby: standby)
                }
                .store(in: &cancellables)
            updateIcon(connected: m.connected, running: m.running, standby: m.hotspotStandby)
        }
    }

    private func updateIcon(connected: Bool, running: Bool, standby: Bool) {
        guard let btn = statusItem?.button else { return }
        let symbol = standby ? "moon.zzz.fill" : (connected ? "arrow.left.arrow.right.circle.fill" : (running ? "dot.radiowaves.left.and.right" : "arrow.left.arrow.right.circle"))
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "LinkDesk")
        btn.appearsDisabled = standby || !running
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let m = Self.sharedModel else { return }
        if let rtt = m.rttBadgeText {
            statusMenuItem.title = "状态：\(m.statusHeadline) · \(rtt)"
        } else {
            statusMenuItem.title = "状态：\(m.statusHeadline)"
        }
        toggleMenuItem.title = m.running ? "停止直连" : "启动直连"
        lockMenuItem.title = m.edgeSwitchLocked ? "解锁边缘切换 (⌃⌥L)" : "锁定当前屏幕 (⌃⌥L)"
        lockMenuItem.isHidden = !m.running
        switchMenuItem.isHidden = !m.connected
        overrideMenuItem.isHidden = !m.hotspotStandby
    }

    @objc func showWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        Self.sharedModel?.refreshAccessibility()
        if let w = mainWindow ?? NSApp.windows.first(where: { $0.title == "LinkDesk" }) {
            w.makeKeyAndOrderFront(nil)
            w.orderFrontRegardless()
        }
    }

    @objc func toggleConn() { Self.sharedModel?.toggle() }
    @objc func toggleLock() { Self.sharedModel?.toggleEdgeSwitchLock() }
    @objc func hotkeySwitch() { Self.sharedModel?.toggleControlViaHotkey() }
    @objc func tempOverride() { Self.sharedModel?.enableHotspotTemporaryOverride() }
    @objc func quitApp() { NSApp.terminate(nil) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return mainWindow == nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if Self.sharedModel?.keepBackground == true {
            mainWindow = sender
            sender.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
            return false
        }
        NSApp.terminate(nil)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { Self.sharedModel?.shutdown() }
}

private struct FlowWindowHook: NSViewRepresentable {
    let delegate: FlowAppDelegate
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            if let w = v.window {
                w.delegate = delegate
                w.isRestorable = false
                w.titlebarAppearsTransparent = true
                delegate.mainWindow = w
            }
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@main
struct LinkDeskApp: App {
    @NSApplicationDelegateAdaptor(FlowAppDelegate.self) var delegate
    @StateObject private var model: FlowAppModel

    init() {
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        let m = FlowAppModel()
        _model = StateObject(wrappedValue: m)
        FlowAppDelegate.sharedModel = m
    }

    var body: some Scene {
        Window("LinkDesk", id: "main") {
            FlowRootView(model: model)
                .background(FlowWindowHook(delegate: delegate))
                .alert("需要处理", isPresented: Binding(get: { model.issue != nil }, set: { if !$0 { model.issue = nil } })) {
                    if model.issue?.contains("辅助功能") == true {
                        Button("打开系统设置") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                            model.issue = nil
                        }
                    }
                    Button("知道了") { model.issue = nil }
                } message: { Text(model.issue ?? "") }
        }
        .defaultSize(width: 960, height: 700)
        .windowResizability(.contentSize)
    }
}

private struct MaterialCard<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            content
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(flCardBorder, lineWidth: 1))
        .shadow(color: Color(red: 0.1, green: 0.2, blue: 0.35).opacity(0.05), radius: 14, x: 0, y: 3)
    }
}

struct FlowRootView: View {
    @ObservedObject var model: FlowAppModel

    private var statusDotColor: Color {
        if model.hotspotStandby { return flBlue }
        if model.connected { return flGreenDot }
        if model.running { return .orange }
        return Color.gray.opacity(0.6)
    }

    private var statusPillBg: Color {
        if model.hotspotStandby { return flBlueTint }
        if model.connected { return flGreenBg }
        if model.running { return flAmberBg }
        return Color.black.opacity(0.05)
    }

    private var statusPillFg: Color {
        if model.hotspotStandby { return flBlue }
        if model.connected { return flGreenFg }
        if model.running { return flAmberFg }
        return flSubtle
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left Google Material 3 Navigation Rail
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(flBlue)
                            .frame(width: 36, height: 36)
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("LinkDesk").font(.system(size: 19, weight: .bold)).foregroundStyle(flNavInk)
                        Text("原生双向键鼠引擎").font(.system(size: 11)).foregroundStyle(flSubtle)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 26)

                VStack(spacing: 4) {
                    nav("connection", "双向连接", "arrow.left.arrow.right")
                    nav("settings", "自启与热点", "bolt.horizontal.circle")
                    nav("input", "键鼠与剪贴板", "keyboard")
                    nav("logs", "运行日志", "text.alignleft")
                }

                Spacer()

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Circle().fill(statusDotColor).frame(width: 8, height: 8)
                        Text(model.statusShortBadge)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(statusPillFg)
                        Spacer()
                        if let rtt = model.rttBadgeText {
                            Text(rtt)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(flBlue)
                        }
                    }
                    Text("AES-256-GCM · UDP 24900")
                        .font(.system(size: 10.5))
                        .foregroundStyle(flSubtle.opacity(0.85))
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(flCardBorder, lineWidth: 1))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 22)
            .frame(width: 224)
            .frame(maxHeight: .infinity)
            .background(flSidebar)
            .overlay(alignment: .trailing) {
                Rectangle().fill(flCardBorder).frame(width: 1)
            }

            // Right Airy Content Canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if model.tab == "connection" { connectionTab }
                    else if model.tab == "settings" { settingsTab }
                    else if model.tab == "input" { inputTab }
                    else { logsTab }
                }
                .padding(28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 960, height: 700)
        .background(flCanvas)
        .foregroundStyle(flInk)
    }

    private func nav(_ id: String, _ title: String, _ icon: String) -> some View {
        let active = (model.tab == id)
        return Button { model.tab = id } label: {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: active ? .semibold : .regular))
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 14, weight: active ? .semibold : .medium))
                Spacer()
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 11)
            .background(active ? flNavActive : .clear, in: Capsule())
            .foregroundStyle(active ? flNavInk : flSubtle)
        }.buttonStyle(.plain)
    }

    @ViewBuilder var connectionTab: some View {
        // Hero Header
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text("双向无缝直连").font(.system(size: 25, weight: .bold))
                    HStack(spacing: 6) {
                        Circle().fill(statusDotColor).frame(width: 7, height: 7)
                        Text(model.statusHeadline).font(.system(size: 12, weight: .semibold)).foregroundStyle(statusPillFg)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4)
                    .background(statusPillBg, in: Capsule())
                    if let rtt = model.rttBadgeText {
                        Text("RTT \(rtt)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(flBlue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(flBlueTint, in: Capsule())
                    }
                    if let perf = model.perfBadgeText {
                        Text(perf)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(flSubtle)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(flCanvas, in: Capsule())
                    }
                }
                Text("无主从限制 · 拿 Mac 或 Windows 任意键鼠，滑向边缘即可 低延迟接管对方。")
                    .font(.system(size: 13))
                    .foregroundStyle(flSubtle)
            }
            Spacer()
            Button {
                model.toggle()
            } label: {
                Text(model.running ? "停止直连" : "启动直连")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 11)
                    .background(model.running ? flDanger : flBlue, in: Capsule())
            }
            .buttonStyle(.plain)
        }

        if !model.accessibilityTrusted {
            HStack(spacing: 12) {
                Image(systemName: "hand.raised.fill").font(.title3).foregroundStyle(flAmberFg)
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要辅助功能权限才能捕获与注入键鼠").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(flAmberFg)
                    Text("授权一次即可，后续构建沿用签名不再反复弹窗。").font(.system(size: 12)).foregroundStyle(flSubtle)
                }
                Spacer()
                Button("打开设置") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }.buttonStyle(.borderedProminent).tint(flBlue)
                Button("刷新") { model.refreshAccessibility() }.buttonStyle(.bordered)
            }
            .padding(16)
            .background(flAmberBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }

        if model.hotspotStandby {
            HStack(spacing: 12) {
                Image(systemName: "moon.zzz.fill").font(.title3).foregroundStyle(flBlue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("静默低占用待机中").font(.system(size: 14, weight: .semibold)).foregroundStyle(flBlue)
                    Text(model.hotspotStatusText).font(.system(size: 12)).foregroundStyle(flSubtle)
                }
                Spacer()
                Button("临时开启一次") { model.enableHotspotTemporaryOverride() }
                    .buttonStyle(.borderedProminent).tint(flBlue)
            }
            .padding(16)
            .background(flBlueTint, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(flBlue.opacity(0.22), lineWidth: 1))
        }

        // Interactive Dual-Screen Spatial Topology Card
        MaterialCard {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("屏幕空间布局").font(.system(size: 15.5, weight: .semibold))
                    Text("鼠标滑向本机\(model.peerEdge.displayName)边缘，即无缝进入\(model.peerDisplayName)")
                        .font(.system(size: 12.5)).foregroundStyle(flSubtle)
                }
                Spacer()
                Text("点击方向自动同步两端")
                    .font(.system(size: 11.5)).foregroundStyle(flSubtle)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(flCanvas, in: Capsule())
            }

            VStack(spacing: 10) {
                topologySlot(edge: .top, title: "▲ 上方", subtitle: nil, width: 170, height: 44)
                HStack(spacing: 14) {
                    topologySlot(edge: .left, title: "◀ 左侧", subtitle: model.peerDisplayName, width: 150, height: 84)
                    // Center: This Mac
                    VStack(spacing: 3) {
                        Text("这台 Mac").font(.system(size: 11.5)).foregroundStyle(flNavActive)
                        Text(model.localName).font(.system(size: 14.5, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                        Text("本机参考中心").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.75))
                    }
                    .frame(width: 196, height: 88)
                    .background(flBlue, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: flBlue.opacity(0.22), radius: 10, x: 0, y: 4)
                    topologySlot(edge: .right, title: "右侧 ▶", subtitle: model.peerDisplayName, width: 150, height: 84)
                }
                topologySlot(edge: .bottom, title: "▼ 下方", subtitle: nil, width: 170, height: 44)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("边缘防误触延迟").font(.system(size: 13, weight: .medium))
                    Text("防止鼠标划过屏幕边角时误切到另一台电脑").font(.system(size: 11.5)).foregroundStyle(flSubtle)
                }
                Spacer()
                Picker("边缘延迟", selection: $model.switchDelayMs) {
                    Text("0ms（立即丝滑切换）").tag(0)
                    Text("边缘停留 150ms").tag(150)
                    Text("边缘停留 300ms").tag(300)
                    Text("边缘停留 500ms").tag(500)
                }.labelsHidden().frame(width: 175)
            }
            .padding(12)
            .background(flCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(spacing: 10) {
                Button {
                    model.toggleEdgeSwitchLock()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: model.edgeSwitchLocked ? "lock.fill" : "lock.open")
                            .font(.system(size: 12))
                        Text(model.lockButtonText)
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(model.edgeSwitchLocked ? flAmberFg : flInk)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(model.edgeSwitchLocked ? flAmberBg : flCanvas, in: Capsule())
                    .overlay(Capsule().stroke(model.edgeSwitchLocked ? flAmberFg.opacity(0.35) : flCardBorder, lineWidth: 1))
                }.buttonStyle(.plain)

                Button {
                    model.toggleControlViaHotkey()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 12))
                        Text("立即切换控制 (⌃⌥\\)")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(model.connected ? flBlue : flSubtle)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(model.connected ? flBlueTint : flCanvas, in: Capsule())
                    .overlay(Capsule().stroke(model.connected ? flBlue.opacity(0.3) : flCardBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!model.connected)
                Spacer()
            }
        }

        // Peer & Pairing Card
        MaterialCard {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("对端设备与加密配对").font(.system(size: 15.5, weight: .semibold))
                    Text("本机局域网地址：\(model.localAddresses.isEmpty ? "未检测到" : model.localAddresses.joined(separator: " / "))")
                        .font(.system(size: 12)).foregroundStyle(flSubtle).textSelection(.enabled)
                }
                Spacer()
                Button("刷新局域网") { model.refreshAddresses() }
                    .buttonStyle(.bordered).controlSize(.regular)
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("对方 IP 地址").font(.system(size: 12)).foregroundStyle(flSubtle)
                    TextField("例如 192.168.137.1", text: $model.peerIP)
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.running)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("共享配对码（两端一致）").font(.system(size: 12)).foregroundStyle(flSubtle)
                    TextField("两端相同", text: $model.pairingCode)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 175)
                        .disabled(model.running)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("局域网自动发现的设备").font(.system(size: 12)).foregroundStyle(flSubtle)
                if model.discoveredPeers.isEmpty {
                    Text("正在监听同一局域网/热点中的 LinkDesk 设备…")
                        .font(.system(size: 12.5)).foregroundStyle(flSubtle.opacity(0.8))
                } else {
                    HStack(spacing: 10) {
                        ForEach(model.discoveredPeers) { peer in
                            Button {
                                model.selectPeer(peer)
                            } label: {
                                HStack(spacing: 7) {
                                    Text(peer.platform)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(flBlue)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(flBlueTint, in: RoundedRectangle(cornerRadius: 6))
                                    Text("\(peer.name) · \(peer.address)")
                                        .font(.system(size: 12.5))
                                }
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Color.white, in: Capsule())
                                .overlay(Capsule().stroke(flCardBorder, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(model.running)
                        }
                    }
                }
            }
        }
    }

    private func topologySlot(edge: FlowEdge, title: String, subtitle: String?, width: CGFloat, height: CGFloat) -> some View {
        let selected = (model.peerEdge == edge)
        return Button {
            model.peerEdge = edge
        } label: {
            VStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? flBlue : flSubtle)
                if let sub = subtitle {
                    Text(sub)
                        .font(.system(size: 11))
                        .foregroundStyle(selected ? flBlue.opacity(0.85) : flSubtle.opacity(0.75))
                        .lineLimit(1)
                }
            }
            .frame(width: width, height: height)
            .background(selected ? flBlueTint : flCanvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(selected ? flBlue : flCardBorder, lineWidth: selected ? 2 : 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder var settingsTab: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("自启与热点自动化").font(.system(size: 25, weight: .bold))
            Text("参考 LinkDesk 零占用待机策略：未连目标热点或锁屏休眠时彻底停止捕获与广播，不产生任何垃圾。")
                .font(.system(size: 13)).foregroundStyle(flSubtle)
        }

        MaterialCard {
            Text("开机自启与静默休眠").font(.system(size: 15.5, weight: .semibold))
            settingToggle("登录 Mac 后自动启动 LinkDesk", subtitle: "开机自动驻留后台菜单栏，无需手动打开", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
            Divider()
            settingToggle("启动软件后自动开始直连", subtitle: "非热点策略模式下，启动后 1.5 秒自动恢复连接", isOn: $model.autoStartOnLaunch)
            Divider()
            settingToggle("关闭窗口后留在菜单栏后台运行", subtitle: "系统休眠或熄屏时自动暂停直连与捕获，唤醒后自动恢复", isOn: $model.keepBackground)
        }

        MaterialCard {
            HStack {
                Text("热点自动启停（连上即开 · 离开零占用）").font(.system(size: 15.5, weight: .semibold))
                Spacer()
                if model.hotspotStandby {
                    Text("静默待机中").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(flBlue)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(flBlueTint, in: Capsule())
                }
            }
            settingToggle("仅在指定热点自动开启直连", subtitle: "连上热点自动追踪 Windows 新 IP 并开启双向操控，离开立即静默待机", isOn: $model.hotspotAutoEnabled)

            VStack(alignment: .leading, spacing: 4) {
                Text("当前网络：\(model.currentNetwork.summaryText)").font(.system(size: 12)).foregroundStyle(flSubtle).textSelection(.enabled)
                Text("策略状态：\(model.hotspotStatusText)").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(flBlue)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(flCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack(spacing: 10) {
                Button { model.addCurrentHotspotRule() } label: {
                    Text("＋ 一键添加当前热点")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(flBlue, in: Capsule())
                }.buttonStyle(.plain)
                Button("刷新检测") { model.refreshHotspotSnapshot() }.buttonStyle(.bordered)
                if model.hotspotStandby {
                    Button("临时开启一次") { model.enableHotspotTemporaryOverride() }.buttonStyle(.bordered)
                }
            }

            if model.hotspotRules.isEmpty {
                Text("暂未添加热点规则。连上目标热点或移动热点后点击上方按钮即可绑定。")
                    .font(.system(size: 12)).foregroundStyle(flSubtle.opacity(0.8))
            } else {
                ForEach(model.hotspotRules) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.label).font(.system(size: 13, weight: .semibold))
                            Text(rule.matchBySubnetOnly ? "宽松 · 忽略 MAC 变化" : "严格 · 校验网关 MAC")
                                .font(.system(size: 11.5)).foregroundStyle(flSubtle)
                        }
                        Spacer()
                        Button(rule.matchBySubnetOnly ? "改用严格 MAC" : "忽略 MAC") {
                            model.toggleHotspotRuleLooseMatch(rule.id)
                        }.buttonStyle(.bordered).controlSize(.small)
                        Button("删除") {
                            model.removeHotspotRule(rule.id)
                        }.buttonStyle(.borderless).foregroundStyle(flDanger)
                    }
                    .padding(12)
                    .background(flCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(flCardBorder, lineWidth: 1))
                }
            }
        }
    }

    @ViewBuilder var inputTab: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("键鼠手感与剪贴板").font(.system(size: 25, weight: .bold))
            Text("鼠标移动目标发送频率为 250 Hz，支持鼠标滚轮与触控板各自独立调节滚动方向与速度。")
                .font(.system(size: 13)).foregroundStyle(flSubtle)
        }

        MaterialCard {
            Text("按键、指针与剪贴板").font(.system(size: 15.5, weight: .semibold))
            settingToggle("跨系统自动交换 Command ⌘ 与 Ctrl ⌃", subtitle: "在 Windows 上按 ⌘C / ⌘V 自动映射为 Ctrl+C / V", isOn: $model.swapCmdCtrl)
            Divider()
            settingToggle("启用独立 TCP 剪贴板同步（端口 24902）", subtitle: "剪贴板走独立加密通道，绝不阻塞 UDP 实时鼠标流", isOn: $model.clipboardEnabled)
            Divider()
            speedSlider("远程指针灵敏度", value: $model.pointerSpeed, range: 0.4...2.5)
        }

        MaterialCard {
            Text("Windows 鼠标在 Mac 上的滚轮方向（接收端）").font(.system(size: 15.5, weight: .semibold))
            settingToggle("反转 Windows 鼠标在 Mac 上的纵向滚轮", subtitle: "Windows 鼠标移到 Mac 上上下滚动反了时，打开此开关即可", isOn: $model.invertRemoteWheelY)
            Divider()
            settingToggle("反转 Windows 鼠标在 Mac 上的横向滚轮", subtitle: "反转 Windows 鼠标发往 Mac 的左右滚动方向", isOn: $model.invertRemoteWheelX)
            Divider()
            speedSlider("Windows 鼠标在 Mac 上的滚轮速度", value: $model.remoteWheelSpeed, range: 0.5...3.0)
        }

        MaterialCard {
            Text("Mac 触控板与外接鼠标发往 Windows（发送端）").font(.system(size: 15.5, weight: .semibold))
            settingToggle("反转 Mac 触控板纵向滚动", subtitle: "触控板双指上下滑动发往 Windows 时反转方向", isOn: $model.invertTrackpadY)
            Divider()
            settingToggle("反转 Mac 触控板横向滚动", subtitle: "触控板双指左右滑动发往 Windows 时反转方向", isOn: $model.invertTrackpadX)
            Divider()
            speedSlider("Mac 触控板滚动灵敏度", value: $model.trackpadSpeedY, range: 0.2...3.0)
            Divider()
            settingToggle("反转 Mac 外接鼠标滚轮纵向滚动", subtitle: "Mac 连接的外接鼠标移到 Windows 时反转上下滚轮", isOn: $model.invertMouseWheelY)
            Divider()
            settingToggle("反转 Mac 外接鼠标滚轮横向滚动", subtitle: "Mac 连接的外接鼠标移到 Windows 时反转左右滚轮", isOn: $model.invertMouseWheelX)
            Divider()
            speedSlider("Mac 外接鼠标滚轮灵敏度", value: $model.mouseWheelSpeed, range: 0.5...3.0)
        }
    }

    private func speedSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 13.5, weight: .medium))
                Spacer()
                Text(String(format: "%.1f×", value.wrappedValue))
                    .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(flBlue)
                    .padding(.horizontal, 9).padding(.vertical, 2)
                    .background(flBlueTint, in: Capsule())
            }
            Slider(value: value, in: range, step: 0.1).tint(flBlue)
        }
    }

    @ViewBuilder var logsTab: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("运行日志").font(.system(size: 25, weight: .bold))
                Text("仅保留最近 150 条内存日志，不向硬盘写入垃圾日志文件").font(.system(size: 13)).foregroundStyle(flSubtle)
            }
            Spacer()
            Button("清空日志") { model.logs.removeAll() }.buttonStyle(.bordered)
        }
        MaterialCard {
            Text(model.logs.isEmpty ? "暂无运行日志" : model.logs.joined(separator: "\n"))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(flSubtle)
                .frame(maxWidth: .infinity, minHeight: 450, alignment: .topLeading)
                .textSelection(.enabled)
        }
    }

    private func settingToggle(_ title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13.5, weight: .medium))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(flSubtle)
            }
        }
        .toggleStyle(.switch)
        .tint(flBlue)
    }
}

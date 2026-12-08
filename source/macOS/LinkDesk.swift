import SwiftUI
import AppKit
import Combine
import ServiceManagement
import ApplicationServices
import Darwin
import Network
import CryptoKit

let ink = Color(red: 0.14, green: 0.17, blue: 0.23)
let accent = Color(red: 0.30, green: 0.32, blue: 0.83)
let paper = Color(red: 0.96, green: 0.96, blue: 0.94)

final class CoreChannel {
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var stopped = false
    private let socketPath: String
    init(path: String? = nil) { socketPath = path ?? FileManager.default.temporaryDirectory.appendingPathComponent("deskflow-core").path }
    func connect(onMessage: @escaping (String) -> Void, onClosed: @escaping () -> Void = {}) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let path = self.socketPath
            var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8) + [0]
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

            for sessionAttempt in 0..<4 {
                if sessionAttempt > 0 {
                    usleep(400_000)
                }
                var descriptor: Int32 = -1
                let maxTries = sessionAttempt == 0 ? 32 : 4
                for _ in 0..<maxTries {
                    self.lock.lock(); let cancelled = self.stopped; self.lock.unlock(); if cancelled { return }
                    let candidate = socket(AF_UNIX, SOCK_STREAM, 0); guard candidate >= 0 else { return }
                    let result = withUnsafePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(candidate, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
                    }
                    if result == 0 { descriptor = candidate; break }
                    Darwin.close(candidate); usleep(250_000)
                }
                guard descriptor >= 0 else {
                    self.lock.lock(); let report = !self.stopped; self.lock.unlock()
                    if report { DispatchQueue.main.async { onClosed() } }
                    return
                }
                var one: Int32 = 1
                setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                self.lock.lock()
                if self.stopped { self.lock.unlock(); Darwin.close(descriptor); return }
                self.fd = descriptor; self.lock.unlock()
                self.send("hello=LinkDesk")
                var pending = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count <= 0 { break }
                    pending.append(contentsOf: buffer.prefix(count))
                    while let index = pending.firstIndex(of: 10) {
                        let line = String(decoding: pending.prefix(upTo: index), as: UTF8.self)
                        pending.removeSubrange(...index)
                        if line.hasPrefix("versionMismatch=") { self.send("hello=" + line.dropFirst(16)); continue }
                        DispatchQueue.main.async { onMessage(line) }
                    }
                    if pending.count > 65536 { break }
                }
                self.lock.lock()
                if self.fd == descriptor { self.fd = -1 }
                let shouldRetry = !self.stopped
                self.lock.unlock()
                Darwin.close(descriptor)
                if !shouldRetry { return }
            }
            self.lock.lock(); let reportClosure = !self.stopped; self.lock.unlock()
            if reportClosure { DispatchQueue.main.async { onClosed() } }
        }
    }
    func send(_ message: String) {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        let bytes = Array((message + "\n").utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, bytes.count) }
    }
    func disconnect() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }
}

final class LinkModel: ObservableObject {
    @Published var tab = "connection"
    @Published var localName = ""
    @Published var peerName = ""
    @Published var host = ""
    @Published var server = true
    @Published var layout = "right"
    @Published var commandMap = "super" { didSet { scheduleInputApply() } }
    @Published var controlMap = "ctrl" { didSet { scheduleInputApply() } }
    @Published var optionMap = "alt" { didSet { scheduleInputApply() } }
    @Published var shiftMap = "shift" { didSet { scheduleInputApply() } }
    @Published var invertVertical = false { didSet { scheduleInputApply() } }
    @Published var invertHorizontal = false { didSet { scheduleInputApply() } }
    @Published var invertTrackpadVertical = false { didSet { scheduleInputApply() } }
    @Published var invertTrackpadHorizontal = false { didSet { scheduleInputApply() } }
    @Published var trackpadVerticalSpeed = 1.0 { didSet { scheduleInputApply() } }
    @Published var trackpadHorizontalSpeed = 1.0 { didSet { scheduleInputApply() } }
    @Published var remotePointerSpeed = 1.0 { didSet { scheduleInputApply() } }
    @Published var verticalSpeed = 1.0 { didSet { scheduleInputApply() } }
    @Published var horizontalSpeed = 1.0 { didSet { scheduleInputApply() } }
    private var restoringInput = false
    private var inputApplyWork: DispatchWorkItem?
    private var lastLocalLayoutEditAt = Date.distantPast
    @Published var running = false
    @Published var connected = false
    @Published var title = "准备连接"
    @Published var detail = "启动共享后，另一台电脑就可以连接。"
    @Published var logs: [String] = []
    @Published var issue: String?
    @Published var pairing: String?
    @Published var devices: [PairedDevice] = []
    @Published var addressID: String?
    @Published var addressText = ""
    @Published var renameID: String?
    @Published var renameText = ""
    @Published var forgetID: String?
    @Published var manualName = ""
    @Published var manualAddress = ""
    @Published var manualFingerprint = ""
    @Published var manualPlatform = "unknown"
    private var pendingPairID: String?
    private var peers: PeerStore?
    private var activeProfile: URL?
    private var browser: DiscoveryClient?
    private var discoveryIdentity: String?
    private var discoveryGeneration = UUID()
    private var lastSelectedSeen = Date.distantPast
    var selectedDevice: PairedDevice? { peers?.selected }
    var selectedLabel: String { selectedDevice?.label ?? "尚未选择设备" }
    var pairingLabel: String { devices.first(where: { $0.id == pendingPairID })?.label ?? "另一台电脑" }
    @Published var localFingerprint = "正在准备本机身份…"
    @Published var loginEnabled = false
    @Published var background = true { didSet { defaults.set(background, forKey: "background") } }
    @Published var autoConnect = false { didSet { defaults.set(autoConnect, forKey: "autoConnect"); if !autoConnect { recoveryWork?.cancel(); recoveryRevision = UUID() } } }
    @Published var autoStartOnLaunch = false { didSet { defaults.set(autoStartOnLaunch, forKey: "autoStartOnLaunch"); if !autoStartOnLaunch { cancelAutomaticStart() } } }
    @Published var wakeDisplayOnRemoteInput = false { didSet { defaults.set(wakeDisplayOnRemoteInput, forKey: "wakeDisplayOnRemoteInput") } }
    @Published var switchDelay = 0 { didSet { defaults.set(switchDelay, forKey: "switchDelay") } }
    @Published var clipboardLimitMB = 1 { didSet { defaults.set(clipboardLimitMB, forKey: "clipboardLimitMB") } }
    private var lastSessionRequested = false
    private var startupWork: DispatchWorkItem?
    private var startupRevision = UUID()
    private var recoveryRevision = UUID()
    private var activeConfiguration = ""
    private var probeNonce: String?
    private var probeCompletion: ((Bool) -> Void)?
    private var suspended = false
    private var displaySleeping = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private let defaults: UserDefaults
    private let observeSystemEvents: Bool
    private let hasDeviceControl: () -> Bool
    private let desktopState: () -> MacDesktopSnapshot
    private let foreignCore: (() -> Bool)?
    private static let logDateFormatter = ISO8601DateFormatter()
    @Published var hotspotAutoEnabled = false {
        didSet {
            defaults.set(hotspotAutoEnabled, forKey: "hotspotAutoEnabled")
            if !hotspotAutoEnabled {
                hotspotTemporaryOverride = false
                stoppedManuallyOnCurrentNetwork = false
            }
            evaluateHotspotState(reason: "热点开关变更")
        }
    }
    @Published var hotspotRules: [HotspotRule] = []
    @Published var hotspotTemporaryOverride = false
    @Published var hotspotStandby = false
    @Published var currentNetwork = NetworkSnapshot.empty
    @Published var hotspotStatusText = "未启用热点自动启停"
    private var hotspotMonitor: HotspotMonitor?
    private var hotspotAutoStartWork: DispatchWorkItem?
    private var hotspotAutoStartDelay: TimeInterval = 1.5
    private var lastHotspotReloadAt = Date.distantPast
    private var failureReloadTriggered = false
    private var lastNetworkIdentityKey = ""
    private var stoppedManuallyOnCurrentNetwork = false
    private let failureNotice: TimeInterval
    private let failureEscalate: TimeInterval
    private var failingSince: Date?
    private var lastRefreshAt = Date.distantPast
    private var failureCount = 0
    private var failureEscalated = false
    private var failureRevision = UUID()
    private(set) var failureRefreshes = 0
    private func resetFailure() { connectionFailure = ""; refusalDetail = ""; failingSince = nil; failureCount = 0; failureEscalated = false; failureReloadTriggered = false; lastRefreshAt = .distantPast; failureRevision = UUID() }
    private func connectionRecovered() {
        if let since = failingSince { let seconds = Int(Date().timeIntervalSince(since)); append("连接恢复，本次中断 \(seconds / 60) 分 \(seconds % 60) 秒") }
        resetFailure()
    }
    private func observeConnectionOutput(_ line: String) -> Bool {
        guard desired, !closing, !server else { return false }
        let lower = line.lowercased()
        if lower.contains("connected to secure socket") { if connected || !refusalDetail.isEmpty { return false }; updateDisplay(title: "正在确认共享连接", detail: "加密通道已建立，等待共享会话确认。"); return false }
        guard lower.contains("failed to connect to server") || lower.contains("server is dead") else { return false }
        connectionFailure = lower.contains("refused") ? "当前地址的连接被拒绝，请确认对端已启动共享并允许局域网访问。" : lower.contains("timed out") ? "连接超时，尚不能判断是对端未就绪、网络隔离还是防火墙阻断。" : lower.contains("server is dead") ? "与共享端的连接已中断，正在等待重新连接。" : "暂时无法建立连接，请确认地址和对端共享状态。"
        connected = false; failureCount += 1
        if failingSince == nil { updateDisplay(title: "正在重连所选设备", detail: "当前地址：" + host); failingSince = Date(); failureReloadTriggered = false; append("连接失败开始：" + host); failureRevision = UUID(); watchFailure(failureRevision) }
        return true
    }
    private func updateDisplay(title newTitle: String, detail newDetail: String) {
        if title != newTitle { title = newTitle }
        if detail != newDetail { detail = newDetail }
    }
    private func watchFailure(_ revision: UUID) {
        guard revision == failureRevision, let since = failingSince, desired, !closing, !server else { return }
        if running && !restarting && !suspended && !recoveryBlocked {
            let now = Date(); let elapsed = now.timeIntervalSince(since)
            if autoConnect && elapsed >= failureNotice && now.timeIntervalSince(lastRefreshAt) >= 15 { lastRefreshAt = now; failureRefreshes += 1; browser?.refresh() }
            if autoConnect && !failureReloadTriggered && elapsed >= max(failureNotice, 25) && now.timeIntervalSince(lastHotspotReloadAt) >= 25 && !addresses.isEmpty && desktopReady && coreReady {
                failureReloadTriggered = true
                lastHotspotReloadAt = now
                append("连续重连超过 \(Int(elapsed)) 秒未成功，安全重建连接核心。")
                reloadCore(reason: "连接持续失败，重新建立连接", automatic: true)
            }
            if elapsed >= failureEscalate && !failureEscalated { failureEscalated = true; append("连接失败持续：" + host + "；请检查对端共享与网络。") }
            showConnectionFailure()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.watchFailure(revision) }
    }
    var connectionDiagnosis: String {
        let found: String
        if let peer = selectedDevice, peer.online {
            found = peer.role == "client" ? "最近发现对端应用，但它公告为接收端；请核对另一端已切换到共享。" : "最近发现对端应用；发现成功不代表共享连接已建立。"
        } else { found = allowDiscovery ? "暂未发现所选设备，这不代表 Wi-Fi 已断开。" : "局域网发现已关闭，请核对保存的地址。" }
        return "当前地址：" + host + "。" + found + " " + connectionFailure + " 若地址已变，可停止共享后在“配对设备”更新地址。"
    }
    private func showConnectionFailure() {
        guard desired, !connected, !restarting, !recoveryBlocked else { return }
        if !refusalDetail.isEmpty { updateDisplay(title: "连接被拒绝", detail: refusalDetail); return }
        guard let since = failingSince else { return }
        let newTitle = failureEscalated ? "无法连接所选设备" : Date().timeIntervalSince(since) >= failureNotice ? (autoConnect && allowDiscovery ? "正在重新查找所选设备" : "正在等待重新连接") : "正在重连所选设备"
        updateDisplay(title: newTitle, detail: connectionDiagnosis)
    }
    private let recoveryDelay: TimeInterval
    private let ipcPath: String?
    @Published var addresses: [String] = []
    @Published var allowDiscovery = true { didSet { defaults.set(allowDiscovery, forKey: "allowDiscovery"); updateDiscovery() } }
    @Published var discoveryStatus = "正在查找局域网设备。" { didSet { if oldValue != discoveryStatus { append("发现状态：" + discoveryStatus) } } }
    private let networkMonitor = NWPathMonitor()
    private var wakeObserver: NSObjectProtocol?
    private var recoveryWork: DispatchWorkItem?
    private var pathSignature: String?
    private var restarting = false
    private var urgentRecovery = false
    private var restartPending = false
    private var settingsPending = false
    private var identityRejected = false
    private var stopRevision = UUID()
    private var coreStartedAt = Date.distantPast
    private var connectionFailure = ""
    private var refusalDetail = ""
    private var desktopReady: Bool { !suspended && desktopState().ready && hasDeviceControl() }
    private var closing = false
    private var recoveryBlocked = false
    private var responder: DiscoveryResponder?
    private var child: Process?
    private var channel: CoreChannel?
    private var desired = false
    private var generation = UUID()
    private var partial = ""
    private var coreReady = false
    private var handledFingerprints = Set<String>()
    private var initialized = false
    let settingsDir: URL
    let engine: URL
    init(defaults: UserDefaults = .standard, profile: URL? = nil, engine: URL? = nil, observeSystemEvents: Bool = true, hasDeviceControl: @escaping () -> Bool = { AXIsProcessTrusted() }, desktopState: @escaping () -> MacDesktopSnapshot = MacDesktopState.read, foreignCore: (() -> Bool)? = nil, recoveryDelay: TimeInterval = 3, ipcPath: String? = nil, failureNotice: TimeInterval = 30, failureEscalate: TimeInterval = 60, hotspotAutoStartDelay: TimeInterval = 1.5) {
        self.failureNotice = failureNotice; self.failureEscalate = failureEscalate
        self.hotspotAutoStartDelay = hotspotAutoStartDelay
        self.defaults = defaults; self.settingsDir = profile ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LinkDesk")
        self.engine = engine ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/deskflow-core")
        self.observeSystemEvents = observeSystemEvents; self.hasDeviceControl = hasDeviceControl; self.desktopState = desktopState; self.foreignCore = foreignCore; self.recoveryDelay = recoveryDelay; self.ipcPath = ipcPath
        let d = defaults
        background = d.object(forKey: "background") as? Bool ?? true
        autoConnect = d.object(forKey: "autoConnect") as? Bool ?? true
        autoStartOnLaunch = d.bool(forKey: "autoStartOnLaunch")
        wakeDisplayOnRemoteInput = d.bool(forKey: "wakeDisplayOnRemoteInput")
        switchDelay = d.integer(forKey: "switchDelay")
        clipboardLimitMB = d.object(forKey: "clipboardLimitMB") as? Int ?? 1
        lastSessionRequested = d.bool(forKey: "lastSessionRequested")
        if let rawRules = d.data(forKey: "hotspotRules"),
           let decoded = try? JSONDecoder().decode([HotspotRule].self, from: rawRules) {
            hotspotRules = decoded
        }
        hotspotAutoEnabled = d.bool(forKey: "hotspotAutoEnabled")
        localName = d.string(forKey: "localName") ?? localName
        peerName = d.string(forKey: "peerName") ?? peerName
        host = d.string(forKey: "host") ?? host
        server = d.object(forKey: "server") as? Bool ?? true
        layout = d.string(forKey: "layout") ?? "right"
        commandMap = d.string(forKey: "commandMap") ?? "super"
        controlMap = d.string(forKey: "controlMap") ?? "ctrl"
        optionMap = d.string(forKey: "optionMap") ?? "alt"
        shiftMap = d.string(forKey: "shiftMap") ?? "shift"
        invertVertical = d.bool(forKey: "invertVertical"); invertHorizontal = d.bool(forKey: "invertHorizontal")
        invertTrackpadVertical = d.bool(forKey: "invertTrackpadVertical"); invertTrackpadHorizontal = d.bool(forKey: "invertTrackpadHorizontal")
        trackpadVerticalSpeed = d.object(forKey: "trackpadVerticalSpeed") as? Double ?? 1
        trackpadHorizontalSpeed = d.object(forKey: "trackpadHorizontalSpeed") as? Double ?? 1
        remotePointerSpeed = d.object(forKey: "remotePointerSpeed") as? Double ?? 1
        verticalSpeed = d.object(forKey: "verticalSpeed") as? Double ?? 1
        horizontalSpeed = d.object(forKey: "horizontalSpeed") as? Double ?? 1
        allowDiscovery = d.object(forKey: "allowDiscovery") as? Bool ?? true
        do {
            try prepareIdentity()
            if !LinkConfiguration.validName(localName) {
                let hostName = ProcessInfo.processInfo.hostName.components(separatedBy: ".")[0].replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "-", options: .regularExpression)
                localName = "Mac-" + String(hostName.prefix(100)) + "-" + String((PeerStore.pin(localFingerprint) ?? UUID().uuidString).prefix(6))
            }
            let catalog = try PeerStore(profile: settingsDir)
            try catalog.migrate(name: peerName, address: host, server: server, input: inputSettings)
            peers = catalog; applySelected(restoreInput: true); refreshDevices(); save()
        } catch { append("身份或设备列表准备失败：" + error.localizedDescription); detail = error.localizedDescription }
        initialized = true
        if observeSystemEvents {
            syncLogin()
            watchNetwork()
            let monitor = HotspotMonitor { [weak self] snapshot in
                self?.applyNetworkSnapshot(snapshot)
            }
            hotspotMonitor = monitor
            monitor.start()
        } else {
            currentNetwork = NetworkSnapshot.empty
            evaluateHotspotState(reason: "初始化")
        }
        refreshAddresses(); updateDiscovery()
        append("启动应用与自动开始共享已分开；不继承旧版自动启动行为。")
    }
    private func prepareIdentity() throws {
        let legacy = observeSystemEvents ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Deskflow/tls") : settingsDir.appendingPathComponent("no-legacy")
        localFingerprint = try LinkIdentity.prepare(at: settingsDir, legacy: legacy)
    }
    private func watchNetwork() {
        networkMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.refreshAddresses()
                let signature = "\(path.status)" + self.addresses.sorted().joined(separator: ",")
                defer { self.pathSignature = signature }
                if self.pathSignature != nil, path.status == .satisfied {
                    self.scheduleRecovery("网络恢复或地址变化")
                }
            }
        }
        networkMonitor.start(queue: DispatchQueue(label: "LinkDesk.Network"))
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.pauseSignal() })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.resumeSignal() })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.pauseSignal() })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.resumeSignal() })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.displaySleeping = true; self?.cancelAutomaticStart() })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.displaySleeping = false
            self.hotspotMonitor?.refreshNow()
            self.applyPendingSettings()
            if self.desired { self.scheduleRecovery("屏幕唤醒") } else if !self.hotspotStandby { self.beginAutomaticStart() }
        })
    }
    func beginAutomaticStart() {
        cancelAutomaticStart()
        guard !closing, autoStartOnLaunch, lastSessionRequested, !running, !desired, !hotspotStandby else { return }
        let revision = startupRevision; var stability = MacDesktopStability()
        title = "等待桌面准备就绪"; detail = "登录桌面和显示路径稳定后恢复共享；停止可取消。"
        func check() {
            guard !self.closing, self.startupRevision == revision, self.autoStartOnLaunch, self.lastSessionRequested, !self.running, !self.hotspotStandby else { return }
            let snapshot = self.desktopState()
            if !self.suspended && !self.displaySleeping && self.hasDeviceControl() && stability.observe(snapshot, at: Date()) { self.start(); return }
            let work = DispatchWorkItem { check() }; self.startupWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }
        let work = DispatchWorkItem { check() }; startupWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }
    private func cancelAutomaticStart() { startupRevision = UUID(); startupWork?.cancel(); startupWork = nil }
    private func cancelQueuedRecovery() { cancelAutomaticStart(); inputApplyWork?.cancel(); inputApplyWork = nil; hotspotAutoStartWork?.cancel(); hotspotAutoStartWork = nil; recoveryRevision = UUID(); recoveryWork?.cancel() }
    func pauseSignal() { suspended = true; cancelQueuedRecovery() }
    func resumeSignal() {
        suspended = false
        hotspotMonitor?.refreshNow()
        applyPendingSettings()
        if !hotspotStandby {
            if allowDiscovery && responder == nil { updateDiscovery() }
            browser?.refresh()
        }
        append("电脑唤醒：检查已有核心，不强制重启。")
        if desired { scheduleRecovery("电脑唤醒") }
        else if !hotspotStandby { evaluateHotspotState(reason: "电脑唤醒"); beginAutomaticStart() }
    }
    func networkSignal() {
        refreshAddresses()
        if !hotspotStandby {
            if allowDiscovery && responder == nil { updateDiscovery() }
            browser?.refresh()
        }
        scheduleRecovery("网络变化")
    }
    private var configurationSignature: String { "\(server)|\(localName)|\(peerName)|\(server ? "" : host)|\(layout)|\(inputSettings)|\(wakeDisplayOnRemoteInput)|\(switchDelay)|\(clipboardLimitMB)|\(selectedDevice?.fingerprint ?? "")" }
    private func probeCore(_ completion: @escaping (Bool) -> Void) {
        guard coreReady, let channel = channel else { completion(false); return }
        let nonce = UUID().uuidString; probeNonce = nonce; probeCompletion = completion
        channel.send("ping=" + nonce)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, self.probeNonce == nonce else { return }
            self.finishProbe(false)
        }
    }
    private func finishProbe(_ result: Bool) { let completion = probeCompletion; probeNonce = nil; probeCompletion = nil; completion?(result) }
    private func scheduleRecovery(_ reason: String, immediate: Bool = false) {
        guard autoConnect, desired, !closing, !suspended, !recoveryBlocked else { return }
        urgentRecovery = urgentRecovery || immediate
        recoveryWork?.cancel(); let revision = UUID(); recoveryRevision = revision
        let work = DispatchWorkItem { [weak self] in self?.recover(reason, revision: revision) }
        recoveryWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + (urgentRecovery ? 0 : recoveryDelay), execute: work)
    }
    private func recover(_ reason: String, revision: UUID) {
        guard autoConnect, desired, !closing, !suspended, !recoveryBlocked, recoveryRevision == revision else { return }
        if restarting || (running && !coreReady && Date().timeIntervalSince(coreStartedAt) < 10) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.recover(reason, revision: revision) }; return }
        refreshAddresses()
        guard !addresses.isEmpty, desktopReady else { append(reason + "：网络或桌面尚未就绪，保留核心。"); return }
        if restartPending && child == nil && !running { urgentRecovery = false; start(); restartPending = false; return }
        guard let owned = child, owned.isRunning else { desired = false; recoveryBlocked = true; lastSessionRequested = false; defaults.set(false, forKey: "lastSessionRequested"); return }
        restarting = true
        probeCore { [weak self] responsive in
            guard let self = self else { return }
            guard self.autoConnect, self.desired, !self.closing, self.recoveryRevision == revision else { self.restarting = false; return }
            let changed = self.configurationSignature != self.activeConfiguration
            guard self.desktopReady else { self.restarting = false; return }
            if !responsive {
                self.restarting = false; self.recoveryBlocked = true; self.title = "共享核心暂未响应"; self.detail = "保留进程，不自动反复重启。请查看日志后手动停止并重试。"; return
            }
            if !changed {
                if !self.server && !self.connected && self.failingSince != nil && Date().timeIntervalSince(self.lastHotspotReloadAt) >= 20 {
                    self.lastHotspotReloadAt = Date()
                    self.append(reason + "：核心处于断线重连状态，安全重建连接通道。")
                    self.reloadCore(reason: reason + "（重置断线连接）", automatic: true)
                    return
                }
                self.urgentRecovery = false; self.restarting = false
                self.append(reason + "：核心正常，保留进程 pid=\(owned.processIdentifier)。")
                return
            }
            self.reloadCore(reason: reason, automatic: true)
        }
    }
    private func refreshDevices() { devices = peers?.devices ?? [] }
    private func applySelected(restoreInput: Bool) {
        guard let peer = selectedDevice else { return }
        peerName = peer.name; host = peer.address
        if restoreInput {
            restoringInput = true
            defer { restoringInput = false }
            let input = peer.input ?? (peer.platform == "Windows" ? LinkInputSettings.macToWindows : LinkInputSettings())
            commandMap = input.command; controlMap = input.control; optionMap = input.option; shiftMap = input.shift
            invertVertical = input.invertVertical; invertHorizontal = input.invertHorizontal
            invertTrackpadVertical = input.invertTrackpadVertical; invertTrackpadHorizontal = input.invertTrackpadHorizontal
            trackpadVerticalSpeed = input.trackpadVerticalSpeed; trackpadHorizontalSpeed = input.trackpadHorizontalSpeed
            remotePointerSpeed = input.remotePointerSpeed
            verticalSpeed = input.verticalSpeed; horizontalSpeed = input.horizontalSpeed
        }
    }
    func chooseDevice(_ id: String) {
        guard !running else { issue = "请先停止共享，再切换设备。"; return }
        guard let peer = devices.first(where: { $0.id == id }) else { return }
        if !peer.paired { pendingPairID = id; pairing = peer.formattedFingerprint; return }
        do { stop(); try peers?.setInput(inputSettings); try peers?.select(id); applySelected(restoreInput: true); refreshDevices(); save(); title = "已选择 \(selectedLabel)"; detail = "点击启动共享；另一端也需选择本机并确认配对。" } catch { issue = error.localizedDescription }
    }
    func addManualDevice() {
        guard LinkConfiguration.validName(manualName), LinkConfiguration.validHost(manualAddress), let pin = PeerStore.pin(manualFingerprint), pin != PeerStore.pin(localFingerprint) else { issue = "请输入对方的本机名称、地址和完整 SHA-256 本机指纹；不能与本机配对。"; return }
        do {
            _ = try peers?.observe(PairedDevice(fingerprint: pin, name: manualName, address: manualAddress, platform: manualPlatform, role: server ? "client" : "server"))
            refreshDevices(); chooseDevice(pin)
        } catch { issue = error.localizedDescription }
    }
    func updateSelectedAddress(_ id: String, address: String) throws {
        guard !running, !desired, !restarting else { throw NSError(domain: "LinkDesk", code: 10, userInfo: [NSLocalizedDescriptionKey: "请先停止共享，再更新地址。"]) }
        guard let peers = peers else { throw NSError(domain: "LinkDesk", code: 11, userInfo: [NSLocalizedDescriptionKey: "设备列表尚未就绪。"]) }
        let old = selectedDevice?.address ?? ""
        try peers.updateSelectedAddress(id, address: address.trimmingCharacters(in: .whitespacesAndNewlines))
        applySelected(restoreInput: false); save(); refreshDevices(); lastSelectedSeen = .distantPast
        append("手动更新所选设备地址：\(old) → \(host)；配对指纹不变。")
        title = "设备地址已更新"; detail = "点击启动共享，仍会核对原有配对身份。"
    }
    func renameDevice(_ id: String, alias: String) { do { try peers?.rename(id, alias: alias); refreshDevices() } catch { issue = error.localizedDescription } }
    func forgetDevice(_ id: String) {
        guard !running else { issue = "请先停止共享，再忘记设备。"; return }
        do { if selectedDevice?.id == id { stop() }; try peers?.forget(id); refreshDevices(); title = "配对已移除"; detail = "再次连接需要重新核对指纹。" } catch { issue = error.localizedDescription }
    }
    func refreshDiscovery() { browser?.refresh() }
    private func updateDiscovery() {
        guard initialized else { return }
        guard allowDiscovery, !closing, !hotspotStandby, LinkConfiguration.validName(localName), let pin = PeerStore.pin(localFingerprint) else {
            stopDiscovery()
            if hotspotStandby { discoveryStatus = "热点低占用待机中 · 已暂停局域网发现" }
            return
        }
        let signature = localName + ":" + (server ? "server" : "client") + ":" + pin
        if discoveryIdentity == signature && responder != nil && browser != nil { return }
        stopDiscovery(); discoveryIdentity = signature; let token = discoveryGeneration
        let service = DiscoveryResponder()
        let started = service.start(
            name: localName,
            identity: settingsDir.appendingPathComponent("tls/deskflow.pem"),
            role: server ? "server" : "client",
            layoutProvider: { [weak self] in
                guard let self = self, self.server else { return nil }
                return self.layout
            },
            onLayoutSync: { [weak self] fp, senderRole, serverLayout in
                DispatchQueue.main.async {
                    self?.handleRemoteLayoutSync(fingerprint: fp, senderRole: senderRole, serverLayout: serverLayout)
                }
            }
        )
        if started { responder = service }
        else { append("设备公告启动失败；将在网络恢复时重试或可手动添加。") }
        browser = DiscoveryClient(
            ownPin: pin,
            lastAddress: { [weak self] in self?.host ?? "" },
            extraTargets: { [weak self] in
                guard let gw = self?.currentNetwork.gatewayIP, HotspotPolicy.isUsableIPv4(gw) else { return [] }
                return [gw]
            },
            intervalProvider: { [weak self] in
                guard let self = self else { return 30 }
                if self.connected { return 60 }
                if self.running || self.tab == "devices" { return 5 }
                return 30
            },
            found: { [weak self] incoming in
                DispatchQueue.main.async {
                    guard let self = self, !self.closing, self.discoveryGeneration == token else { return }
                    self.observeDevice(incoming)
                }
            },
            status: { [weak self] message in
                DispatchQueue.main.async {
                    guard let self = self, self.discoveryGeneration == token, !self.closing else { return }
                    self.discoveryStatus = message
                    self.refreshDevices()
                }
            }
        )
    }
    func observeDevice(_ incoming: PairedDevice) {
        guard !closing, let peers = peers else { return }
        do {
            let old = selectedDevice
            let selected = try peers.observe(incoming); refreshDevices()
            if selected {
                let returned = lastSelectedSeen != .distantPast && Date().timeIntervalSince(lastSelectedSeen) > 12; lastSelectedSeen = Date()
                applySelected(restoreInput: false); save()
                if old?.address != incoming.address || old?.name != incoming.name || returned {
                    let addressChanged = old?.address != incoming.address
                    if addressChanged { append("所选设备地址更新：\(old?.address ?? "") → \(incoming.address)（\(incoming.name)）") }
                    if returned { append("所选设备重新在线：" + incoming.address) }
                    scheduleRecovery(addressChanged ? "所选设备地址已更新" : "已核对所选设备的身份", immediate: addressChanged)
                }
                if !server, incoming.role == "server",
                   let peerLayout = incoming.peerLayout,
                   LinkConfiguration.validLayout(peerLayout),
                   Date().timeIntervalSince(lastLocalLayoutEditAt) > 3.0 {
                    let localView = LinkConfiguration.oppositeLayout(peerLayout)
                    if layout != localView {
                        layout = localView
                        save()
                        append("已同步共享端相对位置：另一台电脑在本机\(layoutDisplayName(localView))")
                    }
                }
            }
        } catch { append("设备列表：" + error.localizedDescription) }
    }
    private func stopDiscovery() {
        discoveryGeneration = UUID(); discoveryIdentity = nil
        responder?.stop(); responder = nil; browser?.stop(); browser = nil
        discoveryStatus = "局域网发现已关闭，可手动添加设备。"
    }
    func refreshAddresses() {
        addresses = DiscoveryNetwork.preferredLocalAddresses()
    }
    func save() {
        let d = defaults
        d.set(localName, forKey: "localName"); d.set(peerName, forKey: "peerName")
        d.set(host, forKey: "host"); d.set(server, forKey: "server"); d.set(layout, forKey: "layout")
        d.set(commandMap, forKey: "commandMap"); d.set(controlMap, forKey: "controlMap")
        d.set(optionMap, forKey: "optionMap"); d.set(shiftMap, forKey: "shiftMap")
        d.set(invertVertical, forKey: "invertVertical"); d.set(invertHorizontal, forKey: "invertHorizontal")
        d.set(invertTrackpadVertical, forKey: "invertTrackpadVertical"); d.set(invertTrackpadHorizontal, forKey: "invertTrackpadHorizontal")
        d.set(trackpadVerticalSpeed, forKey: "trackpadVerticalSpeed"); d.set(trackpadHorizontalSpeed, forKey: "trackpadHorizontalSpeed")
        d.set(remotePointerSpeed, forKey: "remotePointerSpeed")
        d.set(verticalSpeed, forKey: "verticalSpeed"); d.set(horizontalSpeed, forKey: "horizontalSpeed")
        d.set(switchDelay, forKey: "switchDelay")
        do { try peers?.setInput(inputSettings) } catch { issue = error.localizedDescription }
        updateDiscovery()
    }
    var inputSettings: LinkInputSettings {
        LinkInputSettings(command: commandMap, control: controlMap, option: optionMap, shift: shiftMap, invertVertical: invertVertical, invertHorizontal: invertHorizontal, invertTrackpadVertical: invertTrackpadVertical, invertTrackpadHorizontal: invertTrackpadHorizontal, trackpadVerticalSpeed: trackpadVerticalSpeed, trackpadHorizontalSpeed: trackpadHorizontalSpeed, remotePointerSpeed: remotePointerSpeed, verticalSpeed: verticalSpeed, horizontalSpeed: horizontalSpeed)
    }
    private func layoutDisplayName(_ value: String) -> String {
        switch value {
        case "up": return "上方"
        case "down": return "下方"
        case "left": return "左侧"
        default: return "右侧"
        }
    }
    private func layoutSyncTargets() -> [String] {
        var targets: [String] = []
        if let addr = selectedDevice?.address, !addr.isEmpty { targets.append(addr) }
        if !host.isEmpty && !targets.contains(host) { targets.append(host) }
        return targets
    }
    private func sendLayoutSync(serverLayout: String, senderRole: String) {
        let targets = layoutSyncTargets()
        guard !targets.isEmpty else { return }
        let identity = settingsDir.appendingPathComponent("tls/deskflow.pem")
        LayoutSyncCodec.send(layout: serverLayout, senderRole: senderRole, identity: identity, targets: targets)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self, !self.closing else { return }
            LayoutSyncCodec.send(layout: serverLayout, senderRole: senderRole, identity: identity, targets: self.layoutSyncTargets())
        }
    }
    func applyLayoutFromUser(_ newLocalLayout: String) {
        guard LinkConfiguration.validLayout(newLocalLayout) else { return }
        lastLocalLayoutEditAt = Date()
        if layout != newLocalLayout {
            layout = newLocalLayout
        }
        if server {
            saveAndApply()
            sendLayoutSync(serverLayout: newLocalLayout, senderRole: "server")
        } else {
            save()
            let desiredServerLayout = LinkConfiguration.oppositeLayout(newLocalLayout)
            sendLayoutSync(serverLayout: desiredServerLayout, senderRole: "client")
            append("已向共享端同步相对位置：另一台电脑在本机\(layoutDisplayName(newLocalLayout))")
        }
    }
    private func handleRemoteLayoutSync(fingerprint: String, senderRole: String, serverLayout: String) {
        guard !closing, fingerprint == selectedDevice?.fingerprint, LinkConfiguration.validLayout(serverLayout) else { return }
        if server && senderRole == "client" {
            if layout != serverLayout {
                layout = serverLayout
                append("收到已配对接收端的位置调整：另一台电脑在本机\(layoutDisplayName(serverLayout))")
                saveAndApply()
            }
            sendLayoutSync(serverLayout: serverLayout, senderRole: "server")
        } else if !server && senderRole == "server" {
            let localView = LinkConfiguration.oppositeLayout(serverLayout)
            if layout != localView {
                layout = localView
                save()
                append("已实时同步共享端相对位置：另一台电脑在本机\(layoutDisplayName(localView))")
            }
        }
    }
    private func scheduleInputApply() {
        guard initialized, !restoringInput, !closing else { return }
        inputApplyWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveAndApply()
        }
        inputApplyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
    func saveAndApply() {
        inputApplyWork?.cancel(); inputApplyWork = nil
        save()
        guard desired else { return }
        settingsPending = true
        if recoveryBlocked {
            if let owned = child, owned.isRunning, coreReady {
                probeCore { [weak self] responsive in
                    guard let self = self, self.desired, !self.closing else { return }
                    if responsive {
                        self.recoveryBlocked = false
                        self.applyPendingSettings()
                    } else {
                        self.detail = "共享核心暂未响应，请先停止共享后重新启动以应用新设置。"
                    }
                }
            } else {
                detail = "当前共享已暂停自动恢复，请先停止并重新启动共享以应用新设置。"
            }
            return
        }
        applyPendingSettings()
    }
    private func applyPendingSettings() {
        guard desired, settingsPending, !closing, !recoveryBlocked else { return }
        if restarting {
            let revision = stopRevision
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self, self.stopRevision == revision else { return }; self.applyPendingSettings()
            }
            return
        }
        guard desktopReady else {
            let revision = stopRevision
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self = self, self.stopRevision == revision else { return }; self.applyPendingSettings()
            }
            return
        }
        guard running || restartPending else { return }
        if running && configurationSignature == activeConfiguration { settingsPending = false; return }
        reloadCore(reason: "设置已更改")
    }
    private func reloadCore(reason: String, automatic: Bool = false) {
        guard let owned = child, owned.isRunning else {
            restarting = false
            if restartPending && desired && desktopReady && !closing && !recoveryBlocked && (!automatic || autoConnect) { start(); restartPending = false; settingsPending = false }
            return
        }
        restarting = true
        append(reason + "：请求连接核心正常退出并重新启动。")
        generation = UUID(); let token = generation; restartPending = true
        channel?.send("stop"); channel?.disconnect(); channel = nil; coreReady = false; connected = false
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let deadline = Date().addingTimeInterval(5)
            while owned.isRunning && Date() < deadline { usleep(50_000) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.restarting = false
                guard self.generation == token else { return }
                guard !owned.isRunning else { self.recoveryBlocked = true; self.title = "等待旧共享进程退出"; self.detail = "自动重载已暂停，避免强制终止后反复启动。"; return }
                self.child = nil
                self.running = false
                guard self.desired, !self.closing, !self.recoveryBlocked else { return }
                guard self.desktopReady, !automatic || self.autoConnect else { self.title = "等待桌面或恢复设置就绪"; self.detail = "已正常退出旧核心；桌面可用后再继续，停止可取消。"; self.applyPendingSettings(); return }
                self.urgentRecovery = false; self.start(); self.restartPending = false; self.settingsPending = false
            }
        }
    }
    func inputPreset(_ macHabit: Bool) {
        commandMap = macHabit ? "ctrl" : "super"; controlMap = macHabit ? "super" : "ctrl"
        optionMap = "alt"; shiftMap = "shift"
    }
    func append(_ line: String) {
        let entry = Self.logDateFormatter.string(from: Date()) + " " + line
        logs.append(entry); if logs.count > 300 { logs.removeFirst(logs.count - 300) }
        let file = settingsDir.appendingPathComponent("linkdesk-session.log")
        rotateLogIfNeeded(file)
        do {
            try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) { _ = FileManager.default.createFile(atPath: file.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }; try handle.seekToEnd(); try handle.write(contentsOf: Data((entry + "\n").utf8))
        } catch { }
    }
    private func rotateLogIfNeeded(_ file: URL, maxBytes: Int = 2_097_152) {
        if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxBytes {
            let backup = file.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: file, to: backup)
        }
    }
    func start() {
        startInternal(automaticByHotspot: false)
    }
    private func startInternal(automaticByHotspot: Bool) {
        cancelAutomaticStart()
        hotspotAutoStartWork?.cancel(); hotspotAutoStartWork = nil
        guard !running, !closing, !restarting else { return }
        if !automaticByHotspot {
            stoppedManuallyOnCurrentNetwork = false
            if hotspotStandby {
                hotspotTemporaryOverride = true
                hotspotStandby = false
                updateDiscovery()
            }
        }
        recoveryBlocked = false; identityRejected = false
        if !desired { resetFailure() }
        guard selectedDevice != nil else { tab = "devices"; issue = "请先选择并核对一台电脑。"; return }
        applySelected(restoreInput: false)
        guard hasDeviceControl() else {
            recoveryBlocked = true
            title = "需要设备控制权限"
            detail = "请在系统设置中允许 LinkDesk，然后再次启动。"
            issue = "请在“系统设置 → 隐私与安全”中允许 LinkDesk。macOS 27 的项目名称是“设备控制和数据访问”，旧系统叫“辅助功能”。这是读取和转发键鼠所需的权限。"
            return
        }
        guard FileManager.default.isExecutableFile(atPath: engine.path) else {
            issue = "安装包中的连接核心不完整，请重新下载完整 LinkDesk 安装包。"; return
        }
        if observeSystemEvents && !NSRunningApplication.runningApplications(withBundleIdentifier: "org.deskflow.deskflow").isEmpty {
            issue = "请先从 Deskflow 菜单选择“退出 Deskflow”，再在这里启动。两个界面不能同时管理同一个连接核心。"; return
        }
        if anotherCoreRunning() { issue = "Deskflow 连接核心仍在运行。请先退出原版 Deskflow，再启动 LinkDesk。"; return }
        do {
            try prepareIdentity()
            guard let session = try peers?.session(server: server) else { throw NSError(domain: "LinkDesk", code: 7, userInfo: [NSLocalizedDescriptionKey: "设备列表未就绪。"] ) }
            activeProfile = session
            let coreLog = session.appendingPathComponent("linkdesk-core.log")
            rotateLogIfNeeded(coreLog)
            let config = session.appendingPathComponent("linkdesk-server.conf")
            let text = try LinkConfiguration.settings(local: localName, peer: peerName, server: server, host: host, layout: layout, configPath: config.path, input: inputSettings, wakeDisplay: wakeDisplayOnRemoteInput, switchDelay: server ? switchDelay : 0, logPath: coreLog.path, clipboardLimitMB: clipboardLimitMB)
            try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
            try text.write(to: session.appendingPathComponent("LinkDesk.conf"), atomically: true, encoding: .utf8)
            try LinkConfiguration.links(local: localName, peer: peerName, layout: layout).write(to: config, atomically: true, encoding: .utf8)
            try verifyProtectedCore()
            save(); desired = true; lastSessionRequested = true; defaults.set(true, forKey: "lastSessionRequested"); activeConfiguration = configurationSignature
            append((automaticByHotspot ? "热点触发自动启动共享；用途=" : "明确启动共享；用途=") + (server ? "共享" : "接收")); launch()
        } catch { issue = error.localizedDescription }
    }
    private func verifyProtectedCore() throws {
        let directory = engine.deletingLastPathComponent()
        let manifest = directory.lastPathComponent == "MacOS" ? directory.deletingLastPathComponent().appendingPathComponent("Resources/linkdesk-core.json") : directory.appendingPathComponent("linkdesk-core.json")
        let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        let hash = SHA256.hash(data: try Data(contentsOf: engine)).map { String(format: "%02x", $0) }.joined()
        guard metadata?["displaySafetyVersion"] as? Int == 1, metadata?["sha256"] as? String == hash else { throw NSError(domain: "LinkDesk", code: 9, userInfo: [NSLocalizedDescriptionKey: "显示保护核心校验失败，请重新下载完整安装包。"] ) }
    }
    private func launch() {
        if anotherCoreRunning() { desired = false; running = false; title = "另一个连接正在运行"; detail = "请先退出原版 Deskflow，再启动共享。"; return }
        generation = UUID(); let token = generation
        partial = ""; handledFingerprints.removeAll(); connected = false; coreReady = false
        let p = Process(); p.executableURL = engine
        guard let activeProfile = activeProfile, selectedDevice != nil else { desired = false; return }
        p.environment = ProcessInfo.processInfo.environment.merging(["XDG_STATE_HOME": activeProfile.path]) { _, new in new }
        p.arguments = [server ? "server" : "client", "--new-instance", "--settings", activeProfile.appendingPathComponent("LinkDesk.conf").path]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { guard let self = self, self.generation == token, self.desired else { return }; self.readLog(text) }
        }
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                self.running = false; self.connected = false; self.channel?.disconnect(); self.channel = nil
                if !self.desired { if !self.identityRejected { self.title = "已停止"; self.detail = "点击启动，恢复键鼠共享。" }; return }
                self.resetFailure(); self.restartPending = false
                self.desired = false; self.lastSessionRequested = false; self.defaults.set(false, forKey: "lastSessionRequested"); self.recoveryBlocked = true; self.finishProbe(false)
                self.title = proc.terminationStatus == 0 ? "已停止" : "共享核心意外停止"
                self.detail = "请查看连接日志；确认后手动启动，不自动反复重试。"
                self.append("核心退出：pid=\(proc.processIdentifier) exit=\(proc.terminationStatus)；不自动反复拉起。")
            }
        }
        do {
            try p.run(); coreStartedAt = Date(); child = p; append("核心启动：pid=\(p.processIdentifier)"); running = true; title = "正在启动连接"; detail = "正在准备加密连接。"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self, self.running, self.desired, self.generation == token else { return }
                let channel = CoreChannel(path: self.ipcPath); self.channel = channel
                channel.connect(onMessage: { [weak self] message in guard self?.generation == token else { return }; self?.handle(message) }, onClosed: { [weak self] in
                    guard let self = self, self.generation == token, self.running, self.desired else { return }
                    self.coreReady = false; self.connected = false; self.scheduleRecovery("共享状态通道断开")
                })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self = self, self.generation == token, self.running, self.desired, !self.coreReady else { return }
                self.recoveryBlocked = true; self.title = "共享状态通道暂未响应"
                self.detail = "保留进程，请检查权限与日志后手动停止重试。"
                self.append("启动超过 10 秒且未收到核心状态，暂停自动恢复，不强制终止。")
            }
        } catch { desired = false; issue = error.localizedDescription; title = "启动失败" }
    }
    private func anotherCoreRunning() -> Bool {
        if let check = foreignCore { return check() }
        return autoreleasepool {
            let check = Process(); check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); check.arguments = ["-x", "deskflow-core"]
            check.standardOutput = FileHandle.nullDevice; check.standardError = FileHandle.nullDevice
            do { try check.run(); check.waitUntilExit(); return check.terminationStatus == 0 } catch { return false }
        }
    }
    func stop() {
        stopInternal(byHotspotStandby: false)
    }
    private func stopInternal(byHotspotStandby: Bool) {
        stopRevision = UUID(); restartPending = false; settingsPending = false; urgentRecovery = false; resetFailure()
        desired = false; connected = false
        if !byHotspotStandby {
            lastSessionRequested = false
            defaults.set(false, forKey: "lastSessionRequested")
            if hotspotAutoEnabled && !hotspotStandby {
                stoppedManuallyOnCurrentNetwork = true
            }
        }
        cancelQueuedRecovery(); finishProbe(false)
        let stopTitle = byHotspotStandby ? "低占用待机中" : "已停止"
        let stopDetail = byHotspotStandby ? "未连接指定热点，已暂停后台发现与共享核心。" : "点击启动，恢复键鼠共享。"
        guard let child = child, child.isRunning else {
            running = false
            if byHotspotStandby { updateDisplay(title: stopTitle, detail: stopDetail) }
            return
        }
        channel?.send("stop")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if child.isRunning { self.append("停止超时，终止持有的核心：pid=\(child.processIdentifier)"); child.terminate() }
            if self.child === child && !self.desired { self.running = false; if !self.identityRejected { self.updateDisplay(title: stopTitle, detail: stopDetail) } }
        }
        updateDisplay(title: byHotspotStandby ? "正在进入低占用待机" : "正在停止", detail: byHotspotStandby ? "正在关闭连接核心与后台发现。" : "正在结束共享连接。")
    }
    func applyNetworkSnapshot(_ snapshot: NetworkSnapshot) {
        guard !closing else { return }
        let oldKey = lastNetworkIdentityKey
        let newKey = snapshot.networkIdentityKey
        currentNetwork = snapshot
        refreshAddresses()
        if !oldKey.isEmpty && oldKey != newKey {
            if hotspotTemporaryOverride {
                hotspotTemporaryOverride = false
                append("网络切换，已自动清除“临时开启”，恢复热点自动策略。")
            }
            stoppedManuallyOnCurrentNetwork = false
        }
        lastNetworkIdentityKey = newKey
        evaluateHotspotState(reason: oldKey != newKey ? "网络切换" : "网络状态刷新")
        if !hotspotStandby && desired && !oldKey.isEmpty && oldKey != newKey {
            scheduleRecovery("网络切换")
        }
    }
    func refreshHotspotSnapshot() {
        if let monitor = hotspotMonitor {
            monitor.refreshNow()
        } else {
            applyNetworkSnapshot(HotspotMonitor.captureSnapshot())
        }
    }
    func addCurrentHotspotRule() {
        if hotspotMonitor != nil {
            let latest = HotspotMonitor.captureSnapshot()
            if latest.hasUsableNetwork { currentNetwork = latest }
        }
        guard let candidate = HotspotPolicy.makeRule(from: currentNetwork) else {
            issue = "当前尚未检测到有效的局域网或热点。请先连上台式机热点后再点击添加。"
            return
        }
        if HotspotPolicy.isDuplicateRule(candidate, in: hotspotRules) {
            issue = "该热点或网络已在规则列表中（\(candidate.label)）。"
            return
        }
        hotspotRules.append(candidate)
        persistHotspotRules()
        append("已添加热点规则：\(candidate.label)")
        evaluateHotspotState(reason: "新增热点规则")
    }
    func removeHotspotRule(_ id: String) {
        hotspotRules.removeAll { $0.id == id }
        persistHotspotRules()
        evaluateHotspotState(reason: "移除热点规则")
    }
    func toggleHotspotRuleLooseMatch(_ id: String) {
        guard let index = hotspotRules.firstIndex(where: { $0.id == id }) else { return }
        hotspotRules[index].matchBySubnetOnly.toggle()
        persistHotspotRules()
        append("已切换热点规则匹配模式：\(hotspotRules[index].label) → \(hotspotRules[index].matchBySubnetOnly ? "宽松(忽略 MAC)" : "严格(校验 MAC)")")
        evaluateHotspotState(reason: "切换热点匹配方式")
    }
    func enableHotspotTemporaryOverride() {
        hotspotTemporaryOverride = true
        stoppedManuallyOnCurrentNetwork = false
        append("用户已临时开启共享（下次切换网络后自动恢复热点策略）。")
        evaluateHotspotState(reason: "临时开启")
        if !running && !desired && selectedDevice != nil {
            startInternal(automaticByHotspot: false)
        }
    }
    private func persistHotspotRules() {
        if let data = try? JSONEncoder().encode(hotspotRules) {
            defaults.set(data, forKey: "hotspotRules")
        }
    }
    private func evaluateHotspotState(reason: String) {
        guard initialized, !closing else { return }
        let evaluation = HotspotPolicy.evaluate(
            enabled: hotspotAutoEnabled,
            rules: hotspotRules,
            temporaryOverride: hotspotTemporaryOverride,
            snapshot: currentNetwork
        )
        switch evaluation {
        case .disabled:
            hotspotStatusText = "已关闭热点自动启停（常驻运行模式）"
            if hotspotStandby {
                hotspotStandby = false
                if !running && !desired { updateDisplay(title: "准备连接", detail: "启动共享后，另一台电脑就可以连接。") }
                updateDiscovery()
            }
        case .overrideActive:
            hotspotStatusText = "临时开启中（切换网络后自动恢复热点限制）"
            let wasStandby = hotspotStandby
            hotspotStandby = false
            if wasStandby {
                updateDiscovery()
                browser?.refresh()
            }
        case .standby(let standReason):
            hotspotStatusText = standReason
            hotspotAutoStartWork?.cancel(); hotspotAutoStartWork = nil
            if !hotspotStandby {
                hotspotStandby = true
                append("进入低占用待机：" + standReason)
            }
            stopDiscovery()
            discoveryStatus = "热点低占用待机中 · 已暂停局域网发现"
            if running || desired {
                stopInternal(byHotspotStandby: true)
            } else if !identityRejected {
                updateDisplay(title: "低占用待机中", detail: standReason)
            }
        case .matched(let rule):
            hotspotStatusText = "已命中热点：\(rule.label)"
            let wasStandby = hotspotStandby
            hotspotStandby = false
            if wasStandby {
                append("检测到目标热点（\(rule.label)），退出低占用待机（\(reason)）。")
                updateDiscovery()
                browser?.refresh()
            }
            if !running && !desired && !restarting && !stoppedManuallyOnCurrentNetwork && selectedDevice != nil && desktopReady {
                hotspotAutoStartWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, !self.closing, self.hotspotAutoEnabled, !self.hotspotStandby,
                          !self.stoppedManuallyOnCurrentNetwork, !self.running, !self.desired, !self.restarting,
                          self.selectedDevice != nil, self.desktopReady else { return }
                    self.startInternal(automaticByHotspot: true)
                }
                hotspotAutoStartWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + hotspotAutoStartDelay, execute: work)
            }
        }
    }
    func shutdown() {
        resetFailure()
        closing = true; generation = UUID(); cancelQueuedRecovery(); finishProbe(false); hotspotMonitor?.stop(); networkMonitor.cancel(); stopDiscovery()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }; workspaceObservers.removeAll()
        desired = false; channel?.send("stop")
        if let child = child {
            let deadline = Date().addingTimeInterval(5)
            while child.isRunning && Date() < deadline { usleep(50_000) }
            if child.isRunning { child.terminate() }
        }
        channel?.disconnect()
    }
    func readLog(_ text: String) {
        guard desired, !closing else { return }
        partial += text
        while let index = partial.firstIndex(of: "\n") {
            let line = String(partial[..<index]); partial.removeSubrange(...index); if observeConnectionOutput(line) { continue }; append(line)
            if line.contains("FATAL") || line.contains("ERROR") { detail = "启动遇到问题，请在“连接日志”中查看详情。" }
            if line.contains("accessibility") || line.contains("Accessibility") || line.contains("assistive devices") {
                desired = false
                recoveryBlocked = true
                detail = "请在系统设置中允许 LinkDesk 的辅助功能权限，然后再次启动。"
            }
        }
    }
    func handle(_ message: String) {
        guard desired, !closing else { return }
        let pieces = message.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let command = String(pieces[0]); let args = pieces.count > 1 ? String(pieces[1]) : ""
        switch command {
        case "pong": if args == probeNonce { finishProbe(true) }
        case "hello": coreReady = true; updateDiscovery(); title = server ? "等待所选设备" : "正在连接所选设备"; detail = "加密连接开启，网络恢复后会自动重连。"
        case "connectionState":
            let wasConnected = connected
            connected = args == "Connected"; if connected && desired { connectionRecovered() }
            if !wasConnected && connected {
                browser?.refresh()
                if server { sendLayoutSync(serverLayout: layout, senderRole: "server") }
            }
            title = connected ? "两台电脑已连接" : (running ? (server ? "等待所选设备" : "正在重连") : "已停止")
            detail = connected ? "可以把指针移到另一台电脑，键盘会跟随。" : "保持两台电脑联网，连接会自动恢复。"
        case "connectedClients":
            guard server else { return }
            let wasConnected = connected
            connected = !args.isEmpty; if connected && desired { connectionRecovered() }; title = connected ? "两台电脑已连接" : "等待所选设备"
            if !wasConnected && connected {
                sendLayoutSync(serverLayout: layout, senderRole: "server")
            }
            detail = connected ? "已连接：\(args) · 加密传输" : "另一台电脑恢复联网后会自动连接。"
        case "peerFingerprint":
            guard let pin = PeerStore.pin(args), !handledFingerprints.contains(pin) else { return }
            handledFingerprints.insert(pin)
            if pin != selectedDevice?.fingerprint { stop(); identityRejected = true; recoveryBlocked = true; title = "设备身份不一致"; detail = "对方指纹与所选设备不同，连接已停止。请先在设备列表重新核对身份。"; append("拒绝身份不一致的连接；没有修改配对。") }
        case "connectionRefused": connected = false; refusalDetail = LinkConfiguration.refusalMessage(args); title = "连接被拒绝"; detail = refusalDetail
        default: break
        }
        if !connected { showConnectionFailure() }
    }
    func trustPeer() {
        guard let id = pendingPairID, let value = pairing, PeerStore.pin(value) == id else { return }
        do { stop(); try peers?.setInput(inputSettings); try peers?.pair(id); applySelected(restoreInput: true); refreshDevices(); pairing = nil; pendingPairID = nil; save(); title = "已选择 \(selectedLabel)"; detail = "指纹已绑定。点击启动共享，并在另一端选择本机。" } catch { issue = error.localizedDescription }
    }
    func syncLogin() { loginEnabled = SMAppService.mainApp.status == .enabled }
    func setLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister(); cancelAutomaticStart() }
            syncLogin()
            if value && !loginEnabled { issue = "请在系统设置的“登录项与扩展”中批准 LinkDesk。"; SMAppService.openSystemSettingsLoginItems() }
        } catch { syncLogin(); issue = "自启动设置未生效：\(error.localizedDescription)。请先把 LinkDesk 移到“应用程序”目录后重试。" }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    static weak var pendingModel: LinkModel?
    weak var model: LinkModel?
    weak var mainWindow: NSWindow?
    private var hostedWindow: NSWindow?
    var openMainWindow: (() -> Void)?
    var item: NSStatusItem?
    func registerWindow(_ window: NSWindow?) {
        guard let window = window else { return }
        mainWindow = window
        window.delegate = self
        window.title = "LinkDesk"
        window.isRestorable = false
    }
    private func findMainWindow() -> NSWindow? {
        if let window = mainWindow { return window }
        if let window = hostedWindow { return window }
        return NSApp.windows.first(where: { $0.title == "LinkDesk" })
    }
    private func presentFallbackWindow() {
        if let window = findMainWindow() {
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return
        }
        guard let model = model ?? Self.pendingModel else { return }
        attach(model: model)
        let controller = NSHostingController(rootView: LinkDeskMainContent(model: model, delegate: self))
        let window = NSWindow(contentViewController: controller)
        window.title = "LinkDesk"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 1030, height: 720))
        window.isRestorable = false
        window.delegate = self
        window.center()
        hostedWindow = window
        mainWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
    private var cancellables: Set<AnyCancellable> = []
    private let statusMenuItem = NSMenuItem(title: "状态：准备连接", action: nil, keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "启动共享", action: #selector(toggleSharing), keyEquivalent: "")
    private let overrideMenuItem = NSMenuItem(title: "临时开启共享", action: #selector(temporaryOverride), keyEquivalent: "")
    func attach(model: LinkModel) {
        guard self.model !== model else { return }
        self.model = model
        cancellables.removeAll()
        Publishers.CombineLatest3(model.$connected, model.$running, model.$hotspotStandby)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected, running, standby in
                self?.updateStatusIcon(connected: connected, running: running, standby: standby)
            }
            .store(in: &cancellables)
        updateStatusIcon(connected: model.connected, running: model.running, standby: model.hotspotStandby)
    }
    private func updateStatusIcon(connected: Bool, running: Bool, standby: Bool) {
        guard let button = item?.button else { return }
        let symbolName: String
        let tooltip: String
        let dimmed: Bool
        if standby {
            symbolName = "moon.zzz.fill"
            tooltip = "LinkDesk · 低占用待机中"
            dimmed = true
        } else if connected {
            symbolName = "rectangle.connected.to.line.below"
            tooltip = "LinkDesk · 两台电脑已连接"
            dimmed = false
        } else if running {
            symbolName = "dot.radiowaves.left.and.right"
            tooltip = "LinkDesk · 等待连接"
            dimmed = false
        } else {
            symbolName = "rectangle.connected.to.line.below"
            tooltip = "LinkDesk · 已停止"
            dimmed = true
        }
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        button.appearsDisabled = dimmed
        button.toolTip = tooltip
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let existing = others.first {
                existing.activate(options: [.activateIgnoringOtherApps])
                NSApp.terminate(nil)
                return
            }
        }
        if let url = Bundle.main.url(forResource: "LinkDesk", withExtension: "icns"), let icon = NSImage(contentsOf: url) { NSApp.applicationIconImage = icon }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item?.button?.image = NSImage(systemSymbolName: "rectangle.connected.to.line.below", accessibilityDescription: "LinkDesk")
        if let pending = Self.pendingModel {
            attach(model: pending)
            pending.beginAutomaticStart()
        } else if let model = model {
            updateStatusIcon(connected: model.connected, running: model.running, standby: model.hotspotStandby)
        }
        let menu = NSMenu()
        menu.delegate = self
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        let open = NSMenuItem(title: "打开 LinkDesk", action: #selector(showWindow), keyEquivalent: ""); open.target = self; menu.addItem(open)
        toggleMenuItem.target = self; menu.addItem(toggleMenuItem)
        overrideMenuItem.target = self; menu.addItem(overrideMenuItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出并停止共享", action: #selector(quitApp), keyEquivalent: ""); quit.target = self; menu.addItem(quit)
        item?.menu = menu
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self else { return }
            if self.findMainWindow() == nil {
                self.showWindow()
            }
        }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let model = model else { return }
        let stateLabel = model.hotspotStandby ? "低占用待机中" : model.title
        statusMenuItem.title = "状态：" + stateLabel
        toggleMenuItem.title = model.running ? "停止共享" : "启动共享"
        toggleMenuItem.isEnabled = model.running || model.selectedDevice != nil
        overrideMenuItem.isHidden = !model.hotspotStandby
        overrideMenuItem.isEnabled = model.selectedDevice != nil
    }
    @objc func toggleSharing() {
        guard let model = model else { return }
        if model.running { model.stop() }
        else if model.selectedDevice != nil { model.start() }
        else { showWindow(); model.tab = "devices" }
    }
    @objc func temporaryOverride() {
        guard let model = model else { return }
        model.enableHotspotTemporaryOverride()
    }
    @objc func showWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        if let window = findMainWindow() {
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return
        }
        if let openMainWindow = openMainWindow {
            openMainWindow()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self = self else { return }
                if let window = self.findMainWindow() {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                } else {
                    self.presentFallbackWindow()
                }
            }
            return
        }
        presentFallbackWindow()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return findMainWindow() == nil
    }
    @objc func quitApp() { NSApp.terminate(nil) }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model?.background == true {
            mainWindow = sender
            sender.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
            return false
        }
        NSApp.terminate(nil); return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { model?.shutdown() }
}
struct WindowHook: NSViewRepresentable {
    let delegate: AppDelegate
    func makeNSView(context: Context) -> NSView { let view = NSView(); DispatchQueue.main.async { delegate.registerWindow(view.window) }; return view }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct LinkDeskMainContent: View {
    @ObservedObject var model: LinkModel
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        RootView(model: model)
            .background(WindowHook(delegate: delegate))
            .onAppear {
                delegate.attach(model: model)
                delegate.openMainWindow = { openWindow(id: "main") }
            }
            .alert("需要处理", isPresented: Binding(get: { model.issue != nil }, set: { if !$0 { model.issue = nil } })) {
                if model.issue?.contains("设备控制") == true || model.issue?.contains("辅助功能") == true { Button("打开系统设置") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!); model.issue = nil } }
                Button("知道了") { model.issue = nil }
            } message: { Text(model.issue ?? "") }
            .sheet(isPresented: Binding(get: { model.pairing != nil }, set: { if !$0 { model.pairing = nil } })) {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "lock.shield").font(.system(size: 32)).foregroundStyle(accent)
                    Text("确认 \(model.pairingLabel)").font(.title2.bold())
                    Text("请与另一台电脑显示的本地指纹核对。只有完全一致时才允许配对。")
                    Text(model.pairing ?? "").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    HStack { Button("暂不配对") { model.pairing = nil }; Spacer(); Button("指纹一致，配对并选择") { model.trustPeer() }.buttonStyle(.borderedProminent).tint(accent) }
                }.padding(28).frame(width: 480)
            }
    }
}

@main struct LinkDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model: LinkModel
    init() {
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        let sharedModel = LinkModel()
        _model = StateObject(wrappedValue: sharedModel)
        AppDelegate.pendingModel = sharedModel
    }
    var body: some Scene {
        Window("LinkDesk", id: "main") {
            LinkDeskMainContent(model: model, delegate: delegate)
        }.defaultSize(width: 1030, height: 720).windowResizability(.contentSize)
    }
}

struct RootView: View {
    @ObservedObject var model: LinkModel
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 10) { Image(systemName: "rectangle.connected.to.line.below").font(.title2).foregroundStyle(accent); Text("LinkDesk").font(.system(size: 22, weight: .bold)) }
                Text("一套键鼠，两台电脑").font(.caption).foregroundStyle(.secondary)
                VStack(spacing: 8) {
                    nav("connection", "电脑连接", "rectangle.connected.to.line.below")
                nav("devices", "配对设备", "link")
                    nav("settings", "偏好设置", "slider.horizontal.3")
                    nav("input", "键盘与鼠标", "keyboard")
                    nav("logs", "连接日志", "text.alignleft")
                }.padding(.top, 16)
                Spacer()
                Label("基于 Deskflow 1.27", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
                Text("LinkDesk · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版本")").font(.caption2).foregroundStyle(.tertiary)
            }.padding(24).frame(width: 210).frame(maxHeight: .infinity).background(.white.opacity(0.72))
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) { Text(model.tab == "connection" ? "让工作自然流动" : model.tab == "devices" ? "配对与选择设备" : model.tab == "settings" ? "按你的习惯运行" : model.tab == "input" ? "熟悉的按键，顺手的滚动" : "连接日志").font(.system(size: 28, weight: .bold)); Text(model.tab == "connection" ? "把注意力留给工作，让键鼠跟随你。" : model.tab == "devices" ? "连接所选电脑，身份由完整指纹确认。" : model.tab == "settings" ? "设置一次，以后轻松连接。" : model.tab == "input" ? "按键映射与滚动设置，在这里一起调整。" : "这里记录真实的连接与错误信息。").foregroundStyle(.secondary) }
                        Spacer()
                        Text("MAC").font(.caption.bold()).tracking(2).padding(.horizontal, 12).padding(.vertical, 8).background(.white, in: Capsule())
                    }
                    if model.tab == "connection" { connection }
                    else if model.tab == "devices" { deviceView }
                    else if model.tab == "settings" { settings }
                    else if model.tab == "input" { inputView }
                    else { logView }
                }.padding(32)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.frame(minWidth: 1000, minHeight: 680).background(paper).foregroundStyle(ink)
    }
    func nav(_ id: String, _ label: String, _ icon: String) -> some View {
        Button { model.tab = id } label: { Label(label, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).padding(13).background(model.tab == id ? accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(model.tab == id ? accent : ink).contentShape(RoundedRectangle(cornerRadius: 12)) }.buttonStyle(.plain).frame(maxWidth: .infinity)
    }
    @ViewBuilder var connection: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Circle().fill(model.connected ? Color.green : model.running ? accent : .gray).frame(width: 9, height: 9)
                Text(model.title).font(.headline)
                Spacer()
                Label(model.connected ? "已加密" : "加密连接", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
            }
            Text(model.detail).font(.callout).foregroundStyle(.secondary)
            if model.hotspotStandby {
                HStack(spacing: 12) {
                    Image(systemName: "moon.zzz.fill").foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已进入后台低占用待机").font(.subheadline.weight(.semibold))
                        Text(model.hotspotStatusText).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("临时开启") { model.enableHotspotTemporaryOverride() }.buttonStyle(.bordered)
                }.padding(12).background(paper, in: RoundedRectangle(cornerRadius: 12))
            } else if model.hotspotTemporaryOverride {
                HStack(spacing: 12) {
                    Image(systemName: "bolt.fill").foregroundStyle(accent)
                    Text("当前处于临时开启状态，下次切换网络后将自动恢复热点策略。").font(.caption).foregroundStyle(.secondary)
                }.padding(10).background(paper, in: RoundedRectangle(cornerRadius: 12))
            }
            ScreenArrangementCanvas(model: model)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.server ? "另一台电脑连接这个地址" : "连接共享端地址").font(.caption).foregroundStyle(.secondary)
                    Text(model.server ? (model.addresses.first ?? "尚未获取网络地址") : model.host).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                }
                Spacer()
                if model.server { Button("刷新地址") { model.refreshAddresses() }.buttonStyle(.borderless) }
                Button(model.running ? "停止共享" : "启动共享") { model.running ? model.stop() : model.start() }.buttonStyle(.borderedProminent).tint(accent).controlSize(.large)
            }
            Divider().padding(.top, 4)
            HStack(spacing: 12) {
                Text("切换方式").font(.caption).foregroundStyle(.secondary)
                Picker("切换方式", selection: $model.switchDelay) {
                    Text("立即切换").tag(0)
                    Text("停留 250 毫秒").tag(250)
                    Text("停留 500 毫秒").tag(500)
                    Text("停留 1 秒").tag(1000)
                }.labelsHidden().frame(width: 145).disabled(!model.server).onChange(of: model.switchDelay) { _ in model.saveAndApply() }
                Text(model.server ? "指针移到对方屏幕边缘时切换，选择“停留”可防误触。" : "位置与切换方式由共享键鼠的电脑设置。")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("选择配对设备") { model.tab = "devices" }.buttonStyle(.borderless)
            }
            Divider()
            Text("本机指纹 · 首次配对时供另一台电脑核对").font(.caption).foregroundStyle(.secondary)
            Text(model.localFingerprint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.padding(26).background(.white, in: RoundedRectangle(cornerRadius: 22))
        Label(model.discoveryStatus, systemImage: "antenna.radiowaves.left.and.right").font(.caption).foregroundStyle(.secondary)
    }
    func computer(_ name: String, _ subtitle: String, _ symbol: String) -> some View {
        VStack(spacing: 13) { Image(systemName: symbol).font(.system(size: 52, weight: .light)).foregroundStyle(ink.opacity(0.75)); Text(name).font(.headline).lineLimit(1); Text(subtitle).font(.caption).foregroundStyle(.secondary) }.frame(maxWidth: .infinity).padding(20).background(paper, in: RoundedRectangle(cornerRadius: 16))
    }
    @ViewBuilder var deviceView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("选择当前连接的电脑").font(.headline); Spacer(); Button("刷新发现") { model.refreshDiscovery() }.buttonStyle(.bordered) }
            Text("可以配对多台电脑，每次选择一台连接。名称相同也会按指纹区分，地址变化不会改变设备身份。").font(.callout).foregroundStyle(.secondary)
            Text(model.discoveryStatus).font(.caption).foregroundStyle(.secondary)
            if model.devices.isEmpty { Text("尚未发现设备。请在另一台电脑打开新版 LinkDesk，并在两端分别选择共享与接收；也可在下方手动添加。").foregroundStyle(.secondary).padding(.vertical, 12) }
            ForEach(model.devices) { device in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: device.platform == "macOS" ? "laptopcomputer" : "desktopcomputer").foregroundStyle(accent)
                        Text(device.label).font(.headline)
                        Spacer()
                        Text(model.selectedDevice?.id == device.id ? "当前选择" : device.paired ? "已配对" : "未配对").font(.caption).foregroundStyle(device.paired ? accent : .secondary)
                    }
                    Text("\(device.platformLabel) · \(device.roleLabel) · \(device.online ? "应用在线" : "上次地址") · \(device.address)").font(.caption).foregroundStyle(.secondary)
                    Text("指纹 \(device.shortID)").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    DisclosureGroup("完整指纹") { Text(device.formattedFingerprint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, 8) }.font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(device.paired ? "选择连接" : "核对指纹并配对") { model.chooseDevice(device.id) }.buttonStyle(.borderedProminent).tint(accent)
                        if device.paired {
                            Button("重命名") { model.renameText = device.alias.isEmpty ? device.name : device.alias; model.renameID = device.id }.buttonStyle(.bordered)
                            if model.selectedDevice?.id == device.id { Button("更新地址") { model.addressText = device.address; model.addressID = device.id }.buttonStyle(.bordered) }
                            Button("忘记设备") { model.forgetID = device.id }.buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }.disabled(model.running)
                }.padding(18).background(paper, in: RoundedRectangle(cornerRadius: 16))
            }
            if model.running { Text("请先停止共享，再切换或忘记设备。").font(.caption).foregroundStyle(.secondary) }
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        DisclosureGroup("手动添加设备（发现不可用时）") {
            VStack(alignment: .leading, spacing: 16) {
                field("对方本机名称", $model.manualName)
                field("对方地址", $model.manualAddress)
                field("完整指纹", $model.manualFingerprint)
                HStack { Text("对方系统").frame(width: 100, alignment: .leading); Picker("对方系统", selection: $model.manualPlatform) { Text("未知").tag("unknown"); Text("macOS").tag("macOS"); Text("Windows").tag("Windows") }.labelsHidden() }
                Text("名称、地址和完整指纹都从另一台电脑的连接页获取。另一端用途应设为" + (model.server ? "接收键鼠。" : "共享键鼠。")).font(.caption).foregroundStyle(.secondary)
                Button("添加并核对指纹") { model.addManualDevice() }.buttonStyle(.borderedProminent).tint(accent)
            }.padding(.top, 16).disabled(model.running)
        }.padding(24).background(.white.opacity(0.7), in: RoundedRectangle(cornerRadius: 20))
        .sheet(isPresented: Binding(get: { model.renameID != nil }, set: { if !$0 { model.renameID = nil } })) {
            VStack(alignment: .leading, spacing: 18) { Text("设备备注名称").font(.title2.bold()); TextField("备注名称", text: $model.renameText).textFieldStyle(.roundedBorder); Text("只改变本机列表中的备注，指纹和对方名称保持不变。").font(.caption).foregroundStyle(.secondary); HStack { Button("取消") { model.renameID = nil }; Spacer(); Button("保存") { if let id = model.renameID { model.renameDevice(id, alias: model.renameText) }; model.renameID = nil }.buttonStyle(.borderedProminent).tint(accent) } }.padding(28).frame(width: 420)
        }
        .sheet(isPresented: Binding(get: { model.addressID != nil }, set: { if !$0 { model.addressID = nil } })) {
            VStack(alignment: .leading, spacing: 18) {
                Text("更新设备地址").font(.title2.bold())
                TextField("对方 IP 地址或主机名", text: $model.addressText).textFieldStyle(.roundedBorder)
                Text("填写对方连接页显示的地址。配对身份不变，连接时仍会核对原有指纹；自动发现仍可更新地址。").font(.caption).foregroundStyle(.secondary)
                HStack { Button("取消") { model.addressID = nil }; Spacer(); Button("保存地址") {
                    do { if let id = model.addressID { try model.updateSelectedAddress(id, address: model.addressText) }; model.addressID = nil }
                    catch { model.issue = error.localizedDescription }
                }.buttonStyle(.borderedProminent).tint(accent) }
            }.padding(28).frame(width: 440)
        }
        .alert("忘记这台设备？", isPresented: Binding(get: { model.forgetID != nil }, set: { if !$0 { model.forgetID = nil } })) {
            Button("取消", role: .cancel) { model.forgetID = nil }; Button("忘记设备", role: .destructive) { if let id = model.forgetID { model.forgetDevice(id) }; model.forgetID = nil }
        } message: { Text("将撤销配对；再次连接需要重新核对完整指纹。") }
    }
    @ViewBuilder var settings: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("启动与后台").font(.headline)
            settingRow("登录后自启动", "登录 Mac 后只打开应用，不会强制开始共享。", Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
            Divider()
            settingRow("启动后自动开始共享", "默认关闭。开启后等待登录桌面与显示路径稳定，恢复上次主动开始且未停止的共享。", $model.autoStartOnLaunch)
            Divider()
            settingRow("网络恢复与唤醒后重连", "保留正常核心；只恢复已开始的共享。手动停止后保持停止。", $model.autoConnect)
            Divider()
            settingRow("关闭窗口后留在后台", "窗口关闭后隐藏程序坞图标并在后台继续运行，通过顶部菜单栏图标重新打开。", $model.background)
            Divider()
            settingRow("局域网发现与自动查找", "发现同一局域网的电脑，核对所选设备身份后更新地址。", $model.allowDiscovery)
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("热点自动启停（后台低占用）").font(.headline)
                Spacer()
                if model.hotspotStandby {
                    Text("低占用待机中").font(.caption.bold()).foregroundStyle(accent)
                }
            }
            settingRow("仅在指定热点自动开启共享", "连上指定热点（按网关 MAC / 网段自动识别，无需定位权限）自动开启共享；离开热点自动关闭核心并暂停发现，后台几乎零占用。", $model.hotspotAutoEnabled)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("当前网络：" + model.currentNetwork.summaryText).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("策略状态：" + model.hotspotStatusText).font(.caption).foregroundStyle(model.hotspotStandby ? accent : .secondary)
            }
            HStack(spacing: 12) {
                Button("一键添加当前热点") { model.addCurrentHotspotRule() }.buttonStyle(.borderedProminent).tint(accent)
                Button("刷新检测") { model.refreshHotspotSnapshot() }.buttonStyle(.bordered)
                if model.hotspotStandby {
                    Button("临时开启一次") { model.enableHotspotTemporaryOverride() }.buttonStyle(.bordered)
                }
                Spacer()
            }
            if model.hotspotRules.isEmpty {
                Text("尚未添加热点规则。请先连上台式机的热点，然后点击上方“一键添加当前热点”。").font(.caption).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.hotspotRules) { rule in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(rule.label).font(.subheadline.weight(.medium))
                                    Text(rule.matchBySubnetOnly ? "宽松 · 忽略 MAC 变化" : "严格 · 校验网关 MAC")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background((rule.matchBySubnetOnly ? accent : Color.gray).opacity(0.12), in: Capsule())
                                        .foregroundStyle(rule.matchBySubnetOnly ? accent : .secondary)
                                }
                                Text([
                                    rule.subnetCIDR.map { "网段 \($0)" },
                                    rule.gatewayIP.map { "网关 \($0)" },
                                    rule.gatewayMac.map { "MAC \($0)" },
                                    rule.ssid.map { "Wi-Fi \($0)" }
                                ].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(rule.matchBySubnetOnly ? "严格 MAC" : "忽略 MAC") { model.toggleHotspotRuleLooseMatch(rule.id) }
                                .buttonStyle(.bordered).controlSize(.small)
                            Button("删除") { model.removeHotspotRule(rule.id) }.buttonStyle(.borderless).foregroundStyle(.secondary)
                        }.padding(10).background(paper, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        VStack(alignment: .leading, spacing: 16) {
            Text("传输与剪贴板").font(.headline)
            HStack(spacing: 12) {
                Text("剪贴板同步上限").frame(width: 110, alignment: .leading)
                Picker("剪贴板同步上限", selection: $model.clipboardLimitMB) {
                    Text("关闭剪贴板同步").tag(0)
                    Text("1 MB（推荐，防大图卡顿）").tag(1)
                    Text("3 MB").tag(3)
                    Text("10 MB").tag(10)
                }.labelsHidden().frame(width: 220).onChange(of: model.clipboardLimitMB) { _ in model.saveAndApply() }
                Spacer()
            }
            Text("剪贴板与键鼠共用同一加密通道，限制单次同步上限可防止切屏时传输大图造成鼠标短暂卡顿。").font(.caption).foregroundStyle(.secondary)
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        VStack(alignment: .leading, spacing: 16) {
            Text("显示保护").font(.headline)
            settingRow("允许远程键鼠请求点亮屏幕", "默认关闭。接收端只在实际远程输入时请求，每次熄屏最多一次；连接和切换电脑不主动点亮。", $model.wakeDisplayOnRemoteInput)
            Text("这是接收端本机的设置。普通键鼠输入仍可能被系统视为活动，不控制另一台电脑的显示器。").font(.caption).foregroundStyle(.secondary)
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        VStack(alignment: .leading, spacing: 16) {
            Text("电脑与网络").font(.headline)
            HStack(spacing: 8) {
                Text("本机用途").frame(width: 100, alignment: .leading)
                Picker("本机用途", selection: $model.server) { Text("共享本机键鼠").tag(true); Text("接收另一台电脑的键鼠").tag(false) }.labelsHidden().pickerStyle(.segmented).disabled(model.running)
            }
            field("本机名称", $model.localName)
            Text("当前选择：" + model.selectedLabel)
            Text("Mac 与 Windows 都可共享或接收键鼠。两台电脑连接同一路由器、热点或可互通的局域网即可，无需固定的热点形式。更改用途前请先停止两端共享。") .font(.caption).foregroundStyle(.secondary)
            HStack { Button("保存电脑信息") { model.saveAndApply() }.buttonStyle(.bordered); Spacer() }
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        Button("打开设备控制权限设置") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }.buttonStyle(.borderless)
        Text("已内置连接核心。首次配对请核对两端显示的本机指纹；已有配对会自动迁移。快捷键暂未设置。") .font(.caption).foregroundStyle(.secondary)
    }
    func settingRow(_ title: String, _ subtitle: String, _ value: Binding<Bool>) -> some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 5) { Text(title).font(.system(size: 14, weight: .semibold)); Text(subtitle).font(.caption).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading)
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).tint(accent).accessibilityLabel(title).accessibilityHint(subtitle)
        }
    }
    func field(_ label: String, _ value: Binding<String>) -> some View { HStack(spacing: 8) { Text(label).frame(width: 100, alignment: .leading); TextField(label, text: value).textFieldStyle(.roundedBorder) } }
    @ViewBuilder var inputView: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("控制另一台电脑时的按键映射").font(.headline)
            Text(model.server ? "作用于 \(model.selectedLabel)，本机按键保持原样。" : "按键映射由共享端设置，请在另一台电脑的 LinkDesk 调整。") .font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 16) {
                HStack { Button("跨系统常用习惯") { model.inputPreset(true) }; Button("保持原样") { model.inputPreset(false) } }.buttonStyle(.bordered)
                modifierRow("Command / ⌘", $model.commandMap)
                modifierRow("Control / ⌃", $model.controlMap)
                modifierRow("Option / ⌥", $model.optionMap)
                modifierRow("Shift / ⇧", $model.shiftMap)
                Text("不同系统默认交换 Command/Windows 与 Ctrl/Control，同系统保持原样。设置分别随所选设备保存。") .font(.caption).foregroundStyle(.secondary)
            }.disabled(!model.server)
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        VStack(alignment: .leading, spacing: 18) {
            Text("共享给另一台电脑时的触控板与灵敏度").font(.headline)
            Text(model.server ? "当 Mac 同时使用外接鼠标（如 Mos）和内置触控板时，可单独调节 Mac 触控板发往 Windows 的滚动方向与灵敏度，也可微调远程指针速度，均不影响外接鼠标滚轮与 Mac 本机。" : "此项由共享键鼠端的 Mac 设置。").font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 18) {
                settingRow("反转远程触控板纵向滚动", "Mac 触控板上下滑动在对方电脑反向时开启（不影响外接鼠标）。", $model.invertTrackpadVertical)
                settingRow("反转远程触控板横向滚动", "Mac 触控板左右滑动在对方电脑反向时开启。", $model.invertTrackpadHorizontal)
                scrollSpeed("触控板纵向滚动灵敏度", $model.trackpadVerticalSpeed)
                scrollSpeed("触控板横向滚动灵敏度", $model.trackpadHorizontalSpeed)
                pointerSpeed("远程指针移动灵敏度", $model.remotePointerSpeed)
                Button("恢复触控板与灵敏度默认值") {
                    model.invertTrackpadVertical = false
                    model.invertTrackpadHorizontal = false
                    model.trackpadVerticalSpeed = 1.0
                    model.trackpadHorizontalSpeed = 1.0
                    model.remotePointerSpeed = 1.0
                }.buttonStyle(.bordered)
            }.disabled(!model.server)
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        VStack(alignment: .leading, spacing: 18) {
            Text("接收键鼠时的滚动").font(.headline)
            Text(model.server ? "接收端的滚动方向与速度，请在另一台电脑的“键盘与鼠标”设置。" : "仅调整这台 Mac 收到的远程滚动，不修改本机鼠标或 Mos。") .font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 18) {
                settingRow("反转纵向滚动", "远程滚轮上下方向相反时开启。", $model.invertVertical)
                settingRow("反转横向滚动", "单独调整左右滚动方向。", $model.invertHorizontal)
                scrollSpeed("纵向滚动速度", $model.verticalSpeed)
                scrollSpeed("横向滚动速度", $model.horizontalSpeed)
                Button("恢复滚动默认值") { model.invertVertical = false; model.invertHorizontal = false; model.verticalSpeed = 1; model.horizontalSpeed = 1 }.buttonStyle(.bordered)
            }.disabled(model.server)
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
        HStack { Text(model.running ? "修改后会自动保存并重新加载共享连接。" : "修改后会自动保存，下次启动共享生效。") .font(.caption).foregroundStyle(.secondary); Spacer(); Button("立即保存并应用") { model.saveAndApply() }.buttonStyle(.borderedProminent).tint(accent) }
    }
    func modifierRow(_ label: String, _ value: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(label).frame(width: 140, alignment: .leading)
            Picker(label, selection: value) {
                Text("Ctrl / Control").tag("ctrl"); Text("Windows / Command").tag("super")
                Text("Alt / Option").tag("alt"); Text("Shift").tag("shift")
                Text("Meta").tag("meta"); Text("AltGr").tag("altgr"); Text("不发送此修饰键").tag("none")
            }.labelsHidden().frame(maxWidth: .infinity)
        }
    }
    func scrollSpeed(_ title: String, _ value: Binding<Double>) -> some View {
        HStack(spacing: 16) { Text(title).frame(width: 155, alignment: .leading); Slider(value: value, in: 0.1...3, step: 0.1).accessibilityLabel(title); Text(String(format: "%.1f×", value.wrappedValue)).monospacedDigit().frame(width: 50) }
    }
    func pointerSpeed(_ title: String, _ value: Binding<Double>) -> some View {
        HStack(spacing: 16) { Text(title).frame(width: 155, alignment: .leading); Slider(value: value, in: 0.3...3, step: 0.1).accessibilityLabel(title); Text(String(format: "%.1f×", value.wrappedValue)).monospacedDigit().frame(width: 50) }
    }
    var logView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("最近 300 条记录").font(.headline); Spacer(); Button("复制日志") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.logs.joined(separator: "\n"), forType: .string) }; Button("清空显示") { model.logs.removeAll() } }
            Text(model.logs.isEmpty ? "还没有连接记录。启动共享后，这里会显示日志。" : model.logs.joined(separator: "\n")).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, minHeight: 360, alignment: .topLeading)
        }.padding(24).background(.white, in: RoundedRectangle(cornerRadius: 20))
    }
}

private final class CanvasDragState: ObservableObject {
    @Published var dragOffset: CGSize = .zero
    @Published var hoverLayout: String?
    @Published var dragging = false
}

struct ScreenArrangementCanvas: View {
    @ObservedObject var model: LinkModel
    @StateObject private var dragState = CanvasDragState()

    private let cardSize = CGSize(width: 176, height: 78)

    private var canArrange: Bool {
        model.selectedDevice != nil
    }

    private var activeLayout: String {
        ["up", "down", "left", "right"].contains(model.layout) ? model.layout : "right"
    }

    private func centerPoint(for layout: String, in size: CGSize) -> CGPoint {
        let cx = size.width / 2
        let cy = size.height / 2
        let dx = min(max(cardSize.width + 44, size.width * 0.30), size.width / 2 - cardSize.width / 2 - 12)
        let dy: CGFloat = 92
        switch layout {
        case "up": return CGPoint(x: cx, y: cy - dy)
        case "down": return CGPoint(x: cx, y: cy + dy)
        case "left": return CGPoint(x: cx - dx, y: cy)
        case "right": return CGPoint(x: cx + dx, y: cy)
        default: return CGPoint(x: cx + dx, y: cy)
        }
    }

    private func nearestLayout(for point: CGPoint, in size: CGSize) -> String {
        let vx = point.x - size.width / 2
        let vy = point.y - size.height / 2
        if abs(vx) >= abs(vy) {
            return vx >= 0 ? "right" : "left"
        }
        return vy >= 0 ? "down" : "up"
    }

    private func slotTitle(_ layout: String) -> String {
        switch layout {
        case "up": return "上方"
        case "down": return "下方"
        case "left": return "左侧"
        default: return "右侧"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geo in
                let size = geo.size
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let peerBase = centerPoint(for: activeLayout, in: size)
                let peerPos = CGPoint(x: peerBase.x + dragState.dragOffset.width, y: peerBase.y + dragState.dragOffset.height)
                let targetLayout = dragState.hoverLayout ?? activeLayout
                let arrowPos = CGPoint(x: (center.x + peerPos.x) / 2, y: (center.y + peerPos.y) / 2)
                let arrowName = (targetLayout == "up" || targetLayout == "down") ? "arrow.up.arrow.down" : "arrow.left.arrow.right"

                ZStack {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(paper)

                    ForEach(["up", "down", "left", "right"], id: \.self) { dir in
                        let slotPos = centerPoint(for: dir, in: size)
                        let isHighlighted = dragState.hoverLayout == dir && dir != activeLayout
                        if dir != activeLayout || dragState.dragging {
                            RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(
                                    isHighlighted ? accent : Color.gray.opacity(canArrange ? 0.32 : 0.14),
                                    style: StrokeStyle(lineWidth: isHighlighted ? 2 : 1.2, dash: isHighlighted ? [] : [5, 4])
                                )
                                .background(
                                    RoundedRectangle(cornerRadius: 14)
                                        .fill(isHighlighted ? accent.opacity(0.10) : Color.white.opacity(0.35))
                                )
                                .overlay {
                                    Text(canArrange ? "放到\(slotTitle(dir))" : slotTitle(dir))
                                        .font(.caption2.weight(isHighlighted ? .semibold : .regular))
                                        .foregroundStyle(isHighlighted ? accent : .secondary)
                                }
                                .frame(width: cardSize.width, height: cardSize.height)
                                .contentShape(RoundedRectangle(cornerRadius: 14))
                                .position(slotPos)
                                .onTapGesture {
                                    guard canArrange, model.layout != dir else { return }
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                        model.applyLayoutFromUser(dir)
                                    }
                                }
                        }
                    }

                    Image(systemName: arrowName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(6)
                        .background(Circle().fill(.white.opacity(0.92)))
                        .position(arrowPos)

                    // 本机固定中心卡片
                    HStack(spacing: 10) {
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.localName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(model.server ? "本机 · 共享键鼠" : "本机 · 接收键鼠")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .frame(width: cardSize.width, height: cardSize.height)
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(.white)
                            .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(accent.opacity(0.25), lineWidth: 1)
                    )
                    .position(center)

                    // 可拖拽的另一台电脑卡片
                    HStack(spacing: 10) {
                        Image(systemName: model.selectedDevice?.platform == "macOS" ? "laptopcomputer" : "desktopcomputer")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(ink.opacity(0.85))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.selectedLabel)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text((model.selectedDevice?.platformLabel ?? "未选设备") + " · 在\(slotTitle(activeLayout))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if canArrange {
                            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(width: cardSize.width, height: cardSize.height)
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(.white)
                            .shadow(color: .black.opacity(dragState.dragging ? 0.14 : 0.06), radius: dragState.dragging ? 10 : 6, y: dragState.dragging ? 4 : 2)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(dragState.dragging ? accent : Color.gray.opacity(0.18), lineWidth: dragState.dragging ? 1.8 : 1)
                    )
                    .scaleEffect(dragState.dragging ? 1.03 : 1.0)
                    .position(peerPos)
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 2, coordinateSpace: .named("arrangementCanvas"))
                            .onChanged { value in
                                guard canArrange else { return }
                                dragState.dragging = true
                                dragState.dragOffset = value.translation
                                let currentPoint = CGPoint(x: peerBase.x + value.translation.width, y: peerBase.y + value.translation.height)
                                dragState.hoverLayout = nearestLayout(for: currentPoint, in: size)
                            }
                            .onEnded { value in
                                guard canArrange else { return }
                                let finalPoint = CGPoint(x: peerBase.x + value.translation.width, y: peerBase.y + value.translation.height)
                                let nextLayout = nearestLayout(for: finalPoint, in: size)
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    dragState.dragging = false
                                    dragState.dragOffset = .zero
                                    dragState.hoverLayout = nil
                                }
                                model.applyLayoutFromUser(nextLayout)
                            }
                    )
                }
                .coordinateSpace(name: "arrangementCanvas")
            }
            .frame(height: 278)

            HStack {
                Text(!canArrange
                     ? "请先到“配对设备”选择另一台电脑，即可拖动调整相对位置。"
                     : (model.server
                        ? "按住另一台电脑拖动到本机的上、下、左、右即可调整相对位置（开启共享中也可直接拖动），两端自动同步并应用。"
                        : "按住另一台电脑拖动即可同步调整相对位置（开启共享中也可直接拖动，需共享端在线以实时生效）。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }
}

import Foundation

struct LinkInputSettings: Codable {
    var command = "super"
    var control = "ctrl"
    var option = "alt"
    var shift = "shift"
    var invertVertical = false
    var invertHorizontal = false
    var invertTrackpadVertical = false
    var invertTrackpadHorizontal = false
    var trackpadVerticalSpeed = 1.0
    var trackpadHorizontalSpeed = 1.0
    var remotePointerSpeed = 1.0
    var verticalSpeed = 1.0
    var horizontalSpeed = 1.0
    static let modifiers = ["ctrl", "super", "alt", "shift", "meta", "altgr", "none"]
    static let macToWindows = LinkInputSettings(command: "ctrl", control: "super")

    init(
        command: String = "super",
        control: String = "ctrl",
        option: String = "alt",
        shift: String = "shift",
        invertVertical: Bool = false,
        invertHorizontal: Bool = false,
        invertTrackpadVertical: Bool = false,
        invertTrackpadHorizontal: Bool = false,
        trackpadVerticalSpeed: Double = 1.0,
        trackpadHorizontalSpeed: Double = 1.0,
        remotePointerSpeed: Double = 1.0,
        verticalSpeed: Double = 1.0,
        horizontalSpeed: Double = 1.0
    ) {
        self.command = command
        self.control = control
        self.option = option
        self.shift = shift
        self.invertVertical = invertVertical
        self.invertHorizontal = invertHorizontal
        self.invertTrackpadVertical = invertTrackpadVertical
        self.invertTrackpadHorizontal = invertTrackpadHorizontal
        self.trackpadVerticalSpeed = trackpadVerticalSpeed
        self.trackpadHorizontalSpeed = trackpadHorizontalSpeed
        self.remotePointerSpeed = remotePointerSpeed
        self.verticalSpeed = verticalSpeed
        self.horizontalSpeed = horizontalSpeed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? "super"
        control = try c.decodeIfPresent(String.self, forKey: .control) ?? "ctrl"
        option = try c.decodeIfPresent(String.self, forKey: .option) ?? "alt"
        shift = try c.decodeIfPresent(String.self, forKey: .shift) ?? "shift"
        invertVertical = try c.decodeIfPresent(Bool.self, forKey: .invertVertical) ?? false
        invertHorizontal = try c.decodeIfPresent(Bool.self, forKey: .invertHorizontal) ?? false
        invertTrackpadVertical = try c.decodeIfPresent(Bool.self, forKey: .invertTrackpadVertical) ?? false
        invertTrackpadHorizontal = try c.decodeIfPresent(Bool.self, forKey: .invertTrackpadHorizontal) ?? false
        trackpadVerticalSpeed = try c.decodeIfPresent(Double.self, forKey: .trackpadVerticalSpeed) ?? 1.0
        trackpadHorizontalSpeed = try c.decodeIfPresent(Double.self, forKey: .trackpadHorizontalSpeed) ?? 1.0
        remotePointerSpeed = try c.decodeIfPresent(Double.self, forKey: .remotePointerSpeed) ?? 1.0
        verticalSpeed = try c.decodeIfPresent(Double.self, forKey: .verticalSpeed) ?? 1.0
        horizontalSpeed = try c.decodeIfPresent(Double.self, forKey: .horizontalSpeed) ?? 1.0
    }
    var valid: Bool {
        [command, control, option, shift].allSatisfy { Self.modifiers.contains($0) } &&
        verticalSpeed.isFinite && horizontalSpeed.isFinite &&
        trackpadVerticalSpeed.isFinite && trackpadHorizontalSpeed.isFinite && remotePointerSpeed.isFinite &&
        (0.1...10).contains(verticalSpeed) && (0.1...10).contains(horizontalSpeed) &&
        (0.1...10).contains(trackpadVerticalSpeed) && (0.1...10).contains(trackpadHorizontalSpeed) &&
        (0.1...10).contains(remotePointerSpeed)
    }
    var mapping: String {
        "modifierSuper=\(command)\nmodifierMeta=\(command)\nmodifierCtrl=\(control)\nmodifierAlt=\(option)\nmodifierShift=\(shift)"
    }
}

enum LinkConfiguration {
    static func validName(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,254}$", options: .regularExpression) != nil
    }
    static func validHost(_ value: String) -> Bool {
        // IPv4, DNS and bracketed IPv6 only; never permit INI sections or line injection.
        !value.isEmpty && value.count <= 255 && value.range(of: "^[A-Za-z0-9_.:\\[\\]-]+$", options: .regularExpression) != nil
    }
    static func validLayout(_ value: String) -> Bool {
        ["up", "down", "left", "right"].contains(value)
    }
    static func oppositeLayout(_ value: String) -> String {
        switch value {
        case "up": return "down"
        case "down": return "up"
        case "left": return "right"
        case "right": return "left"
        default: return "left"
        }
    }
    static func settings(local: String, peer: String, server: Bool, host: String, layout: String, configPath: String, input: LinkInputSettings = LinkInputSettings(), wakeDisplay: Bool = false, switchDelay: Int = 0, logPath: String? = nil, clipboardLimitMB: Int = 1) throws -> String {
        guard validName(local), validName(peer), local != peer else { throw NSError(domain: "LinkDesk", code: 1, userInfo: [NSLocalizedDescriptionKey: "电脑名称只能包含英文字母、数字、点、短横线和下划线，而且两台不能重名。"] ) }
        guard server || validHost(host) else { throw NSError(domain: "LinkDesk", code: 2, userInfo: [NSLocalizedDescriptionKey: "请输入有效的共享端 IP 地址或主机名。"] ) }
        guard input.valid else { throw NSError(domain: "LinkDesk", code: 3, userInfo: [NSLocalizedDescriptionKey: "请使用有效的按键映射及 0.1–10 倍滚动速度。"] ) }
        guard switchDelay >= 0, switchDelay <= 5000 else { throw NSError(domain: "LinkDesk", code: 4, userInfo: [NSLocalizedDescriptionKey: "切换停留时间须在 0–5000 毫秒之间。"] ) }
        let clampedClipboard = min(max(clipboardLimitMB, 0), 50)
        let clipboardOption = clampedClipboard > 0 ? "enableClipboard=true\nclipboardSize=\(clampedClipboard)" : "enableClipboard=false"
        let switchOption = server && switchDelay > 0 ? "enableSwitchDelay=true\nswitchDelay=\(switchDelay)\n" : ""
        return """
        [core]
        computerName=\(local)
        coreMode=\(server ? 2 : 1)
        processMode=0
        port=24800
        preventSleep=false
        macScreenSaverSync=false
        macWakeDisplayOnRemoteInput=\(wakeDisplay)
        macInvertTrackpadYScroll=\(server && input.invertTrackpadVertical)
        macInvertTrackpadXScroll=\(server && input.invertTrackpadHorizontal)
        macTrackpadYScrollScale=\(server ? input.trackpadVerticalSpeed : 1.0)
        macTrackpadXScrollScale=\(server ? input.trackpadHorizontalSpeed : 1.0)
        macRemotePointerScale=\(server ? input.remotePointerSpeed : 1.0)
        [computer_\(local)]
        name=\(local)
        [computer_\(peer)]
        name=\(peer)
        \(server ? input.mapping : "")
        [client]
        remoteHost=\(host)
        languageSync=false
        dynamicConnectionInterval=true
        invertYScroll=\(input.invertVertical)
        invertXScroll=\(input.invertHorizontal)
        yScrollScale=\(input.verticalSpeed)
        xScrollScale=\(input.horizontalSpeed)
        [server]
        externalConfig=true
        externalConfigFile=\(configPath)
        protocol=barrier
        \(clipboardOption)
        \(switchOption)[security]
        tlsEnabled=true
        checkPeerFingerprints=true
        [log]
        level=Info
        \(logPath.map { "toFile=true\nfile=\($0)" } ?? "")
        """ + "\n"
    }
    static func links(local: String, peer: String, layout: String) -> String {
        let reverse = ["right":"left", "left":"right", "up":"down", "down":"up"]
        let direction = reverse[layout] == nil ? "right" : layout
        return "section: links\n\t\(local):\n\t\t\(direction) = \(peer)\n\t\(peer):\n\t\t\(reverse[direction]!) = \(local)\nend\n\nsection: options\nend\n"
    }
    static func fingerprintLine(_ value: String) -> String? {
        let hex = value.replacingOccurrences(of: ":", with: "").lowercased()
        guard hex.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { return nil }
        return "v2:sha256:\(hex)"
    }
    static func refusalMessage(_ args: String) -> String {
        switch args {
        case "IncompatibleVersion": return "对方拒绝连接：两端核心版本不兼容。请把两台电脑都更新到同一版 LinkDesk。"
        case "AlreadyConnected": return "对方拒绝连接：已有一台同名电脑在连接中。请确认没有重名的设备，也没有重复启动共享。"
        case "UnknownClient": return "对方拒绝连接：对方没有本机的配对记录。请在对方的“配对设备”中选择并核对本机，并确认两端电脑名称一致。"
        case "ProtocolError": return "对方拒绝连接：握手协议出错。请两端停止共享后重新启动；仍失败请查看连接日志。"
        default: return "对方拒绝连接（\(args)），请核对电脑名称与配对。"
        }
    }
}

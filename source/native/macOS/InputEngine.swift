import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import Darwin

enum FlowControlState: String {
    case idle = "本机使用中"
    case controlling = "正在控制对方电脑"
    case controlled = "正被对方电脑控制"
}

private enum BackgroundCursorHelper {
    private typealias MainConnFn = @convention(c) () -> UInt32
    private typealias SetPropFn = @convention(c) (UInt32, UInt32, CFString, CFTypeRef) -> Int32

    private static let enabledOnce: Bool = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) else {
            return false
        }
        guard let connSym = dlsym(handle, "CGSMainConnectionID"),
              let propSym = dlsym(handle, "CGSSetConnectionProperty") else {
            return false
        }
        let getConn = unsafeBitCast(connSym, to: MainConnFn.self)
        let setProp = unsafeBitCast(propSym, to: SetPropFn.self)
        let cid = getConn()
        let key = "SetsCursorInBackground" as CFString
        _ = setProp(cid, cid, key, kCFBooleanTrue)
        return true
    }()

    static func enable() {
        _ = enabledOnce
    }
}

final class FlowInputEngine {
    private let lock = NSLock()
    private let outPumpQueue = DispatchQueue(label: "LinkDesk.OutPump", qos: .userInteractive)
    private let eventSource = CGEventSource(stateID: .hidSystemState)

    private var tapPort: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?

    // Access only under lock. A one-shot deadline keeps idle control silent.
    private var nextMoveAt = DispatchTime(uptimeNanoseconds: 1)
    private var moveScheduled = false
    private lazy var outPumpTimer: DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: outPumpQueue)
        timer.setEventHandler { [weak self] in self?.moveDeadlineReached() }
        timer.resume()
        return timer
    }()
    private var outPendingDx: Int64 = 0
    private var outPendingDy: Int64 = 0
    private var maxInjectUs: UInt64 = 0

    private var state: FlowControlState = .idle
    private var cursorHidden = false
    private var screenBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var virtualPos: CGPoint = .zero
    private var activeModifierFlags: CGEventFlags = []
    private var pressedRemoteKeys: Set<UInt16> = []
    private var pressedLocalInjectedKeys: Set<UInt16> = []
    private var pressedRemoteButtons: Set<UInt8> = []
    private var lastLeaveAt: TimeInterval = 0
    private var edgeHoverSince: TimeInterval = 0
    private var pointerRemX: Double = 0
    private var pointerRemY: Double = 0
    private var trackpadRemX: Double = 0
    private var trackpadRemY: Double = 0
    private var prevModFlags: CGEventFlags = []
    private var reclaimAccum: Int64 = 0

    var peerEdge: FlowEdge = .right
    var peerConnected: Bool = false
    var edgeSwitchLocked: Bool = false
    var switchDelayMs: Int = 0
    var swapCmdCtrl: Bool = true
    var invertTrackpadY: Bool = false
    var invertTrackpadX: Bool = false
    var invertMouseWheelY: Bool = false
    var invertMouseWheelX: Bool = false
    var invertRemoteWheelY: Bool = false
    var invertRemoteWheelX: Bool = false
    var trackpadSpeedY: Double = 1.0
    var trackpadSpeedX: Double = 1.0
    var mouseWheelSpeed: Double = 1.0
    var remoteWheelSpeed: Double = 1.0
    var pointerSpeed: Double = 1.0

    var onSendPacket: ((FlowPacket, Int) -> Void)?
    var onStateChanged: ((FlowControlState) -> Void)?
    var onToggleLockRequested: (() -> Void)?
    var onLog: ((String) -> Void)?

    func consumeMaxInjectMs() -> Double {
        lock.lock()
        let us = maxInjectUs
        maxInjectUs = 0
        lock.unlock()
        return Double(us) / 1000.0
    }

    func start() -> Bool {
        stop()
        guard AXIsProcessTrusted() else { return false }
        BackgroundCursorHelper.enable()
        eventSource?.localEventsSuppressionInterval = 0.0
        refreshScreenBounds()

        let sem = DispatchSemaphore(value: 0)
        var createdOK = false
        let t = Thread { [weak self] in
            guard let self = self else { sem.signal(); return }
            let mask: CGEventMask =
                (1 << CGEventType.mouseMoved.rawValue) |
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.leftMouseUp.rawValue) |
                (1 << CGEventType.leftMouseDragged.rawValue) |
                (1 << CGEventType.rightMouseDown.rawValue) |
                (1 << CGEventType.rightMouseUp.rawValue) |
                (1 << CGEventType.rightMouseDragged.rawValue) |
                (1 << CGEventType.otherMouseDown.rawValue) |
                (1 << CGEventType.otherMouseUp.rawValue) |
                (1 << CGEventType.otherMouseDragged.rawValue) |
                (1 << CGEventType.scrollWheel.rawValue) |
                (1 << CGEventType.keyDown.rawValue) |
                (1 << CGEventType.keyUp.rawValue) |
                (1 << CGEventType.flagsChanged.rawValue)

            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            guard let port = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, refcon in
                    guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                    let engine = Unmanaged<FlowInputEngine>.fromOpaque(refcon).takeUnretainedValue()
                    return engine.handleTapEvent(type: type, event: event)
                },
                userInfo: userInfo
            ) else {
                sem.signal()
                return
            }

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)

            self.lock.lock()
            self.tapPort = port
            self.tapSource = source
            self.tapRunLoop = rl
            self.lock.unlock()

            createdOK = true
            sem.signal()
            CFRunLoopRun()

            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        t.qualityOfService = .userInteractive
        t.name = "LinkDesk.EventTap"
        tapThread = t
        t.start()
        _ = sem.wait(timeout: .now() + 2.0)
        return createdOK
    }

    func stop() {
        releaseAllLocalInjected()
        setIdle(notifyPeer: false)
        lock.lock()
        let rl = tapRunLoop
        tapRunLoop = nil
        tapSource = nil
        tapPort = nil
        resetMovesLocked()
        lock.unlock()
        if let rl = rl {
            CFRunLoopStop(rl)
        }
        tapThread = nil
    }

    private func resetMovesLocked() {
        outPendingDx = 0
        outPendingDy = 0
        nextMoveAt = DispatchTime(uptimeNanoseconds: 1)
        if moveScheduled { outPumpTimer.schedule(deadline: .distantFuture) }
        moveScheduled = false
    }

    private func queueMove(_ dx: Int64, _ dy: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard state == .controlling else { return }
        outPendingDx += dx
        outPendingDy += dy
        if !moveScheduled { sendOrScheduleLocked() }
    }

    private func moveDeadlineReached() {
        lock.lock()
        defer { lock.unlock() }
        guard moveScheduled else { return }
        moveScheduled = false
        sendOrScheduleLocked()
    }

    private func sendOrScheduleLocked() {
        let now = DispatchTime.now()
        if now >= nextMoveAt {
            flushMoveLocked(now)
        } else {
            moveScheduled = true
            outPumpTimer.schedule(deadline: nextMoveAt, leeway: .microseconds(100))
        }
    }

    private func flushOutgoingMoveNow() {
        lock.lock()
        defer { lock.unlock() }
        if moveScheduled {
            outPumpTimer.schedule(deadline: .distantFuture)
            moveScheduled = false
        }
        flushMoveLocked(.now())
    }

    private func flushMoveLocked(_ now: DispatchTime) {
        let dx = outPendingDx
        let dy = outPendingDy
        outPendingDx = 0
        outPendingDy = 0
        guard state == .controlling, dx != 0 || dy != 0 else { return }
        nextMoveAt = now + .milliseconds(4)
        // Enqueue before unlocking so a button cannot overtake a timer flush.
        // PeerTransport performs encryption and UDP I/O asynchronously.
        onSendPacket?(.mouseRel(dx: Int16(clamping: dx), dy: Int16(clamping: dy)), 1)
    }

    func refreshScreenBounds() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        if CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 {
            var unionRect = CGRect.null
            for i in 0..<Int(count) {
                unionRect = unionRect.union(CGDisplayBounds(ids[i]))
            }
            if !unionRect.isNull && unionRect.width > 0 && unionRect.height > 0 {
                lock.lock()
                screenBounds = unionRect
                lock.unlock()
                return
            }
        }
        lock.lock()
        screenBounds = CGDisplayBounds(CGMainDisplayID())
        lock.unlock()
    }

    func handleConnectionLost() {
        releaseAllLocalInjected()
        setIdle(notifyPeer: false)
    }

    // MARK: - Incoming Remote Packet Handling (Peer is controlling THIS Mac)
    func handleRemotePacket(_ packet: FlowPacket) {
        switch packet {
        case .enter(let entryEdge, let fraction, _):
            refreshScreenBounds()
            lock.lock()
            let bounds = screenBounds
            let pos = pointForEntry(edge: entryEdge, fraction: CGFloat(fraction), in: bounds)
            virtualPos = pos
            let wasControlling = (state == .controlling)
            state = .controlled
            activeModifierFlags = []
            reclaimAccum = 0
            maxInjectUs = 0
            resetMovesLocked()
            lock.unlock()

            if wasControlling {
                showLocalCursor()
            }
            CGAssociateMouseAndMouseCursorPosition(1)
            CGWarpMouseCursorPosition(pos)
            postMouseMove(to: pos, dx: 0, dy: 0)
            notifyState(.controlled)

        case .leave(let exitEdge, let fraction):
            refreshScreenBounds()
            lock.lock()
            let wasControlling = (state == .controlling)
            let bounds = screenBounds
            let returnEdge = peerEdge
            let pos = pointForEntry(edge: returnEdge, fraction: CGFloat(fraction), in: bounds)
            state = .idle
            lastLeaveAt = CFAbsoluteTimeGetCurrent()
            pressedRemoteKeys.removeAll()
            pressedRemoteButtons.removeAll()
            resetMovesLocked()
            lock.unlock()

            if wasControlling {
                CGWarpMouseCursorPosition(pos)
                showLocalCursor()
                notifyState(.idle)
            } else {
                _ = exitEdge
            }

        case .mouseRel(let dx, let dy):
            let t0 = DispatchTime.now().uptimeNanoseconds
            lock.lock()
            guard state == .controlled else { lock.unlock(); return }
            let rdx = Int64(dx)
            let rdy = Int64(dy)
            let bounds = screenBounds
            let backEdge = peerEdge
            var nx = virtualPos.x + CGFloat(rdx)
            var ny = virtualPos.y + CGFloat(rdy)

            var shouldLeave = false
            var frac: Float = 0.5
            switch backEdge {
            case .left:
                if nx < bounds.minX {
                    shouldLeave = true
                    frac = Float((ny - bounds.minY) / max(1, bounds.height))
                }
            case .right:
                if nx > bounds.maxX - 1 {
                    shouldLeave = true
                    frac = Float((ny - bounds.minY) / max(1, bounds.height))
                }
            case .top:
                if ny < bounds.minY {
                    shouldLeave = true
                    frac = Float((nx - bounds.minX) / max(1, bounds.width))
                }
            case .bottom:
                if ny > bounds.maxY - 1 {
                    shouldLeave = true
                    frac = Float((nx - bounds.minX) / max(1, bounds.width))
                }
            }

            if shouldLeave {
                state = .idle
                lastLeaveAt = CFAbsoluteTimeGetCurrent()
                lock.unlock()
                releaseAllLocalInjected()
                let clampedFrac = min(max(frac, 0.0), 1.0)
                onSendPacket?(.leave(exitEdge: backEdge, fraction: clampedFrac), 2)
                notifyState(.idle)
                return
            }

            nx = min(max(nx, bounds.minX), bounds.maxX - 1)
            ny = min(max(ny, bounds.minY), bounds.maxY - 1)
            virtualPos = CGPoint(x: nx, y: ny)
            let isDragging = !pressedRemoteButtons.isEmpty
            let dragBtn = pressedRemoteButtons.first ?? 1
            lock.unlock()

            if isDragging {
                postMouseDrag(to: CGPoint(x: nx, y: ny), button: dragBtn, dx: rdx, dy: rdy)
            } else {
                postMouseMove(to: CGPoint(x: nx, y: ny), dx: rdx, dy: rdy)
            }

            let dtUs = (DispatchTime.now().uptimeNanoseconds &- t0) / 1000
            lock.lock()
            if dtUs > maxInjectUs { maxInjectUs = dtUs }
            lock.unlock()

        case .mouseBtn(let button, let down):
            lock.lock()
            guard state == .controlled else { lock.unlock(); return }
            let pos = virtualPos
            if down { pressedRemoteButtons.insert(button) } else { pressedRemoteButtons.remove(button) }
            lock.unlock()
            postMouseButton(button: button, down: down, at: pos)

        case .mouseWheel(let dx, let dy, _):
            lock.lock()
            guard state == .controlled else { lock.unlock(); return }
            lock.unlock()
            postMouseWheel(dx: Int32(dx), dy: Int32(dy))

        case .keyEvent(let hidUsage, let down):
            lock.lock()
            guard state == .controlled else { lock.unlock(); return }
            lock.unlock()
            let mapped = FlowKeyMap.remapIncomingModifier(hidUsage, swapCmdCtrl: swapCmdCtrl)
            postKey(hidUsage: mapped, down: down)

        case .releaseAll:
            releaseAllLocalInjected()

        case .layoutSync, .heartbeat, .ping, .pong:
            break
        }
    }

    // MARK: - Local EventTap Capture
    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let port = tapPort
            let controlling = (state == .controlling)
            lock.unlock()
            if let port = port {
                CGEvent.tapEnable(tap: port, enable: true)
                if controlling {
                    CGAssociateMouseAndMouseCursorPosition(0)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Loop prevention: pass through events injected by LinkDesk itself
        if event.getIntegerValueField(.eventSourceUserData) == FlowConstants.injectedMagic {
            return Unmanaged.passUnretained(event)
        }

        // Global hotkeys: Ctrl+Option+\ (toggle control) and Ctrl+Option+L (lock edge switch)
        if type == .keyDown {
            let flags = event.flags
            if flags.contains(.maskControl) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) {
                let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                if kc == 0x2A {
                    toggleControlViaHotkey()
                    return nil
                } else if kc == 0x25 {
                    DispatchQueue.main.async { [onToggleLockRequested] in onToggleLockRequested?() }
                    return nil
                }
            }
        }

        lock.lock()
        let currentState = state
        let connected = peerConnected
        let locked = edgeSwitchLocked
        let edge = peerEdge
        let bounds = screenBounds
        let now = CFAbsoluteTimeGetCurrent()
        lock.unlock()

        // If THIS Mac is currently being controlled by peer, real physical input immediately reclaims local control
        if currentState == .controlled {
            if type == .leftMouseDown || type == .rightMouseDown || type == .keyDown {
                setIdle(notifyPeer: true)
            } else if type == .mouseMoved {
                let d = abs(event.getIntegerValueField(.mouseEventDeltaX)) + abs(event.getIntegerValueField(.mouseEventDeltaY))
                lock.lock()
                reclaimAccum += d
                let shouldReclaim = reclaimAccum >= 4
                lock.unlock()
                if shouldReclaim {
                    setIdle(notifyPeer: true)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        if currentState == .idle {
            guard connected, !locked, type == .mouseMoved else {
                return Unmanaged.passUnretained(event)
            }
            if now - lastLeaveAt < 0.14 {
                return Unmanaged.passUnretained(event)
            }
            let loc = event.location
            let dx = event.getIntegerValueField(.mouseEventDeltaX)
            let dy = event.getIntegerValueField(.mouseEventDeltaY)

            var triggered = false
            var frac: Float = 0.5
            switch edge {
            case .right:
                if loc.x >= bounds.maxX - 2 && dx > 0 {
                    triggered = true
                    frac = Float((loc.y - bounds.minY) / max(1, bounds.height))
                }
            case .left:
                if loc.x <= bounds.minX + 1 && dx < 0 {
                    triggered = true
                    frac = Float((loc.y - bounds.minY) / max(1, bounds.height))
                }
            case .top:
                if loc.y <= bounds.minY + 1 && dy < 0 {
                    triggered = true
                    frac = Float((loc.x - bounds.minX) / max(1, bounds.width))
                }
            case .bottom:
                if loc.y >= bounds.maxY - 2 && dy > 0 {
                    triggered = true
                    frac = Float((loc.x - bounds.minX) / max(1, bounds.width))
                }
            }

            if triggered {
                let delaySec = Double(max(0, switchDelayMs)) / 1000.0
                if delaySec > 0 {
                    if edgeHoverSince == 0 {
                        edgeHoverSince = now
                        return Unmanaged.passUnretained(event)
                    }
                    if now - edgeHoverSince < delaySec {
                        return Unmanaged.passUnretained(event)
                    }
                }
                edgeHoverSince = 0
                lock.lock()
                state = .controlling
                pointerRemX = 0
                pointerRemY = 0
                trackpadRemX = 0
                trackpadRemY = 0
                resetMovesLocked()
                prevModFlags = event.flags
                let clampedFrac = min(max(frac, 0.0), 1.0)
                onSendPacket?(.enter(entryEdge: edge.opposite, fraction: clampedFrac, senderEdge: edge), 2)
                lock.unlock()

                hideLocalCursor()
                CGAssociateMouseAndMouseCursorPosition(0)
                notifyState(.controlling)
                return nil
            } else {
                edgeHoverSince = 0
            }
            return Unmanaged.passUnretained(event)
        }

        // currentState == .controlling: capture and forward everything to peer!
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            var dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
            var dy = Double(event.getIntegerValueField(.mouseEventDeltaY))
            if pointerSpeed != 1.0 {
                let sx = dx * pointerSpeed + pointerRemX
                let sy = dy * pointerSpeed + pointerRemY
                let ix = trunc(sx)
                let iy = trunc(sy)
                pointerRemX = sx - ix
                pointerRemY = sy - iy
                dx = ix; dy = iy
            }
            let idx = Int64(dx)
            let idy = Int64(dy)
            if idx != 0 || idy != 0 {
                queueMove(idx, idy)
            }
            return nil

        case .leftMouseDown, .leftMouseUp:
            flushOutgoingMoveNow()
            let down = (type == .leftMouseDown)
            onSendPacket?(.mouseBtn(button: 1, down: down), 1)
            return nil
        case .rightMouseDown, .rightMouseUp:
            flushOutgoingMoveNow()
            let down = (type == .rightMouseDown)
            onSendPacket?(.mouseBtn(button: 2, down: down), 1)
            return nil
        case .otherMouseDown, .otherMouseUp:
            flushOutgoingMoveNow()
            let down = (type == .otherMouseDown)
            let btnNum = event.getIntegerValueField(.mouseEventButtonNumber)
            let mapped: UInt8 = btnNum == 2 ? 3 : (btnNum == 3 ? 4 : 5)
            onSendPacket?(.mouseBtn(button: mapped, down: down), 1)
            return nil

        case .scrollWheel:
            flushOutgoingMoveNow()
            var yDelta = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            var xDelta = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let scrollPhase = event.getIntegerValueField(CGEventField(rawValue: 99)!)
            let momentumPhase = event.getIntegerValueField(CGEventField(rawValue: 123)!)
            let isTrackpad = isContinuous && (scrollPhase != 0 || momentumPhase != 0)
            if isTrackpad {
                if invertTrackpadY { yDelta = -yDelta }
                if invertTrackpadX { xDelta = -xDelta }
                if trackpadSpeedY != 1.0 {
                    let sy = yDelta * trackpadSpeedY + trackpadRemY
                    let iy = trunc(sy)
                    trackpadRemY = sy - iy
                    yDelta = iy
                }
                if trackpadSpeedX != 1.0 {
                    let sx = xDelta * trackpadSpeedX + trackpadRemX
                    let ix = trunc(sx)
                    trackpadRemX = sx - ix
                    xDelta = ix
                }
            } else {
                if invertMouseWheelY { yDelta = -yDelta }
                if invertMouseWheelX { xDelta = -xDelta }
                if mouseWheelSpeed != 1.0 {
                    yDelta *= mouseWheelSpeed
                    xDelta *= mouseWheelSpeed
                }
            }
            let ix = Int16(clamping: Int((xDelta * 120.0).rounded()))
            let iy = Int16(clamping: Int((yDelta * 120.0).rounded()))
            if ix != 0 || iy != 0 {
                onSendPacket?(.mouseWheel(dx: ix, dy: iy, isTrackpad: isTrackpad), 1)
            }
            return nil

        case .keyDown, .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if let hid = FlowKeyMap.macToHid[keyCode] {
                let down = (type == .keyDown)
                let mapped = FlowKeyMap.remapOutgoingModifier(hid, swapCmdCtrl: swapCmdCtrl)
                flushOutgoingMoveNow()
                onSendPacket?(.keyEvent(hidUsage: mapped, down: down), 1)
            }
            return nil

        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            if let hid = FlowKeyMap.macToHid[keyCode] {
                let down = isModifierDown(keyCode: keyCode, flags: flags)
                let mapped = FlowKeyMap.remapOutgoingModifier(hid, swapCmdCtrl: swapCmdCtrl)
                flushOutgoingMoveNow()
                onSendPacket?(.keyEvent(hidUsage: mapped, down: down), 1)
            }
            prevModFlags = flags
            return nil

        default:
            return nil
        }
    }

    private func isModifierDown(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 0x38, 0x3C: return flags.contains(.maskShift)
        case 0x3B, 0x3E: return flags.contains(.maskControl)
        case 0x3A, 0x3D: return flags.contains(.maskAlternate)
        case 0x37, 0x36: return flags.contains(.maskCommand)
        case 0x39: return flags.contains(.maskAlphaShift)
        default: return false
        }
    }

    private func setIdle(notifyPeer: Bool) {
        lock.lock()
        let prev = state
        state = .idle
        lastLeaveAt = CFAbsoluteTimeGetCurrent()
        reclaimAccum = 0
        resetMovesLocked()
        pressedRemoteKeys.removeAll()
        pressedRemoteButtons.removeAll()
        lock.unlock()

        if prev == .controlling {
            showLocalCursor()
            if notifyPeer { onSendPacket?(.releaseAll, 1) }
        } else if prev == .controlled && notifyPeer {
            onSendPacket?(.leave(exitEdge: peerEdge, fraction: 0.5), 2)
        }
        if prev != .idle {
            notifyState(.idle)
        }
    }

    private func hideLocalCursor() {
        guard !cursorHidden else { return }
        BackgroundCursorHelper.enable()
        CGDisplayHideCursor(CGMainDisplayID())
        cursorHidden = true
    }

    private func showLocalCursor() {
        CGAssociateMouseAndMouseCursorPosition(1)
        if cursorHidden {
            CGDisplayShowCursor(CGMainDisplayID())
            cursorHidden = false
        }
    }

    private func pointForEntry(edge: FlowEdge, fraction: CGFloat, in bounds: CGRect) -> CGPoint {
        let inset: CGFloat = 10
        let f = min(max(fraction, 0.02), 0.98)
        switch edge {
        case .left:
            return CGPoint(x: bounds.minX + inset, y: bounds.minY + bounds.height * f)
        case .right:
            return CGPoint(x: bounds.maxX - 1 - inset, y: bounds.minY + bounds.height * f)
        case .top:
            return CGPoint(x: bounds.minX + bounds.width * f, y: bounds.minY + inset)
        case .bottom:
            return CGPoint(x: bounds.minX + bounds.width * f, y: bounds.maxY - 1 - inset)
        }
    }

    func toggleControlViaHotkey() {
        lock.lock()
        let current = state
        let connected = peerConnected
        let edge = peerEdge
        lock.unlock()

        if current == .controlling {
            setIdle(notifyPeer: true)
            onSendPacket?(.leave(exitEdge: edge, fraction: 0.5), 2)
        } else if current == .controlled {
            setIdle(notifyPeer: true)
        } else if current == .idle && connected {
            lock.lock()
            state = .controlling
            pointerRemX = 0
            pointerRemY = 0
            trackpadRemX = 0
            trackpadRemY = 0
            resetMovesLocked()
            onSendPacket?(.enter(entryEdge: edge.opposite, fraction: 0.5, senderEdge: edge), 2)
            lock.unlock()
            hideLocalCursor()
            CGAssociateMouseAndMouseCursorPosition(0)
            notifyState(.controlling)
        }
    }

    // MARK: - Local Event Injection (Single CGEvent per VSync frame — NO CGWarp throttling)
    private func postMouseMove(to point: CGPoint, dx: Int64, dy: Int64) {
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
        ev.setIntegerValueField(.mouseEventDeltaX, value: dx)
        ev.setIntegerValueField(.mouseEventDeltaY, value: dy)
        ev.setIntegerValueField(.eventSourceUserData, value: FlowConstants.injectedMagic)
        ev.post(tap: .cghidEventTap)
    }

    private func postMouseDrag(to point: CGPoint, button: UInt8, dx: Int64, dy: Int64) {
        let type: CGEventType = button == 2 ? .rightMouseDragged : (button == 1 ? .leftMouseDragged : .otherMouseDragged)
        let cgBtn: CGMouseButton = button == 2 ? .right : (button == 1 ? .left : .center)
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: cgBtn) else { return }
        ev.setIntegerValueField(.mouseEventDeltaX, value: dx)
        ev.setIntegerValueField(.mouseEventDeltaY, value: dy)
        ev.setIntegerValueField(.eventSourceUserData, value: FlowConstants.injectedMagic)
        ev.post(tap: .cghidEventTap)
    }

    private func postMouseButton(button: UInt8, down: Bool, at point: CGPoint) {
        let type: CGEventType
        let cgBtn: CGMouseButton
        switch button {
        case 1: type = down ? .leftMouseDown : .leftMouseUp; cgBtn = .left
        case 2: type = down ? .rightMouseDown : .rightMouseUp; cgBtn = .right
        default: type = down ? .otherMouseDown : .otherMouseUp; cgBtn = .center
        }
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: cgBtn) else { return }
        if button >= 3 {
            ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button - 1))
        }
        ev.setIntegerValueField(.eventSourceUserData, value: FlowConstants.injectedMagic)
        ev.post(tap: .cghidEventTap)
    }

    private func postMouseWheel(dx: Int32, dy: Int32) {
        var adjY = Double(dy) * remoteWheelSpeed / 40.0
        var adjX = Double(dx) * remoteWheelSpeed / 40.0
        if invertRemoteWheelY { adjY = -adjY }
        if invertRemoteWheelX { adjX = -adjX }
        let linesY: Int32 = dy != 0 ? (Int32(adjY.rounded()) != 0 ? Int32(adjY.rounded()) : (adjY > 0 ? 1 : -1)) : 0
        let linesX: Int32 = dx != 0 ? (Int32(adjX.rounded()) != 0 ? Int32(adjX.rounded()) : (adjX > 0 ? 1 : -1)) : 0
        guard linesX != 0 || linesY != 0 else { return }
        guard let ev = CGEvent(scrollWheelEvent2Source: eventSource, units: .line, wheelCount: 2, wheel1: linesY, wheel2: linesX, wheel3: 0) else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: FlowConstants.injectedMagic)
        ev.post(tap: .cghidEventTap)
    }

    private func postKey(hidUsage: UInt16, down: Bool) {
        guard let macCode = FlowKeyMap.hidToMac[hidUsage] else { return }
        lock.lock()
        switch hidUsage {
        case 0xE1, 0xE5: if down { activeModifierFlags.insert(.maskShift) } else { activeModifierFlags.remove(.maskShift) }
        case 0xE0, 0xE4: if down { activeModifierFlags.insert(.maskControl) } else { activeModifierFlags.remove(.maskControl) }
        case 0xE2, 0xE6: if down { activeModifierFlags.insert(.maskAlternate) } else { activeModifierFlags.remove(.maskAlternate) }
        case 0xE3, 0xE7: if down { activeModifierFlags.insert(.maskCommand) } else { activeModifierFlags.remove(.maskCommand) }
        default: break
        }
        if down { pressedLocalInjectedKeys.insert(hidUsage) } else { pressedLocalInjectedKeys.remove(hidUsage) }
        let flags = activeModifierFlags
        lock.unlock()

        guard let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(macCode), keyDown: down) else { return }
        ev.flags = flags
        ev.setIntegerValueField(.eventSourceUserData, value: FlowConstants.injectedMagic)
        ev.post(tap: .cghidEventTap)
    }

    private func releaseAllLocalInjected() {
        lock.lock()
        let keys = Array(pressedLocalInjectedKeys)
        pressedLocalInjectedKeys.removeAll()
        activeModifierFlags = []
        let btns = Array(pressedRemoteButtons)
        pressedRemoteButtons.removeAll()
        let pos = virtualPos
        lock.unlock()

        for k in keys {
            if let macCode = FlowKeyMap.hidToMac[k],
               let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(macCode), keyDown: false) {
                ev.setIntegerValueField(.eventSourceUserData, value: FlowConstants.injectedMagic)
                ev.post(tap: .cghidEventTap)
            }
        }
        for b in btns {
            postMouseButton(button: b, down: false, at: pos)
        }
    }

    private func notifyState(_ newState: FlowControlState) {
        DispatchQueue.main.async { [onStateChanged] in onStateChanged?(newState) }
    }

    deinit { stop() }
}

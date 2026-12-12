using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;
using System.Threading.Tasks;

namespace LinkDesk;

public enum FlowControlState
{
    Idle,
    Controlling,
    Controlled
}

public sealed class FlowInputEngine : IDisposable
{
    private const int WH_KEYBOARD_LL = 13;
    private const int WH_MOUSE_LL = 14;
    private const int WM_MOUSEMOVE = 0x0200;
    private const int WM_LBUTTONDOWN = 0x0201;
    private const int WM_LBUTTONUP = 0x0202;
    private const int WM_RBUTTONDOWN = 0x0204;
    private const int WM_RBUTTONUP = 0x0205;
    private const int WM_MBUTTONDOWN = 0x0207;
    private const int WM_MBUTTONUP = 0x0208;
    private const int WM_MOUSEWHEEL = 0x020A;
    private const int WM_XBUTTONDOWN = 0x020B;
    private const int WM_XBUTTONUP = 0x020C;
    private const int WM_MOUSEHWHEEL = 0x020E;
    private const int WM_KEYDOWN = 0x0100;
    private const int WM_KEYUP = 0x0101;
    private const int WM_SYSKEYDOWN = 0x0104;
    private const int WM_SYSKEYUP = 0x0105;
    private const int WM_INPUT = 0x00FF;
    private const uint WM_QUIT = 0x0012;

    private const int VK_CONTROL = 0x11;
    private const int VK_LCONTROL = 0xA2;
    private const int VK_RCONTROL = 0xA3;
    private const int VK_MENU = 0x12;
    private const int VK_LMENU = 0xA4;
    private const int VK_RMENU = 0xA5;
    private const int VK_OEM_5 = 0xDC; // '\'
    private const int VK_L = 0x4C;

    private const uint RIDEV_INPUTSINK = 0x00000100;
    private const uint RID_INPUT = 0x10000003;
    private const uint RIM_TYPEMOUSE = 0;
    private const ushort MOUSE_MOVE_ABSOLUTE = 0x0001;
    private static readonly IntPtr HWND_MESSAGE = new(-3);

    private delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);
    private delegate IntPtr WndProc(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    private HookProc? _mouseProc;
    private HookProc? _keyProc;
    private WndProc? _rawWndProc;
    private IntPtr _mouseHook = IntPtr.Zero;
    private IntPtr _keyHook = IntPtr.Zero;
    private IntPtr _rawHwnd = IntPtr.Zero;

    private Thread? _hookThread;
    private uint _hookThreadId;

    private readonly object _lock = new();
    private volatile FlowControlState _state = FlowControlState.Idle;
    private int _vLeft, _vTop, _vWidth, _vHeight;
    private int _primaryCenterX = 500, _primaryCenterY = 500;
    private double _dpiScale = 1.0;
    private int _virtualX, _virtualY;
    private int _anchorX, _anchorY;
    private long _lastLeaveTicks;
    private long _edgeHoverSince;
    private int _reclaimAccum;
    private double _remX, _remY;
    private double _inRemX, _inRemY;
    private bool _highResTimerActive;
    private long _maxInjectUs;
    private volatile bool _rawInputRegistered;
    private long _lastRawInputTick;

    // Lock-free mouse delta accumulator + separate sender so WH_MOUSE_LL NEVER blocks on crypto/UDP
    // Snapshot both axes together so diagonal movement never splits across frames.
    private long _pendingMove;

    private void QueueMove(int dx, int dy)
    {
        long old, next;
        do
        {
            old = Volatile.Read(ref _pendingMove);
            int x = unchecked((int)old + dx);
            int y = unchecked((int)(old >> 32) + dy);
            next = ((long)y << 32) | (uint)x;
        } while (Interlocked.CompareExchange(ref _pendingMove, next, old) != old);
        WakeSenderIfNeeded();
    }

    private int _pumpSleeping;
    private readonly Queue<(FlowPacket Packet, int Repeat, long Before)> _controls = new();
    private Task? _pumpTask;
    private CancellationTokenSource? _pumpCts;
    private readonly AutoResetEvent _moveSignal = new(false);

    private readonly HashSet<ushort> _injectedKeys = new();
    private readonly HashSet<byte> _injectedButtons = new();
    private readonly object _injectLock = new();
    private readonly INPUT[] _singleInput = new INPUT[1];

    public FlowEdge PeerEdge { get; set; } = FlowEdge.Left;
    public volatile bool PeerConnected;
    public int SwitchDelayMs { get; set; }
    public bool SwapWinCtrl { get; set; } = true;
    public double PointerSpeed { get; set; } = 1.0;
    public bool RawInputEnabled { get; set; } = true;
    public bool InvertWheelY { get; set; }
    public bool InvertWheelX { get; set; }
    public double WheelSpeed { get; set; } = 1.0;
    public bool InvertRemoteWheelY { get; set; }
    public bool InvertRemoteWheelX { get; set; }
    public volatile bool EdgeSwitchLocked;

    public Action<FlowPacket, int>? OnSendPacket { get; set; }
    public Action<FlowControlState>? OnStateChanged { get; set; }
    public Action? OnToggleLockRequested { get; set; }

    public bool Start()
    {
        Stop();
        RefreshVirtualScreen();

        _pumpCts = new CancellationTokenSource();
        var token = _pumpCts.Token;
        _pumpTask = Task.Factory.StartNew(() => SenderPumpLoop(token), token,
            TaskCreationOptions.LongRunning, TaskScheduler.Default);

        using var ready = new ManualResetEventSlim(false);
        bool hookOk = false;

        var thread = new Thread(() =>
        {
            _hookThreadId = GetCurrentThreadId();
            using var proc = Process.GetCurrentProcess();
            using var mod = proc.MainModule!;
            var hMod = GetModuleHandle(mod.ModuleName);

            // Create hidden message-only window for zero-acceleration 1000Hz Raw Input (WM_INPUT)
            _rawWndProc = RawInputWndProc;
            string clsName = "LinkDeskRawInput_" + Environment.TickCount64;
            var wc = new WNDCLASSEX
            {
                cbSize = (uint)Marshal.SizeOf<WNDCLASSEX>(),
                lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_rawWndProc),
                hInstance = hMod,
                lpszClassName = clsName
            };
            if (RegisterClassEx(ref wc) != 0)
            {
                _rawHwnd = CreateWindowEx(0, clsName, "", 0, 0, 0, 0, 0, HWND_MESSAGE, IntPtr.Zero, hMod, IntPtr.Zero);
                if (_rawHwnd != IntPtr.Zero)
                {
                    var rid = new RAWINPUTDEVICE
                    {
                        usUsagePage = 0x01, // Generic Desktop
                        usUsage = 0x02,     // Mouse
                        dwFlags = RIDEV_INPUTSINK,
                        hwndTarget = _rawHwnd
                    };
                    _rawInputRegistered = RegisterRawInputDevices(new[] { rid }, 1, (uint)Marshal.SizeOf<RAWINPUTDEVICE>());
                }
            }

            _mouseProc = MouseHookCallback;
            _keyProc = KeyHookCallback;
            _mouseHook = SetWindowsHookEx(WH_MOUSE_LL, _mouseProc, hMod, 0);
            _keyHook = SetWindowsHookEx(WH_KEYBOARD_LL, _keyProc, hMod, 0);
            hookOk = _mouseHook != IntPtr.Zero && _keyHook != IntPtr.Zero;
            ready.Set();

            if (!hookOk)
            {
                CleanupNativeThread(clsName, hMod);
                return;
            }

            while (GetMessage(out var msg, IntPtr.Zero, 0, 0) > 0)
            {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }

            CleanupNativeThread(clsName, hMod);
        })
        {
            IsBackground = true,
            Priority = ThreadPriority.Highest,
            Name = "LinkDesk.Win32Hook"
        };
        _hookThread = thread;
        thread.Start();
        ready.Wait(2000);

        if (!hookOk)
        {
            Stop();
            return false;
        }
        return true;
    }

    private void CleanupNativeThread(string clsName, IntPtr hMod)
    {
        if (_mouseHook != IntPtr.Zero) { UnhookWindowsHookEx(_mouseHook); _mouseHook = IntPtr.Zero; }
        if (_keyHook != IntPtr.Zero) { UnhookWindowsHookEx(_keyHook); _keyHook = IntPtr.Zero; }
        _rawInputRegistered = false;
        if (_rawHwnd != IntPtr.Zero) { DestroyWindow(_rawHwnd); _rawHwnd = IntPtr.Zero; }
        UnregisterClass(clsName, hMod);
        _rawWndProc = null;
    }

    public void Stop()
    {
        ReleaseAllLocalInjected();
        SetIdle(notifyPeer: false);
        SetHighResTimer(false);

        uint tid = _hookThreadId;
        _hookThreadId = 0;
        if (tid != 0)
        {
            PostThreadMessage(tid, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
        }
        try { _hookThread?.Join(800); } catch { }
        _hookThread = null;
        _mouseProc = null;
        _keyProc = null;

        try { _pumpCts?.Cancel(); } catch { }
        try { _moveSignal.Set(); } catch { }
        try { _pumpTask?.Wait(800); } catch (AggregateException) { }
        _pumpTask = null;
        lock (_controls) _controls.Clear();
        try { _pumpCts?.Dispose(); } catch { }
        _pumpCts = null;
        Interlocked.Exchange(ref _pendingMove, 0);
    }

    private void SetHighResTimer(bool enable)
    {
        lock (_lock)
        {
            if (_highResTimerActive == enable) return;
            _highResTimerActive = enable;
            try
            {
                if (enable) timeBeginPeriod(1);
                else timeEndPeriod(1);
            }
            catch { }
        }
    }

    public void RefreshVirtualScreen()
    {
        double scale = 1.0;
        try
        {
            uint dpi = GetDpiForSystem();
            if (dpi >= 96 && dpi <= 480) scale = dpi / 96.0;
        }
        catch { }

        lock (_lock)
        {
            _vLeft = GetSystemMetrics(76);
            _vTop = GetSystemMetrics(77);
            _vWidth = Math.Max(1, GetSystemMetrics(78));
            _vHeight = Math.Max(1, GetSystemMetrics(79));
            int pw = Math.Max(200, GetSystemMetrics(0));
            int ph = Math.Max(200, GetSystemMetrics(1));
            _primaryCenterX = pw / 2;
            _primaryCenterY = ph / 2;
            _dpiScale = scale;
        }
    }

    public void HandleConnectionLost()
    {
        ReleaseAllLocalInjected();
        SetIdle(notifyPeer: false);
    }

    public void ToggleControlViaHotkey()
    {
        if (!PeerConnected) return;
        if (_state == FlowControlState.Idle)
        {
            EnterControlling(0.5f);
        }
        else
        {
            SetIdle(notifyPeer: true);
        }
    }

    private void WakeSenderIfNeeded()
    {
        if (Interlocked.Exchange(ref _pumpSleeping, 0) == 1)
        {
            try { _moveSignal.Set(); } catch { }
        }
    }

    private void EnqueueControlPacket(FlowPacket packet, int repeat = 1)
    {
        // Freeze movement at the button boundary. Later motion belongs to
        // the drag, even when the sender is still waiting for its deadline.
        lock (_controls)
        {
            long before = packet.Type == FlowPacketType.Enter ? 0 : Interlocked.Exchange(ref _pendingMove, 0);
            _controls.Enqueue((packet, repeat, before));
        }
        _moveSignal.Set();
    }

    public double ConsumeMaxInjectMs()
    {
        long us = Interlocked.Exchange(ref _maxInjectUs, 0);
        return us / 1000.0;
    }

    private sealed class PaceTimer : WaitHandle
    {
        public PaceTimer(IntPtr handle) => SafeWaitHandle = new SafeWaitHandle(handle, ownsHandle: true);
    }

    private void SenderPumpLoop(CancellationToken token)
    {
        try { Thread.CurrentThread.Priority = ThreadPriority.AboveNormal; } catch { }
        long pace = Stopwatch.Frequency / 250;
        long deadline = 0;
        bool checkpoint = false;
        IntPtr handle = IntPtr.Zero;
        try { handle = CreateWaitableTimerEx(IntPtr.Zero, null, 0x00000002, 0x1F0003); } catch { }
        using var timer = handle == IntPtr.Zero ? null : new PaceTimer(handle);
        var waits = timer == null ? null : new WaitHandle[] { _moveSignal, timer };

        while (!token.IsCancellationRequested)
        {
            long now = Stopwatch.GetTimestamp();
            long move = 0;
            bool idle = false;
            (FlowPacket Packet, int Repeat, long Before) item;
            bool control;
            lock (_controls)
            {
                control = _controls.TryDequeue(out item);
                if (control) move = item.Before;
                else if (Volatile.Read(ref _pendingMove) == 0)
                {
                    Interlocked.Exchange(ref _pumpSleeping, 1);
                    idle = Volatile.Read(ref _pendingMove) == 0;
                    if (!idle) Interlocked.Exchange(ref _pumpSleeping, 0);
                }
                else if (now >= deadline) move = Interlocked.Exchange(ref _pendingMove, 0);
            }

            if (idle)
            {
                bool timeout = !_moveSignal.WaitOne(checkpoint ? 16 : Timeout.Infinite);
                Interlocked.Exchange(ref _pumpSleeping, 0);
                if (timeout && !token.IsCancellationRequested && _state == FlowControlState.Controlling)
                {
                    OnSendPacket?.Invoke(FlowPacket.MouseRel(0, 0), 1);
                    checkpoint = false;
                }
                if (_state != FlowControlState.Controlling) checkpoint = false;
                continue;
            }
            if (move != 0)
            {
                FlushMouseDelta(move);
                deadline = now + pace;
                checkpoint = true;
            }
            if (control)
            {
                OnSendPacket?.Invoke(item.Packet, item.Repeat);
                if (item.Packet.Type is FlowPacketType.Enter or FlowPacketType.Leave or FlowPacketType.ReleaseAll)
                {
                    checkpoint = false;
                    deadline = 0;
                }
                continue;
            }
            if (move != 0) continue;
            long remaining = deadline - Stopwatch.GetTimestamp();
            if (remaining <= 0) continue;
            long due = -Math.Max(1L, remaining * 10_000_000 / Stopwatch.Frequency);
            // Button/key notifications interrupt pacing immediately.
            if (waits != null && SetWaitableTimer(handle, ref due, 0, IntPtr.Zero, IntPtr.Zero, false))
                WaitHandle.WaitAny(waits, 4);
            else
                _moveSignal.WaitOne(1);
        }
    }

    private void FlushMouseDelta(long move)
    {
        if (move == 0 || _state != FlowControlState.Controlling) return;
        int rawDx = unchecked((int)move);
        int rawDy = (int)(move >> 32);

        // Normalize Windows physical counts/pixels by display DPI scale so wire units
        // consistently represent logical points (matching macOS 1:1 regardless of 150%/200% scaling).
        double effectiveScale = PointerSpeed / Math.Max(1.0, _dpiScale);
        double sx = rawDx * effectiveScale + _remX;
        double sy = rawDy * effectiveScale + _remY;
        int sendX = (int)Math.Truncate(sx);
        int sendY = (int)Math.Truncate(sy);
        _remX = sx - sendX;
        _remY = sy - sendY;

        if (sendX == 0 && sendY == 0) return;
        short sdx = (short)Math.Clamp(sendX, short.MinValue, short.MaxValue);
        short sdy = (short)Math.Clamp(sendY, short.MinValue, short.MaxValue);
        OnSendPacket?.Invoke(FlowPacket.MouseRel(sdx, sdy), 1);
    }

    private IntPtr RawInputWndProc(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        if (msg == WM_INPUT && _state == FlowControlState.Controlling && RawInputEnabled)
        {
            uint size = (uint)Marshal.SizeOf<RAWINPUT_MOUSE>();
            var raw = new RAWINPUT_MOUSE();
            if (GetRawInputData(lParam, RID_INPUT, ref raw, ref size, (uint)Marshal.SizeOf<RAWINPUTHEADER>()) != uint.MaxValue
                && raw.header.dwType == RIM_TYPEMOUSE
                && (raw.mouse.usFlags & MOUSE_MOVE_ABSOLUTE) == 0)
            {
                int dx = raw.mouse.lLastX;
                int dy = raw.mouse.lLastY;
                if (dx != 0 || dy != 0)
                {
                    Volatile.Write(ref _lastRawInputTick, Environment.TickCount64);
                    QueueMove(dx, dy);
                }
            }
        }
        return DefWindowProc(hWnd, msg, wParam, lParam);
    }

    private void EnterControlling(float fraction)
    {
        FlowEdge edge = PeerEdge;
        int cx, cy;
        lock (_lock) { cx = _primaryCenterX; cy = _primaryCenterY; }
        SetCursorPos(cx, cy);
        int ax = cx, ay = cy;
        if (GetCursorPos(out var actual)) { ax = actual.x; ay = actual.y; }

        lock (_lock)
        {
            _anchorX = ax;
            _anchorY = ay;
            _remX = 0;
            _remY = 0;
            Interlocked.Exchange(ref _pendingMove, 0);
            _state = FlowControlState.Controlling;
            EnqueueControlPacket(FlowPacket.Enter(edge.Opposite(), Math.Clamp(fraction, 0f, 1f), edge), 2);
        }
        SetHighResTimer(true);
        OnStateChanged?.Invoke(FlowControlState.Controlling);
    }

    public void HandleRemotePacket(FlowPacket pkt)
    {
        switch (pkt.Type)
        {
            case FlowPacketType.Enter:
            {
                RefreshVirtualScreen();
                SetHighResTimer(false);
                int tx, ty;
                lock (_lock)
                {
                    (tx, ty) = PointForEntry(pkt.Edge, pkt.Fraction);
                    _virtualX = tx;
                    _virtualY = ty;
                    _inRemX = 0;
                    _inRemY = 0;
                    _reclaimAccum = 0;
                    _state = FlowControlState.Controlled;
                }
                InjectMouseMoveAbs(tx, ty);
                OnStateChanged?.Invoke(FlowControlState.Controlled);
                break;
            }
            case FlowPacketType.Leave:
            {
                RefreshVirtualScreen();
                SetHighResTimer(false);
                bool wasControlling;
                int rx, ry;
                lock (_lock)
                {
                    wasControlling = (_state == FlowControlState.Controlling);
                    (rx, ry) = PointForEntry(PeerEdge, pkt.Fraction);
                    _inRemX = 0;
                    _inRemY = 0;
                    _state = FlowControlState.Idle;
                    _lastLeaveTicks = Environment.TickCount64;
                }
                Interlocked.Exchange(ref _pendingMove, 0);
                if (wasControlling)
                {
                    InjectMouseMoveAbs(rx, ry);
                    OnStateChanged?.Invoke(FlowControlState.Idle);
                }
                break;
            }
            case FlowPacketType.MouseRel:
            {
                long t0 = Stopwatch.GetTimestamp();
                bool shouldLeave = false;
                float frac = 0.5f;
                int nx, ny;
                FlowEdge backEdge;
                lock (_lock)
                {
                    if (_state != FlowControlState.Controlled) return;
                    backEdge = PeerEdge;
                    // Scale incoming Mac logical points by Windows DPI scale, inject exact absolute coordinates
                    // to avoid Windows 'Enhance pointer precision' double-acceleration and GetCursorPos overhead.
                    double scale = Math.Max(1.0, _dpiScale);
                    double sx = pkt.DX * scale + _inRemX;
                    double sy = pkt.DY * scale + _inRemY;
                    int relX = (int)Math.Truncate(sx);
                    int relY = (int)Math.Truncate(sy);
                    _inRemX = sx - relX;
                    _inRemY = sy - relY;
                    if (relX == 0 && relY == 0) return;

                    nx = _virtualX + relX;
                    ny = _virtualY + relY;
                    switch (backEdge)
                    {
                        case FlowEdge.Left:
                            if (nx < _vLeft) { shouldLeave = true; frac = (float)(ny - _vTop) / Math.Max(1, _vHeight); }
                            break;
                        case FlowEdge.Right:
                            if (nx > _vLeft + _vWidth - 1) { shouldLeave = true; frac = (float)(ny - _vTop) / Math.Max(1, _vHeight); }
                            break;
                        case FlowEdge.Top:
                            if (ny < _vTop) { shouldLeave = true; frac = (float)(nx - _vLeft) / Math.Max(1, _vWidth); }
                            break;
                        case FlowEdge.Bottom:
                            if (ny > _vTop + _vHeight - 1) { shouldLeave = true; frac = (float)(nx - _vLeft) / Math.Max(1, _vWidth); }
                            break;
                    }
                    if (shouldLeave)
                    {
                        _state = FlowControlState.Idle;
                        _lastLeaveTicks = Environment.TickCount64;
                        _inRemX = 0;
                        _inRemY = 0;
                    }
                    else
                    {
                        nx = Math.Clamp(nx, _vLeft, _vLeft + _vWidth - 1);
                        ny = Math.Clamp(ny, _vTop, _vTop + _vHeight - 1);
                        _virtualX = nx;
                        _virtualY = ny;
                    }
                }
                if (shouldLeave)
                {
                    ReleaseAllLocalInjected();
                    EnqueueControlPacket(FlowPacket.Leave(backEdge, Math.Clamp(frac, 0f, 1f)), 2);
                    OnStateChanged?.Invoke(FlowControlState.Idle);
                    return;
                }
                InjectMouseMoveAbs(nx, ny);
                long dtUs = (long)((Stopwatch.GetTimestamp() - t0) * 1_000_000.0 / Stopwatch.Frequency);
                if (dtUs > Interlocked.Read(ref _maxInjectUs))
                {
                    Interlocked.Exchange(ref _maxInjectUs, dtUs);
                }
                break;
            }
            case FlowPacketType.MouseBtn:
            {
                lock (_lock)
                {
                    if (_state != FlowControlState.Controlled) return;
                    if (pkt.Down) _injectedButtons.Add(pkt.Button);
                    else _injectedButtons.Remove(pkt.Button);
                }
                InjectMouseButton(pkt.Button, pkt.Down);
                break;
            }
            case FlowPacketType.MouseWheel:
            {
                if (_state != FlowControlState.Controlled) return;
                InjectMouseWheel(pkt.DX, pkt.DY);
                break;
            }
            case FlowPacketType.KeyEvent:
            {
                if (_state != FlowControlState.Controlled) return;
                InjectKey(pkt.HidUsage, pkt.Down);
                break;
            }
            case FlowPacketType.ReleaseAll:
                ReleaseAllLocalInjected();
                break;
        }
    }

    private IntPtr MouseHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0) return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        var info = Marshal.PtrToStructure<MSLLHOOKSTRUCT>(lParam);

        if (info.dwExtraInfo.ToInt64() == FlowConstants.InjectedMagic)
        {
            return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        }

        int msg = wParam.ToInt32();
        FlowControlState curState = _state;

        if (curState == FlowControlState.Controlled)
        {
            if (msg is WM_LBUTTONDOWN or WM_RBUTTONDOWN or WM_MBUTTONDOWN)
            {
                SetIdle(notifyPeer: true);
            }
            else if (msg == WM_MOUSEMOVE)
            {
                int moved = Math.Abs(info.pt.x - _virtualX) + Math.Abs(info.pt.y - _virtualY);
                if (moved >= 4 || ++_reclaimAccum >= 3)
                {
                    SetIdle(notifyPeer: true);
                }
            }
            return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        }

        if (curState == FlowControlState.Idle)
        {
            if (!PeerConnected || EdgeSwitchLocked || msg != WM_MOUSEMOVE) return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
            long now = Environment.TickCount64;
            if (now - _lastLeaveTicks < 140) return CallNextHookEx(_mouseHook, nCode, wParam, lParam);

            FlowEdge edge = PeerEdge;
            int vl, vt, vw, vh;
            lock (_lock) { vl = _vLeft; vt = _vTop; vw = _vWidth; vh = _vHeight; }

            bool triggered = false;
            float frac = 0.5f;
            switch (edge)
            {
                case FlowEdge.Left:
                    if (info.pt.x <= vl) { triggered = true; frac = (float)(info.pt.y - vt) / Math.Max(1, vh); }
                    break;
                case FlowEdge.Right:
                    if (info.pt.x >= vl + vw - 1) { triggered = true; frac = (float)(info.pt.y - vt) / Math.Max(1, vh); }
                    break;
                case FlowEdge.Top:
                    if (info.pt.y <= vt) { triggered = true; frac = (float)(info.pt.x - vl) / Math.Max(1, vw); }
                    break;
                case FlowEdge.Bottom:
                    if (info.pt.y >= vt + vh - 1) { triggered = true; frac = (float)(info.pt.x - vl) / Math.Max(1, vw); }
                    break;
            }

            if (triggered)
            {
                int delay = SwitchDelayMs;
                if (delay > 0)
                {
                    if (_edgeHoverSince == 0) { _edgeHoverSince = now; return CallNextHookEx(_mouseHook, nCode, wParam, lParam); }
                    if (now - _edgeHoverSince < delay) return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
                }
                _edgeHoverSince = 0;
                EnterControlling(frac);
                return (IntPtr)1;
            }
            _edgeHoverSince = 0;
            return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        }

        // curState == Controlling
        switch (msg)
        {
            case WM_MOUSEMOVE:
            {
                // If Raw Input is feeding pure hardware deltas, skip WH_MOUSE_LL deltas to avoid double-counting
                bool rawFresh = RawInputEnabled && _rawInputRegistered && (Environment.TickCount64 - Volatile.Read(ref _lastRawInputTick) < 150);
                if (!rawFresh)
                {
                    int dx = info.pt.x - _anchorX;
                    int dy = info.pt.y - _anchorY;
                    if ((dx != 0 || dy != 0) && Math.Abs(dx) < 400 && Math.Abs(dy) < 400)
                    {
                        QueueMove(dx, dy);
                    }
                }
                return (IntPtr)1;
            }
            case WM_LBUTTONDOWN: EnqueueControlPacket(FlowPacket.MouseBtn(1, true), 1); return (IntPtr)1;
            case WM_LBUTTONUP: EnqueueControlPacket(FlowPacket.MouseBtn(1, false), 1); return (IntPtr)1;
            case WM_RBUTTONDOWN: EnqueueControlPacket(FlowPacket.MouseBtn(2, true), 1); return (IntPtr)1;
            case WM_RBUTTONUP: EnqueueControlPacket(FlowPacket.MouseBtn(2, false), 1); return (IntPtr)1;
            case WM_MBUTTONDOWN: EnqueueControlPacket(FlowPacket.MouseBtn(3, true), 1); return (IntPtr)1;
            case WM_MBUTTONUP: EnqueueControlPacket(FlowPacket.MouseBtn(3, false), 1); return (IntPtr)1;
            case WM_XBUTTONDOWN:
            case WM_XBUTTONUP:
            {
                byte btn = (byte)(((info.mouseData >> 16) == 1) ? 4 : 5);
                EnqueueControlPacket(FlowPacket.MouseBtn(btn, msg == WM_XBUTTONDOWN), 1);
                return (IntPtr)1;
            }
            case WM_MOUSEWHEEL:
            {
                double d = (short)(info.mouseData >> 16) * WheelSpeed;
                if (InvertWheelY) d = -d;
                short delta = (short)Math.Clamp((int)Math.Round(d), short.MinValue, short.MaxValue);
                if (delta != 0) EnqueueControlPacket(FlowPacket.MouseWheel(0, delta, false), 1);
                return (IntPtr)1;
            }
            case WM_MOUSEHWHEEL:
            {
                double d = (short)(info.mouseData >> 16) * WheelSpeed;
                if (InvertWheelX) d = -d;
                short delta = (short)Math.Clamp((int)Math.Round(d), short.MinValue, short.MaxValue);
                if (delta != 0) EnqueueControlPacket(FlowPacket.MouseWheel(delta, 0, false), 1);
                return (IntPtr)1;
            }
        }
        return (IntPtr)1;
    }

    private static bool IsCtrlAltDown()
    {
        bool ctrl = (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0 || (GetAsyncKeyState(VK_LCONTROL) & 0x8000) != 0 || (GetAsyncKeyState(VK_RCONTROL) & 0x8000) != 0;
        bool alt = (GetAsyncKeyState(VK_MENU) & 0x8000) != 0 || (GetAsyncKeyState(VK_LMENU) & 0x8000) != 0 || (GetAsyncKeyState(VK_RMENU) & 0x8000) != 0;
        return ctrl && alt;
    }

    private IntPtr KeyHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0) return CallNextHookEx(_keyHook, nCode, wParam, lParam);
        var info = Marshal.PtrToStructure<KBDLLHOOKSTRUCT>(lParam);
        if (info.dwExtraInfo.ToInt64() == FlowConstants.InjectedMagic)
        {
            return CallNextHookEx(_keyHook, nCode, wParam, lParam);
        }

        FlowControlState curState = _state;
        int msg = wParam.ToInt32();
        bool down = msg is WM_KEYDOWN or WM_SYSKEYDOWN;

        // Global shortcuts: Ctrl+Alt+\ (instant switch) and Ctrl+Alt+L (lock/unlock screen edge)
        if (down && info.vkCode == VK_OEM_5 && IsCtrlAltDown())
        {
            ToggleControlViaHotkey();
            return (IntPtr)1;
        }
        if (down && info.vkCode == VK_L && IsCtrlAltDown())
        {
            OnToggleLockRequested?.Invoke();
            return (IntPtr)1;
        }

        if (curState == FlowControlState.Controlled)
        {
            if (down) SetIdle(notifyPeer: true);
            return CallNextHookEx(_keyHook, nCode, wParam, lParam);
        }

        if (curState != FlowControlState.Controlling)
        {
            return CallNextHookEx(_keyHook, nCode, wParam, lParam);
        }

        if (FlowKeyMap.VkToHid.TryGetValue((ushort)info.vkCode, out ushort hid))
        {
            var mapped = FlowKeyMap.RemapOutgoingModifier(hid, SwapWinCtrl);
            EnqueueControlPacket(FlowPacket.KeyEvent(mapped, down), 1);
        }
        return (IntPtr)1;
    }

    private void SetIdle(bool notifyPeer)
    {
        FlowControlState prev;
        lock (_lock)
        {
            prev = _state;
            _state = FlowControlState.Idle;
            _lastLeaveTicks = Environment.TickCount64;
            _reclaimAccum = 0;
        }
        SetHighResTimer(false);
        Interlocked.Exchange(ref _pendingMove, 0);
        if (prev == FlowControlState.Controlling && notifyPeer)
        {
            EnqueueControlPacket(FlowPacket.ReleaseAll(), 1);
        }
        else if (prev == FlowControlState.Controlled && notifyPeer)
        {
            EnqueueControlPacket(FlowPacket.Leave(PeerEdge, 0.5f), 2);
        }
        if (prev != FlowControlState.Idle) OnStateChanged?.Invoke(FlowControlState.Idle);
    }

    private (int x, int y) PointForEntry(FlowEdge edge, float fraction)
    {
        const int inset = 10;
        float f = Math.Clamp(fraction, 0.02f, 0.98f);
        return edge switch
        {
            FlowEdge.Left => (_vLeft + inset, _vTop + (int)(_vHeight * f)),
            FlowEdge.Right => (_vLeft + _vWidth - 1 - inset, _vTop + (int)(_vHeight * f)),
            FlowEdge.Top => (_vLeft + (int)(_vWidth * f), _vTop + inset),
            FlowEdge.Bottom => (_vLeft + (int)(_vWidth * f), _vTop + _vHeight - 1 - inset),
            _ => (_vLeft + inset, _vTop + _vHeight / 2)
        };
    }

    private void SendSingleInput(in INPUT input)
    {
        lock (_injectLock)
        {
            _singleInput[0] = input;
            SendInput(1, _singleInput, Marshal.SizeOf<INPUT>());
        }
    }

    private void InjectMouseMoveRel(int dx, int dy)
    {
        var input = new INPUT
        {
            type = 0,
            U = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = dx,
                    dy = dy,
                    dwFlags = 0x0001,
                    dwExtraInfo = new IntPtr(FlowConstants.InjectedMagic)
                }
            }
        };
        SendSingleInput(in input);
    }

    private void InjectMouseMoveAbs(int x, int y)
    {
        int vl, vt, vw, vh;
        lock (_lock) { vl = _vLeft; vt = _vTop; vw = _vWidth; vh = _vHeight; }
        int normX = (int)Math.Round((x - vl) * 65535.0 / Math.Max(1, vw - 1));
        int normY = (int)Math.Round((y - vt) * 65535.0 / Math.Max(1, vh - 1));
        var input = new INPUT
        {
            type = 0,
            U = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = normX,
                    dy = normY,
                    dwFlags = 0x0001 | 0x8000 | 0x4000,
                    dwExtraInfo = new IntPtr(FlowConstants.InjectedMagic)
                }
            }
        };
        SendSingleInput(in input);
    }

    private void InjectMouseButton(byte button, bool down)
    {
        uint flags = 0;
        uint mouseData = 0;
        switch (button)
        {
            case 1: flags = down ? 0x0002u : 0x0004u; break;
            case 2: flags = down ? 0x0008u : 0x0010u; break;
            case 3: flags = down ? 0x0020u : 0x0040u; break;
            case 4: flags = down ? 0x0080u : 0x0100u; mouseData = 1; break;
            case 5: flags = down ? 0x0080u : 0x0100u; mouseData = 2; break;
            default: return;
        }
        var input = new INPUT
        {
            type = 0,
            U = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    mouseData = mouseData,
                    dwFlags = flags,
                    dwExtraInfo = new IntPtr(FlowConstants.InjectedMagic)
                }
            }
        };
        SendSingleInput(in input);
    }

    private void InjectMouseWheel(short dx, short dy)
    {
        if (dy != 0)
        {
            int adjY = InvertRemoteWheelY ? -dy : dy;
            var input = new INPUT
            {
                type = 0,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = unchecked((uint)adjY),
                        dwFlags = 0x0800,
                        dwExtraInfo = new IntPtr(FlowConstants.InjectedMagic)
                    }
                }
            };
            SendSingleInput(in input);
        }
        if (dx != 0)
        {
            int adjX = InvertRemoteWheelX ? -dx : dx;
            var input = new INPUT
            {
                type = 0,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = unchecked((uint)adjX),
                        dwFlags = 0x1000,
                        dwExtraInfo = new IntPtr(FlowConstants.InjectedMagic)
                    }
                }
            };
            SendSingleInput(in input);
        }
    }

    private void InjectKey(ushort hidUsage, bool down)
    {
        if (!FlowKeyMap.HidToVk.TryGetValue(hidUsage, out ushort vk)) return;
        lock (_lock)
        {
            if (down) _injectedKeys.Add(hidUsage);
            else _injectedKeys.Remove(hidUsage);
        }
        uint flags = (down ? 0u : 0x0002u) | (FlowKeyMap.IsExtendedVk(vk) ? 0x0001u : 0u);
        var input = new INPUT
        {
            type = 1,
            U = new InputUnion
            {
                ki = new KEYBDINPUT
                {
                    wVk = vk,
                    wScan = (ushort)MapVirtualKey(vk, 0),
                    dwFlags = flags,
                    dwExtraInfo = new IntPtr(FlowConstants.InjectedMagic)
                }
            }
        };
        SendSingleInput(in input);
    }

    private void ReleaseAllLocalInjected()
    {
        ushort[] keys;
        byte[] btns;
        lock (_lock)
        {
            keys = new ushort[_injectedKeys.Count];
            _injectedKeys.CopyTo(keys);
            _injectedKeys.Clear();
            btns = new byte[_injectedButtons.Count];
            _injectedButtons.CopyTo(btns);
            _injectedButtons.Clear();
        }
        foreach (var k in keys) InjectKey(k, false);
        foreach (var b in btns) InjectMouseButton(b, false);
    }

    public void Dispose()
    {
        Stop();
        _moveSignal.Dispose();
    }

    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int x, y; }
    [StructLayout(LayoutKind.Sequential)] private struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public POINT pt; }
    [StructLayout(LayoutKind.Sequential)] private struct MSLLHOOKSTRUCT { public POINT pt; public uint mouseData, flags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] private struct KBDLLHOOKSTRUCT { public uint vkCode, scanCode, flags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] private struct INPUT { public uint type; public InputUnion U; }
    [StructLayout(LayoutKind.Explicit)] private struct InputUnion { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
    [StructLayout(LayoutKind.Sequential)] private struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] private struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct WNDCLASSEX
    {
        public uint cbSize, style;
        public IntPtr lpfnWndProc;
        public int cbClsExtra, cbWndExtra;
        public IntPtr hInstance, hIcon, hCursor, hbrBackground;
        public string? lpszMenuName;
        public string lpszClassName;
        public IntPtr hIconSm;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct RAWINPUTDEVICE { public ushort usUsagePage, usUsage; public uint dwFlags; public IntPtr hwndTarget; }
    [StructLayout(LayoutKind.Sequential)]
    private struct RAWINPUTHEADER { public uint dwType, dwSize; public IntPtr hDevice, wParam; }
    [StructLayout(LayoutKind.Sequential)]
    private struct RAWMOUSE
    {
        public ushort usFlags;
        public uint ulButtons;
        public uint ulRawButtons;
        public int lLastX;
        public int lLastY;
        public uint ulExtraInformation;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct RAWINPUT_MOUSE { public RAWINPUTHEADER header; public RAWMOUSE mouse; }

    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool GetCursorPos(out POINT lpPoint);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int nIndex);
    [DllImport("user32.dll")] private static extern uint GetDpiForSystem();
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int vKey);
    [DllImport("user32.dll")] private static extern uint MapVirtualKey(uint uCode, uint uMapType);
    [DllImport("user32.dll")] private static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);
    [DllImport("user32.dll")] private static extern bool TranslateMessage(ref MSG lpMsg);
    [DllImport("user32.dll")] private static extern IntPtr DispatchMessage(ref MSG lpMsg);
    [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint idThread, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)] private static extern ushort RegisterClassEx(ref WNDCLASSEX lpwcx);
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)] private static extern bool UnregisterClass(string lpClassName, IntPtr hInstance);
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)] private static extern IntPtr CreateWindowEx(uint exStyle, string cls, string name, uint style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool DestroyWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr DefWindowProc(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool RegisterRawInputDevices(RAWINPUTDEVICE[] pRawInputDevices, uint uiNumDevices, uint cbSize);
    [DllImport("user32.dll", SetLastError = true)] private static extern uint GetRawInputData(IntPtr hRawInput, uint uiCommand, ref RAWINPUT_MOUSE pData, ref uint pcbSize, uint cbSizeHeader);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Auto)] private static extern IntPtr GetModuleHandle(string lpModuleName);
    [DllImport("winmm.dll")] private static extern uint timeBeginPeriod(uint uMilliseconds);
    [DllImport("winmm.dll")] private static extern uint timeEndPeriod(uint uMilliseconds);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern IntPtr CreateWaitableTimerEx(IntPtr lpTimerAttributes, string? lpTimerName, uint dwFlags, uint dwDesiredAccess);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetWaitableTimer(IntPtr hTimer, ref long pDueTime, int lPeriod, IntPtr pfnCompletionRoutine, IntPtr lpArgToCompletionRoutine, bool fResume);
}

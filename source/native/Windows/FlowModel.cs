using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media;
using Microsoft.Win32;

namespace LinkDesk;

public sealed class FlowPrefs
{
    public string MachineId { get; set; } = "";
    public string PeerId { get; set; } = "";
    public string PeerName { get; set; } = "";
    public string PeerIP { get; set; } = "";
    public string PairingCode { get; set; } = "";
    public string PeerEdge { get; set; } = "left";
    public int SwitchDelayMs { get; set; }
    public bool SwapWinCtrl { get; set; } = true;
    public double PointerSpeed { get; set; } = 1.0;
    public bool RawInputEnabled { get; set; } = true;
    public bool InvertWheelY { get; set; }
    public bool InvertWheelX { get; set; }
    public double WheelSpeed { get; set; } = 1.0;
    public bool InvertRemoteWheelY { get; set; }
    public bool InvertRemoteWheelX { get; set; }
    public bool ClipboardEnabled { get; set; } = true;
    public bool KeepBackground { get; set; } = true;
    public bool AutoStartOnLaunch { get; set; }
    public bool HotspotAutoEnabled { get; set; }
    public List<HotspotRule> HotspotRules { get; set; } = new();
}

public sealed class FlowModel : INotifyPropertyChanged, IDisposable
{
    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed([CallerMemberName] string? k = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(k));

    private static readonly SolidColorBrush BrushConnectedBg = Freeze(new SolidColorBrush(Color.FromRgb(0xE6, 0xF4, 0xEA)));
    private static readonly SolidColorBrush BrushConnectedFg = Freeze(new SolidColorBrush(Color.FromRgb(0x13, 0x73, 0x33)));
    private static readonly SolidColorBrush BrushConnectedDot = Freeze(new SolidColorBrush(Color.FromRgb(0x1E, 0x8E, 0x3E)));
    private static readonly SolidColorBrush BrushWaitingBg = Freeze(new SolidColorBrush(Color.FromRgb(0xFE, 0xF7, 0xE0)));
    private static readonly SolidColorBrush BrushWaitingFg = Freeze(new SolidColorBrush(Color.FromRgb(0xB0, 0x60, 0x00)));
    private static readonly SolidColorBrush BrushWaitingDot = Freeze(new SolidColorBrush(Color.FromRgb(0xF9, 0xAB, 0x00)));
    private static readonly SolidColorBrush BrushStandbyBg = Freeze(new SolidColorBrush(Color.FromRgb(0xE8, 0xF0, 0xFE)));
    private static readonly SolidColorBrush BrushStandbyFg = Freeze(new SolidColorBrush(Color.FromRgb(0x0B, 0x57, 0xD0)));
    private static readonly SolidColorBrush BrushIdleBg = Freeze(new SolidColorBrush(Color.FromRgb(0xF1, 0xF3, 0xF4)));
    private static readonly SolidColorBrush BrushIdleFg = Freeze(new SolidColorBrush(Color.FromRgb(0x5F, 0x63, 0x68)));
    private static readonly SolidColorBrush BrushIdleDot = Freeze(new SolidColorBrush(Color.FromRgb(0x9A, 0xA0, 0xA6)));

    private static SolidColorBrush Freeze(SolidColorBrush b) { b.Freeze(); return b; }

    private readonly string _dir;
    private readonly string _prefsPath;
    private readonly FlowPrefs _prefs;
    private readonly FlowInputEngine _engine = new();
    private readonly FlowTransport _transport = new();
    private FlowDiscovery? _discovery;
    private readonly HotspotMonitor _hotspotMonitor;
    private CancellationTokenSource? _hotspotStartCts;

    private string _activeTab = "connection";
    private bool _running;
    private bool _connected;
    private bool _edgeSwitchLocked;
    private double? _rttMs;
    private string _perfText = "";
    private FlowControlState _controlState = FlowControlState.Idle;
    private string _localAddresses = "";
    private bool _hotspotStandby;
    private bool _hotspotTemporaryOverride;
    private NetworkSnapshot _currentNetwork = NetworkSnapshot.Empty;
    private string _hotspotStatusText = "已关闭热点自动启停（常驻模式）";
    private string _lastNetworkKey = "";
    private bool _stoppedManuallyOnCurrentNetwork;
    private bool _sleeping;
    private bool _resumeAfterWake;
    private bool _initialized;
    private bool _disposed;

    public ObservableCollection<FlowPeerInfo> DiscoveredPeers { get; } = new();
    public ObservableCollection<HotspotRule> HotspotRules { get; } = new();
    public ObservableCollection<string> Logs { get; } = new();

    public string LocalMachineName => Environment.MachineName;
    public string PeerDisplayName => string.IsNullOrWhiteSpace(_prefs.PeerName) ? "Mac / 对方电脑" : _prefs.PeerName;

    public string ActiveTab
    {
        get => _activeTab;
        set
        {
            if (_activeTab == value) return;
            _activeTab = value;
            Changed();
            Changed(nameof(IsConnectionTab));
            Changed(nameof(IsSettingsTab));
            Changed(nameof(IsInputTab));
            Changed(nameof(IsLogsTab));
            Changed(nameof(ConnectionTabVisibility));
            Changed(nameof(SettingsTabVisibility));
            Changed(nameof(InputTabVisibility));
            Changed(nameof(LogsTabVisibility));
        }
    }

    public bool IsConnectionTab => _activeTab == "connection";
    public bool IsSettingsTab => _activeTab == "settings";
    public bool IsInputTab => _activeTab == "input";
    public bool IsLogsTab => _activeTab == "logs";
    public Visibility ConnectionTabVisibility => IsConnectionTab ? Visibility.Visible : Visibility.Collapsed;
    public Visibility SettingsTabVisibility => IsSettingsTab ? Visibility.Visible : Visibility.Collapsed;
    public Visibility InputTabVisibility => IsInputTab ? Visibility.Visible : Visibility.Collapsed;
    public Visibility LogsTabVisibility => IsLogsTab ? Visibility.Visible : Visibility.Collapsed;

    public bool Running
    {
        get => _running;
        private set
        {
            _running = value;
            Changed();
            Changed(nameof(CanEdit));
            Changed(nameof(ToggleText));
            NotifyStatusChanged();
        }
    }

    public bool CanEdit => !Running;
    public string ToggleText => Running ? "停止直连" : "启动直连";

    public bool Connected
    {
        get => _connected;
        private set
        {
            _connected = value;
            if (_discovery is not null) _discovery.LowPowerMode = value;
            Changed();
            NotifyStatusChanged();
        }
    }

    public string LocalAddresses { get => _localAddresses; private set { _localAddresses = value; Changed(); } }

    public bool HotspotStandby
    {
        get => _hotspotStandby;
        private set
        {
            if (_hotspotStandby == value) return;
            _hotspotStandby = value;
            Changed();
            Changed(nameof(StandbyVisibility));
            NotifyStatusChanged();
        }
    }

    public Visibility StandbyVisibility => HotspotStandby ? Visibility.Visible : Visibility.Collapsed;
    public Visibility HasPeersVisibility => DiscoveredPeers.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    public Visibility NoPeersVisibility => DiscoveredPeers.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    public Visibility NoHotspotRulesVisibility => HotspotRules.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

    public string CurrentNetworkSummary => _currentNetwork.SummaryText;
    public string HotspotStatusText { get => _hotspotStatusText; private set { if (_hotspotStatusText == value) return; _hotspotStatusText = value; Changed(); } }

    public bool EdgeSwitchLocked
    {
        get => _edgeSwitchLocked;
        set
        {
            if (_edgeSwitchLocked == value) return;
            _edgeSwitchLocked = value;
            _engine.EdgeSwitchLocked = value;
            Changed();
            Changed(nameof(LockButtonText));
            NotifyStatusChanged();
        }
    }
    public string LockButtonText => EdgeSwitchLocked ? "解锁边缘切屏 (Ctrl+Alt+L)" : "锁定当前屏幕 (Ctrl+Alt+L)";
    public string RttText => Connected && _rttMs is double ms ? $"延迟 {ms:0.0} ms" : "";
    public Visibility RttVisibility => Connected && _rttMs.HasValue ? Visibility.Visible : Visibility.Collapsed;
    public string PerfText => Connected ? _perfText : "";
    public Visibility PerfVisibility => Connected && !string.IsNullOrEmpty(_perfText) ? Visibility.Visible : Visibility.Collapsed;

    public string StatusHeadline => HotspotStandby
        ? "静默低占用待机中"
        : (Connected
            ? (EdgeSwitchLocked
                ? "已直连 · 屏幕已锁定（Ctrl+Alt+L 解锁）"
                : "已直连 · " + _controlState switch
                {
                    FlowControlState.Controlling => "正在控制对方电脑",
                    FlowControlState.Controlled => "正被对方电脑控制",
                    _ => "本机使用中"
                })
            : (Running ? "等待对端响应（UDP 24900）" : "未启动"));

    public string StatusShortBadge => HotspotStandby
        ? "静默待机"
        : (Connected
            ? (EdgeSwitchLocked
                ? "屏幕已锁定"
                : _controlState switch
                {
                    FlowControlState.Controlling => "控制对方中",
                    FlowControlState.Controlled => "被对方控制",
                    _ => "已直连"
                })
            : (Running ? "等待连接" : "未启动"));

    public Brush StatusBadgeBg => HotspotStandby ? BrushStandbyBg : (Connected ? BrushConnectedBg : (Running ? BrushWaitingBg : BrushIdleBg));
    public Brush StatusBadgeFg => HotspotStandby ? BrushStandbyFg : (Connected ? BrushConnectedFg : (Running ? BrushWaitingFg : BrushIdleFg));
    public Brush StatusDotBrush => HotspotStandby ? BrushStandbyFg : (Connected ? BrushConnectedDot : (Running ? BrushWaitingDot : BrushIdleDot));

    public bool IsControllingPeer => Connected && _controlState == FlowControlState.Controlling;
    public bool IsControlledByPeer => Connected && _controlState == FlowControlState.Controlled;

    private void NotifyStatusChanged()
    {
        Changed(nameof(StatusHeadline));
        Changed(nameof(StatusShortBadge));
        Changed(nameof(StatusBadgeBg));
        Changed(nameof(StatusBadgeFg));
        Changed(nameof(StatusDotBrush));
        Changed(nameof(IsControllingPeer));
        Changed(nameof(IsControlledByPeer));
    }

    public string PeerIP
    {
        get => _prefs.PeerIP;
        set
        {
            var clean = (value ?? "").Trim();
            if (_prefs.PeerIP == clean) return;
            _prefs.PeerIP = clean;
            _transport.UpdatePeerIP(clean);
            Save();
            Changed();
        }
    }

    public string PairingCode { get => _prefs.PairingCode; set { _prefs.PairingCode = value ?? ""; Save(); Changed(); } }

    public string PeerEdgeWire
    {
        get => _prefs.PeerEdge;
        set
        {
            var e = FlowEdgeExtensions.FromWire(value);
            if (_prefs.PeerEdge == e.WireName() && _engine.PeerEdge == e) return;
            _prefs.PeerEdge = e.WireName();
            _engine.PeerEdge = e;
            Save();
            Changed();
            Changed(nameof(IsPeerLeft));
            Changed(nameof(IsPeerRight));
            Changed(nameof(IsPeerTop));
            Changed(nameof(IsPeerBottom));
            Changed(nameof(PeerDirectionCaption));
            if (Running && Connected) _transport.Send(FlowPacket.LayoutSync(e), 2);
        }
    }

    public bool IsPeerLeft => _engine.PeerEdge == FlowEdge.Left;
    public bool IsPeerRight => _engine.PeerEdge == FlowEdge.Right;
    public bool IsPeerTop => _engine.PeerEdge == FlowEdge.Top;
    public bool IsPeerBottom => _engine.PeerEdge == FlowEdge.Bottom;
    public string PeerDirectionCaption => $"鼠标滑向本机{_engine.PeerEdge.DisplayName()}边缘，即无缝进入{PeerDisplayName}";

    public string SwitchDelayChoice
    {
        get => Math.Clamp(_prefs.SwitchDelayMs, 0, 2000).ToString();
        set { if (int.TryParse(value, out var v)) { _prefs.SwitchDelayMs = Math.Clamp(v, 0, 2000); _engine.SwitchDelayMs = _prefs.SwitchDelayMs; Save(); Changed(); } }
    }

    public bool SwapWinCtrl { get => _prefs.SwapWinCtrl; set { _prefs.SwapWinCtrl = value; _engine.SwapWinCtrl = value; Save(); Changed(); } }
    public bool RawInputEnabled { get => _prefs.RawInputEnabled; set { _prefs.RawInputEnabled = value; _engine.RawInputEnabled = value; Save(); Changed(); } }
    public bool InvertWheelY { get => _prefs.InvertWheelY; set { _prefs.InvertWheelY = value; _engine.InvertWheelY = value; Save(); Changed(); } }
    public bool InvertWheelX { get => _prefs.InvertWheelX; set { _prefs.InvertWheelX = value; _engine.InvertWheelX = value; Save(); Changed(); } }
    public double WheelSpeed { get => _prefs.WheelSpeed; set { _prefs.WheelSpeed = Math.Clamp(value, 0.5, 3.0); _engine.WheelSpeed = _prefs.WheelSpeed; Save(); Changed(); Changed(nameof(WheelSpeedLabel)); } }
    public string WheelSpeedLabel => $"{WheelSpeed:0.0}×";
    public bool InvertRemoteWheelY { get => _prefs.InvertRemoteWheelY; set { _prefs.InvertRemoteWheelY = value; _engine.InvertRemoteWheelY = value; Save(); Changed(); } }
    public bool InvertRemoteWheelX { get => _prefs.InvertRemoteWheelX; set { _prefs.InvertRemoteWheelX = value; _engine.InvertRemoteWheelX = value; Save(); Changed(); } }
    public bool ClipboardEnabled { get => _prefs.ClipboardEnabled; set { _prefs.ClipboardEnabled = value; _transport.ClipboardEnabled = value; Save(); Changed(); } }
    public double PointerSpeed { get => _prefs.PointerSpeed; set { _prefs.PointerSpeed = Math.Clamp(value, 0.4, 2.5); _engine.PointerSpeed = _prefs.PointerSpeed; Save(); Changed(); Changed(nameof(PointerSpeedLabel)); } }
    public string PointerSpeedLabel => $"{PointerSpeed:0.0}×";
    public bool KeepBackground { get => _prefs.KeepBackground; set { _prefs.KeepBackground = value; Save(); Changed(); } }
    public bool AutoStartOnLaunch { get => _prefs.AutoStartOnLaunch; set { _prefs.AutoStartOnLaunch = value; Save(); Changed(); } }

    public bool HotspotAutoEnabled
    {
        get => _prefs.HotspotAutoEnabled;
        set
        {
            if (_prefs.HotspotAutoEnabled == value) return;
            _prefs.HotspotAutoEnabled = value;
            if (!value) { _hotspotTemporaryOverride = false; _stoppedManuallyOnCurrentNetwork = false; }
            Save();
            Changed();
            EvaluateHotspotState("热点开关变更");
        }
    }

    public bool LoginEnabled
    {
        get { using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run"); return key?.GetValue("LinkDesk") is string; }
        set
        {
            try
            {
                using var key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run");
                if (value) key.SetValue("LinkDesk", "\"" + Environment.ProcessPath + "\" --background");
                else key.DeleteValue("LinkDesk", false);
            }
            catch (Exception ex) { MessageBox.Show("自启动设置失败：" + ex.Message, "LinkDesk"); }
            Changed();
        }
    }

    public string LogText => Logs.Count == 0 ? "暂无运行日志" : string.Join(Environment.NewLine, Logs);

    public FlowModel()
    {
        _dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "LinkDeskNative");
        _prefsPath = Path.Combine(_dir, "prefs.json");
        try { _prefs = JsonSerializer.Deserialize<FlowPrefs>(File.ReadAllText(_prefsPath)) ?? new(); }
        catch { _prefs = new(); }
        _prefs.HotspotRules ??= new();
        foreach (var r in _prefs.HotspotRules) HotspotRules.Add(r);

        if (string.IsNullOrWhiteSpace(_prefs.MachineId))
        {
            _prefs.MachineId = Guid.NewGuid().ToString("N");
            Save();
        }

        // Update login item path if user moved LinkDesk.exe
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", true);
            if (key?.GetValue("LinkDesk") is string) key.SetValue("LinkDesk", "\"" + Environment.ProcessPath + "\" --background");
        }
        catch { }

        _engine.PeerEdge = FlowEdgeExtensions.FromWire(_prefs.PeerEdge);
        _engine.SwitchDelayMs = _prefs.SwitchDelayMs;
        _engine.SwapWinCtrl = _prefs.SwapWinCtrl;
        _engine.RawInputEnabled = _prefs.RawInputEnabled;
        _engine.InvertWheelY = _prefs.InvertWheelY;
        _engine.InvertWheelX = _prefs.InvertWheelX;
        _engine.WheelSpeed = Math.Clamp(_prefs.WheelSpeed <= 0 ? 1.0 : _prefs.WheelSpeed, 0.5, 3.0);
        _engine.InvertRemoteWheelY = _prefs.InvertRemoteWheelY;
        _engine.InvertRemoteWheelX = _prefs.InvertRemoteWheelX;
        _engine.PointerSpeed = _prefs.PointerSpeed;
        _transport.ClipboardEnabled = _prefs.ClipboardEnabled;

        _engine.OnSendPacket = (pkt, rep) => _transport.Send(pkt, rep);
        _engine.OnStateChanged = s => Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            _controlState = s;
            _transport.SuspendClipboardPolling = (s != FlowControlState.Idle);
            NotifyStatusChanged();
        });
        _engine.OnToggleLockRequested = () => Application.Current?.Dispatcher.BeginInvoke(ToggleEdgeSwitchLock);

        _transport.OnLog = msg => Application.Current?.Dispatcher.BeginInvoke(() => AppendLog(msg));
        _transport.OnRttMs = ms => Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            _rttMs = ms;
            Changed(nameof(RttText));
            Changed(nameof(RttVisibility));
        });
        _transport.OnMaxRxGapMs = gapMs =>
        {
            double injMs = _engine.ConsumeMaxInjectMs();
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                _perfText = $"抖动 {gapMs:0}ms · 注入 {injMs:0.1}ms";
                Changed(nameof(PerfText));
                Changed(nameof(PerfVisibility));
            });
        };
        _transport.OnPeerIPChanged = newIp => Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            if (_prefs.PeerIP != newIp)
            {
                _prefs.PeerIP = newIp;
                Save();
                Changed(nameof(PeerIP));
            }
        });
        _transport.OnConnectionState = alive => Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            Connected = alive;
            _engine.PeerConnected = alive;
            if (!alive)
            {
                _rttMs = null;
                _perfText = "";
                Changed(nameof(RttText));
                Changed(nameof(RttVisibility));
                Changed(nameof(PerfText));
                Changed(nameof(PerfVisibility));
                _engine.HandleConnectionLost();
            }
            else _transport.Send(FlowPacket.LayoutSync(_engine.PeerEdge), 2);
        });
        _transport.OnPacket = pkt =>
        {
            if (pkt.Type == FlowPacketType.LayoutSync)
            {
                var desired = pkt.Edge.Opposite();
                Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    if (_engine.PeerEdge != desired)
                    {
                        _prefs.PeerEdge = desired.WireName();
                        _engine.PeerEdge = desired;
                        Save();
                        Changed(nameof(PeerEdgeWire));
                        Changed(nameof(IsPeerLeft));
                        Changed(nameof(IsPeerRight));
                        Changed(nameof(IsPeerTop));
                        Changed(nameof(IsPeerBottom));
                        Changed(nameof(PeerDirectionCaption));
                        AppendLog($"已自动同步屏幕位置：对方在本机{desired.DisplayName()}");
                    }
                });
                return;
            }
            _engine.HandleRemotePacket(pkt);
        };

        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        SystemEvents.SessionSwitch += OnSessionSwitch;

        _initialized = true;
        RefreshAddresses();
        StartDiscoveryIfAllowed();

        _hotspotMonitor = new HotspotMonitor(snap => Application.Current?.Dispatcher.BeginInvoke(() => ApplyNetworkSnapshot(snap)));
        _hotspotMonitor.Start();

        AppendLog("LinkDesk 对等双工引擎就绪（无主从、双向切换）");
        if (AutoStartOnLaunch && !HotspotAutoEnabled && !string.IsNullOrWhiteSpace(PeerIP))
        {
            _ = AutoStartDelayedAsync();
        }
    }

    private async Task AutoStartDelayedAsync()
    {
        try
        {
            await Task.Delay(1500);
            if (!_disposed && !Running && !HotspotStandby && !_sleeping)
            {
                Application.Current?.Dispatcher.BeginInvoke(() => StartInternal(automatic: true));
            }
        }
        catch { }
    }

    private void OnPowerModeChanged(object sender, PowerModeChangedEventArgs e)
    {
        Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            if (_disposed) return;
            if (e.Mode == PowerModes.Suspend) HandleSleep("系统休眠");
            else if (e.Mode == PowerModes.Resume) HandleWake("系统唤醒");
        });
    }

    private void OnSessionSwitch(object sender, SessionSwitchEventArgs e)
    {
        Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            if (_disposed) return;
            if (e.Reason == SessionSwitchReason.SessionLock) HandleSleep("会话锁屏");
            else if (e.Reason == SessionSwitchReason.SessionUnlock) HandleWake("会话解锁");
        });
    }

    private void HandleSleep(string reason)
    {
        if (_sleeping) return;
        _sleeping = true;
        CancelHotspotAutoStart();
        _resumeAfterWake = Running;
        if (Running)
        {
            StopInternal(bySystemStandby: true);
            AppendLog($"{reason}：已静默暂停直连与钩子，进入零占用休眠");
        }
        StopDiscovery();
    }

    private void HandleWake(string reason)
    {
        if (!_sleeping) return;
        _sleeping = false;
        bool shouldRestore = _resumeAfterWake;
        _resumeAfterWake = false;
        _hotspotMonitor.RefreshNow();
        if (!HotspotStandby)
        {
            StartDiscoveryIfAllowed();
            if (shouldRestore && !Running && !string.IsNullOrWhiteSpace(PeerIP))
            {
                _ = Task.Run(async () =>
                {
                    await Task.Delay(1200);
                    Application.Current?.Dispatcher.BeginInvoke(() =>
                    {
                        if (!_disposed && !_sleeping && !HotspotStandby && !Running)
                        {
                            StartInternal(automatic: true);
                            AppendLog($"{reason}：已自动恢复双向直连");
                        }
                    });
                });
            }
        }
    }

    private void StartDiscoveryIfAllowed()
    {
        if (HotspotStandby || _sleeping || _disposed) return;
        if (_discovery is null)
        {
            _discovery = new FlowDiscovery(_prefs.MachineId, Environment.MachineName, peer =>
                Application.Current?.Dispatcher.BeginInvoke(() => ObservePeer(peer)));
            _discovery.LowPowerMode = Connected;
            _discovery.Start();
        }
    }

    private void StopDiscovery()
    {
        _discovery?.Dispose();
        _discovery = null;
    }

    public void RefreshAddresses()
    {
        var ips = FlowDiscovery.LocalIPv4Addresses();
        LocalAddresses = ips.Length > 0 ? string.Join(" / ", ips) : "未检测到局域网地址";
        _discovery?.RefreshNow();
    }

    private void ObservePeer(FlowPeerInfo peer)
    {
        // Prune stale peers (>25s) to prevent garbage accumulation
        double now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        for (int i = DiscoveredPeers.Count - 1; i >= 0; i--)
        {
            if (now - DiscoveredPeers[i].LastSeen > 25 && DiscoveredPeers[i].Id != peer.Id)
            {
                DiscoveredPeers.RemoveAt(i);
            }
        }

        var existing = DiscoveredPeers.FirstOrDefault(p => p.Id == peer.Id);
        if (existing is not null)
        {
            int idx = DiscoveredPeers.IndexOf(existing);
            DiscoveredPeers[idx] = peer;
        }
        else
        {
            DiscoveredPeers.Add(peer);
        }
        Changed(nameof(HasPeersVisibility));
        Changed(nameof(NoPeersVisibility));

        // Smart IP tracking: if this is our paired peer (or we have no IP yet), auto-update IP across hotspot switches!
        bool isTrackedPeer = !string.IsNullOrWhiteSpace(_prefs.PeerId) && _prefs.PeerId == peer.Id;
        if (string.IsNullOrWhiteSpace(PeerIP) || (isTrackedPeer && PeerIP != peer.Address))
        {
            bool changed = PeerIP != peer.Address;
            _prefs.PeerId = peer.Id;
            _prefs.PeerName = peer.Name;
            PeerIP = peer.Address;
            Changed(nameof(PeerDisplayName));
            Changed(nameof(PeerDirectionCaption));
            if (changed) AppendLog($"已自动追踪对端设备地址：{peer.Name}（{peer.Address}）");
        }

        // If hotspot matched and we were waiting for peer discovery, start immediately!
        if (HotspotAutoEnabled && !HotspotStandby && !Running && !_sleeping && !_stoppedManuallyOnCurrentNetwork && !string.IsNullOrWhiteSpace(PeerIP))
        {
            ScheduleHotspotAutoStart();
        }
    }

    public void SelectPeer(FlowPeerInfo peer)
    {
        _prefs.PeerId = peer.Id;
        _prefs.PeerName = peer.Name;
        PeerIP = peer.Address;
        Changed(nameof(PeerDisplayName));
        Changed(nameof(PeerDirectionCaption));
        AppendLog($"已选择对端设备：{peer.Name}（{peer.Address}）");
    }

    public void ClearLogs()
    {
        Logs.Clear();
        Changed(nameof(LogText));
    }

    public void RefreshHotspotSnapshot() => _hotspotMonitor.RefreshNow();

    public void AddCurrentHotspotRule()
    {
        var latest = HotspotMonitor.CaptureSnapshot();
        if (latest.HasUsableNetwork) { _currentNetwork = latest; Changed(nameof(CurrentNetworkSummary)); }
        var candidate = HotspotPolicy.MakeRule(_currentNetwork);
        if (candidate is null)
        {
            MessageBox.Show("当前尚未检测到移动热点或可用局域网，请先开启热点后再点击添加。", "LinkDesk");
            return;
        }
        if (HotspotPolicy.IsDuplicateRule(candidate, HotspotRules))
        {
            MessageBox.Show($"该热点规则已存在（{candidate.Label}）。", "LinkDesk");
            return;
        }
        _prefs.HotspotRules.Add(candidate);
        HotspotRules.Add(candidate);
        Save();
        Changed(nameof(NoHotspotRulesVisibility));
        AppendLog("已添加热点规则：" + candidate.Label);
        EvaluateHotspotState("新增热点规则");
    }

    public void RemoveHotspotRule(string id)
    {
        _prefs.HotspotRules.RemoveAll(r => r.Id == id);
        for (int i = HotspotRules.Count - 1; i >= 0; i--)
        {
            if (HotspotRules[i].Id == id) HotspotRules.RemoveAt(i);
        }
        Save();
        Changed(nameof(NoHotspotRulesVisibility));
        EvaluateHotspotState("移除热点规则");
    }

    public void ToggleHotspotRuleLooseMatch(string id)
    {
        var rule = _prefs.HotspotRules.FirstOrDefault(r => r.Id == id);
        if (rule is null || rule.IsLocalHotspot) return;
        rule.MatchBySubnetOnly = !rule.MatchBySubnetOnly;
        int idx = HotspotRules.IndexOf(rule);
        if (idx >= 0) { HotspotRules.RemoveAt(idx); HotspotRules.Insert(idx, rule); }
        Save();
        EvaluateHotspotState("切换匹配模式");
    }

    public void EnableHotspotTemporaryOverride()
    {
        _hotspotTemporaryOverride = true;
        _stoppedManuallyOnCurrentNetwork = false;
        AppendLog("已临时开启直连（切换网络后自动恢复热点策略）");
        EvaluateHotspotState("临时开启");
        if (!Running && !string.IsNullOrWhiteSpace(PeerIP)) StartInternal(automatic: false);
    }

    private void ApplyNetworkSnapshot(NetworkSnapshot snap)
    {
        if (_disposed) return;
        var oldKey = _lastNetworkKey;
        var newKey = snap.NetworkIdentityKey;
        _currentNetwork = snap;
        Changed(nameof(CurrentNetworkSummary));
        RefreshAddresses();
        if (!string.IsNullOrEmpty(oldKey) && oldKey != newKey)
        {
            if (_hotspotTemporaryOverride)
            {
                _hotspotTemporaryOverride = false;
                AppendLog("网络已切换，自动清除「临时开启」恢复热点策略");
            }
            _stoppedManuallyOnCurrentNetwork = false;
        }
        _lastNetworkKey = newKey;
        EvaluateHotspotState(oldKey != newKey ? "网络切换" : "状态刷新");
    }

    private void EvaluateHotspotState(string reason)
    {
        if (!_initialized || _disposed) return;
        var eval = HotspotPolicy.Evaluate(HotspotAutoEnabled, _prefs.HotspotRules, _hotspotTemporaryOverride, _currentNetwork);
        HotspotStatusText = eval.Reason;
        switch (eval.Kind)
        {
            case HotspotEvaluationKind.Disabled:
            case HotspotEvaluationKind.OverrideActive:
                if (HotspotStandby) { HotspotStandby = false; StartDiscoveryIfAllowed(); }
                break;
            case HotspotEvaluationKind.Standby:
                CancelHotspotAutoStart();
                if (!HotspotStandby) { HotspotStandby = true; AppendLog("进入静默低占用待机：" + eval.Reason); }
                StopDiscovery();
                if (Running) StopInternal(bySystemStandby: true);
                break;
            case HotspotEvaluationKind.Matched:
                if (HotspotStandby)
                {
                    HotspotStandby = false;
                    AppendLog($"检测到目标热点（{eval.MatchedRule?.Label}），退出静默待机");
                    StartDiscoveryIfAllowed();
                }
                if (!Running && !_sleeping && !_stoppedManuallyOnCurrentNetwork && !string.IsNullOrWhiteSpace(PeerIP))
                {
                    ScheduleHotspotAutoStart();
                }
                break;
        }
    }

    private void CancelHotspotAutoStart() { _hotspotStartCts?.Cancel(); _hotspotStartCts?.Dispose(); _hotspotStartCts = null; }

    private async void ScheduleHotspotAutoStart()
    {
        CancelHotspotAutoStart();
        var cts = new CancellationTokenSource();
        _hotspotStartCts = cts;
        try
        {
            await Task.Delay(1200, cts.Token);
            if (!_disposed && !cts.IsCancellationRequested && HotspotAutoEnabled && !HotspotStandby && !_sleeping && !_stoppedManuallyOnCurrentNetwork && !Running && !string.IsNullOrWhiteSpace(PeerIP))
            {
                StartInternal(automatic: true);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex) { AppendLog("热点自动启动失败：" + ex.Message); }
    }

    public void Toggle() { if (Running) Stop(); else Start(); }
    public void Start() => StartInternal(automatic: false);

    private void StartInternal(bool automatic)
    {
        CancelHotspotAutoStart();
        if (Running || _disposed) return;
        if (!automatic)
        {
            _stoppedManuallyOnCurrentNetwork = false;
            if (HotspotStandby) { _hotspotTemporaryOverride = true; HotspotStandby = false; StartDiscoveryIfAllowed(); }
        }
        var ip = (PeerIP ?? "").Trim();
        var secret = (PairingCode ?? "").Trim();
        if (string.IsNullOrWhiteSpace(ip))
        {
            if (!automatic) MessageBox.Show("请先从局域网列表选择一台设备，或手动输入对方 IP 地址。", "LinkDesk");
            return;
        }
        if (secret.Length < 4)
        {
            if (!automatic) MessageBox.Show("请设置至少 4 位的共享配对码（两端填写相同配对码即可加密直连）。", "LinkDesk");
            return;
        }
        try
        {
            if (!_engine.Start())
            {
                if (!automatic) MessageBox.Show("无法安装底层键鼠钩子，请尝试以普通或管理员权限重试。", "LinkDesk");
                return;
            }
            _transport.Start(ip, secret);
            Running = true;
            AppendLog(automatic ? "热点/唤醒自动启动双向直连" : "已启动双向直连：任意一端鼠标滑向边缘即可 低延迟接管");
        }
        catch (Exception ex)
        {
            _engine.Stop();
            if (!automatic) MessageBox.Show("启动失败：" + ex.Message, "LinkDesk");
        }
    }

    public void ToggleEdgeSwitchLock()
    {
        EdgeSwitchLocked = !EdgeSwitchLocked;
        AppendLog(EdgeSwitchLocked ? "已锁定当前屏幕（边缘切屏已暂停，按 Ctrl+Alt+L 解锁）" : "已解锁边缘切屏");
    }

    public void ToggleControlViaHotkey() => _engine.ToggleControlViaHotkey();

    public void Stop() => StopInternal(bySystemStandby: false);

    private void StopInternal(bool bySystemStandby)
    {
        CancelHotspotAutoStart();
        if (!bySystemStandby && HotspotAutoEnabled && !HotspotStandby) _stoppedManuallyOnCurrentNetwork = true;
        _engine.Stop();
        _transport.Stop();
        Running = false;
        Connected = false;
        _rttMs = null;
        _perfText = "";
        Changed(nameof(RttText));
        Changed(nameof(RttVisibility));
        Changed(nameof(PerfText));
        Changed(nameof(PerfVisibility));
        _controlState = FlowControlState.Idle;
        NotifyStatusChanged();
        if (!bySystemStandby) AppendLog("已停止 LinkDesk");
    }

    private void Save()
    {
        try
        {
            Directory.CreateDirectory(_dir);
            File.WriteAllText(_prefsPath, JsonSerializer.Serialize(_prefs, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch { }
    }

    public void AppendLog(string msg)
    {
        Logs.Add($"{DateTime.Now:HH:mm:ss}  {msg}");
        while (Logs.Count > 150) Logs.RemoveAt(0);
        Changed(nameof(LogText));
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        CancelHotspotAutoStart();
        SystemEvents.PowerModeChanged -= OnPowerModeChanged;
        SystemEvents.SessionSwitch -= OnSessionSwitch;
        StopInternal(bySystemStandby: true);
        StopDiscovery();
        _hotspotMonitor.Dispose();
        _transport.Dispose();
        _engine.Dispose();
    }
}

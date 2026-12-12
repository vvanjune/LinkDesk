using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using Forms = System.Windows.Forms;

namespace LinkDesk;

public partial class MainWindow : Window
{
    public FlowModel Model { get; } = new();
    private readonly Forms.NotifyIcon _tray;
    private bool _quitting;

    public MainWindow()
    {
        InitializeComponent();
        DataContext = Model;
        System.Drawing.Icon trayIcon;
        try
        {
            using var s = Application.GetResourceStream(new System.Uri("pack://application:,,,/Assets/LinkDesk.ico")).Stream;
            using var src = new System.Drawing.Icon(s);
            trayIcon = (System.Drawing.Icon)src.Clone();
        }
        catch
        {
            trayIcon = System.Drawing.SystemIcons.Application;
        }
        _tray = new Forms.NotifyIcon
        {
            Icon = trayIcon,
            Text = "LinkDesk · 双向键鼠直连",
            Visible = true
        };
        var menu = new Forms.ContextMenuStrip();
        var statusItem = new Forms.ToolStripMenuItem("状态：未启动") { Enabled = false };
        var toggleItem = new Forms.ToolStripMenuItem("启动直连", null, (_, _) => Dispatcher.Invoke(() => Model.Toggle()));
        var lockItem = new Forms.ToolStripMenuItem("锁定当前屏幕 (Ctrl+Alt+L)", null, (_, _) => Dispatcher.Invoke(() => Model.ToggleEdgeSwitchLock()));
        var switchItem = new Forms.ToolStripMenuItem("立即切换控制 (Ctrl+Alt+\\)", null, (_, _) => Dispatcher.Invoke(() => Model.ToggleControlViaHotkey()));
        var overrideItem = new Forms.ToolStripMenuItem("临时开启直连", null, (_, _) => Dispatcher.Invoke(() => Model.EnableHotspotTemporaryOverride()));
        menu.Items.Add(statusItem);
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("打开 LinkDesk", null, (_, _) => Dispatcher.Invoke(() => { Show(); WindowState = WindowState.Normal; Activate(); }));
        menu.Items.Add(toggleItem);
        menu.Items.Add(lockItem);
        menu.Items.Add(switchItem);
        menu.Items.Add(overrideItem);
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("退出 LinkDesk", null, (_, _) => Dispatcher.Invoke(() => { _quitting = true; Close(); }));
        menu.Opening += (_, _) =>
        {
            statusItem.Text = "状态：" + Model.StatusHeadline;
            toggleItem.Text = Model.Running ? "停止直连" : "启动直连";
            lockItem.Text = Model.EdgeSwitchLocked ? "解锁边缘切屏 (Ctrl+Alt+L)" : "锁定当前屏幕 (Ctrl+Alt+L)";
            lockItem.Visible = Model.Running;
            switchItem.Visible = Model.Connected;
            overrideItem.Visible = Model.HotspotStandby;
        };
        _tray.ContextMenuStrip = menu;
        _tray.DoubleClick += (_, _) => Dispatcher.Invoke(() => { Show(); WindowState = WindowState.Normal; Activate(); });
        Closing += OnClosing;
    }

    private void OnClosing(object? sender, CancelEventArgs e)
    {
        if (!_quitting && Model.KeepBackground)
        {
            e.Cancel = true;
            Hide();
            return;
        }
        _tray.Visible = false;
        _tray.Dispose();
        Model.Dispose();
        Application.Current.Shutdown();
    }

    private void OnNavClick(object s, RoutedEventArgs e)
    {
        if (s is FrameworkElement { Tag: string tab }) Model.ActiveTab = tab;
    }

    private void OnEdgeClick(object s, RoutedEventArgs e)
    {
        if (s is FrameworkElement { Tag: string edge }) Model.PeerEdgeWire = edge;
    }

    private void OnToggle(object s, RoutedEventArgs e) => Model.Toggle();
    private void OnToggleEdgeLock(object s, RoutedEventArgs e) => Model.ToggleEdgeSwitchLock();
    private void OnHotkeySwitch(object s, RoutedEventArgs e) => Model.ToggleControlViaHotkey();
    private void OnRefresh(object s, RoutedEventArgs e) => Model.RefreshAddresses();
    private void OnTempOverride(object s, RoutedEventArgs e) => Model.EnableHotspotTemporaryOverride();
    private void OnAddHotspot(object s, RoutedEventArgs e) => Model.AddCurrentHotspotRule();
    private void OnRefreshHotspot(object s, RoutedEventArgs e) => Model.RefreshHotspotSnapshot();
    private void OnClearLogs(object s, RoutedEventArgs e) => Model.ClearLogs();
    private void OnRemoveHotspot(object s, RoutedEventArgs e) { if (s is Button { Tag: string id }) Model.RemoveHotspotRule(id); }
    private void OnToggleHotspotMode(object s, RoutedEventArgs e) { if (s is Button { Tag: string id }) Model.ToggleHotspotRuleLooseMatch(id); }
    private void OnSelectPeer(object s, RoutedEventArgs e) { if (s is Button { Tag: FlowPeerInfo peer }) Model.SelectPeer(peer); }
}

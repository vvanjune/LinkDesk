using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using Microsoft.Win32;

namespace LinkDesk;
public sealed class Preferences {
 public string LocalName {get;set;} = "";
 public string PeerName {get;set;} = "";
 public string Host {get;set;} = "";
 public bool Server {get;set;}
 public string Layout {get;set;} = "left";
 public bool KeepBackground {get;set;} = true;
 public bool AutoConnect {get;set;}=true;
 public bool AutoStartOnLaunch {get;set;}
 public bool LastSessionRequested {get;set;}
 public bool WakeDisplayOnRemoteInput {get;set;}
 public int SwitchDelay {get;set;}
 public int ClipboardLimitMB {get;set;}=1;
 public string MapSuper {get;set;}="super";
 public string MapControl {get;set;}="ctrl";
 public string MapOption {get;set;}="alt";
 public string MapShift {get;set;}="shift";
 public bool InvertVertical {get;set;}
 public bool InvertHorizontal {get;set;}
 public double VerticalSpeed {get;set;}=1;
 public double HorizontalSpeed {get;set;}=1;
 public bool AutoDiscover {get;set;}=true;
 public bool HotspotAutoEnabled {get;set;}
 public List<HotspotRule> HotspotRules {get;set;}=new();
}
public sealed class LinkModel : INotifyPropertyChanged, IDisposable {
 public string AppVersion => typeof(LinkModel).Assembly.GetName().Version?.ToString(3) ?? "开发版本";
 public event PropertyChangedEventHandler? PropertyChanged;
 private void Changed([CallerMemberName] string? key = null) => PropertyChanged?.Invoke(this,new PropertyChangedEventArgs(key));
 private readonly string folder;
 private readonly string tlsFolder;
 private readonly string engine;
 private readonly bool observeSystemEvents;
 private readonly Func<DesktopSnapshot> desktopState;
 private readonly TimeSpan recoveryDelay;
 private readonly TimeSpan failureNotice, failureEscalate;
 private DateTime? failingSince;
 private DateTime lastRefreshAt=DateTime.MinValue;
 private DateTime lastHotspotReloadAt=DateTime.MinValue;
 private bool failureReloadTriggered;
 private int failureCount;
 private bool failureEscalated;
 private long failureRevision;
 internal int FailureRefreshes {get;private set;}
 private void ResetFailure(){connectionFailure="";refusalDetail="";failingSince=null;failureCount=0;failureEscalated=false;failureReloadTriggered=false;lastRefreshAt=DateTime.MinValue;failureRevision++;}
 private void ConnectionRecovered(){
  if(failingSince is {} since){var elapsed=DateTime.UtcNow-since;Log($"连接恢复，本次中断 {(int)elapsed.TotalMinutes} 分 {elapsed.Seconds} 秒");}
  ResetFailure();
 }
 private void UpdateDisplay(string newStatus,string newDetail){
  if(Status!=newStatus)Status=newStatus;
  if(Detail!=newDetail)Detail=newDetail;
 }
 internal bool ObserveConnectionOutput(string line){
  if(disposed||!desired||Server)return false;
  if(line.Contains("connected to secure socket",StringComparison.OrdinalIgnoreCase)){if(Connected||refusalDetail.Length>0)return false;UpdateDisplay("正在确认共享连接","加密通道已建立，等待共享会话确认。");return false;}
  if(!line.Contains("failed to connect to server",StringComparison.OrdinalIgnoreCase)&&!line.Contains("server is dead",StringComparison.OrdinalIgnoreCase))return false;
  connectionFailure=line.Contains("refused",StringComparison.OrdinalIgnoreCase)?"当前地址的连接被拒绝，请确认对端已启动共享并允许局域网访问。":
   line.Contains("timed out",StringComparison.OrdinalIgnoreCase)?"连接超时，尚不能判断是对端未就绪、网络隔离还是防火墙阻断。":
   line.Contains("server is dead",StringComparison.OrdinalIgnoreCase)?"与共享端的连接已中断，正在等待重新连接。":"暂时无法建立连接，请确认地址和对端共享状态。";
  Connected=false;failureCount++;
  if(failingSince is null){UpdateDisplay("正在重连所选设备","当前地址："+Host);failingSince=DateTime.UtcNow;failureReloadTriggered=false;Log("连接失败开始："+Host);_=WatchFailure(++failureRevision);}
  return true;
 }
 private async Task WatchFailure(long revision){
  var delayMs=failureNotice<TimeSpan.FromSeconds(1)?100:1000;
  while(revision==failureRevision&&failingSince is {} since&&!disposed&&desired&&!Server){
   if(Running&&!restarting&&!recovery.Paused&&!recovery.Blocked){
    var now=DateTime.UtcNow;var elapsed=now-since;
    if(AutoConnect&&elapsed>=failureNotice&&(now-lastRefreshAt).TotalSeconds>=15){lastRefreshAt=now;FailureRefreshes++;discovery?.Refresh();}
    var reloadAfter=failureNotice>TimeSpan.FromSeconds(25)?failureNotice:TimeSpan.FromSeconds(25);
    if(AutoConnect&&!failureReloadTriggered&&elapsed>=reloadAfter&&(now-lastHotspotReloadAt).TotalSeconds>=25&&pipe?.IsConnected==true&&DesktopReady){
     failureReloadTriggered=true;
     lastHotspotReloadAt=now;
     Log($"连续重连超过 {(int)elapsed.TotalSeconds} 秒未成功，安全重建连接核心。");
     _ = ReloadCoreSafe("连接持续失败，重新建立连接");
    }
    if(elapsed>=failureEscalate&&!failureEscalated){failureEscalated=true;Log("连接失败持续："+Host+"；请检查对端共享与网络。");}
    ShowConnectionFailure();
   }
   await Task.Delay(delayMs);
  }
 }
 private async Task ReloadCoreSafe(string reason){
  if(restarting||disposed||!desired)return;
  restarting=true;
  try{await ReloadCore(reason,automatic:true);}
  catch(Exception e){Log("自动重建连接失败："+e.Message);}
  finally{restarting=false;}
 }
 internal string ConnectionDiagnosis {
  get {
   var peer=SelectedDevice;
   var found=peer?.Online==true?(peer.Role=="client"?"最近发现对端应用，但它公告为接收端；请核对另一端已切换到共享。":"最近发现对端应用；发现成功不代表共享连接已建立。"):
    AutoDiscover?"暂未发现所选设备，这不代表 Wi-Fi 已断开。":"局域网发现已关闭，请核对保存的地址。";
   return $"当前地址：{Host}。{found} {connectionFailure} 若地址已变，可停止共享后在“配对设备”更新地址。";
  }
 }
 private void ShowConnectionFailure(){
  if(!desired||Connected||restarting||recovery.Blocked)return;
  if(refusalDetail.Length>0){UpdateDisplay("连接被拒绝",refusalDetail);return;}
  if(failingSince is not {} since)return;
  var newStatus=failureEscalated?"无法连接所选设备":DateTime.UtcNow-since>=failureNotice?(AutoConnect&&AutoDiscover?"正在重新查找所选设备":"正在等待重新连接"):"正在重连所选设备";
  UpdateDisplay(newStatus,ConnectionDiagnosis);
 }
 private readonly RecoveryIntent recovery = new();
 private CancellationTokenSource? startup;
 internal Task AutomaticStartTask {get;private set;}=Task.CompletedTask;
 private TaskCompletionSource<bool>? probe;
 private string? probeNonce;
 private string activeConfiguration="";
 private bool suspended,locked;
 private Preferences preferences;
 private Process? child;
 private NamedPipeClientStream? pipe;
 private CancellationTokenSource? session;
 private bool desired;
 private bool disposed;
 private bool restarting;
 private bool urgentRecovery;
 private bool restartPending, settingsPending, identityRejected;
 private long stopRevision;
 private DateTime coreStartedAt;
 private string connectionFailure="", refusalDetail="";
 private bool DesktopReady=>!suspended&&!locked&&ReadDesktop().Ready;
 private DiscoveryClient? discovery;
 private DiscoveryResponder? announcement;
 private PeerStore? peers;
 private string activeProfile="";
 private long discoveryGeneration;
 private string? discoveryIdentity;
 public ObservableCollection<PairedDevice> Devices {get;private set;}=new();
 public PairedDevice? SelectedDevice=>peers?.Selected;
 public string CurrentPeerLabel=>SelectedDevice?.Label??"尚未选择设备";
 public string CurrentPeerSummary=>SelectedDevice is null?"请先到配对设备中选择电脑。":$"{SelectedDevice.PlatformLabel} · {SelectedDevice.RoleLabel} · 指纹 {SelectedDevice.ShortID}";
 public string ManualName {get;set;}="";
 public string ManualHost {get;set;}="";
 public string ManualFingerprint {get;set;}="";
 public string ManualPlatform {get;set;}="unknown";
 private DateTime lastDiscoverySeen=DateTime.MinValue;
 private DateTime lastLocalLayoutEditAt=DateTime.MinValue;
 private long generation;
 private readonly HashSet<string> seen = new();
 public ObservableCollection<string> Logs {get;} = new();
 public string LocalName {get=>preferences.LocalName;set{preferences.LocalName=value;Changed();}}
 public string PeerName {get=>preferences.PeerName;set{preferences.PeerName=value;Changed();}}
 public string Host {get=>preferences.Host;set{preferences.Host=value;Changed();}}
 public bool Server {get=>preferences.Server;set{preferences.Server=value;Changed();Changed(nameof(Role));Changed(nameof(IsReceiver));Changed(nameof(CanMap));Changed(nameof(CanScroll));Changed(nameof(MappingHint));Changed(nameof(ScrollingHint));Changed(nameof(CanManualHost));}}
 public bool IsReceiver {get=>!Server;set{if(value)Server=false;}}
 public string Role {get=>Server?"共享本机键鼠":"接收另一台电脑的键鼠";}
 public string Layout {get=>preferences.Layout;set{preferences.Layout=value;Changed();}}
 public bool KeepBackground {get=>preferences.KeepBackground;set{preferences.KeepBackground=value;Save();Changed();}}
 public bool AutoConnect {get=>preferences.AutoConnect;set{preferences.AutoConnect=value;if(!value)recovery.Signal();Save();Changed();}}
 public bool AutoStartOnLaunch {get=>preferences.AutoStartOnLaunch;set{preferences.AutoStartOnLaunch=value;if(!value)CancelAutomaticStart();Save();Changed();}}
 public bool WakeDisplayOnRemoteInput {get=>preferences.WakeDisplayOnRemoteInput;set{preferences.WakeDisplayOnRemoteInput=value;Save();Changed();}}
 public string SwitchDelayChoice {
  get=>Math.Clamp(preferences.SwitchDelay,0,5000).ToString();
  set{if(int.TryParse(value,out var v))preferences.SwitchDelay=Math.Clamp(v,0,5000);Changed();}
 }
 public string ClipboardLimitChoice {
  get=>Math.Clamp(preferences.ClipboardLimitMB,0,50).ToString();
  set{if(int.TryParse(value,out var v))preferences.ClipboardLimitMB=Math.Clamp(v,0,50);Changed();}
 }
 public bool AutoDiscover {get=>preferences.AutoDiscover;set{preferences.AutoDiscover=value;Save();Changed();Changed(nameof(CanManualHost));ConfigureDiscovery();}}
 public bool HotspotAutoEnabled {
  get=>preferences.HotspotAutoEnabled;
  set{
   if(preferences.HotspotAutoEnabled==value)return;
   preferences.HotspotAutoEnabled=value;
   if(!value){hotspotTemporaryOverride=false;stoppedManuallyOnCurrentNetwork=false;}
   Save();
   Changed();
   EvaluateHotspotState("热点开关变更");
  }
 }
 public ObservableCollection<HotspotRule> HotspotRules {get;private set;}=new();
 private bool hotspotTemporaryOverride;
 public bool HotspotTemporaryOverride {get=>hotspotTemporaryOverride;private set{if(hotspotTemporaryOverride==value)return;hotspotTemporaryOverride=value;Changed();Changed(nameof(CanTemporaryOverride));}}
 private bool hotspotStandby;
 public bool HotspotStandby {get=>hotspotStandby;private set{if(hotspotStandby==value)return;hotspotStandby=value;Changed();Changed(nameof(CanTemporaryOverride));}}
 public bool CanTemporaryOverride=>HotspotStandby&&SelectedDevice is not null;
 private NetworkSnapshot currentNetwork=NetworkSnapshot.Empty;
 public string CurrentNetworkSummary=>currentNetwork.SummaryText;
 private string hotspotStatusText="未启用热点自动启停";
 public string HotspotStatusText {get=>hotspotStatusText;private set{if(hotspotStatusText==value)return;hotspotStatusText=value;Changed();}}
 private HotspotMonitor? hotspotMonitor;
 private CancellationTokenSource? hotspotAutoStartCts;
 private TimeSpan hotspotAutoStartDelay=TimeSpan.FromMilliseconds(1500);
 private string lastNetworkIdentityKey="";
 private bool stoppedManuallyOnCurrentNetwork;
 private bool initialized;
 private bool restoringInput;
 private CancellationTokenSource? inputApplyCts;
 public bool CanManualHost=>CanEdit&&!Server;
 public bool CanArrangeLayout=>SelectedDevice is not null;
 public string LocalFingerprint {get;private set;}="正在准备本机身份…";
 private string discoveryStatus="正在查找局域网设备";
 public string DiscoveryStatus {get=>discoveryStatus;private set{if(discoveryStatus==value)return;discoveryStatus=value;Log("发现状态："+value);Changed();}}
 public string MapSuper {get=>preferences.MapSuper;set{if(preferences.MapSuper==value)return;preferences.MapSuper=value;Changed();ScheduleInputApply();}}
 public string MapControl {get=>preferences.MapControl;set{if(preferences.MapControl==value)return;preferences.MapControl=value;Changed();ScheduleInputApply();}}
 public string MapOption {get=>preferences.MapOption;set{if(preferences.MapOption==value)return;preferences.MapOption=value;Changed();ScheduleInputApply();}}
 public string MapShift {get=>preferences.MapShift;set{if(preferences.MapShift==value)return;preferences.MapShift=value;Changed();ScheduleInputApply();}}
 public bool InvertVertical {get=>preferences.InvertVertical;set{if(preferences.InvertVertical==value)return;preferences.InvertVertical=value;Changed();ScheduleInputApply();}}
 public bool InvertHorizontal {get=>preferences.InvertHorizontal;set{if(preferences.InvertHorizontal==value)return;preferences.InvertHorizontal=value;Changed();ScheduleInputApply();}}
 public double VerticalSpeed {get=>preferences.VerticalSpeed;set{if(Math.Abs(preferences.VerticalSpeed-value)<0.0001)return;preferences.VerticalSpeed=value;Changed();ScheduleInputApply();}}
 public double HorizontalSpeed {get=>preferences.HorizontalSpeed;set{if(Math.Abs(preferences.HorizontalSpeed-value)<0.0001)return;preferences.HorizontalSpeed=value;Changed();ScheduleInputApply();}}
 public bool CanMap=>Server;
 public bool CanScroll=>!Server;
 public string MappingHint=>Server?"只改变另一台电脑收到的按键，本机键盘保持原样。":"按键映射由共享端发送。请在另一台电脑的“键盘与鼠标”中设置。";
 public string ScrollingHint=>Server?"接收端滚动设置请在另一台电脑调整。":"仅调整来自另一台电脑的远程滚动，不影响本机鼠标。";
 public void MappingPreset(bool macHabit){MapSuper=macHabit?"ctrl":"super";MapControl=macHabit?"super":"ctrl";MapOption="alt";MapShift="shift";}
 public void ResetScrolling(){InvertVertical=false;InvertHorizontal=false;VerticalSpeed=1;HorizontalSpeed=1;}
 private bool running;
 public bool Running {get=>running;private set{running=value;Changed();Changed(nameof(StartLabel));Changed(nameof(CanEdit));Changed(nameof(CanMap));Changed(nameof(CanScroll));Changed(nameof(CanManualHost));}}
 public bool CanEdit => !Running;
 public string StartLabel => Running?"停止共享":"启动共享";
 private bool connected;
 public bool Connected {get=>connected;private set{connected=value;Changed();}}
 private string status="准备连接",detail="选择已配对设备后启动连接。";
 public string Status {get=>status;private set{status=value;Changed();}}
 public string Detail {get=>detail;private set{detail=value;Changed();}}
 public string Address => Server ? PreferredServerAddress() : Host;
 private static string PreferredServerAddress() {
  var all = NetworkInterface.GetAllNetworkInterfaces()
   .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType is not (NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel))
   .ToArray();
  var physical = all.Where(n => !HotspotPolicy.IsVirtualAdapter(n)).ToArray();
  var source = physical.Length > 0 ? physical : all;
  var candidates = source.SelectMany(n => {
   bool hasGw = false;
   try { hasGw = n.GetIPProperties().GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork && HotspotPolicy.IsUsableIPv4(g.Address.ToString())); } catch { }
   bool isHotspot = (n.Description ?? "").Contains("Wi-Fi Direct Virtual Adapter", StringComparison.OrdinalIgnoreCase);
   try {
    return n.GetIPProperties().UnicastAddresses
     .Where(a => a.Address.AddressFamily == AddressFamily.InterNetwork && HotspotPolicy.IsUsableIPv4(a.Address.ToString()))
     .Select(a => a.Address.ToString())
     .Select(ip => (ip, priority: (ip == "192.168.137.1" || isHotspot) ? 0 : (hasGw ? 1 : 2)));
   } catch { return Array.Empty<(string ip, int priority)>(); }
  })
  .OrderBy(x => x.priority)
  .Select(x => x.ip)
  .Distinct()
  .ToArray();
  return string.Join(" / ", candidates);
 }
 public void PropertyChangedForAddress()=>Changed(nameof(Address));
 public bool LoginEnabled {
  get { using var key=Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run"); return key?.GetValue("LinkDesk") is string; }
  set {
   try {
    using var key=Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run");
    if(value) key.SetValue("LinkDesk","\""+Environment.ProcessPath+"\" --background");
    else {key.DeleteValue("LinkDesk",false);CancelAutomaticStart();}
   } catch(Exception e) { MessageBox.Show("设置未生效："+e.Message,"LinkDesk"); }
   Changed();
  }
 }
 public LinkModel() : this(null,null,true,null,null) {}
 internal LinkModel(string? profile,string? core,bool systemEvents,Func<DesktopSnapshot>? readiness,TimeSpan? delay,TimeSpan? failureNotice=null,TimeSpan? failureEscalate=null,TimeSpan? hotspotDelay=null) {
  this.failureNotice=failureNotice??TimeSpan.FromSeconds(30);this.failureEscalate=failureEscalate??TimeSpan.FromSeconds(60);
  if(hotspotDelay is {} hd)hotspotAutoStartDelay=hd;
  folder=profile??Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"LinkDesk");
  tlsFolder=Path.Combine(folder,"tls");engine=core??Path.Combine(AppContext.BaseDirectory,"core","deskflow-core.exe");
  observeSystemEvents=systemEvents;desktopState=readiness??WindowsDesktopState.Read;recoveryDelay=delay??TimeSpan.FromSeconds(3);
  try { preferences=JsonSerializer.Deserialize<Preferences>(File.ReadAllText(Path.Combine(folder,"preferences.json")))??new(); } catch { preferences=new(); }
  preferences.HotspotRules ??= new();
  HotspotRules=new ObservableCollection<HotspotRule>(preferences.HotspotRules);
  try{
   restoringInput=true;
   PrepareIdentity();
   if(!Name(LocalName)){var machine=Regex.Replace(Environment.MachineName,"[^A-Za-z0-9_.-]","-").Trim('-');if(string.IsNullOrEmpty(machine))machine="Windows";LocalName=machine[..Math.Min(100,machine.Length)]+"-"+PeerStore.Pin(LocalFingerprint)![..6];}
   peers=new PeerStore(folder);peers.Migrate(PeerName,Host,Server,CurrentInput());ApplySelected(true);RefreshDevices();Save();
  }catch(Exception e){Log("身份或设备列表准备失败："+e.Message);Detail=e.Message;}
  finally{restoringInput=false;}
  // Keep an existing enabled login item pointing at the executable after an update/move.
  if(observeSystemEvents)try{using var key=Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run",true);if(key?.GetValue("LinkDesk") is string)key.SetValue("LinkDesk","\""+Environment.ProcessPath+"\" --background");}catch(Exception e){Log("自启动路径更新失败："+e.Message);}
  initialized=true;
  if(observeSystemEvents){
   NetworkChange.NetworkAddressChanged+=NetworkChanged;SystemEvents.PowerModeChanged+=PowerChanged;SystemEvents.SessionSwitch+=SessionChanged;
   hotspotMonitor=new HotspotMonitor(snap=>Application.Current.Dispatcher.BeginInvoke(()=>ApplyNetworkSnapshot(snap)));
   hotspotMonitor.Start();
  }else{
   EvaluateHotspotState("初始化");
  }
  ConfigureDiscovery();
  Log("启动显示保护已启用；启动应用不会继承旧版自动开启共享的行为。");
 }
 private void PrepareIdentity(){LocalFingerprint=LinkIdentity.Prepare(folder,observeSystemEvents?Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),"Deskflow","tls"):null);Changed(nameof(LocalFingerprint));}
 private PeerInput CurrentInput()=>new(){Command=MapSuper,Control=MapControl,Option=MapOption,Shift=MapShift,InvertVertical=InvertVertical,InvertHorizontal=InvertHorizontal,VerticalSpeed=VerticalSpeed,HorizontalSpeed=HorizontalSpeed};
 private void ApplySelected(bool restoreInput) {
  var peer=SelectedDevice;if(peer is null)return;PeerName=peer.Name;Host=peer.Address;
  if(restoreInput){restoringInput=true;try{var input=peer.Input??new PeerInput{Command=peer.Platform=="macOS"?"ctrl":"super",Control=peer.Platform=="macOS"?"super":"ctrl"};MapSuper=input.Command;MapControl=input.Control;MapOption=input.Option;MapShift=input.Shift;InvertVertical=input.InvertVertical;InvertHorizontal=input.InvertHorizontal;VerticalSpeed=input.VerticalSpeed;HorizontalSpeed=input.HorizontalSpeed;}finally{restoringInput=false;}}
  Changed(nameof(Address));Changed(nameof(CurrentPeerLabel));Changed(nameof(CurrentPeerSummary));
 }
 private void RefreshDevices(){Devices=new ObservableCollection<PairedDevice>(peers?.Devices??Array.Empty<PairedDevice>());Changed(nameof(Devices));Changed(nameof(SelectedDevice));Changed(nameof(CurrentPeerLabel));Changed(nameof(CurrentPeerSummary));Changed(nameof(CanTemporaryOverride));Changed(nameof(CanArrangeLayout));}
 public void SelectDevice(string id) {
  if(Running){MessageBox.Show("请先停止共享，再切换设备。","LinkDesk");return;}
  var peer=peers?.Devices.FirstOrDefault(d=>d.Id==id);if(peer is null)return;
  if(!peer.Paired&&MessageBox.Show($"核对 {peer.Label} 的本机指纹：\n\n{peer.FormattedFingerprint}\n\n只有与对方连接页显示的完整指纹一致时才允许配对。", "确认设备身份",MessageBoxButton.YesNo,MessageBoxImage.Question)!=MessageBoxResult.Yes)return;
  try{Stop();peers!.SetInput(CurrentInput());if(peer.Paired)peers.Select(id);else peers.Pair(id);ApplySelected(true);Save();RefreshDevices();Status="已选择 "+CurrentPeerLabel;Detail="点击启动共享；另一端也需选择本机并确认配对。";}catch(Exception e){MessageBox.Show(e.Message,"LinkDesk");}
 }
 public void AddManualDevice() {
  var pin=PeerStore.Pin(ManualFingerprint);
  if(pin==PeerStore.Pin(LocalFingerprint)||!Name(ManualName)||!Regex.IsMatch(ManualHost,@"^[A-Za-z0-9_.:\[\]-]{1,255}$")||pin is null){MessageBox.Show("请输入对方的本机名称、地址和完整 SHA-256 本机指纹。","LinkDesk");return;}
  try{peers?.Observe(new PairedDevice{Fingerprint=pin,Name=ManualName,Address=ManualHost,Platform=ManualPlatform,Role=Server?"client":"server"});RefreshDevices();SelectDevice(pin);}catch(Exception e){MessageBox.Show(e.Message,"LinkDesk");}
 }
 public void UpdateSelectedAddress(string id,string address){
  if(Running||desired||restarting)throw new InvalidOperationException("请先停止共享，再更新地址。");
  if(peers is null||SelectedDevice?.Id!=id)throw new InvalidOperationException("只能更新当前已选择的配对设备。");
  var old=SelectedDevice?.Address;
  peers.UpdateSelectedAddress(id,address.Trim());ApplySelected(false);Save();RefreshDevices();lastDiscoverySeen=DateTime.MinValue;
  Log($"手动更新所选设备地址：{old} → {Host}；配对指纹不变。");Status="设备地址已更新";Detail="点击启动共享，仍会核对原有配对身份。";
 }
 public void RenameDevice(string id,string alias){try{peers?.Rename(id,alias);RefreshDevices();}catch(Exception e){MessageBox.Show(e.Message,"LinkDesk");}}
 public void ForgetDevice(string id){if(Running){MessageBox.Show("请先停止共享，再忘记设备。","LinkDesk");return;}try{if(SelectedDevice?.Id==id)Stop();peers?.Forget(id);RefreshDevices();Status="配对已移除";Detail="再次连接需要重新核对指纹。";}catch(Exception e){MessageBox.Show(e.Message,"LinkDesk");}}
 public void RefreshDiscovery()=>discovery?.Refresh();
 public void ConfigureDiscovery() {
  if(!initialized)return;
  var signature=LocalName+":"+Server+":"+LocalFingerprint+":"+AutoDiscover;
  if(!disposed&&HotspotStandby){
   discoveryIdentity=null;discoveryGeneration++;discovery?.Dispose();discovery=null;announcement?.Dispose();announcement=null;
   DiscoveryStatus="热点低占用待机中 · 已暂停局域网发现";
   return;
  }
  if(!disposed&&discoveryIdentity==signature&&discovery is not null&&announcement is not null)return;
  discoveryIdentity=signature;
  var revision=++discoveryGeneration;discovery?.Dispose();discovery=null;announcement?.Dispose();announcement=null;
  if(disposed||!AutoDiscover){DiscoveryStatus="发现已关闭，可手动添加设备。";return;}
  var pin=PeerStore.Pin(LocalFingerprint);if(pin is null||!Name(LocalName)){DiscoveryStatus="请先准备本机身份和名称。";return;}
  try{announcement=new DiscoveryResponder(LocalName,Server?"server":"client",Path.Combine(tlsFolder,"deskflow.pem"),24801,()=>Server?Layout:null,(fp,senderRole,serverLayout)=>Application.Current.Dispatcher.BeginInvoke(()=>HandleRemoteLayoutSync(fp,senderRole,serverLayout)));}catch(Exception e){Log("设备公告："+e.Message);}
  discovery=new DiscoveryClient(pin,()=>Host,
   incoming=>Application.Current.Dispatcher.BeginInvoke(()=>{
    if(disposed||revision!=discoveryGeneration||peers is null)return;
    ObserveDiscovered(incoming);
   }),message=>Application.Current.Dispatcher.BeginInvoke(()=>{if(!disposed&&revision==discoveryGeneration){DiscoveryStatus=message;RefreshDevices();}}),
   ()=>string.IsNullOrWhiteSpace(currentNetwork.GatewayIP)?Array.Empty<string>():new[]{currentNetwork.GatewayIP!},
   ()=>Connected?TimeSpan.FromSeconds(60):Running?TimeSpan.FromSeconds(5):TimeSpan.FromSeconds(30));
 }
 internal void ObserveDiscovered(PairedDevice incoming){
  if(disposed||peers is null)return;
  try{
   var oldName=SelectedDevice?.Name;var oldAddress=SelectedDevice?.Address;
   bool selected=peers.Observe(incoming);RefreshDevices();
   if(selected){bool returned=lastDiscoverySeen!=DateTime.MinValue&&(DateTime.UtcNow-lastDiscoverySeen).TotalSeconds>12;lastDiscoverySeen=DateTime.UtcNow;ApplySelected(false);Save();
    bool addressChanged=oldAddress!=incoming.Address;
    if(addressChanged)Log($"所选设备地址更新：{oldAddress} → {incoming.Address}（{incoming.Name}）");
    if(returned)Log("所选设备重新在线："+incoming.Address);
    if(oldName!=incoming.Name||addressChanged||returned)RequestRecovery(addressChanged?"所选设备地址已更新":"已核对所选设备的身份",addressChanged);
    if(!Server&&incoming.Role=="server"&&LayoutSyncCodec.ValidLayout(incoming.PeerLayout)&&(DateTime.UtcNow-lastLocalLayoutEditAt).TotalSeconds>3){
     var localView=OppositeLayout(incoming.PeerLayout);
     if(Layout!=localView){Layout=localView;Save();Log($"已同步共享端相对位置：另一台电脑在本机{LayoutDisplayName(localView)}");}
    }
   }
  }catch(Exception e){Log("设备列表："+e.Message);}
 }
 public void BeginAutomaticStart() {
  CancelAutomaticStart();
  if(disposed||!AutoStartOnLaunch||!preferences.LastSessionRequested||Running||HotspotStandby)return;
  startup=new CancellationTokenSource();AutomaticStartTask=AutomaticStart(startup.Token);
 }
 private async Task AutomaticStart(CancellationToken token) {
  try {
   Status="等待桌面准备就绪";Detail="本机屏幕稳定后再恢复共享；停止可取消。";
   // The explicit opt-in is separate from login startup and old AutoConnect.
   await Task.Delay(TimeSpan.FromSeconds(15),token);
   var stable=new DesktopStability();
   while(!disposed&&!token.IsCancellationRequested&&AutoStartOnLaunch&&preferences.LastSessionRequested&&!HotspotStandby) {
    if(!suspended&&!locked&&stable.Observe(ReadDesktop(),DateTimeOffset.UtcNow,TimeSpan.FromSeconds(5))) {
     Log("已确认默认用户桌面与物理显示路径稳定，执行已明确启用的自动共享。");Start();return;
    }
    await Task.Delay(1000,token);
   }
  }catch(OperationCanceledException){}
 }
 private DesktopSnapshot ReadDesktop(){try{return desktopState();}catch{return new(false,"");}}
 private void CancelAutomaticStart(){startup?.Cancel();startup?.Dispose();startup=null;}
 private void CancelHotspotAutoStart(){hotspotAutoStartCts?.Cancel();hotspotAutoStartCts?.Dispose();hotspotAutoStartCts=null;}
 private void CancelInputApply(){inputApplyCts?.Cancel();inputApplyCts?.Dispose();inputApplyCts=null;}
 private async void ScheduleInputApply(){
  if(!initialized||restoringInput||disposed)return;
  CancelInputApply();
  var cts=new CancellationTokenSource();
  inputApplyCts=cts;
  try{
   await Task.Delay(350,cts.Token);
   if(!disposed&&!cts.IsCancellationRequested)SaveAndApply();
  }catch(OperationCanceledException){}
  catch(Exception e){Log("输入设置自动应用失败："+e.Message);}
 }
 private void NetworkChanged(object? sender,EventArgs e)=>Application.Current.Dispatcher.BeginInvoke(NetworkSignal);
 internal void NetworkSignal(){if(disposed)return;Changed(nameof(Address));if(!HotspotStandby){if(AutoDiscover&&announcement is null)ConfigureDiscovery();discovery?.Refresh();}RequestRecovery("网络变化");}
 internal void PauseSignal(){suspended=true;recovery.Pause(true);CancelAutomaticStart();CancelHotspotAutoStart();}
 private void PowerChanged(object sender,PowerModeChangedEventArgs e)=>Application.Current.Dispatcher.BeginInvoke(()=>{
  if(disposed)return;
  if(e.Mode==PowerModes.Suspend){PauseSignal();Log("系统挂起，已取消排队恢复；保留已有核心。");}
  else if(e.Mode==PowerModes.Resume)ResumeSignal();
 });
 internal void ResumeSignal(){if(disposed)return;suspended=false;recovery.Pause(locked);hotspotMonitor?.RefreshNow();ApplyPendingSettings();if(!HotspotStandby){if(AutoDiscover&&announcement is null)ConfigureDiscovery();discovery?.Refresh();}Log("系统恢复：仅检查现有核心，不强制重启。");if(desired)RequestRecovery("电脑唤醒");else if(!HotspotStandby){EvaluateHotspotState("电脑唤醒");BeginAutomaticStart();}}
 private void SessionChanged(object sender,SessionSwitchEventArgs e)=>Application.Current.Dispatcher.BeginInvoke(()=>{
  if(disposed)return;
  if(e.Reason==SessionSwitchReason.SessionLock){locked=true;recovery.Pause(true);CancelAutomaticStart();CancelHotspotAutoStart();Log("会话锁定，已暂停排队启动与恢复。");}
  else if(e.Reason==SessionSwitchReason.SessionUnlock){locked=false;recovery.Pause(suspended);hotspotMonitor?.RefreshNow();ApplyPendingSettings();if(desired)RequestRecovery("会话解锁");else if(!HotspotStandby){EvaluateHotspotState("会话解锁");BeginAutomaticStart();}}
 });
 private async Task<bool> ProbeCore() {
  if(pipe?.IsConnected!=true)return false;
  var nonce=Guid.NewGuid().ToString("N");var pending=new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);probeNonce=nonce;probe=pending;
  try {var bytes=Encoding.UTF8.GetBytes("ping="+nonce+"\n");await pipe.WriteAsync(bytes);await pipe.FlushAsync();return await pending.Task.WaitAsync(TimeSpan.FromSeconds(3));}
  catch{return false;}
  finally{if(probe==pending){probe=null;probeNonce=null;}}
 }
 private async void RequestRecovery(string reason,bool immediate=false) {
  if(disposed||!desired||!AutoConnect||recovery.Paused||recovery.Blocked)return;
  urgentRecovery|=immediate;
  var request=recovery.Signal();
  await Task.Delay(urgentRecovery?TimeSpan.Zero:recoveryDelay);
  while((restarting||(Running&&pipe?.IsConnected!=true&&(DateTime.UtcNow-coreStartedAt).TotalSeconds<10))&&!disposed&&desired&&recovery.Current(request,AutoConnect))await Task.Delay(50);
  if(disposed||!desired||!recovery.Current(request,AutoConnect))return;
  bool online=NetworkInterface.GetAllNetworkInterfaces().Any(n=>n.OperationalStatus==OperationalStatus.Up&&n.NetworkInterfaceType!=NetworkInterfaceType.Loopback);
  if(!online||!DesktopReady){Log(reason+"：网络或桌面尚未就绪，暂不变更核心。");return;}
  restarting=true;
  try {
   bool responsive=!Running||await ProbeCore();
   if(disposed||!desired||!recovery.Current(request,AutoConnect)||!DesktopReady)return;
   bool changed=Running&&DesiredConfiguration()!=activeConfiguration;
   var action=recovery.Decide(request,AutoConnect,true,online,Running,responsive,changed);
   Log(reason+"：恢复检查="+action+"，进程="+(child?.Id.ToString()??"none"));
   if(action==RecoveryAction.Keep){
    if(!Server&&!Connected&&failingSince is not null&&(DateTime.UtcNow-lastHotspotReloadAt).TotalSeconds>=20){
     lastHotspotReloadAt=DateTime.UtcNow;
     Log(reason+"：核心处于断线重连状态，安全重建连接通道。");
     if(recovery.Current(request,AutoConnect))await ReloadCore(reason+"（重置断线连接）",automatic:true);
    }
    return;
   }
   if(action==RecoveryAction.Hold){recovery.Block();Status="共享核心暂未响应";Detail="保留现场，不自动反复重启。请查看连接日志后手动停止并重试。";return;}
   if(action==RecoveryAction.Start){if(restartPending){WriteConfiguration();Launch();restartPending=false;}return;}
   if(action!=RecoveryAction.Reload)return;
   if(!recovery.Current(request,AutoConnect))return;
   await ReloadCore(reason,automatic:true);
  }catch(Exception e){recovery.Block();Status="自动恢复已暂停";Detail=e.Message;Log("恢复检查失败："+e.Message);}
  finally{if(recovery.Current(request,AutoConnect))urgentRecovery=false;restarting=false;}
 }
 private async Task ReloadCore(string reason,bool automatic=false) {
  Log(reason+"：请求连接核心正常退出并重新启动。");
  var owned=child;var id=++generation;restartPending=true;Connected=false;SendStop();session?.Cancel();pipe?.Dispose();pipe=null;
  if(owned is not null&&!owned.HasExited) {
   var exit=owned.WaitForExitAsync();
   if(await Task.WhenAny(exit,Task.Delay(5000))!=exit){recovery.Block();Status="等待旧共享进程退出";Detail="重载已暂停，避免强制终止后反复启动。";return;}
  }
  owned?.Dispose();child=null;Running=false;
  if(!disposed&&desired&&generation==id&&!recovery.Blocked&&DesktopReady&&(!automatic||AutoConnect)){
   WriteConfiguration();Launch();restartPending=false;settingsPending=false;
  }else if(desired&&!disposed){Status="等待桌面或恢复设置就绪";Detail="已正常退出旧核心；桌面可用后再继续，停止可取消。";if(settingsPending)ApplyPendingSettings();}
 }
 public async void SaveAndApply(){
  try{
   CancelInputApply();
   Save();
   if(!desired)return;
   settingsPending=true;
   if(recovery.Blocked){
    if(child is {HasExited:false}&&pipe?.IsConnected==true&&await ProbeCore()){
     recovery.StartSession();
     Log("检测到核心仍可响应，已恢复设置热重载。");
     ApplyPendingSettings();
    }else{
     Detail="当前共享已暂停自动恢复，请先点击“停止共享”并重新启动以应用新设置。";
     Log("设置已保存，但核心处于阻塞状态，等待用户手动重启。");
    }
    return;
   }
   ApplyPendingSettings();
  }catch(Exception e){Log("保存并应用设置失败："+e.Message);}
 }
 private async void ApplyPendingSettings(){
  try{
   var stopped=stopRevision;
   while(!disposed&&desired&&restarting&&stopped==stopRevision)await Task.Delay(50);
   if(disposed||!desired||!settingsPending||stopped!=stopRevision||recovery.Blocked)return;
   if(!DesktopReady){await Task.Delay(1000);if(stopped==stopRevision)ApplyPendingSettings();return;}
   if(!Running&&!restartPending)return;
   if(Running&&DesiredConfiguration()==activeConfiguration){settingsPending=false;return;}
   restarting=true;
   try{await ReloadCore("设置更改");}
   catch(Exception e){recovery.Block();Status="重载失败";Detail=e.Message;Log("设置重载失败："+e.Message);}
   finally{restarting=false;}
  }catch(Exception e){Log("应用挂起设置失败："+e.Message);}
 }
 public void Save() { try {peers?.SetInput(CurrentInput());Directory.CreateDirectory(folder);File.WriteAllText(Path.Combine(folder,"preferences.json"),JsonSerializer.Serialize(preferences,new JsonSerializerOptions{WriteIndented=true}));ConfigureDiscovery();}catch(Exception e){MessageBox.Show("保存失败："+e.Message,"LinkDesk");} }
 private void Log(string line) {
  var entry=DateTimeOffset.Now.ToString("yyyy-MM-ddTHH:mm:ss.fffzzz")+" "+line;Logs.Add(entry);while(Logs.Count>300)Logs.RemoveAt(0);
  try{Directory.CreateDirectory(folder);var file=Path.Combine(folder,"linkdesk-session.log");if(File.Exists(file)&&new FileInfo(file).Length>2097152){File.Copy(file,file+".1",true);File.Delete(file);}File.AppendAllText(file,entry+Environment.NewLine);}catch{}
 }
 private void VerifyProtectedCore(){
  var file=Path.Combine(Path.GetDirectoryName(engine)!,"linkdesk-core.json");
  using var metadata=JsonDocument.Parse(File.ReadAllText(file));
  if(metadata.RootElement.GetProperty("displaySafetyVersion").GetInt32()!=1)throw new InvalidOperationException("显示保护核心版本不匹配");
  using var stream=File.OpenRead(engine);var hash=Convert.ToHexString(SHA256.HashData(stream)).ToLowerInvariant();
  if(metadata.RootElement.GetProperty("sha256").GetString()!=hash)throw new InvalidOperationException("显示保护核心校验失败，请重新解压完整安装包。");
 }
 private string DesiredConfiguration()=>string.Join("|",Server,LocalName,PeerName,Server?"":Host,Layout,MapSuper,MapControl,MapOption,MapShift,InvertVertical,InvertHorizontal,VerticalSpeed,HorizontalSpeed,WakeDisplayOnRemoteInput,Server?SwitchDelayChoice:"0",ClipboardLimitChoice,SelectedDevice?.Fingerprint);

 private static bool Name(string s)=>Regex.IsMatch(s,@"^[A-Za-z0-9][A-Za-z0-9_.-]{0,254}$");
 private static void RotateLogIfNeeded(string file,long maxBytes=2097152){
  try{
   if(File.Exists(file)&&new FileInfo(file).Length>maxBytes){
    File.Copy(file,file+".1",true);
    File.Delete(file);
   }
  }catch{}
 }
 public void Start() => StartInternal(automaticByHotspot:false);
 private void StartInternal(bool automaticByHotspot) {
  CancelAutomaticStart();
  CancelHotspotAutoStart();
  if(disposed)return;
  if(Running||restarting)return;
  if(!automaticByHotspot){
   stoppedManuallyOnCurrentNetwork=false;
   if(HotspotStandby){
    HotspotTemporaryOverride=true;
    HotspotStandby=false;
    ConfigureDiscovery();
   }
  }
  if(!File.Exists(engine)){MessageBox.Show("安装包中的连接核心不完整。请重新解压整个 LinkDesk 安装包，不要只复制 LinkDesk.exe。","LinkDesk");return;}
  if(Process.GetProcessesByName("deskflow").Any()||Process.GetProcessesByName("deskflow-core").Any()){MessageBox.Show("请先从系统托盘退出原版 Deskflow，然后在 LinkDesk 启动连接。","LinkDesk");return;}
  if(SelectedDevice is null){MessageBox.Show("请先在配对设备中选择并核对一台电脑。","LinkDesk");return;}
  ApplySelected(false);
  if(!Name(LocalName)||!Name(PeerName)||LocalName==PeerName){MessageBox.Show("电脑名称仅支持字母、数字、点、短横线和下划线，两台不能重名。","LinkDesk");return;}
  if(!Server&&!Regex.IsMatch(Host,@"^[A-Za-z0-9_.:\[\]-]{1,255}$")){MessageBox.Show("请输入有效的共享端地址。","LinkDesk");return;}
  if(!File.Exists(Path.Combine(Path.GetDirectoryName(engine)!,"settings","Deskflow.conf"))){MessageBox.Show("连接核心的便携配置缺失，请重新解压完整安装包。","LinkDesk");return;}
  try {
   VerifyProtectedCore();PrepareIdentity();ConfigureDiscovery();WriteConfiguration();
   identityRejected=false;ResetFailure();preferences.LastSessionRequested=true;Save();desired=true;recovery.StartSession();recovery.Pause(suspended||locked);Log((automaticByHotspot?"热点触发自动启动共享；用途=":"用户授权启动共享；用途=")+(Server?"共享":"接收"));Launch();
  }catch(Exception e){MessageBox.Show("无法启动："+e.Message,"LinkDesk");}
 }
 private void WriteConfiguration() {
   activeProfile=peers?.Session(Server)??throw new InvalidOperationException("设备列表未就绪");
   RotateLogIfNeeded(Path.Combine(activeProfile,"linkdesk-core.log"));
   var config=Path.Combine(activeProfile,"linkdesk-server.conf");
   var mapping=InputConfiguration.Mapping(MapSuper,MapControl,MapOption,MapShift);
   var scrolling=InputConfiguration.Scrolling(InvertVertical,InvertHorizontal,VerticalSpeed,HorizontalSpeed);
   var reverse=new Dictionary<string,string>{{"right","left"},{"left","right"},{"up","down"},{"down","up"}};
   var dir=reverse.ContainsKey(Layout)?Layout:"left";
   var switchOption=(Server?InputConfiguration.SwitchDelay(preferences.SwitchDelay):"");
   var clipLimit=Math.Clamp(preferences.ClipboardLimitMB,0,50);
   var clipOption=clipLimit>0?$"enableClipboard=true\nclipboardSize={clipLimit}\n":"enableClipboard=false\n";
   File.WriteAllText(config,$"section: links\n\t{LocalName}:\n\t\t{dir} = {PeerName}\n\t{PeerName}:\n\t\t{reverse[dir]} = {LocalName}\nend\n\nsection: options\nend\n");
   File.WriteAllText(Path.Combine(activeProfile,"LinkDesk.conf"),$"[core]\ncomputerName={LocalName}\ncoreMode={(Server?2:1)}\nprocessMode=0\nport=24800\npreventSleep=false\nwindowsScreenSaverSync=false\nwindowsWakeDisplayOnRemoteInput={WakeDisplayOnRemoteInput.ToString().ToLowerInvariant()}\n[computer_{LocalName}]\nname={LocalName}\n[computer_{PeerName}]\nname={PeerName}\n{(Server?mapping:"")}[client]\nremoteHost={Host}\nlanguageSync=false\ndynamicConnectionInterval=true\n{scrolling}[server]\nexternalConfig=true\nexternalConfigFile={config.Replace('\\','/')}\nprotocol=barrier\n{clipOption}{switchOption}[security]\ntlsEnabled=true\ncheckPeerFingerprints=true\n[log]\nlevel=Info\ntoFile=true\nfile={Path.Combine(activeProfile,"linkdesk-core.log").Replace('\\','/')}\n");
   activeConfiguration=DesiredConfiguration();
 }
 private void Launch() {
  if(disposed||!desired)return;
  if(Process.GetProcessesByName("deskflow").Any()||Process.GetProcessesByName("deskflow-core").Any()){desired=false;Running=false;Status="另一个连接正在运行";Detail="请先退出原版 Deskflow，再启动 LinkDesk。";return;}
  long id=++generation;seen.Clear();Connected=false;session=new();
  var p=new Process{StartInfo=new ProcessStartInfo(engine){UseShellExecute=false,CreateNoWindow=true,RedirectStandardOutput=true,RedirectStandardError=true},EnableRaisingEvents=true};
  p.StartInfo.Environment["XDG_STATE_HOME"]=activeProfile;
  p.StartInfo.ArgumentList.Add(Server?"server":"client");p.StartInfo.ArgumentList.Add("--new-instance");p.StartInfo.ArgumentList.Add("--settings");p.StartInfo.ArgumentList.Add(Path.Combine(activeProfile,"LinkDesk.conf"));
  void Line(object sender,DataReceivedEventArgs e){if(e.Data is null)return;Application.Current.Dispatcher.BeginInvoke(()=>{if(id!=generation||!desired)return;if(ObserveConnectionOutput(e.Data))return;Log(e.Data);if(e.Data.Contains("FATAL")||e.Data.Contains("ERROR"))Detail="启动遇到问题，请查看连接日志。";});}
  p.OutputDataReceived+=Line;p.ErrorDataReceived+=Line;
  p.Exited+=(_,_)=>Application.Current.Dispatcher.BeginInvoke(()=>{
   if(disposed||id!=generation)return;
   probe?.TrySetResult(false);
   if(!desired){Running=false;Connected=false;session?.Cancel();pipe?.Dispose();pipe=null;if(!identityRejected){Status="已停止";Detail="点击启动，恢复键鼠共享。";}return;}
   ResetFailure();restartPending=false;
   int exit=p.ExitCode;Running=false;Connected=false;pipe?.Dispose();pipe=null;session?.Cancel();
   Log("核心退出：pid="+p.Id+" exit="+exit+"；不自动反复拉起进程。");desired=false;recovery.Block();preferences.LastSessionRequested=false;Save();Status=exit==0?"已停止":"共享核心意外停止";Detail="请查看连接日志；确认后手动启动，不自动反复重试。";
  });
  try {p.Start();coreStartedAt=DateTime.UtcNow;child=p;Log("核心启动：pid="+p.Id+" generation="+id+" 用途="+(Server?"共享":"接收"));Running=true;Status=Server?"等待所选设备":"正在连接所选设备";Detail="保持两台电脑联网，连接会自动恢复。";Changed(nameof(Address));p.BeginOutputReadLine();p.BeginErrorReadLine();_=ReadChannel(id,session.Token);}
  catch(Exception e){desired=false;MessageBox.Show(e.Message,"LinkDesk");}
 }
 private async Task ReadChannel(long id,CancellationToken token) {
  try {
   await Task.Delay(1200,token);
   for(int attempt=0;attempt<4&&!token.IsCancellationRequested&&id==generation&&desired;attempt++){
    if(attempt>0){
     if(child is null||child.HasExited)break;
     await Task.Delay(500,token);
    }
    var client=new NamedPipeClientStream(".","deskflow-core",PipeDirection.InOut,PipeOptions.Asynchronous);
    try{
     await client.ConnectAsync(7000,token);
    }catch(OperationCanceledException){
     client.Dispose();throw;
    }catch(Exception ex){
     client.Dispose();
     if(attempt==3||child is null||child.HasExited||token.IsCancellationRequested){
      if(!token.IsCancellationRequested)_=Application.Current.Dispatcher.BeginInvoke(()=>Log("状态通道连接失败："+ex.Message));
      return;
     }
     continue;
    }
    if(id!=generation||token.IsCancellationRequested){client.Dispose();return;}
    pipe=client;
    try{
     using var reader=new StreamReader(client,Encoding.UTF8,false,4096,true);
     async Task Send(string s){var b=Encoding.UTF8.GetBytes(s+"\n");await client.WriteAsync(b,token);await client.FlushAsync(token);}
     await Send("hello=LinkDesk");
     while(!token.IsCancellationRequested){var line=await reader.ReadLineAsync(token);if(line is null)break;if(line.StartsWith("versionMismatch=")){await Send("hello="+line[16..]);continue;}await Application.Current.Dispatcher.InvokeAsync(()=>{if(id==generation)Handle(line);});}
     if(token.IsCancellationRequested||id!=generation||!desired||child is null||child.HasExited)return;
    }catch(OperationCanceledException){throw;}
    catch(Exception e){
     if(!token.IsCancellationRequested)_=Application.Current.Dispatcher.BeginInvoke(()=>Log("状态通道重试："+e.Message));
    }finally{
     if(ReferenceEquals(pipe,client))pipe=null;
     client.Dispose();
    }
   }
  }catch(OperationCanceledException){}
 }
 public static string OppositeLayout(string? value)=>value switch{"up"=>"down","down"=>"up","left"=>"right","right"=>"left",_=>"left"};
 private static string LayoutDisplayName(string value)=>value switch{"up"=>"上方","down"=>"下方","left"=>"左侧",_=>"右侧"};
 private string[] LayoutSyncTargets()=>new[]{SelectedDevice?.Address??"",Host}.Where(s=>!string.IsNullOrWhiteSpace(s)).Distinct(StringComparer.Ordinal).ToArray();
 private void SendLayoutSync(string serverLayout,string senderRole){
  var targets=LayoutSyncTargets();
  if(targets.Length==0)return;
  var pem=Path.Combine(tlsFolder,"deskflow.pem");
  _=Task.Run(async ()=>{
   await LayoutSyncCodec.Send(serverLayout,senderRole,pem,targets);
   await Task.Delay(150);
   if(!disposed)await LayoutSyncCodec.Send(serverLayout,senderRole,pem,LayoutSyncTargets());
  });
 }
 public void ApplyLayoutFromUser(string newLocalLayout){
  if(!LayoutSyncCodec.ValidLayout(newLocalLayout))return;
  lastLocalLayoutEditAt=DateTime.UtcNow;
  if(Layout!=newLocalLayout)Layout=newLocalLayout;
  if(Server){
   SaveAndApply();
   SendLayoutSync(newLocalLayout,"server");
  }else{
   Save();
   var desiredServer=OppositeLayout(newLocalLayout);
   SendLayoutSync(desiredServer,"client");
   Log($"已向共享端同步相对位置：另一台电脑在本机{LayoutDisplayName(newLocalLayout)}");
  }
 }
 private void HandleRemoteLayoutSync(string fingerprint,string senderRole,string serverLayout){
  if(disposed||fingerprint!=SelectedDevice?.Fingerprint||!LayoutSyncCodec.ValidLayout(serverLayout))return;
  if(Server&&senderRole=="client"){
   if(Layout!=serverLayout){
    Layout=serverLayout;
    Log($"收到已配对接收端的位置调整：另一台电脑在本机{LayoutDisplayName(serverLayout)}");
    SaveAndApply();
   }
   SendLayoutSync(serverLayout,"server");
  }else if(!Server&&senderRole=="server"){
   var localView=OppositeLayout(serverLayout);
   if(Layout!=localView){
    Layout=localView;
    Save();
    Log($"已实时同步共享端相对位置：另一台电脑在本机{LayoutDisplayName(localView)}");
   }
  }
 }
 internal void Handle(string message) {
  if(disposed||!desired)return;
  var parts=message.Split('=',2);var args=parts.Length>1?parts[1]:"";
  switch(parts[0]){
   case "pong":if(args==probeNonce)probe?.TrySetResult(true);break;
   case "connectionState":bool wasConnected=Connected;Connected=args=="Connected";if(Connected&&desired)ConnectionRecovered();if(!wasConnected&&Connected){discovery?.Refresh();if(Server)SendLayoutSync(Layout,"server");}Status=Connected?"两台电脑已连接":Server?"等待所选设备":"正在重连所选设备";Detail=Connected?"键盘和鼠标可以在两台电脑间使用。":"网络恢复后会自动重连。";break;
   case "connectedClients":if(!Server)break;bool wasServerConnected=Connected;Connected=args.Length>0;if(Connected&&desired)ConnectionRecovered();if(!wasServerConnected&&Connected)SendLayoutSync(Layout,"server");Status=Connected?"两台电脑已连接":"等待另一台电脑";Detail=Connected?"已连接："+args:"等待安全连接。";break;
   case "connectionRefused":Connected=false;refusalDetail=RefusalMessages.Describe(args);Status="连接被拒绝";Detail=refusalDetail;break;
   case "peerFingerprint":
    var observed=PeerStore.Pin(args);if(observed is null||!seen.Add(observed))break;
    if(observed!=SelectedDevice?.Fingerprint){Stop();identityRejected=true;Status="设备身份不一致";Detail="对方指纹与所选设备不同，连接已停止。请先在设备列表重新核对身份。";Log("拒绝身份不一致的连接；没有修改配对。");}break;
  }
  if(!Connected)ShowConnectionFailure();
 }
 public void Toggle()=> (Running? (Action)Stop:Start)();
 public void Stop() => StopInternal(byHotspotStandby:false);
 private void StopInternal(bool byHotspotStandby){
  stopRevision++;restartPending=false;settingsPending=false;urgentRecovery=false;ResetFailure();CancelAutomaticStart();CancelHotspotAutoStart();desired=false;recovery.StopSession();
  if(!byHotspotStandby){
   preferences.LastSessionRequested=false;
   Save();
   if(HotspotAutoEnabled&&!HotspotStandby)stoppedManuallyOnCurrentNetwork=true;
  }
  Connected=false;probe?.TrySetResult(false);
  var stopStatus=byHotspotStandby?"低占用待机中":"已停止";
  var stopDetail=byHotspotStandby?"未连接指定热点，已暂停后台发现与共享核心。":"点击启动，恢复键鼠共享。";
  var p=child;if(p is null||p.HasExited){Running=false;UpdateDisplay(stopStatus,stopDetail);return;}
  Log((byHotspotStandby?"热点待机请求停止核心：pid=":"用户请求停止核心：pid=")+p.Id);SendStop();
  _=Task.Delay(5000).ContinueWith(_=>{try{if(!p.HasExited){LogOnDispatcher("停止超时，终止本应用持有的核心：pid="+p.Id);p.Kill();}}catch{}Application.Current.Dispatcher.BeginInvoke(()=>{if(child==p&&!desired){Running=false;if(!identityRejected)UpdateDisplay(stopStatus,stopDetail);}});});
  UpdateDisplay(byHotspotStandby?"正在进入低占用待机":"正在停止",byHotspotStandby?"正在关闭连接核心与后台发现。":"正在结束共享连接。");
 }
 public void RefreshHotspotSnapshot(){
  if(hotspotMonitor is not null)hotspotMonitor.RefreshNow();
  else ApplyNetworkSnapshot(HotspotMonitor.CaptureSnapshot());
 }
 public void ApplyNetworkSnapshot(NetworkSnapshot snapshot){
  if(disposed)return;
  var oldKey=lastNetworkIdentityKey;
  var newKey=snapshot.NetworkIdentityKey;
  currentNetwork=snapshot;
  Changed(nameof(CurrentNetworkSummary));
  Changed(nameof(Address));
  if(!string.IsNullOrEmpty(oldKey)&&oldKey!=newKey){
   if(HotspotTemporaryOverride){
    HotspotTemporaryOverride=false;
    Log("网络切换，已自动清除“临时开启”，恢复热点自动策略。");
   }
   stoppedManuallyOnCurrentNetwork=false;
  }
  lastNetworkIdentityKey=newKey;
  EvaluateHotspotState(oldKey!=newKey?"网络切换":"网络状态刷新");
  if(!HotspotStandby&&desired&&!string.IsNullOrEmpty(oldKey)&&oldKey!=newKey){
   RequestRecovery("网络切换");
  }
 }
 public void AddCurrentHotspotRule(){
  if(hotspotMonitor is not null){
   var latest=HotspotMonitor.CaptureSnapshot();
   if(latest.HasUsableNetwork){currentNetwork=latest;Changed(nameof(CurrentNetworkSummary));}
  }
  var candidate=HotspotPolicy.MakeRule(currentNetwork);
  if(candidate is null){
   MessageBox.Show("当前尚未检测到开启的移动热点或可用局域网。请先开启本机移动热点或连上目标网络后再点击添加。","LinkDesk");
   return;
  }
  if(HotspotPolicy.IsDuplicateRule(candidate,HotspotRules)){
   MessageBox.Show($"该热点或网络已在规则列表中（{candidate.Label}）。","LinkDesk");
   return;
  }
  preferences.HotspotRules.Add(candidate);
  HotspotRules.Add(candidate);
  Save();
  Log("已添加热点规则："+candidate.Label);
  EvaluateHotspotState("新增热点规则");
 }
 public void RemoveHotspotRule(string id){
  preferences.HotspotRules.RemoveAll(r=>r.Id==id);
  for(int i=HotspotRules.Count-1;i>=0;i--){if(HotspotRules[i].Id==id)HotspotRules.RemoveAt(i);}
  Save();
  EvaluateHotspotState("移除热点规则");
 }
 public void ToggleHotspotRuleLooseMatch(string id){
  var rule=preferences.HotspotRules.FirstOrDefault(r=>r.Id==id);
  if(rule is null||rule.IsLocalHotspot)return;
  rule.MatchBySubnetOnly=!rule.MatchBySubnetOnly;
  int idx=-1;
  for(int i=0;i<HotspotRules.Count;i++){if(HotspotRules[i].Id==id){idx=i;break;}}
  if(idx>=0){HotspotRules.RemoveAt(idx);HotspotRules.Insert(idx,rule);}
  Save();
  Log($"已切换热点规则匹配模式：{rule.Label} → {(rule.MatchBySubnetOnly?"宽松(忽略 MAC)":"严格(校验 MAC)")}");
  EvaluateHotspotState("切换热点匹配方式");
 }
 public void EnableHotspotTemporaryOverride(){
  HotspotTemporaryOverride=true;
  stoppedManuallyOnCurrentNetwork=false;
  Log("用户已临时开启共享（下次切换网络后自动恢复热点策略）。");
  EvaluateHotspotState("临时开启");
  if(!Running&&!desired&&SelectedDevice is not null)StartInternal(automaticByHotspot:false);
 }
 private void EvaluateHotspotState(string reason){
  if(!initialized||disposed)return;
  var eval=HotspotPolicy.Evaluate(HotspotAutoEnabled,preferences.HotspotRules,HotspotTemporaryOverride,currentNetwork);
  HotspotStatusText=eval.Reason;
  switch(eval.Kind){
   case HotspotEvaluationKind.Disabled:
    if(HotspotStandby){
     HotspotStandby=false;
     if(!Running&&!desired)UpdateDisplay("准备连接","选择已配对设备后启动连接。");
     ConfigureDiscovery();
    }
    break;
   case HotspotEvaluationKind.OverrideActive:
    bool wasStandbyOverride=HotspotStandby;
    HotspotStandby=false;
    if(wasStandbyOverride){ConfigureDiscovery();discovery?.Refresh();}
    break;
   case HotspotEvaluationKind.Standby:
    CancelHotspotAutoStart();
    if(!HotspotStandby){
     HotspotStandby=true;
     Log("进入低占用待机："+eval.Reason);
    }
    ConfigureDiscovery();
    if(Running||desired)StopInternal(byHotspotStandby:true);
    else if(!identityRejected)UpdateDisplay("低占用待机中",eval.Reason);
    break;
   case HotspotEvaluationKind.Matched:
    bool wasStandby=HotspotStandby;
    HotspotStandby=false;
    if(wasStandby){
     Log($"检测到目标热点（{eval.MatchedRule?.Label}），退出低占用待机（{reason}）。");
     ConfigureDiscovery();
     discovery?.Refresh();
    }
    if(!Running&&!desired&&!restarting&&!stoppedManuallyOnCurrentNetwork&&SelectedDevice is not null&&DesktopReady){
     ScheduleHotspotAutoStart();
    }
    break;
  }
 }
 private async void ScheduleHotspotAutoStart(){
  CancelHotspotAutoStart();
  var cts=new CancellationTokenSource();
  hotspotAutoStartCts=cts;
  try{
   await Task.Delay(hotspotAutoStartDelay,cts.Token);
   if(disposed||cts.IsCancellationRequested||!HotspotAutoEnabled||HotspotStandby||stoppedManuallyOnCurrentNetwork||Running||desired||restarting||SelectedDevice is null||!DesktopReady)return;
   StartInternal(automaticByHotspot:true);
  }catch(OperationCanceledException){}
  catch(Exception e){Log("热点自动启动失败："+e.Message);}
 }
 private void LogOnDispatcher(string line)=>Application.Current.Dispatcher.BeginInvoke(()=>Log(line));
 private void SendStop(){try{if(pipe?.IsConnected==true){var bytes=Encoding.UTF8.GetBytes("stop\n");pipe.Write(bytes);pipe.Flush();}}catch{}}
 public void Dispose(){if(disposed)return;CancelAutomaticStart();CancelHotspotAutoStart();CancelInputApply();disposed=true;ResetFailure();desired=false;recovery.StopSession();generation++;discoveryGeneration++;hotspotMonitor?.Dispose();discovery?.Dispose();announcement?.Dispose();if(observeSystemEvents){NetworkChange.NetworkAddressChanged-=NetworkChanged;SystemEvents.PowerModeChanged-=PowerChanged;SystemEvents.SessionSwitch-=SessionChanged;}probe?.TrySetResult(false);SendStop();try{if(child is not null&&!child.HasExited&&!child.WaitForExit(5000))child.Kill();}catch{}session?.Cancel();pipe?.Dispose();child?.Dispose();}
}

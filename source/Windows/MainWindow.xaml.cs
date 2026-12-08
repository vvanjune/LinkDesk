using System;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Forms=System.Windows.Forms;
namespace LinkDesk;
public partial class MainWindow : Window {
 public LinkModel Model {get;}=new();
 private readonly Forms.NotifyIcon tray;
 private readonly System.Drawing.Icon trayIcon;
 private bool quitting;
 private bool draggingPeer;
 private Point dragStartMouse;
 private Point dragStartCard;
 private string? hoverLayout;
 private static readonly Brush AccentBrush = (Brush)new BrushConverter().ConvertFromString("#4C52D4")!;
 private static readonly Brush AccentSoftBrush = (Brush)new BrushConverter().ConvertFromString("#1A4C52D4")!;
 private static readonly Brush SlotBorderBrush = (Brush)new BrushConverter().ConvertFromString("#C8CAD4")!;
 private static readonly Brush SlotBgBrush = (Brush)new BrushConverter().ConvertFromString("#80FFFFFF")!;
 private static readonly Brush CardBorderBrush = (Brush)new BrushConverter().ConvertFromString("#D9DBE3")!;
 private static readonly Brush MutedTextBrush = (Brush)new BrushConverter().ConvertFromString("#7C8090")!;
 public MainWindow(){
  InitializeComponent();
  DataContext=Model;
  Model.PropertyChanged+=Model_PropertyChanged;
  Loaded+=(_,_)=>UpdateArrangementCanvas();
  PeerCard.LostMouseCapture+=PeerCard_LostMouseCapture;
  using(var iconStream=Application.GetResourceStream(new Uri("pack://application:,,,/Assets/LinkDesk.ico")).Stream){using var source=new System.Drawing.Icon(iconStream);trayIcon=(System.Drawing.Icon)source.Clone();}
  tray=new Forms.NotifyIcon{Icon=trayIcon,Text="LinkDesk",Visible=true};
  var menu=new Forms.ContextMenuStrip();
  var statusItem=new Forms.ToolStripMenuItem("状态：准备连接"){Enabled=false};
  var toggleItem=new Forms.ToolStripMenuItem("启动共享",null,(_,_)=>Dispatcher.Invoke(()=>{if(!Model.Running&&Model.SelectedDevice is null){Show();Activate();Page("devices");return;}Model.Toggle();}));
  var overrideItem=new Forms.ToolStripMenuItem("临时开启共享",null,(_,_)=>Dispatcher.Invoke(()=>Model.EnableHotspotTemporaryOverride()));
  menu.Items.Add(statusItem);menu.Items.Add(new Forms.ToolStripSeparator());
  menu.Items.Add("打开 LinkDesk",null,(_,_)=>Dispatcher.Invoke(()=>{Show();Activate();}));
  menu.Items.Add(toggleItem);menu.Items.Add(overrideItem);menu.Items.Add(new Forms.ToolStripSeparator());
  menu.Items.Add("退出并停止共享",null,(_,_)=>Dispatcher.Invoke(()=>{quitting=true;Close();}));
  menu.Opening+=(_,_)=>{var state=Model.HotspotStandby?"低占用待机中":Model.Status;statusItem.Text="状态："+state;toggleItem.Text=Model.Running?"停止共享":"启动共享";toggleItem.Enabled=Model.Running||Model.SelectedDevice is not null;overrideItem.Visible=Model.HotspotStandby;overrideItem.Enabled=Model.SelectedDevice is not null;};
  tray.ContextMenuStrip=menu;tray.DoubleClick+=(_,_)=>Dispatcher.Invoke(()=>{Show();Activate();});Closing+=OnClosing;
 }
 private void Model_PropertyChanged(object? sender,PropertyChangedEventArgs e){
  if(e.PropertyName is nameof(LinkModel.Layout) or nameof(LinkModel.Server) or nameof(LinkModel.Running) or nameof(LinkModel.SelectedDevice) or nameof(LinkModel.LocalName) or nameof(LinkModel.CanArrangeLayout)){
   Dispatcher.BeginInvoke(UpdateArrangementCanvas);
  }
 }
 private void OnClosing(object? sender,CancelEventArgs e){if(!quitting&&Model.KeepBackground){e.Cancel=true;Hide();return;}tray.Visible=false;tray.Dispose();trayIcon.Dispose();Model.Dispose();Application.Current.Shutdown();}
 private void Page(string name){ConnectionPage.Visibility=name=="connection"?Visibility.Visible:Visibility.Collapsed;DevicesPage.Visibility=name=="devices"?Visibility.Visible:Visibility.Collapsed;SettingsPage.Visibility=name=="settings"?Visibility.Visible:Visibility.Collapsed;InputPage.Visibility=name=="input"?Visibility.Visible:Visibility.Collapsed;LogsPage.Visibility=name=="logs"?Visibility.Visible:Visibility.Collapsed;PageTitle.Text=name=="connection"?"让工作自然流动":name=="devices"?"配对与选择设备":name=="settings"?"按你的习惯运行":name=="input"?"熟悉的按键，顺手的滚动":"连接日志";PageSubtitle.Text=name=="connection"?"把注意力留给工作，让键鼠跟随你。":name=="devices"?"连接所选电脑，身份由完整指纹确认。":name=="settings"?"设置一次，以后轻松连接。":name=="input"?"按键映射与滚动设置，在这里一起调整。":"这里记录真实的连接与错误信息。";}
 private void ShowConnection(object s,RoutedEventArgs e)=>Page("connection");
 private void ShowDevices(object s,RoutedEventArgs e)=>Page("devices");
 private void ShowSettings(object s,RoutedEventArgs e)=>Page("settings");
 private void RefreshDevices(object s,RoutedEventArgs e)=>Model.RefreshDiscovery();
 private void ChooseDevice(object s,RoutedEventArgs e){if(s is System.Windows.Controls.Button {Tag:string id})Model.SelectDevice(id);}
 private void AddManualDevice(object s,RoutedEventArgs e)=>Model.AddManualDevice();
 private void ForgetDevice(object s,RoutedEventArgs e){if(s is System.Windows.Controls.Button {Tag:string id}&&MessageBox.Show("忘记后将撤销配对；再次连接需要重新核对完整指纹。","忘记设备？",MessageBoxButton.YesNo,MessageBoxImage.Question)==MessageBoxResult.Yes)Model.ForgetDevice(id);}
 private void RenameDevice(object s,RoutedEventArgs e){
  if(s is not System.Windows.Controls.Button {Tag:string id})return;
  var peer=Model.Devices.FirstOrDefault(d=>d.Id==id);if(peer is null)return;
  var dialog=new Window{Owner=this,Title="设备备注名称",Width=440,Height=220,ResizeMode=ResizeMode.NoResize,WindowStartupLocation=WindowStartupLocation.CenterOwner,Background=System.Windows.Media.Brushes.White};
  var stack=new System.Windows.Controls.StackPanel{Margin=new Thickness(24)};
  var box=new System.Windows.Controls.TextBox{Text=peer.Label,Margin=new Thickness(0,12,0,14),Padding=new Thickness(10)};
  stack.Children.Add(new System.Windows.Controls.TextBlock{Text="只改变本机列表中的备注，指纹保持不变。",TextWrapping=TextWrapping.Wrap});stack.Children.Add(box);
  var save=new System.Windows.Controls.Button{Content="保存",Padding=new Thickness(20,8,20,8),HorizontalAlignment=HorizontalAlignment.Right};save.Click+=(_,_)=>{Model.RenameDevice(id,box.Text);dialog.Close();};stack.Children.Add(save);dialog.Content=stack;dialog.ShowDialog();
 }
 private void UpdateDeviceAddress(object s,RoutedEventArgs e){
  if(s is not System.Windows.Controls.Button {Tag:string id})return;
  if(Model.SelectedDevice?.Id!=id){MessageBox.Show("请先选择这台已配对设备，再更新地址。","LinkDesk");return;}
  var dialog=new Window{Owner=this,Title="更新设备地址",Width=460,SizeToContent=SizeToContent.Height,ResizeMode=ResizeMode.NoResize,WindowStartupLocation=WindowStartupLocation.CenterOwner};
  var stack=new System.Windows.Controls.StackPanel{Margin=new Thickness(24)};
  stack.Children.Add(new System.Windows.Controls.TextBlock{Text="填写对方连接页显示的 IP 地址或主机名。配对身份不变，连接时仍会核对原有指纹；自动发现仍可更新地址。",TextWrapping=TextWrapping.Wrap});
  var box=new System.Windows.Controls.TextBox{Text=Model.Host,Margin=new Thickness(0,16,0,16),Padding=new Thickness(10)};stack.Children.Add(box);
  var save=new System.Windows.Controls.Button{Content="保存地址",HorizontalAlignment=HorizontalAlignment.Right,Padding=new Thickness(20,8,20,8)};
  save.Click+=(_,_)=>{try{Model.UpdateSelectedAddress(id,box.Text);dialog.Close();}catch(Exception error){MessageBox.Show(dialog,error.Message,"地址未更新");}};
  stack.Children.Add(save);dialog.Content=stack;dialog.ShowDialog();
 }
 private void ShowLogs(object s,RoutedEventArgs e)=>Page("logs");
 private void ShowInput(object s,RoutedEventArgs e)=>Page("input");
 private void MacMapping(object s,RoutedEventArgs e)=>Model.MappingPreset(true);
 private void OriginalMapping(object s,RoutedEventArgs e)=>Model.MappingPreset(false);
 private void ResetScrolling(object s,RoutedEventArgs e)=>Model.ResetScrolling();
 private void SaveInput(object s,RoutedEventArgs e){try{_=InputConfiguration.Mapping(Model.MapSuper,Model.MapControl,Model.MapOption,Model.MapShift);_=InputConfiguration.Scrolling(Model.InvertVertical,Model.InvertHorizontal,Model.VerticalSpeed,Model.HorizontalSpeed);_=InputConfiguration.SwitchDelay(int.Parse(Model.SwitchDelayChoice));bool wasRunning=Model.Running;Model.SaveAndApply();MessageBox.Show(wasRunning?"已保存，正在重新加载共享连接。":"已保存，下次启动共享时生效。","LinkDesk");}catch(Exception error){MessageBox.Show(error.Message,"LinkDesk");}}
 private void ToggleConnection(object s,RoutedEventArgs e){if(!Model.Running&&Model.SelectedDevice is null){Page("devices");return;}Model.Toggle();}
 private void ConnectionOptionChanged(object s,System.Windows.Controls.SelectionChangedEventArgs e){if(IsLoaded)Dispatcher.BeginInvoke(()=>Model.SaveAndApply());}
 private void SaveSettings(object s,RoutedEventArgs e){bool wasRunning=Model.Running;Model.SaveAndApply();Model.PropertyChangedForAddress();MessageBox.Show(wasRunning?"已保存，正在重新加载共享连接。":"已保存，下次启动连接时生效。","LinkDesk");}
 private void CopyLogs(object s,RoutedEventArgs e)=>Clipboard.SetText(string.Join(Environment.NewLine,Model.Logs));
 private void AddCurrentHotspot(object s,RoutedEventArgs e)=>Model.AddCurrentHotspotRule();
 private void RefreshHotspot(object s,RoutedEventArgs e)=>Model.RefreshHotspotSnapshot();
 private void RemoveHotspotRule(object s,RoutedEventArgs e){if(s is System.Windows.Controls.Button {Tag:string id})Model.RemoveHotspotRule(id);}
 private void ToggleHotspotMatchMode(object s,RoutedEventArgs e){if(s is System.Windows.Controls.Button {Tag:string id})Model.ToggleHotspotRuleLooseMatch(id);}
 private void EnableHotspotTemporaryOverride(object s,RoutedEventArgs e)=>Model.EnableHotspotTemporaryOverride();
 private void LayoutCanvas_SizeChanged(object s,SizeChangedEventArgs e)=>UpdateArrangementCanvas();
 private static string NormalizeLayout(string? value)=>value is "up" or "down" or "left" or "right"?value:"right";
 private static string LayoutLabel(string layout)=>layout switch{"up"=>"上方","down"=>"下方","left"=>"左侧",_=>"右侧"};
 private Point SlotCenter(string layout,double width,double height){
  double cx=width/2,cy=height/2;
  double dx=Math.Min(Math.Max(198,width*0.31),Math.Max(190,width/2-96));
  double dy=90;
  return layout switch{"up"=>new Point(cx,cy-dy),"down"=>new Point(cx,cy+dy),"left"=>new Point(cx-dx,cy),_=>new Point(cx+dx,cy)};
 }
 private string NearestLayout(Point p,double width,double height){
  double vx=p.X-width/2,vy=p.Y-height/2;
  if(Math.Abs(vx)>=Math.Abs(vy))return vx>=0?"right":"left";
  return vy>=0?"down":"up";
 }
 private void UpdateArrangementCanvas(){
  if(LayoutCanvas is null)return;
  double w=LayoutCanvas.ActualWidth>0?LayoutCanvas.ActualWidth:680;
  double h=LayoutCanvas.ActualHeight>0?LayoutCanvas.ActualHeight:270;
  string active=NormalizeLayout(Model.Layout);
  var center=new Point(w/2,h/2);
  Canvas.SetLeft(LocalCard,center.X-LocalCard.Width/2);
  Canvas.SetTop(LocalCard,center.Y-LocalCard.Height/2);
  var slots=new (string dir,Border box,TextBlock label)[]{("up",SlotUp,SlotUpLabel),("down",SlotDown,SlotDownLabel),("left",SlotLeft,SlotLeftLabel),("right",SlotRight,SlotRightLabel)};
  foreach(var (dir,box,label) in slots){
   var pos=SlotCenter(dir,w,h);
   Canvas.SetLeft(box,pos.X-box.Width/2);
   Canvas.SetTop(box,pos.Y-box.Height/2);
   box.Visibility=(dir!=active||draggingPeer)?Visibility.Visible:Visibility.Collapsed;
   bool highlighted=hoverLayout==dir&&dir!=active;
   box.BorderBrush=highlighted?AccentBrush:SlotBorderBrush;
   box.BorderThickness=new Thickness(highlighted?2:1.2);
   box.Background=highlighted?AccentSoftBrush:SlotBgBrush;
    box.Cursor=Model.CanArrangeLayout?Cursors.Hand:Cursors.Arrow;
    label.Text=Model.CanArrangeLayout?"放到"+LayoutLabel(dir):LayoutLabel(dir);
    label.Foreground=highlighted?AccentBrush:MutedTextBrush;
   }
   Point peerCenter;
   if(draggingPeer){
    peerCenter=new Point(Canvas.GetLeft(PeerCard)+PeerCard.Width/2,Canvas.GetTop(PeerCard)+PeerCard.Height/2);
   }else{
    peerCenter=SlotCenter(active,w,h);
    Canvas.SetLeft(PeerCard,peerCenter.X-PeerCard.Width/2);
    Canvas.SetTop(PeerCard,peerCenter.Y-PeerCard.Height/2);
   }
   PeerCard.Cursor=Model.CanArrangeLayout?Cursors.SizeAll:Cursors.Arrow;
   PeerCard.BorderBrush=draggingPeer?AccentBrush:CardBorderBrush;
   PeerCard.BorderThickness=new Thickness(draggingPeer?2:1.5);
   string effective=hoverLayout??active;
   LayoutArrowText.Text=(effective is "up" or "down")?"⇅":"⇄";
   Canvas.SetLeft(LayoutArrowBadge,(center.X+peerCenter.X)/2-LayoutArrowBadge.Width/2);
   Canvas.SetTop(LayoutArrowBadge,(center.Y+peerCenter.Y)/2-LayoutArrowBadge.Height/2);
   LayoutCanvasHint.Text=!Model.CanArrangeLayout
    ?"请先到“配对设备”选择另一台电脑，即可拖动调整相对位置。"
    :(Model.Server
     ?"按住另一台电脑拖动到本机的上、下、左、右即可调整相对位置（开启共享中也可直接拖动），两端自动同步并应用。"
     :"按住另一台电脑拖动即可同步调整相对位置（开启共享中也可直接拖动，需共享端在线以实时生效）。");
  }
  private void Slot_MouseLeftButtonUp(object s,MouseButtonEventArgs e){
   if(!Model.CanArrangeLayout||s is not Border {Tag:string dir})return;
   Model.ApplyLayoutFromUser(dir);
   UpdateArrangementCanvas();
  }
  private void PeerCard_MouseLeftButtonDown(object s,MouseButtonEventArgs e){
   if(!Model.CanArrangeLayout)return;
   draggingPeer=true;
   dragStartMouse=e.GetPosition(LayoutCanvas);
   dragStartCard=new Point(Canvas.GetLeft(PeerCard),Canvas.GetTop(PeerCard));
   PeerCard.CaptureMouse();
   UpdateArrangementCanvas();
  }
  private void PeerCard_MouseMove(object s,MouseEventArgs e){
   if(!draggingPeer)return;
   var pos=e.GetPosition(LayoutCanvas);
   double left=dragStartCard.X+(pos.X-dragStartMouse.X);
   double top=dragStartCard.Y+(pos.Y-dragStartMouse.Y);
   Canvas.SetLeft(PeerCard,left);
   Canvas.SetTop(PeerCard,top);
   double w=LayoutCanvas.ActualWidth>0?LayoutCanvas.ActualWidth:680;
   double h=LayoutCanvas.ActualHeight>0?LayoutCanvas.ActualHeight:270;
   hoverLayout=NearestLayout(new Point(left+PeerCard.Width/2,top+PeerCard.Height/2),w,h);
   UpdateArrangementCanvas();
  }
  private void PeerCard_MouseLeftButtonUp(object s,MouseButtonEventArgs e){
   if(!draggingPeer)return;
   draggingPeer=false;
   PeerCard.ReleaseMouseCapture();
   double w=LayoutCanvas.ActualWidth>0?LayoutCanvas.ActualWidth:680;
   double h=LayoutCanvas.ActualHeight>0?LayoutCanvas.ActualHeight:270;
   var center=new Point(Canvas.GetLeft(PeerCard)+PeerCard.Width/2,Canvas.GetTop(PeerCard)+PeerCard.Height/2);
   string next=NearestLayout(center,w,h);
   hoverLayout=null;
   Model.ApplyLayoutFromUser(next);
   UpdateArrangementCanvas();
  }
  private void PeerCard_LostMouseCapture(object s,MouseEventArgs e){
   if(!draggingPeer)return;
   draggingPeer=false;
   hoverLayout=null;
   UpdateArrangementCanvas();
  }
}

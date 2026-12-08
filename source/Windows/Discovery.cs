using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace LinkDesk;
public sealed class DiscoveryOffer {
 public string magic {get;set;}="";
 public int version {get;set;}
 public string nonce {get;set;}="";
 public string name {get;set;}="";
 public string address {get;set;}="";
 public int port {get;set;}
 public string platform {get;set;}="unknown";
 public string role {get;set;}="server";
 public string? layout {get;set;}
 public string certificate {get;set;}="";
 public string signature {get;set;}="";
}
public sealed class LayoutSyncPacket {
 public string magic {get;set;}="linkdesk-layout";
 public int version {get;set;}=1;
 public string nonce {get;set;}="";
 public long timestamp {get;set;}
 public string senderRole {get;set;}="server";
 public string layout {get;set;}="right";
 public string certificate {get;set;}="";
 public string signature {get;set;}="";
}
public static class LayoutSyncCodec {
 public static byte[] Message(string nonce,long timestamp,string senderRole,string layout)=>Encoding.UTF8.GetBytes($"LinkDeskLayout/1\n{nonce}\n{timestamp}\n{senderRole}\n{layout}\n");
 public static bool ValidLayout(string? value)=>value is "up" or "down" or "left" or "right";
 public static (string Fingerprint,string SenderRole,string Layout,string Nonce)? Authenticate(LayoutSyncPacket packet,long? nowUnix=null) {
  try {
   long now=nowUnix??DateTimeOffset.UtcNow.ToUnixTimeSeconds();
   if(packet.magic!="linkdesk-layout"||packet.version!=1||
      !System.Text.RegularExpressions.Regex.IsMatch(packet.nonce,"^[a-f0-9]{64}$")||
      Math.Abs(now-packet.timestamp)>120||
      packet.senderRole is not ("server" or "client")||
      !ValidLayout(packet.layout)||
      packet.certificate.Length>6000||packet.signature.Length>1500)return null;
   var raw=Convert.FromBase64String(packet.certificate);if(raw.Length>4096)return null;
   using var cert=X509CertificateLoader.LoadCertificate(raw);
   var signature=Convert.FromBase64String(packet.signature);var message=Message(packet.nonce,packet.timestamp,packet.senderRole,packet.layout);
   using var rsa=cert.GetRSAPublicKey();using var ec=cert.GetECDsaPublicKey();
   bool valid=rsa is not null?rsa.VerifyData(message,signature,HashAlgorithmName.SHA256,RSASignaturePadding.Pkcs1):
    ec is not null&&ec.VerifyData(message,signature,HashAlgorithmName.SHA256,DSASignatureFormat.Rfc3279DerSequence);
   if(!valid)return null;
   return (Convert.ToHexString(SHA256.HashData(raw)).ToLowerInvariant(),packet.senderRole,packet.layout,packet.nonce);
  }catch{return null;}
 }
 public static async Task Send(string layout,string senderRole,string pemPath,IEnumerable<string> targets,int port=24801) {
  if(!ValidLayout(layout)||senderRole is not ("server" or "client"))return;
  var endpoints=targets.Where(t=>!string.IsNullOrWhiteSpace(t)).Select(t=>IPAddress.TryParse(t.Trim(),out var ip)&&ip.AddressFamily==AddressFamily.InterNetwork?new IPEndPoint(ip,port):null).Where(ep=>ep is not null).Cast<IPEndPoint>().Distinct().ToArray();
  if(endpoints.Length==0)return;
  try {
   using var id=X509Certificate2.CreateFromPemFile(pemPath,pemPath);
   using var rsa=id.GetRSAPrivateKey();using var ec=id.GetECDsaPrivateKey();
   if(rsa is null&&ec is null)return;
   var nonce=Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();
   long ts=DateTimeOffset.UtcNow.ToUnixTimeSeconds();
   var msg=Message(nonce,ts,senderRole,layout);
   var sig=rsa is not null?rsa.SignData(msg,HashAlgorithmName.SHA256,RSASignaturePadding.Pkcs1):ec!.SignData(msg,HashAlgorithmName.SHA256,DSASignatureFormat.Rfc3279DerSequence);
   var packet=new LayoutSyncPacket{nonce=nonce,timestamp=ts,senderRole=senderRole,layout=layout,certificate=Convert.ToBase64String(id.RawData),signature=Convert.ToBase64String(sig)};
   var bytes=JsonSerializer.SerializeToUtf8Bytes(packet);
   if(bytes.Length>8192)return;
   using var udp=new UdpClient(AddressFamily.InterNetwork);
   foreach(var ep in endpoints){try{await udp.SendAsync(bytes,ep);}catch{}}
  }catch{}
 }
}
public static class DiscoveryVerifier {
 public static byte[] Message(DiscoveryOffer offer)=>Encoding.UTF8.GetBytes(offer.version==1?
  $"LinkDesk/1\n{offer.nonce}\n{offer.name}\n{offer.address}\n24800\n":
  $"LinkDesk/2\n{offer.nonce}\n{offer.name}\n{offer.address}\n24800\n{offer.platform}\n{offer.role}\n");
 public static PairedDevice? Authenticate(DiscoveryOffer offer,string nonce,IPAddress source) {
  try {
   if(offer.magic!="linkdesk-offer"||offer.version is not (1 or 2)||offer.nonce!=nonce||offer.port!=24800||
      !System.Text.RegularExpressions.Regex.IsMatch(offer.name,"^[A-Za-z0-9][A-Za-z0-9_.-]{0,254}$")||
      !IPAddress.TryParse(offer.address,out var address)||address.AddressFamily!=AddressFamily.InterNetwork||!address.Equals(source)||
      offer.certificate.Length>6000||offer.signature.Length>1500)return null;
   if(offer.version==2&&(offer.platform is not ("macOS" or "Windows")||offer.role is not ("server" or "client")||
      !System.Text.RegularExpressions.Regex.IsMatch(nonce,"^[a-f0-9]{64}$")))return null;
   var raw=Convert.FromBase64String(offer.certificate);if(raw.Length>4096)return null;
   using var cert=X509CertificateLoader.LoadCertificate(raw);
   var signature=Convert.FromBase64String(offer.signature);var message=Message(offer);
   using var rsa=cert.GetRSAPublicKey();using var ec=cert.GetECDsaPublicKey();
   bool valid=rsa is not null?rsa.VerifyData(message,signature,HashAlgorithmName.SHA256,RSASignaturePadding.Pkcs1):
    ec is not null&&ec.VerifyData(message,signature,HashAlgorithmName.SHA256,DSASignatureFormat.Rfc3279DerSequence);
   if(!valid)return null;
   return new PairedDevice{Fingerprint=Convert.ToHexString(SHA256.HashData(raw)).ToLowerInvariant(),Name=offer.name,Address=offer.address,
    Platform=offer.version==2?offer.platform:"unknown",Role=offer.version==2?offer.role:"server",PeerLayout=LayoutSyncCodec.ValidLayout(offer.layout)?offer.layout:null,LastSeen=DateTimeOffset.UtcNow.ToUnixTimeSeconds()};
  }catch{return null;}
 }
 // Version 1 compatibility checks require exactly one selected pin; multi-pin inputs are rejected.
 // Applications use v2 Authenticate plus explicit per-device pairing and selection.
 public static bool Verify(DiscoveryOffer offer,string nonce,string peer,IPAddress source,IEnumerable<string> trusted) {
  var device=Authenticate(offer,nonce,source);
  var selected=trusted.Select(PeerStore.Pin).Where(p=>p is not null).Distinct().ToArray();
  return selected.Length==1&&device is not null&&device.Name==peer&&selected[0]==device.Fingerprint;
 }
}
public sealed class DiscoveryResponder : IDisposable {
 private readonly CancellationTokenSource cancellation=new();
 private readonly UdpClient udp;
 private readonly X509Certificate2 identity;
 private readonly Func<string?> layoutProvider;
 private readonly Action<string,string,string>? onLayoutSync;
 public DiscoveryResponder(string name,string role,string pem,int port=24801,Func<string?>? layoutProvider=null,Action<string,string,string>? onLayoutSync=null) {
  this.layoutProvider=layoutProvider??(()=>null);
  this.onLayoutSync=onLayoutSync;
  identity=X509Certificate2.CreateFromPemFile(pem,pem);
  try {
   udp=new UdpClient(AddressFamily.InterNetwork);
   udp.ExclusiveAddressUse=false;
   udp.Client.SetSocketOption(SocketOptionLevel.Socket,SocketOptionName.ReuseAddress,true);
   udp.Client.Bind(new IPEndPoint(IPAddress.Any,port));
  } catch {
   identity.Dispose();
   throw;
  }
  _=Serve(name,role,cancellation.Token);
 }
 private async Task Serve(string name,string role,CancellationToken token) {
  try {
   using var rsa=identity.GetRSAPrivateKey();using var ec=identity.GetECDsaPrivateKey();
   var recent=new Dictionary<IPAddress,DateTime>();var last=DateTime.MinValue;
   var seenLayoutNonces=new HashSet<string>(StringComparer.Ordinal);
   while(!token.IsCancellationRequested) {
    try {
     var packet=await udp.ReceiveAsync(token);if(packet.Buffer.Length>8192)continue;
     using var document=JsonDocument.Parse(packet.Buffer);var query=document.RootElement;
     var magicStr=query.TryGetProperty("magic",out var magic)?magic.GetString():null;
     if(magicStr=="linkdesk-layout") {
      var layoutPacket=JsonSerializer.Deserialize<LayoutSyncPacket>(packet.Buffer);
      if(layoutPacket is not null&&LayoutSyncCodec.Authenticate(layoutPacket) is {} parsed&&seenLayoutNonces.Add(parsed.Nonce)) {
       if(seenLayoutNonces.Count>512)seenLayoutNonces.Clear();
       onLayoutSync?.Invoke(parsed.Fingerprint,parsed.SenderRole,parsed.Layout);
      }
      continue;
     }
     if(packet.Buffer.Length>1024||magicStr!="linkdesk-discover"||!query.TryGetProperty("version",out var version)||version.GetInt32()!=2||
        !query.TryGetProperty("nonce",out var challenge))continue;
     var nonce=challenge.GetString()??"";if(!System.Text.RegularExpressions.Regex.IsMatch(nonce,"^[a-f0-9]{64}$"))continue;
     var now=DateTime.UtcNow;var source=packet.RemoteEndPoint.Address;
     if((now-last).TotalMilliseconds<125||recent.TryGetValue(source,out var before)&&(now-before).TotalSeconds<1)continue;
     if(recent.Count>256)recent.Clear();recent[source]=now;last=now;
     using var route=new Socket(AddressFamily.InterNetwork,SocketType.Dgram,ProtocolType.Udp);route.Connect(packet.RemoteEndPoint);
     var address=((IPEndPoint)route.LocalEndPoint!).Address.ToString();
     var offer=new DiscoveryOffer{magic="linkdesk-offer",version=2,nonce=nonce,name=name,address=address,port=24800,platform="Windows",role=role,layout=role=="server"?layoutProvider():null,certificate=Convert.ToBase64String(identity.RawData)};
     var data=DiscoveryVerifier.Message(offer);
     var signature=rsa is not null?rsa.SignData(data,HashAlgorithmName.SHA256,RSASignaturePadding.Pkcs1):ec!.SignData(data,HashAlgorithmName.SHA256,DSASignatureFormat.Rfc3279DerSequence);
     offer.signature=Convert.ToBase64String(signature);
     await udp.SendAsync(JsonSerializer.SerializeToUtf8Bytes(offer),packet.RemoteEndPoint,token);
    }catch(OperationCanceledException){break;}catch(ObjectDisposedException){break;}catch(Exception){if(token.IsCancellationRequested)break;}
   }
  } finally {
   try { identity.Dispose(); } catch { }
  }
 }
 public void Dispose(){cancellation.Cancel();try{udp.Dispose();}catch{}}
}
public sealed class DiscoveryClient : IDisposable {
 private readonly CancellationTokenSource cancellation=new();
 private readonly SemaphoreSlim wakeup=new(0,1);
 private readonly Func<IEnumerable<string>> extraTargets;
 private readonly Func<TimeSpan> intervalProvider;
 public void Refresh(){try{if(wakeup.CurrentCount==0)wakeup.Release();}catch(ObjectDisposedException){}}
 public DiscoveryClient(string ownPin,Func<string> lastAddress,Action<PairedDevice> found,Action<string> status,Func<IEnumerable<string>>? extraTargets=null,Func<TimeSpan>? intervalProvider=null) {
  this.extraTargets=extraTargets??(()=>Array.Empty<string>());
  this.intervalProvider=intervalProvider??(()=>TimeSpan.FromSeconds(5));
  _=Run(ownPin,lastAddress,found,status,cancellation.Token);
 }
 public static async Task<List<PairedDevice>> Probe(IEnumerable<IPEndPoint> destinations,string ownPin,CancellationToken token) {
  using var udp=new UdpClient(AddressFamily.InterNetwork){EnableBroadcast=true};udp.Client.Bind(new IPEndPoint(IPAddress.Any,0));
  var nonce=Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();
  var query=JsonSerializer.SerializeToUtf8Bytes(new{magic="linkdesk-discover",version=2,nonce,name=""});
  foreach(var destination in destinations.Distinct()){try{await udp.SendAsync(query,destination,token);}catch(SocketException){}}
  using var deadline=CancellationTokenSource.CreateLinkedTokenSource(token);deadline.CancelAfter(2200);
  var devices=new Dictionary<string,PairedDevice>();
  while(!deadline.IsCancellationRequested) {
   try {
    var response=await udp.ReceiveAsync(deadline.Token);if(response.Buffer.Length>8192)continue;
    var offer=JsonSerializer.Deserialize<DiscoveryOffer>(response.Buffer);
    if(offer is null||offer.version!=2)continue;
    var device=DiscoveryVerifier.Authenticate(offer,nonce,response.RemoteEndPoint.Address);
    if(device is not null&&device.Fingerprint!=ownPin&&devices.Count<128)devices[device.Id]=device;
   }catch(JsonException){}catch(OperationCanceledException){break;}
  }
  return devices.Values.ToList();
 }
 private async Task Run(string ownPin,Func<string> lastAddress,Action<PairedDevice> found,Action<string> status,CancellationToken token) {
  while(!token.IsCancellationRequested) {
   try {
    while(wakeup.Wait(0)){}
    var addresses=BroadcastAddresses().ToList();
    if(IPAddress.TryParse(lastAddress(),out var previous)&&previous.AddressFamily==AddressFamily.InterNetwork)addresses.Insert(0,previous);
    foreach(var extra in extraTargets()){
     if(IPAddress.TryParse(extra,out var ip)&&ip.AddressFamily==AddressFamily.InterNetwork)addresses.Insert(0,ip);
    }
    var devices=await Probe(addresses.Distinct().Select(a=>new IPEndPoint(a,24801)),ownPin,token);
    if(token.IsCancellationRequested)break;
    foreach(var device in devices)found(device);
    status($"局域网发现已开启 · 本轮发现 {devices.Count} 台电脑");
    var baseDelay=intervalProvider();
    if(baseDelay<TimeSpan.FromSeconds(3))baseDelay=TimeSpan.FromSeconds(3);
    var wait=baseDelay+TimeSpan.FromMilliseconds(Random.Shared.Next(1500));
    await wakeup.WaitAsync(wait,token);
   }catch(OperationCanceledException){break;}catch(ObjectDisposedException){break;}catch(Exception){status("局域网发现暂不可用，可手动添加设备。");try{await Task.Delay(3000,token);}catch(OperationCanceledException){break;}}
  }
 }
 private static IEnumerable<IPAddress> BroadcastAddresses() {
  var all=NetworkInterface.GetAllNetworkInterfaces().Where(n=>n.OperationalStatus==OperationalStatus.Up&&n.NetworkInterfaceType is not (NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel)).ToArray();
  var physical=all.Where(n=>!HotspotPolicy.IsVirtualAdapter(n)).ToArray();
  var source=physical.Length>0?physical:all;
  foreach(var adapter in source)
   foreach(var entry in adapter.GetIPProperties().UnicastAddresses.Where(a=>a.Address.AddressFamily==AddressFamily.InterNetwork&&HotspotPolicy.IsUsableIPv4(a.Address.ToString()))) {
    var ip=entry.Address.GetAddressBytes();var mask=entry.IPv4Mask.GetAddressBytes();
    if(ip.Length==4&&mask.Length==4&&mask.Any(b=>b!=0))yield return new IPAddress(ip.Zip(mask,(a,m)=>(byte)(a|~m)).ToArray());
   }
  yield return IPAddress.Broadcast;
 }
 public void Dispose(){cancellation.Cancel();try{wakeup.Dispose();}catch{}}
}

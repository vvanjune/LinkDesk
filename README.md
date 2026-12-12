# LinkDesk

[下载 macOS 和 Windows 版](https://github.com/vvanjune/LinkDesk/releases/tag/v0.5.0)
## LinkDesk 0.5.0 · 原生双向键鼠共享

- Mac 与 Windows 均可发起控制，支持跨屏切换、文本剪贴板与热点规则。
- 鼠标移动目标发送频率 250 Hz，支持丢包后的净位移补偿、重复进入过滤和拖拽顺序优化。
- 新版采用独立的加密协议。请两端同时更新，退出旧版并重新配对。无法与早期 LinkDesk 或 FlowLink 测试包混用。

### 安装与连接

macOS 13 及以上 Apple Silicon 用户下载 macOS 压缩包，解压后将 LinkDesk.app 放入应用程序，按系统提示授予辅助功能等权限。Windows x64 用户下载 Windows 压缩包，完整解压后运行 LinkDesk.exe。

请仅在可信局域网内使用。两端设置相同的长随机配对码，选择对方设备或输入对方 IP，按实际位置设置屏幕方向。防火墙需允许局域网 UDP 24900、24901 和 TCP 24902。

本版为预发布。Mac 使用本地开发签名，未经 Apple 公证，Windows 未签名。已完成双端构建，尚未进行双机实测。请在下载后对照 SHA256SUMS.txt 核验文件。

## 构建

新版源码位于 [source/native](source/native)，详见[通信协议](source/native/PROTOCOL.md)。以下命令从仓库根目录运行。

- macOS 需安装 Xcode 命令行工具，运行 `sh source/native/build-mac.sh --no-install`。
- Windows x64 单文件包可在安装 .NET 10 SDK 和 Python 3 的 macOS 上交叉构建，运行 `sh source/native/build-windows.sh`。

产物位于 `source/native/dist`。默认不会安装或替换现有应用。

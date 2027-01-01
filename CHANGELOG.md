# 更新记录

## v1.4.1 — 2027-01-01

转码不再自动跑，改成录完问一句。

- 勾选框从「录完自动转 H.264」改成「录完询问是否转 H.264」：录完（含画中画录制、分段录制的每一批）弹一个对话框，三个选项——「转成 mp4」开始后台转、「这次不用」直接放过、「以后都不问」顺手把勾选框关掉。原始 `.mov` 永远保留。
- 程序正在退出时不再弹框，直接跳过询问，不会卡住退出流程。
- 顺手改掉一个隐患：之前转码写 MP4 用的是拉取轮询，遇到长文件可能卡在写不进去也不收尾；这版改用系统推荐的 `requestMediaDataWhenReady` 双队列驱动，18 秒 2560×1440 素材实测正常转出、moov 完整、可播。

## v1.4 — 2027-01-01

功能大版本：界面渲染换引擎、菜单栏常驻 + 全局热键、双音轨、分段录制与崩溃恢复、录完自动转码、录屏 + iPad 画中画、检查更新、锐化放大、第二台 iPad。

- **渲染换 `AVSampleBufferDisplayLayer`**：预览不再逐帧转 `CGImage` 上屏，直接把采集到的 `CMSampleBuffer` 交给视频图层（附 `DisplayImmediately` 标记），少一次全帧解码拷贝，60fps 下 CPU 占用更低；图层初始化失败会自动回退到原来的 `CALayer` 直通路径。
- **菜单栏常驻 + 全局热键**：关掉主窗口不再退出，程序留在菜单栏（图标变 `◉`，录制中变 `◉ REC`），菜单里可直接开始/停止录制、启停镜像、截图、打开录制文件夹。热键走 Carbon `RegisterEventHotKey`，**不需要辅助功能权限**，任何 App 在前台都能按：⌘⇧R 录制、⌘⇧M 镜像、⌘⇧S 截图。
- **双音轨录制**：勾「麦克风」（默认关）后，成片同时带两条音轨——轨 1 是 iPad 原声，轨 2 是 Mac 麦克风，声音分得开、后期好调；不勾就还是单轨。
- **分段写 + 崩溃恢复 + 磁盘保护**：
  - 单文件上限 600 秒 / 2GB，超了自动切下一段，文件名第 2 段起加 `-2`、`-3` 后缀（每段都能单独播，崩了也最多丢最后一段）。
  - 开录前要求至少 1.5GB 余量；录的过程中余量掉到 400MB 以下自动收尾存盘，不让系统卡死。
  - 每段写完立刻 flush，异常退出不会留下打不开的半截文件。
- **录完自动转 H.264**：默认开，录完自动用 `AVAssetReader/AVAssetWriter` 转一份通用 `.mp4`（视频 H.264 High、音轨 1–2 条转 AAC 160kbps），原 `.mov` 保留不删。发给微信 / 剪映 / 投稿都不再挑编码。
- **录屏 + iPad 画中画**：新按钮「● 录屏+画中画」——用 ScreenCaptureKit 录整块屏幕，同时把 iPad 画面合成到右下角小窗（屏宽 34%、白边 5px、边距 2.8%），系统声音与 iPad 声音各一条 AAC 音轨，输出 `投屏画中画 ….mov`。
- **检查更新**：启动 4 秒后静默查一次 GitHub 最新 Release，发现新版在日志里提示；按钮「检查更新」可手动查，有新版会问你要不要打开下载页。走 `api.github.com`（比网页通）。
- **锐化放大**：勾「锐化放大」后，放大档位改用 `CILanczosScaleTransform` + `CISharpenLuminance` 重采样（Metal 渲染到像素池），文字边缘比默认线性拉伸清楚；1:1 像素时无变化，取消勾选即回到零处理的直通路径（更省电）。
- **第二台 iPad**：再接一台 iPad / iPhone 后点「第二台」开独立窗口，自己一条采集会话、自己录自己的文件（`iPad2 录屏 ….mov`），两台可同时录。
- 窗口标题带版本号；新增主菜单项；退出、关窗口、切设备时会把画中画 / 录屏 / 无线 / 第二台窗口一起收尾。

## v1.3 — 2027-01-01

文档与发布整理，程序功能与 v1.2 相同（版本号同步到 1.3）。

- 新增「四、无线投屏（AirPlay）怎么录」一节，把两条路写清楚：
  - **路子 A（现在就能用）**：macOS 自带「隔空播放接收器」接收，本工具用「● 录屏幕」录那块被投满的屏，实测 3024×1964 @60fps / HEVC + AAC / ≈10 Mbps。
  - **路子 B（真·接收端）**：本工具「无线接收」按钮拉 uxplay 当后端，接收窗口里出画面并直出 `无线录屏 ….n.H264.AAC.mp4`；需本机先装 GStreamer + UxPlay。
- 记下本机网络实测：国内 Homebrew 镜像的 gstreamer 包全 404，华为云约 1KB/s，ghcr 断流，官方 freedesktop 包 1–87KB/s，所以 UxPlay 路线当前装不起来，按钮会提示后端未就绪。
- 常见问题补两条：「找不到 uxplay」「无线投屏后 iPad 自己没声音」。
- 新增本 `CHANGELOG.md`。

## v1.2 — 2027-01-01

新增「● 录屏幕」：直接录 Mac 自己的屏幕（含系统声音），所以系统 AirPlay 无线投到 Mac 的全屏画面也能录。

- 走 ScreenCaptureKit（macOS 15+），`SCRecordingOutput` 直接录，输出 `.mov`，HEVC + AAC 48kHz 双声道。
- **按屏幕真实物理像素录**：改为读 `CGDisplayCopyDisplayMode().pixelWidth/Height`（HiDPI 上 `CGDisplayPixelsWide` 只返回「点」），内置 Retina 实测 **3024×1964 @60fps**，约 10 Mbps（13.3 秒 / 16.8 MB）。
- **修掉两个 bug**：
  1. 停止顺序错误导致录制文件缺 moov、打不开 —— 改为「先 stopCapture → 等 `recordingOutputDidFinishRecording` → 再 removeRecordingOutput」，最多等 8 秒，并加了 finished/failed 状态与日志。
  2. 分辨率被记成 1512×982（点数）—— 改为取真实像素，取不到时回退 `display.width × NSScreen.backingScaleFactor`。
- 新增「无线接收」按钮（⌘⇧W）与 `WirelessReceiver`：拉起 uxplay 子进程（`-n ScreenLink -nh -s 1920x1080 -fps 60 -mp4 …`），读它的 stdout/stderr 进日志，停止时 terminate、3 秒后 SIGKILL。
- 签名改用固定自签名证书 `ScreenLink Local Signing`，重编译后不必再去系统设置重新授权录屏。

## v1.1 — 2027-01-01

- **默认改用 HEVC 高画质录制**，体积比 ProRes 4444 小约 20 倍：实测 1718×1200、68.9 秒 / 264 MB / 30.5 Mbps；四档可选（HEVC 高画质 / HEVC 省空间 / ProRes 422 HQ / ProRes 4444），Main10 AutoLevel，带 ITU-R 709 色彩标记。
- **修掉一开镜像就闪退**：`AVAudioEngine + AVAudioPlayerNode` 在采集回调里会 SIGABRT（fault: com.apple.coreaudio.avfaudio），改用 `AVSampleBufferAudioRenderer + AVSampleBufferRenderSynchronizer`，首帧按 PTS 对时基。
- **iPad 声音现在能听也能录**：勾选「在 Mac 上播放 iPad 声音」（默认开），LPCM Float32 48kHz 双声道，同一路同时喂录制与播放。
- **投屏到屏幕**：把画面全屏铺到指定显示器（下拉框选屏），`Esc` 退出，快捷键 ⌘⇧F。
- 「AirPlay 无线」按钮：一键跳到系统「隔空投送与接力」。

## v1.0.0 — 2026-12-31

首个版本：iPad 双 Type-C 有线接 Mac，实时画面进窗口 + 逐帧全帧录制 + PNG 截图。

- 用 macOS 系统级 iOS 屏幕采集通道（与 QuickTime「新建影片录制」同一条），**必须按 muxed 类型枚举**，只查 video 永远查不到 iPad。
- 实测：1718×1200 @40–60fps；录制 PTS 与真实时间 1:1；ProRes 4444 + Linear PCM。
- 设备热插拔自动刷新；适应窗口 / 1:1 像素 / 2× 放大；双指缩放；⌘R 录制、⌘S 截图；丢帧计数与实时体积显示；关窗口前先收尾文件。

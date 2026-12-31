# 更新记录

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

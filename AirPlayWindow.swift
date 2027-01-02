//
//  AirPlayWindow.swift
//  LunoScreenLink
//
//  本机「隔空播放接收器」窗口采集：iPad 无线投屏到这台 Mac 时，
//  系统把画面开在一个属于 AirPlayUIAgent 的窗口里，这里用 ScreenCaptureKit
//  直接抓那个窗口，交给和有线设备完全相同的一条预览 / 录制管线。
//

import Foundation
import AVFoundation
import CoreMedia
import CoreGraphics
import ScreenCaptureKit

// MARK: - 屏幕录制权限的静默查询

/// 屏幕录制权限的唯一入口。
/// 要点：`CGPreflightScreenCaptureAccess()` 只是**查询**，不会弹窗；
/// 只要它说没授权，就绝不去碰 `SCShareableContent` / `SCStream` —— 那些调用一碰，
/// 系统就会弹「想要录制你的屏幕和系统音频」，用户明明已经开过也照弹。
enum ScreenPermission {
    /// 当前是否已经有屏幕录制权限（查询，不弹窗）
    static var granted: Bool { CGPreflightScreenCaptureAccess() }

    /// 用户主动点录制 / 投屏 / AirPlay 时才调：真没权限就弹一次系统框，有权限就什么都不做
    @discardableResult
    static func requestIfNeeded() -> Bool {
        if granted { return true }
        return CGRequestScreenCaptureAccess()
    }

    /// 给界面用的一句话说明
    static let hint = "去 系统设置 → 隐私与安全性 → 录屏与系统录音 里勾上 LunoScreenLink"
}

@available(macOS 14.0, *)
final class AirPlayWindowCapture: NSObject, SCStreamOutput {

    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "screenlink.airplay.video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "screenlink.airplay.audio", qos: .userInitiated)
    private let paceQueue = DispatchQueue(label: "screenlink.airplay.pace", qos: .userInitiated)

    // ScreenCaptureKit 只在「画面有变化」时给帧：桌面静止时一秒钟可能一帧都不来。
    // 录制需要连续帧，所以这里缓存最新一帧，按固定帧率重复喂给上层（时间戳现算，不复制像素）。
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestFormat: CMFormatDescription?
    private var paceTimer: DispatchSourceTimer?
    private var paceFPS = 30
    private var incomingStamps: [CFTimeInterval] = []
    private var checkedFirstFrame = false

    /// 视频帧（已经是 CMSampleBuffer，和有线设备那条路一模一样）
    var onSample: ((CMSampleBuffer) -> Void)?
    /// 窗口自带的声音（AirPlay 镜像的声音会挂在这个窗口上）
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onLog: ((String) -> Void)?

    private(set) var windowTitle = ""
    private(set) var pixelSize = CGSize.zero
    private(set) var audioEnabled = false
    private(set) var frameCount = 0
    private var capturing = false

    var isCapturing: Bool { capturing }

    // MARK: - 找接收窗口

    /// 判断一个窗口是不是「隔空播放接收器」的画面窗口
    /// 实测（macOS 26.1）：iPad 无线投过来后，画面是挂在 `com.apple.controlcenter` 名下的
    /// 一块铺满全屏、windowLayer 为 -1 的窗口；早期系统是 AirPlayUIAgent 的普通窗口，两种都认。
    private static func looksLikeAirPlay(_ w: SCWindow) -> Bool {
        guard w.frame.width >= 320, w.frame.height >= 240 else { return false }
        let bid = (w.owningApplication?.bundleIdentifier ?? "").lowercased()
        let appName = (w.owningApplication?.applicationName ?? "").lowercased()
        let title = (w.title ?? "").lowercased()

        // 控制中心：只有铺满（≥ 主屏 25% 面积）的那块才算镜像画面，菜单栏小控件不算
        let mainArea = CGFloat(CGDisplayPixelsWide(CGMainDisplayID()) * CGDisplayPixelsHigh(CGMainDisplayID()))
        let area = w.frame.width * w.frame.height
        if bid == "com.apple.controlcenter", mainArea > 0, area >= mainArea * 0.25 { return true }

        if bid == "com.apple.airplayuiagent" { return true }
        if bid.hasPrefix("com.apple.airplay") { return true }
        if appName.contains("airplay") || appName.contains("隔空播放") { return true }
        if title.contains("airplay") || title.contains("隔空播放") || title.contains("屏幕镜像") { return true }
        return false
    }

    /// 探测用：列出所有「够大且在屏」的窗口，逐个试抓，看镜像画面到底在哪一块里
    static func bigWindows(_ completion: @escaping ([SCWindow], String?) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            if let error {
                completion([], error.localizedDescription)
                return
            }
            guard let content else {
                completion([], "拿不到窗口列表")
                return
            }
            let mainArea = CGFloat(CGDisplayPixelsWide(CGMainDisplayID()) * CGDisplayPixelsHigh(CGMainDisplayID()))
            let found = content.windows.filter { w in
                guard w.isOnScreen, w.frame.width >= 320, w.frame.height >= 240 else { return false }
                return w.frame.width * w.frame.height >= mainArea * 0.25
            }
            completion(found.sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }, nil)
        }
    }

    /// 列出当前所有 AirPlay 接收窗口（iPad 没投过来时会是空数组）
    /// 没屏幕录制权限时直接返回，不去调 SCShareableContent —— 那个调用会弹系统权限框
    static func candidates(_ completion: @escaping ([SCWindow], String?) -> Void) {
        guard ScreenPermission.granted else {
            completion([], "还没拿到屏幕录制权限（\(ScreenPermission.hint)），这次不弹窗打扰")
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            if let error {
                completion([], error.localizedDescription)
                return
            }
            guard let content else {
                completion([], "拿不到窗口列表")
                return
            }
            let found = content.windows.filter { looksLikeAirPlay($0) }
            // 同一进程会同时挂「占位窗口」（layer 为负，抓出来全黑）和真正的画面窗口（layer 0），
            // 所以先把 layer 0 的排到最前，再按面积从大到小
            let sorted = found.sorted { a, b in
                let aZero = a.windowLayer == 0, bZero = b.windowLayer == 0
                if aZero != bZero { return aZero }
                return a.frame.width * a.frame.height > b.frame.width * b.frame.height
            }
            completion(sorted, nil)
        }
    }

    /// 诊断：把当前所有窗口和应用都打出来，用来确认系统到底把这个画面放在哪个窗口里
    static func describeAllWindows(_ completion: @escaping ([String], String?) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            if let error {
                completion([], error.localizedDescription)
                return
            }
            guard let content else {
                completion([], "拿不到窗口列表")
                return
            }
            var lines: [String] = []
            lines.append("屏幕录制权限：\(CGPreflightScreenCaptureAccess() ? "已授权" : "未授权")")
            lines.append("应用（\(content.applications.count)）：")
            for app in content.applications.sorted(by: { $0.applicationName < $1.applicationName }) {
                lines.append("  app  \(app.applicationName) · \(app.bundleIdentifier) · pid \(app.processID)")
            }
            let wins = content.windows.sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
            lines.append("窗口（\(wins.count)，按面积从大到小取前 25）：")
            for w in wins.prefix(25) {
                let bid = w.owningApplication?.bundleIdentifier ?? "-"
                let title = w.title ?? "-"
                let mark = looksLikeAirPlay(w) ? " ★AirPlay" : ""
                lines.append("  win  \(Int(w.frame.width))×\(Int(w.frame.height)) layer \(w.windowLayer) \(w.isOnScreen ? "在屏" : "离屏") · \(bid) · \(title)\(mark)")
            }
            completion(lines, nil)
        }
    }

    // MARK: - 开始 / 停止

    func start(window: SCWindow, fps: Int, captureAudio: Bool,
               completion: @escaping (Result<CGSize, Error>) -> Void) {
        stop()
        windowTitle = window.title ?? window.owningApplication?.applicationName ?? "AirPlay"
        let filter = SCContentFilter(desktopIndependentWindow: window)

        // 窗口 frame 是「点」，乘以 pointPixelScale 才是真实像素，否则录出来只有一半分辨率
        var scale: CGFloat = 2
        if #available(macOS 14.0, *) {
            let s = CGFloat(filter.pointPixelScale)
            if s > 0.5 { scale = s }
        }
        var pw = Int((window.frame.width * scale).rounded())
        var ph = Int((window.frame.height * scale).rounded())
        pw -= pw % 2      // 编码器要求偶数
        ph -= ph % 2
        pw = max(2, pw)
        ph = max(2, ph)

        let config = SCStreamConfiguration()
        config.width = pw
        config.height = ph
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(60, fps))))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 6
        config.showsCursor = false
        if captureAudio {
            config.capturesAudio = true
            config.sampleRate = 48000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }

        let s = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            if captureAudio {
                try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }
        } catch {
            completion(.failure(error))
            return
        }

        frameCount = 0
        capturing = true
        pixelSize = CGSize(width: pw, height: ph)
        audioEnabled = captureAudio
        stream = s

        s.startCapture { [weak self] error in
            guard let self else { return }
            if let error {
                self.cleanupAfterFailure(audioWasOn: captureAudio, config: config, window: window,
                                         filter: filter, error: error, completion: completion)
                return
            }
            self.startPacing(fps)
            if captureAudio { self.onLog?("AirPlay 窗口采集已开：\(pw)×\(ph)，带窗口声音") }
            else { self.onLog?("AirPlay 窗口采集已开：\(pw)×\(ph)，不带声音") }
            completion(.success(CGSize(width: pw, height: ph)))
        }
    }

    /// 带声音启动失败时，退回「只抓画面」再试一次：有些系统的窗口音频抓取会直接抛错
    private func cleanupAfterFailure(audioWasOn: Bool, config: SCStreamConfiguration, window: SCWindow,
                                    filter: SCContentFilter, error: Error,
                                    completion: @escaping (Result<CGSize, Error>) -> Void) {
        stream = nil
        capturing = false
        guard audioWasOn else {
            completion(.failure(error))
            return
        }
        onLog?("带声音启动失败（\(error.localizedDescription)），改为只抓画面重试")
        config.capturesAudio = false
        let s = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        } catch {
            completion(.failure(error))
            return
        }
        capturing = true
        audioEnabled = false
        stream = s
        s.startCapture { [weak self] err in
            if let err {
                self?.stream = nil
                self?.capturing = false
                completion(.failure(err))
                return
            }
            let size = self?.pixelSize ?? .zero
            self?.startPacing(30)
            self?.onLog?("AirPlay 窗口采集已开：\(Int(size.width))×\(Int(size.height))，只抓画面")
            completion(.success(size))
        }
    }

    func stop() {
        paceTimer?.cancel()
        paceTimer = nil
        latestPixelBuffer = nil
        latestFormat = nil
        guard let s = stream else { capturing = false; return }
        stream = nil
        capturing = false
        s.stopCapture { _ in }
    }

    // MARK: - 定帧率补帧

    /// ScreenCaptureKit 只在画面有变化时给帧，桌面静止时一秒钟可能一帧都不来；
    /// 录制需要连续帧，所以缓存最新一帧，按固定帧率重复喂给上层（只换时间戳，不复制像素）。
    /// 首帧抽样看亮度：选到占位窗口时画面是纯黑，早提示比录完才发现好
    private func checkBrightness(of pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        var sum = 0, count = 0
        var y = h / 3
        while y < h * 2 / 3 {
            let row = base.advanced(by: y * bpr)
            var x = w / 3
            while x < w * 2 / 3 {
                let px = row.advanced(by: x * 4).assumingMemoryBound(to: UInt8.self)
                sum += Int(px[0]) + Int(px[1]) + Int(px[2])
                count += 3
                x += 32
            }
            y += 32
        }
        if count > 0, sum / count < 12 {
            onLog?("抓到的画面基本是黑的，可能选到了系统里的占位窗口；点「刷新设备」重选一次")
        }
    }

    private func startPacing(_ fps: Int) {
        paceTimer?.cancel()
        let clamped = max(10, min(60, fps))
        paceFPS = clamped
        let t = DispatchSource.makeTimerSource(queue: paceQueue)
        t.schedule(deadline: .now(), repeating: .nanoseconds(max(8_000_000, 1_000_000_000 / clamped)))
        t.setEventHandler { [weak self] in self?.emitPacedFrame() }
        t.resume()
        paceTimer = t
    }

    private func emitPacedFrame() {
        guard let pb = latestPixelBuffer, let fmt = latestFormat else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(paceFPS)),
                                       presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                       decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                             imageBuffer: pb,
                                                             formatDescription: fmt,
                                                             sampleTiming: &timing,
                                                             sampleBufferOut: &sb)
        guard status == noErr, let sb else { return }
        frameCount += 1
        onSample?(sb)
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }

        if outputType == .audio {
            onAudio?(sampleBuffer)
            return
        }
        guard outputType == .screen else { return }

        // 静止画面时系统会发 .idle / .blank，这类帧不能写进文件，否则时间轴乱
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[SCStreamFrameInfo.status] as? Int,
           let status = SCFrameStatus(rawValue: raw),
           status != .complete {
            return
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if !checkedFirstFrame {
            checkedFirstFrame = true
            checkBrightness(of: pb)
        }
        latestPixelBuffer = pb
        if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            latestFormat = fmt
        }

        // 源本身给得快（60fps 镜像流）就跟着提到 60，否则保持 30，省 CPU 也省码率
        let now = CACurrentMediaTime()
        if let last = incomingStamps.last, now - last > 2.5 {
            onLog?("已经 2 秒没有收到新的镜像画面：iPad 可能锁屏或已停止投屏（录制仍在继续）")
        }
        incomingStamps.append(now)
        incomingStamps.removeAll { now - $0 > 1.5 }
        if incomingStamps.count >= 45 && paceFPS < 60 {
            startPacing(60)
            onLog?("镜像流帧率较高，采集提到 60fps")
        }
    }
}

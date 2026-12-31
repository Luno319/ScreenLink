//
//  ScreenLink —— iPad 有线投屏到 Mac（原生分辨率）+ 无损级录屏
//  纯 AVFoundation / AppKit 实现，无第三方依赖。
//

import Cocoa
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import VideoToolbox
import CoreMediaIO
import ScreenCaptureKit

// MARK: - iOS 屏幕采集开关（macOS 现在要求客户端显式开启）

func enableIOSScreenCaptureDevices() {
    var addr = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var on: UInt32 = 1
    let status = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil,
                                           UInt32(MemoryLayout<UInt32>.size), &on)
    if status != 0 {
        NSLog("ScreenLink: 开启 iOS 屏幕采集设备失败 OSStatus %d", status)
    }
}

// MARK: - CMIO 兜底：AVFoundation 有时不发布有线 iPad 采集设备，直接问 CoreMediaIO 要 UID

func cmioStringProperty(_ obj: CMIOObjectID, _ sel: CMIOObjectPropertySelector) -> String? {
    var a = CMIOObjectPropertyAddress(mSelector: sel,
                                      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var size: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == 0 else { return nil }
    guard size == UInt32(MemoryLayout<CFString?>.size) else { return nil }
    var out: CFString?
    var used: UInt32 = 0
    let st = withUnsafeMutablePointer(to: &out) { p -> OSStatus in
        CMIOObjectGetPropertyData(obj, &a, 0, nil, size, &used, p)
    }
    guard st == 0, let s = out else { return nil }
    return s as String
}

func cmioDeviceUIDs() -> [String] {
    var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var size: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &a, 0, nil, &size) == 0, size > 0 else { return [] }
    var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &a, 0, nil, size, &used, &ids) == 0 else { return [] }
    return ids.compactMap { cmioStringProperty($0, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) }
}

// MARK: - 小工具

func diag(_ s: String) {
    let line = "\(Date()) \(s)\n"
    let path = "/tmp/screenlink_diag.log"
    if let d = line.data(using: .utf8) {
        if let fh = FileHandle(forWritingAtPath: path) {
            fh.seekToEndOfFile(); fh.write(d); try? fh.close()
        } else {
            try? d.write(to: URL(fileURLWithPath: path))
        }
    }
}

func humanBytes(_ bytes: Int64) -> String {
    let f = Double(bytes)
    if f > 1024 * 1024 * 1024 { return String(format: "%.2f GB", f / 1024 / 1024 / 1024) }
    if f > 1024 * 1024 { return String(format: "%.1f MB", f / 1024 / 1024) }
    if f > 1024 { return String(format: "%.0f KB", f / 1024) }
    return "\(bytes) B"
}

func humanTime(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return String(format: "%02d:%02d", s / 60, s % 60)
}

func recordingsDirectory() -> URL {
    let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
    let dir = movies.appendingPathComponent("ScreenLink", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func timestampName() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH-mm-ss"
    return f.string(from: Date())
}

func fileSize(of url: URL?) -> Int64 {
    guard let url else { return 0 }
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
}

// MARK: - 录制器（ProRes / HEVC 写入）

enum RecordCodec: Int {
    case hevcHigh = 0
    case hevcSmall = 1
    case proRes422HQ = 2
    case proRes4444 = 3

    var title: String {
        switch self {
        case .hevcHigh: return "HEVC 高画质（约 40Mbps，推荐）"
        case .hevcSmall: return "HEVC 省空间（约 15Mbps）"
        case .proRes422HQ: return "ProRes 422 HQ（体积约 1/4）"
        case .proRes4444: return "ProRes 4444（体积最大）"
        }
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .hevcHigh, .hevcSmall: return .hevc
        case .proRes422HQ: return .proRes422HQ
        case .proRes4444: return .proRes4444
        }
    }

    /// HEVC 每像素每帧分到的比特数，用来按分辨率/帧率算目标码率
    var bitsPerPixel: Double {
        switch self {
        case .hevcHigh: return 0.30
        case .hevcSmall: return 0.12
        default: return 0
        }
    }

    var isHEVC: Bool {
        switch self {
        case .hevcHigh, .hevcSmall: return true
        default: return false
        }
    }

    var fileExtension: String { ".mov" }
}

final class Recorder {
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private(set) var url: URL?
    private(set) var codec: RecordCodec = .hevcHigh
    private(set) var droppedFrames = 0
    private(set) var appendError: String?

    var isWriting: Bool {
        lock.lock(); defer { lock.unlock() }
        return writer?.status == .writing
    }

    private static let colorProperties: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
    ]

    private static func videoSettings(codec: RecordCodec, size: CGSize, fps: Double) throws -> [String: Any] {
        var s: [String: Any] = [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height)
        ]
        switch codec {
        case .proRes4444, .proRes422HQ:
            // ProRes 必须给出色彩属性，否则 asset writer 直接失败
            s[AVVideoColorPropertiesKey] = colorProperties
            s[AVVideoCompressionPropertiesKey] = [
                AVVideoExpectedSourceFrameRateKey: Int(max(1, fps.rounded()))
            ]
        case .hevcHigh, .hevcSmall:
            s[AVVideoColorPropertiesKey] = colorProperties
            // 源头本身已经是 iPad 端编码过的流，码率给到"够用"就行，再高只是白占硬盘
            let target = size.width * size.height * max(24, fps) * codec.bitsPerPixel
            let bitrate = max(12_000_000, Int(target))
            s[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: Int(max(1, fps.rounded())),
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalKey: Int(max(24, fps.rounded()) * 2)
            ]
        }
        return s
    }

    struct StartFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 尝试用指定编码开一个 writer；失败会抛错，调用方可以换下一个编码重试。
    func start(url: URL, size: CGSize, codec: RecordCodec, fps: Double, withAudio: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard size.width >= 2, size.height >= 2 else {
            throw StartFailure(message: "还没收到画面，无法开始录制")
        }
        guard Int(size.width) % 2 == 0, Int(size.height) % 2 == 0 else {
            throw StartFailure(message: "帧尺寸 \(Int(size.width))×\(Int(size.height)) 为奇数，编码器要求偶数分辨率")
        }

        let settings = try Recorder.videoSettings(codec: codec, size: size, fps: fps)
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        vin.expectsMediaDataInRealTime = true
        guard w.canAdd(vin) else {
            throw StartFailure(message: "该编码在当前分辨率下不可用：\(codec.title)")
        }
        w.add(vin)

        var ain: AVAssetWriterInput?
        if withAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48000.0,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if w.canAdd(input) {
                w.add(input)
                ain = input
            }
        }

        guard w.startWriting() else {
            throw StartFailure(message: w.error?.localizedDescription ?? "开始写文件失败")
        }

        self.writer = w
        self.videoInput = vin
        self.audioInput = ain
        self.url = url
        self.codec = codec
        self.sessionStarted = false
        self.droppedFrames = 0
        self.appendError = nil
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard let w = writer, let vin = videoInput, w.status == .writing else { return }
        if !sessionStarted {
            w.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            sessionStarted = true
        }
        guard vin.isReadyForMoreMediaData else {
            droppedFrames += 1
            return
        }
        if !vin.append(sampleBuffer) {
            droppedFrames += 1
            if let e = w.error { appendError = e.localizedDescription }
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard let w = writer, let ain = audioInput, w.status == .writing, sessionStarted else { return }
        guard ain.isReadyForMoreMediaData else { return }
        _ = ain.append(sampleBuffer)
    }

    func finish(_ completion: @escaping (URL?, String?) -> Void) {
        lock.lock()
        let w = writer
        let u = url
        guard let writer = w, writer.status == .writing else {
            writer = nil; self.writer = nil
            lock.unlock()
            completion(nil, appendError ?? "录制未正常开始")
            return
        }
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        lock.unlock()

        writer.finishWriting {
            let ok = writer.status == .completed
            completion(ok ? u : nil, ok ? nil : (writer.error?.localizedDescription ?? "写入未完成"))
        }
    }
}

// MARK: - 画面视图

// MARK: - 声音实时播放（iPad 把音频路由交给 USB 后自己不出声，这里补上"从 Mac 出声"）

/// 用 AVSampleBufferAudioRenderer 直接播采集到的 CMSampleBuffer：
/// 不自己搭 AVAudioEngine（那个遇到交错格式会抛 ObjC 异常，Swift 接不住，直接 abort 闪退）
final class AudioMonitor {
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var running = false
    private var attached = false
    private var timebaseSet = false
    private(set) var lastError: String?
    private(set) var playedBuffers = 0
    private(set) var droppedBuffers = 0
    private let lock = NSLock()

    var isReady: Bool { running && renderer.status != .failed }
    var hasFailed: Bool { running && renderer.status == .failed }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        if !attached {
            synchronizer.addRenderer(renderer)
            attached = true
        }
        synchronizer.setRate(1.0, time: synchronizer.currentTime())
        running = true
        timebaseSet = false
        playedBuffers = 0
        droppedBuffers = 0
        lastError = nil
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        if renderer.status == .failed {
            if lastError == nil {
                lastError = "播放器进入失败状态：\(renderer.error?.localizedDescription ?? "未知原因")"
            }
            return
        }
        guard renderer.isReadyForMoreMediaData else {
            droppedBuffers += 1   // 播放跟不上就丢，别让声音越积越迟
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !timebaseSet, pts.isValid, pts.isNumeric {
            // 采集时间戳是绝对主机时钟，必须先把时间基对齐，否则会被当成"未来很久才播"
            synchronizer.setRate(1.0, time: pts)
            timebaseSet = true
        }
        renderer.enqueue(sampleBuffer)
        playedBuffers += 1
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        running = false
        timebaseSet = false
        renderer.flush()
        synchronizer.setRate(0, time: synchronizer.currentTime())
    }
}

// MARK: - 预览

final class PreviewView: NSView {
    let imageLayer = CALayer()
    var pixelSize: CGSize = .zero {
        didSet {
            if oldValue != pixelSize {
                needsLayout = true
                onSizeChanged?(pixelSize)
            }
        }
    }
    /// 0 = 适应窗口；其它值 = 每个画面像素放大到 N 个屏幕物理像素
    var zoom: Double = 0 { didSet { needsLayout = true } }
    var onSizeChanged: ((CGSize) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        imageLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        guard pixelSize.width >= 2, pixelSize.height >= 2 else {
            imageLayer.frame = bounds
            return
        }
        let backing = window?.backingScaleFactor ?? 2
        let scale: CGFloat
        if zoom <= 0 {
            scale = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
        } else {
            scale = CGFloat(zoom) / backing
        }
        let w = pixelSize.width * scale
        let h = pixelSize.height * scale
        imageLayer.frame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    override func scrollWheel(with event: NSEvent) {
        let backing = window?.backingScaleFactor ?? 2
        var current = zoom
        if current <= 0 {
            guard pixelSize.width >= 2 else { return }
            current = Double(min(bounds.width / pixelSize.width, bounds.height / pixelSize.height) * backing)
        }
        let delta = Double(event.scrollingDeltaY) * 0.01
        let next = min(max(current * (1 + delta), 0.1), 8)
        zoom = next
        onZoomChanged?(next)
    }

    var onZoomChanged: ((Double) -> Void)?
}

/// 全屏投屏用的无边框窗口（borderless 默认不能当 key window，Esc 就收不到）
final class CastWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - 录 Mac 屏幕（无线投屏过来的画面，走 ScreenCaptureKit，可带系统声音）

@available(macOS 15.0, *)
final class ScreenCastRecorder: NSObject, SCRecordingOutputDelegate {
    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private(set) var url: URL?
    var onEvent: ((String) -> Void)?
    // 停止时要等系统把 moov 尾写完，否则录出来的文件打不开
    private var finished = false
    private var failed: String?

    func start(display: SCDisplay, codec: RecordCodec, url: URL) async throws {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        // SCDisplay 的宽高是“点”，CGDisplayPixelsWide 在 HiDPI 上也只回点；要按真实物理像素（Retina 2x）录，才叫原始分辨率
        var pw = 0, ph = 0
        if let mode = CGDisplayCopyDisplayMode(display.displayID), mode.pixelWidth > 0 {
            pw = mode.pixelWidth
            ph = mode.pixelHeight
        }
        if pw <= 0 {
            let scale = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID }?.backingScaleFactor ?? 2
            pw = Int((Double(display.width) * scale).rounded())
            ph = Int((Double(display.height) * scale).rounded())
        }
        config.width = pw > 0 ? pw : display.width
        config.height = ph > 0 ? ph : display.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 6
        config.showsCursor = false
        config.capturesAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = url
        rc.outputFileType = .mov
        if rc.availableVideoCodecTypes.contains(codec.avCodec) {
            rc.videoCodecType = codec.avCodec
        } else if rc.availableVideoCodecTypes.contains(.hevc) {
            rc.videoCodecType = .hevc
        }

        let out = SCRecordingOutput(configuration: rc, delegate: self)
        let s = SCStream(filter: filter, configuration: config, delegate: nil)
        try s.addRecordingOutput(out)
        try await s.startCapture()

        self.stream = s
        self.recordingOutput = out
        self.url = url
    }

    func stop() async {
        guard let s = stream else { return }
        // 顺序很重要：先停采集，系统会自动把录制文件收尾封装；先摘 recordingOutput 会导致文件缺 moov 打不开
        try? await s.stopCapture()
        for _ in 0..<80 {                      // 最多等 8 秒收尾
            if finished || failed != nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let out = recordingOutput {
            try? s.removeRecordingOutput(out)
        }
        stream = nil
        recordingOutput = nil
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        onEvent?("系统录屏已开始")
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        failed = error.localizedDescription
        onEvent?("系统录屏失败：\(error.localizedDescription)")
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        finished = true
        onEvent?("录屏文件已封装完成")
    }
}


// MARK: - 无线接收（把 UxPlay 当接收后端，App 里一键开关）

final class WirelessReceiver {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var proc: Process?
    private var pipe: Pipe?
    var onLog: ((String) -> Void)?
    var onExit: ((Int32) -> Void)?
    private(set) var mp4Base: URL?
    private var buffer = ""

    /// 依次找：App 内置 → Homebrew (ARM) → /usr/local → PATH
    static func findBinary() -> String? {
        var candidates: [String] = []
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("uxplay").path) }
        candidates.append("/opt/homebrew/bin/uxplay")
        candidates.append("/usr/local/bin/uxplay")
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) { return c }
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let p = String(dir) + "/uxplay"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    var isRunning: Bool { proc?.isRunning ?? false }

    func start(mp4Base: URL, resolution: String, fps: Int) throws {
        guard let bin = Self.findBinary() else {
            throw Failure(message: "没找到 uxplay 接收器内核，先装一下（见 README 的「无线接收」一节）")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-n", "ScreenLink", "-nh",
                       "-s", resolution, "-fps", "\(fps)",
                       "-mp4", mp4Base.path]
        var env = ProcessInfo.processInfo.environment
        env["GST_PLUGIN_PATH_1_0"] = ""
        p.environment = env
        let pp = Pipe()
        p.standardOutput = pp
        p.standardError = pp
        pp.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            guard let s = String(data: d, encoding: .utf8) else { return }
            self?.ingest(s)
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async { self?.onExit?(status) }
        }
        try p.run()
        self.proc = p
        self.pipe = pp
        self.mp4Base = mp4Base
    }

    private func ingest(_ chunk: String) {
        buffer += chunk
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[buffer.startIndex..<nl]).trimmingCharacters(in: .whitespaces)
            buffer = String(buffer[buffer.index(after: nl)...])
            guard !line.isEmpty else { continue }
            onLog?(line)
        }
        if buffer.count > 4000 { buffer.removeFirst(buffer.count - 4000) }
    }

    func stop() {
        pipe?.fileHandleForReading.readabilityHandler = nil
        guard let p = proc, p.isRunning else { proc = nil; return }
        p.terminate()
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < deadline { usleep(100_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        proc = nil
    }
}


// MARK: - 自测：合成帧验证编码链路

func makeTestSampleBuffer(size: CGSize, pts: CMTime, phase: Int) -> CMSampleBuffer? {
    let w = Int(size.width), h = Int(size.height)
    var pixelBuffer: CVPixelBuffer?
    let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs, &pixelBuffer) == kCVReturnSuccess,
          let buffer = pixelBuffer else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    if let base = CVPixelBufferGetBaseAddress(buffer) {
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        memset(base, 0x60, bpr * h)
        let bandW = max(4, w / 8)
        let startX = (phase * (w / 20)) % max(1, w)
        for y in 0..<h {
            let row = ptr + y * bpr
            var x = startX
            var n = 0
            while n < bandW && x < w {
                let o = x * 4
                row[o] = 255; row[o + 1] = 255; row[o + 2] = 255; row[o + 3] = 255
                x += 1; n += 1
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    var format: CMFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format)
    guard let format else { return nil }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                    presentationTimeStamp: pts,
                                    decodeTimeStamp: .invalid)
    var sampleBuffer: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                            imageBuffer: buffer,
                                            formatDescription: format,
                                            sampleTiming: &timing,
                                            sampleBufferOut: &sampleBuffer)
    return sampleBuffer
}

// MARK: - 主控制器

final class MirrorController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    // UI
    let rootView = NSView()
    private let devicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let refreshButton = NSButton(title: "刷新设备", target: nil, action: nil)
    private let mirrorButton = NSButton(title: "开始镜像", target: nil, action: nil)
    private let zoomPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let recordButton = NSButton(title: "● 开始录制", target: nil, action: nil)
    private let codecPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let audioCheck = NSButton(checkboxWithTitle: "同时录 iPad 声音", target: nil, action: nil)
    private let monitorCheck = NSButton(checkboxWithTitle: "在 Mac 上播放 iPad 声音", target: nil, action: nil)
    private let snapshotButton = NSButton(title: "截图", target: nil, action: nil)
    private let folderButton = NSButton(title: "打开录制文件夹", target: nil, action: nil)
    private let castScreenPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let castButton = NSButton(title: "投屏到屏幕", target: nil, action: nil)
    private let airplayButton = NSButton(title: "AirPlay 无线", target: nil, action: nil)
    private let screenRecButton = NSButton(title: "● 录屏幕", target: nil, action: nil)
    private let wirelessButton = NSButton(title: "无线接收", target: nil, action: nil)
    private var receiver: WirelessReceiver?
    private let infoLabel = NSTextField(labelWithString: "未连接设备")
    private let recordLabel = NSTextField(labelWithString: "")
    private let logLabel = NSTextField(labelWithString: "")
    private let previewView = PreviewView()

    // 采集
    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private let audioMonitor = AudioMonitor()
    private var audioMonitorWarned = false
    private var devices: [AVCaptureDevice] = []
    private(set) var latestBuffer: CVPixelBuffer?
    private var pixelSize = CGSize.zero

    // 录制
    private var currentDevice: AVCaptureDevice?
    private var loggedNativeCheck = false
    private var recorder: Recorder?
    private var recordStartDate: Date?
    private var recordTimer: Timer?
    private var pollTimer: Timer?
    private var castWindow: CastWindow?
    private var castView: PreviewView?
    private var escapeMonitor: Any?
    private var screenRecorder: Any?          // ScreenCastRecorder（macOS 15+）
    private var screenRecStartDate: Date?

    private let videoQueue = DispatchQueue(label: "screenlink.video")
    private let audioQueue = DispatchQueue(label: "screenlink.audio")
    private var receivedFrame = false
    private var frameStamps: [CFTimeInterval] = []
    private var lastUIUpdate: CFTimeInterval = 0
    private var lastLabelUpdate: CFTimeInterval = 0
    private var measuredFPS: Double = 0

    private var isRecording: Bool { recorder != nil }

    // MARK: 构建界面

    override init() {
        super.init()
        buildUI()
        observeDeviceNotifications()
        enableIOSScreenCaptureDevices()
        // 必须在 App 已经激活、进入运行循环后再请求，否则授权框可能被系统吞掉
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.requestCameraThenRefresh()
        }
        startDevicePolling()
    }

    /// macOS 必须已获摄像头授权，iOS 屏幕采集设备才会被系统发布出来
    private func requestCameraThenRefresh() {
        diag("请求阶段 auth=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)")
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            refreshDevices()
        case .notDetermined:
            log("正在请求摄像头权限（系统把 iPad 屏幕采集设备归类为摄像头），请点「允许」。")
            AVCaptureDevice.requestAccess(for: .video) { granted in
                diag("requestAccess 回调 granted=\(granted) auth=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)")
                DispatchQueue.main.async { [weak self] in
                    enableIOSScreenCaptureDevices()
                    self?.refreshDevices()
                }
            }
        default:
            diag("auth 非未决定，直接刷新")
            refreshDevices()
        }
    }

    /// 插拔 iPad 时系统不一定发通知，轮询兜底
    private func startDevicePolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self, self.session == nil else { return }
            let found = MirrorController.externalVideoDevices()
            if found.count != self.devices.count {
                self.refreshDevices()
            }
        }
    }

    private func buildUI() {
        rootView.wantsLayer = true
        rootView.autoresizingMask = [.width, .height]

        // 顶部工具条
        devicePopup.target = self
        devicePopup.action = #selector(deviceChanged(_:))
        devicePopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        devicePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped(_:))
        refreshButton.bezelStyle = .rounded

        mirrorButton.target = self
        mirrorButton.action = #selector(toggleMirror(_:))
        mirrorButton.bezelStyle = .rounded
        mirrorButton.isEnabled = false

        zoomPopup.addItems(withTitles: ["适应窗口", "1:1 像素", "2× 放大"])
        zoomPopup.target = self
        zoomPopup.action = #selector(zoomChanged(_:))
        zoomPopup.selectItem(at: 0)

        castScreenPopup.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        for screen in NSScreen.screens { castScreenPopup.addItem(withTitle: screen.localizedName) }
        if NSScreen.screens.count > 1 { castScreenPopup.selectItem(at: 1) }
        else if !NSScreen.screens.isEmpty { castScreenPopup.selectItem(at: 0) }

        castButton.target = self
        castButton.action = #selector(castTapped(_:))
        castButton.bezelStyle = .rounded
        castButton.keyEquivalent = "f"
        castButton.keyEquivalentModifierMask = [.command, .shift]

        airplayButton.target = self
        airplayButton.action = #selector(airplayTapped(_:))
        airplayButton.bezelStyle = .rounded

        screenRecButton.target = self
        screenRecButton.action = #selector(screenRecTapped(_:))
        screenRecButton.bezelStyle = .rounded

        wirelessButton.target = self
        wirelessButton.action = #selector(wirelessTapped(_:))
        wirelessButton.bezelStyle = .rounded
        wirelessButton.keyEquivalent = "w"
        wirelessButton.keyEquivalentModifierMask = [.command, .shift]

        let topBar = NSStackView(views: [devicePopup, refreshButton, mirrorButton, zoomPopup, castScreenPopup, castButton, airplayButton, screenRecButton, wirelessButton])
        topBar.orientation = .horizontal
        topBar.spacing = 8
        topBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        topBar.translatesAutoresizingMaskIntoConstraints = false

        // 底部工具条
        recordButton.target = self
        recordButton.action = #selector(toggleRecord(_:))
        recordButton.bezelStyle = .rounded
        recordButton.keyEquivalent = "r"
        recordButton.keyEquivalentModifierMask = [.command]

        for c in RecordCodec.allCases() {
            codecPopup.addItem(withTitle: c.title)
        }
        codecPopup.selectItem(at: 0)
        codecPopup.target = self
        codecPopup.action = #selector(codecChanged(_:))

        audioCheck.state = .on
        monitorCheck.state = .on
        monitorCheck.target = self
        monitorCheck.action = #selector(monitorChanged(_:))

        snapshotButton.target = self
        snapshotButton.action = #selector(snapshotTapped(_:))
        snapshotButton.bezelStyle = .rounded
        snapshotButton.keyEquivalent = "s"
        snapshotButton.keyEquivalentModifierMask = [.command]

        folderButton.target = self
        folderButton.action = #selector(openFolder(_:))
        folderButton.bezelStyle = .rounded

        infoLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        recordLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        recordLabel.textColor = .systemRed

        let bottomBar = NSStackView(views: [recordButton, codecPopup, audioCheck, monitorCheck, snapshotButton, infoLabel, recordLabel, folderButton])
        bottomBar.orientation = .horizontal
        bottomBar.spacing = 8
        bottomBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        logLabel.font = NSFont.systemFont(ofSize: 11)
        logLabel.textColor = .tertiaryLabelColor
        logLabel.lineBreakMode = .byTruncatingTail
        logLabel.translatesAutoresizingMaskIntoConstraints = false

        previewView.translatesAutoresizingMaskIntoConstraints = false
        previewView.onSizeChanged = { [weak self] size in
            self?.pixelSize = size
            self?.updateInfoLabel()
        }
        previewView.onZoomChanged = { [weak self] z in
            guard let self else { return }
            let idx = z <= 0.75 ? 0 : (z < 1.6 ? 1 : 2)
            self.zoomPopup.selectItem(at: idx)
        }

        rootView.addSubview(topBar)
        rootView.addSubview(previewView)
        rootView.addSubview(bottomBar)
        rootView.addSubview(logLabel)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: rootView.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),

            previewView.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            previewView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            previewView.bottomAnchor.constraint(equalTo: logLabel.topAnchor, constant: -2),

            logLabel.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 12),
            logLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -12),
            logLabel.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -4),

            bottomBar.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])
    }

    private func log(_ message: String) {
        if Thread.isMainThread {
            logLabel.stringValue = message
        } else {
            DispatchQueue.main.async { self.logLabel.stringValue = message }
        }
    }

    private func updateInfoLabel() {
        var text = pixelSize.width >= 2 ? "\(Int(pixelSize.width)) × \(Int(pixelSize.height)) · \(String(format: "%.1f", measuredFPS)) fps"
            : "等待 iPad 画面…"
        if let r = recorder, r.isWriting {
            let size = fileSize(of: r.url)
            let dur = recordStartDate.map { Date().timeIntervalSince($0) } ?? 0
            text += "　|　录制中 \(humanTime(dur)) · \(humanBytes(size)) · \(r.codec.title)"
        }
        infoLabel.stringValue = text
        if let r = recorder, r.droppedFrames > 0 {
            recordLabel.stringValue = "● REC 丢帧 \(r.droppedFrames)"
        } else {
            recordLabel.stringValue = recorder == nil ? "" : "● REC"
        }
    }

    // MARK: 设备发现

    /// 采集端统一按 Float32 交错取声音：一条数据既喂给实时播放，也喂给录制通道
    static let monitorAudioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 48000.0,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]

    static func externalVideoDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = []
        if #available(macOS 14.0, *) {
            types = [.external, .continuityCamera]
        } else {
            types = [.externalUnknown]
        }
        var found: [AVCaptureDevice] = []
        // 关键：有线 iOS 设备在 AVFoundation 里是 muxed（音视频混合）类型，只查 .video 永远看不到它
        found += AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .muxed, position: .unspecified).devices
        found += AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
        // CMIO 兜底：CoreMediaIO 层能看到的有线 iPad 采集设备，按 UID 直接补进列表
        for uid in cmioDeviceUIDs() where !found.contains(where: { $0.uniqueID == uid }) {
            if let d = AVCaptureDevice(uniqueID: uid), d.hasMediaType(.video) || d.hasMediaType(.muxed) {
                found.append(d)
            }
        }
        if !found.isEmpty {
            return found.sorted { $0.localizedName < $1.localizedName }
        }
        // 兜底：有些系统版本把 iPad 采集设备归到别的类型，排除 Mac 自带摄像头后再看
        var broad: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) { broad.append(.continuityCamera) }
        if #available(macOS 14.0, *) { broad.append(.deskViewCamera) }
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: broad, mediaType: .video, position: .unspecified).devices
        return all.filter { $0.deviceType != .builtInWideAngleCamera }.sorted { $0.localizedName < $1.localizedName }
    }

    private static func externalAudioDevice() -> AVCaptureDevice? {
        var types: [AVCaptureDevice.DeviceType] = []
        if #available(macOS 14.0, *) {
            types = [.external]
        } else {
            types = [.externalUnknown]
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
        return discovery.devices.first
    }

    private func observeDeviceNotifications() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(deviceListChanged(_:)), name: .AVCaptureDeviceWasConnected, object: nil)
        center.addObserver(self, selector: #selector(deviceListChanged(_:)), name: .AVCaptureDeviceWasDisconnected, object: nil)
    }

    @objc private func deviceListChanged(_ note: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshDevices()
        }
    }

    @objc private func refreshTapped(_ sender: Any?) { refreshDevices() }

    func refreshDevices() {
        let found = MirrorController.externalVideoDevices()
        diag("refreshDevices → 找到 \(found.count) 个：\(found.map { $0.localizedName }.joined(separator: " / "))；auth=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)")
        let previousName = devices.indices.contains(devicePopup.indexOfSelectedItem)
            ? devices[max(0, devicePopup.indexOfSelectedItem)].localizedName : nil
        devices = found

        devicePopup.removeAllItems()
        if found.isEmpty {
            devicePopup.addItem(withTitle: "未检测到 iPad / 外接设备")
            devicePopup.isEnabled = false
            mirrorButton.isEnabled = false
            stopMirroring()
            log("没找到 iPad 画面源。请依次确认：① iPad 解锁并点「信任」；② 信任后必须拔掉线重新插一次（系统要等重插才发布采集设备）；③ 设置 → 隐私与安全性 → 摄像头 里勾上 ScreenLink。")
        } else {
            devicePopup.isEnabled = true
            mirrorButton.isEnabled = true
            for d in found { devicePopup.addItem(withTitle: d.localizedName) }
            let pick = found.firstIndex { $0.localizedName == previousName } ?? 0
            devicePopup.selectItem(at: pick)
            log("检测到画面源：" + found.map { $0.localizedName }.joined(separator: "、") + " —— 选中后点「开始镜像」。")
        }
    }

    @objc private func deviceChanged(_ sender: Any?) {
        // 正在镜像时切换设备，自动重连
        if session != nil {
            stopMirroring()
            startSelected()
        }
    }

    private func startSelected() {
        guard devices.indices.contains(devicePopup.indexOfSelectedItem) else { return }
        let device = devices[devicePopup.indexOfSelectedItem]
        ensureCameraAccess { granted in
            guard granted else {
                self.log("没有摄像头（采集设备）权限：系统设置 → 隐私与安全性 → 摄像头 → 勾选 ScreenLink，再回来重试。")
                return
            }
            self.startMirroring(with: device)
        }
    }

    private func ensureCameraAccess(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    // MARK: 采集会话

    private static func bestFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        var best: AVCaptureDevice.Format?
        var bestScore = 0.0
        for f in device.formats {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard d.width > 0, d.height > 0 else { continue }
            let pixels = Double(d.width) * Double(d.height)
            let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            // 像素数为王，帧率做次级权重
            let score = pixels * (1.0 + min(maxFPS, 60) / 600.0)
            if score > bestScore { bestScore = score; best = f }
        }
        return best
    }

    private func startMirroring(with device: AVCaptureDevice) {
        let newSession = AVCaptureSession()
        newSession.beginConfiguration()

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard newSession.canAddInput(input) else {
                throw Recorder.StartFailure(message: "无法接管该设备的视频输入")
            }
            newSession.addInput(input)

            // 选最高分辨率格式，并固定帧率（muxed 设备即有线 iPad：格式尺寸报 0，动帧率会把系统逼到降分辨率，故不干涉）
            if let format = MirrorController.bestFormat(for: device) {
                do {
                    try device.lockForConfiguration()
                    device.activeFormat = format
                    let ranges = format.videoSupportedFrameRateRanges
                    let target = min(ranges.map { $0.maxFrameRate }.max() ?? 30, 60)
                    if CMVideoFormatDescriptionGetDimensions(format.formatDescription).width > 0,
                       ranges.contains(where: { $0.minFrameRate <= target && target <= $0.maxFrameRate }) {
                        let dur = CMTime(value: 1, timescale: CMTimeScale(target.rounded()))
                        device.activeVideoMinFrameDuration = dur
                        device.activeVideoMaxFrameDuration = dur
                    }
                    device.unlockForConfiguration()
                } catch {
                    log("设置分辨率/帧率失败（继续用默认）：\(error.localizedDescription)")
                }
            }

            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            out.alwaysDiscardsLateVideoFrames = false
            out.setSampleBufferDelegate(self, queue: videoQueue)
            guard newSession.canAddOutput(out) else {
                throw Recorder.StartFailure(message: "无法添加视频输出")
            }
            newSession.addOutput(out)
            out.connection(with: .video)?.isEnabled = true

            var audio: AVCaptureAudioDataOutput?
            if device.hasMediaType(.muxed) {
                // 有线 iPad 是音视频混合设备：声音跟画面走同一个输入，直接在同一会话里取
                let aout = AVCaptureAudioDataOutput()
                aout.audioSettings = MirrorController.monitorAudioSettings
                aout.setSampleBufferDelegate(self, queue: audioQueue)
                if newSession.canAddOutput(aout) {
                    newSession.addOutput(aout)
                    aout.connection(with: .audio)?.isEnabled = true
                    audio = aout
                }
            }
            if audio == nil, let audioDevice = MirrorController.externalAudioDevice(),
               let audioInput = try? AVCaptureDeviceInput(device: audioDevice) {
                if newSession.canAddInput(audioInput) {
                    newSession.addInput(audioInput)
                    let aout = AVCaptureAudioDataOutput()
                    aout.audioSettings = MirrorController.monitorAudioSettings
                    aout.setSampleBufferDelegate(self, queue: audioQueue)
                    if newSession.canAddOutput(aout) {
                        newSession.addOutput(aout)
                        audio = aout
                    }
                }
            }

            newSession.commitConfiguration()
            newSession.startRunning()

            self.session = newSession
            self.currentDevice = device
            self.loggedNativeCheck = false
            self.videoOutput = out
            self.audioOutput = audio
            mirrorButton.title = "停止镜像"
            receivedFrame = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard let self, self.session?.isRunning == true, !self.receivedFrame else { return }
                self.log("会话已建立但还没收到画面：请解锁 iPad、保持屏幕常亮，并确认 iPad 上已点「信任」。")
            }
            let d = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let dur = device.activeVideoMaxFrameDuration
            let fpsNow = dur.value > 0 ? Int(dur.timescale / Int32(dur.value)) : 0
            log("已接入 \(device.localizedName)：\(d.width)×\(d.height) @ \(fpsNow)fps")
        } catch {
            newSession.commitConfiguration()
            log("启动失败：\(error.localizedDescription)")
        }
    }

    private func stopMirroring() {
        if isRecording { stopRecording() }
        if castWindow != nil { closeCast() }
        guard let s = session else { return }
        if s.isRunning { s.stopRunning() }
        audioMonitor.stop()
        audioMonitorWarned = false
        session = nil
        videoOutput = nil
        audioOutput = nil
        previewView.imageLayer.contents = nil
        previewView.pixelSize = .zero
        pixelSize = .zero
        latestBuffer = nil
        mirrorButton.title = "开始镜像"
        updateInfoLabel()
    }

    @objc private func toggleMirror(_ sender: Any?) {
        if session?.isRunning == true {
            stopMirroring()
            log("已停止镜像")
        } else {
            startSelected()
        }
    }

    @objc private func zoomChanged(_ sender: Any?) {
        switch zoomPopup.indexOfSelectedItem {
        case 0: previewView.zoom = 0
        case 1: previewView.zoom = 1
        default: previewView.zoom = 2
        }
    }

    // MARK: 采集回调

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            handleVideo(sampleBuffer)
        } else {
            handleAudio(sampleBuffer)
        }
    }

    /// 声音两条去处：录制通道 + Mac 实时播放
    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        recorder?.appendAudio(sampleBuffer)

        guard monitorCheck.state == .on else {
            audioMonitor.stop()
            return
        }
        if !audioMonitor.isReady && !audioMonitor.hasFailed {
            audioMonitor.start()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let e = self.audioMonitor.lastError {
                    self.log("声音播放启用失败：\(e)")
                } else {
                    self.log("声音从 Mac 播放中（iPad 自身被系统静音，这是 USB 音频路由的正常行为）")
                }
            }
        }
        audioMonitor.enqueue(sampleBuffer)
    }

    @objc private func monitorChanged(_ sender: Any?) {
        if monitorCheck.state == .off {
            audioMonitor.stop()
            log("已关闭 Mac 端声音播放")
        } else {
            log("已打开 Mac 端声音播放（下一帧音频生效）")
        }
    }

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        receivedFrame = true
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)

        let now = CACurrentMediaTime()
        frameStamps.append(now)
        frameStamps.removeAll { now - $0 > 1.5 }
        let fps = Double(frameStamps.count) / 1.5

        latestBuffer = buffer
        recorder?.appendVideo(sampleBuffer)

        if !loggedNativeCheck, let dev = currentDevice {
            loggedNativeCheck = true
            let native = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
            if Int(native.width) != w || Int(native.height) != h {
                let msg = "提示：系统当前给的是 \(w)×\(h)，设备原生格式为 \(native.width)×\(native.height)。"
                DispatchQueue.main.async { self.log(msg) }
            }
        }

        // 预览：每一帧都上屏（不再限流，否则看起来像"一帧帧截图"）
        if now - lastUIUpdate > 0.008 {
            lastUIUpdate = now
            DispatchQueue.main.async {
                let size = CGSize(width: w, height: h)
                if self.previewView.pixelSize != size {
                    self.previewView.pixelSize = size
                }
                self.previewView.imageLayer.contents = buffer
                if let cast = self.castView {
                    if cast.pixelSize != size { cast.pixelSize = size }
                    cast.imageLayer.contents = buffer
                }
            }
        }
        // 文字信息（帧率/丢帧）每秒刷几次就够
        if now - lastLabelUpdate > 0.3 {
            lastLabelUpdate = now
            DispatchQueue.main.async {
                self.measuredFPS = fps
                self.updateInfoLabel()
            }
        }
    }

    // MARK: 录制

    private var selectedCodec: RecordCodec {
        RecordCodec(rawValue: codecPopup.indexOfSelectedItem) ?? .hevcHigh
    }

    @objc private func codecChanged(_ sender: Any?) {}

    @objc private func toggleRecord(_ sender: Any?) {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard pixelSize.width >= 2, latestBuffer != nil else {
            log("还没有画面信号，先让 iPad 显示内容再点录制。")
            NSSound.beep()
            return
        }
        let fps = max(24, measuredFPS > 1 ? measuredFPS : 30)
        let size = pixelSize
        var codecs: [RecordCodec] = [selectedCodec]
        for c in RecordCodec.allCases() where c != selectedCodec { codecs.append(c) }

        let dir = recordingsDirectory()
        var lastError = ""
        for codec in codecs {
            let url = dir.appendingPathComponent("iPad 录屏 \(timestampName())\(codec.fileExtension)")
            let r = Recorder()
            do {
                try r.start(url: url, size: size, codec: codec, fps: fps, withAudio: audioCheck.state == .on)
                recorder = r
                recordStartDate = Date()
                recordButton.title = "■ 停止录制"
                recordLabel.stringValue = "● REC"
                startRecordTimer()
                log("开始录制：\(url.lastPathComponent)（\(codec.title)，\(Int(size.width))×\(Int(size.height))）")
                updateInfoLabel()
                return
            } catch {
                lastError = error.localizedDescription
                try? FileManager.default.removeItem(at: url)
                continue
            }
        }
        log("录制启动失败：\(lastError)")
    }

    var isRecordingActive: Bool { recorder != nil }

    func stopRecording(completion: (() -> Void)? = nil) {
        guard let r = recorder else { completion?(); return }
        recordTimer?.invalidate()
        recordTimer = nil
        recorder = nil
        recordStartDate = nil
        recordButton.title = "● 开始录制"
        recordLabel.stringValue = ""
        r.finish { url, error in
            DispatchQueue.main.async {
                if let url {
                    self.log("已保存：\(url.lastPathComponent) · \(humanBytes(fileSize(of: url)))")
                } else {
                    self.log("录制结束但有错误：\(error ?? "未知")")
                }
                self.updateInfoLabel()
                completion?()
            }
        }
    }

    private func startRecordTimer() {
        recordTimer?.invalidate()
        recordTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.updateInfoLabel()
        }
    }

    // MARK: 投屏

    @objc private func castTapped(_ sender: Any?) {
        if castWindow != nil { closeCast(); return }
        guard latestBuffer != nil else {
            log("还没有画面，先点「开始镜像」。")
            NSSound.beep()
            return
        }
        // 屏幕列表可能变了（插拔显示器/投影），每次点都重新取
        let screens = NSScreen.screens
        castScreenPopup.removeAllItems()
        for screen in screens { castScreenPopup.addItem(withTitle: screen.localizedName) }
        let wanted = min(max(0, castScreenPopup.indexOfSelectedItem), max(0, screens.count - 1))
        guard screens.indices.contains(wanted) else { log("没有可用屏幕"); return }
        let screen = screens[wanted]

        let win = CastWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        win.backgroundColor = .black
        win.isOpaque = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.level = .normal
        let v = PreviewView(frame: screen.frame)
        v.zoom = 0
        v.pixelSize = pixelSize
        v.imageLayer.contents = latestBuffer
        win.contentView = v
        win.setFrame(screen.frame, display: true)
        win.orderFrontRegardless()
        win.makeKey()

        castWindow = win
        castView = v
        castButton.title = "退出投屏"
        if escapeMonitor == nil {
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, self?.castWindow != nil else { return event }
                self?.closeCast()
                return nil
            }
        }
        log("已投屏到「\(screen.localizedName)」全屏显示，按 Esc 退出")
    }

    private func closeCast() {
        castView?.imageLayer.contents = nil
        castWindow?.orderOut(nil)
        castWindow = nil
        castView = nil
        castButton.title = "投屏到屏幕"
        log("已退出投屏")
    }

    // MARK: 录 Mac 屏幕（无线投屏用）

    @objc private func screenRecTapped(_ sender: Any?) {
        if screenRecorder != nil {
            stopScreenRecording()
            return
        }
        if isRecording {
            log("正在录 iPad，先点「停止录制」再录屏幕。")
            NSSound.beep()
            return
        }
        if #available(macOS 15.0, *) {
            startScreenRecording()
        } else {
            log("系统版本太低，录屏幕功能需要 macOS 15 以上。")
        }
    }

    @available(macOS 15.0, *)
    private func startScreenRecording() {
        // 不拿 preflight 当硬门槛（ad-hoc 签名下它常年返回 false），直接试，真没权限时系统会报错再引导
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
        let screens = NSScreen.screens
        let idx = min(max(0, castScreenPopup.indexOfSelectedItem), max(0, screens.count - 1))
        let targetID = screens.indices.contains(idx)
            ? (screens[idx].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            : nil
        let codec = selectedCodec
        let url = recordingsDirectory().appendingPathComponent("投屏录屏 \(timestampName()).mov")
        log("正在准备录屏…（第一次会弹权限框）")
        Task { [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let display = content.displays.first { $0.displayID == targetID } ?? content.displays.first
                guard let display else { throw Recorder.StartFailure(message: "系统没给出可录的显示器") }
                let rec = ScreenCastRecorder()
                rec.onEvent = { [weak self] msg in
                    DispatchQueue.main.async { self?.log(msg) }
                }
                try await rec.start(display: display, codec: codec, url: url)
                await MainActor.run {
                    self.screenRecorder = rec
                    self.screenRecStartDate = Date()
                    self.screenRecButton.title = "■ 停止录屏"
                    let name = screens.indices.contains(idx) ? screens[idx].localizedName : "屏幕"
                    self.log("正在录「\(name)」整块屏幕（含系统声音，\(codec.title)）→ \(url.lastPathComponent)　把系统录屏窗口最小化不影响录制")
                }
            } catch {
                await MainActor.run {
                    self.log("录屏启动失败：\(error.localizedDescription)")
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(u)
                    }
                }
            }
        }
    }

    private func stopScreenRecording() {
        guard #available(macOS 15.0, *), let rec = screenRecorder as? ScreenCastRecorder else {
            screenRecorder = nil
            screenRecButton.title = "● 录屏幕"
            return
        }
        let url = rec.url
        screenRecorder = nil
        screenRecStartDate = nil
        screenRecButton.title = "● 录屏幕"
        Task {
            await rec.stop()
            await MainActor.run { [weak self] in
                if let url {
                    self?.log("录屏已保存：\(url.lastPathComponent)")
                } else {
                    self?.log("录屏已停止")
                }
            }
        }
    }

    @objc private func wirelessTapped(_ sender: Any?) {
        if let r = receiver, r.isRunning {
            stopWireless()
        } else {
            startWireless()
        }
    }

    private func startWireless() {
        let rec = WirelessReceiver()
        rec.onLog = { [weak self] line in
            DispatchQueue.main.async { self?.log(line) }
        }
        rec.onExit = { [weak self] status in
            guard let self else { return }
            self.log("无线接收已结束（退出码 \(status)），录制文件在 \(recordingsDirectory().path)")
            self.receiver = nil
            self.wirelessButton.title = "无线接收"
        }
        let base = recordingsDirectory().appendingPathComponent("无线录屏 \(timestampName())").path
        do {
            try rec.start(mp4Base: URL(fileURLWithPath: base), resolution: "1920x1080", fps: 60)
            receiver = rec
            wirelessButton.title = "■ 停止接收"
            log("无线接收已开启：iPad 控制中心 →「屏幕镜像」→ 选「ScreenLink」。画面在接收窗口里，同时录到 \(base).1.H264.AAC.mp4；再点一次按钮即停止。")
        } catch {
            log("无线接收启动失败：\(error.localizedDescription)")
            NSSound.beep()
        }
    }

    private func stopWireless() {
        receiver?.stop()
        receiver = nil
        wirelessButton.title = "无线接收"
        log("无线接收已停止")
    }

    @objc private func airplayTapped(_ sender: Any?) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
        log("已打开「隔空投送与接力」：确认里面「隔空播放接收器」是开着的，然后在 iPad 控制中心点「屏幕镜像」并选中这台 Mac。注意 AirPlay 是压缩流，画质会降到 1080p 级、还带延迟。")
    }

    @objc private func snapshotTapped(_ sender: Any?) {
        guard let buffer = latestBuffer else {
            log("还没有画面，无法截图。")
            NSSound.beep()
            return
        }
        let ci = CIImage(cvPixelBuffer: buffer)
        let context = CIContext()
        guard let cg = context.createCGImage(ci, from: ci.extent) else {
            log("截图失败")
            return
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = NSSize(width: cg.width, height: cg.height)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            log("截图编码失败")
            return
        }
        let url = recordingsDirectory().appendingPathComponent("iPad 截图 \(timestampName()).png")
        do {
            try data.write(to: url)
            log("已截图：\(url.lastPathComponent)（\(cg.width)×\(cg.height) PNG）")
        } catch {
            log("截图写入失败：\(error.localizedDescription)")
        }
    }

    @objc private func openFolder(_ sender: Any?) {
        NSWorkspace.shared.open(recordingsDirectory())
    }

    func shutdown() {
        if screenRecorder != nil { stopScreenRecording() }
        if receiver != nil { stopWireless() }
        stopMirroring()
    }
}

extension RecordCodec {
    static func allCases() -> [RecordCodec] { [.hevcHigh, .hevcSmall, .proRes422HQ, .proRes4444] }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var controller: MirrorController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()

        let controller = MirrorController()
        self.controller = controller

        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w = min(1040, max(760, visible.width - 80))
        let h = min(760, max(520, visible.height - 80))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ScreenLink — iPad 有线投屏 / 无损级录屏"
        window.contentView = controller.rootView
        window.minSize = NSSize(width: 720, height: 460)
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller, controller.isRecordingActive else { return .terminateNow }
        controller.stopRecording {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 ScreenLink", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 ScreenLink", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 ScreenLink", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }
}

// MARK: - 入口

if CommandLine.arguments.contains("--selftest") {
    enableIOSScreenCaptureDevices()
    let size = CGSize(width: 2388, height: 1668)
    for codec in RecordCodec.allCases() {
        let url = recordingsDirectory().appendingPathComponent("_selftest_\(codec.rawValue).mov")
        try? FileManager.default.removeItem(at: url)
        let r = Recorder()
        do {
            try r.start(url: url, size: size, codec: codec, fps: 30, withAudio: false)
        } catch {
            print("\(codec.title)：启动失败 → \(error.localizedDescription)")
            continue
        }
        var pts = CMTime.zero
        for i in 0..<30 {
            if let sb = makeTestSampleBuffer(size: size, pts: pts, phase: i) { r.appendVideo(sb) }
            pts = CMTimeAdd(pts, CMTime(value: 1, timescale: 30))
        }
        let sem = DispatchSemaphore(value: 0)
        var resultURL: URL?
        var resultErr: String?
        r.finish { u, e in resultURL = u; resultErr = e; sem.signal() }
        sem.wait()
        if let u = resultURL {
            let asset = AVURLAsset(url: u)
            let track = asset.tracks(withMediaType: .video).first
            let dims = track?.naturalSize ?? .zero
            let secs = CMTimeGetSeconds(asset.duration)
            print("\(codec.title)：OK  \(Int(dims.width))×\(Int(dims.height))  时长 \(String(format: "%.2f", secs))s  体积 \(humanBytes(fileSize(of: u)))  → \(String(format: "%.1f", Double(fileSize(of: u)) * 8 / max(0.001, secs) / 1_000_000)) Mbps")
            try? FileManager.default.removeItem(at: u)
        } else {
            print("\(codec.title)：失败 → \(resultErr ?? "未知")")
        }
    }
    exit(0)
}

if CommandLine.arguments.contains("--probe") {
    enableIOSScreenCaptureDevices()
    print("摄像头权限：" + { () -> String in
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return "已授权"
        case .denied: return "已拒绝"
        case .restricted: return "受限"
        case .notDetermined: return "未决定"
        @unknown default: return "未知"
        }
    }())
    let vids = MirrorController.externalVideoDevices()
    print("视频源（\(vids.count)）：")
    for d in vids {
        let dims = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        print("  - \(d.localizedName) [\(d.deviceType.rawValue)] 当前 \(dims.width)x\(dims.height) 格式数 \(d.formats.count) 帧率 \(d.activeVideoMinFrameDuration.value)/\(d.activeVideoMinFrameDuration.timescale)")
        for f in d.formats {
            let fd = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let rs = f.videoSupportedFrameRateRanges.map { "\(Int($0.minFrameRate))-\(Int($0.maxFrameRate))" }.joined(separator: ",")
            print("      · \(fd.width)x\(fd.height) fps:\(rs)")
        }
    }
    let audioTypes: [AVCaptureDevice.DeviceType] = {
        if #available(macOS 14.0, *) { return [.external] }
        return [.externalUnknown]
    }()
    let auds = AVCaptureDevice.DiscoverySession(deviceTypes: audioTypes, mediaType: .audio, position: .unspecified).devices
    print("音频源（\(auds.count)）：")
    for d in auds { print("  - \(d.localizedName)") }
    exit(0)
}

let appDelegate = AppDelegate()
let application = NSApplication.shared
application.setActivationPolicy(.regular)
application.delegate = appDelegate
application.run()

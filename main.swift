//
//  LunoScreenLink —— iPad 有线投屏到 Mac（原生分辨率）+ 无损级录屏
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
import Carbon.HIToolbox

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
        NSLog("LunoScreenLink: 开启 iOS 屏幕采集设备失败 OSStatus %d", status)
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

/// 默认目录：~/Movies/LunoScreenLink
func defaultRecordingsDirectory() -> URL {
    let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
    return movies.appendingPathComponent("LunoScreenLink", isDirectory: true)
}

/// 当前录制目录（用户可以在界面上改到外置硬盘）
func recordingsDirectory() -> URL {
    var dir = defaultRecordingsDirectory()
    if let path = UserDefaults.standard.string(forKey: "recordingsDirectoryPath"), !path.isEmpty {
        let custom = URL(fileURLWithPath: path, isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: custom.path, isDirectory: &isDir), isDir.boolValue {
            dir = custom
        }
    }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func setRecordingsDirectory(_ url: URL) {
    if url.standardizedFileURL == defaultRecordingsDirectory().standardizedFileURL {
        UserDefaults.standard.removeObject(forKey: "recordingsDirectoryPath")
    } else {
        UserDefaults.standard.set(url.path, forKey: "recordingsDirectoryPath")
    }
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
    struct StartFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 一段文件。分段写：单段到时间或体积上限就收尾换下一段，进程被强杀最多丢最后一段
    final class Segment {
        let writer: AVAssetWriter
        let video: AVAssetWriterInput
        var audios: [AVAssetWriterInput] = []
        let url: URL
        var started = false
        /// 本段第一帧的原始时间戳（暂停会把时间轴压掉，重定时要以它为基准）
        var startPTS: CMTime = .invalid
        init(writer: AVAssetWriter, video: AVAssetWriterInput, url: URL) {
            self.writer = writer
            self.video = video
            self.url = url
        }
    }

    private let lock = NSLock()
    private(set) var url: URL?                                   // 第一段，兼容旧调用
    private(set) var codec: RecordCodec = .hevcHigh
    private(set) var droppedFrames = 0
    private(set) var appendError: String?
    private var size: CGSize = .zero
    private var fps: Double = 30
    private var audioTracks = 0
    private var micChannels = 1
    private var baseURL: URL?
    private var segmentIndex = 0
    private var current: Segment?
    private var allSegments: [Segment] = []
    private var segmentStart = Date()
    /// 暂停状态：暂停期间的帧直接丢，恢复后把时间轴压掉（成片里没有停顿的黑屏/静音段）
    private(set) var isPaused = false
    private var pausedAccum: CMTime = .zero
    private var pauseStartedAt: CMTime?
    /// 单段上限：10 分钟或 2GB，到任一个就先收尾换段（换段时最多少几帧）
    var segmentMaxSeconds: Double = 600
    var segmentMaxBytes: Int64 = 2 * 1024 * 1024 * 1024
    var onSegmentSaved: ((URL) -> Void)?

    var isWriting: Bool {
        lock.lock(); defer { lock.unlock() }
        return current?.writer.status == .writing
    }

    var currentSegmentURL: URL? { url }

    private static let colorProperties: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
    ]

    static func videoSettingsPublic(codec: RecordCodec, size: CGSize, fps: Double) throws -> [String: Any] {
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

    private func segmentURL(index: Int) -> URL {
        guard let base = baseURL, index > 0 else { return baseURL ?? url! }
        let name = base.deletingPathExtension().lastPathComponent + "-\(index + 1)"
        return base.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(base.pathExtension)
    }

    private func makeSegment(index: Int) throws -> Segment {
        let u = segmentURL(index: index)
        try? FileManager.default.removeItem(at: u)
        let w = try AVAssetWriter(outputURL: u, fileType: .mov)
        let vin = AVAssetWriterInput(mediaType: .video,
                                     outputSettings: try Recorder.videoSettingsPublic(codec: codec, size: size, fps: fps))
        vin.expectsMediaDataInRealTime = true
        guard w.canAdd(vin) else {
            throw StartFailure(message: "该编码在当前分辨率下不可用：\(codec.title)")
        }
        w.add(vin)

        var ais: [AVAssetWriterInput] = []
        for i in 0..<audioTracks {
            let ch = i == 1 ? max(1, micChannels) : 2
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48000.0,
                AVNumberOfChannelsKey: ch,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if w.canAdd(input) {
                w.add(input)
                ais.append(input)
            }
        }

        guard w.startWriting() else {
            throw StartFailure(message: w.error?.localizedDescription ?? "开始写文件失败")
        }
        let seg = Segment(writer: w, video: vin, url: u)
        seg.audios = ais
        return seg
    }

    /// 尝试用指定编码开一个 writer；失败会抛错，调用方可以换下一个编码重试。
    func start(url urlIn: URL, size: CGSize, codec: RecordCodec, fps: Double,
               withAudio: Bool, micTrack: Bool = false, micChannels: Int = 1) throws {
        lock.lock(); defer { lock.unlock() }
        guard size.width >= 2, size.height >= 2 else {
            throw StartFailure(message: "还没收到画面，无法开始录制")
        }
        guard Int(size.width) % 2 == 0, Int(size.height) % 2 == 0 else {
            throw StartFailure(message: "帧尺寸 \(Int(size.width))×\(Int(size.height)) 为奇数，编码器要求偶数分辨率")
        }

        self.size = size
        self.fps = fps
        self.codec = codec
        self.audioTracks = (withAudio ? 1 : 0) + (micTrack ? 1 : 0)
        self.micChannels = micChannels
        self.baseURL = urlIn
        self.url = urlIn
        self.segmentIndex = 0
        self.droppedFrames = 0
        self.appendError = nil
        self.allSegments = []
        self.isPaused = false
        self.pausedAccum = .zero
        self.pauseStartedAt = nil
        let seg = try makeSegment(index: 0)
        self.current = seg
        self.allSegments.append(seg)
        self.segmentStart = Date()
    }

    private func rolloverLocked() {
        guard let old = current else { return }
        old.video.markAsFinished()
        old.audios.forEach { $0.markAsFinished() }
        old.writer.finishWriting { [weak self] in
            if old.writer.status == .completed { self?.onSegmentSaved?(old.url) }
        }
        segmentIndex += 1
        // 新段从一开始算时间轴，之前累计的暂停时长不再参与（新段首帧自带新的基准）
        pausedAccum = .zero
        pauseStartedAt = isPaused ? CMClockGetTime(CMClockGetHostTimeClock()) : nil
        do {
            let next = try makeSegment(index: segmentIndex)
            allSegments.append(next)
            current = next
            segmentStart = Date()
        } catch {
            current = nil
            appendError = error.localizedDescription
        }
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !isPaused else { return }
        guard let seg = current, seg.writer.status == .writing else { return }
        let elapsed = Date().timeIntervalSince(segmentStart)
        let bytes = fileSize(of: seg.url)
        if elapsed > segmentMaxSeconds || bytes > segmentMaxBytes {
            rolloverLocked()
            guard let next = current, next.writer.status == .writing else { return }
            appendVideo(into: next, sampleBuffer)
            return
        }
        appendVideo(into: seg, sampleBuffer)
    }

    private func appendVideo(into seg: Segment, _ sampleBuffer: CMSampleBuffer) {
        if !seg.started {
            seg.startPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            // 时间轴从 0 开始（后面按"原始 PTS − 首帧 PTS − 累计暂停"重定时）
            seg.writer.startSession(atSourceTime: .zero)
            seg.started = true
        }
        guard seg.video.isReadyForMoreMediaData else {
            droppedFrames += 1
            return
        }
        let sb = retimed(sampleBuffer, seg: seg)
        if !seg.video.append(sb) {
            droppedFrames += 1
            if let e = seg.writer.error { appendError = e.localizedDescription }
        }
    }

    /// 把采集时间戳改写成"从 0 开始、且扣掉暂停时长"的时间轴，这样暂停不会在成片里留一段静止/静音
    private func retimed(_ sampleBuffer: CMSampleBuffer, seg: Segment) -> CMSampleBuffer {
        let base = seg.startPTS
        guard base.isValid, base.isNumeric else { return sampleBuffer }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return sampleBuffer }
        let offset = CMTimeAdd(base, pausedAccum)
        var newPTS = CMTimeSubtract(pts, offset)
        if !newPTS.isNumeric { return sampleBuffer }
        if newPTS < .zero { newPTS = .zero }

        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        var out: CMSampleBuffer?
        if count <= 1 {
            var timing = CMSampleTimingInfo(duration: duration,
                                            presentationTimeStamp: newPTS,
                                            decodeTimeStamp: .invalid)
            let st = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                           sampleBuffer: sampleBuffer,
                                                           sampleTimingEntryCount: 1,
                                                           sampleTimingArray: &timing,
                                                           sampleBufferOut: &out)
            if st == noErr, let out { return out }
            return sampleBuffer
        }
        // 音频这种一个 buffer 里塞很多帧的，要逐帧给时间戳
        let step = duration.isValid && duration.isNumeric
            ? CMTimeMultiplyByFloat64(duration, multiplier: 1.0 / Double(count))
            : CMTime(value: 1, timescale: 48000)
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(duration: step,
                                                                       presentationTimeStamp: newPTS,
                                                                       decodeTimeStamp: .invalid),
                                          count: count)
        for i in 1..<count {
            timings[i].presentationTimeStamp = CMTimeAdd(newPTS, CMTimeMultiply(step, multiplier: Int32(i)))
        }
        let st = timings.withUnsafeBufferPointer { buf -> OSStatus in
            guard let p = buf.baseAddress else { return -1 }
            return CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                          sampleBuffer: sampleBuffer,
                                                          sampleTimingEntryCount: count,
                                                          sampleTimingArray: p,
                                                          sampleBufferOut: &out)
        }
        if st == noErr, let out { return out }
        return sampleBuffer
    }

    /// 暂停 / 继续
    func setPaused(_ paused: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard paused != isPaused else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if paused {
            isPaused = true
            pauseStartedAt = now
        } else {
            if let s = pauseStartedAt {
                let d = CMTimeSubtract(now, s)
                if d.isNumeric, d > .zero { pausedAccum = CMTimeAdd(pausedAccum, d) }
            }
            pauseStartedAt = nil
            isPaused = false
        }
    }

    /// track 0 = iPad / 设备原声，track 1 = Mac 麦克风（讲解）
    func appendAudio(_ sampleBuffer: CMSampleBuffer, track: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        guard !isPaused else { return }
        guard let seg = current, seg.writer.status == .writing, seg.started, track < seg.audios.count else { return }
        let input = seg.audios[track]
        guard input.isReadyForMoreMediaData else { return }
        _ = input.append(retimed(sampleBuffer, seg: seg))
    }

    func finish(_ completion: @escaping ([URL], String?) -> Void) {
        lock.lock()
        let segs = allSegments
        let err = appendError
        current = nil
        allSegments = []
        lock.unlock()

        guard !segs.isEmpty else {
            completion([], err ?? "录制未正常开始")
            return
        }
        let group = DispatchGroup()
        let results = NSMutableArray()
        let resultLock = NSLock()
        for seg in segs {
            group.enter()
            seg.video.markAsFinished()
            seg.audios.forEach { $0.markAsFinished() }
            if seg.writer.status == .writing {
                seg.writer.finishWriting {
                    resultLock.lock()
                    if seg.writer.status == .completed { results.add(seg.url) }
                    resultLock.unlock()
                    group.leave()
                }
            } else {
                resultLock.lock()
                if seg.writer.status == .completed { results.add(seg.url) }
                resultLock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let urls = (results as? [URL]) ?? []
            completion(urls, urls.isEmpty ? (err ?? "写入未完成") : err)
        }
    }
}

// MARK: - 画面视图

// MARK: - 麦克风反听模式

/// 麦克风声音的两种去向：在 Mac 上放出来（监听）、录进第 2 条音轨（输出）
enum MicFeedback: Int, CaseIterable {
    case none = 0           // 不反听：麦克风完全不工作
    case listenOnly = 1     // 仅监听：只听，不录
    case outputOnly = 2     // 仅输出：只录，不听
    case listenAndOutput = 3 // 监听并输出：既听也录

    /// 要不要打开麦克风输入（除了「不反听」都要）
    var needsMic: Bool { self != .none }
    /// 要不要写进录制文件的第 2 条音轨
    var records: Bool { self == .outputOnly || self == .listenAndOutput }
    /// 要不要从 Mac 的输出设备放出来
    var plays: Bool { self == .listenOnly || self == .listenAndOutput }

    var title: String {
        switch self {
        case .none: return "不反听"
        case .listenOnly: return "仅监听"
        case .outputOnly: return "仅输出"
        case .listenAndOutput: return "监听并输出"
        }
    }

    var detail: String {
        switch self {
        case .none: return "麦克风不工作，只录设备原声"
        case .listenOnly: return "只有你能听到，不进录制文件"
        case .outputOnly: return "只录进第 2 条音轨，Mac 上不出声"
        case .listenAndOutput: return "你听得到，同时录进第 2 条音轨"
        }
    }
}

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

    /// 0…1，界面上有滑杆直接调
    var volume: Float = 1.0 {
        didSet { renderer.volume = max(0, min(1, volume)) }
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        if !attached {
            synchronizer.addRenderer(renderer)
            attached = true
        }
        renderer.volume = max(0, min(1, volume))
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
    /// 普通路径的图层（锐化放大 / DisplayLayer 不可用时用）
    let imageLayer = CALayer()
    /// 默认路径：系统视频图层。直接把帧丢给它，少一次内存拷贝，60fps 更稳、颜色交系统管
    private let videoLayer = AVSampleBufferDisplayLayer()
    private static let sharedContext = CIContext(options: [.cacheIntermediates: false])
    private let renderQueue = DispatchQueue(label: "screenlink.preview.render")
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var targetSize = CGSize.zero
    private var busy = false
    private(set) var displayLayerOK = true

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
    /// 画面旋转 90°（iPad 竖着用、或设备给的画面是横躺的时候按一下转正）
    var rotates: Bool = false {
        didSet {
            if oldValue != rotates {
                needsLayout = true
                UserDefaults.standard.set(rotates, forKey: "previewRotated")
            }
        }
    }
    var onSizeChanged: ((CGSize) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        videoLayer.videoGravity = .resize
        videoLayer.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        imageLayer.backgroundColor = NSColor.black.cgColor
        imageLayer.isHidden = true
        layer?.addSublayer(videoLayer)
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        let box = bounds
        // 旋转后画面在屏幕上的占位是"宽高互换"的
        let dispSize = (rotates && pixelSize.width >= 2)
            ? CGSize(width: pixelSize.height, height: pixelSize.width)
            : pixelSize
        var frame = box
        if dispSize.width >= 2, dispSize.height >= 2 {
            let backing = window?.backingScaleFactor ?? 2
            let scale: CGFloat
            if zoom <= 0 {
                scale = min(box.width / dispSize.width, box.height / dispSize.height)
            } else {
                scale = CGFloat(zoom) / backing
            }
            let w = dispSize.width * scale
            let h = dispSize.height * scale
            frame = CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
        }
        applyGeometry(to: videoLayer, frame: frame, rotated: rotates)
        applyGeometry(to: imageLayer, frame: frame, rotated: rotates)
        let backing = window?.backingScaleFactor ?? 2
        targetSize = CGSize(width: max(2, (frame.width * backing).rounded()),
                            height: max(2, (frame.height * backing).rounded()))
    }

    /// 把图层摆到 frame 里；需要旋转时用图层变换转 90°，bounding box 自动变成 frame 的宽高
    private func applyGeometry(to target: CALayer, frame: CGRect, rotated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if rotated {
            target.bounds = CGRect(x: 0, y: 0, width: frame.height, height: frame.width)
            target.transform = CATransform3DMakeRotation(.pi / 2, 0, 0, 1)
        } else {
            target.bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
            target.transform = CATransform3DIdentity
        }
        target.position = CGPoint(x: frame.midX, y: frame.midY)
        CATransaction.commit()
    }

    /// 把画面像素包成 DisplayLayer 能直接吃的 sample buffer（时间戳标成“立即显示”，避免按采集时钟排队）
    static func makeDisplayBuffer(_ buffer: CVPixelBuffer) -> CMSampleBuffer? {
        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                     formatDescriptionOut: &fmt)
        guard let fmt else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: fmt, sampleTiming: &timing,
                                                 sampleBufferOut: &sb)
        guard let sb else { return nil }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let raw = CFArrayGetValueAtIndex(arr, 0)
            let dict = unsafeBitCast(raw, to: CFMutableDictionary.self)
            let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()
            CFDictionarySetValue(dict, key, Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }

    func show(pixelBuffer: CVPixelBuffer, displayBuffer: CMSampleBuffer?, enhanced: Bool) {
        // 纯净窗口输出：喂同一份帧（没开窗时 feed 内部直接返回，零开销）
        if let buffer = displayBuffer {
            CleanWindowOutput.shared.feed(sampleBuffer: buffer)
        } else {
            CleanWindowOutput.shared.feed(pixelBuffer: pixelBuffer, format: nil)
        }

        if enhanced || !displayLayerOK {
            videoLayer.isHidden = true
            imageLayer.isHidden = false
            renderEnhanced(pixelBuffer)
            return
        }
        if videoLayer.status == .failed {
            displayLayerOK = false
            imageLayer.isHidden = false
            videoLayer.isHidden = true
            imageLayer.contents = pixelBuffer
            return
        }
        videoLayer.isHidden = false
        if !imageLayer.isHidden {
            imageLayer.isHidden = true
            imageLayer.contents = nil
        }
        guard let sb = displayBuffer else {
            displayLayerOK = false
            imageLayer.isHidden = false
            videoLayer.isHidden = true
            imageLayer.contents = pixelBuffer
            return
        }
        videoLayer.enqueue(sb)
    }

    private func renderEnhanced(_ buffer: CVPixelBuffer) {
        guard !busy, targetSize.width >= 2 else { return }
        busy = true
        let target = targetSize
        let rotated = rotates
        let context = PreviewView.sharedContext
        renderQueue.async { [weak self] in
            guard let self else { return }
            var img = CIImage(cvPixelBuffer: buffer)
            if rotated {
                img = img.transformed(by: CGAffineTransform(rotationAngle: .pi / 2))
                img = img.transformed(by: CGAffineTransform(translationX: -img.extent.origin.x,
                                                            y: -img.extent.origin.y))
            }
            let src = img
            let sx = target.width / src.extent.width
            let sy = target.height / src.extent.height
            var scaled = src
            if abs(1 - sx) > 0.01 || abs(1 - sy) > 0.01 {
                if let lanczos = CIFilter(name: "CILanczosScaleTransform", parameters: [
                    kCIInputImageKey: src,
                    kCIInputScaleKey: sx,
                    kCIInputAspectRatioKey: sx > 0 ? sy / sx : 1
                ])?.outputImage {
                    scaled = lanczos
                } else {
                    scaled = src.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                }
                if let sharp = CIFilter(name: "CISharpenLuminance", parameters: [
                    kCIInputImageKey: scaled,
                    kCIInputSharpnessKey: 0.45
                ])?.outputImage {
                    scaled = sharp
                }
            }
            let w = Int(target.width.rounded()), h = Int(target.height.rounded())
            let out = self.outputBuffer(width: w, height: h)
            let canvas = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
            if let out {
                context.render(scaled, to: out, bounds: canvas, colorSpace: CGColorSpaceCreateDeviceRGB())
            }
            DispatchQueue.main.async {
                if let out { self.imageLayer.contents = out }
                self.busy = false
            }
        }
    }

    private func outputBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let size = CGSize(width: width, height: height)
        if pool == nil || poolSize != size {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &p)
            pool = p
            poolSize = size
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess else { return nil }
        return out
    }

    /// 双击画面（主窗口里用来切换全屏看画面；全屏窗口里双击用来退出）
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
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
        p.arguments = ["-n", "LunoScreenLink", "-nh",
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
    private let micFeedbackLabel = NSTextField(labelWithString: "麦克风反听")
    private let micFeedback = NSSegmentedControl(labels: ["不反听", "仅监听", "仅输出", "监听并输出"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private let micPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let enhanceCheck = NSButton(checkboxWithTitle: "锐化放大", target: nil, action: nil)
    private let autoConvertCheck = NSButton(checkboxWithTitle: "录完询问是否转 H.264", target: nil, action: nil)
    private let snapshotButton = NSButton(title: "截图", target: nil, action: nil)
    private let folderButton = NSButton(title: "打开录制文件夹", target: nil, action: nil)
    private let castScreenPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let castButton = NSButton(title: "投屏到屏幕", target: nil, action: nil)
    private let airplayButton = NSButton(title: "AirPlay 无线", target: nil, action: nil)
    private let screenRecButton = NSButton(title: "● 录屏幕", target: nil, action: nil)
    private let pipButton = NSButton(title: "● 录屏+画中画", target: nil, action: nil)
    private let wirelessButton = NSButton(title: "无线接收", target: nil, action: nil)
    private let secondButton = NSButton(title: "第二台 iPad", target: nil, action: nil)
    private let updateButton = NSButton(title: "检查更新", target: nil, action: nil)
    private var receiver: WirelessReceiver?
    private var pipRecorder: Any?            // PiPScreenRecorder（macOS 15+）

    // v1.5 新增控件
    private let pauseButton = NSButton(title: "❚❚ 暂停录制", target: nil, action: nil)
    private let volumeLabel = NSTextField(labelWithString: "音量")
    private let volumeSlider = NSSlider(value: 1.0, minValue: 0, maxValue: 1.0, target: nil, action: nil)
    private let levelBar = NSProgressIndicator()
    private let levelLabel = NSTextField(labelWithString: "— dB")
    private let rotateButton = NSButton(title: "旋转画面", target: nil, action: nil)
    private let libraryButton = NSButton(title: "录制列表", target: nil, action: nil)
    private let cleanButton = NSButton(title: "输出纯净窗口", target: nil, action: nil)
    private let dirButton = NSButton(title: "录制目录…", target: nil, action: nil)
    private let pipCornerPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let pipSizeSlider = NSSlider(value: 0.34, minValue: 0.20, maxValue: 0.50, target: nil, action: nil)
    private let pipSizeLabel = NSTextField(labelWithString: "34%")
    private let pipPlaceButton = NSButton(title: "摆放小窗…", target: nil, action: nil)
    private var libraryWindow: RecordingLibraryWindow?
    private var pipPanel: PiPLayoutPanel?
    private var pipOrigin: CGPoint?
    private var lastLevelUpdate: CFTimeInterval = 0
    private var pauseBeganAt: Date?
    private var pausedTotal: TimeInterval = 0
    private var pipStartDate: Date?
    private var savedPresentationOptions: NSApplication.PresentationOptions?
    private var secondWindow: SecondMirrorWindow?
    private var autoConvertQueue: [URL] = []
    private var shuttingDown = false
    private let infoLabel = NSTextField(labelWithString: "未连接设备")
    private let recordLabel = NSTextField(labelWithString: "")
    private let logLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let previewView = PreviewView()
    /// 当前接的设备叫什么（iPhone / iPad / iPod / 设备），界面文案和文件命名都跟着它走
    private var deviceNoun = "设备"

    // 采集
    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var micOutput: AVCaptureAudioDataOutput?
    private var micChannels = 1
    private let audioMonitor = AudioMonitor()
    /// 麦克风反听的播放器：和设备原声分开一套，两路互不抢时间基
    private let micMonitor = AudioMonitor()
    /// 采集线程要读的模式（UI 控件状态只在主线程改，这里存一份给音频回调读）
    private var micFeedbackValue: MicFeedback = .none
    private var audioMonitorWarned = false
    private var devices: [AVCaptureDevice] = []
    // 无线：本机「隔空播放接收器」窗口（iPad 投屏到这台 Mac 时系统开的那个窗口）
    private var airPlayWindows: [SCWindow] = []
    private var airPlayCapture: Any?          // AirPlayWindowCapture（macOS 14+）
    private static let airPlayTagBase = 900   // 下拉框里 AirPlay 项从 900 起编号，和物理设备区分
    private(set) var latestBuffer: CVPixelBuffer?
    private var pixelSize = CGSize.zero
    private var lastFrameSize = CGSize.zero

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

    /// macOS 必须已获摄像头授权，iOS 屏幕采集设备才会被系统发布出来。
    /// 原则：**只有这台机器第一次装完第一次打开时才主动弹授权框**，之后启动一律安静，
    /// 真没权限就只在界面上说一句，等他点「刷新设备」/「开始镜像」时再弹。
    private func requestCameraThenRefresh() {
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        diag("请求阶段 auth=\(auth.rawValue) · 扫描 AirPlay 关闭")
        switch auth {
        case .authorized:
            refreshDevices(scanAirPlay: false)
        case .notDetermined:
            let askedBefore = UserDefaults.standard.bool(forKey: "didAskCamera")
            if askedBefore {
                diag("之前问过摄像头权限，启动阶段不再打扰")
                refreshDevices(scanAirPlay: false)
                log("还没拿到摄像头权限（系统把 iPad 屏幕采集设备算作摄像头）：点「刷新设备」会弹一次授权，允许后 iPad / iPhone 才会出现在列表里。")
            } else {
                UserDefaults.standard.set(true, forKey: "didAskCamera")
                log("正在请求摄像头权限（系统把 iPad 屏幕采集设备归类为摄像头），请点「允许」。")
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    diag("requestAccess 回调 granted=\(granted) auth=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)")
                    DispatchQueue.main.async { [weak self] in
                        enableIOSScreenCaptureDevices()
                        self?.refreshDevices(scanAirPlay: false)
                    }
                }
            }
        default:
            diag("auth 非未决定，直接刷新")
            refreshDevices(scanAirPlay: false)
            log("摄像头权限被拒了：系统设置 → 隐私与安全性 → 摄像头 → 勾选 LunoScreenLink，然后点「刷新设备」。")
        }
    }

    /// 插拔 iPad 时系统不一定发通知，轮询兜底
    private func startDevicePolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self, self.session == nil else { return }
            let found = MirrorController.externalVideoDevices()
            if found.count != self.devices.count {
                self.refreshDevices(scanAirPlay: false)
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

        pipButton.target = self
        pipButton.action = #selector(pipTapped(_:))
        pipButton.bezelStyle = .rounded

        secondButton.target = self
        secondButton.action = #selector(secondTapped(_:))
        secondButton.bezelStyle = .rounded

        updateButton.target = self
        updateButton.action = #selector(updateTapped(_:))
        updateButton.bezelStyle = .rounded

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
        // 麦克风反听：四选一（不反听 / 仅监听 / 仅输出 / 监听并输出）
        micFeedbackLabel.font = NSFont.systemFont(ofSize: 11)
        micFeedbackLabel.textColor = .secondaryLabelColor
        micFeedback.font = NSFont.systemFont(ofSize: 12)
        micFeedback.segmentStyle = .rounded
        for (i, mode) in MicFeedback.allCases.enumerated() {
            micFeedback.setWidth(i == 3 ? 92 : 66, forSegment: i)
            micFeedback.setToolTip("\(mode.title)：\(mode.detail)", forSegment: i)
            micFeedback.setEnabled(true, forSegment: i)
        }
        let savedFeedback = MicFeedback(rawValue: UserDefaults.standard.object(forKey: "micFeedback") as? Int ?? 0) ?? .none
        micFeedback.selectedSegment = savedFeedback.rawValue
        micFeedbackValue = savedFeedback
        micFeedback.target = self
        micFeedback.action = #selector(micFeedbackChanged(_:))
        micPopup.target = self
        micPopup.action = #selector(micDeviceChanged(_:))
        refreshMicPopup()
        enhanceCheck.state = .off
        autoConvertCheck.state = .on
        monitorCheck.target = self
        monitorCheck.action = #selector(monitorChanged(_:))
        enhanceCheck.target = self
        enhanceCheck.action = #selector(enhanceChanged(_:))

        snapshotButton.target = self
        snapshotButton.action = #selector(snapshotTapped(_:))
        snapshotButton.bezelStyle = .rounded
        snapshotButton.keyEquivalent = "s"
        snapshotButton.keyEquivalentModifierMask = [.command]

        // —— v1.5 第二条工具条 ——
        pauseButton.target = self
        pauseButton.action = #selector(pauseTapped(_:))
        pauseButton.bezelStyle = .rounded
        pauseButton.isEnabled = false

        volumeLabel.font = NSFont.systemFont(ofSize: 11)
        volumeLabel.textColor = .secondaryLabelColor
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged(_:))
        volumeSlider.isContinuous = true
        volumeSlider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        let savedVolume = UserDefaults.standard.object(forKey: "monitorVolume") as? Double ?? 1.0
        volumeSlider.doubleValue = min(max(savedVolume, 0), 1)
        audioMonitor.volume = Float(volumeSlider.doubleValue)
        micMonitor.volume = Float(volumeSlider.doubleValue)

        levelBar.style = .bar
        levelBar.isIndeterminate = false
        levelBar.minValue = 0
        levelBar.maxValue = 60
        levelBar.doubleValue = 0
        levelBar.controlSize = .small
        levelBar.widthAnchor.constraint(equalToConstant: 76).isActive = true
        levelBar.heightAnchor.constraint(equalToConstant: 10).isActive = true

        levelLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        levelLabel.textColor = .secondaryLabelColor
        levelLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true

        rotateButton.target = self
        rotateButton.action = #selector(rotateTapped(_:))
        rotateButton.bezelStyle = .rounded
        rotateButton.setButtonType(.pushOnPushOff)
        if UserDefaults.standard.bool(forKey: "previewRotated") {
            rotateButton.state = .on
            previewView.rotates = true
        }

        cleanButton.target = self
        cleanButton.action = #selector(cleanWindowTapped(_:))
        cleanButton.bezelStyle = .rounded
        cleanButton.toolTip = "开一个只有设备画面、没有任何按钮和日志的窗口，给 OBS「窗口采集」或会议软件「共享窗口」抓画面"

        libraryButton.target = self
        libraryButton.action = #selector(libraryTapped(_:))
        libraryButton.bezelStyle = .rounded

        dirButton.target = self
        dirButton.action = #selector(pickDirectory(_:))
        dirButton.bezelStyle = .rounded

        pipCornerPopup.addItems(withTitles: ["画中画：右下", "画中画：左下", "画中画：右上", "画中画：左上"])
        let savedCorner = UserDefaults.standard.object(forKey: "pipCorner") as? Int ?? 0
        pipCornerPopup.selectItem(at: min(max(savedCorner, 0), 3))
        pipCornerPopup.target = self
        pipCornerPopup.action = #selector(pipCornerChanged(_:))

        pipSizeSlider.target = self
        pipSizeSlider.action = #selector(pipSizeChanged(_:))
        pipSizeSlider.isContinuous = true
        pipSizeSlider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        let savedFraction = UserDefaults.standard.object(forKey: "pipWidthFraction") as? Double ?? 0.34
        pipSizeSlider.doubleValue = min(max(savedFraction, 0.20), 0.50)
        pipSizeLabel.stringValue = String(format: "%.0f%%", pipSizeSlider.doubleValue * 100)
        pipSizeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        pipSizeLabel.textColor = .secondaryLabelColor
        if let ox = UserDefaults.standard.object(forKey: "pipOriginX") as? Double,
           let oy = UserDefaults.standard.object(forKey: "pipOriginY") as? Double {
            pipOrigin = CGPoint(x: ox, y: oy)
        }

        pipPlaceButton.target = self
        pipPlaceButton.action = #selector(pipPlaceTapped(_:))
        pipPlaceButton.bezelStyle = .rounded

        folderButton.target = self
        folderButton.action = #selector(openFolder(_:))
        folderButton.bezelStyle = .rounded

        infoLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        recordLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        recordLabel.textColor = .systemRed

        logLabel.font = NSFont.systemFont(ofSize: 11)
        logLabel.textColor = .tertiaryLabelColor
        logLabel.lineBreakMode = .byTruncatingTail
        logLabel.translatesAutoresizingMaskIntoConstraints = false

        previewView.translatesAutoresizingMaskIntoConstraints = false
        previewView.onSizeChanged = { [weak self] size in
            self?.pixelSize = size
            self?.hintLabel.isHidden = size.width >= 2
            self?.updateInfoLabel()
        }
        previewView.onZoomChanged = { [weak self] z in
            guard let self else { return }
            let idx = z <= 0.75 ? 0 : (z < 1.6 ? 1 : 2)
            self.zoomPopup.selectItem(at: idx)
        }
        previewView.onDoubleClick = { [weak self] in
            self?.toggleFullscreenPreview()
        }
        applyDeviceNaming()

        applyGlyphs()

        // —— 卡片式布局：按用途分组，每组一张圆角卡，标题在卡内 ——
        let deviceCard = makeCard("设备", [devicePopup, refreshButton, mirrorButton])
        let displayCard = makeCard("画面", [zoomPopup, castScreenPopup, castButton])
        let wirelessCard = makeCard("无线 / 多设备", [wirelessButton, airplayButton, secondButton])
        let wholeScreenCard = makeCard("整屏录制", [screenRecButton, pipButton])

        let recordCard = makeCard("录制", [recordButton, codecPopup, snapshotButton, pauseButton])
        // 音频卡分两行：上行是「麦克风反听四选一 + 选麦克风」，下行是其余勾选
        let micRow = NSStackView(views: [micFeedbackLabel, micFeedback, micPopup])
        micRow.orientation = .horizontal
        micRow.spacing = 6
        micRow.alignment = .centerY
        micPopup.translatesAutoresizingMaskIntoConstraints = false
        micPopup.widthAnchor.constraint(equalToConstant: 190).isActive = true
        let audioChecksRow = NSStackView(views: [audioCheck, monitorCheck, enhanceCheck, autoConvertCheck])
        audioChecksRow.orientation = .horizontal
        audioChecksRow.spacing = 8
        audioChecksRow.alignment = .centerY
        let audioCol = NSStackView(views: [micRow, audioChecksRow])
        audioCol.orientation = .vertical
        audioCol.spacing = 6
        audioCol.alignment = .leading
        let audioCard = makeCard("音频", [audioCol])
        let volumeCard = makeCard("音量 · 电平", [volumeLabel, volumeSlider, levelBar, levelLabel])

        let pipCard = makeCard("画中画", [pipCornerPopup, pipPlaceButton, pipSizeSlider, pipSizeLabel])
        let outputCard = makeCard("画面与输出", [rotateButton, cleanButton, libraryButton, dirButton, folderButton])

        let row1 = makeRow([deviceCard, displayCard, wirelessCard, wholeScreenCard])
        let row2 = makeRow([recordCard, audioCard, volumeCard])
        let row3 = makeRow([pipCard, outputCard])

        // 预览：放进带描边的圆角容器里，和卡片视觉一致
        let previewBox = CardView()
        previewBox.cornerRadius = 12
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.addSubview(previewView)
        previewView.translatesAutoresizingMaskIntoConstraints = false

        // 没画面时在预览中央给一句提示，有画面就藏起来
        hintLabel.stringValue = "选好设备后点「开始镜像」"
        hintLabel.font = NSFont.systemFont(ofSize: 13)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.alignment = .center
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBox.addSubview(hintLabel)

        // 底栏：日志在左，状态居中，检查更新贴右侧
        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let footer = makeRow([logLabel, infoLabel, recordLabel, footerSpacer, updateButton])
        footer.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        logLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        logLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        infoLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(700), for: .horizontal)
        infoLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(700), for: .horizontal)

        rootView.addSubview(row1)
        rootView.addSubview(previewBox)
        rootView.addSubview(row2)
        rootView.addSubview(row3)
        rootView.addSubview(footer)

        NSLayoutConstraint.activate([
            row1.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 12),
            row1.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 12),
            row1.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -12),

            previewBox.topAnchor.constraint(equalTo: row1.bottomAnchor, constant: 10),
            previewBox.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 12),
            previewBox.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -12),
            previewBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),

            hintLabel.centerXAnchor.constraint(equalTo: previewBox.centerXAnchor),
            hintLabel.centerYAnchor.constraint(equalTo: previewBox.centerYAnchor),

            previewView.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 1),
            previewView.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 1),
            previewView.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -1),
            previewView.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -1),

            row2.topAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: 10),
            row2.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 12),
            row2.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -12),

            row3.topAnchor.constraint(equalTo: row2.bottomAnchor, constant: 8),
            row3.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 12),
            row3.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -12),

            footer.topAnchor.constraint(equalTo: row3.bottomAnchor, constant: 6),
            footer.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -10)
        ])
    }

    /// 一行卡片：左对齐排布，剩余空间留在右侧
    private func makeRow(_ cards: [NSView]) -> NSStackView {
        let row = NSStackView(views: cards)
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .top
        row.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        row.addArrangedSubview(spacer)
        return row
    }

    /// 一张卡：小标题 + 一排控件
    private func makeCard(_ title: String, _ views: [NSView]) -> NSView {
        let caption = NSTextField(labelWithString: title)
        caption.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        caption.textColor = .secondaryLabelColor

        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY

        let col = NSStackView(views: [caption, row])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 5
        col.translatesAutoresizingMaskIntoConstraints = false

        let box = CardView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 11),
            col.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -11),
            col.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
            col.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8)
        ])
        return box
    }

    /// 给按钮配图标和统一字号（原生 SF Symbols，深色浅色都跟系统走）
    private func applyGlyphs() {
        func glyph(_ button: NSButton, _ symbol: String) {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.font = NSFont.systemFont(ofSize: 12)
        }
        glyph(refreshButton, "arrow.clockwise")
        glyph(mirrorButton, "play.rectangle")
        glyph(castButton, "rectangle.on.rectangle")
        glyph(screenRecButton, "record.circle")
        glyph(pipButton, "pip")
        glyph(wirelessButton, "wifi")
        glyph(airplayButton, "airplayvideo")
        glyph(secondButton, "square.on.square")
        glyph(updateButton, "arrow.triangle.2.circlepath")
        glyph(recordButton, "record.circle.fill")
        glyph(snapshotButton, "camera")
        glyph(pauseButton, "pause.circle")
        glyph(rotateButton, "rotate.right")
        glyph(libraryButton, "list.bullet.rectangle")
        glyph(dirButton, "folder.badge.gearshape")
        glyph(folderButton, "folder")
        glyph(pipPlaceButton, "hand.draw")

        for popup in [devicePopup, zoomPopup, castScreenPopup, codecPopup, pipCornerPopup, micPopup] {
            popup.font = NSFont.systemFont(ofSize: 12)
        }
        for check in [audioCheck, monitorCheck, enhanceCheck, autoConvertCheck] {
            check.font = NSFont.systemFont(ofSize: 12)
        }
        for label in [pipSizeLabel, levelLabel] {
            label.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            label.textColor = .secondaryLabelColor
        }
        volumeLabel.font = NSFont.systemFont(ofSize: 11)
        volumeLabel.textColor = .secondaryLabelColor
        logLabel.font = NSFont.systemFont(ofSize: 11)
        logLabel.textColor = .secondaryLabelColor
        infoLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
    }

    func log(_ message: String) {
        if Thread.isMainThread {
            logLabel.stringValue = message
        } else {
            DispatchQueue.main.async { self.logLabel.stringValue = message }
        }
    }

    private func updateInfoLabel() {
        var text = pixelSize.width >= 2 ? "\(Int(pixelSize.width)) × \(Int(pixelSize.height)) · \(String(format: "%.1f", measuredFPS)) fps"
            : (deviceNoun == "设备" ? "等待画面…" : "等待 \(deviceNoun) 画面…")
        if let r = recorder, r.isWriting {
            let size = fileSize(of: r.url)
            let dur = recordDuration()
            if r.isPaused {
                text += "　|　已暂停（已录 \(humanTime(dur))）· \(humanBytes(size))"
            } else {
                text += "　|　录制中 \(humanTime(dur)) · \(humanBytes(size)) · \(r.codec.title)"
            }
        }
        if let pip = pipRecorder as? PiPScreenRecorder {
            let dur = pipStartDate.map { Date().timeIntervalSince($0) } ?? 0
            text += "　|　画中画录制中 \(humanTime(dur)) · \(humanBytes(fileSize(of: pip.url)))"
        }
        infoLabel.stringValue = text
        if let r = recorder, r.droppedFrames > 0 {
            recordLabel.stringValue = r.isPaused ? "❚❚ PAUSE" : "● REC 丢帧 \(r.droppedFrames)"
        } else {
            recordLabel.stringValue = recorder == nil ? "" : (r_isPaused() ? "❚❚ PAUSE" : "● REC")
        }
    }

    private func r_isPaused() -> Bool {
        recorder?.isPaused == true
    }

    /// 录制时长（扣掉暂停的部分）
    private func recordDuration() -> Double {
        guard let start = recordStartDate else { return 0 }
        var elapsed = Date().timeIntervalSince(start) - pausedTotal
        if let p = pauseBeganAt { elapsed -= Date().timeIntervalSince(p) }
        return max(0, elapsed)
    }

    /// 录制前/录制中的磁盘余量（字节）
    static func freeDiskBytes() -> Int64? {
        let dir = recordingsDirectory()
        let v = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let c = v?.volumeAvailableCapacityForImportantUsage { return c }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: dir.path),
           let free = attrs[.systemFreeSize] as? NSNumber { return free.int64Value }
        return nil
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

    /// 越小越可能是「真正能投屏的设备」：有线 iOS（muxed）> 外接 > 连续互通相机 > 桌上视角
    static func screenRank(_ d: AVCaptureDevice) -> Int {
        if d.hasMediaType(.muxed) { return 0 }
        switch d.deviceType {
        case .external, .externalUnknown: return 1
        case .continuityCamera: return 2
        case .deskViewCamera: return 3
        default: return 4
        }
    }

    /// 下拉框里给设备加个后缀，免得把「手机摄像头」当成投屏源
    static func displayTitle(for d: AVCaptureDevice) -> String {
        switch screenRank(d) {
        case 0, 1: return "\(d.localizedName)（可投屏）"
        case 2: return "\(d.localizedName)（手机摄像头，不是投屏）"
        case 3: return "\(d.localizedName)（桌上视角，不是投屏）"
        default: return d.localizedName
        }
    }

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
            return found.sorted {
                let ra = screenRank($0), rb = screenRank($1)
                return ra == rb ? $0.localizedName < $1.localizedName : ra < rb
            }
        }
        // 兜底：有些系统版本把 iPad 采集设备归到别的类型，排除 Mac 自带摄像头后再看
        var broad: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) { broad.append(.continuityCamera) }
        if #available(macOS 14.0, *) { broad.append(.deskViewCamera) }
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: broad, mediaType: .video, position: .unspecified).devices
        return all.filter { $0.deviceType != .builtInWideAngleCamera }.sorted { $0.localizedName < $1.localizedName }
    }

    static func externalAudioDevice() -> AVCaptureDevice? {
        var types: [AVCaptureDevice.DeviceType] = []
        if #available(macOS 14.0, *) {
            types = [.external]
        } else {
            types = [.externalUnknown]
        }
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
        return discovery.devices.first
    }

    /// 内置麦克风（macOS 14 起用 .microphone，之前用 .builtInMicrophone）
    static func builtInMicrophone() -> AVCaptureDevice? {
        var types: [AVCaptureDevice.DeviceType] = []
        if #available(macOS 14.0, *) {
            types = [.microphone]
        } else {
            types = [.builtInMicrophone]
        }
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified).devices
        if let d = found.first { return d }
        return AVCaptureDevice.default(for: .audio)
    }

    /// 所有可用的音频输入设备（内置麦克风 + USB 麦克风 + 声卡 / 虚拟设备），按名字排序
    static func audioInputDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = []
        if #available(macOS 14.0, *) {
            types = [.microphone, .external]
        } else {
            types = [.builtInMicrophone, .externalUnknown]
        }
        var seen = Set<String>()
        var out: [AVCaptureDevice] = []
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types,
                                                    mediaType: .audio,
                                                    position: .unspecified).devices
        for d in found where d.isConnected {
            if seen.insert(d.uniqueID).inserted { out.append(d) }
        }
        if let d = AVCaptureDevice.default(for: .audio), seen.insert(d.uniqueID).inserted {
            out.append(d)
        }
        return out.sorted { $0.localizedName.localizedStandardCompare($1.localizedName) == .orderedAscending }
    }

    /// 按用户选中的 uniqueID 取麦克风；id 为空 / 设备已拔掉就退回内置麦克风
    static func micDevice(for id: String?) -> AVCaptureDevice? {
        let target = (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !target.isEmpty,
           let picked = audioInputDevices().first(where: { $0.uniqueID == target }) {
            return picked
        }
        return builtInMicrophone()
    }

    /// 设备原生声道数（麦克风常见是 1 声道，按真实值建音轨才不会写失败）
    static func channelCount(of device: AVCaptureDevice) -> Int {
        for f in device.formats {
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(f.formatDescription)?.pointee {
                let ch = Int(asbd.mChannelsPerFrame)
                if ch > 0 { return max(1, min(2, ch)) }
            }
        }
        return 1
    }

    private func observeDeviceNotifications() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(deviceListChanged(_:)), name: .AVCaptureDeviceWasConnected, object: nil)
        center.addObserver(self, selector: #selector(deviceListChanged(_:)), name: .AVCaptureDeviceWasDisconnected, object: nil)
    }

    @objc private func deviceListChanged(_ note: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshDevices(scanAirPlay: false)
            self?.refreshMicPopup()
        }
    }

    /// 用户主动点「刷新设备」：这时候才允许弹权限框（摄像头没定就请求，屏幕录制没授权才提示）
    @objc private func refreshTapped(_ sender: Any?) {
        ensureCameraAccess { [weak self] granted in
            guard let self else { return }
            if !granted, AVCaptureDevice.authorizationStatus(for: .video) != .notDetermined {
                self.log("摄像头权限没给，「刷新设备」拿不到 iPad / iPhone：\(ScreenPermission.hint)（摄像头那一栏）")
            }
            self.refreshDevices()
        }
    }

    // MARK: 麦克风选择

    /// 把所有可用的音频输入设备填进下拉框（第一项是「自动」＝内置麦克风）
    func refreshMicPopup() {
        let saved = UserDefaults.standard.string(forKey: "micDeviceID") ?? ""
        micPopup.removeAllItems()
        micPopup.addItem(withTitle: "自动（内置麦克风）")
        micPopup.item(at: 0)?.representedObject = ""
        let list = MirrorController.audioInputDevices()
        for d in list {
            let ch = MirrorController.channelCount(of: d)
            micPopup.addItem(withTitle: ch > 1 ? "\(d.localizedName)（\(ch) 声道）" : d.localizedName)
            micPopup.item(at: micPopup.numberOfItems - 1)?.representedObject = d.uniqueID
        }
        var picked = 0
        if !saved.isEmpty {
            for i in 0..<micPopup.numberOfItems
            where (micPopup.item(at: i)?.representedObject as? String) == saved {
                picked = i
                break
            }
        }
        micPopup.selectItem(at: picked)
        if picked == 0, !saved.isEmpty {
            log("上次选的麦克风（\(saved)）现在不在了，先按内置麦克风走，插上后点「刷新设备」。")
        }
        UserDefaults.standard.set((micPopup.item(at: picked)?.representedObject as? String) ?? "",
                                  forKey: "micDeviceID")
        micPopup.isEnabled = micFeedbackValue.needsMic && !list.isEmpty
    }

    @objc private func micDeviceChanged(_ sender: Any?) {
        let id = (micPopup.selectedItem?.representedObject as? String) ?? ""
        UserDefaults.standard.set(id, forKey: "micDeviceID")
        let name = micPopup.titleOfSelectedItem ?? "自动（内置麦克风）"
        if id.isEmpty {
            log("麦克风源：自动（内置麦克风）。")
        } else {
            log("麦克风源：\(name)。")
        }
        if session != nil {
            log("当前这次镜像还在用上次选的设备，重开一次「开始镜像」就会切到新的麦克风。")
        }
    }

    @objc private func micFeedbackChanged(_ sender: Any?) {
        let mode = MicFeedback(rawValue: max(0, micFeedback.selectedSegment)) ?? .none
        micFeedbackValue = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "micFeedback")
        micPopup.isEnabled = mode.needsMic
        if !mode.plays { micMonitor.stop() }
        switch mode {
        case .none:
            log("麦克风反听：不反听 —— 麦克风不工作，只录设备原声。")
        case .listenOnly:
            log("麦克风反听：仅监听 —— 只有你在 Mac 上听得到，不进录制文件。建议戴耳机，外放会啸叫。")
        case .outputOnly:
            log("麦克风反听：仅输出 —— 只录进第 2 条音轨，Mac 上不播放。")
        case .listenAndOutput:
            log("麦克风反听：监听并输出 —— Mac 上听得到，同时录进第 2 条音轨。建议戴耳机，外放会啸叫。")
        }
        if session != nil {
            log("麦克风输入是在「开始镜像」时挂上去的，重开一次镜像才会按新模式走。")
        }
    }

    /// - Parameter scanAirPlay: 要不要顺带扫 AirPlay 接收窗口。扫描要走 ScreenCaptureKit，
    ///   没授权时系统会弹「想要录制你的屏幕和系统音频」，所以启动、轮询这些自动路径传 false，
    ///   只在用户点「刷新设备」这种主动动作里才 true。
    func refreshDevices(scanAirPlay: Bool = true) {
        let found = MirrorController.externalVideoDevices()
        diag("refreshDevices → 找到 \(found.count) 个：\(found.map { $0.localizedName }.joined(separator: " / "))；auth=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)")
        let previousName = devices.indices.contains(devicePopup.indexOfSelectedItem)
            ? devices[max(0, devicePopup.indexOfSelectedItem)].localizedName : nil
        devices = found

        devicePopup.removeAllItems()
        if found.isEmpty {
            devicePopup.addItem(withTitle: "未检测到 iPhone / iPad / 外接设备")
            devicePopup.isEnabled = false
            mirrorButton.isEnabled = false
            stopMirroring()
            log("没找到画面源。请依次确认：① iPhone / iPad 解锁并点「信任」；② 信任后必须拔掉线重新插一次（系统要等重插才发布采集设备）；③ 设置 → 隐私与安全性 → 摄像头 里勾上 LunoScreenLink。")
        } else {
            devicePopup.isEnabled = true
            mirrorButton.isEnabled = true
            for d in found { devicePopup.addItem(withTitle: MirrorController.displayTitle(for: d)) }
            let pick = found.firstIndex { $0.localizedName == previousName } ?? 0
            devicePopup.selectItem(at: pick)
            setDeviceNoun(found[pick].localizedName)
            log("检测到画面源：" + found.map { $0.localizedName }.joined(separator: "、") + " —— 选中后点「开始镜像」。")
        }
        if scanAirPlay {
            refreshAirPlayWindows()
        } else if #available(macOS 14.0, *) {
            // 自动路径一律不碰 ScreenCaptureKit，只放一条占位项，绝不弹权限框
            applyAirPlayWindows([])
        }
    }

    // MARK: AirPlay 接收窗口（无线）

    /// 异步扫一遍本机有没有「隔空播放接收器」窗口，扫到就挂到下拉框末尾
    private func refreshAirPlayWindows() {
        guard #available(macOS 14.0, *) else { return }
        AirPlayWindowCapture.candidates { [weak self] windows, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.log("没扫到 AirPlay 接收窗口：\(error)")
                    return
                }
                self.applyAirPlayWindows(windows)
            }
        }
    }

    @available(macOS 14.0, *)
    private func applyAirPlayWindows(_ windows: [SCWindow]) {
        airPlayWindows = windows
        // 先清掉上一轮加的 AirPlay 项（tag ≥ 900）
        var i = devicePopup.numberOfItems - 1
        while i >= 0 {
            if let item = devicePopup.item(at: i), item.tag >= MirrorController.airPlayTagBase {
                devicePopup.removeItem(at: i)
            }
            i -= 1
        }
        let selectedTag = devicePopup.item(at: devicePopup.indexOfSelectedItem)?.tag ?? 0
        let keepDeviceSelection = devicePopup.indexOfSelectedItem

        if windows.isEmpty {
            devicePopup.addItem(withTitle: "无线：未发现 AirPlay 接收窗口（iPad 投过来后点「刷新设备」）")
            devicePopup.lastItem?.tag = MirrorController.airPlayTagBase
            devicePopup.lastItem?.isEnabled = false
        } else {
            for (n, w) in windows.enumerated() {
                let title = "无线：本机 AirPlay 接收窗口 · \(Int(w.frame.width))×\(Int(w.frame.height))"
                devicePopup.addItem(withTitle: title)
                devicePopup.lastItem?.tag = MirrorController.airPlayTagBase + 1 + n
            }
        }

        // 设备项还在的话保持原来的选择，别被刷新打断
        if !devices.isEmpty, selectedTag < MirrorController.airPlayTagBase,
           keepDeviceSelection >= 0, keepDeviceSelection < devices.count {
            devicePopup.selectItem(at: keepDeviceSelection)
        } else if !windows.isEmpty {
            devicePopup.selectItem(at: devices.count + windows.count - 1)
        }

        devicePopup.isEnabled = !devices.isEmpty || !windows.isEmpty
        mirrorButton.isEnabled = !devices.isEmpty || !windows.isEmpty
        if let w = windows.first {
            diag("AirPlay 窗口 \(windows.count) 个，最大 \(Int(w.frame.width))×\(Int(w.frame.height)) owner=\(w.owningApplication?.bundleIdentifier ?? "?")")
        } else {
            diag("AirPlay 窗口 0 个")
        }
    }

    @objc private func deviceChanged(_ sender: Any?) {
        // 正在镜像时切换源，自动重连
        if session != nil || airPlayCapture != nil {
            stopMirroring()
            startSelected()
        }
    }

    private func startSelected() {
        let tag = devicePopup.item(at: devicePopup.indexOfSelectedItem)?.tag ?? 0
        if tag >= MirrorController.airPlayTagBase {
            startSelectedAirPlay(tag: tag)
            return
        }
        guard devices.indices.contains(devicePopup.indexOfSelectedItem) else { return }
        let device = devices[devicePopup.indexOfSelectedItem]
        ensureCameraAccess { granted in
            guard granted else {
                self.log("没有摄像头（采集设备）权限：系统设置 → 隐私与安全性 → 摄像头 → 勾选 LunoScreenLink，再回来重试。")
                return
            }
            self.startMirroring(with: device)
        }
    }

    // MARK: AirPlay 窗口镜像

    private func startSelectedAirPlay(tag: Int) {
        guard #available(macOS 14.0, *) else {
            log("抓本机 AirPlay 窗口需要 macOS 14 以上。")
            NSSound.beep()
            return
        }
        let idx = tag - MirrorController.airPlayTagBase - 1
        guard airPlayWindows.indices.contains(idx) else {
            log("AirPlay 窗口已经没了，点「刷新设备」重新找一次。")
            NSSound.beep()
            return
        }
        startAirPlay(with: airPlayWindows[idx])
    }

    @available(macOS 14.0, *)
    private func startAirPlay(with window: SCWindow) {
        stopMirroring()
        deviceNoun = "AirPlay"
        currentDevice = nil      // 无线源没有 AVCaptureDevice，别让「原生格式」那条提示误报
        let cap = AirPlayWindowCapture()
        cap.onLog = { [weak self] m in DispatchQueue.main.async { self?.log(m) } }
        cap.onSample = { [weak self] sb in
            guard let self else { return }
            self.videoQueue.async { self.handleVideo(sb) }
        }
        cap.onAudio = { [weak self] sb in
            guard let self else { return }
            self.recorder?.appendAudio(sb, track: 0)
            self.updateAudioLevel(sb)
        }
        airPlayCapture = cap
        mirrorButton.title = "停止镜像"
        receivedFrame = false
        let fps = 60
        let withAudio = audioCheck.state == .on

        cap.start(window: window, fps: fps, captureAudio: withAudio) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let size):
                    self.log("已接入本机 AirPlay 接收窗口：\(Int(size.width))×\(Int(size.height)) @ \(fps)fps。画面来自 iPad 的无线镜像流（发送端本身有压缩），但这里抓的是系统解码后的完整画面，录制不再二次损失。")
                    self.updateInfoLabel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                        guard let self, self.airPlayCapture != nil, !self.receivedFrame else { return }
                        self.log("窗口接上了但还没出帧：确认 iPad 正在镜像、画面不是静止黑屏；必要时点「刷新设备」重新选一次。")
                    }
                case .failure(let err):
                    self.log("接 AirPlay 窗口失败：\(err.localizedDescription)")
                    self.airPlayCapture = nil
                    self.mirrorButton.title = "开始镜像"
                    NSSound.beep()
                }
            }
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

    /// 按设备名判断这是 iPhone 还是 iPad（有线采集通两类设备都吃，文案不该一律写 iPad）
    private static func noun(for name: String?) -> String {
        guard let name, !name.isEmpty else { return "设备" }
        let lower = name.lowercased()
        if lower.contains("iphone") { return "iPhone" }
        if lower.contains("ipad") { return "iPad" }
        if lower.contains("ipod") { return "iPod" }
        return "设备"
    }

    private func setDeviceNoun(_ name: String?) {
        let next = MirrorController.noun(for: name)
        if next != deviceNoun {
            deviceNoun = next
            applyDeviceNaming()
        }
    }

    /// 界面文案 + 窗口标题随设备类型变（连 iPhone 就不再到处写 iPad）
    private func applyDeviceNaming() {
        let n = deviceNoun
        audioCheck.title = (n == "设备") ? "同时录设备声音" : "同时录 \(n) 声音"
        monitorCheck.title = (n == "设备") ? "在 Mac 上播放设备声音" : "在 Mac 上播放 \(n) 声音"
        secondButton.title = "第二台设备"
        if let win = rootView.window {
            win.title = (n == "设备")
                ? "LunoScreenLink \(UpdateChecker.currentVersion) — 有线投屏 / 无损级录屏"
                : "LunoScreenLink \(UpdateChecker.currentVersion) — \(n) 投屏 / 无损级录屏"
        }
        updateInfoLabel()
    }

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
        setDeviceNoun(device.localizedName)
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

            // 麦克风另开一条音频输入 → 独立音轨（讲课时后期能单独调人声）
            // 「仅监听」模式下麦克风也要接进来（只是不写进文件），所以判断看 needsMic
            var micOut: AVCaptureAudioDataOutput?
            if micFeedbackValue.needsMic {
                let chosenMic = MirrorController.micDevice(for: UserDefaults.standard.string(forKey: "micDeviceID"))
                if let mic = chosenMic,
                   let micInput = try? AVCaptureDeviceInput(device: mic),
                   newSession.canAddInput(micInput) {
                    newSession.addInput(micInput)
                    let mch = MirrorController.channelCount(of: mic)
                    micChannels = mch
                    log("麦克风音轨来源：\(mic.localizedName)（\(mch) 声道）")
                    let mout = AVCaptureAudioDataOutput()
                    mout.audioSettings = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48000.0,
                        AVNumberOfChannelsKey: mch,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ]
                    mout.setSampleBufferDelegate(self, queue: audioQueue)
                    if newSession.canAddOutput(mout) {
                        newSession.addOutput(mout)
                        mout.connection(with: .audio)?.isEnabled = true
                        micOut = mout
                    }
                } else {
                    log("没找到可用的麦克风，本次只录 iPad 原声（检查 系统设置 → 隐私与安全性 → 麦克风）。")
                }
            }

            newSession.commitConfiguration()
            newSession.startRunning()

            self.session = newSession
            self.currentDevice = device
            self.loggedNativeCheck = false
            self.videoOutput = out
            self.audioOutput = audio
            self.micOutput = micOut
            mirrorButton.title = "停止镜像"
            receivedFrame = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard let self, self.session?.isRunning == true, !self.receivedFrame else { return }
                self.log("会话已建立但还没收到画面：请解锁 \(self.deviceNoun)、保持屏幕常亮，并确认 \(self.deviceNoun) 上已点「信任」。")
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
        if pipRecorder != nil { stopPiP() }
        if castWindow != nil { closeCast() }
        if #available(macOS 14.0, *), let cap = airPlayCapture as? AirPlayWindowCapture {
            cap.stop()
        }
        airPlayCapture = nil
        guard let s = session else { return }
        if s.isRunning { s.stopRunning() }
        audioMonitor.stop()
        micMonitor.stop()
        audioMonitorWarned = false
        session = nil
        videoOutput = nil
        audioOutput = nil
        micOutput = nil
        previewView.pixelSize = .zero
        pixelSize = .zero
        lastFrameSize = .zero
        latestBuffer = nil
        mirrorButton.title = "开始镜像"
        updateInfoLabel()
    }

    @objc private func toggleMirror(_ sender: Any?) {
        if session?.isRunning == true || airPlayCapture != nil {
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
        } else if let mic = micOutput, output === mic {
            handleMic(sampleBuffer)
        } else {
            handleAudio(sampleBuffer)
        }
    }

    /// 麦克风：去向由「麦克风反听」四选一决定 —— 录进第 2 条音轨（输出）/ 从 Mac 放出来（监听）
    private func handleMic(_ sampleBuffer: CMSampleBuffer) {
        let mode = micFeedbackValue
        guard mode.needsMic else {
            micMonitor.stop()
            return
        }
        if mode.records {
            recorder?.appendAudio(sampleBuffer, track: 1)
        }
        guard mode.plays else {
            micMonitor.stop()
            return
        }
        if !micMonitor.isReady && !micMonitor.hasFailed {
            micMonitor.start()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let e = self.micMonitor.lastError {
                    self.log("麦克风监听启动失败：\(e)")
                } else {
                    self.log("麦克风监听已开：声音从 Mac 输出设备放出来，戴耳机听，外放会啸叫")
                }
            }
        }
        micMonitor.enqueue(sampleBuffer)
    }

    /// 设备原声：录制第 1 条音轨 + Mac 实时播放 + 画中画录制
    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        recorder?.appendAudio(sampleBuffer, track: 0)
        (pipRecorder as? PiPScreenRecorder)?.appendPadAudio(sampleBuffer)
        updateAudioLevel(sampleBuffer)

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
                    self.log("声音从 Mac 播放中（\(deviceNoun) 自身被系统静音，这是 USB 音频路由的正常行为）")
                }
            }
        }
        audioMonitor.enqueue(sampleBuffer)
    }

    /// 音频电平表：看峰值 dBFS，防止 iPad 音量拉爆了录成失真
    private func updateAudioLevel(_ sampleBuffer: CMSampleBuffer) {
        let now = CACurrentMediaTime()
        guard now - lastLevelUpdate > 0.06 else { return }
        lastLevelUpdate = now
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                                 totalLengthOut: &length, dataPointerOut: &pointer)
        guard status == noErr, let pointer, length >= 4 else { return }
        let count = length / 4
        let samples = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
        var peak: Float = 0
        var i = 0
        while i < count {
            let v = abs(samples[i])
            if v > peak { peak = v }
            i += 1
        }
        let db = 20 * log10(Double(max(peak, 0.000_001)))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let clamped = min(max(db, -60), 0)
            self.levelBar.doubleValue = clamped + 60
            if peak < 0.000_01 {
                self.levelLabel.stringValue = "— dB"
                self.levelLabel.textColor = .secondaryLabelColor
            } else {
                self.levelLabel.stringValue = String(format: "%.0f dB", db)
                self.levelLabel.textColor = db > -1 ? .systemRed : (db > -6 ? .systemOrange : .secondaryLabelColor)
            }
        }
    }

    @objc private func monitorChanged(_ sender: Any?) {        if monitorCheck.state == .off {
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

        // 竖屏 / 横屏自动适配：设备的画面尺寸一变（iPad 转了方向），预览和窗口布局立刻跟着变
        let frameSize = CGSize(width: w, height: h)
        if frameSize != lastFrameSize {
            let previous = lastFrameSize
            lastFrameSize = frameSize
            let isPortrait = h > w
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if previous.width >= 2 {
                    let shape = isPortrait ? "竖屏" : "横屏"
                    self.log("画面尺寸变为 \(w) × \(h)（\(shape)），预览已自动适配。若方向是横躺的，点「旋转画面」转正。")
                    // 设备已经把方向翻好了，手动旋转就别再叠一层
                    if (isPortrait && self.previewView.rotates) || (!isPortrait && self.previewView.rotates && previous.height > previous.width) {
                        self.previewView.rotates = false
                        self.castView?.rotates = false
                        self.rotateButton.state = .off
                    }
                } else {
                    self.log("收到画面：\(w) × \(h)")
                }
            }
        }

        if !loggedNativeCheck, let dev = currentDevice {
            loggedNativeCheck = true
            let native = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
            if Int(native.width) != w || Int(native.height) != h {
                let msg = "提示：系统当前给的是 \(w)×\(h)，设备原生格式为 \(native.width)×\(native.height)。"
                DispatchQueue.main.async { self.log(msg) }
            }
        }

        // 预览：每个画面像素包成一次 sample buffer，两条渲染路径共用
        if now - lastUIUpdate > 0.008 {
            lastUIUpdate = now
            let displayBuffer = PreviewView.makeDisplayBuffer(buffer)
            let enhanced = enhanceCheck.state == .on
            DispatchQueue.main.async {
                let size = CGSize(width: w, height: h)
                if self.previewView.pixelSize != size {
                    self.previewView.pixelSize = size
                }
                self.previewView.show(pixelBuffer: buffer, displayBuffer: displayBuffer, enhanced: enhanced)
                if let cast = self.castView {
                    if cast.pixelSize != size { cast.pixelSize = size }
                    cast.show(pixelBuffer: buffer, displayBuffer: displayBuffer, enhanced: enhanced)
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
            log("还没有画面信号，先让 \(deviceNoun) 显示内容再点录制。")
            NSSound.beep()
            return
        }
        if let free = MirrorController.freeDiskBytes(), free < 1_500_000_000 {
            log("磁盘只剩 \(humanBytes(free))，先腾出空间再录（至少留 1.5GB），否则可能录到一半写满。")
            NSSound.beep()
            return
        }
        let micOn = micFeedbackValue.records && micOutput != nil
        if micFeedbackValue.records && micOutput == nil {
            log("这次会话没接上麦克风（需要在「开始镜像」之前把「麦克风反听」设成会用到麦克风的模式），本次只录 \(deviceNoun) 原声。")
        }
        let fps = max(24, measuredFPS > 1 ? measuredFPS : 30)
        let size = pixelSize
        var codecs: [RecordCodec] = [selectedCodec]
        for c in RecordCodec.allCases() where c != selectedCodec { codecs.append(c) }

        let dir = recordingsDirectory()
        var lastError = ""
        for codec in codecs {
            let url = dir.appendingPathComponent("\(deviceNoun) 录屏 \(timestampName())\(codec.fileExtension)")
            let r = Recorder()
            do {
                try r.start(url: url, size: size, codec: codec, fps: fps,
                            withAudio: audioCheck.state == .on,
                            micTrack: micOn, micChannels: micChannels)
                r.onSegmentSaved = { [weak self] u in
                    DispatchQueue.main.async { self?.log("分段已收尾：\(u.lastPathComponent)") }
                }
                recorder = r
                recordStartDate = Date()
                pauseBeganAt = nil
                pausedTotal = 0
                recordButton.title = "■ 停止录制"
                recordLabel.stringValue = "● REC"
                pauseButton.title = "❚❚ 暂停录制"
                pauseButton.isEnabled = true
                startRecordTimer()
                let tracks = (audioCheck.state == .on ? 1 : 0) + (micOn ? 1 : 0)
                log("开始录制：\(url.lastPathComponent)（\(codec.title)，\(Int(size.width))×\(Int(size.height))，音轨 \(tracks) 条）")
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

    /// 除了录制之外还有没有别的任务在跑（无线接收 / 投屏 / 第二台设备 / 画中画 / 整屏录制 / AirPlay 抓窗口）
    var hasActiveTasks: Bool {
        receiver != nil || pipRecorder != nil || screenRecorder != nil
            || secondWindow != nil || castWindow != nil || airPlayCapture != nil
    }
    var isRecordingPaused: Bool { recorder?.isPaused == true }

    func stopRecording(completion: (() -> Void)? = nil) {
        guard let r = recorder else { completion?(); return }
        recordTimer?.invalidate()
        recordTimer = nil
        recorder = nil
        recordStartDate = nil
        pauseBeganAt = nil
        pausedTotal = 0
        recordButton.title = "● 开始录制"
        pauseButton.title = "❚❚ 暂停录制"
        pauseButton.isEnabled = false
        recordLabel.stringValue = ""
        let convert = autoConvertCheck.state == .on
        r.finish { urls, error in
            DispatchQueue.main.async {
                if urls.isEmpty {
                    self.log("录制结束但有错误：\(error ?? "未知")")
                } else {
                    let total = urls.reduce(Int64(0)) { $0 + fileSize(of: $1) }
                    let names = urls.count == 1 ? urls[0].lastPathComponent
                        : "\(urls[0].lastPathComponent) 等 \(urls.count) 段"
                    self.log("已保存：\(names) · \(humanBytes(total))")
                    if convert { self.askConvert(urls) }
                }
                self.updateInfoLabel()
                completion?()
            }
        }
    }

    /// 录完问一句要不要转：转了就另存一份通用 H.264 MP4，原始 .mov 保留
    private func askConvert(_ urls: [URL]) {
        if shuttingDown {
            log("程序正在退出，跳过转码询问（原始文件已保存）。")
            return
        }
        let alert = NSAlert()
        if urls.count == 1 {
            alert.messageText = "要把「\(urls[0].lastPathComponent)」转成通用 mp4 吗？"
        } else {
            alert.messageText = "要把这 \(urls.count) 段录屏合并成一条 mp4 吗？"
        }
        let mergeHint = urls.count > 1 ? "这 \(urls.count) 段会按顺序拼成一条完整视频，" : ""
        alert.informativeText = "原始 .mov 会保留，另转一份 H.264 + AAC 的 mp4——发微信、进剪映、投稿都不会被挑编码。" + mergeHint + "转码在后台跑，可以继续用别的功能。"
        alert.addButton(withTitle: "转成 mp4")
        alert.addButton(withTitle: "这次不用")
        alert.addButton(withTitle: "以后都不问")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            autoConvert(urls)
        case .alertThirdButtonReturn:
            autoConvertCheck.state = .off
            log("以后录完不再询问转码（想恢复就勾上「录完询问是否转 H.264」）。")
        default:
            log("已跳过转码，原始文件保留。")
        }
    }

    /// 转一份 H.264 MP4（HEVC .mov 发微信 / 投稿常被拒）。
    /// 分段录制的话，顺便把同一次录制的所有段合并成一条，只出一个 mp4。
    private func autoConvert(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count > 1, let group = Transcoder.mergeGroup(urls) {
            let dst = group.files[0].deletingLastPathComponent()
                .appendingPathComponent(group.baseName)
                .appendingPathExtension("mp4")
            log("正在后台合并 \(group.files.count) 段并转 H.264：\(dst.lastPathComponent)（原 .mov 全部保留）")
            Transcoder.transcode(sources: group.files, destination: dst) { [weak self] out, err in
                guard let self else { return }
                if let out {
                    self.log("合并完成：\(out.lastPathComponent) · \(group.files.count) 段合成一条 · \(humanBytes(fileSize(of: out)))")
                } else {
                    self.log("合并转码失败（原 .mov 仍在，可单独转）：\(err ?? "未知")")
                }
            }
            return
        }
        for src in urls {
            let dst = src.deletingPathExtension().appendingPathExtension("mp4")
            log("正在后台转 H.264：\(dst.lastPathComponent)（原文件保留，可以继续用）")
            Transcoder.transcode(source: src, destination: dst) { [weak self] out, err in
                guard let self else { return }
                if let out {
                    self.log("转码完成：\(out.lastPathComponent) · \(humanBytes(fileSize(of: out)))")
                } else {
                    self.log("转码失败（原文件仍在）：\(err ?? "未知")")
                }
            }
        }
    }

    /// 手动合并选中/已记录的多段（菜单与库面板共用）：只转码不删原文件
    func mergeSegments(_ urls: [URL]) {
        guard urls.count > 1 else {
            log("至少要选 2 段才能合并。")
            return
        }
        guard let group = Transcoder.mergeGroup(urls) else {
            log("这些文件不是同一次录制的分段（基名 + -2 / -3 …），没有合并。")
            return
        }
        let dst = group.files[0].deletingLastPathComponent()
            .appendingPathComponent(group.baseName)
            .appendingPathExtension("mp4")
        log("开始合并 \(group.files.count) 段 → \(dst.lastPathComponent)（原 .mov 保留）")
        Transcoder.transcode(sources: group.files, destination: dst) { [weak self] out, err in
            guard let self else { return }
            if let out {
                self.log("合并完成：\(out.lastPathComponent) · \(group.files.count) 段 · \(humanBytes(fileSize(of: out)))")
            } else {
                self.log("合并失败：\(err ?? "未知")")
            }
        }
    }

    private func startRecordTimer() {
        recordTimer?.invalidate()
        recordTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.updateInfoLabel()
            // 磁盘保护：录制中余量见底就自动收尾，避免写满系统盘
            if self.recorder != nil, let free = MirrorController.freeDiskBytes(), free < 400_000_000 {
                self.log("磁盘只剩 \(humanBytes(free))，已自动停止录制并收尾文件。")
                self.stopRecording()
            }
            if self.pipRecorder != nil, let free = MirrorController.freeDiskBytes(), free < 400_000_000 {
                self.log("磁盘只剩 \(humanBytes(free))，已自动停止画中画录制。")
                self.stopPiP()
            }
        }
    }

    // MARK: 暂停 / 音量 / 旋转 / 录制目录 / 录制列表 / 画中画布局

    @objc private func pauseTapped(_ sender: Any?) {
        togglePause()
    }

    func togglePause() {
        guard let r = recorder else {
            log("还没在录制，先点「开始录制」。")
            return
        }
        let next = !r.isPaused
        r.setPaused(next)
        if next {
            pauseBeganAt = Date()
            pauseButton.title = "▶︎ 继续录制"
            recordButton.isEnabled = true
            log("录制已暂停（这一段不会出现在成片里，继续后无缝接着录）。")
        } else {
            if let p = pauseBeganAt { pausedTotal += Date().timeIntervalSince(p) }
            pauseBeganAt = nil
            pauseButton.title = "❚❚ 暂停录制"
            log("已继续录制。")
        }
        updateInfoLabel()
    }

    @objc private func volumeChanged(_ sender: Any?) {
        let v = volumeSlider.doubleValue
        audioMonitor.volume = Float(v)
        micMonitor.volume = Float(v)   // 麦克风监听跟同一个滑杆走，滑到头也不会超过 100%
        UserDefaults.standard.set(v, forKey: "monitorVolume")
        volumeLabel.stringValue = v >= 0.999 ? "音量 100%" : String(format: "音量 %.0f%%", v * 100)
    }

    @objc private func rotateTapped(_ sender: Any?) {
        let on = rotateButton.state == .on
        previewView.rotates = on
        castView?.rotates = on
        log(on ? "画面已旋转 90°（下次启动会记住）。" : "画面已恢复原始方向。")
    }

    @objc private func cleanWindowTapped(_ sender: Any?) {
        CleanWindowOutput.shared.toggle()
        syncCleanWindowUI()
    }

    func cleanWindowFromMenu() {
        CleanWindowOutput.shared.toggle()
        syncCleanWindowUI()
    }

    func syncCleanWindowUI() {
        let on = CleanWindowOutput.shared.isOn
        cleanButton.title = on ? "■ 收起纯净窗口" : "输出纯净窗口"
        cleanButton.state = on ? .on : .off
    }

    @objc private func libraryTapped(_ sender: Any?) {
        if libraryWindow == nil { libraryWindow = RecordingLibraryWindow() }
        libraryWindow?.show()
    }

    @objc private func pickDirectory(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "用这个文件夹"
        panel.message = "选一个保存录制文件的文件夹（可以选外置硬盘，别选网络盘）"
        panel.directoryURL = recordingsDirectory()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setRecordingsDirectory(url)
        log("录制目录已改为：\(url.path)（之后的录制都会存这里）")
    }

    @objc private func pipCornerChanged(_ sender: Any?) {
        let idx = pipCornerPopup.indexOfSelectedItem
        UserDefaults.standard.set(idx, forKey: "pipCorner")
        pipOrigin = nil
        UserDefaults.standard.removeObject(forKey: "pipOriginX")
        UserDefaults.standard.removeObject(forKey: "pipOriginY")
        applyPiPSettings()
        let titles = ["右下角", "左下角", "右上角", "左上角"]
        log("画中画位置改为\(titles[min(max(idx, 0), 3)])。")
    }

    @objc private func pipSizeChanged(_ sender: Any?) {
        let f = pipSizeSlider.doubleValue
        pipSizeLabel.stringValue = String(format: "%.0f%%", f * 100)
        UserDefaults.standard.set(f, forKey: "pipWidthFraction")
        applyPiPSettings()
    }

    @objc private func pipPlaceTapped(_ sender: Any?) {
        let screens = NSScreen.screens
        let idx = min(max(0, castScreenPopup.indexOfSelectedItem), max(0, screens.count - 1))
        let screen = screens.indices.contains(idx) ? screens[idx] : (NSScreen.main ?? screens.first)
        var sSize = CGSize(width: 2560, height: 1440)
        if let sc = screen,
           let mode = CGDisplayCopyDisplayMode((sc.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0),
           mode.pixelWidth > 0 {
            sSize = CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
        }
        let padSize = pixelSize.width >= 2 ? pixelSize : CGSize(width: 1718, height: 1200)
        let start = currentPiPOrigin(screenSize: sSize, padSize: padSize)
        let panel = PiPLayoutPanel(screenSize: sSize, padSize: padSize,
                                   origin: start, widthFraction: pipSizeSlider.doubleValue) { [weak self] origin, fraction in
            guard let self else { return }
            UserDefaults.standard.set(Double(origin.x), forKey: "pipOriginX")
            UserDefaults.standard.set(Double(origin.y), forKey: "pipOriginY")
            self.pipOrigin = origin
            if abs(fraction - self.pipSizeSlider.doubleValue) > 0.001 {
                self.pipSizeSlider.doubleValue = fraction
                self.pipSizeLabel.stringValue = String(format: "%.0f%%", fraction * 100)
                UserDefaults.standard.set(fraction, forKey: "pipWidthFraction")
            }
            self.applyPiPSettings()
        }
        pipPanel = panel
        panel.show()
        log("在「拖动 \(deviceNoun) 小窗」面板里拖动蓝色小窗即可定位，松手立即生效。")
    }

    /// 当前小窗归一化位置（没设过就按选中的角落算）
    private func currentPiPOrigin(screenSize: CGSize, padSize: CGSize) -> CGPoint {
        if let o = pipOrigin { return o }
        let fraction = pipSizeSlider.doubleValue
        let padW = screenSize.width * CGFloat(fraction)
        let aspect = padSize.width > 1 ? padSize.height / padSize.width : 0.7
        let padH = padW * aspect
        let marginX = 0.028
        let marginY = (0.028 * screenSize.width) / max(1, screenSize.height)
        switch pipCornerPopup.indexOfSelectedItem {
        case 1: return CGPoint(x: marginX, y: marginY)
        case 2: return CGPoint(x: 1 - marginX - Double(padW / screenSize.width), y: 1 - marginY - Double(padH / screenSize.height))
        case 3: return CGPoint(x: marginX, y: 1 - marginY - Double(padH / screenSize.height))
        default: return CGPoint(x: 1 - marginX - Double(padW / screenSize.width), y: marginY)
        }
    }

    private func applyPiPSettings() {
        guard let pip = pipRecorder as? PiPScreenRecorder else { return }
        pip.pipWidthFraction = pipSizeSlider.doubleValue
        pip.pipOrigin = pipOrigin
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
        startCast(on: screens[wanted])
    }

    /// 双击预览（或 ⌘⇧F）：就地全屏看画面，录制完全不受影响，再双击 / Esc 退出
    func toggleFullscreenPreview() {
        if castWindow != nil {
            closeCast()
            return
        }
        guard latestBuffer != nil else {
            log("还没有画面，先点「开始镜像」，再双击画面全屏。")
            NSSound.beep()
            return
        }
        let screen = rootView.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { log("没有可用屏幕"); return }
        // 让下拉框跟当前所在屏幕对齐，免得之后点「投屏到屏幕」跑到别的屏
        if let idx = NSScreen.screens.firstIndex(of: screen) {
            castScreenPopup.selectItem(at: idx)
        }
        startCast(on: screen)
        log("已全屏显示画面（双击画面或按 Esc 退出，录制不会停）")
    }

    /// 真全屏：把菜单栏和程序坞收起来（退出时恢复原状），窗口铺满整块屏
    private func enterImmersive() {
        if savedPresentationOptions == nil { savedPresentationOptions = NSApp.presentationOptions }
        NSApp.presentationOptions = [.hideMenuBar, .hideDock]
    }

    private func leaveImmersive() {
        guard let saved = savedPresentationOptions else { return }
        NSApp.presentationOptions = saved
        savedPresentationOptions = nil
    }

    private func startCast(on screen: NSScreen) {
        if castWindow != nil { closeCast(); return }

        let win = CastWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        win.backgroundColor = .black
        win.isOpaque = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.level = .floating
        let v = PreviewView(frame: screen.frame)
        v.zoom = 0
        v.rotates = rotateButton.state == .on
        v.pixelSize = pixelSize
        if let latest = latestBuffer {
            v.show(pixelBuffer: latest, displayBuffer: PreviewView.makeDisplayBuffer(latest),
                   enhanced: enhanceCheck.state == .on)
        }
        v.onDoubleClick = { [weak self] in self?.closeCast() }
        win.contentView = v
        win.setFrame(screen.frame, display: true)
        enterImmersive()
        win.orderFrontRegardless()
        win.makeKey()
        NSApp.activate(ignoringOtherApps: true)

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
        log("已投屏到「\(screen.localizedName)」全屏显示（菜单栏与程序坞已收起），按 Esc 或双击画面退出")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let scr = NSScreen.main else { return }
            let inset = Int(scr.frame.height - scr.visibleFrame.height)
            diag("全屏状态：屏幕 \(Int(scr.frame.width))×\(Int(scr.frame.height))，可见区上边距 \(inset)px（0 表示菜单栏已隐藏）")
        }
    }

    private func closeCast() {
        leaveImmersive()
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
        // 用户主动点「录屏幕」：真没权限才弹一次系统框；有权限什么都不做
        ScreenPermission.requestIfNeeded()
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

    // MARK: 锐化放大

    @objc private func enhanceChanged(_ sender: Any?) {
        if enhanceCheck.state == .on {
            log("已开启锐化放大：放大档位改用 Lanczos 重采样 + 轻度锐化，文字边缘更清楚（1:1 时没有变化）。")
        } else {
            log("已关闭锐化放大，回到系统视频图层直通（更省电、延迟更低）。")
        }
    }

    // MARK: 录屏 + iPad 画中画

    @objc private func pipTapped(_ sender: Any?) {
        if pipRecorder != nil { stopPiP(); return }
        guard #available(macOS 15.0, *) else {
            log("画中画录制需要 macOS 15 以上。")
            return
        }
        if isRecording {
            log("正在单独录 iPad，先停掉再开画中画录制（两个录制会抢磁盘）。")
            NSSound.beep()
            return
        }
        if let free = MirrorController.freeDiskBytes(), free < 1_500_000_000 {
            log("磁盘只剩 \(humanBytes(free))，先腾空间（至少 1.5GB）。")
            NSSound.beep()
            return
        }
        startPiP()
    }

    @available(macOS 15.0, *)
    private func startPiP() {
        ScreenPermission.requestIfNeeded()   // 同上：只有用户主动点才可能弹一次
        let screens = NSScreen.screens
        let idx = min(max(0, castScreenPopup.indexOfSelectedItem), max(0, screens.count - 1))
        let targetID = screens.indices.contains(idx)
            ? (screens[idx].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            : nil
        let codec = selectedCodec
        let url = recordingsDirectory().appendingPathComponent("投屏画中画 \(timestampName()).mov")
        let fps = 60.0
        log("正在准备画中画录制…（屏幕 + 右下角 iPad 小窗，合成一路）")
        Task { [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let display = content.displays.first { $0.displayID == targetID } ?? content.displays.first
                guard let display else { throw Recorder.StartFailure(message: "系统没给出可录的显示器") }
                let rec = PiPScreenRecorder()
                rec.onEvent = { [weak self] msg in DispatchQueue.main.async { self?.log(msg) } }
                rec.iPadFrameProvider = { [weak self] in self?.latestBuffer }
                rec.pipWidthFraction = self.pipSizeSlider.doubleValue
                rec.pipOrigin = self.pipOrigin
                try await rec.start(display: display, codec: codec, url: url, fps: fps)
                await MainActor.run {
                    self.pipRecorder = rec
                    self.pipStartDate = Date()
                    self.pipButton.title = "■ 停止画中画"
                    self.startRecordTimer()
                    let name = screens.indices.contains(idx) ? screens[idx].localizedName : "屏幕"
                    self.log("画中画录制中：「\(name)」整屏 + \(self.deviceNoun) 小窗（\(Int(rec.pipWidthFraction * 100))%）→ \(url.lastPathComponent)")
                }
            } catch {
                await MainActor.run { self.log("画中画录制启动失败：\(error.localizedDescription)") }
            }
        }
    }

    private func stopPiP() {
        guard #available(macOS 15.0, *), let rec = pipRecorder as? PiPScreenRecorder else {
            pipRecorder = nil
            pipButton.title = "● 录屏+画中画"
            return
        }
        let url = rec.url
        pipRecorder = nil
        pipStartDate = nil
        pipButton.title = "● 录屏+画中画"
        Task {
            await rec.stop()
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let url {
                    let total = fileSize(of: url)
                    self.log("画中画成片已保存：\(url.lastPathComponent) · \(humanBytes(total))")
                    if self.autoConvertCheck.state == .on { self.askConvert([url]) }
                }
                self.updateInfoLabel()
            }
        }
    }

    // MARK: 第二台 iPad

    @objc private func secondTapped(_ sender: Any?) {
        if let w = secondWindow {
            w.close()
            secondWindow = nil
            log("已关闭第二台 iPad 窗口")
            return
        }
        let others = devices.filter { $0.uniqueID != currentDevice?.uniqueID }
        guard let target = others.first else {
            log("只看到一台设备。第二台窗口需要再接一台 iPhone / iPad（插上后点「刷新设备」）。")
            NSSound.beep()
            return
        }
        let w = SecondMirrorWindow(device: target)
        w.onLog = { [weak self] msg in self?.log(msg) }
        w.window.makeKeyAndOrderFront(nil)
        secondWindow = w
        log("已为「\(target.localizedName)」开第二个窗口（\(MirrorController.noun(for: target.localizedName))），它自己录自己的文件（\(MirrorController.noun(for: target.localizedName))2 前缀）。")
    }

    // MARK: 检查更新

    @objc private func updateTapped(_ sender: Any?) {
        log("正在向 GitHub 查询最新版本…")
        UpdateChecker.check { [weak self] result, error in
            guard let self else { return }
            guard let result else {
                self.log("检查更新失败：\(error ?? "未知原因")")
                return
            }
            if result.isNewer {
                self.log("发现新版本 \(result.latest)（当前 \(UpdateChecker.currentVersion)）。")
                let alert = NSAlert()
                alert.messageText = "有新版本 \(result.latest)"
                alert.informativeText = "当前版本 \(UpdateChecker.currentVersion)。要不要打开下载页面？"
                alert.addButton(withTitle: "打开下载页")
                alert.addButton(withTitle: "以后再说")
                if alert.runModal() == .alertFirstButtonReturn, let page = result.pageURL {
                    NSWorkspace.shared.open(page)
                }
            } else {
                self.log("已是最新版本（\(UpdateChecker.currentVersion)）。")
            }
        }
    }

    // MARK: 菜单/热键入口

    func toggleRecordFromMenu() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    func toggleMirrorFromMenu() {
        if session?.isRunning == true { stopMirroring(); log("已停止镜像") } else { startSelected() }
    }

    func snapshotFromMenu() { snapshotTapped(nil) }

    func togglePauseFromMenu() { togglePause() }

    func toggleFullscreenFromMenu() { toggleFullscreenPreview() }

    func openLibraryFromMenu() { libraryTapped(nil) }

    func pickDirectoryFromMenu() { pickDirectory(nil) }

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
            log("无线接收已开启：iPad 控制中心 →「屏幕镜像」→ 选「LunoScreenLink」。画面在接收窗口里，同时录到 \(base).1.H264.AAC.mp4；再点一次按钮即停止。")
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
        let url = recordingsDirectory().appendingPathComponent("\(deviceNoun) 截图 \(timestampName()).png")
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
        shuttingDown = true
        leaveImmersive()
        if pipRecorder != nil { stopPiP() }
        if screenRecorder != nil { stopScreenRecording() }
        if receiver != nil { stopWireless() }
        if let w = secondWindow { w.close(); secondWindow = nil }
        stopMirroring()
    }
}

extension RecordCodec {
    static func allCases() -> [RecordCodec] { [.hevcHigh, .hevcSmall, .proRes422HQ, .proRes4444] }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var window: NSWindow?
    private var controller: MirrorController?
    private var statusItem: NSStatusItem?
    private var didAutoCheckUpdate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()

        let controller = MirrorController()
        self.controller = controller

        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w = min(1360, max(1180, visible.width - 80))
        let h = min(920, max(760, visible.height - 80))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "LunoScreenLink \(UpdateChecker.currentVersion) — 有线投屏 / 无损级录屏"
        window.contentView = controller.rootView
        window.minSize = NSSize(width: 1120, height: 680)
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        buildStatusItem()
        registerHotKeys()

        // 纯净窗口输出：单独开一个只有画面、没有任何控件的窗口，供 OBS 窗口采集 / 会议软件抓画面
        CleanWindowOutput.shared.install()
        CleanWindowOutput.shared.onLog = { [weak self] s in self?.controller?.log(s) }
        CleanWindowOutput.shared.onStateChange = { [weak self] _ in self?.controller?.syncCleanWindowUI() }
        controller.syncCleanWindowUI()

        NSApp.activate(ignoringOtherApps: true)

        // 启动后静默查一次新版（api.github.com 通常比网页通）
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self, !self.didAutoCheckUpdate else { return }
            self.didAutoCheckUpdate = true
            UpdateChecker.check { result, _ in
                guard let result, result.isNewer else { return }
                self.controller?.log("发现新版本 \(result.latest)（当前 \(UpdateChecker.currentVersion)），点「检查更新」可打开下载页。")
            }
        }
    }

    // MARK: 菜单栏常驻

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "◉"
        item.button?.toolTip = "LunoScreenLink"
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "显示主窗口", action: #selector(showWindow(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "开始 / 停止录制　⌘⇧R", action: #selector(menuToggleRecord(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "暂停 / 继续录制　⌘⇧P", action: #selector(menuTogglePause(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "开始 / 停止镜像　⌘⇧M", action: #selector(menuToggleMirror(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "截图　⌘⇧S", action: #selector(menuSnapshot(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "全屏画面 / 退出全屏　⌘⇧F", action: #selector(menuToggleFullscreen(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "输出纯净窗口（给 OBS 抓画面）　⌘⇧C", action: #selector(menuToggleCleanWindow(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "录制列表…", action: #selector(menuLibrary(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "更改录制目录…", action: #selector(menuPickDirectory(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "打开录制文件夹", action: #selector(menuOpenFolder(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 LunoScreenLink", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        for mi in menu.items { mi.target = (mi.action == #selector(NSApplication.terminate(_:)) ? nil : self) }
        item.menu = menu
        statusItem = item
    }

    func menuWillOpen(_ menu: NSMenu) {
        let recording = controller?.isRecordingActive == true
        let paused = controller?.isRecordingPaused == true
        for item in menu.items {
            if item.action == #selector(menuToggleRecord(_:)) {
                item.title = recording ? "停止录制　⌘⇧R" : "开始录制　⌘⇧R"
            }
            if item.action == #selector(menuTogglePause(_:)) {
                item.title = paused ? "继续录制　⌘⇧P" : "暂停录制　⌘⇧P"
                item.isEnabled = recording
            }
            if item.action == #selector(menuToggleCleanWindow(_:)) {
                item.title = CleanWindowOutput.shared.isOn
                    ? "收起纯净窗口　⌘⇧C"
                    : "输出纯净窗口（给 OBS 抓画面）　⌘⇧C"
            }
        }
        statusItem?.button?.title = recording ? (paused ? "◉ PAUSE" : "◉ REC") : "◉"
    }

    private func registerHotKeys() {
        // 全局热键走 Carbon：不需要辅助功能权限，任何 App 在前台都能按
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in
            self?.controller?.toggleRecordFromMenu()
        }
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in
            self?.controller?.toggleMirrorFromMenu()
        }
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in
            self?.controller?.snapshotFromMenu()
        }
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in
            self?.controller?.togglePauseFromMenu()
        }
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_F), modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in
            self?.controller?.toggleFullscreenFromMenu()
        }
        HotKeyCenter.shared.register(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in
            self?.controller?.cleanWindowFromMenu()
        }
    }

    @objc private func showWindow(_ sender: Any?) {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func menuToggleRecord(_ sender: Any?) { controller?.toggleRecordFromMenu() }
    @objc private func menuTogglePause(_ sender: Any?) { controller?.togglePauseFromMenu() }
    @objc private func menuToggleMirror(_ sender: Any?) { controller?.toggleMirrorFromMenu() }
    @objc private func menuSnapshot(_ sender: Any?) { controller?.snapshotFromMenu() }
    @objc private func menuToggleCleanWindow(_ sender: Any?) {
        controller?.cleanWindowFromMenu()
    }

    @objc private func menuToggleFullscreen(_ sender: Any?) { controller?.toggleFullscreenFromMenu() }
    @objc private func menuLibrary(_ sender: Any?) { controller?.openLibraryFromMenu() }
    @objc private func menuPickDirectory(_ sender: Any?) { controller?.pickDirectoryFromMenu() }
    @objc private func menuOpenFolder(_ sender: Any?) { NSWorkspace.shared.open(recordingsDirectory()) }

    /// 关窗口就是关 App：没在跑任务时直接退出。
    /// 只有录制 / 接收 / 投屏还在跑的时候才留在菜单栏继续，并在日志里说清怎么彻底退。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let controller else { return true }
        if controller.isRecordingActive || controller.hasActiveTasks {
            controller.log("窗口已关，但录制 / 接收还没停：任务继续跑。彻底退出请按 ⌘Q，或点菜单栏 ◉ → 退出 LunoScreenLink。")
            return false
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window?.makeKeyAndOrderFront(nil) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller, controller.isRecordingActive else { return .terminateNow }
        // 录制先在后台收尾文件，收完再退
        var replied = false
        let finishOnce = {
            if !replied {
                replied = true
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        controller.stopRecording { finishOnce() }
        // 兜底：写入器卡住时最多等 8 秒，别让 App 永远退不掉（文件已写出的部分不会丢）
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { finishOnce() }
        return .terminateLater
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 LunoScreenLink", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 LunoScreenLink", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 LunoScreenLink", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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

if CommandLine.arguments.contains("--miclist") {
    var types: [AVCaptureDevice.DeviceType] = [.microphone, .external]
    if #available(macOS 14.0, *) { types = [.microphone, .external] }
    let disc = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
    print("=== 音频输入设备（共 \(disc.devices.count) 个）===")
    for d in disc.devices {
        print("· \(d.localizedName)")
        print("  uniqueID: \(d.uniqueID)")
        print("  type: \(d.deviceType.rawValue) · modelID: \(d.modelID) · manufacturer: \(d.manufacturer)")
        print("  声道: \(MirrorController.channelCount(of: d)) · 连接: \(d.isConnected)")
    }
    print("=== default(for: .audio) ===")
    if let d = AVCaptureDevice.default(for: .audio) {
        print("· \(d.localizedName) · \(d.deviceType.rawValue) · uniqueID \(d.uniqueID)")
    } else {
        print("（无）")
    }
    print("=== builtInMicrophone() ===")
    if let d = MirrorController.builtInMicrophone() {
        print("· \(d.localizedName) · \(d.deviceType.rawValue) · uniqueID \(d.uniqueID)")
    } else {
        print("（无）")
    }
    print("=== externalAudioDevice()（iPad 原声那路）===")
    if let d = MirrorController.externalAudioDevice() {
        print("· \(d.localizedName) · \(d.deviceType.rawValue) · uniqueID \(d.uniqueID)")
    } else {
        print("（无）")
    }
    exit(0)
}

if CommandLine.arguments.contains("--micfeedbacktest") {
    let raw = Array(CommandLine.arguments.drop(while: { $0 != "--micfeedbacktest" }).dropFirst()).first
    let secs = max(1, Int(raw ?? "3") ?? 3)
    print("=== 麦克风反听链路测试（\(secs) 秒，测试期间静音不外放）===")
    print("麦克风授权状态：\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)（3 = 已授权）")
    let wantID = UserDefaults.standard.string(forKey: "micDeviceID") ?? ""
    guard let mic = MirrorController.micDevice(for: wantID) ?? MirrorController.builtInMicrophone() else {
        print("没找到可用麦克风")
        exit(2)
    }
    print("麦克风：\(mic.localizedName)（\(MirrorController.channelCount(of: mic)) 声道）")
    let tapper = MicFeedbackTapper()
    let session = AVCaptureSession()
    session.beginConfiguration()
    do {
        let input = try AVCaptureDeviceInput(device: mic)
        guard session.canAddInput(input) else { print("加不进麦克风输入"); exit(2) }
        session.addInput(input)
        let out = AVCaptureAudioDataOutput()
        out.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000.0,
            AVNumberOfChannelsKey: MirrorController.channelCount(of: mic),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        out.setSampleBufferDelegate(tapper, queue: tapper.queue)
        guard session.canAddOutput(out) else { print("加不进音频输出"); exit(2) }
        session.addOutput(out)
    } catch {
        print("接麦克风失败：\(error.localizedDescription)")
        exit(2)
    }
    session.commitConfiguration()
    session.startRunning()
    RunLoop.current.run(until: Date().addingTimeInterval(Double(secs)))
    tapper.monitor.stop()
    session.stopRunning()
    print("送进反听播放器：\(tapper.monitor.playedBuffers) 帧，跟不上丢掉 \(tapper.monitor.droppedBuffers) 帧")
    if let e = tapper.monitor.lastError { print("播放器错误：\(e)") }
    print(tapper.monitor.playedBuffers > 0 ? "结果：麦克风 → 反听播放器链路通 ✓" : "结果：一帧都没送出去 ✗")
    exit(tapper.monitor.playedBuffers > 0 ? 0 : 3)
}

if CommandLine.arguments.contains("--mergetest") {
    let args = Array(CommandLine.arguments.drop(while: { $0 != "--mergetest" }).dropFirst())
    let urls = args.map { URL(fileURLWithPath: $0) }
    guard urls.count > 1 else {
        print("用法：--mergetest <a.mov> <b.mov> …（同一次录制的分段）")
        exit(1)
    }
    guard let group = Transcoder.mergeGroup(urls) else {
        print("不是同一组分段（基名 + -2 / -3 …），按规则拒绝合并")
        exit(2)
    }
    let dst = group.files[0].deletingLastPathComponent()
        .appendingPathComponent(group.baseName)
        .appendingPathExtension("mp4")
    print("合并 \(group.files.count) 段 → \(dst.lastPathComponent)")
    for u in group.files {
        let a = AVURLAsset(url: u)
        print("  输入 \(u.lastPathComponent) · \(String(format: "%.2f", CMTimeGetSeconds(a.duration)))s · \(humanBytes(fileSize(of: u)))")
    }
    let t0 = Date()
    let (out, err) = Transcoder.perform(sources: group.files, destination: dst)
    if let out {
        let a = AVURLAsset(url: out)
        print("成功：\(out.lastPathComponent) · 时长 \(String(format: "%.2f", CMTimeGetSeconds(a.duration)))s · \(humanBytes(fileSize(of: out))) · 耗时 \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
        print("视频轨 \(a.tracks(withMediaType: .video).count) · 音频轨 \(a.tracks(withMediaType: .audio).count)")
        exit(0)
    } else {
        print("失败：\(err ?? "未知")")
        exit(3)
    }
}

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
        r.finish { us, e in resultURL = us.first; resultErr = e; sem.signal() }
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

if CommandLine.arguments.contains("--airplayprobe") {
    // 探测：把所有够大的在屏窗口逐个试抓 2 秒，看镜像画面到底落在哪个窗口里
    print("=== AirPlay 窗口探测（逐个试抓 2 秒）===")
    if #available(macOS 14.0, *) {
        var wins: [SCWindow] = []
        var errText: String?
        var scanned = false
        AirPlayWindowCapture.bigWindows { w, e in
            wins = w
            errText = e
            scanned = true
        }
        let dl0 = Date().addingTimeInterval(20)
        while !scanned && Date() < dl0 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if let errText { print("扫描失败：\(errText)"); exit(1) }
        print("候选窗口 \(wins.count) 个")
        for (i, w) in wins.enumerated() {
            var frames = 0
            var notes: [String] = []
            var began = false
            var failed = false
            var grabbed = false
            let cap = AirPlayWindowCapture()
            cap.onSample = { sb in
                frames += 1
                guard !grabbed, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
                grabbed = true
                let ci = CIImage(cvPixelBuffer: pb)
                if let cg = CIContext().createCGImage(ci, from: ci.extent) {
                    let rep = NSBitmapImageRep(cgImage: cg)
                    if let d = rep.representation(using: .png, properties: [:]) {
                        try? d.write(to: URL(fileURLWithPath: "/tmp/airplayprobe_\(i).png"))
                    }
                }
            }
            cap.onLog = { notes.append($0) }
            cap.start(window: w, fps: 30, captureAudio: false) { r in
                if case .failure(let e) = r {
                    failed = true
                    notes.append("启动失败：\(e.localizedDescription)")
                }
                began = true
            }
            let dl1 = Date().addingTimeInterval(12)
            while !began && Date() < dl1 {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            if !failed {
                let dl2 = Date().addingTimeInterval(2.2)
                while Date() < dl2 {
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
                }
            }
            cap.stop()
            print(String(format: "[%d] %.0f×%.0f layer %d · %@ · 标题「%@」→ 收到 %d 帧 %@",
                         i, w.frame.width, w.frame.height, w.windowLayer,
                         w.owningApplication?.bundleIdentifier ?? "-",
                         w.title ?? "-", frames,
                         notes.isEmpty ? "" : "（" + notes.joined(separator: " / ") + "）"))
        }
    } else {
        print("需要 macOS 14 以上")
    }
    exit(0)
}

if CommandLine.arguments.contains("--airplaylist") {
    // 诊断：列出所有窗口和应用，确认「隔空播放接收器」把画面放在哪个窗口里
    print("=== LunoScreenLink AirPlay 窗口诊断 ===")
    if #available(macOS 14.0, *) {
        var done = false
        var lines: [String] = []
        var errText: String?
        AirPlayWindowCapture.describeAllWindows { l, e in
            lines = l
            errText = e
            done = true
        }
        let deadline = Date().addingTimeInterval(25)
        while !done && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if let errText {
            print("出错：\(errText)")
        } else {
            lines.forEach { print($0) }
        }
    } else {
        print("需要 macOS 14 以上")
    }
    exit(0)
}

if CommandLine.arguments.contains("--airplaytest") {
    // 验证：找本机 AirPlay 接收窗口 → 抓 5 秒 → 报帧数 / 分辨率，并落一个短视频确认编码链路
    print("=== LunoScreenLink AirPlay 窗口采集自测 ===")
    if #available(macOS 14.0, *) {
        var windows: [SCWindow] = []
        var errText: String?
        var scanDone = false
        AirPlayWindowCapture.candidates { w, e in
            windows = w
            errText = e
            scanDone = true
        }
        let dl1 = Date().addingTimeInterval(20)
        while !scanDone && Date() < dl1 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if let errText { print("扫描窗口失败：\(errText)"); exit(1) }
        guard let win = windows.first else {
            print("没找到 AirPlay 接收窗口：先在 iPad 控制中心点「屏幕镜像」投向这台 Mac，再跑一次。")
            exit(2)
        }
        print(String(format: "找到窗口：%.0f×%.0f 点 · owner %@ · 标题 %@",
                     win.frame.width, win.frame.height,
                     win.owningApplication?.bundleIdentifier ?? "?",
                     win.title ?? "-"))

        let outURL = recordingsDirectory().appendingPathComponent("_airplaytest.mov")
        try? FileManager.default.removeItem(at: outURL)
        let cap = AirPlayWindowCapture()
        var frames = 0
        var firstSize = CGSize.zero
        var recorder: Recorder?
        var started = false
        var startBegun = false
        var startErr: Error?
        var dumpedFirst = false
        cap.onSample = { sb in
            frames += 1
            if !dumpedFirst, let pb = CMSampleBufferGetImageBuffer(sb) {
                dumpedFirst = true
                let ci = CIImage(cvPixelBuffer: pb)
                if let cg = CIContext().createCGImage(ci, from: ci.extent),
                   let d = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                    try? d.write(to: URL(fileURLWithPath: "/tmp/airplaytest_first.png"))
                }
            }
            if let pb = CMSampleBufferGetImageBuffer(sb), firstSize == .zero {
                firstSize = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            }
            recorder?.appendVideo(sb)
        }
        cap.onLog = { print("  · \($0)") }
        cap.start(window: win, fps: 60, captureAudio: false) { result in
            switch result {
            case .success(let size):
                firstSize = size
                let r = Recorder()
                // 奇数尺寸会让编码器失败，取偶数宽高
                let even = CGSize(width: CGFloat(Int(size.width) - Int(size.width) % 2),
                                  height: CGFloat(Int(size.height) - Int(size.height) % 2))
                do {
                    try r.start(url: outURL, size: even, codec: .hevcHigh, fps: 60, withAudio: false)
                    recorder = r
                    started = true
                } catch {
                    startErr = error
                }
            case .failure(let e):
                startErr = e
            }
            startBegun = true
        }
        let dl2 = Date().addingTimeInterval(25)
        while !startBegun && Date() < dl2 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if let startErr { print("启动失败：\(startErr.localizedDescription)"); exit(3) }
        if !started { print("启动超时（窗口可能没有画面输出）"); exit(4) }

        let recDeadline = Date().addingTimeInterval(5)
        while Date() < recDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        cap.stop()
        var finalURL: URL?
        var finished = false
        recorder?.finish { urls, _ in
            finalURL = urls.first
            finished = true
        }
        let dl3 = Date().addingTimeInterval(30)
        while !finished && Date() < dl3 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print(String(format: "5 秒内收到 %d 帧，画面 %d×%d", frames, Int(firstSize.width), Int(firstSize.height)))
        if let u = finalURL {
            let asset = AVURLAsset(url: u)
            let secs = CMTimeGetSeconds(asset.duration)
            print(String(format: "成片：%@ · 时长 %.2f 秒 · %@", u.lastPathComponent, secs, humanBytes(fileSize(of: u))))
            print("（自测文件已保留，可直接播放检查：\(u.path)）")
        } else {
            print("录制没有产出文件")
        }
    } else {
        print("需要 macOS 14 以上")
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

if CommandLine.arguments.contains("--pausetest") {
    // 验证"暂停后时间轴压掉"：30 帧 → 暂停 1.2 秒 → 再 30 帧，成片应该是 2.0 秒左右，而不是 3.2 秒
    enableIOSScreenCaptureDevices()
    let size = CGSize(width: 1280, height: 720)
    let url = recordingsDirectory().appendingPathComponent("_pausetest.mov")
    try? FileManager.default.removeItem(at: url)
    let r = Recorder()
    do {
        try r.start(url: url, size: size, codec: .hevcHigh, fps: 30, withAudio: false)
    } catch {
        print("启动失败：\(error.localizedDescription)")
        exit(1)
    }
    var pts = CMTime.zero
    for i in 0..<30 {
        if let sb = makeTestSampleBuffer(size: size, pts: pts, phase: i) { r.appendVideo(sb) }
        pts = CMTimeAdd(pts, CMTime(value: 1, timescale: 30))
        usleep(33_000)
    }
    r.setPaused(true)
    usleep(1_200_000)                 // 暂停 1.2 秒（这期间一帧都不写）
    r.setPaused(false)
    pts = CMTimeAdd(pts, CMTime(value: 12, timescale: 10))   // 采集时间戳继续往前跳 1.2 秒
    for i in 30..<60 {
        if let sb = makeTestSampleBuffer(size: size, pts: pts, phase: i) { r.appendVideo(sb) }
        pts = CMTimeAdd(pts, CMTime(value: 1, timescale: 30))
        usleep(33_000)
    }
    var outURL: URL?
    var done = false
    r.finish { us, _ in outURL = us.first; done = true }
    // finish 的回调排在主队列上，这里必须泵着主队列等，不能 sem.wait 死等
    let deadline = Date().addingTimeInterval(30)
    while !done && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    if let u = outURL {
        let asset = AVURLAsset(url: u)
        let secs = CMTimeGetSeconds(asset.duration)
        print(String(format: "暂停测试：时长 %.2f 秒（不含暂停应约 2.0 秒，含暂停会到 3.2 秒左右）· %@",
                     secs, humanBytes(fileSize(of: u))))
        try? FileManager.default.removeItem(at: u)
    } else {
        print("暂停测试：写入失败")
    }
    exit(0)
}

let appDelegate = AppDelegate()
let application = NSApplication.shared
application.setActivationPolicy(.regular)
application.delegate = appDelegate
application.run()

// MARK: - 麦克风反听链路测试用的取样器（--micfeedbacktest）

final class MicFeedbackTapper: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let monitor = AudioMonitor()
    let queue = DispatchQueue(label: "screenlink.micfeedbacktest")
    private var started = false

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if !started {
            started = true
            monitor.volume = 0   // 测试不许真的出声，只验证链路
            monitor.start()
        }
        monitor.enqueue(sampleBuffer)
    }
}

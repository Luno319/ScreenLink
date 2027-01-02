import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreImage
import ScreenCaptureKit

// MARK: - 全局热键（Carbon：不需要辅助功能权限，任何 App 在前台都能触发）

final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private var handlers: [UInt32: () -> Void] = [:]
    private var installed = false
    private var nextID: UInt32 = 1
    private var refs: [EventHotKeyRef?] = []

    private func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hk = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard status == noErr else { return OSStatus(eventNotHandledErr) }
            HotKeyCenter.shared.fire(hk.id)
            return noErr
        }, 1, &spec, nil, nil)
    }

    fileprivate func fire(_ id: UInt32) {
        let action = handlers[id]
        DispatchQueue.main.async { action?() }
    }

    /// keyCode 用 kVK_ANSI_*，modifiers 用 Carbon 的 cmdKey / shiftKey / optionKey
    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) -> Bool {
        installIfNeeded()
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x534C4E4B), id: id)   // 'SLNK'
        let status = RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr else { return false }
        handlers[id] = action
        refs.append(ref)
        return true
    }
}

// MARK: - 检查更新（走 api.github.com，这个域名在多数网络下比网页可达）

enum UpdateChecker {
    static let owner = "Luno319"
    static let repo = "ScreenLink" // GitHub 仓库名暂时不改，避免更新检查失效

    static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
    }

    struct Result {
        let latest: String
        let pageURL: URL?
        let isNewer: Bool
    }

    static func check(_ completion: @escaping (Result?, String?) -> Void) {
        let urlStr = "https://api.github.com/repos/\(owner)/\(repo)/releases/latest"
        guard let url = URL(string: urlStr) else { completion(nil, "地址不合法"); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("LunoScreenLink/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, error in
            let reply: (Result?, String?) -> Void = { r, e in
                DispatchQueue.main.async { completion(r, e) }
            }
            if let error { reply(nil, error.localizedDescription); return }
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = obj["tag_name"] as? String else {
                reply(nil, "GitHub 返回内容无法解析")
                return
            }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let page = (obj["html_url"] as? String).flatMap { URL(string: $0) }
            reply(Result(latest: latest, pageURL: page, isNewer: isVersion(latest, newerThan: currentVersion)), nil)
        }.resume()
    }

    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

// MARK: - 录完转 H.264 MP4（HEVC .mov 发微信/投稿兼容性差，转一份通用的）

final class Transcoder {
    /// 离线转码：视频 H.264，音轨（1 或 2 条）转 AAC，输出 .mp4
    static func transcode(source: URL, destination: URL, completion: @escaping (URL?, String?) -> Void) {
        transcode(sources: [source], destination: destination, completion: completion)
    }

    /// 多段录屏合并转码：按传入顺序拼成一条连续时间线，一次写出单个 mp4
    static func transcode(sources: [URL], destination: URL, completion: @escaping (URL?, String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let result = perform(sources: sources, destination: destination)
            DispatchQueue.main.async { completion(result.0, result.1) }
        }
    }

    static func perform(source: URL, destination: URL) -> (URL?, String?) {
        perform(sources: [source], destination: destination)
    }

    static func perform(sources: [URL], destination: URL) -> (URL?, String?) {
        do {
                guard !sources.isEmpty else { return (nil, "没有可转的文件") }
                let assets = sources.map { AVURLAsset(url: $0) }
                guard let firstVideo = assets[0].tracks(withMediaType: .video).first else {
                    return (nil, "源文件里没有视频轨")
                }
                // 编码参数按第一段的真实参数定（合并后轨道的 naturalSize / 帧率取不准）
                let size = firstVideo.naturalSize
                let fps = max(24, firstVideo.nominalFrameRate)
                let asset: AVAsset = assets.count == 1 ? assets[0] : try Transcoder.composition(assets: assets)
                let vTrack = asset.tracks(withMediaType: .video).first
                let aTracks = asset.tracks(withMediaType: .audio)
                guard let vTrack else {
                    return (nil, "合并后没有视频轨")
                }
                let reader = try AVAssetReader(asset: asset)
                let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ])
                vOut.alwaysCopiesSampleData = false
                guard reader.canAdd(vOut) else {
                    return (nil, "无法读取视频轨")
                }
                reader.add(vOut)

                var aOuts: [(AVAssetReaderTrackOutput, Int)] = []
                for t in aTracks {
                    var channels = 2
                    if let fd = t.formatDescriptions.first {
                        let desc = fd as! CMAudioFormatDescription
                        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                            channels = max(1, min(2, Int(asbd.mChannelsPerFrame)))
                        }
                    }
                    let settings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48000.0,
                        AVNumberOfChannelsKey: channels,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ]
                    let o = AVAssetReaderTrackOutput(track: t, outputSettings: settings)
                    o.alwaysCopiesSampleData = false
                    if reader.canAdd(o) {
                        reader.add(o)
                        aOuts.append((o, channels))
                    }
                }

                try? FileManager.default.removeItem(at: destination)
                let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
                let pixels: Double = Double(size.width) * Double(size.height)
                let rawBitrate: Double = pixels * Double(fps) * 0.10
                let bitrate: Int = max(4_000_000, Int(rawBitrate))
                let fpsInt: Int = Int(fps.rounded())
                var compress: [String: Any] = [:]
                compress[AVVideoAverageBitRateKey] = bitrate
                compress[AVVideoExpectedSourceFrameRateKey] = fpsInt
                compress[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
                compress[AVVideoMaxKeyFrameIntervalKey] = fpsInt * 2
                var colors: [String: Any] = [:]
                colors[AVVideoColorPrimariesKey] = AVVideoColorPrimaries_ITU_R_709_2
                colors[AVVideoTransferFunctionKey] = AVVideoTransferFunction_ITU_R_709_2
                colors[AVVideoYCbCrMatrixKey] = AVVideoYCbCrMatrix_ITU_R_709_2
                var vSettings: [String: Any] = [:]
                vSettings[AVVideoCodecKey] = AVVideoCodecType.h264
                vSettings[AVVideoWidthKey] = Int(size.width)
                vSettings[AVVideoHeightKey] = Int(size.height)
                vSettings[AVVideoCompressionPropertiesKey] = compress
                vSettings[AVVideoColorPropertiesKey] = colors
                let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
                vIn.expectsMediaDataInRealTime = false
                guard writer.canAdd(vIn) else {
                    return (nil, "H.264 编码器不可用")
                }
                writer.add(vIn)

                var aIns: [AVAssetWriterInput] = []
                for (_, channels) in aOuts {
                    let s: [String: Any] = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 48000.0,
                        AVNumberOfChannelsKey: channels,
                        AVEncoderBitRateKey: 160_000
                    ]
                    let i = AVAssetWriterInput(mediaType: .audio, outputSettings: s)
                    i.expectsMediaDataInRealTime = false
                    if writer.canAdd(i) { writer.add(i); aIns.append(i) }
                }

                guard writer.startWriting() else {
                    return (nil, writer.error?.localizedDescription ?? "写入器启动失败")
                }
                writer.startSession(atSourceTime: .zero)
                reader.startReading()

                // 官方推荐的推拉模型：每路输入各自在自己队列上 requestMediaDataWhenReady，
                // 全部读完后统一收尾（避免 isReadyForMoreMediaData 互等死锁）
                let vQueue = DispatchQueue(label: "screenlink.transcode.video")
                let aQueue = DispatchQueue(label: "screenlink.transcode.audio")
                let group = DispatchGroup()

                var videoFinished = false
                group.enter()
                vIn.requestMediaDataWhenReady(on: vQueue) {
                    while vIn.isReadyForMoreMediaData {
                        let sb = vOut.copyNextSampleBuffer()
                        if let sb {
                            if !vIn.append(sb) {
                                vIn.markAsFinished()
                                if !videoFinished { videoFinished = true; group.leave() }
                                return
                            }
                        } else {
                            vIn.markAsFinished()
                            if !videoFinished { videoFinished = true; group.leave() }
                            return
                        }
                    }
                }

                var audioLeft = aIns.count
                for (idx, pair) in aOuts.enumerated() where idx < aIns.count {
                    let input = aIns[idx]
                    let output = pair.0
                    group.enter()
                    input.requestMediaDataWhenReady(on: aQueue) {
                        while input.isReadyForMoreMediaData {
                            let sb = output.copyNextSampleBuffer()
                            if let sb {
                                if !input.append(sb) {
                                    input.markAsFinished()
                                    audioLeft -= 1
                                    group.leave()
                                    return
                                }
                            } else {
                                input.markAsFinished()
                                audioLeft -= 1
                                group.leave()
                                return
                            }
                        }
                    }
                }

                // 收尾：等两路都读完，或超时（超大文件给足 20 分钟）
                let waitResult = group.wait(timeout: .now() + 1200)
                if waitResult == .timedOut {
                    vIn.markAsFinished()
                    for i in aIns { i.markAsFinished() }
                }

                if writer.status == .writing {
                    let sem = DispatchSemaphore(value: 0)
                    writer.finishWriting { sem.signal() }
                    sem.wait()
                }
                if writer.status == .completed {
                    return (destination, nil)
                } else {
                    try? FileManager.default.removeItem(at: destination)
                    return (nil, writer.error?.localizedDescription ?? "转码未完成")
                }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            return (nil, error.localizedDescription)
        }
    }

    // MARK: 分段合并

    /// 把同一次录制的多段 .mov 拼成一条时间线（同一次录制必然同分辨率、同编码）
    private static func composition(assets: [AVAsset]) throws -> AVMutableComposition {
        let comp = AVMutableComposition()
        guard let vComp = comp.addMutableTrack(withMediaType: .video,
                                               preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "LunoScreenLink", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建合并视频轨"])
        }
        let audioCount = assets.map { $0.tracks(withMediaType: .audio).count }.max() ?? 0
        var aComps: [AVMutableCompositionTrack] = []
        for _ in 0..<audioCount {
            if let t = comp.addMutableTrack(withMediaType: .audio,
                                            preferredTrackID: kCMPersistentTrackID_Invalid) {
                aComps.append(t)
            }
        }
        var cursor = CMTime.zero
        for a in assets {
            let span = a.duration
            if let srcV = a.tracks(withMediaType: .video).first {
                let dur = CMTimeMinimum(span, srcV.timeRange.duration)
                if dur > .zero {
                    try? vComp.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: srcV, at: cursor)
                }
            }
            for (i, srcA) in a.tracks(withMediaType: .audio).enumerated() where i < aComps.count {
                let dur = CMTimeMinimum(span, srcA.timeRange.duration)
                if dur > .zero {
                    try? aComps[i].insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: srcA, at: cursor)
                }
            }
            cursor = CMTimeAdd(cursor, span)
        }
        return comp
    }

    /// 判断这堆文件是不是同一次录制的分段（base.mov、base-2.mov、base-3.mov…）。
    /// 认定规则：其中名字最短的那个当基名，其余每个都必须是「基名-数字」。
    /// 返回基名和按段号排好的文件列表；不是同一组就返回 nil（逐条转，别乱合）。
    static func mergeGroup(_ urls: [URL]) -> (baseName: String, files: [URL])? {
        guard urls.count > 1 else { return nil }
        let named = urls.map { (name: $0.deletingPathExtension().lastPathComponent, url: $0) }
        guard let shortest = named.min(by: { $0.name.count < $1.name.count }) else { return nil }
        let base = shortest.name
        for item in named where item.name != base {
            guard item.name.hasPrefix(base) else { return nil }
            let suffix = item.name.dropFirst(base.count)
            guard suffix.hasPrefix("-") else { return nil }
            let digits = suffix.dropFirst()
            guard !digits.isEmpty, digits.count <= 3, digits.allSatisfy({ $0.isNumber }) else { return nil }
        }
        // 按段号排序：没有后缀的原始段排第一
        let ordered = named.sorted { a, b in
            func idx(_ n: String) -> Int {
                guard n != base, n.hasPrefix(base + "-"),
                      let v = Int(n.dropFirst(base.count + 1)) else { return 1 }
                return v
            }
            return idx(a.name) < idx(b.name)
        }.map { $0.url }
        return (base, ordered)
    }
}

// MARK: - 录屏 + iPad 画中画（屏幕整块 + iPad 小窗，合成一路 H.265/HEVC 成片）

final class PiPScreenRecorder: NSObject, SCStreamOutput {
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var padAudioInput: AVAssetWriterInput?
    private var pool: CVPixelBufferPool?
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let videoQueue = DispatchQueue(label: "screenlink.pip.video")
    private let audioQueue = DispatchQueue(label: "screenlink.pip.audio")
    private let lock = NSLock()
    private var sessionStarted = false
    private(set) var url: URL?
    /// 小窗宽度占屏幕宽的比例（0.2…0.5）
    var pipWidthFraction: Double = 0.34
    /// 小窗左下角的归一化位置（0…1，原点左下，和成片坐标一致）；nil 表示用默认右下角
    var pipOrigin: CGPoint? = nil
    var onEvent: ((String) -> Void)?
    /// 由主控制器提供最新的 iPad 画面
    var iPadFrameProvider: (() -> CVPixelBuffer?)?

    func start(display: SCDisplay, codec: RecordCodec, url: URL, fps: Double) async throws {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        var pw = 0, ph = 0
        if let mode = CGDisplayCopyDisplayMode(display.displayID), mode.pixelWidth > 0 {
            pw = mode.pixelWidth
            ph = mode.pixelHeight
        }
        if pw <= 0 {
            let scale = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
            }?.backingScaleFactor ?? 2
            pw = Int((Double(display.width) * scale).rounded())
            ph = Int((Double(display.height) * scale).rounded())
        }
        let size = CGSize(width: pw, height: ph)

        config.width = pw
        config.height = ph
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(30, min(60, fps))))
        config.queueDepth = 6
        config.showsCursor = false
        config.capturesAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings = try Recorder.videoSettingsPublic(codec: codec, size: size, fps: fps)
        settings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        vin.expectsMediaDataInRealTime = true
        guard w.canAdd(vin) else { throw Recorder.StartFailure(message: "该编码在 \(pw)×\(ph) 下不可用") }
        w.add(vin)

        let aac: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000.0,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]
        let sysIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
        sysIn.expectsMediaDataInRealTime = true
        if w.canAdd(sysIn) { w.add(sysIn) }

        let padIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
        padIn.expectsMediaDataInRealTime = true
        if w.canAdd(padIn) { w.add(padIn) }

        guard w.startWriting() else {
            throw Recorder.StartFailure(message: w.error?.localizedDescription ?? "写入器启动失败")
        }

        var p: CVPixelBufferPool?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: pw,
            kCVPixelBufferHeightKey as String: ph,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &p)

        let s = SCStream(filter: filter, configuration: config, delegate: nil)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await s.startCapture()

        self.stream = s
        self.writer = w
        self.videoInput = vin
        self.systemAudioInput = sysIn
        self.padAudioInput = padIn
        self.pool = p
        self.url = url
        self.sessionStarted = false
    }

    func appendPadAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard let w = writer, w.status == .writing, let input = padAudioInput, sessionStarted else { return }
        guard input.isReadyForMoreMediaData else { return }
        _ = input.append(sampleBuffer)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        switch type {
        case .screen:
            compose(sampleBuffer)
        case .audio:
            lock.lock(); defer { lock.unlock() }
            guard let w = writer, w.status == .writing, let input = systemAudioInput, sessionStarted else { return }
            if input.isReadyForMoreMediaData { _ = input.append(sampleBuffer) }
        default:
            break
        }
    }

    private func compose(_ sampleBuffer: CMSampleBuffer) {
        guard let screenPB = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        guard let w = writer, w.status == .writing, let vin = videoInput, let pool else { lock.unlock(); return }
        if !sessionStarted {
            w.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            sessionStarted = true
        }
        guard vin.isReadyForMoreMediaData else { lock.unlock(); return }
        lock.unlock()

        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let out else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(out), height: CVPixelBufferGetHeight(out))

        var image = CIImage(cvPixelBuffer: screenPB)
        let canvas = CGRect(origin: .zero, size: size)
        if image.extent.size != size {
            image = image.transformed(by: CGAffineTransform(scaleX: size.width / image.extent.width,
                                                            y: size.height / image.extent.height))
        }
        var composed = image.cropped(to: canvas)

        if let provider = iPadFrameProvider, let pad = provider() {
            var padCI = CIImage(cvPixelBuffer: pad)
            let targetW = size.width * CGFloat(pipWidthFraction)
            let scale = targetW / padCI.extent.width
            padCI = padCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let margin = size.width * 0.028
            let padW = padCI.extent.width
            let padH = padCI.extent.height
            var x = size.width - padW - margin
            var y = margin
            if let o = pipOrigin {
                x = o.x * size.width
                y = o.y * size.height
            }
            // 别让白边超出画面
            x = min(max(x, 0), max(0, size.width - padW))
            y = min(max(y, 0), max(0, size.height - padH))
            let rect = CGRect(x: x, y: y, width: padW, height: padH)
            let border = CIImage(color: CIColor.white).cropped(to: rect.insetBy(dx: -5, dy: -5))
            let moved = padCI.transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
            composed = moved.composited(over: border.composited(over: composed))
        }

        ciContext.render(composed, to: out, bounds: canvas, colorSpace: CGColorSpaceCreateDeviceRGB())

        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: out,
                                                     formatDescriptionOut: &fmt)
        guard let fmt else { return }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sampleBuffer),
                                        presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: out,
                                                 formatDescription: fmt, sampleTiming: &timing,
                                                 sampleBufferOut: &sb)
        guard let sb else { return }
        lock.lock()
        if videoInput?.isReadyForMoreMediaData == true { _ = videoInput?.append(sb) }
        lock.unlock()
    }

    func stop() async {
        guard let s = stream else { return }
        try? await s.stopCapture()
        stream = nil
        lock.lock()
        let w = writer
        videoInput?.markAsFinished()
        systemAudioInput?.markAsFinished()
        padAudioInput?.markAsFinished()
        lock.unlock()
        if let w, w.status == .writing {
            let sem = DispatchSemaphore(value: 0)
            w.finishWriting { sem.signal() }
            sem.wait()
        }
        writer = nil
        videoInput = nil
        systemAudioInput = nil
        padAudioInput = nil
    }
}

// MARK: - 第二台 iPad（独立窗口，自己录自己的）

final class SecondMirrorWindow: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let window: NSWindow
    private let preview = PreviewView()
    private let device: AVCaptureDevice
    private var session: AVCaptureSession?
    private var recorder: Recorder?
    private var startDate: Date?
    private var recordButton: NSButton!
    private var infoLabel: NSTextField!
    private var timer: Timer?
    private let videoQueue = DispatchQueue(label: "screenlink.second.video")
    private let audioQueue = DispatchQueue(label: "screenlink.second.audio")
    private var latestBuffer: CVPixelBuffer?
    private var pixelSize = CGSize.zero
    var onLog: ((String) -> Void)?

    init(device: AVCaptureDevice) {
        self.device = device
        let rect = NSRect(x: 0, y: 0, width: 900, height: 640)
        window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "LunoScreenLink — 第二台 \(device.localizedName)"
        buildUI()
        start()
    }

    private func buildUI() {
        let root = NSView()
        window.contentView = root

        recordButton = NSButton(title: "● 开始录制", target: self, action: #selector(toggleRecord(_:)))
        recordButton.bezelStyle = .rounded

        infoLabel = NSTextField(labelWithString: "正在连接…")
        infoLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let bar = NSStackView(views: [recordButton, infoLabel])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bar.translatesAutoresizingMaskIntoConstraints = false
        preview.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bar)
        root.addSubview(preview)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            preview.topAnchor.constraint(equalTo: bar.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        preview.onSizeChanged = { [weak self] s in
            self?.pixelSize = s
            self?.refreshInfo()
        }
    }

    private func start() {
        let s = AVCaptureSession()
        s.beginConfiguration()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard s.canAddInput(input) else { throw Recorder.StartFailure(message: "无法接管设备") }
            s.addInput(input)
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            out.setSampleBufferDelegate(self, queue: videoQueue)
            if s.canAddOutput(out) { s.addOutput(out) }
            if device.hasMediaType(.muxed) {
                let aout = AVCaptureAudioDataOutput()
                aout.audioSettings = MirrorController.monitorAudioSettings
                aout.setSampleBufferDelegate(self, queue: audioQueue)
                if s.canAddOutput(aout) { s.addOutput(aout) }
            }
            s.commitConfiguration()
            s.startRunning()
            session = s
            infoLabel.stringValue = "已连接 \(device.localizedName)"
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshInfo() }
        } catch {
            s.commitConfiguration()
            infoLabel.stringValue = "连接失败：\(error.localizedDescription)"
        }
    }

    private func refreshInfo() {
        var text = pixelSize.width >= 2 ? "\(Int(pixelSize.width)) × \(Int(pixelSize.height))" : "等待画面…"
        if let r = recorder {
            let dur = startDate.map { Date().timeIntervalSince($0) } ?? 0
            text += "　|　录制中 \(humanTime(dur)) · \(humanBytes(fileSize(of: r.url))) · 丢帧 \(r.droppedFrames)"
        }
        infoLabel.stringValue = text
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            latestBuffer = buffer
            recorder?.appendVideo(sampleBuffer)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                if self.preview.pixelSize != size { self.preview.pixelSize = size }
                self.preview.show(pixelBuffer: buffer, displayBuffer: PreviewView.makeDisplayBuffer(buffer), enhanced: false)
            }
        } else {
            recorder?.appendAudio(sampleBuffer, track: 0)
        }
    }

    @objc private func toggleRecord(_ sender: Any?) {
        if recorder != nil {
            let r = recorder
            recorder = nil
            startDate = nil
            recordButton.title = "● 开始录制"
            r?.finish { urls, err in
                DispatchQueue.main.async {
                    if let first = urls.first {
                        self.onLog?("第二台 iPad 已保存：\(first.lastPathComponent)")
                    } else {
                        self.onLog?("第二台 iPad 录制失败：\(err ?? "未知")")
                    }
                }
            }
            return
        }
        guard pixelSize.width >= 2 else { NSSound.beep(); return }
        let url = recordingsDirectory().appendingPathComponent("iPad2 录屏 \(timestampName()).mov")
        let r = Recorder()
        do {
            try r.start(url: url, size: pixelSize, codec: .hevcHigh, fps: 30, withAudio: true)
            recorder = r
            startDate = Date()
            recordButton.title = "■ 停止录制"
            onLog?("第二台 iPad 开始录制：\(url.lastPathComponent)")
        } catch {
            onLog?("第二台 iPad 录制启动失败：\(error.localizedDescription)")
        }
    }

    func close() {
        timer?.invalidate()
        recorder?.finish { _, _ in }
        recorder = nil
        session?.stopRunning()
        session = nil
        window.orderOut(nil)
    }
}

/// 卡片容器：圆角 + 细描边 + 半透明底色，深浅色外观自动切换
final class CardView: NSView {
    var cornerRadius: CGFloat = 10 {
        didSet { needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.10)
                                    : NSColor.black.withAlphaComponent(0.08)).cgColor
        layer.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.045)
                                        : NSColor.white.withAlphaComponent(0.75)).cgColor
    }
}

//
//  CleanWindowOutput.swift
//  LunoScreenLink
//
//  输出纯净窗口：本工具只做这一件事——开一个只显示设备画面、没有任何控件的窗口，
//  让 OBS 的「窗口采集」、会议软件的「共享窗口」之类的功能直接抓它，
//  这样抓到的画面里绝不会混进本工具主界面的按钮和日志。
//
//  接线（在 main.swift 里只需要两行）：
//      CleanWindowOutput.shared.install()                    // 启动时调一次
//      CleanWindowOutput.shared.feed(...)                    // 每帧画面回调里调
//

import Cocoa
import AVFoundation
import QuartzCore

// MARK: - 纯净窗口本身

final class CleanOutputWindowController {

    private var window: NSWindow?
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var lastPixelSize: CGSize = .zero
    private var resizeObserver: NSObjectProtocol?

    /// 窗口标题：外部软件的窗口采集按标题找到它
    static let windowTitle = "LunoScreenLink 纯净画面"

    var isVisible: Bool { window?.isVisible ?? false }
    var onLog: ((String) -> Void)?
    var rawWindow: NSWindow? { window }

    // MARK: 开 / 关

    func show(pixelSize: CGSize) {
        let px = pixelSize.width > 2 && pixelSize.height > 2
            ? pixelSize
            : CGSize(width: 1718, height: 1200)
        lastPixelSize = px

        // 关键：按像素 1:1 映射。窗口的点尺寸 = 像素 ÷ 屏幕缩放，
        // Retina 上窗口只占 859×600 点，但渲染出的仍是 1718×1200 原生像素，抓画面不掉分辨率。
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let pointSize = CGSize(width: px.width / scale, height: px.height / scale)

        if window == nil {
            let w = BorderlessOutputWindow(
                contentRect: NSRect(origin: .zero, size: pointSize),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            w.title = Self.windowTitle
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.hasShadow = false
            w.ignoresMouseEvents = true          // 纯输出，不抢鼠标
            w.level = .normal
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            w.isMovableByWindowBackground = false
            // 无边框窗口本身没有最小化按钮，风格掩码里也不含 .miniaturizable，所以不存在被最小化抓不到的问题

            let host = NSView(frame: NSRect(origin: .zero, size: pointSize))
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.black.cgColor
            host.layer?.masksToBounds = true

            displayLayer.frame = host.bounds
            displayLayer.videoGravity = .resize
            displayLayer.backgroundColor = NSColor.black.cgColor
            host.layer?.addSublayer(displayLayer)

            w.contentView = host
            window = w
        }

        window?.setContentSize(pointSize)
        displayLayer.frame = NSRect(origin: .zero, size: pointSize)
        if !(window?.isVisible ?? false) {
            window?.orderFrontRegardless()
            attachBehindParentWindow()
        }
    }

    func resize(_ pixelSize: CGSize) {
        guard pixelSize.width > 2, pixelSize.height > 2, pixelSize != lastPixelSize else { return }
        lastPixelSize = pixelSize
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let pointSize = CGSize(width: pixelSize.width / scale, height: pixelSize.height / scale)
        window?.setContentSize(pointSize)
        displayLayer.frame = NSRect(origin: .zero, size: pointSize)
        if let w = window, w.parent != nil {
            positionInsideParent(w)
        }
    }

    func close() {
        if let ob = resizeObserver { NotificationCenter.default.removeObserver(ob) }
        resizeObserver = nil
        displayLayer.flush()
        window?.orderOut(nil)
        window = nil
    }

    // MARK: 送帧

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid else { return }
        if displayLayer.status == .failed { displayLayer.flush() }
        if displayLayer.isReadyForMoreMediaData || displayLayer.status == .failed {
            displayLayer.enqueue(sampleBuffer)
        }
    }

    // MARK: 躲到主界面后面

    /// 把纯净窗口变成主窗口的子窗口并排在下面（.below）：主窗口怎么拖它都跟着，且被完全盖住，用户看不见
    private func attachBehindParentWindow() {
        guard let clean = window else { return }
        guard let parent = Self.parentWindow() else {
            // 找不到主窗口就摆屏幕右上角，至少能看见画面
            if let screen = NSScreen.main {
                let vis = screen.visibleFrame
                let s = clean.frame.size
                clean.setFrameOrigin(NSPoint(x: vis.maxX - s.width - 16, y: vis.maxY - s.height - 16))
            }
            return
        }
        if clean.parent != nil { return }

        // 纯净窗口是「原生像素 1:1」尺寸，在 1x 显示器上可能比主界面还大。
        // 为了让它能被完全挡住，必要时先把主界面放大到铺满屏幕（只会变大一次，之后用户可以随便改）。
        let need = CGSize(width: clean.frame.width + 40, height: clean.frame.height + 60)
        if parent.frame.width < need.width || parent.frame.height < need.height {
            if let screen = parent.screen ?? NSScreen.main {
                let vis = screen.visibleFrame
                if vis.width >= need.width && vis.height >= need.height, parent.frame.size != vis.size {
                    parent.setFrame(vis, display: true)
                    onLog?("主界面已放大到铺满屏幕，让纯净窗口完全藏在后面（不改它的话会露出黑边）")
                }
            }
        }

        parent.addChildWindow(clean, ordered: .below)
        positionInsideParent(clean)

        // 主界面改变尺寸时重新摆一次，避免它从后面露出来
        if resizeObserver == nil {
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: parent, queue: .main
            ) { [weak self] _ in
                guard let self, let w = self.window, w.parent != nil else { return }
                self.positionInsideParent(w)
            }
        }
    }

    /// 摆到主窗口内容区内部，保证被完全遮住
    private func positionInsideParent(_ clean: NSWindow) {
        guard let parent = clean.parent else { return }
        let pb = parent.frame
        let cs = clean.frame.size
        var origin = NSPoint(x: pb.midX - cs.width / 2, y: pb.midY - cs.height / 2)
        if cs.width > pb.width || cs.height > pb.height {
            origin = NSPoint(x: pb.minX, y: pb.minY)
        }
        clean.setFrameOrigin(origin)
    }

    /// 找应用自己的主界面窗口（排除纯净窗口本身和其他面板）
    private static func parentWindow() -> NSWindow? {
        if let main = NSApp.mainWindow, !(main is BorderlessOutputWindow) { return main }
        return NSApp.windows.first { w in
            !(w is BorderlessOutputWindow) && w.isVisible && w.styleMask.contains(.titled)
        }
    }
}

/// 无边框窗口默认不能成为 key window；这里允许，方便它作为子窗口跟随主窗口
final class BorderlessOutputWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - 对外单例

final class CleanWindowOutput {

    static let shared = CleanWindowOutput()

    private let clean = CleanOutputWindowController()
    private var lastPixelSize = CGSize(width: 1718, height: 1200)

    /// 状态写进主界面日志（可选接线）
    var onLog: ((String) -> Void)?
    /// 纯净窗口开关状态回调（可选接线）
    var onStateChange: ((Bool) -> Void)?

    var isOn: Bool { clean.isVisible }

    // MARK: 安装菜单（启动时调一次）

    func install() {
        clean.onLog = { [weak self] s in self?.log(s) }
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        if appMenu.items.contains(where: { $0.action == #selector(menuToggle) && $0.target === self }) { return }

        let item = NSMenuItem(
            title: "输出纯净窗口（方便直播 / 会议软件抓画面）",
            action: #selector(menuToggle),
            keyEquivalent: ""
        )
        item.target = self
        item.toolTip = "开一个只有设备画面、没有任何按钮和日志的窗口，供 OBS 窗口采集、会议软件共享窗口直接抓；再点一次收起"
        appMenu.insertItem(item, at: min(3, appMenu.items.count))
        appMenu.insertItem(NSMenuItem.separator(), at: min(4, appMenu.items.count))
    }

    @objc private func menuToggle() {
        toggle()
        refreshMenuTitle()
    }

    /// 也给主界面按钮用
    func toggle() { isOn ? close() : open() }

    func open() {
        clean.show(pixelSize: lastPixelSize)
        onStateChange?(true)
        log("纯净窗口已输出：\(Int(lastPixelSize.width))×\(Int(lastPixelSize.height)) 原生像素，躲在主界面后面。在 OBS 里加「窗口采集」选「\(CleanOutputWindowController.windowTitle)」即可。")
    }

    func close() {
        if let w = clean.rawWindow { w.parent?.removeChildWindow(w) }
        clean.close()
        onStateChange?(false)
        log("纯净窗口已收起")
    }

    // MARK: 送帧（每帧画面回调里调）

    /// 有 CVPixelBuffer + 格式描述时用这个。
    /// 窗口操作必须在主线程，所以统一切回 main（每帧一个 block，开销可忽略；没开窗时直接返回）
    func feed(pixelBuffer: CVPixelBuffer, format: CMFormatDescription?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.clean.isVisible else { return }
            self.lastPixelSize = CGSize(width: CGFloat(CVPixelBufferGetWidth(pixelBuffer)),
                                        height: CGFloat(CVPixelBufferGetHeight(pixelBuffer)))
            self.clean.resize(self.lastPixelSize)
            guard let sb = Self.makeSampleBuffer(pixelBuffer: pixelBuffer, format: format) else { return }
            self.clean.enqueue(sb)
        }
    }

    /// 已经有 CMSampleBuffer 时用这个（和送预览层的是同一个 buffer，可以直接复用）
    func feed(sampleBuffer: CMSampleBuffer) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.clean.isVisible else { return }
            if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
                self.lastPixelSize = CGSize(width: CGFloat(CVPixelBufferGetWidth(pb)),
                                            height: CGFloat(CVPixelBufferGetHeight(pb)))
                self.clean.resize(self.lastPixelSize)
            }
            self.clean.enqueue(sampleBuffer)
        }
    }

    private static func makeSampleBuffer(pixelBuffer: CVPixelBuffer, format: CMFormatDescription?) -> CMSampleBuffer? {
        var fmt = format
        if fmt == nil {
            var f: CMFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                        imageBuffer: pixelBuffer,
                                                        formatDescriptionOut: &f)
            fmt = f
        }
        guard let fmt else { return nil }

        let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                        presentationTimeStamp: now,
                                        decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                             imageBuffer: pixelBuffer,
                                                             formatDescription: fmt,
                                                             sampleTiming: &timing,
                                                             sampleBufferOut: &out)
        return status == noErr ? out : nil
    }

    // MARK: 杂项

    private func log(_ s: String) {
        NSLog("[LunoScreenLink 纯净窗口] %@", s)
        onLog?(s)
    }

    private func refreshMenuTitle() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        for item in appMenu.items where item.action == #selector(menuToggle) && item.target === self {
            item.title = isOn ? "收起纯净窗口" : "输出纯净窗口（方便直播 / 会议软件抓画面）"
        }
    }
}

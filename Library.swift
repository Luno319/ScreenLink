//
//  LunoScreenLink —— 录制文件列表 + 画中画位置拖拽面板
//

import AppKit
import AVFoundation

// MARK: - 录制文件列表

final class RecordingLibraryWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {

    final class Item {
        let url: URL
        let size: Int64
        let modified: Date
        var duration: Double = 0
        var thumb: NSImage?
        var isPicture: Bool

        init(url: URL, size: Int64, modified: Date) {
            self.url = url
            self.size = size
            self.modified = modified
            self.isPicture = ["png", "jpg", "jpeg", "heic"].contains(url.pathExtension.lowercased())
        }

        var name: String { url.lastPathComponent }
    }

    private var window: NSWindow?
    private let table = NSTableView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var items: [Item] = []
    private var loading = false
    private var converting = Set<String>()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    func show() {
        if window == nil { build() }
        reload()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "LunoScreenLink — 录制文件"
        w.minSize = NSSize(width: 720, height: 400)

        let root = NSView()

        table.rowHeight = 46
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.doubleAction = #selector(playSelected(_:))
        table.target = self

        let cols: [(String, String, CGFloat)] = [
            ("thumb", "", 96),
            ("name", "文件", 380),
            ("dur", "时长", 80),
            ("size", "大小", 90),
            ("date", "时间", 110)
        ]
        for (id, title, width) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = width
            c.minWidth = 50
            table.addTableColumn(c)
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let playButton = NSButton(title: "播放 / 打开", target: self, action: #selector(playSelected(_:)))
        let revealButton = NSButton(title: "在 Finder 中显示", target: self, action: #selector(revealSelected(_:)))
        let convertButton = NSButton(title: "转为 mp4", target: self, action: #selector(convertSelected(_:)))
        let deleteButton = NSButton(title: "删除", target: self, action: #selector(deleteSelected(_:)))
        let refreshButton = NSButton(title: "刷新", target: self, action: #selector(refreshTapped(_:)))
        for b in [playButton, revealButton, convertButton, deleteButton, refreshButton] {
            b.bezelStyle = .rounded
        }

        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let bar = NSStackView(views: [playButton, revealButton, convertButton, deleteButton, refreshButton, statusLabel])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 8, right: 10)
        bar.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(scroll)
        root.addSubview(bar)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        w.contentView = root
        w.center()
        window = w
    }

    @objc private func refreshTapped(_ sender: Any?) { reload() }

    private func reload() {
        let dir = recordingsDirectory()
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir,
                                                               includingPropertiesForKeys: keys,
                                                               options: [.skipsHiddenFiles])) ?? []
        var list: [Item] = []
        for u in urls {
            let ext = u.pathExtension.lowercased()
            guard ["mov", "mp4", "png", "jpg", "jpeg"].contains(ext) else { continue }
            let values = try? u.resourceValues(forKeys: Set(keys))
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentModificationDate ?? Date.distantPast
            list.append(Item(url: u, size: size, modified: date))
        }
        items = list.sorted { $0.modified > $1.modified }
        table.reloadData()
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        statusLabel.stringValue = "共 \(items.count) 个 · \(humanBytes(total)) · \(dir.path)"
        loadMetadata()
    }

    private func loadMetadata() {
        guard !loading else { return }
        loading = true
        let batch = items
        let group = DispatchGroup()
        for it in batch {
            if it.isPicture {
                it.thumb = NSImage(contentsOf: it.url)
                continue
            }
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let asset = AVURLAsset(url: it.url)
                let seconds = CMTimeGetSeconds(asset.duration)
                var image: NSImage?
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 220, height: 220)
                let at = CMTime(seconds: seconds.isFinite ? max(0.1, seconds * 0.15) : 0.1,
                                preferredTimescale: 600)
                if let cg = try? gen.copyCGImage(at: at, actualTime: nil) {
                    image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width), height: CGFloat(cg.height)))
                }
                DispatchQueue.main.async {
                    if seconds.isFinite { it.duration = seconds }
                    it.thumb = image
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.loading = false
            self?.table.reloadData()
        }
    }

    private var selectedItems: [Item] {
        items.indices.contains(table.selectedRow) ? [items[table.selectedRow]] : []
    }

    // MARK: 表格数据

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, items.indices.contains(row) else { return nil }
        let item = items[row]
        let id = column.identifier

        if id.rawValue == "thumb" {
            let cell = NSTableCellView()
            let iv = NSImageView()
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(iv)
            cell.imageView = iv
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 78),
                iv.heightAnchor.constraint(equalToConstant: 38)
            ])
            iv.image = item.thumb
            return cell
        }

        let cell = NSTableCellView()
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = .byTruncatingMiddle
        tf.font = NSFont.systemFont(ofSize: 12)
        cell.addSubview(tf)
        cell.textField = tf
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        switch id.rawValue {
        case "name":
            tf.stringValue = item.name
            if converting.contains(item.name) {
                tf.stringValue = "转码中… " + item.name
                tf.textColor = .systemOrange
            }
        case "dur":
            tf.stringValue = item.isPicture ? "图片" : (item.duration > 0 ? humanTime(item.duration) : "…")
            tf.textColor = .secondaryLabelColor
        case "size":
            tf.stringValue = humanBytes(item.size)
            tf.textColor = .secondaryLabelColor
        case "date":
            tf.stringValue = Self.dateFormatter.string(from: item.modified)
            tf.textColor = .secondaryLabelColor
        default:
            tf.stringValue = ""
        }
        return cell
    }

    // MARK: 操作

    @objc private func playSelected(_ sender: Any?) {
        guard let item = selectedItems.first else { NSSound.beep(); return }
        NSWorkspace.shared.open(item.url)
    }

    @objc private func revealSelected(_ sender: Any?) {
        let urls = selectedItems.map { $0.url }
        guard !urls.isEmpty else { NSSound.beep(); return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc private func convertSelected(_ sender: Any?) {
        let targets = selectedItems.filter { $0.url.pathExtension.lowercased() == "mov" && !converting.contains($0.name) }
        guard !targets.isEmpty else {
            statusLabel.stringValue = "选中的文件里没有可转的 .mov（png / mp4 不需要转）"
            NSSound.beep()
            return
        }
        // 选中的是同一次录制的分段 → 合并成一条 mp4，而不是转出一堆碎文件
        if targets.count > 1, let group = Transcoder.mergeGroup(targets.map { $0.url }) {
            for item in targets { converting.insert(item.name) }
            let dst = group.files[0].deletingLastPathComponent()
                .appendingPathComponent(group.baseName)
                .appendingPathExtension("mp4")
            statusLabel.stringValue = "正在合并 \(group.files.count) 段并转码 \(dst.lastPathComponent) …（后台进行，可继续操作）"
            Transcoder.transcode(sources: group.files, destination: dst) { [weak self] out, err in
                guard let self else { return }
                for item in targets { self.converting.remove(item.name) }
                if let out {
                    self.statusLabel.stringValue = "合并完成：\(out.lastPathComponent) · \(group.files.count) 段 · \(humanBytes(fileSize(of: out)))"
                } else {
                    self.statusLabel.stringValue = "合并转码失败：\(err ?? "未知原因")"
                }
                self.reload()
            }
            table.reloadData()
            return
        }
        for item in targets {
            converting.insert(item.name)
            let src = item.url
            let dst = src.deletingPathExtension().appendingPathExtension("mp4")
            statusLabel.stringValue = "正在转码 \(src.lastPathComponent) …（后台进行，可继续操作）"
            Transcoder.transcode(source: src, destination: dst) { [weak self] out, err in
                guard let self else { return }
                self.converting.remove(item.name)
                if let out {
                    self.statusLabel.stringValue = "转码完成：\(out.lastPathComponent) · \(humanBytes(fileSize(of: out)))"
                } else {
                    self.statusLabel.stringValue = "转码失败：\(err ?? "未知原因")"
                }
                self.reload()
            }
        }
        table.reloadData()
    }

    @objc private func deleteSelected(_ sender: Any?) {
        let targets = selectedItems
        guard !targets.isEmpty else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = targets.count == 1 ? "要删除「\(targets[0].name)」吗？" : "要删除这 \(targets.count) 个文件吗？"
        alert.informativeText = "文件会直接进废纸篓，可以从废纸篓找回。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for item in targets {
            do {
                try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
            } catch {
                statusLabel.stringValue = "删除失败：\(error.localizedDescription)"
            }
        }
        reload()
    }
}

// MARK: - 画中画位置拖拽面板

final class PiPLayoutPanel: NSObject {
    private let window: NSWindow
    private let canvas: PiPLayoutCanvas

    init(screenSize: CGSize, padSize: CGSize, origin: CGPoint, widthFraction: Double,
         onChange: @escaping (CGPoint, Double) -> Void) {
        let rect = NSRect(x: 0, y: 0, width: 620, height: 420)
        window = NSWindow(contentRect: rect,
                          styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        canvas = PiPLayoutCanvas(frame: rect)
        super.init()
        window.title = "拖动 iPad 小窗：松手即生效（当前录制也会跟着变）"
        // 浮在其他窗口上面，拖的时候不会被主窗口挡住
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        canvas.screenSize = screenSize
        canvas.padSize = padSize
        canvas.origin = origin
        canvas.widthFraction = widthFraction
        canvas.onChange = onChange
        canvas.autoresizingMask = [.width, .height]
        window.contentView = canvas
        window.center()
    }

    func show() { window.makeKeyAndOrderFront(nil) }
}

final class PiPLayoutCanvas: NSView {
    var screenSize = CGSize(width: 16, height: 10)
    var padSize = CGSize(width: 1718, height: 1200)
    /// 小窗左下角在屏幕里的归一化位置（0…1，原点在左下角，和录出来的成片一致）
    var origin = CGPoint(x: 0.62, y: 0.04)
    var widthFraction: Double = 0.34
    var onChange: ((CGPoint, Double) -> Void)?

    override var isFlipped: Bool { true }

    private var screenRect: CGRect {
        let pad: CGFloat = 24
        let availW = max(40, bounds.width - pad * 2)
        let availH = max(40, bounds.height - pad * 2 - 26)
        let aspect = screenSize.width > 1 ? screenSize.height / screenSize.width : 0.62
        var w = availW
        var h = w * aspect
        if h > availH { h = availH; w = h / aspect }
        return CGRect(x: (bounds.width - w) / 2, y: pad + 26, width: w, height: h)
    }

    private var padRect: CGRect {
        let s = screenRect
        let w = s.width * CGFloat(widthFraction)
        let aspect = padSize.width > 1 ? padSize.height / padSize.width : 0.7
        let h = w * aspect
        var x = s.minX + CGFloat(origin.x) * s.width
        var yTop = s.maxY - (CGFloat(origin.y) * s.height + h)
        x = min(max(x, s.minX), s.maxX - w)
        yTop = min(max(yTop, s.minY), s.maxY - h)
        return CGRect(x: x, y: yTop, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()

        let s = screenRect
        NSColor(calibratedWhite: 0.18, alpha: 1).setFill()
        NSBezierPath(roundedRect: s, xRadius: 10, yRadius: 10).fill()
        let screenLabel = "Mac 屏幕（录到的画面）"
        screenLabel.draw(at: NSPoint(x: s.minX + 10, y: s.minY - 20),
                         withAttributes: [.font: NSFont.systemFont(ofSize: 11),
                                          .foregroundColor: NSColor.secondaryLabelColor])

        let p = padRect
        NSColor(calibratedRed: 0.20, green: 0.55, blue: 1.0, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: p, xRadius: 6, yRadius: 6).fill()
        NSColor.white.setStroke()
        let border = NSBezierPath(roundedRect: p.insetBy(dx: -3, dy: -3), xRadius: 8, yRadius: 8)
        border.lineWidth = 3
        border.stroke()
        "iPad · 拖我".draw(at: NSPoint(x: p.minX + 8, y: p.midY - 8),
                          withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                           .foregroundColor: NSColor.white])

        let hint = String(format: "小窗宽 %.0f%% · 位置 %.0f%%, %.0f%%", widthFraction * 100,
                          origin.x * 100, origin.y * 100)
        hint.draw(at: NSPoint(x: s.minX + 10, y: s.maxY + 6),
                  withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                                   .foregroundColor: NSColor.secondaryLabelColor])
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if padRect.insetBy(dx: -10, dy: -10).contains(point) {
            dragAnchor = CGPoint(x: point.x - padRect.minX, y: point.y - padRect.minY)
        } else {
            dragAnchor = CGPoint(x: padRect.width / 2, y: padRect.height / 2)
            apply(point: point)
        }
    }

    private var dragAnchor: CGPoint = .zero

    override func mouseDragged(with event: NSEvent) {
        apply(point: convert(event.locationInWindow, from: nil))
    }

    private func apply(point: NSPoint) {
        let s = screenRect
        let w = s.width * CGFloat(widthFraction)
        let aspect = padSize.width > 1 ? padSize.height / padSize.width : 0.7
        let h = w * aspect
        var x = point.x - dragAnchor.x
        var yTop = point.y - dragAnchor.y
        x = min(max(x, s.minX), s.maxX - w)
        yTop = min(max(yTop, s.minY), s.maxY - h)
        let nx = s.width > 1 ? (x - s.minX) / s.width : 0
        let ny = s.height > 1 ? (s.maxY - (yTop + h)) / s.height : 0
        origin = CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
        needsDisplay = true
        onChange?(origin, widthFraction)
    }
}

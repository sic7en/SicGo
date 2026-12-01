import AppKit
import AVFoundation
import CoreImage

@MainActor
final class VideoEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let editor: EditorWindow
    let source: URL
    let project: URL
    let duration: Double
    private let frameStep: Double
    private let player: AVPlayer
    private let generator: AVAssetImageGenerator
    private let videoOutput: AVPlayerItemVideoOutput
    private let sourceTransform: CGAffineTransform
    private let previewContext = CIContext(options: [.cacheIntermediates: false])
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var reachedEnd = false
    private var frameTask: Task<Void, Never>?
    private var frameRevision = 0
    private var exportTask: Task<Void, Never>?
    private var selectedMark: UUID?
    private var refreshing = false
    private var timelineEditing = false
    private let play = NSButton(title: "播放", target: nil, action: nil)
    private let timeLabel = NSTextField(labelWithString: "")
    private let feedback = NSImageView()
    private var previewFailed = false
    private let progressValue = NSTextField(labelWithString: "")
    private var exportFooter: NSStackView!
    private let table = NSTableView()
    private let startField = NSTextField(string: "0")
    private let endField = NSTextField(string: "0")
    private let mute = NSButton(checkboxWithTitle: "静音", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let cancel = NSButton(title: "取消导出", target: nil, action: nil)
    private var controls: NSView!
    private var timeline: VideoTimeline!
    private let annotationScroll = NSScrollView()
    private var annotationHeight: NSLayoutConstraint!
    private var selectionInspector: NSStackView!
    private let selectedIcon = NSImageView()
    private var timingPopover: NSPopover?
    private var thumbnailTask: Task<Void, Never>?

    private var isExporting: Bool { exportTask != nil }
    private var document: EditorDocument { editor.canvas.document }

    static func open(_ url: URL) async throws -> VideoEditor {
        let manager = FileManager.default
        let project: URL, source: URL
        if url.pathExtension.lowercased() == "sicgovideo" {
            project = url
            source = try VideoProject.sourceURL(for: url)
        } else {
            let movies = manager.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            let folder = movies.appendingPathComponent("SicGo/Projects", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            source = folder.appendingPathComponent("source." + url.pathExtension.lowercased())
            do { try await Task.detached { try FileManager.default.copyItem(at: url, to: source) }.value }
            catch { try? manager.removeItem(at: folder); throw error }
            project = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".sicgovideo")
        }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let rate = try await track.load(.nominalFrameRate)
        let frameStep = rate > 0 ? 1 / Double(rate) : 1 / 30
        let transform = try await track.load(.preferredTransform)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: frameStep, preferredTimescale: 60000)
        generator.requestedTimeToleranceAfter = .zero
        let first = try await generator.image(at: .zero).image
        let result = VideoEditor(source: source, project: project, duration: duration, frameStep: frameStep, transform: transform, generator: generator, firstFrame: first)
        if manager.fileExists(atPath: project.path) {
            let position = try VideoProject.restore(from: project, into: result.document, duration: duration)
            result.seek(to: position)
        }
        result.player.isMuted = result.document.state.muted
        try result.save()
        result.refresh()
        return result
    }

    private init(source: URL, project: URL, duration: Double, frameStep: Double, transform: CGAffineTransform, generator: AVAssetImageGenerator, firstFrame: CGImage) {
        self.source = source; self.project = project; self.duration = duration; self.frameStep = frameStep; self.generator = generator
        sourceTransform = transform
        videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        let item = AVPlayerItem(url: source); item.add(videoOutput)
        player = AVPlayer(playerItem: item)
        editor = EditorWindow(image: firstFrame, title: project.deletingPathExtension().lastPathComponent)
        super.init()
        document.videoDuration = duration; document.videoTime = 0
        var state = document.state; state.trimEnd = duration; document.preview(state)
        buildControls(); editor.useVideoLabels()
        editor.copyOverride = { [weak self] in self?.export(closeAfter: false) }
        editor.doneOverride = { [weak self] in self?.export(closeAfter: true) }
        editor.shouldClose = { [weak self] in
            guard let self else { return true }
            if self.isExporting { NSSound.beep(); return false }
            self.pause()
            do { try self.save(); return true } catch { self.report(error); return false }
        }
        editor.canvas.willInteract = { [weak self] in self?.pause() }
        editor.onRefresh = { [weak self] in self?.refresh() }
        document.committed = { [weak self] in
            guard let self else { return }
            do { try self.save() } catch { self.report(error) }
            self.player.isMuted = self.document.state.muted
            self.requestFrame(force: true)
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reachedEnd = true; self?.pause() }
        }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: max(frameStep, 1 / 30), preferredTimescale: 60000), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.player.rate > 0 else { return }
                if time.seconds >= min(self.duration, self.document.state.trimEnd) - 0.02 {
                    self.reachedEnd = true; self.pause(); return
                }
                self.renderPlaybackFrame(at: time)
            }
        }
    }

    private func renderPlaybackFrame(at time: CMTime) {
        guard let pixel = videoOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        let transformed = CIImage(cvPixelBuffer: pixel).transformed(by: sourceTransform)
        let normalized = transformed.transformed(by: CGAffineTransform(translationX: -transformed.extent.minX, y: -transformed.extent.minY))
        guard let image = previewContext.createCGImage(normalized, from: normalized.extent) else { return }
        do {
            let frame = try VideoFrames.apply(document.state.imageEdits, to: image)
            document.videoTime = time.seconds
            document.replaceVideoFrame(frame)
        } catch {
            player.pause(); previewFailed = true
            showFeedback("exclamationmark.triangle", "预览失败：\(error.localizedDescription)")
        }
    }
    func close() {
        player.pause()
        if let observer { player.removeTimeObserver(observer); self.observer = nil }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        frameTask?.cancel(); thumbnailTask?.cancel(); generator.cancelAllCGImageGeneration()
        try? save()
    }
    private func save() throws {
        try VideoProject.save(document: document, sourceName: source.lastPathComponent,
                              playhead: document.videoTime ?? 0, to: project)
    }
    private func buildControls() {
        play.target = self; play.action = #selector(togglePlay)
        play.title = ""; play.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "播放")
        play.isBordered = false; play.toolTip = "播放 / 暂停（空格）"
        let previous = symbolButton("backward.frame", "上一帧（←）", #selector(previousFrame))
        let next = symbolButton("forward.frame", "下一帧（→）", #selector(nextFrame))
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.widthAnchor.constraint(equalToConstant: 150).isActive = true
        mute.title = ""; mute.setButtonType(.pushOnPushOff)
        mute.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: "静音")
        mute.imagePosition = .imageOnly; mute.isBordered = false; mute.toolTip = "静音"
        mute.target = self; mute.action = #selector(toggleMute)
        let files = NSPopUpButton(frame: .zero, pullsDown: true)
        files.isBordered = false; files.addItem(withTitle: "文件")
        for (title, action) in [("显示原视频", #selector(revealSource)), ("显示编辑项目", #selector(revealProject)),
                                ("还原完整时长", #selector(resetTrim))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; files.menu?.addItem(item)
        }
        let spacer = NSView()
        let playback = NSStackView(views: [previous, play, next, timeLabel, spacer, feedback, mute, files])
        playback.spacing = 12; playback.alignment = .centerY
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        timeline = VideoTimeline(document: document, duration: duration)
        timeline.heightAnchor.constraint(equalToConstant: 82).isActive = true
        timeline.seek = { [weak self] in self?.seek(to: $0) }
        timeline.beginTrim = { [weak self] in self?.pause(); self?.editor.canvas.prepareForTimeChange() }
        timeline.endTrim = { [weak self] in self?.refresh() }
        let column = NSTableColumn(identifier: .init("annotation"))
        column.width = 850; column.minWidth = 350; column.resizingMask = .autoresizingMask
        table.addTableColumn(column); table.headerView = nil; table.delegate = self; table.dataSource = self
        table.style = .plain
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]; table.backgroundColor = .clear
        table.rowHeight = 28; table.intercellSpacing = .zero; table.allowsEmptySelection = true
        annotationScroll.documentView = table; annotationScroll.hasVerticalScroller = true
        annotationScroll.automaticallyAdjustsContentInsets = false
        annotationScroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        annotationScroll.drawsBackground = false; annotationScroll.borderType = .noBorder
        annotationHeight = annotationScroll.heightAnchor.constraint(equalToConstant: 0); annotationHeight.isActive = true
        for (field, name) in [(startField, "标注起始秒"), (endField, "标注结束秒")] {
            field.widthAnchor.constraint(equalToConstant: 80).isActive = true
            field.setAccessibilityLabel(name)
            let formatter = NumberFormatter()
            formatter.minimum = 0; formatter.maximumFractionDigits = 3; formatter.allowsFloats = true
            formatter.locale = Locale(identifier: "en_US_POSIX"); field.formatter = formatter
        }
        selectedIcon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        selectedIcon.widthAnchor.constraint(equalToConstant: 24).isActive = true
        selectedIcon.heightAnchor.constraint(equalToConstant: 24).isActive = true
        selectionInspector = NSStackView(views: [selectedIcon,
            symbolButton("arrow.right.to.line", "从当前播放位置开始显示", #selector(startAtPlayhead)),
            symbolButton("arrow.left.to.line", "在当前播放位置结束显示", #selector(endAtPlayhead)),
            symbolButton("diamond", "记录当前帧的位置关键帧", #selector(addKeyframe)),
            symbolButton("clock", "精确调整标注的起止时间", #selector(showTiming)),
            symbolButton("trash", "删除所选标注", #selector(deleteMark))])
        selectionInspector.spacing = 12
        selectionInspector.isHidden = true
        feedback.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        feedback.widthAnchor.constraint(equalToConstant: 18).isActive = true
        feedback.isHidden = true
        progress.minValue = 0; progress.maxValue = 1; progress.isIndeterminate = false; progress.style = .bar
        progress.widthAnchor.constraint(equalToConstant: 130).isActive = true
        progressValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        cancel.title = ""; cancel.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "取消导出")
        cancel.isBordered = false; cancel.toolTip = "取消导出"; cancel.setAccessibilityLabel("取消导出")
        cancel.target = self; cancel.action = #selector(cancelExport)
        let footer = NSStackView(views: [progress, progressValue, cancel]); footer.spacing = 8
        exportFooter = footer; footer.isHidden = true
        let separator = NSBox(); separator.boxType = .separator
        let stack = NSStackView(views: [separator, playback, timeline, annotationScroll, selectionInspector, footer])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        stack.setCustomSpacing(12, after: separator)
        for view in [separator, playback, timeline!, annotationScroll, footer] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        controls = stack
        let root = NSView(), canvas = editor.canvas
        root.addSubview(canvas); root.addSubview(stack)
        canvas.translatesAutoresizingMaskIntoConstraints = false; stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: root.topAnchor), canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor), canvas.bottomAnchor.constraint(equalTo: stack.topAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            canvas.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)])
        editor.videoContent = root; editor.window?.contentView = root
        editor.window?.contentMinSize = CGSize(width: 780, height: 430)
        editor.window?.setContentSize(CGSize(width: 960, height: 720))
        canvas.onTogglePlayback = { [weak self] in self?.togglePlay() }
        canvas.onStepPlayback = { [weak self] offset in self?.stepFrame(offset) }
        loadThumbnails()
    }
    private func symbolButton(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
        button.isBordered = false; button.toolTip = label; button.setAccessibilityLabel(label)
        button.widthAnchor.constraint(equalToConstant: 26).isActive = true
        return button
    }
    private func loadThumbnails() {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 200, height: 100)
        thumbnailTask = Task { [weak self] in
            guard let self else { return }
            var images: [CGImage] = []
            for index in 0..<12 {
                guard !Task.isCancelled else { return }
                let time = CMTime(seconds: self.duration * (Double(index) + 0.5) / 12, preferredTimescale: 600)
                if let image = try? await generator.image(at: time).image { images.append(image) }
            }
            if !Task.isCancelled { self.timeline.thumbnails = images }
        }
    }
    @objc private func previousFrame() { stepFrame(-1) }
    @objc private func nextFrame() { stepFrame(1) }
    private func stepFrame(_ offset: Double) { seek(to: (document.videoTime ?? 0) + offset * frameStep) }
    @objc private func toggleMute() {
        let muted = mute.state == .on
        pause(); document.change { $0.muted = muted }; player.isMuted = muted
    }
    @objc private func resetTrim() {
        pause(); document.change { $0.trimStart = 0; $0.trimEnd = duration }
    }
    @objc private func startAtPlayhead() { setBoundary(start: true) }
    @objc private func endAtPlayhead() { setBoundary(start: false) }
    private func setBoundary(start: Bool) {
        guard let index = document.state.marks.firstIndex(where: { $0.id == selectedMark }) else { return }
        pause()
        let time = document.videoTime ?? 0, mark = document.state.marks[index]
        guard start ? time < mark.endTime : time > mark.startTime else { NSSound.beep(); return }
        document.change {
            if start { $0.marks[index].startTime = time } else { $0.marks[index].endTime = time }
        }
    }
    @objc private func showTiming(_ sender: NSButton) {
        let popover = NSPopover(); popover.behavior = .transient
        let view = NSStackView(views: [NSTextField(labelWithString: "标注时间（秒）"), startField, endField,
                                     button("应用", #selector(applyTiming))])
        view.orientation = .vertical; view.alignment = .leading; view.spacing = 10
        view.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        let controller = NSViewController(); controller.view = view
        popover.contentViewController = controller; timingPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }
    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }
    private func refresh() {
        guard !refreshing else { return }
        refreshing = true; defer { refreshing = false }
        let time = document.videoTime ?? 0
        timeLabel.stringValue = String(format: "%.2f / %.2f 秒", time, duration)
        play.image = NSImage(systemSymbolName: player.rate > 0 ? "pause.fill" : "play.fill", accessibilityDescription: player.rate > 0 ? "暂停" : "播放")
        play.setAccessibilityLabel(player.rate > 0 ? "暂停" : "播放")
        timeline?.needsDisplay = true
        annotationHeight?.constant = min(112, CGFloat(document.state.marks.count) * 28)
        annotationScroll.isHidden = document.state.marks.isEmpty
        selectionInspector?.isHidden = selectedMark == nil
        if let selected = editor.canvas.selectedAnnotationID { selectedMark = selected }
        if let selectedMark, !document.state.marks.contains(where: { $0.id == selectedMark }) { self.selectedMark = nil }
        selectionInspector?.isHidden = selectedMark == nil
        if let mark = document.state.marks.first(where: { $0.id == selectedMark }) {
            selectedIcon.image = NSImage(systemSymbolName: mark.tool.symbol, accessibilityDescription: mark.tool.label)
            selectedIcon.contentTintColor = mark.color
            selectedIcon.toolTip = mark.tool.label; selectedIcon.setAccessibilityLabel(mark.tool.label)
        }
        if !timelineEditing, player.rate == 0 { table.reloadData() }
        if let index = document.state.marks.firstIndex(where: { $0.id == selectedMark }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            let mark = document.state.marks[index]
            setField(startField, value: mark.startTime); setField(endField, value: min(duration, mark.endTime))
        }
        mute.state = document.state.muted ? .on : .off
    }
    private func setField(_ field: NSTextField, value: Double) {
        if field.currentEditor() == nil { field.stringValue = String(format: "%.3f", value) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { document.state.marks.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let mark = document.state.marks[row]
        let timeline = AnnotationTimeline(document: document, mark: mark, duration: duration)
        timeline.enabled = { [weak self] in self?.isExporting == false }
        timeline.begin = { [weak self] in
            guard let self else { return }
            self.timelineEditing = true; self.pause(); self.editor.canvas.finishText()
            self.selectedMark = mark.id
        }
        timeline.select = { [weak self] time in
            self?.seek(to: time); self?.editor.canvas.selectAnnotation(mark.id)
        }
        timeline.end = { [weak self] in self?.timelineEditing = false; self?.refresh() }
        return timeline
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !refreshing, table.selectedRow >= 0, table.selectedRow < document.state.marks.count else { return }
        let mark = document.state.marks[table.selectedRow]; selectedMark = mark.id
        if !mark.visible(at: document.videoTime) { seek(to: mark.startTime) } else { pause() }
        editor.canvas.selectAnnotation(mark.id); refresh()
    }
    @objc private func togglePlay() {
        guard !isExporting else { return }
        if player.rate > 0 { pause() }
        else {
            editor.canvas.prepareForTimeChange()
            if reachedEnd || (document.videoTime ?? 0) >= min(duration, document.state.trimEnd) - 0.02 ||
                (document.videoTime ?? 0) < document.state.trimStart { seek(to: document.state.trimStart) }
            player.play(); refresh()
        }
    }
    private func pause() {
        player.pause(); refresh()
        do { try save() } catch { report(error) }
    }
    private func seek(to time: Double) {
        guard !isExporting else { return }
        reachedEnd = false
        player.pause(); editor.canvas.prepareForTimeChange()
        document.videoTime = max(0, min(max(0, duration - frameStep), time))
        player.seek(to: CMTime(seconds: document.videoTime ?? 0, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        requestFrame(force: true); refresh()
        do { try save() } catch { report(error) }
    }
    private func requestFrame(force: Bool = false) {
        if frameTask != nil && !force { return }
        frameRevision += 1
        let revision = frameRevision, time = document.videoTime ?? 0
        frameTask?.cancel()
        if force { generator.cancelAllCGImageGeneration() }
        frameTask = Task { [weak self] in
            guard let self else { return }
            defer { if revision == self.frameRevision { self.frameTask = nil } }
            do {
                let frame = try await self.generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
                guard !Task.isCancelled, revision == self.frameRevision else { return }
                let processed = try VideoFrames.apply(self.document.state.imageEdits, to: frame)
                self.document.replaceVideoFrame(processed)
                if self.previewFailed { self.previewFailed = false; self.feedback.isHidden = true }
            } catch {
                if !Task.isCancelled, revision == self.frameRevision {
                    self.player.pause(); self.previewFailed = true
                    self.showFeedback("exclamationmark.triangle", "预览失败：\(error.localizedDescription)")
                }
            }
        }
    }
    @objc private func applyTiming() {
        guard !isExporting, let index = document.state.marks.firstIndex(where: { $0.id == selectedMark }) else { return }
        let start = startField.doubleValue, end = endField.doubleValue
        pause(); editor.canvas.finishText()
        guard start >= 0, end > start, end <= duration else { NSSound.beep(); return }
        document.change { $0.marks[index].startTime = start; $0.marks[index].endTime = end }
        timingPopover?.close(); refresh()
    }
    @objc private func addKeyframe() {
        guard !isExporting, let index = document.state.marks.firstIndex(where: { $0.id == selectedMark }) else { return }
        pause(); editor.canvas.finishText()
        let time = document.videoTime ?? 0, mark = document.state.marks[index].positioned(at: document.videoTime)
        guard mark.visible(at: time) else { NSSound.beep(); return }
        document.change { state in
            if state.marks[index].keyframes.isEmpty, time > mark.startTime {
                state.marks[index].keyframes.append(PositionKeyframe(time: mark.startTime, frame: mark.frame, angle: mark.angle))
            }
            state.marks[index].keyframes.removeAll { abs($0.time - time) < 0.001 }
            state.marks[index].keyframes.append(PositionKeyframe(time: time, frame: mark.frame, angle: mark.angle))
        }
        showFeedback("diamond.fill", "已记录当前帧的位置关键帧")
    }
    @objc private func deleteMark() {
        guard !isExporting, let selectedMark else { return }
        pause(); document.change { $0.marks.removeAll { $0.id == selectedMark } }; refresh()
    }
    @objc private func revealSource() { NSWorkspace.shared.activateFileViewerSelecting([source]) }
    @objc private func revealProject() { NSWorkspace.shared.activateFileViewerSelecting([project]) }
    @objc private func cancelExport() { exportTask?.cancel() }
    private func setEditingEnabled(_ enabled: Bool) {
        timeline.isEditingEnabled = enabled
        func visit(_ view: NSView) {
            if let control = view as? NSControl, control !== cancel { control.isEnabled = enabled }
            for child in view.subviews { visit(child) }
        }
        if let root = editor.videoContent { visit(root) }
        for item in editor.window?.toolbar?.items ?? [] { if let view = item.view { visit(view) } }
    }
    private func export(closeAfter: Bool) {
        guard !isExporting else { return }
        editor.expandForVideoEditing()
        pause(); editor.canvas.finishText()
        do { try save() } catch { report(error); return }
        let output = project.deletingLastPathComponent().appendingPathComponent("Edited-\(UUID().uuidString.prefix(8)).mp4")
        let snapshot = document.state
        controls.isHidden = false; exportFooter.isHidden = false; progressValue.stringValue = "0%"
        editor.canvas.isHidden = true; setEditingEnabled(false)
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.exportTask = nil; self.exportFooter.isHidden = true
                self.editor.canvas.isHidden = false; self.setEditingEnabled(true)
            }
            do {
                try await VideoExporter.export(source: self.source, state: snapshot, duration: self.duration, to: output) { [weak self] value in
                    self?.progress.doubleValue = value; self?.progressValue.stringValue = "\(Int(value * 100))%"
                }
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.writeObjects([output as NSURL]) else { throw CocoaError(.fileWriteUnknown) }
                self.showFeedback("checkmark.circle", "已导出并复制视频文件")
                if closeAfter { self.editor.window?.close() }
            } catch is CancellationError {
                self.showFeedback("xmark.circle", "已取消导出，编辑内容已保存")
            } catch { self.report(error) }
        }
    }
    private func showFeedback(_ symbol: String, _ message: String) {
        feedback.image = NSImage(systemSymbolName: symbol, accessibilityDescription: message)
        feedback.toolTip = message; feedback.setAccessibilityLabel(message)
        feedback.isHidden = false
    }
    private func report(_ error: Error) {
        showFeedback("exclamationmark.triangle", error.localizedDescription)
        let alert = NSAlert(); alert.messageText = localized(.error); alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: localized(.ok)); alert.runModal()
    }
}

/// Each annotation occupies a draggable interval on the full source timeline.
@MainActor
private final class AnnotationTimeline: NSView {
    let document: EditorDocument
    let id: UUID
    let duration: Double
    var enabled: () -> Bool = { true }
    var begin: () -> Void = {}
    var end: () -> Void = {}
    var select: (Double) -> Void = { _ in }
    private var before: EditorDocument.State?
    private var edge = 0
    private var originTime = 0.0
    private var track: CGRect { CGRect(x: 104, y: 6, width: max(40, bounds.width - 116), height: 12) }
    init(document: EditorDocument, mark: Annotation, duration: Double) {
        self.document = document; id = mark.id; self.duration = duration
        super.init(frame: CGRect(x: 0, y: 0, width: 700, height: 24))
        setAccessibilityElement(true); setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(mark.tool.label) \(String(format: "%.2f–%.2f 秒", mark.startTime, mark.endTime))")
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        guard let mark = document.state.marks.first(where: { $0.id == id }) else { return }
        let name = mark.tool == .text ? mark.text : mark.tool.label
        let label = String(format: "%@  %.2f–%.2f%@", String(name.prefix(5)), mark.startTime, min(duration, mark.endTime),
                           mark.keyframes.isEmpty ? "" : " ◆")
        (label as NSString).draw(in: CGRect(x: 4, y: 4, width: 94, height: 18),
                                  withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        NSColor.separatorColor.setFill(); NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        let left = track.minX + CGFloat(mark.startTime / duration) * track.width
        let right = track.minX + CGFloat(min(duration, mark.endTime) / duration) * track.width
        NSColor.controlAccentColor.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: CGRect(x: left, y: track.minY, width: max(2, right - left), height: track.height), xRadius: 3, yRadius: 3).fill()
        NSColor.labelColor.setFill()
        for x in [left, right] { NSBezierPath(rect: CGRect(x: x - 1, y: track.minY - 2, width: 2, height: 16)).fill() }
    }
    override func mouseDown(with event: NSEvent) {
        guard enabled() else { return }
        guard let mark = document.state.marks.first(where: { $0.id == id }) else { return }
        let p = convert(event.locationInWindow, from: nil)
        begin()
        before = document.state
        originTime = max(0, min(duration, Double((p.x - track.minX) / track.width) * duration))
        let left = track.minX + CGFloat(mark.startTime / duration) * track.width
        let right = track.minX + CGFloat(min(duration, mark.endTime) / duration) * track.width
        edge = abs(p.x - left) < 8 ? -1 : abs(p.x - right) < 8 ? 1 : 0
        select(max(mark.startTime, min(mark.endTime - 0.001, originTime)))
    }
    override func mouseDragged(with event: NSEvent) {
        guard let before, let index = before.marks.firstIndex(where: { $0.id == id }) else { return }
        let p = convert(event.locationInWindow, from: nil)
        let time = max(0, min(duration, Double((p.x - track.minX) / track.width) * duration))
        var state = before
        let mark = before.marks[index]
        if edge < 0 { state.marks[index].startTime = min(mark.endTime - 0.01, time) }
        else if edge > 0 { state.marks[index].endTime = max(mark.startTime + 0.01, time) }
        else {
            let length = min(duration, mark.endTime) - mark.startTime
            let start = max(0, min(duration - length, mark.startTime + time - originTime))
            state.marks[index].startTime = start; state.marks[index].endTime = start + length
            state.marks[index].keyframes = mark.keyframes.map { key in
                var key = key; key.time = max(0, min(duration, key.time + start - mark.startTime)); return key
            }
        }
        document.preview(state); needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard let before else { end(); return }
        self.before = nil
        if document.state.marks != before.marks { document.commit(from: before) }
        end()
    }
}

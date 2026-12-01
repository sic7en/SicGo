import AppKit

/// Filmstrip, trim handles, and playhead share one source-time coordinate system.
@MainActor
final class VideoTimeline: NSView {
    let document: EditorDocument
    let duration: Double
    var isEditingEnabled = true
    var thumbnails: [CGImage] = [] { didSet { needsDisplay = true } }
    var seek: (Double) -> Void = { _ in }
    var beginTrim: () -> Void = {}
    var endTrim: () -> Void = {}
    private var previous: EditorDocument.State?
    private var draggingEdge = 0
    private var track: CGRect { CGRect(x: 104, y: 12, width: max(50, bounds.width - 116), height: 44) }
    init(document: EditorDocument, duration: Double) {
        self.document = document; self.duration = duration
        super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.slider)
        setAccessibilityLabel("视频时间轴，拖动两端手柄裁剪，点击定位播放")
    }
    required init?(coder: NSCoder) { fatalError() }
    private func x(_ time: Double) -> CGFloat { track.minX + CGFloat(time / duration) * track.width }
    private func time(_ x: CGFloat) -> Double { max(0, min(duration, Double((x - track.minX) / track.width) * duration)) }
    override func draw(_ dirtyRect: NSRect) {
        let track = track
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                                         .foregroundColor: NSColor.secondaryLabelColor]
        ("视频" as NSString).draw(at: CGPoint(x: 12, y: 29), withAttributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor])
        (String(format: "%.1f 秒", min(duration, document.state.trimEnd) - document.state.trimStart) as NSString)
            .draw(at: CGPoint(x: 12, y: 13), withAttributes: attributes)
        for index in 0...5 {
            let value = duration * Double(index) / 5
            let label = String(format: value < 60 ? "%.1f" : "%.0f", value)
            let width = (label as NSString).size(withAttributes: attributes).width
            (label as NSString).draw(at: CGPoint(x: x(value) - (index == 5 ? width : index == 0 ? 0 : width / 2), y: 63),
                                     withAttributes: attributes)
        }
        NSColor.black.withAlphaComponent(0.8).setFill()
        NSBezierPath(roundedRect: track, xRadius: 5, yRadius: 5).fill()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: track, xRadius: 5, yRadius: 5).addClip()
        if !thumbnails.isEmpty {
            let cellWidth = track.width / CGFloat(thumbnails.count)
            for (index, thumbnail) in thumbnails.enumerated() {
                let cell = CGRect(x: track.minX + CGFloat(index) * cellWidth, y: track.minY, width: cellWidth + 1, height: track.height)
                let factor = max(cell.width / CGFloat(thumbnail.width), cell.height / CGFloat(thumbnail.height))
                let size = CGSize(width: CGFloat(thumbnail.width) * factor, height: CGFloat(thumbnail.height) * factor)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: cell).addClip()
                NSImage(cgImage: thumbnail, size: .zero).draw(in: CGRect(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2,
                    width: size.width, height: size.height))
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        let left = x(document.state.trimStart), right = x(min(duration, document.state.trimEnd))
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(rect: CGRect(x: track.minX, y: track.minY, width: max(0, left - track.minX), height: track.height)).fill()
        NSBezierPath(rect: CGRect(x: right, y: track.minY, width: max(0, track.maxX - right), height: track.height)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let selection = CGRect(x: left, y: track.minY, width: max(1, right - left), height: track.height)
        NSColor.systemYellow.setStroke()
        let border = NSBezierPath(roundedRect: selection, xRadius: 4, yRadius: 4); border.lineWidth = 2; border.stroke()
        for position in [left, right] {
            NSColor.systemYellow.setFill()
            NSBezierPath(roundedRect: CGRect(x: position - 4, y: track.minY - 1, width: 8, height: track.height + 2), xRadius: 3, yRadius: 3).fill()
            NSColor.black.withAlphaComponent(0.7).setFill()
            NSBezierPath(roundedRect: CGRect(x: position - 0.7, y: track.midY - 6, width: 1.4, height: 12), xRadius: 0.7, yRadius: 0.7).fill()
        }
        let playhead = x(document.videoTime ?? 0)
        NSColor.systemRed.setFill()
        NSBezierPath(rect: CGRect(x: playhead - 0.75, y: 6, width: 1.5, height: 53)).fill()
        let head = NSBezierPath()
        head.move(to: CGPoint(x: playhead - 4, y: 62)); head.line(to: CGPoint(x: playhead + 4, y: 62))
        head.line(to: CGPoint(x: playhead, y: 57)); head.close(); head.fill()
    }
    override func mouseDown(with event: NSEvent) {
        guard isEditingEnabled else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard p.x >= track.minX - 8, p.x <= track.maxX + 8 else { return }
        let left = x(document.state.trimStart), right = x(min(duration, document.state.trimEnd))
        draggingEdge = abs(p.x - left) < 9 ? -1 : abs(p.x - right) < 9 ? 1 : 0
        if draggingEdge != 0 { beginTrim(); previous = document.state }
        else { seek(time(p.x)) }
    }
    override func mouseDragged(with event: NSEvent) {
        let value = time(convert(event.locationInWindow, from: nil).x)
        guard let previous else { seek(value); return }
        var next = previous
        if draggingEdge < 0 { next.trimStart = min(previous.trimEnd - min(0.01, duration / 2), value) }
        else { next.trimEnd = max(previous.trimStart + min(0.01, duration / 2), value) }
        document.preview(next); seek(value); needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        if let previous {
            self.previous = nil
            if previous.trimStart != document.state.trimStart || previous.trimEnd != document.state.trimEnd {
                document.commit(from: previous)
            }
            endTrim()
        }
        draggingEdge = 0
    }
}

import AppKit

enum DrawingTool: String, CaseIterable {
    case select = "Select", rectangle = "Rectangle", ellipse = "Ellipse"
    case arrow = "Arrow", pen = "Pen", text = "Text", mosaic = "Mosaic", crop = "Crop"
    case image = "Image" // Pasted content, not a drawing-tool button.

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .text: return "textformat"
        case .mosaic: return "square.grid.3x3.fill"
        case .crop: return "crop"
        case .image: return "photo"
        }
    }
}

struct Annotation: Equatable {
    var id = UUID()
    var tool: DrawingTool
    var frame: CGRect
    var angle: CGFloat = 0
    var color: NSColor = .systemRed
    var vertices: [CGPoint] = []
    var text = ""
    var textLayout = CGSize.zero
    var fontSize: CGFloat = 30
    var fontName: String? = nil
    var image: CGImage? = nil
    var startTime: Double = 0
    var endTime: Double = .infinity
    var keyframes: [PositionKeyframe] = []
    var strokeWidth: CGFloat = 3
    var filled = false
    static let lineWidth: CGFloat = 3

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    func toWorld(_ point: CGPoint) -> CGPoint { rotatePoint(point, around: center, by: angle) }
    func toLocal(_ point: CGPoint) -> CGPoint { rotatePoint(point, around: center, by: -angle) }
    var handles: [CGPoint] {
        if tool == .arrow { return resolvedVertices.map(toWorld) }
        return [CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
                CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY)].map(toWorld)
    }
    var resolvedVertices: [CGPoint] {
        vertices.map { CGPoint(x: frame.minX + $0.x * frame.width, y: frame.minY + $0.y * frame.height) }
    }
    mutating func setVertices(_ points: [CGPoint]) {
        guard !points.isEmpty else { return }
        let xs = points.map(\.x), ys = points.map(\.y)
        let left = xs.min()!, bottom = ys.min()!
        frame = CGRect(x: left, y: bottom, width: max(1, xs.max()! - left), height: max(1, ys.max()! - bottom))
        vertices = points.map { CGPoint(x: ($0.x - left) / frame.width, y: ($0.y - bottom) / frame.height) }
    }
    func hit(_ point: CGPoint, tolerance: CGFloat, includeInterior: Bool) -> Bool {
        let p = toLocal(point)
        if includeInterior || (filled && tool == .rectangle) || tool == .text || tool == .mosaic || tool == .image {
            return frame.insetBy(dx: -tolerance, dy: -tolerance).contains(p)
        }
        switch tool {
        case .rectangle:
            let tolerance = tolerance + strokeWidth / 2
            return frame.insetBy(dx: -tolerance, dy: -tolerance).contains(p)
                && !frame.insetBy(dx: tolerance, dy: tolerance).contains(p)
        case .ellipse:
            let rx = max(1, frame.width / 2), ry = max(1, frame.height / 2)
            let radius = hypot((p.x - frame.midX) / rx, (p.y - frame.midY) / ry)
            let margin = (tolerance + strokeWidth / 2) / min(rx, ry)
            return filled ? radius <= 1 + margin : abs(radius - 1) <= margin
        case .arrow, .pen:
            let points = resolvedVertices
            return zip(points, points.dropFirst()).contains { distance(p, to: $0, end: $1) <= tolerance + strokeWidth / 2 }
        default: return false
        }
    }
}

func rotatePoint(_ p: CGPoint, around c: CGPoint, by radians: CGFloat) -> CGPoint {
    let x = p.x - c.x, y = p.y - c.y
    return CGPoint(x: c.x + x * cos(radians) - y * sin(radians), y: c.y + x * sin(radians) + y * cos(radians))
}

func distance(_ p: CGPoint, to a: CGPoint, end b: CGPoint) -> CGFloat {
    let dx = b.x - a.x, dy = b.y - a.y
    let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(0.001, dx * dx + dy * dy)))
    return hypot(p.x - a.x - dx * t, p.y - a.y - dy * t)
}

enum Drawing {
    static func context(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
    static func render(_ image: CGImage, marks: [Annotation]) -> CGImage? {
        guard let ctx = context(width: image.width, height: image.height) else { return nil }
        scene(image, marks: marks, in: ctx)
        return ctx.makeImage()
    }
    static func scene(_ image: CGImage, marks: [Annotation], in ctx: CGContext) {
        // Every mosaic samples the preceding scene, but its tiny pixel grid is independent
        // of the destination. Build it once and reuse it for later mosaics in this draw.
        var patches = [CGImage?](repeating: nil, count: marks.count)
        for (index, mark) in marks.enumerated() where mark.tool == .mosaic {
            guard let grid = context(width: max(1, Int(mark.frame.width / 14)), height: max(1, Int(mark.frame.height / 14))) else { continue }
            grid.scaleBy(x: CGFloat(grid.width) / mark.frame.width, y: CGFloat(grid.height) / mark.frame.height)
            grid.translateBy(x: -mark.frame.minX, y: -mark.frame.minY)
            grid.translateBy(x: mark.center.x, y: mark.center.y)
            grid.rotate(by: -mark.angle)
            grid.translateBy(x: -mark.center.x, y: -mark.center.y)
            composite(image, marks: marks[..<index], patches: patches, in: grid)
            patches[index] = grid.makeImage()
        }
        composite(image, marks: marks[...], patches: patches, in: ctx)
    }
    private static func composite(_ image: CGImage, marks: ArraySlice<Annotation>, patches: [CGImage?], in ctx: CGContext) {
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        for index in marks.indices {
            let mark = marks[index]
            ctx.saveGState()
            ctx.translateBy(x: mark.center.x, y: mark.center.y)
            ctx.rotate(by: mark.angle)
            ctx.translateBy(x: -mark.center.x, y: -mark.center.y)
            if mark.tool == .mosaic {
                if let patch = patches[index] {
                    ctx.interpolationQuality = .none
                    ctx.draw(patch, in: mark.frame)
                }
            } else { vector(mark, in: ctx) }
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }
    static func vector(_ mark: Annotation, in ctx: CGContext) {
        ctx.setStrokeColor(mark.color.cgColor); ctx.setFillColor(mark.color.cgColor)
        ctx.setLineWidth(mark.strokeWidth); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        let points = mark.resolvedVertices
        switch mark.tool {
        case .image:
            if let image = mark.image { ctx.interpolationQuality = .high; ctx.draw(image, in: mark.frame) }
        case .rectangle: if mark.filled { ctx.fill(mark.frame) } else { ctx.stroke(mark.frame) }
        case .ellipse: if mark.filled { ctx.fillEllipse(in: mark.frame) } else { ctx.strokeEllipse(in: mark.frame) }
        case .arrow:
            guard let a = points.first, let b = points.last else { return }
            let length = hypot(b.x - a.x, b.y - a.y)
            guard length > 1 else { return }
            let heading = atan2(b.y - a.y, b.x - a.x)
            let head = min(max(10, mark.strokeWidth * 4), length * 0.4), half = head * 0.32
            let neck = CGPoint(x: b.x - cos(heading) * head, y: b.y - sin(heading) * head)
            let shaft = min(mark.strokeWidth / 2, half * 0.7)
            ctx.move(to: a)
            ctx.addLine(to: CGPoint(x: neck.x - sin(heading) * shaft, y: neck.y + cos(heading) * shaft))
            ctx.addLine(to: CGPoint(x: neck.x - sin(heading) * half, y: neck.y + cos(heading) * half))
            ctx.addLine(to: b)
            ctx.addLine(to: CGPoint(x: neck.x + sin(heading) * half, y: neck.y - cos(heading) * half))
            ctx.addLine(to: CGPoint(x: neck.x + sin(heading) * shaft, y: neck.y - cos(heading) * shaft))
            ctx.closePath(); ctx.fillPath()
        case .pen:
            guard let first = points.first else { return }
            ctx.move(to: first)
            for p in points.dropFirst() { ctx.addLine(to: p) }
            ctx.strokePath()
        case .text:
            guard mark.textLayout.width > 0, mark.textLayout.height > 0 else { return }
            ctx.saveGState()
            ctx.translateBy(x: mark.frame.minX, y: mark.frame.minY)
            ctx.scaleBy(x: mark.frame.width / mark.textLayout.width, y: mark.frame.height / mark.textLayout.height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            (mark.text as NSString).draw(with: CGRect(origin: .zero, size: mark.textLayout),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: textAttributes(mark.color, size: mark.fontSize, fontName: mark.fontName))
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
        default: break
        }
    }
    static func textFont(name: String?, size: CGFloat) -> NSFont {
        name.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
    }
    static func textAttributes(_ color: NSColor, size: CGFloat, fontName: String? = nil) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byWordWrapping
        return [.font: textFont(name: fontName, size: size), .foregroundColor: color, .paragraphStyle: paragraph]
    }
}

struct PositionKeyframe: Codable, Equatable {
    var time: Double
    var frame: CGRect
    var angle: CGFloat
}

extension Annotation {
    func visible(at time: Double?) -> Bool {
        guard let time else { return true }
        return time >= startTime && time < endTime
    }
    func positioned(at time: Double?) -> Annotation {
        guard let time, !keyframes.isEmpty else { return self }
        let sorted = keyframes.sorted { $0.time < $1.time }
        let before = sorted.last { $0.time <= time } ?? sorted[0]
        let after = sorted.first { $0.time >= time } ?? sorted[sorted.count - 1]
        let fraction = CGFloat(after.time > before.time ? (time - before.time) / (after.time - before.time) : 0)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * fraction }
        var result = self
        result.frame = CGRect(x: mix(before.frame.minX, after.frame.minX), y: mix(before.frame.minY, after.frame.minY),
                              width: mix(before.frame.width, after.frame.width), height: mix(before.frame.height, after.frame.height))
        result.angle = mix(before.angle, after.angle)
        return result
    }
}


import AppKit
import AVFoundation

enum ImageEdit: Codable, Equatable {
    case crop(CGRect)
    case rotate
}

enum VideoFrames {
    static func apply(_ edits: [ImageEdit], to original: CGImage) throws -> CGImage {
        var image = original
        for edit in edits {
            switch edit {
            case .crop(let rect):
                guard let context = Drawing.context(width: Int(rect.width), height: Int(rect.height)) else { throw CocoaError(.fileReadCorruptFile) }
                context.draw(image, in: CGRect(x: -rect.minX, y: -rect.minY, width: CGFloat(image.width), height: CGFloat(image.height)))
                guard let cropped = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
                image = cropped
            case .rotate:
                guard let context = Drawing.context(width: image.height, height: image.width) else { throw CocoaError(.fileReadCorruptFile) }
                context.translateBy(x: CGFloat(image.height), y: 0)
                context.rotate(by: .pi / 2)
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                guard let rotated = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
                image = rotated
            }
        }
        return image
    }
}

/// Self-contained project folders retain the original media next to an atomic manifest.
enum VideoProject {
    private struct Mark: Codable {
        var id: UUID
        var tool: String
        var frame: CGRect
        var angle: CGFloat
        var rgba: [CGFloat]
        var vertices: [CGPoint]
        var text: String
        var layout: CGSize
        var fontSize: CGFloat
        var fontName: String?
        var png: Data?
        var strokeWidth: CGFloat?
        var filled: Bool?
        var start: Double
        var end: Double
        var keyframes: [PositionKeyframe]

        init(_ value: Annotation, duration: Double) {
            let color = value.color.usingColorSpace(.sRGB) ?? .red
            id = value.id; tool = value.tool.rawValue; frame = value.frame; angle = value.angle
            rgba = [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
            vertices = value.vertices; text = value.text; layout = value.textLayout
            fontSize = value.fontSize; fontName = value.fontName; strokeWidth = value.strokeWidth; filled = value.filled
            png = value.image.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
            start = value.startTime; end = min(value.endTime, duration); keyframes = value.keyframes
        }
        func annotation(duration: Double) throws -> Annotation {
            guard let tool = DrawingTool(rawValue: tool), tool != .crop, tool != .select,
                  rgba.count == 4, rgba.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  (strokeWidth ?? 3).isFinite, (1...12).contains(strokeWidth ?? 3),
                  start.isFinite, end.isFinite, start >= 0, end > start, end <= duration + 0.01,
                  [frame.minX, frame.minY, frame.width, frame.height, angle, fontSize, layout.width, layout.height].allSatisfy({ $0.isFinite }),
                  frame.width > 0, frame.height > 0, fontSize > 0,
                  vertices.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
                  keyframes.allSatisfy({ $0.time.isFinite && $0.time >= 0 && $0.time <= duration &&
                      [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height, $0.angle].allSatisfy({ $0.isFinite }) &&
                      $0.frame.width > 0 && $0.frame.height > 0 }) else { throw CocoaError(.fileReadCorruptFile) }
            let image = png.flatMap { NSImage(data: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
            guard tool != .image || image != nil else { throw CocoaError(.fileReadCorruptFile) }
            return Annotation(id: id, tool: tool, frame: frame, angle: angle,
                color: NSColor(srgbRed: rgba[0], green: rgba[1], blue: rgba[2], alpha: rgba[3]),
                vertices: vertices, text: text, textLayout: layout, fontSize: fontSize, fontName: fontName, image: image,
                startTime: start, endTime: end, keyframes: keyframes, strokeWidth: strokeWidth ?? 3, filled: filled ?? false)
        }
    }
    private struct Manifest: Codable {
        var version = 1
        var source: String
        var playhead: Double
        var edits: [ImageEdit]
        var marks: [Mark]
        var trimStart: Double
        var trimEnd: Double
        var muted: Bool
    }
    @MainActor static func save(document: EditorDocument, sourceName: String, playhead: Double, to url: URL) throws {
        let duration = document.videoDuration ?? 0
        let manifest = Manifest(source: sourceName, playhead: playhead, edits: document.state.imageEdits,
            marks: document.state.marks.map { Mark($0, duration: duration) },
            trimStart: document.state.trimStart, trimEnd: min(document.state.trimEnd, duration), muted: document.state.muted)
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try encoder.encode(manifest).write(to: url, options: .atomic)
    }
    static func sourceURL(for project: URL) throws -> URL {
        let manifest = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: project))
        guard manifest.version == 1, manifest.source == (manifest.source as NSString).lastPathComponent,
              !manifest.source.isEmpty, manifest.source != ".", manifest.source != ".." else { throw CocoaError(.fileReadCorruptFile) }
        return project.deletingLastPathComponent().appendingPathComponent(manifest.source)
    }
    @MainActor static func restore(from url: URL, into document: EditorDocument, duration: Double) throws -> Double {
        let manifest = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        _ = try sourceURL(for: url)
        guard manifest.playhead.isFinite, manifest.trimStart.isFinite, manifest.trimEnd.isFinite,
              manifest.trimStart >= 0, manifest.trimEnd <= duration + 0.01, manifest.trimEnd > manifest.trimStart else { throw CocoaError(.fileReadCorruptFile) }
        for edit in manifest.edits {
            if case .crop(let rect) = edit {
                guard [rect.minX, rect.minY, rect.width, rect.height].allSatisfy({ $0.isFinite }),
                      rect.minX >= 0, rect.minY >= 0, rect.width >= 8, rect.height >= 8,
                      rect.width <= 32768, rect.height <= 32768 else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        document.videoDuration = duration
        document.videoTime = max(0, min(duration, manifest.playhead))
        var state = document.state
        state.imageEdits = manifest.edits
        state.marks = try manifest.marks.map { try $0.annotation(duration: duration) }
        state.trimStart = manifest.trimStart; state.trimEnd = manifest.trimEnd; state.muted = manifest.muted
        state.image = try VideoFrames.apply(state.imageEdits, to: state.image)
        document.preview(state)
        return document.videoTime ?? 0
    }
}

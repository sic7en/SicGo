import AppKit

@MainActor
final class EditorDocument {
    struct State {
        var image: CGImage
        var marks: [Annotation]
        var imageEdits: [ImageEdit] = []
        var trimStart: Double = 0
        var trimEnd: Double = .infinity
        var muted = false
    }
    var videoTime: Double?
    var videoDuration: Double?
    var committed: () -> Void = {}
    var visibleMarks: [Annotation] { state.marks.filter { $0.visible(at: videoTime) }.map { $0.positioned(at: videoTime) } }
    func replaceVideoFrame(_ image: CGImage) {
        state.image = image
        if let time = videoTime { state.marks = state.marks.map { $0.positioned(at: time) } }
        changed()
    }
    private(set) var state: State
    private var past: [State] = []
    private var future: [State] = []
    private let historyByteLimit: Int
    var changed: () -> Void = {}

    init(image: CGImage, historyByteLimit: Int = 128 * 1024 * 1024) {
        state = State(image: image, marks: []); self.historyByteLimit = max(0, historyByteLimit)
    }
    var size: CGSize { CGSize(width: state.image.width, height: state.image.height) }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    func preview(_ state: State) { self.state = state; changed() }
    func commit(from previous: State) {
        if let time = videoTime, let duration = videoDuration {
            let existing = Set(previous.marks.map(\.id))
            for index in state.marks.indices where !existing.contains(state.marks[index].id) {
                state.marks[index].startTime = min(time, max(0, duration - 0.001))
                state.marks[index].endTime = duration
                let mark = state.marks[index]
                state.marks[index].keyframes = [PositionKeyframe(time: mark.startTime, frame: mark.frame, angle: mark.angle)]
            }
        }
        recordPositionChanges(from: previous)
        past.append(previous)
        future.removeAll(); trimHistory(); changed(); committed()
    }
    func previewAnnotationTransform(_ next: State, from previous: State) {
        state = next
        recordPositionChanges(from: previous)
        changed()
    }
    private func recordPositionChanges(from previous: State) {
        if let time = videoTime {
            for index in state.marks.indices {
                guard let old = previous.marks.first(where: { $0.id == state.marks[index].id }),
                      old.frame != state.marks[index].frame || old.angle != state.marks[index].angle,
                      state.imageEdits == previous.imageEdits else { continue }
                // Anchor legacy static marks before recording their first movement.
                if state.marks[index].keyframes.isEmpty {
                    state.marks[index].keyframes.append(PositionKeyframe(time: old.startTime, frame: old.frame, angle: old.angle))
                }
                state.marks[index].keyframes.removeAll { abs($0.time - time) < 0.001 }
                state.marks[index].keyframes.append(PositionKeyframe(time: time, frame: state.marks[index].frame, angle: state.marks[index].angle))
            }
        }
    }
    func change(_ edit: (inout State) -> Void) {
        let previous = state; edit(&state); commit(from: previous)
    }
    // Count each retained image once, excluding the mandatory current image. Annotation
    // payloads are counted conservatively even when Swift shares their backing storage.
    var historyByteEstimate: Int {
        var images = Set(([state.image] + state.marks.compactMap(\.image)).map(ObjectIdentifier.init))
        var bytes = 0
        for snapshot in past + future {
            for image in [snapshot.image] + snapshot.marks.compactMap(\.image) where images.insert(ObjectIdentifier(image)).inserted {
                bytes += image.bytesPerRow * image.height
            }
            bytes += MemoryLayout<State>.stride + snapshot.marks.count * MemoryLayout<Annotation>.stride
            for mark in snapshot.marks {
                bytes += mark.vertices.count * MemoryLayout<CGPoint>.stride + mark.text.utf8.count
                bytes += mark.keyframes.count * MemoryLayout<PositionKeyframe>.stride
                bytes += mark.fontName?.utf8.count ?? 0
            }
        }
        return bytes
    }
    private func trimHistory() {
        while past.count + future.count > 30 || historyByteEstimate > historyByteLimit {
            // Drop distant undo/redo states first; the current image is never discarded.
            if !past.isEmpty { past.removeFirst() }
            else if !future.isEmpty { future.removeFirst() }
            else { break }
        }
    }
    func undo() {
        guard let previous = past.popLast() else { return }
        future.append(state); state = previous; trimHistory(); changed(); committed()
    }
    func redo() {
        guard let next = future.popLast() else { return }
        past.append(state); state = next; trimHistory(); changed(); committed()
    }
    func crop(to region: CGRect) {
        let r = region.integral.intersection(CGRect(origin: .zero, size: size))
        guard r.width >= 8, r.height >= 8, let ctx = Drawing.context(width: Int(r.width), height: Int(r.height)) else { return }
        ctx.draw(state.image, in: CGRect(x: -r.minX, y: -r.minY, width: size.width, height: size.height))
        guard let cropped = ctx.makeImage() else { return }
        change { state in
            state.image = cropped
            state.imageEdits.append(.crop(r))
            state.marks = state.marks.filter { mark in
                if self.videoDuration != nil { return true }
                let corners = mark.handles
                let xs = corners.map(\.x), ys = corners.map(\.y)
                let extent = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0,
                                    width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
                return extent.insetBy(dx: -3, dy: -3).intersects(r)
            }.map { original in var mark = original; mark.frame.origin.x -= r.minX; mark.frame.origin.y -= r.minY
                mark.keyframes = mark.keyframes.map { key in
                    var key = key; key.frame = key.frame.offsetBy(dx: -r.minX, dy: -r.minY); return key
                }
                return mark }
        }
    }
    func rotateImage() {
        guard let ctx = Drawing.context(width: state.image.height, height: state.image.width) else { return }
        let old = size
        ctx.translateBy(x: old.height, y: 0); ctx.rotate(by: .pi / 2)
        ctx.draw(state.image, in: CGRect(origin: .zero, size: old))
        guard let rotated = ctx.makeImage() else { return }
        change { state in
            state.image = rotated
            state.imageEdits.append(.rotate)
            state.marks = state.marks.map { original in
                var mark = original
                mark.frame.origin = CGPoint(x: old.height - original.center.y - original.frame.width / 2,
                                            y: original.center.x - original.frame.height / 2)
                mark.angle += .pi / 2
                mark.keyframes = mark.keyframes.map { key in
                    var key = key
                    key.frame.origin = CGPoint(x: old.height - key.frame.midY - key.frame.width / 2,
                                               y: key.frame.midX - key.frame.height / 2)
                    key.angle += .pi / 2
                    return key
                }
                return mark
            }
        }
    }
}

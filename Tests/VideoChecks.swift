import AppKit
import AVFoundation

@main
struct VideoChecks {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let context = Drawing.context(width: 160, height: 120)!
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        let image = context.makeImage()!
        testAutomaticPositionKeyframes(image: image)
        testLiveKeyframeDrag(image: image)
        let document = EditorDocument(image: image)
        document.videoTime = 3
        document.videoDuration = 10
        document.change { $0.marks.append(Annotation(tool: .rectangle, frame: CGRect(x: 10, y: 10, width: 30, height: 20))) }
        precondition(document.state.marks[0].startTime == 3)
        precondition(document.visibleMarks.isEmpty == false)
        document.videoTime = 2
        precondition(document.visibleMarks.isEmpty)
        document.videoTime = 6
        document.change { $0.marks[0].endTime = 5 }
        precondition(document.visibleMarks.isEmpty)
        document.undo()
        precondition(document.visibleMarks.count == 1)
        document.crop(to: CGRect(x: 0, y: 0, width: 80, height: 60))
        document.rotateImage()
        let processed = try VideoFrames.apply(document.state.imageEdits, to: image)
        precondition(processed.width == 60 && processed.height == 80)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        document.change { $0.marks[0].strokeWidth = 6; $0.marks[0].filled = true }
        let project = folder.appendingPathComponent("project.sicgovideo")
        try VideoProject.save(document: document, sourceName: "source.mov", playhead: 6, to: project)
        let restored = EditorDocument(image: image)
        let position = try VideoProject.restore(from: project, into: restored, duration: 10)
        precondition(position == 6)
        precondition(restored.state.marks[0].id == document.state.marks[0].id)
        precondition(restored.state.imageEdits == document.state.imageEdits)
        precondition(restored.state.marks[0].startTime == 3)
        precondition(restored.state.marks[0].strokeWidth == 6 && restored.state.marks[0].filled)
        restored.change { $0.trimStart = 2; $0.trimEnd = 8; $0.muted = true }
        restored.undo()
        precondition(!restored.state.muted)
        var moving = Annotation(tool: .arrow, frame: CGRect(x: 0, y: 0, width: 20, height: 10))
        moving.keyframes = [PositionKeyframe(time: 0, frame: moving.frame, angle: 0),
            PositionKeyframe(time: 2, frame: CGRect(x: 40, y: 20, width: 40, height: 20), angle: 1)]
        precondition(moving.positioned(at: 1).frame.minX == 20)
        precondition(moving.positioned(at: 1).angle == 0.5)
        try await testExport(in: folder)
        print("PASS: video timing, undo, keyframes, crop/rotation, project recovery, real export with audio and mute")
    }

    @MainActor static func testLiveKeyframeDrag(image: CGImage) {
        let document = EditorDocument(image: image)
        let first = CGRect(x: 10, y: 10, width: 20, height: 20)
        document.videoDuration = 1; document.videoTime = 1.0 / 30
        document.change { $0.marks.append(Annotation(tool: .ellipse, frame: first)) }
        document.videoTime = 3.0 / 30
        document.replaceVideoFrame(image)
        let canvas = EditorCanvas(document: document)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 160, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = canvas; canvas.tool = .select
        defer { window.contentView = nil }
        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
        }
        canvas.mouseDown(with: event(.leftMouseDown, CGPoint(x: 20, y: 20)))
        canvas.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: 60, y: 40)))
        precondition(document.visibleMarks[0].frame == first.offsetBy(dx: 40, dy: 20),
                     "Keyframed annotation does not follow the pointer while dragging")
        canvas.mouseUp(with: event(.leftMouseUp, CGPoint(x: 60, y: 40)))
        precondition(document.state.marks[0].positioned(at: 1.0 / 30).frame == first)
    }

    @MainActor static func testAutomaticPositionKeyframes(image: CGImage) {
        let document = EditorDocument(image: image)
        let first = CGRect(x: 10, y: 10, width: 20, height: 20)
        let third = CGRect(x: 50, y: 30, width: 30, height: 30)
        document.videoDuration = 1
        document.videoTime = 1.0 / 30
        document.change { $0.marks.append(Annotation(tool: .ellipse, frame: first)) }
        document.videoTime = 3.0 / 30
        document.replaceVideoFrame(image)
        document.change { $0.marks[0].frame = third; $0.marks[0].angle = 0.5 }
        precondition(document.state.marks[0].positioned(at: 1.0 / 30).frame == first,
                     "Moving frame 3 changed frame 1")
        precondition(document.state.marks[0].positioned(at: 3.0 / 30).frame == third)
        precondition(abs(document.state.marks[0].positioned(at: 2.0 / 30).frame.minX - 30) < 0.001)
        document.videoTime = 5.0 / 30
        document.replaceVideoFrame(image)
        document.change { $0.marks[0].frame.origin.x = 90 }
        precondition(document.state.marks[0].positioned(at: 3.0 / 30).frame == third)
        document.undo()
        precondition(document.state.marks[0].positioned(at: 1.0 / 30).frame == first)
        document.redo()
        precondition(document.state.marks[0].positioned(at: 5.0 / 30).frame.minX == 90)
        document.videoTime = 2.0 / 30
        document.replaceVideoFrame(image)
        document.change { $0.marks[0].frame.origin.x = 25 }
        precondition(document.state.marks[0].positioned(at: 1.0 / 30).frame == first)
        precondition(document.state.marks[0].positioned(at: 3.0 / 30).frame == third)

        // Projects created before automatic keyframes can contain static annotations.
        let legacy = EditorDocument(image: image)
        legacy.change { $0.marks.append(Annotation(tool: .ellipse, frame: first)) }
        legacy.videoDuration = 1; legacy.videoTime = 3.0 / 30
        legacy.change { $0.marks[0].frame = third }
        precondition(legacy.state.marks[0].positioned(at: 0).frame == first,
                     "Legacy annotation lost its earlier position")
    }

    @MainActor static func testInbox(video: URL, root: URL) async throws {
        let folder = root.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let domain = "local.SicGo.video-check." + UUID().uuidString
        let inbox = SystemScreenshotInbox(folder: folder,
            settings: ScreenshotSettings(folder: folder, domain: domain, screenshotSpecific: true))
        var received = [URL]()
        inbox.onVideo = { received.append($0) }
        try inbox.start()
        defer { try? inbox.stop() }
        let target = folder.appendingPathComponent("recording.mov")
        try FileManager.default.copyItem(at: video, to: target)
        for _ in 0..<40 where received.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        precondition(received.count == 1 && received[0].resolvingSymlinksInPath() == target.resolvingSymlinksInPath(), "Completed recording was not received exactly once")
        try await Task.sleep(nanoseconds: 400_000_000)
        precondition(received.count == 1)
    }

    @MainActor static func testExport(in folder: URL) async throws {
        let source = folder.appendingPathComponent("fixture.mov")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120])
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 120])
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<48 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            precondition(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer) == kCVReturnSuccess)
            let pixel = buffer!
            CVPixelBufferLockBaseAddress(pixel, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: 160, height: 120,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
            context.setFillColor(NSColor.white.cgColor); context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
            context.setFillColor(NSColor.black.cgColor)
            context.fill(CGRect(x: index % 30, y: 0, width: 15, height: 120))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            precondition(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(index), timescale: 24)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        precondition(writer.status == .completed)
        let wave = folder.appendingPathComponent("audio.wav")
        var pcm = Data()
        for index in 0..<96000 {
            var sample = Int16(sin(Double(index) * 440 * 2 * .pi / 48000) * 3000).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        func word<T: FixedWidthInteger>(_ value: T) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) }
        }
        wav.append(Data("RIFF".utf8)); word(UInt32(pcm.count + 36)); wav.append(Data("WAVEfmt ".utf8))
        word(UInt32(16)); word(UInt16(1)); word(UInt16(1)); word(UInt32(48000))
        word(UInt32(96000)); word(UInt16(2)); word(UInt16(16))
        wav.append(Data("data".utf8)); word(UInt32(pcm.count)); wav.append(pcm)
        try wav.write(to: wave)
        let composition = AVMutableComposition()
        let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let asset = AVURLAsset(url: source), sound = AVURLAsset(url: wave)
        let video = try await asset.loadTracks(withMediaType: .video)[0]
        let audio = try await sound.loadTracks(withMediaType: .audio)[0]
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600))
        try videoTrack.insertTimeRange(range, of: video, at: .zero)
        try audioTrack.insertTimeRange(range, of: audio, at: .zero)
        videoTrack.preferredTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
        let combined = folder.appendingPathComponent("with-audio.mov")
        let mux = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        mux.outputURL = combined; mux.outputFileType = .mov
        await mux.export()
        precondition(mux.status == .completed, String(describing: mux.error))
        try await testInbox(video: combined, root: folder)
        let combinedAsset = AVURLAsset(url: combined)
        let generator = AVAssetImageGenerator(asset: combinedAsset); generator.appliesPreferredTrackTransform = true
        let first = try await generator.image(at: .zero).image
        precondition(first.width == 120 && first.height == 160)
        let document = EditorDocument(image: first)
        document.videoDuration = 2; document.videoTime = 0.75
        document.crop(to: CGRect(x: 10, y: 20, width: 80, height: 100))
        document.rotateImage()
        let blue = Drawing.context(width: 20, height: 20)!
        blue.setFillColor(NSColor.blue.cgColor); blue.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        document.change {
            $0.trimStart = 0.25; $0.trimEnd = 1.75
            $0.marks.append(Annotation(tool: .image, frame: CGRect(x: 40, y: 30, width: 20, height: 20), image: blue.makeImage()))
        }
        document.change { state in
            state.marks[0].endTime = 1.25
            for tool in [DrawingTool.rectangle, .ellipse, .arrow, .pen, .text, .mosaic] {
                var mark = Annotation(tool: tool, frame: CGRect(x: 2, y: 2, width: 20, height: 20))
                if tool == .arrow || tool == .pen { mark.vertices = [.zero, CGPoint(x: 1, y: 1)] }
                if tool == .text { mark.text = "Test"; mark.textLayout = CGSize(width: 20, height: 12); mark.fontSize = 10 }
                state.marks.append(mark)
            }
        }
        let output = folder.appendingPathComponent("edited.mp4")
        try await VideoExporter.export(source: combined, state: document.state, duration: 2, to: output) { _ in }
        let exported = AVURLAsset(url: output)
        let exportedDuration = try await exported.load(.duration).seconds
        precondition(abs(exportedDuration - 1.5) < 0.08)
        let audioCount = try await exported.loadTracks(withMediaType: .audio).count
        precondition(audioCount == 1)
        let frames = AVAssetImageGenerator(asset: exported)
        frames.requestedTimeToleranceBefore = .zero; frames.requestedTimeToleranceAfter = .zero
        let early = try await frames.image(at: CMTime(seconds: 0.125, preferredTimescale: 600)).image
        let middle = try await frames.image(at: CMTime(seconds: 0.75, preferredTimescale: 600)).image
        precondition(middle.width == 100 && middle.height == 80)
        func pixel(_ image: CGImage) -> [UInt8] {
            let context = Drawing.context(width: image.width, height: image.height)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            let offset = 40 * context.bytesPerRow + 50 * 4
            return Array(UnsafeBufferPointer(start: bytes + offset, count: 4))
        }
        let before = pixel(early), during = pixel(middle)
        precondition(during[2] > 180 && during[0] < 80, "Timed overlay missing or incorrectly positioned")
        precondition(abs(Int(before[0]) - Int(before[2])) < 30, "Overlay appears before start time")
        document.change { $0.muted = true }
        let silent = folder.appendingPathComponent("silent.mp4")
        try await VideoExporter.export(source: combined, state: document.state, duration: 2, to: silent) { _ in }
        let silentTracks = try await AVURLAsset(url: silent).loadTracks(withMediaType: .audio)
        precondition(silentTracks.isEmpty)
        // Restoring a playhead at the end must select a decodable video frame.
        let resume = folder.appendingPathComponent("resume.sicgovideo")
        try VideoProject.save(document: document, sourceName: combined.lastPathComponent, playhead: 2, to: resume)
        let session = try await VideoEditor.open(resume)
        precondition((session.editor.canvas.document.videoTime ?? 2) < 2)
        try await Task.sleep(nanoseconds: 300_000_000)
        precondition(session.editor.canvas.document.state.image.width == 100)
        let previousFrame = session.editor.canvas.document.state.image
        precondition(NSApp.sendAction(NSSelectorFromString("togglePlay"), to: session, from: nil))
        try await Task.sleep(nanoseconds: 500_000_000)
        precondition(session.editor.canvas.document.state.image !== previousFrame, "Playback did not deliver decoded video frames")
        try await Task.sleep(nanoseconds: 1_600_000_000)
        precondition(NSApp.sendAction(NSSelectorFromString("togglePlay"), to: session, from: nil))
        try await Task.sleep(nanoseconds: 250_000_000)
        precondition((session.editor.canvas.document.videoTime ?? 2) < 1, "Playback did not restart from the trimmed beginning")
        session.close()
        session.editor.window?.contentView = nil
        let cancelled = folder.appendingPathComponent("cancelled.mp4")
        let task = Task { @MainActor in
            try await VideoExporter.export(source: combined, state: document.state, duration: 2, to: cancelled) { _ in }
        }
        task.cancel()
        do { try await task.value; preconditionFailure("Cancelled export succeeded") }
        catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath: cancelled.path))
        // Keep a short fixture in the test workspace for UI verification.
        if let target = ProcessInfo.processInfo.environment["SICGO_VIDEO_FIXTURE"] {
            try FileManager.default.copyItem(at: combined, to: URL(fileURLWithPath: target))
        }
    }

}

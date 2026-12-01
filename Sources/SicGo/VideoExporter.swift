import AppKit
import AVFoundation
import CoreImage

enum VideoExporter {
    @MainActor static func export(source: URL, state: EditorDocument.State, duration: Double, to destination: URL,
                                  progress: @escaping (Double) -> Void) async throws {
        let asset = AVURLAsset(url: source)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let transform = try await video.load(.preferredTransform)
        let start = max(0, state.trimStart), end = min(duration, state.trimEnd)
        guard end > start else { throw CocoaError(.validationMissingMandatoryProperty) }
        let width = (state.image.width + 1) / 2 * 2, height = (state.image.height + 1) / 2 * 2
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                      duration: CMTime(seconds: end - start, preferredTimescale: 600))
        let videoOutput = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        var succeeded = false
        defer {
            if !succeeded {
                reader.cancelReading(); writer.cancelWriting()
                try? FileManager.default.removeItem(at: destination)
            }
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true])
        writer.add(input)
        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if !state.muted, let track = try await asset.loadTracks(withMediaType: .audio).first {
            let formats = try await track.load(.formatDescriptions)
            guard let format = formats.first, let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { throw CocoaError(.fileReadCorruptFile) }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: description.pointee.mSampleRate,
                AVNumberOfChannelsKey: min(2, Int(description.pointee.mChannelsPerFrame)),
                AVEncoderBitRateKey: 128_000])
            reader.add(output); writer.add(audio); audioOutput = output; audioInput = audio
        }
        guard writer.startWriting(), reader.startReading() else {
            throw writer.error ?? reader.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: .zero)
        let context = CIContext(options: [.cacheIntermediates: false])
        let offset = CMTime(seconds: start, preferredTimescale: 600)
        var videoFinished = false, audioFinished = audioInput == nil
        while !videoFinished || !audioFinished {
            try Task.checkCancellation()
            guard writer.status == .writing, reader.status != .failed else {
                throw writer.error ?? reader.error ?? CocoaError(.fileWriteUnknown)
            }
            var advanced = false
            if !videoFinished, input.isReadyForMoreMediaData {
                if let sample = videoOutput.copyNextSampleBuffer() {
                    let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
                    if timestamp.seconds >= start, timestamp.seconds < end {
                        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { throw CocoaError(.fileReadCorruptFile) }
                        let oriented = CIImage(cvPixelBuffer: buffer).transformed(by: transform)
                        let normalized = oriented.transformed(by: CGAffineTransform(translationX: -oriented.extent.minX, y: -oriented.extent.minY))
                        guard let original = context.createCGImage(normalized, from: normalized.extent) else { throw CocoaError(.fileReadCorruptFile) }
                        let frame = try VideoFrames.apply(state.imageEdits, to: original)
                        let marks = state.marks.filter { $0.visible(at: timestamp.seconds) }.map { $0.positioned(at: timestamp.seconds) }
                        guard let rendered = Drawing.render(frame, marks: marks), let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
                        var pixel: CVPixelBuffer?
                        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else { throw CocoaError(.fileWriteUnknown) }
                        CVPixelBufferLockBaseAddress(pixel, [])
                        guard let bitmap = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height,
                            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
                            CVPixelBufferUnlockBaseAddress(pixel, []); throw CocoaError(.fileWriteUnknown)
                        }
                        bitmap.setFillColor(NSColor.black.cgColor); bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
                        bitmap.draw(rendered, in: CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height))
                        CVPixelBufferUnlockBaseAddress(pixel, [])
                        guard adaptor.append(pixel, withPresentationTime: timestamp - offset) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                        progress(min(0.99, (timestamp.seconds - start) / (end - start)))
                    }
                } else { videoFinished = true; input.markAsFinished() }
                advanced = true
            }
            if !audioFinished, let audioInput, let audioOutput, audioInput.isReadyForMoreMediaData {
                if let sample = audioOutput.copyNextSampleBuffer() {
                    var count = 0
                    guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr else { throw CocoaError(.fileReadCorruptFile) }
                    var timing = Array(repeating: CMSampleTimingInfo(), count: count)
                    guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count) == noErr else { throw CocoaError(.fileReadCorruptFile) }
                    for index in timing.indices {
                        timing[index].presentationTimeStamp = timing[index].presentationTimeStamp - offset
                        if timing[index].decodeTimeStamp.isValid { timing[index].decodeTimeStamp = timing[index].decodeTimeStamp - offset }
                    }
                    var adjusted: CMSampleBuffer?
                    guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count,
                        sampleTimingArray: &timing, sampleBufferOut: &adjusted) == noErr,
                        let adjusted, audioInput.append(adjusted) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                } else { audioFinished = true; audioInput.markAsFinished() }
                advanced = true
            }
            if advanced { await Task.yield() }
            else { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        writer.endSession(atSourceTime: CMTime(seconds: end - start, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        succeeded = true; progress(1)
    }
}

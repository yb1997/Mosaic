import AVFoundation
import CoreImage
import os
import VideoToolbox

/// The lock screen's copy of a video. macOS plays it as a custom aerial
/// (docs/LOCK_SCREEN_VIDEO.md), and the aerial player slows the video to a
/// stop at unlock by dropping to a lower frame rate. A file without a
/// temporal base layer breaks it there: the next lock is black and the desktop
/// goes gray (spike run 1). So this is HEVC Main 10 with a base layer at half
/// the frame rate, SDR BT.709, no audio.
///
/// AVAssetWriterInput refuses the base-layer settings for HEVC, and the
/// hardware encoder only takes the absolute `BaseLayerFrameRate` (the fraction
/// needs low-latency rate control), so this drives VideoToolbox itself and
/// writes the compressed samples through unchanged.
extension VideoEncoder {
    /// Writes `source`'s video upright, at most `maxLongSide` pixels on its
    /// long side, to `destination` (a `.mov`). `progress` gets 0–1 on a
    /// background thread.
    nonisolated static func encodeAerial(_ source: URL, to destination: URL, maxLongSide: Int = minimumLongSide,
                                         progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure(message: "It has no video.")
        }
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0 else { throw Failure(message: "The video is empty.") }
        let (naturalSize, transform, nominalRate, minFrameDuration) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration)

        let upright = CGRect(origin: .zero, size: naturalSize).applying(transform)
        let longSide = max(upright.width, upright.height)
        let scale = longSide > CGFloat(maxLongSide) ? CGFloat(maxLongSide) / longSide : 1
        let width = max(2, Int((upright.width * scale / 2).rounded()) * 2)
        let height = max(2, Int((upright.height * scale / 2).rounded()) * 2)
        let place = transform
            .concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY))
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / upright.width, y: CGFloat(height) / upright.height))

        let sourceRate = nominalRate > 0 ? Double(nominalRate) : 30
        let frameDuration = minFrameDuration.isValid && minFrameDuration.seconds > 0
            ? minFrameDuration : CMTime(value: 1, timescale: CMTimeScale(sourceRate.rounded()))
        let rate = min(240, 1 / frameDuration.seconds)

        var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
        layer.setTransform(place, at: .zero)
        let instruction = AVVideoCompositionInstruction(configuration: .init(
            layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)],
            timeRange: CMTimeRange(start: .zero, duration: duration)))
        let composition = AVVideoComposition(configuration: .init(
            colorPrimaries: AVVideoColorPrimaries_ITU_R_709_2,
            colorTransferFunction: AVVideoTransferFunction_ITU_R_709_2,
            colorYCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_709_2,
            frameDuration: frameDuration,
            instructions: [instruction],
            renderSize: CGSize(width: width, height: height)))

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(message: "The video can't be read.") }
        reader.add(output)

        let session = try makeAerialSession(width: width, height: height, rate: rate)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mov)
        try await AerialPump(source: .video(reader, output), session: session, writer: writer, duration: duration)
            .run(progress: progress)
        progress(1)
    }

    /// Writes `picture` as an unmoving aerial of exactly `pixels`, laid out
    /// the way `scaling` shows it on a screen that size (the catalog can't
    /// describe Center), to `destination` (a `.mov`). macOS can't show a
    /// picture as a screen saver, only an aerial (docs/LOCK_SCREEN_VIDEO.md).
    nonisolated static func encodeStill(_ picture: URL, scaling: Scaling, pixels: CGSize, to destination: URL) async throws {
        let frame = try stillFrame(picture, scaling: scaling, pixels: pixels)
        let rate = 24
        let frames = 10 * rate
        // One key frame: repeating them would make the picture pulse.
        let session = try makeAerialSession(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame),
                                            rate: Double(rate), bitRate: 25_000_000, keyFrameInterval: 10)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mov)
        try await AerialPump(source: .still(frame, frames: frames, rate: CMTimeScale(rate)), session: session, writer: writer,
                             duration: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate)))
            .run { _ in }
    }

    /// The size a still aerial is made at for a screen: its own pixels, even
    /// and at most `minimumLongSide` on the long side.
    nonisolated static func stillSize(for pixels: CGSize) -> CGSize {
        let scale = min(1, CGFloat(minimumLongSide) / max(pixels.width, pixels.height, 1))
        func even(_ value: CGFloat) -> CGFloat { max(2, (value * scale / 2).rounded() * 2) }
        return CGSize(width: even(pixels.width), height: even(pixels.height))
    }

    /// Where a picture goes on a screen, both in pixels, with the origin at a corner.
    nonisolated static func stillPlacement(image: CGSize, screen: CGSize, scaling: Scaling) -> CGRect {
        let across = screen.width / image.width, up = screen.height / image.height
        let (x, y): (CGFloat, CGFloat) = switch scaling {
        case .fill: (max(across, up), max(across, up))
        case .fit: (min(across, up), min(across, up))
        case .stretch: (across, up)
        case .center: (Scaling.centerScale(image: image, screen: screen), Scaling.centerScale(image: image, screen: screen))
        }
        let size = CGSize(width: image.width * x, height: image.height * y)
        return CGRect(x: (screen.width - size.width) / 2, y: (screen.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// The picture on black, as a 10-bit BT.709 frame.
    private nonisolated static func stillFrame(_ picture: URL, scaling: Scaling, pixels: CGSize) throws -> CVPixelBuffer {
        guard let image = CIImage(contentsOf: picture, options: [.applyOrientationProperty: true]),
              !image.extent.isEmpty, !image.extent.isInfinite, pixels.width > 0, pixels.height > 0
        else { throw Failure(message: "The lock screen picture can't be read.") }
        let size = stillSize(for: pixels)
        // Placed on the real screen first: Center depends on its true size.
        let place = stillPlacement(image: image.extent.size, screen: pixels, scaling: scaling)
        let canvas = CGRect(origin: .zero, size: size)
        let toFrame = CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)
            .concatenating(CGAffineTransform(scaleX: place.width / image.extent.width, y: place.height / image.extent.height))
            .concatenating(CGAffineTransform(translationX: place.minX, y: place.minY))
            .concatenating(CGAffineTransform(scaleX: size.width / pixels.width, y: size.height / pixels.height))
        let composed = image.transformed(by: toFrame, highQualityDownsample: true)
            .composited(over: CIImage(color: .black).cropped(to: canvas))
            .cropped(to: canvas)

        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        guard CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                  attributes, &created) == kCVReturnSuccess,
              let buffer = created, let colorSpace = CGColorSpace(name: CGColorSpace.coreMedia709)
        else { throw Failure(message: "The lock screen picture can't be prepared.") }
        for (key, value) in [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] {
            CVBufferSetAttachment(buffer, key, value, .shouldPropagate)
        }
        // coreMedia709 has the curve video players use for BT.709; itur_709
        // comes out too bright.
        CIContext(options: [.cacheIntermediates: false]).render(composed, to: buffer, bounds: canvas, colorSpace: colorSpace)
        return buffer
    }

    /// A hardware HEVC Main 10 session with a base layer at half `rate`.
    /// `bitRate` is worked out from the size unless given.
    private nonisolated static func makeAerialSession(width: Int, height: Int, rate: Double, bitRate: Double? = nil,
                                                      keyFrameInterval: Double = 1) throws -> VTCompressionSession {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let session = created else {
            throw Failure(message: "The lock screen video can't be encoded (\(status)).")
        }
        // About 0.07 bits per pixel per frame: 1080p24 ≈ 3.5 Mbps, 4K30 ≈ 17 Mbps.
        let bitRate = bitRate ?? min(25_000_000, max(4_000_000, Double(width * height) * rate * 0.07))
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel),
            (kVTCompressionPropertyKey_RealTime, kCFBooleanFalse),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AverageBitRate, bitRate as CFNumber),
            (kVTCompressionPropertyKey_ExpectedFrameRate, rate as CFNumber),
            (kVTCompressionPropertyKey_BaseLayerFrameRate, (rate / 2) as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, keyFrameInterval as CFNumber),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
        for (key, value) in properties {
            let result = VTSessionSetProperty(session, key: key, value: value)
            guard result == noErr else {
                VTCompressionSessionInvalidate(session)
                throw Failure(message: "The lock screen video can't be encoded (\(key) \(result)).")
            }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }
}

/// Where an aerial's frames come from.
private enum AerialSource {
    case video(AVAssetReader, AVAssetReaderOutput)
    /// The same frame `frames` times, at `rate` frames a second.
    case still(CVPixelBuffer, frames: Int, rate: CMTimeScale)

    func start() throws {
        guard case .video(let reader, _) = self else { return }
        guard reader.startReading() else {
            throw reader.error ?? VideoEncoder.Failure(message: "The video can't be read.")
        }
    }

    /// The next frame, or nil at the end. `index` counts the calls.
    func next(_ index: Int) throws -> (pixels: CVPixelBuffer, time: CMTime, duration: CMTime)? {
        switch self {
        case .still(let pixels, let frames, let rate):
            guard index < frames else { return nil }
            return (pixels, CMTime(value: CMTimeValue(index), timescale: rate), CMTime(value: 1, timescale: rate))
        case .video(let reader, let output):
            while let sample = output.copyNextSampleBuffer() {
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                return (pixels, sample.presentationTimeStamp, sample.duration)
            }
            if reader.status == .failed { throw reader.error ?? VideoEncoder.Failure(message: "The video can't be read.") }
            return nil
        }
    }

    func cancel() {
        if case .video(let reader, _) = self { reader.cancelReading() }
    }
}

/// Moves frames from the source through the compression session into the
/// writer on a background queue. The session hands back compressed samples on
/// its own thread; they wait in `pending` and are appended on `queue`, so the
/// writer is only touched there.
private final class AerialPump: @unchecked Sendable {
    private let source: AerialSource
    private let session: VTCompressionSession
    private let writer: AVAssetWriter
    private let duration: CMTime
    private var input: AVAssetWriterInput?
    private let queue = DispatchQueue(label: "in.ybear.Mosaic.aerialEncoder", qos: .utility)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    /// Compressed samples waiting for the writer, and the encoder's first error; guarded by `lock`.
    private var samples: [CMSampleBuffer] = []
    private var encodeError: OSStatus = noErr
    private let lock = NSLock()

    init(source: AerialSource, session: VTCompressionSession, writer: AVAssetWriter, duration: CMTime) {
        self.source = source
        self.session = session
        self.writer = writer
        self.duration = duration
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    do {
                        try self.copy(progress: progress)
                        self.finish(continuation)
                    } catch {
                        self.abandon()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func copy(progress: @escaping @Sendable (Double) -> Void) throws {
        try source.start()
        var lastReported = -1.0
        var frames = 0
        while let (pixels, time, length) = try source.next(frames) {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixels, presentationTimeStamp: time, duration: length,
                frameProperties: nil, infoFlagsOut: nil
            ) { status, _, compressed in
                self.lock.withLock {
                    if status != noErr { self.encodeError = status } else if let compressed { self.samples.append(compressed) }
                }
            }
            guard status == noErr else { throw VideoEncoder.Failure(message: "The lock screen video can't be encoded (\(status)).") }
            frames += 1
            try drain(waitBelow: 30)
            let done = min(1, max(0, time.seconds / duration.seconds))
            if done - lastReported >= 0.01 {
                lastReported = done
                progress(done * 0.99)
            }
        }
        guard frames > 0 else { throw VideoEncoder.Failure(message: "The video has no frames.") }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        try drain(waitBelow: 1)
    }

    /// Appends what the encoder has produced, waiting while more than
    /// `waitBelow` samples are queued and the writer isn't ready.
    private func drain(waitBelow limit: Int) throws {
        while true {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            let (next, error, count) = lock.withLock { (samples.first, encodeError, samples.count) }
            if error != noErr { throw VideoEncoder.Failure(message: "The lock screen video can't be encoded (\(error)).") }
            guard let next else { return }
            let input = try writerInput(for: next)
            if input.isReadyForMoreMediaData {
                guard input.append(next) else {
                    throw writer.error ?? VideoEncoder.Failure(message: "The lock screen video can't be saved.")
                }
                lock.withLock { _ = samples.removeFirst() }
            } else if writer.status == .failed {
                // A failed writer (say, a full disk) is never ready again.
                throw writer.error ?? VideoEncoder.Failure(message: "The lock screen video can't be saved.")
            } else if count >= limit {
                usleep(2_000)
            } else {
                return
            }
        }
    }

    /// The writer's input, made from the first compressed sample's format.
    private func writerInput(for sample: CMSampleBuffer) throws -> AVAssetWriterInput {
        if let input { return input }
        let made = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: sample.formatDescription)
        made.expectsMediaDataInRealTime = false
        guard writer.canAdd(made) else { throw VideoEncoder.Failure(message: "The lock screen video can't be saved.") }
        writer.add(made)
        guard writer.startWriting() else {
            throw writer.error ?? VideoEncoder.Failure(message: "The lock screen video can't be saved.")
        }
        writer.startSession(atSourceTime: .zero)
        input = made
        return made
    }

    private func finish(_ continuation: CheckedContinuation<Void, Error>) {
        VTCompressionSessionInvalidate(session)
        guard let input else {
            return continuation.resume(throwing: VideoEncoder.Failure(message: "The lock screen video can't be saved."))
        }
        input.markAsFinished()
        writer.finishWriting {
            if self.writer.status == .completed {
                continuation.resume()
            } else {
                continuation.resume(throwing: self.writer.error ?? VideoEncoder.Failure(message: "The lock screen video can't be saved."))
            }
        }
    }

    private func abandon() {
        VTCompressionSessionInvalidate(session)
        source.cancel()
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: writer.outputURL)
    }
}

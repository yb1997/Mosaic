import CoreMedia
import CoreVideo
import VideoToolbox

/// Makes the frames between a video's own, for the lock copy of a desktop
/// that pauses after unlock. The aerial player stretches about half a second
/// of video over several seconds there; Apple's aerials have 240 frames a
/// second to show meanwhile, while 30 are held long enough to stutter.
///
/// Uses VideoToolbox's frame rate conversion. Takes and gives 10-bit BT.709
/// frames; the video's own pass through untouched where they fall on one that
/// comes out. Repeated frames are left out and the rest spread evenly, or
/// each would be a freeze (RepeatedFrames). For one queue at a time,
/// and never Swift's cooperative threads: `next` blocks.
final class FrameSmoother {
    /// Length of one frame that comes out.
    let frameDuration: CMTime
    /// How many frames have come out.
    private(set) var count = 0

    private let processor = VTFrameProcessor()
    private let toRGB: VTPixelTransferSession
    private let toVideo: VTPixelTransferSession
    private let rgbPool: CVPixelBufferPool
    private let videoPool: CVPixelBufferPool
    private let end: CMTime
    private let longestGap: Double
    /// Frames of the video to leave out, and how long each of the others lasts then.
    private let repeated: Set<Int>
    private let keptFrame: Double
    private var sourceCount = 0
    private var keptCount = 0
    private var ready: [CVPixelBuffer] = []
    private var previous: (video: CVPixelBuffer, rgb: CVPixelBuffer, position: Double)?
    private var isFirstPair = true
    private var isDone = false

    /// How many frames to make of each one of a video `rate` frames a second
    /// and `seconds` long: up to 240 a second, less when that's more than
    /// about five minutes' work (some 60 made a second at 2732×1440, M4 Pro)
    /// or a lot to decode, as the lock screen plays them all: 4K gets 120.
    static func multiple(rate: Double, seconds: Double, pixels: Int) -> Int {
        guard rate > 0, seconds > 0 else { return 1 }
        var multiple = 1
        while multiple < 8, rate * Double(multiple * 2) <= 240.5,
              rate * Double(multiple * 2) * Double(pixels) <= 1_000_000_000,
              rate * seconds * Double(multiple * 2 - 1) <= 20_000 { multiple *= 2 }
        return multiple
    }

    /// `sourceFrame`: how long the video's own frames last. `end`: its length.
    /// `frames`: how many it has, `repeated` ones included.
    /// Throws when this Mac can't do it.
    init(width: Int, height: Int, multiple: Int, sourceFrame: CMTime, end: CMTime, frames: Int, repeated: Set<Int>) throws {
        guard VTFrameRateConversionConfiguration.isSupported,
              let configuration = VTFrameRateConversionConfiguration(
                  frameWidth: width, frameHeight: height, usePrecomputedFlow: false, qualityPrioritization: .normal,
                  revision: VTFrameRateConversionConfiguration.defaultRevision)
        else { throw VideoEncoder.Failure(message: "This Mac can't make frames between a video's own.") }
        toRGB = try Self.transferSession()
        toVideo = try Self.transferSession()
        rgbPool = try Self.pool(kCVPixelFormatType_64RGBAHalf, width, height)
        videoPool = try Self.pool(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width, height)
        frameDuration = CMTime(value: sourceFrame.value, timescale: sourceFrame.timescale * CMTimeScale(multiple))
        longestGap = Double(multiple * 4)
        self.repeated = repeated
        keptFrame = end.seconds / Double(max(1, frames - repeated.count))
        self.end = end
        try processor.startSession(configuration: configuration)
    }

    deinit { processor.endSession() }

    /// The next frame, or nil at the end. `source` gives the video's own.
    func next(from source: () throws -> (pixels: CVPixelBuffer, time: CMTime)?) throws -> (pixels: CVPixelBuffer, time: CMTime, duration: CMTime)? {
        while ready.isEmpty {
            guard !isDone else { return nil }
            try fill(from: source)
        }
        defer { count += 1 }
        return (ready.removeFirst(), CMTimeMultiply(frameDuration, multiplier: Int32(count)), frameDuration)
    }

    private func fill(from source: () throws -> (pixels: CVPixelBuffer, time: CMTime)?) throws {
        guard let (pixels, time) = try nextKept(from: source) else {
            isDone = true
            // The last frame stays up as long as it does in the video: what
            // follows is the video's start, which is no place to blend to.
            if let previous { ready = Array(repeating: previous.video, count: max(1, Int((end.seconds / frameDuration.seconds).rounded()) - count)) }
            return
        }
        let rgb = try convert(pixels, with: toRGB, from: rgbPool)
        // In frames that come out, so not always a whole number.
        let position = time / frameDuration.seconds
        defer { previous = (pixels, rgb, position) }
        guard let previous else { return }
        let length = position - previous.position
        // How far each frame due before this one is from the previous to this.
        var phases: [Double] = []
        while Double(count + phases.count) < position - 0.02 {
            phases.append((Double(count + phases.count) - previous.position) / max(length, 0.001))
        }
        let own = length > longestGap ? phases.count : phases.prefix { $0 * length < 0.02 }.count
        ready = Array(repeating: previous.video, count: own)
        if own < phases.count {
            ready += try between((previous.rgb, previous.position), (rgb, position), phases: phases.dropFirst(own).map { min(0.999, $0) })
        }
    }

    /// The video's next frame that isn't a repeat, and when it's due in seconds.
    private func nextKept(from source: () throws -> (pixels: CVPixelBuffer, time: CMTime)?) throws -> (pixels: CVPixelBuffer, time: Double)? {
        while let (pixels, time) = try source() {
            defer { sourceCount += 1 }
            if repeated.contains(sourceCount) { continue }
            defer { keptCount += 1 }
            return (pixels, repeated.isEmpty ? time.seconds : Double(keptCount) * keptFrame)
        }
        return nil
    }

    private func between(_ first: (pixels: CVPixelBuffer, position: Double), _ second: (pixels: CVPixelBuffer, position: Double),
                         phases: [Double]) throws -> [CVPixelBuffer] {
        func frame(_ pixels: CVPixelBuffer, _ position: Double) throws -> VTFrameProcessorFrame {
            let time = CMTime(seconds: position * frameDuration.seconds, preferredTimescale: 1_000_000)
            guard let frame = VTFrameProcessorFrame(buffer: pixels, presentationTimeStamp: time) else { throw Self.failure(0) }
            return frame
        }
        let made = try phases.map { try frame(Self.buffer(from: rgbPool), first.position + $0 * (second.position - first.position)) }
        guard let parameters = VTFrameRateConversionParameters(
            sourceFrame: try frame(first.pixels, first.position), nextFrame: try frame(second.pixels, second.position), opticalFlow: nil,
            interpolationPhase: phases.map { Float($0) },
            submissionMode: isFirstPair ? .random : .sequential, destinationFrames: made)
        else { throw Self.failure(0) }
        isFirstPair = false
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var problem: Error?
        processor.process(parameters: parameters) { _, error in
            problem = error
            finished.signal()
        }
        finished.wait()
        if let problem { throw problem }
        return try made.map { frame in
            CVBufferPropagateAttachments(first.pixels, frame.buffer)
            return try convert(frame.buffer, with: toVideo, from: videoPool)
        }
    }

    private func convert(_ pixels: CVPixelBuffer, with session: VTPixelTransferSession, from pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        let converted = try Self.buffer(from: pool)
        let status = VTPixelTransferSessionTransferImage(session, from: pixels, to: converted)
        guard status == noErr else { throw Self.failure(status) }
        return converted
    }

    /// Keeps BT.709 as it is: only the pixel layout changes.
    private static func transferSession() throws -> VTPixelTransferSession {
        var created: VTPixelTransferSession?
        let status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &created)
        guard status == noErr, let created else { throw failure(status) }
        for (key, value) in [
            (kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] { VTSessionSetProperty(created, key: key, value: value) }
        return created
    }

    private static func pool(_ format: OSType, _ width: Int, _ height: Int) throws -> CVPixelBufferPool {
        var created: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ] as CFDictionary, &created)
        guard let created else { throw failure(status) }
        return created
    }

    private static func buffer(from pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        guard let created else { throw failure(status) }
        return created
    }

    private static func failure(_ status: OSStatus) -> VideoEncoder.Failure {
        VideoEncoder.Failure(message: "The frames between the video's own can't be made (\(status)).")
    }
}

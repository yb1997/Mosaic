import AVFoundation
import CoreVideo

/// Finds frames a video shows twice to reach a higher rate: one filmed at 25
/// and saved at 30 repeats every sixth. Each repeat is a short freeze, hard
/// to see at full speed but plain once the desktop slows the video down.
enum RepeatedFrames {
    /// Which frames repeat the one before, from how much each differs from
    /// it (the first frame has no entry, so `changes[0]` is frame 1's).
    /// Empty unless they come at a regular rhythm: repeats without one are
    /// a scene that really is still.
    static func find(in changes: [Double]) -> Set<Int> {
        let near = 6
        // Compressed repeats aren't exact, so it's relative to the motion around them.
        let clear = changes.indices.filter { index in
            let around = changes[max(0, index - near)...min(changes.count - 1, index + near)].sorted()
            return changes[index] < around[around.count * 2 / 3] * 0.35 && isDip(index, in: changes)
        }
        let distances = zip(clear.dropFirst(), clear).map { $0 - $1 }
        guard distances.count >= 4,
              let usual = Dictionary(grouping: distances, by: \.self).max(by: { $0.value.count < $1.value.count })?.key,
              (2...12).contains(usual) else { return [] }
        // Twice the distance is a repeat missed in between. Through the whole
        // video, not one part of it.
        let regular = distances.filter { $0 % usual == 0 && $0 <= usual * 4 }
        guard Double(regular.count) >= 0.8 * Double(distances.count),
              Double(regular.reduce(0, +)) >= 0.8 * Double(changes.count) else { return [] }
        var repeats = Set(clear)
        for (start, distance) in zip(clear, distances) where distance % usual == 0 && distance <= usual * 4 {
            for index in stride(from: start + usual, to: start + distance, by: usual) where isDip(index, in: changes) {
                repeats.insert(index)
            }
        }
        return Set(repeats.map { $0 + 1 })
    }

    private static func isDip(_ index: Int, in changes: [Double]) -> Bool {
        (index == 0 || changes[index] < changes[index - 1])
            && (index == changes.count - 1 || changes[index] < changes[index + 1])
    }

    /// How much each frame but the first differs from the one before.
    /// Reads all of `output`, 10-bit frames, on a queue of its own.
    static func changes(_ reader: AVAssetReader, _ output: AVAssetReaderOutput) async throws -> [Double] {
        nonisolated(unsafe) let reader = reader
        nonisolated(unsafe) let output = output
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue(label: "in.ybear.Mosaic.repeated-frames", qos: .utility).async {
                    guard reader.startReading() else {
                        return continuation.resume(throwing: reader.error ?? VideoEncoder.Failure(message: "The video can't be read."))
                    }
                    var changes: [Double] = [], previous: [UInt16] = []
                    while let sample = output.copyNextSampleBuffer() {
                        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                        let current = brightness(of: pixels)
                        if previous.count == current.count, !current.isEmpty {
                            var total = 0
                            for index in current.indices { total += abs(Int(current[index]) - Int(previous[index])) }
                            changes.append(Double(total) / Double(current.count))
                        }
                        previous = current
                    }
                    switch reader.status {
                    case .cancelled: continuation.resume(throwing: CancellationError())
                    case .failed: continuation.resume(throwing: reader.error ?? VideoEncoder.Failure(message: "The video can't be read."))
                    default: continuation.resume(returning: changes)
                    }
                }
            }
        } onCancel: {
            reader.cancelReading()
        }
    }

    /// One pixel in 16 of the brightness plane.
    private static func brightness(of pixels: CVPixelBuffer) -> [UInt16] {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)?.assumingMemoryBound(to: UInt16.self) else { return [] }
        let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) / 2
        var values: [UInt16] = []
        for y in stride(from: 0, to: CVPixelBufferGetHeightOfPlane(pixels, 0), by: 4) {
            for x in stride(from: 0, to: CVPixelBufferGetWidthOfPlane(pixels, 0), by: 4) { values.append(base[y * row + x] >> 6) }
        }
        return values
    }
}

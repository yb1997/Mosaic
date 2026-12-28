import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import Mosaic

/// Repeating a short clip in its lock copy (VideoEncoder.encodeAerial).
struct AerialLoopTests {
    @Test func shortClipsAreRepeatedToAboutAMinute() {
        #expect(VideoEncoder.aerialRepeats(for: 5.05) == 12)
        #expect(VideoEncoder.aerialRepeats(for: 11.9) == 5)
        #expect(VideoEncoder.aerialRepeats(for: 20) == 3)
        #expect(VideoEncoder.aerialRepeats(for: 29.9) == 2)
        for seconds in stride(from: 0.5, through: 60, by: 0.5) {
            let length = seconds * Double(VideoEncoder.aerialRepeats(for: seconds))
            #expect(length >= VideoEncoder.longAerialSeconds * 0.9, "\(seconds) s became \(length) s")
        }
    }

    @Test func longClipsAreLeftAlone() {
        // Doubling one that's nearly long enough would only waste space.
        for seconds in [58, VideoEncoder.longAerialSeconds, 82, 3600] {
            #expect(VideoEncoder.aerialRepeats(for: seconds) == 1)
        }
    }

    @Test func unusableLengthsAreNotRepeated() {
        for seconds: Double in [0, -1, .nan, .infinity, -.infinity] {
            #expect(VideoEncoder.aerialRepeats(for: seconds) == 1)
        }
        #expect(VideoEncoder.aerialRepeats(for: .leastNonzeroMagnitude) == 600)
    }

    @Test func repeatedCopyPlaysTheClipBackToBack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MosaicLoopTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mov")
        try await makeTestVideo(at: source, seconds: 1, fps: 30)
        #expect(try await VideoEncoder.aerialRepeats(of: source) == 60)

        let once = dir.appendingPathComponent("once.mov"), thrice = dir.appendingPathComponent("thrice.mov")
        try await VideoEncoder.encodeAerial(source, to: once) { _ in }
        try await VideoEncoder.encodeAerial(source, to: thrice, repeats: 3) { _ in }

        let single = try await frameTimes(of: once), triple = try await frameTimes(of: thrice)
        #expect((29...31).contains(single.count), "\(single.count) frames")
        #expect((88...92).contains(triple.count), "\(triple.count) frames")
        #expect(abs(try await AVURLAsset(url: once).load(.duration).seconds - 1) < 0.1)
        #expect(abs(try await AVURLAsset(url: thrice).load(.duration).seconds - 3) < 0.1)

        // No frame repeated, and none missing where one round meets the next.
        let gaps = zip(triple.dropFirst(), triple).map { $0 - $1 }
        #expect(gaps.allSatisfy { $0 > 0 && $0 < 2.1 / 30 }, "\(gaps.min() ?? 0)–\(gaps.max() ?? 0) s")
    }

    @Test func smoothnessFitsTheVideo() {
        // Up to 240 frames a second, in doublings.
        for (rate, multiple) in [(24.0, 8), (25, 8), (29.97, 8), (30, 8), (50, 4), (59.94, 4), (60, 4), (120, 2), (240, 1)] {
            #expect(FrameSmoother.multiple(rate: rate, seconds: 10, pixels: 2732 * 1440) == multiple, "\(rate) fps")
        }
        // A long video gets fewer, so it doesn't take all day.
        #expect(FrameSmoother.multiple(rate: 30, seconds: 82, pixels: 2732 * 1440) == 8)
        #expect(FrameSmoother.multiple(rate: 30, seconds: 180, pixels: 2732 * 1440) == 4)
        #expect(FrameSmoother.multiple(rate: 30, seconds: 3600, pixels: 2732 * 1440) == 1)
        #expect(FrameSmoother.multiple(rate: 0, seconds: 10, pixels: 2732 * 1440) == 1)
        // Nor does 4K, which is a lot to decode all the time.
        #expect(FrameSmoother.multiple(rate: 30, seconds: 10, pixels: 3840 * 2160) == 4)
        #expect(FrameSmoother.multiple(rate: 60, seconds: 10, pixels: 3840 * 2160) == 2)
    }

    /// What the aerial player needs to slow down smoothly: 240 frames a
    /// second, all in layers it shows.
    @Test(.enabled(if: VTFrameRateConversionConfiguration.isSupported))
    func smoothCopyHasFramesInBetweenThatShow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MosaicSmoothTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mov"), smooth = dir.appendingPathComponent("smooth.mov")
        try await makeTestVideo(at: source, seconds: 1, fps: 30)
        try await VideoEncoder.encodeAerial(source, to: smooth, repeats: 2, smooth: true) { _ in }

        let times = try await frameTimes(of: smooth)
        #expect(times.count == 480)
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        // The seam between the rounds included.
        #expect(gaps.allSatisfy { abs($0 - 1.0 / 240) < 0.0001 }, "\(gaps.min() ?? 0)–\(gaps.max() ?? 0) s")
        // The player only shows layers 0 and 1 at first, and moves up at a
        // frame marked as safe for it: above them, frames could stay unseen.
        let layers = try await layers(of: smooth)
        #expect(layers.frames.keys.sorted() == [0, 1])
        #expect(abs((layers.frames[1] ?? 0) - 240) <= 4)
        #expect(layers.access > 200)
    }

    @Test func repeatedFramesAreFoundByTheirRhythm() {
        // 25 frames a second saved as 30, with uneven motion and compression noise.
        let motion = [0.4, 0.9, 0.35, 1.2, 0.5]
        let converted: [Double] = (0..<120).map { index in
            if index % 6 == 5 { return index % 4 == 1 ? 0.05 : 0.11 }
            return motion[index % 5]
        }
        #expect(RepeatedFrames.find(in: converted) == Set((0..<120).filter { $0 % 6 == 5 }.map { $0 + 1 }))
        // 30 saved as 60: every second frame.
        let doubled: [Double] = (0..<120).map { $0 % 2 == 0 ? 0.02 : 0.8 }
        #expect(RepeatedFrames.find(in: doubled).count >= 58)
        let stops: [Double] = (0..<120).map { [17, 30, 71, 80, 104, 107].contains($0) ? 0.01 : 0.6 }
        // Nothing to find in plain motion, a still picture, or a scene that stops now and then.
        #expect(RepeatedFrames.find(in: (0..<120).map { motion[$0 % 5] }).isEmpty)
        #expect(RepeatedFrames.find(in: Array(repeating: 0, count: 120)).isEmpty)
        #expect(RepeatedFrames.find(in: stops).isEmpty)
        #expect(RepeatedFrames.find(in: []).isEmpty)
    }

    /// Without this, each repeat is a freeze that the slowdown stretches.
    @Test(.enabled(if: VTFrameRateConversionConfiguration.isSupported))
    func smoothCopyHasNoFreezesFromRepeatedFrames() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MosaicRepeatTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mov"), smooth = dir.appendingPathComponent("smooth.mov")
        try await makeTestVideo(at: source, seconds: 2, fps: 30, repeating: 6)
        #expect(RepeatedFrames.find(in: try await changes(in: source)).count == 10)
        try await VideoEncoder.encodeAerial(source, to: smooth, smooth: true) { _ in }

        #expect(try await frameTimes(of: smooth).count == 480)
        // A repeat would leave 8 frames in a row almost the same. The last
        // frame is held, so the end isn't counted.
        let moved = try await changes(in: smooth).prefix(460)
        let stretches = stride(from: 0, to: moved.count - 8, by: 4).map { moved[$0..<($0 + 8)].reduce(0, +) }
        let typical = stretches.sorted()[stretches.count / 2]
        #expect((stretches.min() ?? 0) > typical * 0.4, "\(stretches.min() ?? 0) of \(typical)")
    }

    private func changes(in url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        ])
        reader.add(output)
        return try await RepeatedFrames.changes(reader, output)
    }

    /// How many frames each temporal layer has, and how many of those above
    /// the base are marked as a place to start showing their layer.
    private func layers(of url: URL) async throws -> (frames: [Int: Int], access: Int) {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var frames: [Int: Int] = [:], access = 0
        while let sample = output.copyNextSampleBuffer() {
            let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]])?.first
            guard let layer = (info?[kCMSampleAttachmentKey_HEVCTemporalLevelInfo as String] as? [String: Any])?[
                kCMHEVCTemporalLevelInfoKey_TemporalLevel as String] as? Int else { continue }
            frames[layer, default: 0] += 1
            if layer > 0, info?[kCMSampleAttachmentKey_HEVCTemporalSubLayerAccess as String] as? Bool == true { access += 1 }
        }
        return (frames, access)
    }

    /// When each frame shows, in order (HEVC stores them out of order).
    private func frameTimes(of url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { times.append(sample.presentationTimeStamp.seconds) }
        }
        #expect(reader.status == .completed)
        return times.sorted()
    }
}

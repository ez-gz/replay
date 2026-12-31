import AVFoundation
import VideoToolbox
import XCTest
@testable import Replay

final class ReplayPipelineTests: XCTestCase {
    func testFreezeStitchesAndSavesVideoOnlyTrimWithNotes() async throws {
        let fixture = try EncoderFixture()
        let samples = try await fixture.samples(at: [0, 1, 2, 3, 4, 5])
        let replay = try await freeze(samples, at: 6)
        XCTAssertEqual(replay.segments.count, 3)
        let prepared = try await PreparedReplay.prepare(replay)
        XCTAssertEqual(prepared.duration, 6, accuracy: 0.01)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = try await prepared.save(start: 1.25, end: 4.25, notes: "A visible UI bug", root: root)
        let movie = AVURLAsset(url: output.appendingPathComponent("clip.mp4"))
        let video = try await movie.loadTracks(withMediaType: .video)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(video.count, 1)
        XCTAssertTrue(audio.isEmpty)
        XCTAssertEqual(duration, 3, accuracy: 1)
        let generator = AVAssetImageGenerator(asset: movie)
        _ = try await generator.image(at: CMTime(seconds: duration / 2, preferredTimescale: 600))
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("notes.md"), encoding: .utf8), "A visible UI bug")
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("meta.json"))) as? [String: Any])
        XCTAssertEqual(meta["sourceApp"] as? String, "Fixture")
        XCTAssertEqual(meta["display"] as? String, "Test display")
        XCTAssertEqual(meta["duration"] as? Double, duration)
        XCTAssertNotNil(meta["created"])
    }

    func testSplitAndCutMiddleStitchesAndExportsVideoOnly() async throws {
        let fixture = try EncoderFixture()
        let samples = try await fixture.samples(at: [0, 1, 2, 3, 4, 5])
        let replay = try await freeze(samples, at: 6)
        let prepared = try await PreparedReplay.prepare(replay)
        XCTAssertEqual(prepared.duration, 6, accuracy: 0.01)

        // Keep [0...1.5] and [4.0...5.5], cutting out the middle [1.5...4.0]
        let stitched = try await prepared.stitchedComposition(keeping: [0.0...1.5, 4.0...5.5])
        XCTAssertEqual(stitched.duration.seconds, 3.0, accuracy: 0.05)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = try await prepared.save(ranges: [0.0...1.5, 4.0...5.5], notes: "Cut out the loading spinner", root: root)
        let movie = AVURLAsset(url: output.appendingPathComponent("clip.mp4"))
        let video = try await movie.loadTracks(withMediaType: .video)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(video.count, 1)
        XCTAssertTrue(audio.isEmpty)
        XCTAssertEqual(duration, 3.0, accuracy: 1.0)
        let generator = AVAssetImageGenerator(asset: movie)
        _ = try await generator.image(at: CMTime(seconds: duration / 2, preferredTimescale: 600))
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("notes.md"), encoding: .utf8), "Cut out the loading spinner")
    }

    func testRetentionCutsIntoAStillSegment() async throws {
        let fixture = try EncoderFixture()
        let samples = try await fixture.samples(at: [0, 2, 4])
        let replay = try await freeze(samples, at: 90)
        XCTAssertEqual(replay.segments.count, 1)
        let prepared = try await PreparedReplay.prepare(replay)
        XCTAssertEqual(prepared.duration, 60, accuracy: 0.01)
        let playerAsset = AVAssetImageGenerator(asset: prepared.video)
        _ = try await playerAsset.image(at: CMTime(seconds: 30, preferredTimescale: 600))
    }

    private func freeze(_ samples: [CMSampleBuffer], at end: Int64) async throws -> FrozenReplay {
        let lane = DispatchQueue(label: "pipeline-test")
        let ring = try SegmentRing(queue: lane, minutes: 1)
        return try await withCheckedThrowingContinuation { continuation in
            lane.sync {
                samples.forEach(ring.append)
                ring.freeze(at: CMTime(value: end, timescale: 1), sourceApp: "Fixture", display: "Test display",
                            created: Date(timeIntervalSince1970: 1_000_000)) { result in
                    withExtendedLifetime(ring) { continuation.resume(with: result) }
                }
            }
        }
    }

    private final class EncoderFixture {
        let session: VTCompressionSession
        let image: CVPixelBuffer

        init() throws {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(allocator: nil, width: 64, height: 64, codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            guard status == noErr, let session else { throw ReplayFailure("Fixture encoder unavailable: \(status)") }
            self.session = session
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            var image: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
            self.image = try XCTUnwrap(image)
            CVPixelBufferLockBaseAddress(self.image, [])
            memset(CVPixelBufferGetBaseAddress(self.image), 128, CVPixelBufferGetDataSize(self.image))
            CVPixelBufferUnlockBaseAddress(self.image, [])
        }

        deinit { VTCompressionSessionInvalidate(session) }

        func samples(at stamps: [Int64]) async throws -> [CMSampleBuffer] {
            var samples: [CMSampleBuffer] = []
            for stamp in stamps {
                let sample: CMSampleBuffer = try await withCheckedThrowingContinuation { continuation in
                    let status = VTCompressionSessionEncodeFrame(session, imageBuffer: image,
                        presentationTimeStamp: CMTime(value: stamp, timescale: 1), duration: .invalid,
                        frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary, infoFlagsOut: nil) {
                            status, _, sample in
                            if status == noErr, let sample { continuation.resume(returning: sample) }
                            else { continuation.resume(throwing: ReplayFailure("Fixture frame failed: \(status)")) }
                        }
                    if status != noErr { continuation.resume(throwing: ReplayFailure("Fixture encode failed: \(status)")) }
                    else { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }
                }
                samples.append(sample)
            }
            return samples
        }
    }
}

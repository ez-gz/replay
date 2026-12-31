import AVFoundation
import Foundation

struct PreparedReplay {
    let video: AVComposition
    let frozen: FrozenReplay

    var duration: Double { video.duration.seconds }

    static func prepare(_ frozen: FrozenReplay) async throws -> Self {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video,
                                                       preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ReplayFailure("Cannot create the replay timeline.")
        }
        var cursor = CMTime.zero
        for segment in frozen.segments {
            let asset = AVURLAsset(url: segment.url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let available = try await source.load(.timeRange)
            let start = max(frozen.start, segment.start)
            let end = min(frozen.end, segment.end)
            let range = CMTimeRange(start: available.start + (start - segment.start), duration: end - start)
                .intersection(available)
            guard range.duration > .zero else { continue }
            try track.insertTimeRange(range, of: source, at: cursor)
            cursor = cursor + range.duration
        }
        guard cursor > .zero else { throw ReplayFailure("There are no replay frames to preview.") }
        return Self(video: composition, frozen: frozen)
    }

    func stitchedComposition(keeping ranges: [ClosedRange<Double>]) async throws -> AVComposition {
        let valid = ranges
            .filter { $0.lowerBound.isFinite && $0.upperBound.isFinite && $0.lowerBound >= 0 && $0.upperBound > $0.lowerBound && $0.upperBound <= duration + 0.001 }
            .sorted { $0.lowerBound < $1.lowerBound }
        guard !valid.isEmpty else {
            throw ReplayFailure("Keep at least one clip segment before saving.")
        }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video,
                                                       preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ReplayFailure("Cannot create the stitched replay timeline.")
        }

        struct SourceSlice {
            let asset: AVURLAsset
            let track: AVAssetTrack
            let sourceStart: CMTime
            let timelineStart: Double
            let timelineEnd: Double
        }

        var slices: [SourceSlice] = []
        var sourceCursor = 0.0
        for segment in frozen.segments {
            let asset = AVURLAsset(url: segment.url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let available = try await source.load(.timeRange)
            let segStart = max(frozen.start, segment.start)
            let segEnd = min(frozen.end, segment.end)
            let range = CMTimeRange(start: available.start + (segStart - segment.start), duration: segEnd - segStart)
                .intersection(available)
            let dur = range.duration.seconds
            guard dur > 0 else { continue }
            slices.append(SourceSlice(
                asset: asset,
                track: source,
                sourceStart: range.start,
                timelineStart: sourceCursor,
                timelineEnd: sourceCursor + dur
            ))
            sourceCursor += dur
        }

        var outputCursor = CMTime.zero
        for keep in valid {
            for slice in slices {
                let overlapStart = max(keep.lowerBound, slice.timelineStart)
                let overlapEnd = min(keep.upperBound, slice.timelineEnd)
                guard overlapEnd > overlapStart else { continue }
                let offset = CMTime(seconds: overlapStart - slice.timelineStart, preferredTimescale: 60000)
                let dur = CMTime(seconds: overlapEnd - overlapStart, preferredTimescale: 60000)
                let timeRange = CMTimeRange(start: slice.sourceStart + offset, duration: dur)
                guard timeRange.duration > .zero else { continue }
                try track.insertTimeRange(timeRange, of: slice.track, at: outputCursor)
                outputCursor = outputCursor + timeRange.duration
            }
        }

        guard outputCursor > .zero else {
            throw ReplayFailure("There are no replay frames in the selected segments.")
        }
        return composition
    }

    func save(start: Double, end: Double, notes: String, root: URL) async throws -> URL {
        guard start.isFinite, end.isFinite, start >= 0, end > start, end <= duration else {
            throw ReplayFailure("Cannot export this selection as an MP4 without re-encoding.")
        }
        return try await save(ranges: [start...end], notes: notes, root: root)
    }

    func save(ranges: [ClosedRange<Double>], notes: String, root: URL) async throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".replay-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }

        let stitched = try await stitchedComposition(keeping: ranges)
        let videoURL = staging.appendingPathComponent("clip.mp4")
        guard let session = AVAssetExportSession(asset: stitched, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else {
            throw ReplayFailure("Cannot export this selection as an MP4 without re-encoding.")
        }
        if #available(macOS 15.0, *) {
            try await session.export(to: videoURL, as: .mp4)
        } else {
            session.outputURL = videoURL
            session.outputFileType = .mp4
            await session.export()
            guard session.status == .completed else {
                throw session.error ?? ReplayFailure("MP4 export did not finish.")
            }
        }

        try notes.write(to: staging.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let exportedDuration = try await AVURLAsset(url: videoURL).load(.duration).seconds
        let metadata = Metadata(sourceApp: frozen.sourceApp, display: frozen.display,
                                duration: exportedDuration, created: frozen.created)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(metadata).write(to: staging.appendingPathComponent("meta.json"), options: .atomic)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: frozen.created)
        var folder = root.appendingPathComponent(stamp, isDirectory: true)
        var suffix = 2
        while manager.fileExists(atPath: folder.path) {
            folder = root.appendingPathComponent("\(stamp)_\(suffix)", isDirectory: true)
            suffix += 1
        }
        try manager.moveItem(at: staging, to: folder)
        return folder
    }

    private struct Metadata: Encodable {
        let sourceApp: String?
        let display: String
        let duration: Double
        let created: Date

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(sourceApp, forKey: .sourceApp)
            try fields.encode(display, forKey: .display)
            try fields.encode(duration, forKey: .duration)
            try fields.encode(created, forKey: .created)
        }

        private enum CodingKeys: String, CodingKey { case sourceApp, display, duration, created }
    }
}

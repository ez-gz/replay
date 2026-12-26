import AVFoundation

struct ReplayFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

struct EncodedSegment {
    let start: CMTime
    var samples: [CMSampleBuffer]
}

final class DiskSegment {
    let url: URL
    let start: CMTime
    let end: CMTime
    private let directory: CacheDirectory
    let ready = DispatchGroup()
    var result: Result<Void, Error>?

    init(directory: CacheDirectory, start: CMTime, end: CMTime) {
        self.directory = directory
        url = directory.url.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        self.start = start
        self.end = end
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

final class CacheDirectory {
    let url: URL

    init() throws {
        let parent = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
            .appendingPathComponent(AppIdentity.identifier)
        url = parent.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func clearStaleRuns() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(at: caches.appendingPathComponent(AppIdentity.identifier))
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

enum SegmentWriter {
    private static let queue = DispatchQueue(label: "Replay.segment-writer", qos: .userInitiated)

    static func write(_ segment: EncodedSegment, into file: DiskSegment,
                      completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            do {
                guard let first = segment.samples.first else { throw ReplayFailure("No encoded frames.") }
                let writer = try AVAssetWriter(outputURL: file.url, fileType: .mp4)
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                               sourceFormatHint: first.formatDescription)
                guard writer.canAdd(input) else { throw ReplayFailure("Cannot write the H.264 track.") }
                writer.add(input)
                guard writer.startWriting() else { throw writer.error ?? ReplayFailure("Cannot start writing.") }
                writer.startSession(atSourceTime: segment.start)
                var index = 0
                var finished = false
                input.requestMediaDataWhenReady(on: queue) {
                    guard !finished else { return }
                    while index < segment.samples.count, input.isReadyForMoreMediaData {
                        let sample = segment.samples[index]
                        let next = index + 1 < segment.samples.count
                            ? segment.samples[index + 1].presentationTimeStamp : file.end
                        let pts = sample.presentationTimeStamp
                        var timing = CMSampleTimingInfo(duration: next - pts, presentationTimeStamp: pts,
                                                        decodeTimeStamp: sample.decodeTimeStamp)
                        var timed: CMSampleBuffer?
                        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                    sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                    sampleBufferOut: &timed) == noErr, let timed, input.append(timed) else {
                            finished = true
                            let error = writer.error ?? ReplayFailure("Cannot append an encoded frame.")
                            writer.cancelWriting()
                            completion(.failure(error))
                            return
                        }
                        index += 1
                    }
                    if index == segment.samples.count {
                        finished = true
                        writer.endSession(atSourceTime: file.end)
                        input.markAsFinished()
                        writer.finishWriting {
                            if writer.status == .completed { completion(.success(())) }
                            else { completion(.failure(writer.error ?? ReplayFailure("Cannot finish the segment."))) }
                        }
                    }
                }
            } catch { completion(.failure(error)) }
        }
    }
}

struct FrozenReplay {
    let segments: [DiskSegment]
    let start: CMTime
    let end: CMTime
    let sourceApp: String?
    let display: String
    let created: Date
}

final class SegmentRing {
    private let queue: DispatchQueue
    private let directory: CacheDirectory
    private let retention: CMTime
    private var active: EncodedSegment?
    private var files: [DiskSegment] = []
    private var pending = 0
    private var lastFailure: Error?
    private var lastPTS = CMTime.invalid

    init(queue: DispatchQueue, minutes: Int) throws {
        self.queue = queue
        directory = try CacheDirectory()
        retention = CMTime(value: Int64(minutes * 60), timescale: 1)
    }

    func append(_ sample: CMSampleBuffer) {
        let pts = sample.presentationTimeStamp
        guard pts.isNumeric, !lastPTS.isNumeric || pts > lastPTS else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]]
        let isSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        if let current = active, isSync, pts - current.start >= CMTime(value: 2, timescale: 1) {
            if let file = persist(current, end: pts) { files.append(file) }
            active = nil
        }
        if active == nil {
            guard isSync else { return }
            active = EncodedSegment(start: pts, samples: [])
        }
        // Bound compressed memory even if the encoder stops emitting sync frames.
        guard active!.samples.count < 240 else { return }
        active!.samples.append(sample)
        lastPTS = pts
        files.removeAll { $0.end <= pts - retention }
    }

    func freeze(at time: CMTime, sourceApp: String?, display: String, created: Date,
                completion: @escaping (Result<FrozenReplay, Error>) -> Void) {
        let end = lastPTS.isNumeric ? max(time, lastPTS + CMTime(value: 1, timescale: 60)) : time
        let start = end - retention
        files.removeAll { $0.end <= start }
        var frozen = files
        if let active {
            guard let tail = persist(active, end: end) else {
                completion(.failure(lastFailure ?? ReplayFailure("The disk writer is busy. Try again shortly.")))
                return
            }
            frozen.append(tail)
        }
        guard !frozen.isEmpty else {
            completion(.failure(lastFailure ?? ReplayFailure("No screen video yet. Try again in a moment.")))
            return
        }
        let group = DispatchGroup()
        for file in frozen {
            group.enter()
            file.ready.notify(queue: queue) { group.leave() }
        }
        let replay = FrozenReplay(segments: frozen, start: start, end: end, sourceApp: sourceApp,
                                  display: display, created: created)
        group.notify(queue: queue) {
            if let error = replay.segments.compactMap({ file -> Error? in
                if case .failure(let error) = file.result { return error }
                return nil
            }).first {
                completion(.failure(error))
            } else {
                completion(.success(replay))
            }
        }
    }

    private func persist(_ segment: EncodedSegment, end: CMTime) -> DiskSegment? {
        guard pending < 4 else { return nil }
        pending += 1
        let file = DiskSegment(directory: directory, start: segment.start, end: end)
        file.ready.enter()
        SegmentWriter.write(segment, into: file) { [weak self, queue] result in
            queue.async {
                if let self {
                    self.pending -= 1
                    if case .failure(let error) = result {
                        self.lastFailure = error
                        self.files.removeAll { $0 === file }
                    }
                }
                file.result = result
                file.ready.leave()
            }
        }
        return file
    }
}

import AppKit
import ScreenCaptureKit
import VideoToolbox

final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Configuration {
        let resolution: Resolution
        let fps: Int
        let minutes: Int
        let displayID: UInt32
        let fallbackDisplay: UInt32
        let names: [UInt32: String]
    }

    private let queue = DispatchQueue(label: "Replay.screen-capture", qos: .userInitiated)
    private var ring: SegmentRing?
    @MainActor private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var lastForced = CMTime.invalid
    private var inFlight = 0
    private var streamFailed: ((Error) -> Void)?
    @MainActor private(set) var displayName = ""

    @MainActor func start(_ settings: Configuration, failed: @escaping (Error) -> Void) async throws {
        let available = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let requested = settings.displayID == 0 ? settings.fallbackDisplay : settings.displayID
        guard let display = available.displays.first(where: { $0.displayID == requested })
                           ?? available.displays.first(where: { $0.displayID == settings.fallbackDisplay })
                           ?? available.displays.first else {
            throw ReplayFailure("No display is available to record.")
        }
        displayName = settings.names[display.displayID] ?? "Display \(display.displayID)"
        let nativeWidth = CGDisplayPixelsWide(display.displayID)
        let nativeHeight = CGDisplayPixelsHigh(display.displayID)
        let (width, height) = settings.resolution.dimensions(width: nativeWidth > 0 ? nativeWidth : display.width,
                                                            height: nativeHeight > 0 ? nativeHeight : display.height)
        try queue.sync {
            ring = try SegmentRing(queue: queue, minutes: settings.minutes)
            encoder = try Self.makeEncoder(width: width, height: height, settings: settings)
            streamFailed = failed
        }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(settings.fps))
        configuration.queueDepth = 3
        configuration.showsCursor = true
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.capturesAudio = false
        if #available(macOS 15.0, *) { configuration.captureMicrophone = false }
        let excluded = available.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
    }

    @MainActor func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        queue.async { [self] in
            if let encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
            ring = nil
            streamFailed = nil
        }
    }

    @MainActor func freeze(sourceApp: String?, completion: @escaping (Result<FrozenReplay, Error>) -> Void) {
        let time = CMClockGetTime(CMClockGetHostTimeClock())
        let created = Date()
        let display = displayName
        queue.async { [self] in
            if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: time) }
            queue.async { [self] in
                guard let ring else {
                    completion(.failure(ReplayFailure("Screen recording is paused.")))
                    return
                }
                ring.freeze(at: time, sourceApp: sourceApp, display: display, created: created, completion: completion)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in streamFailed?(error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, inFlight < 4, let encoder, let image = sampleBuffer.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let rawStatus = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus), status == .complete || status == .started else { return }
        let pts = sampleBuffer.presentationTimeStamp
        guard pts.isNumeric else { return }
        let force = !lastForced.isNumeric || pts - lastForced >= CMTime(value: 2, timescale: 1)
        let properties = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        inFlight += 1
        let result = VTCompressionSessionEncodeFrame(encoder, imageBuffer: image, presentationTimeStamp: pts,
                                                      duration: .invalid, frameProperties: properties,
                                                      infoFlagsOut: nil) { [weak self] status, _, encoded in
            guard let self else { return }
            self.queue.async {
                self.inFlight -= 1
                if status == noErr, let encoded, CMSampleBufferDataIsReady(encoded) { self.ring?.append(encoded) }
            }
        }
        if result != noErr { inFlight -= 1 }
        else if force { lastForced = pts }
    }

    private static func makeEncoder(width: Int, height: Int, settings: Configuration) throws -> VTCompressionSession {
        var session: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width),
                        height: Int32(height), codecType: kCMVideoCodecType_H264,
                        encoderSpecification: specification, imageBufferAttributes: nil,
                        compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { throw ReplayFailure("Hardware H.264 encoding is unavailable (\(status)).") }
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: settings.fps)),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 1)),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: settings.fps)),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: settings.resolution.bitrate))
        ]
        for (key, value) in properties {
            let result = VTSessionSetProperty(session, key: key, value: value)
            guard result == noErr else { throw ReplayFailure("Cannot configure hardware H.264: \(key) (\(result)).") }
        }
        let result = VTCompressionSessionPrepareToEncodeFrames(session)
        guard result == noErr else { throw ReplayFailure("Cannot prepare hardware H.264 (\(result)).") }
        return session
    }
}

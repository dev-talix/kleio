import AppKit
import AVFoundation
import ScreenCaptureKit

// The picker controls video only. Application audio remains the explicit shortcut target.
enum VideoCaptureMode: String, CaseIterable, Identifiable {
    case window, display
    var id: String { rawValue }
    var title: String { self == .window ? "Window" : "Display" }
}

@MainActor
final class ScreenCapturePicker: NSObject, SCContentSharingPickerObserver {
    private var continuation: CheckedContinuation<SCContentFilter, Error>?
    private var activeSelectionID: UInt64?
    private var nextSelectionID: UInt64 = 0

    deinit {
        SCContentSharingPicker.shared.remove(self)
    }

    func select(_ mode: VideoCaptureMode) async throws -> SCContentFilter {
        if continuation != nil {
            cancel()
        }
        try Task.checkCancellation()

        nextSelectionID &+= 1
        let selectionID = nextSelectionID
        activeSelectionID = selectionID

        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = mode == .window ? .singleWindow : .singleDisplay
        configuration.allowsChangingSelectedContent = false
        if let id = Bundle.main.bundleIdentifier { configuration.excludedBundleIDs = [id] }
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, self.activeSelectionID == selectionID else {
                    if self.activeSelectionID == selectionID {
                        self.activeSelectionID = nil
                        self.close()
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                picker.present(using: mode == .window ? .window : .display)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(selectionID: selectionID)
            }
        }
    }

    func cancel() {
        activeSelectionID = nil
        let pending = continuation
        continuation = nil
        close()
        pending?.resume(throwing: CancellationError())
    }

    private func cancel(selectionID: UInt64) {
        guard activeSelectionID == selectionID else { return }
        cancel()
    }

    func close() {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.cancel() }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in
            self.activeSelectionID = nil
            let pending = self.continuation
            self.continuation = nil
            self.close()
            pending?.resume(returning: filter)
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            self.activeSelectionID = nil
            let pending = self.continuation
            self.continuation = nil
            self.close()
            pending?.resume(throwing: error)
        }
    }
}

/// Native screen capture feeds a serial writer. The native picker owns permission selection.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private let sampleQueue = DispatchQueue(label: "Scribe.ScreenSamples", qos: .userInitiated)
    private var stream: SCStream?
    private var writer: TimelineVideoWriter?
    private var onError: (@Sendable (String) -> Void)?
    private var onFirstFrame: (@Sendable (TimeInterval) -> Void)?
    private var recordedStartOffset: TimeInterval?
    var startOffset: TimeInterval? { sampleQueue.sync { writer?.startOffset ?? recordedStartOffset } }
    private var failure: Error?
    private var acceptingFrames = false
    private var stopping = false

    func start(filter: SCContentFilter, writingTo url: URL, clock: RecordingClock,
               onError: @escaping @Sendable (String) -> Void,
               onFirstFrame: @escaping @Sendable (TimeInterval) -> Void) async throws {
        let configuration = SCStreamConfiguration()
        let pixelSize = CGSize(width: filter.contentRect.width * CGFloat(filter.pointPixelScale),
            height: filter.contentRect.height * CGFloat(filter.pointPixelScale))
        let scale = min(1, 1920 / max(1, max(pixelSize.width, pixelSize.height)))
        configuration.width = max(2, Int(pixelSize.width * scale) / 2 * 2)
        configuration.height = max(2, Int(pixelSize.height * scale) / 2 * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 5
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.capturesAudio = false
        let writer = try TimelineVideoWriter(url: url, width: configuration.width, height: configuration.height, clock: clock)
        sampleQueue.sync {
            self.writer = writer
            self.onError = onError
            self.onFirstFrame = onFirstFrame
            self.recordedStartOffset = nil
            self.failure = nil
            self.stopping = false
            self.acceptingFrames = true
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
        } catch {
            self.stream = nil
            sampleQueue.sync {
                self.stopping = true
                self.acceptingFrames = false
                self.writer = nil
                self.onError = nil
                self.onFirstFrame = nil
            }
            _ = try? await writer.finish()
            throw error
        }
    }

    func stop() async throws -> TimeInterval {
        let stream = self.stream
        self.stream = nil
        sampleQueue.sync {
            stopping = true
            acceptingFrames = false
            onError = nil
            onFirstFrame = nil
        }
        if let stream {
            do { try await stream.stopCapture() }
            catch { sampleQueue.sync { if failure == nil { failure = error } } }
        }
        let writer: TimelineVideoWriter? = sampleQueue.sync {
            let activeWriter = self.writer
            self.recordedStartOffset = activeWriter?.startOffset ?? self.recordedStartOffset
            self.writer = nil
            return activeWriter
        }
        guard let writer else {
            if let failure = sampleQueue.sync(execute: { self.failure }) { throw failure }
            throw TimelineVideoWriter.CaptureError.noFrames
        }
        let duration = try await writer.finish()
        if let failure = sampleQueue.sync(execute: { self.failure }) { throw failure }
        return duration
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        sampleQueue.async { self.fail(error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, acceptingFrames, !stopping, failure == nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        do {
            if try writer?.append(sampleBuffer) == true, let offset = writer?.startOffset, let onFirstFrame {
                onFirstFrame(offset)
                self.onFirstFrame = nil
            }
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        guard !stopping, failure == nil else { return }
        failure = error
        let onError = self.onError
        self.onError = nil
        onError?(error.localizedDescription)
    }
}

/// Writes fragmented H.264 movies with pauses removed and device delays preserved.
/// Append calls must be serial; finish runs only after the capture queue has drained.
final class TimelineVideoWriter {
    enum CaptureError: LocalizedError {
        case writer(String)
        case noFrames
        var errorDescription: String? {
            switch self {
            case .writer(let message): return "Video could not be saved. \(message)"
            case .noFrames: return "The selected screen or window did not deliver any video frames."
            }
        }
    }

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let clock: RecordingClock
    private var lastTimestamp: CMTime?
    private var backpressureStarted: TimeInterval?
    private var finished = false
    private var finalizedDuration: TimeInterval?
    private(set) var startOffset: TimeInterval?
    var status: AVAssetWriter.Status { writer.status }

    init(url: URL, width: Int, height: Int, clock: RecordingClock) throws {
        self.clock = clock
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000,
                AVVideoMaxKeyFrameIntervalKey: 60]
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw CaptureError.writer("Unsupported encoder configuration.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CaptureError.writer("Encoder did not start.") }
        writer.startSession(atSourceTime: .zero)
    }

    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer) throws -> Bool {
        guard !finished, sampleBuffer.isValid, sampleBuffer.imageBuffer != nil,
              let seconds = clock.captureTime(at: sampleBuffer.presentationTimeStamp.seconds) else { return false }
        let timestamp = CMTime(seconds: seconds - (startOffset ?? seconds), preferredTimescale: 60_000)
        guard lastTimestamp.map({ timestamp > $0 }) ?? true else { return false }
        guard writer.status == .writing else {
            throw writer.error ?? CaptureError.writer("Encoder stopped.")
        }
        guard input.isReadyForMoreMediaData else {
            if writer.status == .failed { throw writer.error ?? CaptureError.writer("Encoder stopped.") }
            if backpressureStarted == nil { backpressureStarted = RecordingClock.now }
            if RecordingClock.now - (backpressureStarted ?? 0) > 5 {
                throw CaptureError.writer("Encoder has stopped accepting video frames.")
            }
            return false
        }
        backpressureStarted = nil
        let sample = try Self.retime(sampleBuffer, to: timestamp)
        guard input.append(sample) else { throw writer.error ?? CaptureError.writer("Encoder rejected a frame.") }
        lastTimestamp = timestamp
        if startOffset == nil { startOffset = seconds }
        return true
    }

    func finish() async throws -> TimeInterval {
        if finished {
            guard writer.status == .completed, let finalizedDuration else {
                throw writer.error ?? (startOffset != nil ? CaptureError.writer("Encoder stopped.") : CaptureError.noFrames)
            }
            return finalizedDuration
        }
        finished = true
        let lastTimestamp = self.lastTimestamp
        self.lastTimestamp = nil
        guard let lastTimestamp else {
            if writer.status == .writing { writer.cancelWriting() }
            throw writer.error ?? CaptureError.noFrames
        }
        let duration = max(clock.time() - (startOffset ?? 0), lastTimestamp.seconds + 1 / 30)
        if writer.status == .writing {
            writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 60_000))
            input.markAsFinished()
            await writer.finishWriting()
        }
        guard writer.status == .completed else {
            throw writer.error ?? CaptureError.writer("Encoder stopped.")
        }
        finalizedDuration = duration
        return duration
    }

    private static func retime(_ sample: CMSampleBuffer, to timestamp: CMTime) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: timestamp, decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &retimed)
        guard status == noErr, let retimed else { throw CaptureError.writer("Frame timing could not be stored.") }
        return retimed
    }
}

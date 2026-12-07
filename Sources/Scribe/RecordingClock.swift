import Foundation
import AVFoundation

/// Maps host-clock timestamps onto a session timeline with explicit pauses removed.
/// Audio, video, and the UI read the same clock, including after device interruptions.
final class RecordingClock: @unchecked Sendable {
    static var now: TimeInterval { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    private let lock = NSLock()
    private let start: TimeInterval
    private var pauses: [(start: TimeInterval, end: TimeInterval?)] = []
    private var stoppedAt: TimeInterval?

    init(start: TimeInterval = RecordingClock.now) { self.start = start }

    func pause(at hostTime: TimeInterval = RecordingClock.now) {
        lock.lock(); defer { lock.unlock() }
        guard pauses.last?.end != nil || pauses.isEmpty else { return }
        pauses.append((hostTime, nil))
    }

    func resume(at hostTime: TimeInterval = RecordingClock.now) {
        lock.lock(); defer { lock.unlock() }
        guard !pauses.isEmpty, pauses[pauses.count - 1].end == nil else { return }
        pauses[pauses.count - 1].end = hostTime
    }

    func stop(at hostTime: TimeInterval = RecordingClock.now) {
        lock.lock(); defer { lock.unlock() }
        if stoppedAt == nil { stoppedAt = hostTime }
    }

    func time(at hostTime: TimeInterval = RecordingClock.now) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return elapsed(at: min(hostTime, stoppedAt ?? hostTime))
    }

    func captureTime(at hostTime: TimeInterval) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        guard hostTime.isFinite, hostTime >= start, hostTime < (stoppedAt ?? .infinity),
              !pauses.contains(where: { hostTime >= $0.start && hostTime < ($0.end ?? .infinity) }) else { return nil }
        return elapsed(at: hostTime)
    }

    /// A queued audio buffer can cross pause, resume, or stop boundaries.
    /// Retain every active part, including a suffix whose buffer began while paused.
    func captureSlices(at hostTime: TimeInterval, duration: TimeInterval) -> [(start: TimeInterval, duration: TimeInterval, sourceOffset: TimeInterval)] {
        lock.lock(); defer { lock.unlock() }
        guard hostTime.isFinite, duration.isFinite, duration > 0 else { return [] }
        var cursor = max(start, hostTime)
        let end = min(hostTime + duration, stoppedAt ?? .infinity)
        guard end > cursor else { return [] }
        var slices: [(start: TimeInterval, duration: TimeInterval, sourceOffset: TimeInterval)] = []
        for pause in pauses {
            let pauseEnd = pause.end ?? .infinity
            guard pauseEnd > cursor else { continue }
            if pause.start >= end { break }
            if pause.start > cursor {
                slices.append((elapsed(at: cursor), pause.start - cursor, cursor - hostTime))
            }
            cursor = max(cursor, pauseEnd)
            if cursor >= end { return slices }
        }
        if cursor < end { slices.append((elapsed(at: cursor), end - cursor, cursor - hostTime)) }
        return slices
    }

    private func elapsed(at hostTime: TimeInterval) -> TimeInterval {
        let removed = pauses.reduce(0) { $0 + max(0, min(hostTime, $1.end ?? hostTime) - $1.start) }
        return max(0, hostTime - start - removed)
    }
}

/// Serial-queue writer that preserves gaps as silence instead of moving later speech earlier.
/// Both microphone and app capture use this durability and alignment boundary.
final class TimelineAudioWriter {
    enum WriterError: LocalizedError {
        case bufferAllocationFailed
        case invalidBufferLayout

        var errorDescription: String? {
            switch self {
            case .bufferAllocationFailed:
                return "Could not allocate an audio buffer for writing."
            case .invalidBufferLayout:
                return "Audio buffer layout was invalid for writing."
            }
        }
    }

    private static let silenceChunkFrames: AVAudioFrameCount = 4096
    private static let jitterToleranceSeconds: TimeInterval = 0.004

    private var file: AVAudioFile?
    private let clock: RecordingClock
    private var silenceBuffer: AVAudioPCMBuffer?

    init(url: URL, format: AVAudioFormat, clock: RecordingClock) throws {
        file = try AVAudioFile(forWriting: url, settings: format.settings,
            commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
        self.clock = clock
    }

    func write(_ buffer: AVAudioPCMBuffer, hostTime: TimeInterval) throws {
        guard let file else { return }
        let rate = buffer.format.sampleRate
        guard buffer.frameLength > 0, rate.isFinite, rate > 0 else { return }
        let jitterTolerance = max(AVAudioFramePosition(2), AVAudioFramePosition(rate * Self.jitterToleranceSeconds))
        for slice in clock.captureSlices(at: hostTime, duration: Double(buffer.frameLength) / rate) {
            let rawDestination = AVAudioFramePosition((slice.start * rate).rounded())
            let sourceStart = max(0, Int((slice.sourceOffset * rate).rounded()))
            let length = min(Int(buffer.frameLength) - sourceStart, Int((slice.duration * rate).rounded()))
            let destination: AVAudioFramePosition
            if file.length > 0 && sourceStart == 0 && abs(rawDestination - file.length) <= jitterTolerance {
                destination = file.length
            } else {
                destination = rawDestination
            }
            let overlap = Int(max(0, file.length - destination))
            guard length > overlap else { continue }
            // Bound scratch memory even when a disconnected device returns much later.
            if destination > file.length {
                let silence = try zeroedSilenceBuffer(for: buffer.format)
                while file.length < destination {
                    silence.frameLength = AVAudioFrameCount(min(Int64(Self.silenceChunkFrames), destination - file.length))
                    try file.write(from: silence)
                }
            }
            if sourceStart == 0 && overlap == 0 && length == buffer.frameLength {
                try file.write(from: buffer)
            } else {
                let framesToCopy = length - overlap
                guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(framesToCopy)) else {
                    throw WriterError.bufferAllocationFailed
                }
                copy.frameLength = AVAudioFrameCount(framesToCopy)
                let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
                let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
                guard source.count == target.count, bytesPerFrame > 0 else {
                    throw WriterError.invalidBufferLayout
                }
                let byteOffset = (sourceStart + overlap) * bytesPerFrame
                let byteCount = framesToCopy * bytesPerFrame
                for index in target.indices {
                    guard let dst = target[index].mData,
                          let src = source[index].mData,
                          byteOffset >= 0,
                          byteOffset + byteCount <= Int(source[index].mDataByteSize),
                          byteCount <= Int(target[index].mDataByteSize) else {
                        throw WriterError.invalidBufferLayout
                    }
                    memcpy(dst, src.advanced(by: byteOffset), byteCount)
                }
                try file.write(from: copy)
            }
        }
    }

    func finish() {
        file = nil
        silenceBuffer = nil
    }

    private func zeroedSilenceBuffer(for format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if let existing = silenceBuffer, existing.format == format {
            return existing
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.silenceChunkFrames) else {
            throw WriterError.bufferAllocationFailed
        }
        buffer.frameLength = buffer.frameCapacity
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = audioBuffer.mData {
                memset(data, 0, Int(audioBuffer.mDataByteSize))
            }
        }
        silenceBuffer = buffer
        return buffer
    }
}

import AVFoundation
import XCTest
@testable import Scribe

final class RecordingTimelineTests: XCTestCase {
    func testPauseRemovesOnlyPausedTimeAndRejectsDelayedPausedBuffers() {
        let clock = RecordingClock(start: 100)
        clock.pause(at: 105)
        clock.resume(at: 115)
        XCTAssertEqual(clock.time(at: 120), 10)
        XCTAssertEqual(clock.time(at: 103), 3)
        XCTAssertNil(clock.captureTime(at: 110))
        XCTAssertNil(clock.captureTime(at: 99))
        XCTAssertEqual(clock.captureTime(at: 116), 6)
    }
}

extension RecordingTimelineTests {
    func testAudioKeepsInitialAndDeviceGapsButRemovesPause() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
        samples.frameLength = 800
        for index in 0..<800 { samples.floatChannelData![0][index] = 0.5 }
        let clock = RecordingClock(start: 100)
        let writer = try TimelineAudioWriter(url: url, format: format, clock: clock)
        try writer.write(samples, hostTime: 100.1)
        clock.pause(at: 100.2)
        clock.resume(at: 110.2)
        try writer.write(samples, hostTime: 105)
        try writer.write(samples, hostTime: 110.2)
        try writer.write(samples, hostTime: 110.5)
        writer.finish()
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.length, 4_800)
        let result = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800)!
        try file.read(into: result)
        let channel = result.floatChannelData![0]
        XCTAssertTrue((0..<800).allSatisfy { channel[$0] == 0 })
        XCTAssertEqual(channel[1_200], 0.5)
        XCTAssertEqual(channel[2_000], 0.5)
        XCTAssertTrue((2_400..<4_000).allSatisfy { channel[$0] == 0 })
        XCTAssertEqual(channel[4_400], 0.5)
    }

    func testQueuedBufferIsClippedAtPauseAndStopBoundaries() {
        let clock = RecordingClock(start: 100)
        clock.pause(at: 102)
        clock.resume(at: 110)
        clock.stop(at: 113)
        XCTAssertEqual(clock.captureSlices(at: 101.5, duration: 1).first?.duration, 0.5)
        XCTAssertEqual(clock.captureSlices(at: 112.5, duration: 1).first?.duration, 0.5)
        XCTAssertNil(clock.captureTime(at: 114))
        XCTAssertEqual(clock.time(at: 200), 5)
    }
}

extension RecordingTimelineTests {
    func testBufferBeginningDuringPauseKeepsAudioAfterResume() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
        buffer.frameLength = 800
        for frame in 0..<800 { buffer.floatChannelData![0][frame] = Float(frame) / 800 }
        let clock = RecordingClock(start: 100)
        clock.pause(at: 100)
        clock.resume(at: 100.05)
        let writer = try TimelineAudioWriter(url: url, format: format, clock: clock)
        try writer.write(buffer, hostTime: 100)
        writer.finish()
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.length, 400)
        guard file.length == 400 else { return }
        let result = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 400)!
        try file.read(into: result)
        XCTAssertEqual(result.floatChannelData![0][0], 0.5)
        XCTAssertEqual(result.floatChannelData![0][399], 0.99875, accuracy: 0.00001)
    }
}

extension RecordingTimelineTests {
    func testInterleavedStereoBufferKeepsEveryActiveSpanAcrossTwoPauses() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8_000, channels: 2, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
        buffer.frameLength = 800
        for frame in 0..<800 {
            buffer.floatChannelData![0][frame * 2] = Float(frame) / 800
            buffer.floatChannelData![0][frame * 2 + 1] = -Float(frame) / 800
        }
        let clock = RecordingClock(start: 100)
        clock.pause(at: 100.02)
        clock.resume(at: 100.04)
        clock.pause(at: 100.06)
        clock.resume(at: 100.08)
        clock.stop(at: 100.1)
        let writer = try TimelineAudioWriter(url: url, format: format, clock: clock)
        try writer.write(buffer, hostTime: 100)
        writer.finish()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(file.length, 480)
        let result = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 480)!
        try file.read(into: result)
        for (index, value): (Int, Float) in [(0, 0), (159, 0.19875), (160, 0.4), (319, 0.59875), (320, 0.8), (479, 0.99875)] {
            XCTAssertEqual(result.floatChannelData![0][index], value, accuracy: 0.00001)
            XCTAssertEqual(result.floatChannelData![1][index], -value, accuracy: 0.00001)
        }
    }

    func testTinyCallbackJitterWritesContiguouslyWithoutSilenceClicks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let rate: Double = 48_000
        let frames: AVAudioFrameCount = 480
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) { buffer.floatChannelData![0][index] = 0.5 }

        let clock = RecordingClock(start: 100)
        let writer = try TimelineAudioWriter(url: url, format: format, clock: clock)
        let step = Double(frames) / rate
        let jitteredHostTimes = [
            100.0,
            100.0 + step + 1.0 / rate,
            100.0 + 2 * step - 1.0 / rate,
            100.0 + 3 * step + 2.0 / rate,
        ]
        for hostTime in jitteredHostTimes {
            try writer.write(buffer, hostTime: hostTime)
        }
        writer.finish()

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.length, 4 * AVAudioFramePosition(frames))
        let result = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4 * frames)!
        try file.read(into: result)
        let samples = Array(UnsafeBufferPointer(start: result.floatChannelData![0], count: Int(result.frameLength)))
        XCTAssertTrue(samples.allSatisfy { $0 == 0.5 })
    }

    func testRealGapsBeyondJitterToleranceStillInsertSilence() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let rate: Double = 48_000
        let frames: AVAudioFrameCount = 480
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) { buffer.floatChannelData![0][index] = 0.5 }

        let clock = RecordingClock(start: 100)
        let writer = try TimelineAudioWriter(url: url, format: format, clock: clock)
        // First buffer at t=0 (480 frames = 10 ms), second at t=20 ms (10 ms real gap = 480 silence frames),
        // third at t=140 ms (110 ms gap = 5280 silence frames, spanning multiple cached silence chunks).
        try writer.write(buffer, hostTime: 100.0)
        try writer.write(buffer, hostTime: 100.02)
        try writer.write(buffer, hostTime: 100.14)
        writer.finish()

        let file = try AVAudioFile(forReading: url)
        let expectedLength = AVAudioFramePosition(0.15 * rate)
        XCTAssertEqual(file.length, expectedLength)
        let result = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(expectedLength))!
        try file.read(into: result)
        let channel = result.floatChannelData![0]
        XCTAssertTrue((0..<480).allSatisfy { channel[$0] == 0.5 })
        XCTAssertTrue((480..<960).allSatisfy { channel[$0] == 0 })
        XCTAssertTrue((960..<1_440).allSatisfy { channel[$0] == 0.5 })
        XCTAssertTrue((1_440..<6_720).allSatisfy { channel[$0] == 0 })
        XCTAssertTrue((6_720..<7_200).allSatisfy { channel[$0] == 0.5 })
    }

    func testRmsLevelDetectsAudioOnChannelOneWhenChannelZeroIsSilent() {
        let nonInterleavedFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let nonInterleaved = AVAudioPCMBuffer(pcmFormat: nonInterleavedFormat, frameCapacity: 480)!
        nonInterleaved.frameLength = 480
        for index in 0..<480 {
            nonInterleaved.floatChannelData![0][index] = 0
            nonInterleaved.floatChannelData![1][index] = 0.5
        }
        XCTAssertGreaterThan(nonInterleaved.rmsLevel, 0.5)

        let interleavedFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
        let interleaved = AVAudioPCMBuffer(pcmFormat: interleavedFormat, frameCapacity: 480)!
        interleaved.frameLength = 480
        for index in 0..<480 {
            interleaved.floatChannelData![0][index * 2] = 0
            interleaved.floatChannelData![0][index * 2 + 1] = 0.5
        }
        XCTAssertEqual(interleaved.rmsLevel, nonInterleaved.rmsLevel, accuracy: 0.0001)

        let silent = AVAudioPCMBuffer(pcmFormat: nonInterleavedFormat, frameCapacity: 480)!
        silent.frameLength = 480
        for index in 0..<480 {
            silent.floatChannelData![0][index] = 0
            silent.floatChannelData![1][index] = 0
        }
        XCTAssertEqual(silent.rmsLevel, 0)
    }
}

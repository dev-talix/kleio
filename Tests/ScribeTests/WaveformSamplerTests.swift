import AVFoundation
import Foundation
import XCTest
@testable import Scribe

final class WaveformSamplerTests: XCTestCase {
    func testSamplesNormalizeSilenceAndMergeTracks() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = directory.appendingPathComponent("microphone.caf")
        let second = directory.appendingPathComponent("system.caf")
        try writeSineBurst(to: first, burstRange: 0..<2_000)
        try writeSineBurst(to: second, burstRange: 6_000..<8_000)

        let samples = await WaveformSampler.samples(for: [first, second], bucketCount: 100)

        XCTAssertEqual(samples.count, 100)
        XCTAssertEqual(samples.prefix(25).max() ?? 0, 1, accuracy: 0.001)
        XCTAssertEqual(samples.suffix(25).max() ?? 0, 1, accuracy: 0.001)
        XCTAssertLessThan(samples[40..<60].max() ?? 1, 0.001)
    }

    func testCacheHitsThenInvalidatesWhenAudioChanges() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audio = directory.appendingPathComponent("audio.caf")
        try writeSineBurst(to: audio, burstRange: 0..<2_000)

        let first = await WaveformSampler.samples(for: [audio], bucketCount: 64)
        let cache = directory.appendingPathComponent("waveform.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
        let firstCache = try Data(contentsOf: cache)

        let cached = await WaveformSampler.samples(for: [audio], bucketCount: 64)
        XCTAssertEqual(cached, first)
        XCTAssertEqual(try Data(contentsOf: cache), firstCache)

        try FileManager.default.removeItem(at: audio)
        try writeSineBurst(to: audio, burstRange: 6_000..<8_000)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(10)],
            ofItemAtPath: audio.path
        )
        let recomputed = await WaveformSampler.samples(for: [audio], bucketCount: 64)
        XCTAssertNotEqual(recomputed, first)
        XCTAssertEqual(recomputed.suffix(20).max() ?? 0, 1, accuracy: 0.001)
    }

    func testMultiTrackStartOffsetAlignment() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Each file is 1.0s at 8 kHz.
        let mic = directory.appendingPathComponent("mic.caf")
        let remote = directory.appendingPathComponent("remote.caf")
        // Mic bursts at [0.0s, 0.5s]; remote bursts at [0.5s, 1.0s] of its file.
        try writeSineBurst(to: mic, burstRange: 0..<4_000)
        try writeSineBurst(to: remote, burstRange: 4_000..<8_000)

        // With remote starting at offset 2.0s, shared timeline is 3.0s:
        // - Mic burst: [0.0s, 0.5s] -> buckets [0, 16)
        // - Silence gap: [0.5s, 2.5s] -> buckets [17, 83)
        // - Remote burst: [2.5s, 3.0s] -> buckets [84, 100)
        let tracks = [
            WaveformSampler.Track(url: mic, startOffset: 0),
            WaveformSampler.Track(url: remote, startOffset: 2.0)
        ]
        let samples = await WaveformSampler.samples(for: tracks, bucketCount: 100)

        XCTAssertEqual(samples.count, 100)
        XCTAssertEqual(samples[0..<16].max() ?? 0, 1, accuracy: 0.001)
        XCTAssertLessThan(samples[20..<80].max() ?? 1, 0.001)
        XCTAssertEqual(samples[85..<100].max() ?? 0, 1, accuracy: 0.001)

        // With explicit totalDuration: 4.0s, remote burst [2.5s, 3.0s] lands in buckets [62, 75)
        // and the trailing [3.0s, 4.0s] remains silent.
        let padded = await WaveformSampler.samples(for: tracks, totalDuration: 4.0, bucketCount: 100)
        XCTAssertEqual(padded[0..<12].max() ?? 0, 1, accuracy: 0.001)
        XCTAssertEqual(padded[64..<74].max() ?? 0, 1, accuracy: 0.001)
        XCTAssertLessThan(padded[80..<100].max() ?? 1, 0.001)
    }

    func testPostMergeNormalizationAndNoiseFloor() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let speech = directory.appendingPathComponent("speech.caf")
        let hiss = directory.appendingPathComponent("hiss.caf")
        try writeSineBurst(to: speech, burstRange: 0..<2_000, amplitude: 0.6)
        try writeSineBurst(to: hiss, burstRange: 6_000..<8_000, amplitude: 0.005)

        let merged = await WaveformSampler.samples(for: [speech, hiss], bucketCount: 100)
        XCTAssertEqual(merged[0..<25].max() ?? 0, 1, accuracy: 0.001)
        // Quiet hiss must retain its relative amplitude (~0.005 / 0.6 ≈ 0.0083) instead of being normalized to 1.0.
        let hissPeak = merged[75..<100].max() ?? 1
        XCTAssertGreaterThan(hissPeak, 0.005)
        XCTAssertLessThan(hissPeak, 0.02)

        // Sub-noise-floor audio should stay completely flat at 0.
        let ultraQuiet = directory.appendingPathComponent("floor.caf")
        try writeSineBurst(to: ultraQuiet, burstRange: 0..<8_000, amplitude: 1e-5)
        let flat = await WaveformSampler.samples(for: [ultraQuiet], bucketCount: 64)
        XCTAssertEqual(flat.max() ?? 1, 0)
    }

    func testCacheInvalidatesWhenStartOffsetChanges() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audio = directory.appendingPathComponent("track.caf")
        try writeSineBurst(to: audio, burstRange: 0..<4_000)

        let atZero = await WaveformSampler.samples(
            for: [WaveformSampler.Track(url: audio, startOffset: 0)],
            totalDuration: 2.0,
            bucketCount: 100
        )
        XCTAssertEqual(atZero[0..<24].max() ?? 0, 1, accuracy: 0.001)
        XCTAssertLessThan(atZero[50..<100].max() ?? 1, 0.001)

        // Same file on disk, different startOffset must invalidate cache and shift peaks.
        let atOne = await WaveformSampler.samples(
            for: [WaveformSampler.Track(url: audio, startOffset: 1.0)],
            totalDuration: 2.0,
            bucketCount: 100
        )
        XCTAssertNotEqual(atOne, atZero)
        XCTAssertLessThan(atOne[0..<48].max() ?? 1, 0.001)
        XCTAssertEqual(atOne[50..<74].max() ?? 0, 1, accuracy: 0.001)
    }

    func testCancelledTaskReturnsEmptyWithoutCaching() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audio = directory.appendingPathComponent("cancelled.caf")
        try writeSineBurst(to: audio, burstRange: 0..<8_000)

        let task = Task<[Float], Never> {
            await WaveformSampler.samples(for: [audio], bucketCount: 64)
        }
        task.cancel()
        let result = await task.value

        XCTAssertTrue(result.isEmpty)
        let cache = directory.appendingPathComponent("waveform.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaveformSamplerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeSineBurst(to url: URL, burstRange: Range<Int>, amplitude: Float = 0.6) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frameCount = 8_000
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)

        let samples = buffer.floatChannelData![0]
        for frame in 0..<frameCount {
            if burstRange.contains(frame) {
                samples[frame] = amplitude * sin(Float(frame) * 0.08)
            }
        }
        try file.write(from: buffer)
    }
}

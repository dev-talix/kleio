import AVFoundation
import XCTest
@testable import Scribe

final class RecordingPlaybackTests: XCTestCase {
    @MainActor
    func testPlaybackHonorsTrackOffsetsAndReportsMissingMedia() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000)!
        buffer.frameLength = 8_000
        for frame in 0..<8_000 { buffer.floatChannelData![0][frame] = 0.25 }
        do {
            let file = try AVAudioFile(forWriting: folder.appendingPathComponent("remote.caf"), settings: format.settings)
            try file.write(from: buffer)
        }
        var doc = ScribeDocument(title: "Meeting", kind: .recording, status: .ready)
        doc.tracks = [AudioTrack(source: .system, fileName: "remote.caf", startOffset: 2),
            AudioTrack(source: .microphone, fileName: "missing.caf")]
        let playback = PlaybackController()
        await playback.load(document: doc, folder: folder)
        XCTAssertNotNil(playback.player)
        XCTAssertEqual(playback.duration, 3, accuracy: 0.01)
        XCTAssertNotNil(playback.lastError)
        playback.seek(to: 2.5)
        XCTAssertEqual(playback.currentTime, 2.5)
        let player = playback.player
        await playback.load(document: doc, folder: folder)
        XCTAssertTrue(playback.player === player)

        var other = doc
        other.id = UUID()
        await playback.load(document: other, folder: folder)
        XCTAssertEqual(playback.documentID, other.id)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(playback.currentTime, 0)
        await playback.load(document: doc, folder: folder)
        XCTAssertEqual(playback.currentTime, 2.5, accuracy: 0.001)
        playback.unload()
    }

    func testTimeIntervalFormattingClampsNonFiniteAndNegativeValues() {
        let invalidValues: [TimeInterval] = [.nan, .infinity, -.infinity, -1.5, -0.001, -0.0]
        for value in invalidValues {
            XCTAssertEqual(value.clockString, "0:00", "clockString failed for \(value)")
            XCTAssertEqual(value.srtString, "00:00:00,000", "srtString failed for \(value)")
            XCTAssertEqual(value.vttString, "00:00:00.000", "vttString failed for \(value)")
        }

        XCTAssertEqual((62.345 as TimeInterval).clockString, "1:02")
        XCTAssertEqual((62.345 as TimeInterval).srtString, "00:01:02,345")
        XCTAssertEqual((62.345 as TimeInterval).vttString, "00:01:02.345")
        XCTAssertEqual((3723.0 as TimeInterval).clockString, "1:02:03")

        // Ensure huge finite values do not trap on Int conversion.
        XCTAssertFalse(Double.greatestFiniteMagnitude.clockString.isEmpty)
        XCTAssertFalse(Double.greatestFiniteMagnitude.srtString.isEmpty)
        XCTAssertFalse(Double.greatestFiniteMagnitude.vttString.isEmpty)
    }

    @MainActor
    func testScrubbingAndNonFiniteSeeksBehaveSafely() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000)!
        buffer.frameLength = 24_000
        for frame in 0..<24_000 { buffer.floatChannelData![0][frame] = 0.2 }
        do {
            let file = try AVAudioFile(forWriting: folder.appendingPathComponent("audio.caf"), settings: format.settings)
            try file.write(from: buffer)
        }

        var doc = ScribeDocument(title: "ScrubTest", kind: .recording, status: .ready)
        doc.tracks = [AudioTrack(source: .microphone, fileName: "audio.caf")]
        let playback = PlaybackController()
        await playback.load(document: doc, folder: folder)
        XCTAssertEqual(playback.duration, 3, accuracy: 0.01)

        playback.beginScrub(to: 0.5)
        XCTAssertTrue(playback.isScrubbing)
        XCTAssertEqual(playback.currentTime, 0.5, accuracy: 0.001)

        // Rapid scrub updates coalesce without crashing and clamp out-of-range / non-finite targets.
        playback.scrub(to: 1.2)
        playback.scrub(to: 2.1)
        XCTAssertEqual(playback.currentTime, 2.1, accuracy: 0.001)
        playback.scrub(to: .nan)
        XCTAssertEqual(playback.currentTime, 0)
        playback.scrub(to: 99)
        XCTAssertEqual(playback.currentTime, playback.duration, accuracy: 0.001)

        playback.endScrub(at: 1.5)
        XCTAssertEqual(playback.currentTime, 1.5, accuracy: 0.001)

        // Wait briefly for AVPlayer's exact seek completion handler to clear isScrubbing.
        for _ in 0..<40 where playback.isScrubbing {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertFalse(playback.isScrubbing)

        // Explicit non-finite seeks clamp cleanly.
        playback.seek(to: .nan)
        XCTAssertEqual(playback.currentTime, 0)
        playback.seek(to: .infinity)
        XCTAssertEqual(playback.currentTime, 0)
        playback.seek(to: -5)
        XCTAssertEqual(playback.currentTime, 0)

        playback.beginScrub(to: 1.0)
        XCTAssertTrue(playback.isScrubbing)
        playback.unload()
        XCTAssertFalse(playback.isScrubbing)
        XCTAssertEqual(playback.currentTime, 0)
        XCTAssertEqual(playback.duration, 0)
    }
}

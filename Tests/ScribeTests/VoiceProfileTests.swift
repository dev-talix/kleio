import FluidAudio
import Foundation
import XCTest
@testable import Scribe

final class VoiceProfileTests: XCTestCase {
    func testCloseCentroidUsesCappedRunningAverage() {
        let centroids: [[Float]] = [[0, 1], [1, 0]]

        let updated = VoiceProfileStore.updatedCentroids(
            centroids,
            sampleCount: 2,
            adding: [0.8, 0.2]
        )

        XCTAssertEqual(updated.count, 2)
        XCTAssertEqual(updated[0], [0, 1])
        let normalizedAdding = VoiceProfileStore.normalized([0.8, 0.2])
        let expected = VoiceProfileStore.normalized([(2 + normalizedAdding[0]) / 3, normalizedAdding[1] / 3])
        XCTAssertEqual(updated[1][0], expected[0], accuracy: 0.0001)
        XCTAssertEqual(updated[1][1], expected[1], accuracy: 0.0001)
    }

    func testCloseCentroidNormalizesUnscaledEmbeddingAndChecksDimensions() {
        let centroids: [[Float]] = [[1, 0]]
        let unscaled = VoiceProfileStore.updatedCentroids(centroids, sampleCount: 2, adding: [80, 20])
        let scaled = VoiceProfileStore.updatedCentroids(centroids, sampleCount: 2, adding: [0.8, 0.2])

        XCTAssertEqual(unscaled.count, 1)
        XCTAssertEqual(unscaled[0][0], scaled[0][0], accuracy: 0.0001)
        XCTAssertEqual(unscaled[0][1], scaled[0][1], accuracy: 0.0001)

        // Mismatched dimension must not merge with an existing centroid
        let mismatched = VoiceProfileStore.updatedCentroids([[1, 0]], sampleCount: 2, adding: [1, 0, 0])
        XCTAssertEqual(mismatched.count, 2)
        XCTAssertEqual(mismatched[0], [1, 0])
        XCTAssertEqual(mismatched[1], [1, 0, 0])
    }

    @MainActor
    func testCorruptVoiceProfilesFileIsNotOverwritten() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceProfileTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("voice-profiles.json")
        let corruptPayload = "{not valid json"
        try corruptPayload.write(to: fileURL, atomically: true, encoding: .utf8)

        let store = VoiceProfileStore(fileURL: fileURL)
        XCTAssertTrue(store.profiles.isEmpty)

        store.learn(name: "Alice", embedding: [1, 0, 0])
        store.delete(name: "Alice")

        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), corruptPayload)
    }

    func testFourthDistinctCentroidEvictsOldest() {
        let centroids: [[Float]] = [
            [1, 0, 0, 0],
            [0, 1, 0, 0],
            [0, 0, 1, 0],
        ]

        let updated = VoiceProfileStore.updatedCentroids(
            centroids,
            sampleCount: 3,
            adding: [0, 0, 0, 1]
        )

        XCTAssertEqual(updated, [
            [0, 1, 0, 0],
            [0, 0, 1, 0],
            [0, 0, 0, 1],
        ])
    }

    func testMatchTiersUseStrictThresholds() {
        XCTAssertEqual(VoiceProfileStore.matchTier(for: 0.3499), .apply)
        XCTAssertEqual(VoiceProfileStore.matchTier(for: 0.35), .suggest)
        XCTAssertEqual(VoiceProfileStore.matchTier(for: 0.4499), .suggest)
        XCTAssertEqual(VoiceProfileStore.matchTier(for: 0.45), .none)
    }

    func testRenameRekeysDocumentVoiceprint() {
        var document = ScribeDocument(
            title: "Interview",
            kind: .imported,
            status: .ready,
            speakerVoiceprints: ["Speaker 1": [1, 0]]
        )

        document.rekeySpeakerVoiceprint(from: "Speaker 1", to: "Sam")

        XCTAssertNil(document.speakerVoiceprints?["Speaker 1"])
        XCTAssertEqual(document.speakerVoiceprints?["Sam"], [1, 0])
    }

    func testDocumentDecodesWithoutSpeakerVoiceprints() throws {
        let document = try decodeDocument(extraFields: "")
        XCTAssertNil(document.speakerVoiceprints)
    }

    func testDocumentDecodesWithSpeakerVoiceprints() throws {
        let document = try decodeDocument(
            extraFields: #", "speakerVoiceprints": {"Speaker 1": [0.25, 0.75]}"#
        )
        XCTAssertEqual(document.speakerVoiceprints?["Speaker 1"], [0.25, 0.75])
    }

    func testFallbackCentroidAveragesEmbeddingsByDuration() throws {
        let segments = [
            TimedSpeakerSegment(
                speakerId: "S1",
                embedding: [1, 0],
                startTimeSeconds: 0,
                endTimeSeconds: 1,
                qualityScore: 1
            ),
            TimedSpeakerSegment(
                speakerId: "S1",
                embedding: [0, 1],
                startTimeSeconds: 1,
                endTimeSeconds: 4,
                qualityScore: 1
            ),
        ]

        let voiceprints = SpeakerDiarizer.durationWeightedVoiceprints(from: segments)

        let centroid = try XCTUnwrap(voiceprints["S1"])
        XCTAssertEqual(centroid[0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(centroid[1], 0.75, accuracy: 0.0001)
    }

    private func decodeDocument(extraFields: String) throws -> ScribeDocument {
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "title": "Compatibility",
          "createdAt": "2026-01-02T03:04:05Z",
          "kind": "imported",
          "status": "ready",
          "duration": 1,
          "tracks": [],
          "segments": []\(extraFields)
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ScribeDocument.self, from: Data(json.utf8))
    }
}

import FluidAudio
import Foundation
import XCTest
@testable import Scribe

final class VoiceProfileTests: XCTestCase {
    private func recording() -> ScribeDocument {
        var doc = ScribeDocument(title: "Weekly check-in", kind: .recording, status: .ready, segments: [
            TranscriptSegment(start: 0, end: 6, text: "Hello", source: .microphone),
            TranscriptSegment(start: 7, end: 14, text: "Good morning", source: .system, speaker: "Speaker 1"),
            TranscriptSegment(start: 15, end: 21, text: "Hi", source: .system, speaker: "Speaker 2")
        ], speakerVoiceprints: ["Speaker 1": [1, 0], "Speaker 2": [0, 1]])
        doc.normalizeSpeakerIdentities()
        doc.detectedSpeakers = doc.speakers
        doc.detectedSpeakerAssignments = doc.segments.map { SpeakerAssignment(segmentID: $0.id, speakerID: $0.speakerID!) }
        return doc
    }

    @MainActor
    func testOnlyExplicitlyChosenVoicesParticipateAndMatchingCanBePaused() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("voices.json")
        let legacy = VoiceProfile(name: "José", centroids: [[1, 0]], sampleCount: 1, updatedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([legacy]).write(to: file)
        let store = VoiceProfileStore(fileURL: file, defaults: defaults)
        XCTAssertFalse(store.hasRememberedVoices)
        XCTAssertNil(store.match(embedding: [1, 0]))
        XCTAssertTrue(store.learn(name: "José", embedding: [0, 1]))
        XCTAssertNil(store.match(embedding: [1, 0]))
        XCTAssertTrue(store.learn(name: "Jose", embedding: [1, 0]))
        XCTAssertEqual(store.match(embedding: [0, 1])?.name, "José")
        defaults.set(false, forKey: VoiceProfileStore.voiceRecognitionEnabledKey)
        XCTAssertTrue(recording().voiceMatches(using: store).isEmpty)
        XCTAssertFalse(store.learn(name: "Another", embedding: [1, 0]))
        defaults.set(true, forKey: VoiceProfileStore.voiceRecognitionEnabledKey)
        store.delete(name: "Jose")
        XCTAssertEqual(store.match(embedding: [0, 1])?.name, "José")
    }

    @MainActor
    func testRememberedVoiceAppliesOnReopenAndNeverOverwritesACorrection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("voices.json")
        let library = LibraryStore(baseURL: root.appendingPathComponent("library"))
        let doc = recording()
        XCTAssertTrue(library.add(doc))
        let person = try XCTUnwrap(doc.speakers?[1])
        XCTAssertNil(doc.voiceSample(for: doc.speakers![0]))
        let sample = try XCTUnwrap(doc.voiceSample(for: person))
        XCTAssertTrue(VoiceProfileStore(fileURL: file).learn(name: "Maya", embedding: sample))
        let store = VoiceProfileStore(fileURL: file)
        XCTAssertTrue(try DocumentEditing.normalizeSpeakerIdentitiesOnOpen(documentID: doc.id, library: library, voices: store))
        var saved = try XCTUnwrap(LibraryStore(baseURL: library.storageURL).document(id: doc.id))
        XCTAssertEqual(saved.segments.map(\.speaker), ["You", "Maya", "Speaker 2"])
        XCTAssertEqual(saved.speakers?[1].matchedVoiceLabel, "Speaker 1")
        XCTAssertEqual(saved.detectedSpeakers, doc.detectedSpeakers)
        XCTAssertTrue(saved.renameSpeaker(id: person.id, to: "Alex"))
        saved.recognizeVoices(using: store)
        XCTAssertEqual(saved.segments[1].speaker, "Alex")
        XCTAssertNil(saved.speakers?[1].matchedVoiceLabel)
        XCTAssertEqual(store.profiles.map(\.name), ["Maya"])
        store.delete(name: "Maya")
        XCTAssertNil(VoiceProfileStore(fileURL: file).match(embedding: sample))
    }

    @MainActor
    func testRemovingOrDismissingAMatchStopsPromptsJustForThatSpeaker() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceProfileStore(fileURL: root.appendingPathComponent("voices.json"))
        XCTAssertTrue(store.learn(name: "Maya", embedding: [1, 0]))
        var doc = recording()
        doc.recognizeVoices(using: store)
        let person = try XCTUnwrap(doc.speakers?[1])
        XCTAssertTrue(doc.renameSpeaker(id: person.id, to: "Speaker 1"))
        XCTAssertTrue(doc.voiceMatches(using: store).isEmpty)
        XCTAssertTrue(store.learn(name: "Sam", embedding: [0, 1]))
        let other = try XCTUnwrap(doc.speakers?[2])
        XCTAssertEqual(doc.voiceMatches(using: store)[other.id]?.tier, .suggest)
        let before = SpeakerEditingSnapshot(document: doc)
        XCTAssertTrue(doc.dismissVoiceSuggestion(for: other.id))
        XCTAssertTrue(doc.voiceMatches(using: store).isEmpty)
        XCTAssertTrue(doc.restoreSpeakerEdits(before))
        XCTAssertEqual(doc.voiceMatches(using: store)[other.id]?.name, "Sam")
        XCTAssertEqual(recording().voiceMatches(using: store).count, 2)
    }

    @MainActor
    func testAnUnusedCalendarNameDoesNotBlockAMatchOrCreateADuplicate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceProfileStore(fileURL: root.appendingPathComponent("voices.json"))
        XCTAssertTrue(store.learn(name: "Maya", embedding: [1, 0]))
        var doc = recording()
        doc.calendarEventID = "weekly"
        doc.knownSpeakers?.append("MAYA")
        doc.normalizeSpeakerIdentities()
        var confirmed = doc
        XCTAssertTrue(confirmed.renameSpeaker(id: try XCTUnwrap(doc.speakers?[1].id), to: "Maya"))
        XCTAssertEqual(confirmed.speakers?.count, 3)
        doc.recognizeVoices(using: store)
        XCTAssertEqual(doc.segments[1].speaker, "Maya")
        XCTAssertEqual(doc.speakers?.count, 3)
        var occupied = recording()
        occupied.calendarEventID = "weekly"
        occupied.speakers?[2].name = "Maya"
        occupied.normalizeSpeakerIdentities()
        XCTAssertTrue(occupied.voiceMatches(using: store).isEmpty)
    }

    @MainActor
    func testActingOnFirstCalendarMatchKeepsOtherSuggestions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceProfileStore(fileURL: root.appendingPathComponent("voices.json"))
        XCTAssertTrue(store.learn(name: "Maya", embedding: [1, 0, 0]))
        XCTAssertTrue(store.learn(name: "Sam", embedding: [0, 1, 0]))
        var doc = recording()
        doc.calendarEventID = "weekly"
        doc.speakerVoiceprints = ["Speaker 1": [0.6, 0, 0.8], "Speaker 2": [0, 0.6, 0.8]]
        doc.knownSpeakers?.append(contentsOf: ["Maya", "Sam"])
        doc.normalizeSpeakerIdentities()
        let first = try XCTUnwrap(doc.speakers?[1].id)
        let second = try XCTUnwrap(doc.speakers?[2].id)
        XCTAssertEqual(doc.voiceMatches(using: store).count, 2)
        var dismissed = doc
        XCTAssertTrue(dismissed.dismissVoiceSuggestion(for: first))
        XCTAssertEqual(dismissed.voiceMatches(using: store)[second]?.name, "Sam")
        XCTAssertTrue(doc.renameSpeaker(id: first, to: "Maya"))
        XCTAssertEqual(doc.voiceMatches(using: store)[second]?.name, "Sam")
        XCTAssertTrue(doc.renameSpeaker(id: second, to: "Sam"))
        XCTAssertEqual(doc.speakers?.map(\.name), ["You", "Maya", "Sam"])
    }

    @MainActor
    func testRemovingALegacyMatchKeepsTheSampleAvailable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceProfileStore(fileURL: root.appendingPathComponent("voices.json"))
        XCTAssertTrue(store.learn(name: "Maya", embedding: [1, 0]))
        var doc = recording()
        doc.detectedSpeakers = nil
        doc.detectedSpeakerAssignments = nil
        doc.recognizeVoices(using: store)
        let person = try XCTUnwrap(doc.speakers?[1])
        XCTAssertEqual(person.name, "Maya")
        XCTAssertTrue(doc.renameSpeaker(id: person.id, to: "Speaker 1"))
        XCTAssertEqual(doc.detectedSpeakers?[1].name, "Speaker 1")
        XCTAssertEqual(doc.voiceSample(for: try XCTUnwrap(doc.speakers?[1])), [1, 0])
    }

    @MainActor
    func testWeakAndCompetingMatchesOnlySuggest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceProfileStore(fileURL: root.appendingPathComponent("voices.json"))
        XCTAssertTrue(store.learn(name: "Maya", embedding: [1, 0]))
        XCTAssertEqual(store.match(embedding: [0.6, 0.8])?.tier, .suggest)
        XCTAssertNil(store.match(embedding: [0, 1]))
        XCTAssertNil(store.match(embedding: [1, 0, 0]))
        var doc = recording()
        doc.speakerVoiceprints?["Speaker 2"] = [1, 0]
        XCTAssertEqual(doc.voiceMatches(using: store).values.map(\.tier), [.suggest, .suggest])
        XCTAssertTrue(store.learn(name: "Morgan", embedding: [0.99, 0.01]))
        XCTAssertEqual(store.match(embedding: [1, 0])?.tier, .suggest)
        doc.recognizeVoices(using: store)
        XCTAssertEqual(doc.segments[1].speaker, "Speaker 1")
    }

    func testMixedShortAndNamedTracksNeverProvideTrainingSamples() throws {
        var doc = recording()
        let first = try XCTUnwrap(doc.speakers?[1])
        let second = try XCTUnwrap(doc.speakers?[2])
        doc.tracks = [AudioTrack(source: .system, fileName: "audio.caf", speakerName: "Taylor")]
        XCTAssertNil(doc.voiceSample(for: first))
        doc.tracks = []
        doc.segments[1].end = 8
        XCTAssertNil(doc.voiceSample(for: first))
        doc.segments[1].end = 14
        XCTAssertTrue(doc.mergeSpeaker(id: second.id, into: first.id))
        XCTAssertNil(doc.voiceSample(for: first))
    }

    @MainActor
    func testEnrollmentFailureCannotCreateAPhantomMatch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root)
        let store = VoiceProfileStore(fileURL: root.appendingPathComponent("voices.json"))
        XCTAssertFalse(store.learn(name: "Maya", embedding: [1, 0]))
        XCTAssertNotNil(store.lastError)
        XCTAssertTrue(store.profiles.isEmpty)
    }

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

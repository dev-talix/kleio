import Foundation
import WhisperKit
import XCTest
@testable import Scribe

final class ScribeTests: XCTestCase {
    func testLibraryFiltersAndSearchIncludeOlderNamesAndNotes() {
        var doc = ScribeDocument(title: "Check-in", kind: .recording, status: .ready,
                                 tracks: [AudioTrack(source: .microphone, fileName: "memo.wav")],
                                 segments: [TranscriptSegment(start: 0, end: 4, text: "Budget", source: .microphone, speaker: "Ada")])
        doc.notes = [MeetingNote(time: 1, text: "Review on Friday")]
        doc.speakers = [DocumentSpeaker(name: "José")]
        for term in ["check", "jose", "FRIDAY", "ada", "budget", ""] {
            XCTAssertTrue(doc.matchesLibrarySearch(term), term)
        }
        XCTAssertFalse(doc.matchesLibrarySearch("other recording"))
        XCTAssertEqual(RecordingFilter.allCases.filter { $0.includes(doc) }, [.all, .memos])
        doc.tracks.append(AudioTrack(source: .system, fileName: "call.wav"))
        XCTAssertEqual(RecordingFilter.allCases.filter { $0.includes(doc) }, [.all, .meetings])
        doc.kind = .imported
        XCTAssertEqual(RecordingFilter.allCases.filter { $0.includes(doc) }, [.all, .imports])
    }

    func testExistingDocumentWithoutNewAutomationFieldsStillDecodes() throws {
        let id = UUID()
        let segmentID = UUID()
        let json = """
        {
          "id": "\(id.uuidString)",
          "title": "Older transcript",
          "createdAt": "2026-01-02T03:04:05Z",
          "kind": "imported",
          "status": "ready",
          "duration": 12.5,
          "tracks": [{"source":"imported","fileName":"audio.wav"}],
          "segments": [{"id":"\(segmentID.uuidString)","start":0,"end":2,"text":"Hello","source":"imported"}]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(ScribeDocument.self, from: Data(json.utf8))

        XCTAssertEqual(document.title, "Older transcript")
        XCTAssertNil(document.knownSpeakers)
        XCTAssertNil(document.segments[0].speaker)
        XCTAssertNil(document.tracks[0].speakerName)
    }

    func testSpeakerNamesFlowIntoExports() {
        let segments = [
            TranscriptSegment(start: 0, end: 1, text: "Welcome", source: .imported, speaker: "Host"),
            TranscriptSegment(start: 1, end: 2, text: "Thanks", source: .imported, speaker: "Guest"),
        ]
        let document = ScribeDocument(
            title: "Interview",
            kind: .imported,
            status: .ready,
            segments: segments
        )

        let text = Exporter.render(document, as: .txt)
        let subtitles = Exporter.render(document, as: .srt)
        XCTAssertTrue(text.contains("Host: Welcome"))
        XCTAssertTrue(text.contains("Guest: Thanks"))
        XCTAssertTrue(subtitles.contains("Host: Welcome"))
    }

    func testDiarizationUsesFirstAppearanceLabelsAndGreatestOverlap() {
        let segments = [
            TranscriptSegment(start: 0.1, end: 1.0, text: "First"),
            TranscriptSegment(start: 2.2, end: 3.0, text: "Second"),
        ]
        let intervals = [
            SpeakerInterval(speakerID: "internal-b", start: 0, end: 1.5),
            SpeakerInterval(speakerID: "internal-a", start: 2, end: 4),
        ]

        let assigned = SpeakerDiarizer.assignSpeakers(to: segments, using: intervals)
        XCTAssertEqual(assigned.map(\.speaker), ["Speaker 1", "Speaker 2"])
    }

    @MainActor
    func testCleanupRulesRespectWholeWordsAndLiteralReplacementTemplates() {
        let store = ReplacementStore()
        store.caseSensitive = false
        store.wholeWords = true
        store.removeFillerWords = true
        store.rules = [TextReplacement(original: "Mac whisper", replacement: "MacWhisper $1")]

        let result = store.apply(to: "Um, mac whisper and mac whisperer")
        XCTAssertEqual(result, "MacWhisper $1 and mac whisperer")
    }

    @MainActor
    func testReplacementStoreBatchApplyReusesCompiledRulesAndHandlesWordAlignment() {
        let keys = ["textReplacementRules", "replacementCaseSensitive", "replacementWholeWords", "removeFillerWords"]
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        defer {
            for (key, value) in saved {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }

        let store = ReplacementStore()
        store.caseSensitive = false
        store.wholeWords = true
        store.removeFillerWords = true
        store.rules = (0..<50).map { i in
            TextReplacement(original: "term\(i)", replacement: "Term\(i)")
        } + [TextReplacement(original: "kleo", replacement: "Kleio")]

        let unchangedWords = [
            TranscriptWord(start: 0, end: 0.4, text: "Hello"),
            TranscriptWord(start: 0.4, end: 0.8, text: " world."),
        ]
        let alignedTrimWords = [
            TranscriptWord(start: 1, end: 1.4, text: "Hello"),
            TranscriptWord(start: 1.4, end: 1.8, text: " there."),
        ]
        let replacedWords = [
            TranscriptWord(start: 2, end: 2.3, text: "Um,"),
            TranscriptWord(start: 2.3, end: 2.8, text: " kleo"),
            TranscriptWord(start: 2.8, end: 3.1, text: " works."),
        ]

        var batch: [TranscriptSegment] = [
            TranscriptSegment(start: 0, end: 0.8, text: "Hello world.", words: unchangedWords),
            TranscriptSegment(start: 1, end: 1.8, text: "  Hello there.  ", words: alignedTrimWords),
            TranscriptSegment(start: 2, end: 3.1, text: "Um, kleo works.", words: replacedWords),
        ]
        batch.append(contentsOf: (0..<800).map { index in
            TranscriptSegment(start: Double(index + 10), end: Double(index + 11), text: "Uh, term\(index % 50) in kleo")
        })

        let cleaned = store.apply(to: batch)
        XCTAssertEqual(cleaned[0].text, "Hello world.")
        XCTAssertEqual(cleaned[0].words, unchangedWords)
        XCTAssertEqual(cleaned[1].text, "Hello there.")
        XCTAssertEqual(cleaned[1].words, alignedTrimWords)
        XCTAssertEqual(cleaned[2].text, "Kleio works.")
        XCTAssertNil(cleaned[2].words)
        XCTAssertEqual(cleaned[3].text, "Term0 in Kleio")
        XCTAssertEqual(cleaned[802].text, "Term49 in Kleio")

        // Changing store options must invalidate cached compiled rules.
        store.caseSensitive = true
        XCTAssertEqual(store.apply(to: "KLEO and kleo"), "KLEO and Kleio")
        store.wholeWords = false
        XCTAssertEqual(store.apply(to: "kleoscope"), "Kleioscope")
    }

    func testTranscriberZeroDurationHelperAndSegmentsBehavior() {
        let decoded = TranscriptionResult(text: "Hello.", segments: [
            TranscriptionSegment(start: 0.5, end: 1.5, text: "Hello."),
        ], language: "en", timings: TranscriptionTimings())

        XCTAssertNil(Transcriber.boundedDuration(0))
        XCTAssertNil(Transcriber.boundedDuration(-2))
        XCTAssertNil(Transcriber.boundedDuration(.nan))
        XCTAssertNil(Transcriber.boundedDuration(.infinity))
        XCTAssertEqual(Transcriber.boundedDuration(12.5), 12.5)

        XCTAssertTrue(Transcriber.segments(from: [decoded], source: .imported, duration: 0).isEmpty)
        let preserved = Transcriber.segments(
            from: [decoded],
            source: .imported,
            duration: Transcriber.boundedDuration(0)
        )
        XCTAssertEqual(preserved.map(\.text), ["Hello."])
        XCTAssertEqual(preserved.map(\.start), [0.5])
        XCTAssertEqual(preserved.map(\.end), [1.5])
    }

    func testWhisperDownloadsPrepareTheCorrespondingTokenizer() {
        for model in ModelManager.catalog where model.engine == .whisper {
            XCTAssertNotNil(ModelManager.tokenizerVariant(for: model.variant), model.variant)
        }
        XCTAssertEqual(ModelManager.tokenizerVariant(for: "openai_whisper-small.en_217MB"), .smallEn)
        XCTAssertEqual(ModelManager.tokenizerVariant(for: "openai_whisper-small_216MB"), .small)
        XCTAssertEqual(ModelManager.tokenizerVariant(for: "distil-whisper_distil-large-v3_594MB"), .largev3)
        XCTAssertNil(ModelManager.tokenizerVariant(for: "parakeet-tdt-0.6b-v3"))
    }

    func testWhisperRequiresTheMatchingTokenizerOrOneBundledWithTheModel() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = base.appendingPathComponent("model")
        let hub = base.appendingPathComponent("models/openai/whisper-small.en")
        let variant = "openai_whisper-small.en_217MB"
        try FileManager.default.createDirectory(at: hub, withIntermediateDirectories: true)
        try Data([1]).write(to: hub.appendingPathComponent("tokenizer.json"))
        XCTAssertFalse(ModelManager.hasTokenizer(for: variant, folder: model, base: base))
        try Data([1]).write(to: hub.appendingPathComponent("tokenizer_config.json"))
        XCTAssertTrue(ModelManager.hasTokenizer(for: variant, folder: model, base: base))
        XCTAssertFalse(ModelManager.hasTokenizer(for: "openai_whisper-small", folder: model, base: base))
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data([1]).write(to: model.appendingPathComponent("tokenizer.json"))
        try Data([1]).write(to: model.appendingPathComponent("config.json"))
        XCTAssertTrue(ModelManager.hasTokenizer(for: "openai_whisper-small", folder: model, base: base))
    }

    func testModelManagerRejectsPartialWhisperDownloadsUntilAllComponentsExist() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        XCTAssertFalse(ModelManager.isWhisperModelComplete(at: root))

        try Data("{}".utf8).write(to: root.appendingPathComponent("config.json"))
        XCTAssertFalse(ModelManager.isWhisperModelComplete(at: root))

        let components = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"]
        for component in components {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(component), withIntermediateDirectories: true)
        }
        XCTAssertFalse(ModelManager.isWhisperModelComplete(at: root))
        for component in components {
            let directory = root.appendingPathComponent(component)
            try Data([1]).write(to: directory.appendingPathComponent("coremldata.bin"))
        }
        XCTAssertFalse(ModelManager.isWhisperModelComplete(at: root))
        for component in components {
            let directory = root.appendingPathComponent(component)
            try Data([1]).write(to: directory.appendingPathComponent("model.mil"))
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("weights"), withIntermediateDirectories: true)
            try Data([1]).write(to: directory.appendingPathComponent("weights/weight.bin"))
        }
        XCTAssertTrue(ModelManager.isWhisperModelComplete(at: root))
        let parent = root.deletingLastPathComponent()
        XCTAssertEqual(ModelManager.cachedWhisperFolder(for: root.lastPathComponent, in: parent), root)
        XCTAssertNil(ModelManager.cachedWhisperFolder(for: "../" + root.lastPathComponent, in: root))
    }

    @MainActor
    func testFailedDownloadShowsItsErrorUntilRetryAndRejectsMissingFiles() async {
        let manager = ModelManager()
        let variant = UUID().uuidString
        let error = URLError(.notConnectedToInternet)
        await manager.runDownload(variant) { _ in throw error }
        XCTAssertEqual(manager.downloadErrors[variant], error.localizedDescription)
        XCTAssertNil(manager.downloadProgress[variant])
        await manager.runDownload(variant) { _ in
            XCTAssertNil(manager.downloadErrors[variant])
            XCTAssertEqual(manager.downloadProgress[variant], 0)
        }
        XCTAssertTrue(manager.downloadErrors[variant]?.contains("missing") == true)
        XCTAssertFalse(manager.isDownloaded(variant))
    }

    func testRecentRecordingPreviewExplainsWhatHappenedWithoutATranscript() {
        var doc = ScribeDocument(title: "Memo", kind: .recording, status: .ready)
        XCTAssertEqual(doc.recordingPreview, "No speech detected")
        doc.status = .failed
        XCTAssertTrue(doc.recordingPreview.contains("try again"))
        doc.status = .recovered
        XCTAssertTrue(doc.recordingPreview.contains("saved audio"))
        doc.status = .ready
        doc.segments = [TranscriptSegment(start: 0, end: 4, text: "Hello")]
        XCTAssertEqual(doc.recordingPreview, "Hello")
    }

    @MainActor
    func testModelManagerIgnoresLateProgressCallbacksAfterDownloadCompletion() async throws {
        let manager = ModelManager()
        let variant = "test-whisper-model"
        var capturedReport: (@Sendable (Double) -> Void)?

        await manager.runDownload(variant) { reportProgress in
            capturedReport = reportProgress
            reportProgress(0.5)
        }
        // Fire a trailing callback after download completion, plus yield so any
        // queued MainActor tasks run.
        capturedReport?(0.99)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertNil(manager.downloadProgress[variant])
    }
}

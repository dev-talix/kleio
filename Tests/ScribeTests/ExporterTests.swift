import Foundation
import XCTest
@testable import Scribe

final class ExporterTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ExporterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testAutomaticExportPreservesUserSidecarAndOccupiedFallback() throws {
        let doc = document(text: "New transcript")
        let original = directory.appendingPathComponent("Meeting.txt")
        let fallback = directory.appendingPathComponent("Meeting-\(doc.id.uuidString).txt")
        try Data("User sidecar".utf8).write(to: original)
        try Data("Older export".utf8).write(to: fallback)

        try Exporter.exportAutomaticallyIfNeeded(doc)

        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "User sidecar")
        XCTAssertEqual(try String(contentsOf: fallback, encoding: .utf8), "Older export")
        XCTAssertEqual(try exportedContents().sorted(), ["User sidecar", "Older export", Exporter.render(doc, as: .txt)].sorted())
    }

    func testDocumentsWithTheSameTitleBothKeepTheirExports() throws {
        let first = document(text: "First recording")
        let second = document(text: "Second recording")

        try Exporter.exportAutomaticallyIfNeeded(first)
        try Exporter.exportAutomaticallyIfNeeded(second)

        XCTAssertEqual(try exportedContents().sorted(), [Exporter.render(first, as: .txt), Exporter.render(second, as: .txt)].sorted())
    }

    func testRepeatedExportsKeepEarlierDocumentVersions() throws {
        var doc = document(text: "Original transcript")
        let original = Exporter.render(doc, as: .txt)
        try Exporter.exportAutomaticallyIfNeeded(doc)
        doc.segments[0].text = "Revised transcript"
        try Exporter.exportAutomaticallyIfNeeded(doc)
        doc.segments[0].text = "Final transcript"
        try Exporter.exportAutomaticallyIfNeeded(doc)

        XCTAssertEqual(try exportedContents().sorted(), [original, "[0:00] Revised transcript", "[0:00] Final transcript"].sorted())
    }

    func testConcurrentExportsNeverOverwriteAnotherWriter() throws {
        let documents = (0..<8).map { document(text: "Recording \($0)") }
        let lock = NSLock()
        var failures: [Error] = []
        DispatchQueue.concurrentPerform(iterations: documents.count) { index in
            do {
                try Exporter.exportAutomaticallyIfNeeded(documents[index])
            } catch {
                lock.lock()
                failures.append(error)
                lock.unlock()
            }
        }

        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertEqual(try exportedContents().sorted(), documents.map { Exporter.render($0, as: .txt) }.sorted())
    }

    func testExistingSymlinkAndItsTargetRemainUntouched() throws {
        let target = directory.appendingPathComponent("UserNotes.txt")
        let sidecar = directory.appendingPathComponent("Meeting.txt")
        try Data("User notes".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: target)
        let doc = document(text: "Transcript")

        try Exporter.exportAutomaticallyIfNeeded(doc)

        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "User notes")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sidecar.path), target.path)
        XCTAssertEqual(try exportedContents().filter { $0 == Exporter.render(doc, as: .txt) }.count, 1)
    }

    func testAllFormatsExportOnceDespiteDuplicateConfiguration() throws {
        var doc = document(text: "Transcript")
        doc.automaticExportFormats = ExportFormat.allCases.map(\.rawValue) + ["txt", "unknown"]

        try Exporter.exportAutomaticallyIfNeeded(doc)

        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, ExportFormat.allCases.count)
        for format in ExportFormat.allCases {
            let url = directory.appendingPathComponent("Meeting.\(format.rawValue)")
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), Exporter.render(doc, as: format))
        }
    }

    func testDirectoryFailureThrowsWithoutTouchingExistingFile() throws {
        let blocked = directory.appendingPathComponent("blocked")
        try Data("Keep this file".utf8).write(to: blocked)
        var doc = document(text: "Transcript")
        doc.automaticExportDirectory = blocked.path

        XCTAssertThrowsError(try Exporter.exportAutomaticallyIfNeeded(doc))
        XCTAssertEqual(try String(contentsOf: blocked, encoding: .utf8), "Keep this file")
    }

    func testMissingExportConfigurationDoesNotCreateDirectory() throws {
        let missing = directory.appendingPathComponent("unused")
        var doc = document(text: "Transcript")
        doc.automaticExportDirectory = missing.path
        doc.automaticExportFormats = []

        try Exporter.exportAutomaticallyIfNeeded(doc)

        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testJSONExportRedactsInternalAndSensitiveFields() throws {
        let speakerID = UUID()
        var doc = ScribeDocument(
            title: "Board Sync",
            kind: .recording,
            status: .ready,
            duration: 90,
            segments: [
                TranscriptSegment(
                    start: 1,
                    end: 4,
                    text: "Redacted text",
                    source: .system,
                    speaker: "Raw Label",
                    speakerID: speakerID
                ),
            ],
            language: "en",
            modelUsed: "whisper-small",
            summary: "Key takeaways",
            summaryIsStale: false,
            originalFilePath: "/Users/alice/Private/recording.m4a",
            speakerVoiceprints: ["Alice": [0.1, 0.2, 0.3]],
            automaticExportDirectory: "/Users/alice/Exports",
            automaticExportFormats: ["json"],
            calendarEventID: "cal-event-secret-123",
            notes: [MeetingNote(time: 2, text: "Follow up")],
            speakers: [DocumentSpeaker(id: speakerID, name: "Alice")],
            detectedSpeakers: [DocumentSpeaker(name: "Speaker 1")],
            rawSegments: [TranscriptSegment(start: 1, end: 4, text: "UNREDACTED RAW SECRET")]
        )
        doc.calendarEventTitle = "Private Calendar Title"

        let rendered = Exporter.render(doc, as: .json)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: Any])

        XCTAssertNil(object["rawSegments"])
        XCTAssertNil(object["detectedSpeakers"])
        XCTAssertNil(object["speakerVoiceprints"])
        XCTAssertNil(object["calendarEventID"])
        XCTAssertNil(object["originalFilePath"])
        XCTAssertNil(object["automaticExportDirectory"])
        XCTAssertFalse(rendered.contains("UNREDACTED RAW SECRET"))
        XCTAssertFalse(rendered.contains("cal-event-secret-123"))
        XCTAssertFalse(rendered.contains("/Users/alice/Private"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exported = try decoder.decode(ExportedDocument.self, from: Data(rendered.utf8))
        XCTAssertEqual(exported.title, "Board Sync")
        XCTAssertEqual(exported.duration, 90)
        XCTAssertEqual(exported.language, "en")
        XCTAssertEqual(exported.modelUsed, "whisper-small")
        XCTAssertEqual(exported.summary, "Key takeaways")
        XCTAssertEqual(exported.summaryIsStale, false)
        XCTAssertEqual(exported.notes?.count, 1)
        XCTAssertEqual(exported.segments.count, 1)
        XCTAssertEqual(exported.segments[0].speaker, "Alice")
        XCTAssertEqual(exported.segments[0].text, "Redacted text")
        XCTAssertEqual(exported.segments[0].source, .system)
    }

    func testCSVExportNeutralizesFormulaInjection() {
        let crSpeakerID = UUID()
        let doc = ScribeDocument(
            title: "Formulas",
            kind: .imported,
            status: .ready,
            segments: [
                TranscriptSegment(start: 0, end: 1, text: "=CMD|' /C calc'!A0", speaker: "+Alice"),
                TranscriptSegment(start: 1, end: 2, text: "-1+1", speaker: "@Bob"),
                TranscriptSegment(start: 2, end: 3, text: "\t=HYPERLINK(\"http://evil\")", speakerID: crSpeakerID),
                TranscriptSegment(start: 3, end: 4, text: "\r=1+1", speaker: "Normal"),
                TranscriptSegment(start: 4, end: 5, text: "  =SUM(A1:A2)", speaker: "Normal"),
            ],
            speakers: [DocumentSpeaker(id: crSpeakerID, name: "\rEve")]
        )

        let csv = Exporter.render(doc, as: .csv)
        XCTAssertTrue(csv.contains("\"'=CMD|' /C calc'!A0\""))
        XCTAssertTrue(csv.contains("\"'+Alice\""))
        XCTAssertTrue(csv.contains("\"'-1+1\""))
        XCTAssertTrue(csv.contains("\"'@Bob\""))
        XCTAssertTrue(csv.contains("\"'\t=HYPERLINK(\"\"http://evil\"\")\""))
        XCTAssertTrue(csv.contains("\"'\rEve\""))
        XCTAssertTrue(csv.contains("\"'\r=1+1\""))
        XCTAssertTrue(csv.contains("\"'  =SUM(A1:A2)\""))
        XCTAssertTrue(csv.contains("\"Normal\""))
    }

    func testHTMLOmitsEmptyOrWhitespaceSummary() {
        var doc = document(text: "Hello")
        doc.summary = "   \n\t  "
        XCTAssertFalse(Exporter.render(doc, as: .html).contains("<h2>Summary"))

        doc.summary = ""
        XCTAssertFalse(Exporter.render(doc, as: .html).contains("<h2>Summary"))

        doc.summary = "Real summary"
        XCTAssertTrue(Exporter.render(doc, as: .html).contains("<h2>Summary</h2>"))
    }

    func testSRTAndVTTCollapseBlankLinesAndEscapeCueArrows() {
        let doc = ScribeDocument(
            title: "Subtitles",
            kind: .imported,
            status: .ready,
            segments: [
                TranscriptSegment(start: 0, end: 5, text: "Line 1\n\n   \n00:00:01 --> 00:00:02\r\n\r\nLine 3"),
            ]
        )

        let srt = Exporter.render(doc, as: .srt)
        let vtt = Exporter.render(doc, as: .vtt)

        XCTAssertTrue(srt.contains("Line 1\n00:00:01 --&gt; 00:00:02\nLine 3\n"))
        XCTAssertTrue(vtt.contains("Line 1\n00:00:01 --&gt; 00:00:02\nLine 3\n"))
        // Only the single cue timing line should contain "-->"
        XCTAssertEqual(srt.components(separatedBy: "-->").count, 2)
        XCTAssertEqual(vtt.components(separatedBy: "-->").count, 2)
    }

    func testSanitizedFileNameStripsControlCharsLeadingDotsAndClampsUTF8Length() {
        XCTAssertEqual(Exporter.sanitizedFileName("hello\0\n\rworld"), "helloworld")
        XCTAssertEqual(Exporter.sanitizedFileName(".env"), "env")
        XCTAssertEqual(Exporter.sanitizedFileName("...hidden"), "hidden")
        XCTAssertEqual(Exporter.sanitizedFileName("  . .secret  "), "secret")
        XCTAssertEqual(Exporter.sanitizedFileName("..."), "")

        let longASCII = String(repeating: "a", count: 300)
        let clampedASCII = Exporter.sanitizedFileName(longASCII)
        XCTAssertLessThan(clampedASCII.utf8.count, 200)
        XCTAssertGreaterThan(clampedASCII.utf8.count, 190)

        let longEmoji = String(repeating: "🎙️", count: 80)
        let clampedEmoji = Exporter.sanitizedFileName(longEmoji)
        XCTAssertLessThan(clampedEmoji.utf8.count, 200)
        XCTAssertFalse(clampedEmoji.isEmpty)
    }

    private func document(text: String) -> ScribeDocument {
        ScribeDocument(title: "Meeting", kind: .imported, status: .ready,
                       segments: [TranscriptSegment(start: 0, end: 1, text: text)],
                       automaticExportDirectory: directory.path, automaticExportFormats: ["txt"])
    }

    private func exportedContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .map { try String(contentsOf: $0, encoding: .utf8) }
    }
}

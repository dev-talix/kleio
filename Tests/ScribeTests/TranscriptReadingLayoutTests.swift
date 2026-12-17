import AppKit
import XCTest
@testable import Scribe

final class TranscriptReadingLayoutTests: XCTestCase {
    func testSameDisplayNameDoesNotCombineDifferentIdentitiesOrAudioSources() {
        let sharedID = UUID()
        let first = TranscriptSegment(start: 0, end: 1, text: "Hello.", source: .system, speaker: "Jordan", speakerID: sharedID)
        let differentIdentity = TranscriptSegment(start: 1, end: 2, text: "Hi.", source: .system, speaker: "Jordan", speakerID: UUID())
        let microphone = TranscriptSegment(start: 2, end: 3, text: "Morning.", source: .microphone, speaker: "Jordan", speakerID: sharedID)
        let remote = TranscriptSegment(start: 3, end: 4, text: "Ready?", source: .system, speaker: "Jordan", speakerID: sharedID)

        XCTAssertEqual(
            transcriptSpeakerGroupStarts(in: [.segment(first), .segment(differentIdentity), .segment(microphone), .segment(remote)]),
            [first.id, differentIdentity.id, microphone.id, remote.id]
        )
    }

    func testNoteStartsANewReadingGroupAndLegacyNamesRemainReadable() {
        let first = TranscriptSegment(start: 0, end: 1, text: "First.", source: .system, speaker: "Speaker 1")
        let continued = TranscriptSegment(start: 1, end: 2, text: "Continued.", source: .system, speaker: "Speaker 1")
        let note = MeetingNote(time: 3, text: "Follow up on this point.")
        let afterNote = TranscriptSegment(start: 4, end: 5, text: "After the note.", source: .system, speaker: "Speaker 1")
        let other = TranscriptSegment(start: 5, end: 6, text: "Reply.", source: .system, speaker: "Speaker 2")

        XCTAssertEqual(
            transcriptSpeakerGroupStarts(in: [.segment(first), .segment(continued), .note(note), .segment(afterNote), .segment(other)]),
            [first.id, afterNote.id, other.id]
        )
    }

    func testConsecutiveTurnsShareOneHeadingWithoutChangingTranscriptContent() {
        let speaker = UUID()
        let first = TranscriptSegment(start: 0, end: 2, text: "First sentence.", source: .system, speaker: "Jordan", speakerID: speaker)
        let second = TranscriptSegment(start: 2, end: 4, text: "Second sentence.", source: .system, speaker: "Jordan", speakerID: speaker)
        let other = TranscriptSegment(start: 5, end: 6, text: "Yes.", source: .microphone, speaker: "Me", speakerID: UUID())
        let rows: [TranscriptTimelineRow] = [.segment(first), .segment(second), .segment(other)]

        XCTAssertEqual(transcriptSpeakerGroupStarts(in: rows), [first.id, other.id])
        XCTAssertEqual(rows, [.segment(first), .segment(second), .segment(other)])
    }

    func testTranscriptSearchFiltersBothSegmentsAndNotes() {
        let segment1 = TranscriptSegment(start: 0, end: 2, text: "We should ship the release.", source: .system, speaker: "Jordan")
        let segment2 = TranscriptSegment(start: 4, end: 6, text: "Sounds good to me.", source: .microphone, speaker: "Me")
        let note1 = MeetingNote(time: 3, text: "Check release_notes %@ formatting")
        let note2 = MeetingNote(time: 7, text: "Unrelated reminder")

        let unfiltered = filteredTranscriptTimelineRows(segments: [segment1, segment2], notes: [note1, note2], search: "")
        XCTAssertEqual(unfiltered, [.segment(segment1), .note(note1), .segment(segment2), .note(note2)])

        let matchingBoth = filteredTranscriptTimelineRows(segments: [segment1, segment2], notes: [note1, note2], search: "RELEASE")
        XCTAssertEqual(matchingBoth, [.segment(segment1), .note(note1)])

        let matchingNoteOnly = filteredTranscriptTimelineRows(segments: [segment1, segment2], notes: [note1, note2], search: "reminder")
        XCTAssertEqual(matchingNoteOnly, [.note(note2)])

        let noMatches = filteredTranscriptTimelineRows(segments: [segment1, segment2], notes: [note1, note2], search: "nonexistent")
        XCTAssertTrue(noMatches.isEmpty)
    }

    func testHighlightedTranscriptTextMarksCaseInsensitiveMatchesPreservingVerbatimText() {
        let source = "Check foo_bar and %@ plus FOO_BAR."
        let highlighted = highlightedTranscriptText(source, query: "foo_bar")
        XCTAssertEqual(String(highlighted.characters), source)

        let highlightedRuns = highlighted.runs.filter { $0.backgroundColor != nil }
        XCTAssertEqual(highlightedRuns.count, 2)
        XCTAssertEqual(highlightedRuns.map { String(highlighted[$0.range].characters) }, ["foo_bar", "FOO_BAR"])
    }

    func testThemeRecognizesHighContrastDarkAppearance() throws {
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let highContrastDark = try XCTUnwrap(NSAppearance(named: .accessibilityHighContrastDarkAqua))
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        let highContrastLight = try XCTUnwrap(NSAppearance(named: .accessibilityHighContrastAqua))

        XCTAssertTrue(Theme.isDark(dark))
        XCTAssertTrue(Theme.isDark(highContrastDark))
        XCTAssertFalse(Theme.isDark(light))
        XCTAssertFalse(Theme.isDark(highContrastLight))
    }
}

extension TranscriptReadingLayoutTests {
    func testTimelineSeparatesPeopleWithTheSameNameAndKeepsOverlappingTurns() {
        let a = DocumentSpeaker(name: "Alex"), b = DocumentSpeaker(name: "Alex")
        let doc = ScribeDocument(title: "Call", kind: .recording, status: .ready, segments: [
            .init(start: 9, end: 20, text: "End", speakerID: a.id),
            .init(start: 1, end: 4, text: "Reply", speakerID: b.id),
            .init(start: -1, end: 2, text: "Start", speakerID: a.id),
            .init(start: 1, end: 3, text: "Overlap", speakerID: a.id),
            .init(start: 5, end: 4, text: "Invalid", speakerID: b.id),
            .init(start: 18, end: 20, text: "Outside", speakerID: b.id)
        ], speakers: [b, a, .init(name: "Invited")])
        XCTAssertEqual(SpeakerLane.lanes(in: doc, duration: 10), [
            SpeakerLane(person: a, intervals: [0..<3, 9..<10]),
            SpeakerLane(person: b, intervals: [1..<4])
        ])
        XCTAssertTrue(SpeakerLane.lanes(in: doc, duration: 0).isEmpty)
    }
}

import Foundation
import XCTest
@testable import Scribe

final class DocumentEditingTests: XCTestCase {
    @MainActor
    func testUncommittedEditsSurviveFailedSaveAndFlushOnQuit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(baseURL: root)
        var document = textDocument("Friday")
        let note = MeetingNote(time: 0, text: "Review")
        document.notes = [note]
        XCTAssertTrue(library.add(document))
        let line = DocumentDrafts.Key(documentID: document.id, field: .segment(document.segments[0].id))
        let title = DocumentDrafts.Key(documentID: document.id, field: .title)
        let memo = DocumentDrafts.Key(documentID: document.id, field: .note(note.id))
        let drafts = library.drafts
        drafts.text[line] = "Monday"
        let backup = try blockManifest(for: document.id, in: library, suffix: "draft")
        XCTAssertFalse(drafts.save(line, in: library))
        XCTAssertFalse(drafts.saveAll(in: library))
        XCTAssertFalse(library.delete(document))
        XCTAssertEqual(drafts.text[line], "Monday")
        XCTAssertTrue(drafts.failed.contains(line))
        XCTAssertEqual(library.document(id: document.id)?.segments[0].text, "Friday")
        try unblockManifest(for: document.id, in: library, backup: backup)
        drafts.text[title] = "  Planning  "
        drafts.text[memo] = "Review the design"
        XCTAssertTrue(drafts.saveAll(in: library))
        XCTAssertTrue(drafts.text.isEmpty)
        XCTAssertTrue(drafts.failed.isEmpty)
        let saved = try XCTUnwrap(LibraryStore(baseURL: root).document(id: document.id))
        XCTAssertEqual(saved.title, "Planning")
        XCTAssertEqual(saved.segments[0].text, "Monday")
        XCTAssertEqual(saved.notes?.first?.text, "Review the design")
    }

    @MainActor
    func testDeletedNoteCannotLeaveAnUnsavableDraft() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(baseURL: root)
        var document = textDocument("Hello")
        let note = MeetingNote(time: 0, text: "Review")
        document.notes = [note]
        XCTAssertTrue(library.add(document))
        let key = DocumentDrafts.Key(documentID: document.id, field: .note(note.id))
        library.drafts.text[key] = "Edited"
        XCTAssertTrue(try DocumentEditing.deleteNote(note.id, documentID: document.id, library: library))
        XCTAssertTrue(library.drafts.saveAll(in: library))
        XCTAssertTrue(library.drafts.text.isEmpty)
    }

    @MainActor
    func testTextAndNoteEditsRetryAfterManifestFailureAndPreserveNewerFields() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let segment = TranscriptSegment(start: 0, end: 1, text: "Original")
        let existingNote = MeetingNote(time: 0.5, text: "Existing note")
        let document = ScribeDocument(
            title: "First title",
            kind: .recording,
            status: .ready,
            segments: [segment],
            notes: [existingNote]
        )
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))

        var newer = try XCTUnwrap(library.document(id: document.id))
        newer.title = "Title saved elsewhere"
        newer.summary = "Keep this summary"
        XCTAssertTrue(library.update(newer))

        let firstBackup = try blockManifest(for: document.id, in: library, suffix: "text")
        XCTAssertThrowsError(try DocumentEditing.updateSegmentText(
            "Edited", segmentID: segment.id, documentID: document.id, library: library
        ))
        XCTAssertEqual(library.document(id: document.id)?.segments[0].text, "Original")
        XCTAssertEqual(library.document(id: document.id)?.title, "Title saved elsewhere")
        try unblockManifest(for: document.id, in: library, backup: firstBackup)

        XCTAssertEqual(
            try DocumentEditing.updateSegmentText(
                "Edited", segmentID: segment.id, documentID: document.id, library: library
            ),
            "Original"
        )

        let addedNote = MeetingNote(time: 1.5, text: "Retry this note")
        let secondBackup = try blockManifest(for: document.id, in: library, suffix: "note")
        XCTAssertThrowsError(try DocumentEditing.appendNote(addedNote, documentID: document.id, library: library))
        XCTAssertEqual(library.document(id: document.id)?.notes, [existingNote])
        try unblockManifest(for: document.id, in: library, backup: secondBackup)
        XCTAssertTrue(try DocumentEditing.appendNote(addedNote, documentID: document.id, library: library))

        let thirdBackup = try blockManifest(for: document.id, in: library, suffix: "note-edit")
        XCTAssertThrowsError(try DocumentEditing.updateNoteText(
            "Edited existing note", noteID: existingNote.id, documentID: document.id, library: library
        ))
        XCTAssertEqual(library.document(id: document.id)?.notes?.first?.text, "Existing note")
        try unblockManifest(for: document.id, in: library, backup: thirdBackup)
        XCTAssertTrue(try DocumentEditing.updateNoteText(
            "Edited existing note", noteID: existingNote.id, documentID: document.id, library: library
        ))

        let fourthBackup = try blockManifest(for: document.id, in: library, suffix: "title")
        XCTAssertThrowsError(try DocumentEditing.updateTitle(
            "Retried title", documentID: document.id, library: library
        ))
        XCTAssertEqual(library.document(id: document.id)?.title, "Title saved elsewhere")
        try unblockManifest(for: document.id, in: library, backup: fourthBackup)
        XCTAssertTrue(try DocumentEditing.updateTitle("Retried title", documentID: document.id, library: library))

        let reopened = try XCTUnwrap(LibraryStore(baseURL: root).document(id: document.id))
        XCTAssertEqual(reopened.title, "Retried title")
        XCTAssertEqual(reopened.summary, "Keep this summary")
        XCTAssertEqual(reopened.segments[0].text, "Edited")
        XCTAssertEqual(reopened.notes?.map(\.text), ["Edited existing note", "Retry this note"])
    }

    @MainActor
    func testReplaceAllReportsChangesOnlyAfterManifestSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = MeetingNote(time: 2, text: "Keep note")
        let document = ScribeDocument(
            title: "Planning",
            kind: .recording,
            status: .ready,
            segments: [
                TranscriptSegment(start: 0, end: 1, text: "Alpha alpha"),
                TranscriptSegment(start: 1, end: 2, text: "No match"),
            ],
            notes: [note]
        )
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))

        let backup = try blockManifest(for: document.id, in: library, suffix: "replace")
        XCTAssertThrowsError(try DocumentEditing.replaceAll(
            "alpha", with: "beta", options: [.caseInsensitive], documentID: document.id, library: library
        ))
        XCTAssertEqual(library.document(id: document.id)?.segments[0].text, "Alpha alpha")
        try unblockManifest(for: document.id, in: library, backup: backup)

        XCTAssertEqual(try DocumentEditing.replaceAll(
            "alpha", with: "beta", options: [.caseInsensitive], documentID: document.id, library: library
        ), 1)
        let reopened = try XCTUnwrap(LibraryStore(baseURL: root).document(id: document.id))
        XCTAssertEqual(reopened.segments.map(\.text), ["beta beta", "No match"])
        XCTAssertEqual(reopened.notes, [note])
        XCTAssertEqual(reopened.title, "Planning")
    }

    @MainActor
    func testFailedSpeakerUndoCanRetryAndPreservesLaterDocumentEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var document = speakerDocument()
        document.normalizeSpeakerIdentities()
        let remoteID = try XCTUnwrap(document.segments[1].speakerID)
        let originalName = try XCTUnwrap(document.speakers?.first { $0.id == remoteID }?.name)
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))
        let undoManager = UndoManager()
        var undoFailure: String?

        XCTAssertTrue(try DocumentEditing.applySpeakerEdit(
            documentID: document.id,
            library: library,
            undoManager: undoManager,
            actionName: "Rename speaker",
            onUndoFailure: { undoFailure = $0 },
            change: { $0.renameSpeaker(id: remoteID, to: "Jordan") }
        ))
        XCTAssertTrue(undoManager.canUndo)

        var later = try XCTUnwrap(library.document(id: document.id))
        later.title = "Later title edit"
        later.segments[1].text = "Later transcript edit"
        XCTAssertTrue(library.update(later))

        let backup = try blockManifest(for: document.id, in: library, suffix: "undo")
        undoManager.undo()
        let afterFailedUndo = try XCTUnwrap(library.document(id: document.id))
        XCTAssertEqual(afterFailedUndo.speakerName(for: afterFailedUndo.segments[1]), "Jordan")
        await nextMainQueueTurn()
        XCTAssertNotNil(undoFailure)
        XCTAssertTrue(undoManager.canUndo)

        try unblockManifest(for: document.id, in: library, backup: backup)
        undoManager.undo()
        let reopened = try XCTUnwrap(LibraryStore(baseURL: root).document(id: document.id))
        XCTAssertEqual(reopened.speakerName(for: reopened.segments[1]), originalName)
        XCTAssertEqual(reopened.title, "Later title edit")
        XCTAssertEqual(reopened.segments[1].text, "Later transcript edit")
        XCTAssertTrue(undoManager.canRedo)

        let redoBackup = try blockManifest(for: document.id, in: library, suffix: "redo")
        undoFailure = nil
        undoManager.redo()
        await nextMainQueueTurn()
        XCTAssertNotNil(undoFailure)
        XCTAssertTrue(undoManager.canRedo)
        XCTAssertFalse(undoManager.canUndo)
        try unblockManifest(for: document.id, in: library, backup: redoBackup)
        undoManager.redo()
        XCTAssertEqual(library.document(id: document.id)?.segments[1].speaker, "Jordan")
    }

    @MainActor
    func testSpeakerUndoSkipsDeletedOrReplacedTranscriptsAndWaitsForAnalysis() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(baseURL: root)
        let manager = UndoManager()
        var failure: String?
        func rename() throws -> ScribeDocument {
            var document = speakerDocument()
            document.normalizeSpeakerIdentities()
            let id = try XCTUnwrap(document.segments[1].speakerID)
            XCTAssertTrue(library.update(document))
            XCTAssertTrue(try DocumentEditing.applySpeakerEdit(
                documentID: document.id, library: library, undoManager: manager,
                actionName: "Rename speaker", onUndoFailure: { failure = $0 },
                change: { $0.renameSpeaker(id: id, to: "Jordan") }
            ))
            return try XCTUnwrap(library.document(id: document.id))
        }

        var busy = try rename()
        busy.speakerAnalysisStatus = .running
        XCTAssertTrue(library.update(busy))
        manager.undo()
        await nextMainQueueTurn()
        XCTAssertNotNil(failure)
        XCTAssertEqual(library.document(id: busy.id), busy)
        XCTAssertTrue(manager.canUndo)
        busy.speakerAnalysisStatus = nil
        busy.segments[1].id = UUID()
        XCTAssertTrue(library.update(busy))
        manager.undo()
        await nextMainQueueTurn()
        XCTAssertEqual(library.document(id: busy.id), busy)
        XCTAssertFalse(manager.canUndo)

        let removed = try rename()
        XCTAssertTrue(library.delete(removed))
        manager.undo()
        await nextMainQueueTurn()
        XCTAssertFalse(manager.canUndo)
    }

    @MainActor
    func testRenameSpeakerSavesNewPersonAndDocumentTogether() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peopleDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: peopleDirectory) }
        var document = speakerDocument()
        document.normalizeSpeakerIdentities()
        let remoteID = try XCTUnwrap(document.segments[1].speakerID)
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))
        let savedPeople = SavedPeopleStore(directory: peopleDirectory)

        XCTAssertTrue(try DocumentEditing.renameSpeaker(
            remoteID, to: "Jordan", savedPersonID: nil, savePerson: true,
            documentID: document.id, library: library, savedPeople: savedPeople,
            undoManager: nil, actionName: "Rename speaker", onUndoFailure: { XCTFail($0) }
        ))

        XCTAssertEqual(savedPeople.people.map(\.name), ["Jordan"])
        let updated = try XCTUnwrap(library.document(id: document.id))
        XCTAssertEqual(updated.speakerName(for: updated.segments[1]), "Jordan")
        XCTAssertEqual(updated.speakers?.first { $0.id == remoteID }?.savedPersonID, savedPeople.people.first?.id)
    }

    @MainActor
    func testRenameSpeakerFailureRemovesOnlyTheSavedPersonItCreated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peopleDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: peopleDirectory) }
        var document = speakerDocument()
        document.normalizeSpeakerIdentities()
        let remoteID = try XCTUnwrap(document.segments[1].speakerID)
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))
        let savedPeople = SavedPeopleStore(directory: peopleDirectory)
        let existingPerson = try savedPeople.add(name: "Alex")

        let backup = try blockManifest(for: document.id, in: library, suffix: "rename-new")
        XCTAssertThrowsError(try DocumentEditing.renameSpeaker(
            remoteID, to: "Jordan", savedPersonID: nil, savePerson: true,
            documentID: document.id, library: library, savedPeople: savedPeople,
            undoManager: nil, actionName: "Rename speaker", onUndoFailure: { _ in XCTFail("no undo should register") }
        ))
        XCTAssertEqual(savedPeople.people, [existingPerson])

        // Reusing an already-saved person for the rename must not remove it
        // when the same Recording save still fails.
        XCTAssertThrowsError(try DocumentEditing.renameSpeaker(
            remoteID, to: existingPerson.name, savedPersonID: nil, savePerson: true,
            documentID: document.id, library: library, savedPeople: savedPeople,
            undoManager: nil, actionName: "Rename speaker", onUndoFailure: { _ in XCTFail("no undo should register") }
        ))
        XCTAssertEqual(savedPeople.people, [existingPerson])

        try unblockManifest(for: document.id, in: library, backup: backup)
        XCTAssertEqual(library.document(id: document.id)?.speakerName(for: library.document(id: document.id)!.segments[1]), "Speaker 1")
    }

    @MainActor
    func testRenameSpeakerUnavailableWritesNothing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peopleDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: peopleDirectory) }
        var document = speakerDocument()
        document.normalizeSpeakerIdentities()
        let microphoneID = try XCTUnwrap(document.segments[0].speakerID)
        let remoteID = try XCTUnwrap(document.segments[1].speakerID)
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))
        let savedPeople = SavedPeopleStore(directory: peopleDirectory)

        // The microphone speaker can never be renamed.
        XCTAssertThrowsError(try DocumentEditing.renameSpeaker(
            microphoneID, to: "Someone else", savedPersonID: nil, savePerson: true,
            documentID: document.id, library: library, savedPeople: savedPeople,
            undoManager: nil, actionName: "Rename speaker", onUndoFailure: { _ in XCTFail("no undo should register") }
        ))
        XCTAssertTrue(savedPeople.people.isEmpty)

        // Speaker analysis still running blocks every speaker, not only the microphone.
        var running = document
        running.speakerAnalysisStatus = .running
        XCTAssertTrue(library.update(running))
        XCTAssertThrowsError(try DocumentEditing.renameSpeaker(
            remoteID, to: "Jordan", savedPersonID: nil, savePerson: true,
            documentID: document.id, library: library, savedPeople: savedPeople,
            undoManager: nil, actionName: "Rename speaker", onUndoFailure: { _ in XCTFail("no undo should register") }
        ))
        XCTAssertTrue(savedPeople.people.isEmpty)
        XCTAssertEqual(library.document(id: document.id)?.speakerAnalysisStatus, .running)
    }

    @MainActor
    func testNormalizeSpeakerIdentitiesOnOpenSavesOnlyWhenSomethingChangedAndReportsFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = ScribeDocument(
            title: "Old meeting",
            kind: .recording,
            status: .ready,
            segments: [TranscriptSegment(start: 0, end: 1, text: "Hi", source: .system, speaker: "Speaker 1")]
        )
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))
        XCTAssertNil(library.document(id: document.id)?.speakers)

        XCTAssertTrue(try DocumentEditing.normalizeSpeakerIdentitiesOnOpen(documentID: document.id, library: library))
        XCTAssertNotNil(library.document(id: document.id)?.speakers)

        // Already normalized: no save is attempted even though the manifest
        // write is blocked, proving the "did anything change" check works.
        let backup = try blockManifest(for: document.id, in: library, suffix: "normalize-noop")
        XCTAssertFalse(try DocumentEditing.normalizeSpeakerIdentitiesOnOpen(documentID: document.id, library: library))
        try unblockManifest(for: document.id, in: library, backup: backup)

        // Force a real change and confirm a save failure is reported rather than silently dropped.
        var stale = try XCTUnwrap(library.document(id: document.id))
        stale.knownSpeakers = (stale.knownSpeakers ?? []) + ["Newly Known Speaker"]
        XCTAssertTrue(library.update(stale))
        let secondBackup = try blockManifest(for: document.id, in: library, suffix: "normalize-fail")
        XCTAssertThrowsError(try DocumentEditing.normalizeSpeakerIdentitiesOnOpen(documentID: document.id, library: library))
        try unblockManifest(for: document.id, in: library, backup: secondBackup)
    }

    @MainActor
    func testCommitSegmentEditSuggestsOneToThreeCorrectionsWithMatchingWordCounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = textDocument("I pushed the change to talex today")
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))

        let suggestions = try XCTUnwrap(try DocumentEditing.commitSegmentEdit(
            "I pushed the change to Talix today", segmentID: document.segments[0].id,
            documentID: document.id, library: library, existingRules: []
        ))
        XCTAssertEqual(suggestions.map(\.wrong), ["talex"])
        XCTAssertEqual(suggestions.map(\.right), ["Talix"])
    }

    @MainActor
    func testCommitSegmentEditRejectsFourOrMoreCorrections() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = textDocument("wombat foxtrot yonder zephyr")
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))

        let suggestions = try DocumentEditing.commitSegmentEdit(
            "walrus foxglove yosemite zeppelin", segmentID: document.segments[0].id,
            documentID: document.id, library: library, existingRules: []
        )
        XCTAssertNil(suggestions)
    }

    @MainActor
    func testCommitSegmentEditRejectsUnequalWordCounts() throws {
        // "get hub" collapsing into "github" is a real correction CorrectionDiff
        // reports, but the view has always rejected unequal word counts. This
        // pins that existing behavior rather than changing it.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = textDocument("deploy kubernets from get hub actions")
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))

        let suggestions = try DocumentEditing.commitSegmentEdit(
            "deploy kubernetes from github actions", segmentID: document.segments[0].id,
            documentID: document.id, library: library, existingRules: []
        )
        XCTAssertNil(suggestions)
    }

    @MainActor
    func testCommitSegmentEditFiltersCorrectionsThatMatchAnExistingReplacementRule() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = textDocument("I pushed the change to talex today")
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))
        let rule = TextReplacement(original: "talex", replacement: "Talix")

        let suggestions = try XCTUnwrap(try DocumentEditing.commitSegmentEdit(
            "I pushed the change to Talix today", segmentID: document.segments[0].id,
            documentID: document.id, library: library, existingRules: [rule]
        ))
        XCTAssertTrue(suggestions.isEmpty)
    }

    @MainActor
    func testCommitSegmentEditThrowsAndSuggestsNothingWhenSaveFails() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let document = textDocument("I pushed the change to talex today")
        let library = LibraryStore(baseURL: root)
        XCTAssertTrue(library.update(document))

        let backup = try blockManifest(for: document.id, in: library, suffix: "commit-edit")
        XCTAssertThrowsError(try DocumentEditing.commitSegmentEdit(
            "I pushed the change to Talix today", segmentID: document.segments[0].id,
            documentID: document.id, library: library, existingRules: []
        ))
        try unblockManifest(for: document.id, in: library, backup: backup)
    }

    @MainActor
    private func blockManifest(
        for documentID: UUID, in library: LibraryStore, suffix: String
    ) throws -> URL {
        let folder = library.folder(for: documentID)
        let manifest = folder.appendingPathComponent("document.json")
        let backup = folder.appendingPathComponent("document-\(suffix).json")
        try FileManager.default.moveItem(at: manifest, to: backup)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        return backup
    }

    @MainActor
    private func unblockManifest(for documentID: UUID, in library: LibraryStore, backup: URL) throws {
        let manifest = library.folder(for: documentID).appendingPathComponent("document.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.removeItem(at: backup)
    }

    @MainActor
    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func textDocument(_ text: String) -> ScribeDocument {
        ScribeDocument(
            title: "Segment fixture",
            kind: .recording,
            status: .ready,
            segments: [TranscriptSegment(start: 0, end: 1, text: text)]
        )
    }

    private func speakerDocument() -> ScribeDocument {
        ScribeDocument(
            title: "Speaker edit",
            kind: .recording,
            status: .ready,
            tracks: [
                AudioTrack(source: .microphone, fileName: "mic.caf"),
                AudioTrack(source: .system, fileName: "remote.caf"),
            ],
            segments: [
                TranscriptSegment(start: 0, end: 1, text: "Hello", source: .microphone),
                TranscriptSegment(start: 1, end: 2, text: "Morning", source: .system, speaker: "Speaker 1"),
            ]
        )
    }
}

extension DocumentEditingTests {
    @MainActor
    func testPinnedDraftStaysAtItsOriginalTurnAndSurvivesSaveFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(baseURL: root)
        let doc = textDocument("Friday")
        XCTAssertTrue(library.add(doc))
        let key = DocumentDrafts.Key(documentID: doc.id, field: .newNote)
        library.drafts.noteTimes[doc.id] = 12.75
        library.drafts.text[key] = "Review before Friday"
        let blocked = try blockManifest(for: doc.id, in: library, suffix: "note")
        XCTAssertFalse(library.drafts.saveAll(in: library))
        XCTAssertEqual(library.drafts.noteTimes[doc.id], 12.75)
        try FileManager.default.removeItem(at: library.folder(for: doc.id).appendingPathComponent("document.json"))
        try FileManager.default.moveItem(at: blocked, to: library.folder(for: doc.id).appendingPathComponent("document.json"))
        XCTAssertTrue(library.drafts.saveAll(in: library))
        XCTAssertNil(library.drafts.noteTimes[doc.id])
        let saved = LibraryStore(baseURL: root).document(id: doc.id)
        XCTAssertEqual(saved?.notes?.first?.time, 12.75)
        XCTAssertEqual(saved?.notes?.first?.text, "Review before Friday")
    }
}

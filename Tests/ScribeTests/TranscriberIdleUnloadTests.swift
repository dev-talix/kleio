import XCTest
@testable import Scribe

/// Uses the real Parakeet v3 model when this Mac has it, since unloading only
/// means something for a loaded model. Skips elsewhere.
final class TranscriberIdleUnloadTests: XCTestCase {
    private let model = "parakeet-tdt-0.6b-v3"

    func testIdleModelIsReleasedAndReloadsOnNextUse() async throws {
        try XCTSkipUnless(ParakeetTranscriber.isDownloaded(model), "Parakeet v3 isn't downloaded on this Mac")
        let transcriber = Transcriber(idleDelay: { 0.3 })
        try await transcriber.load(model: model)
        let loaded = await transcriber.isLoaded
        XCTAssertTrue(loaded)

        try await Task.sleep(for: .seconds(1.5))
        let unloaded = await transcriber.isLoaded
        let loadedModel = await transcriber.loadedModel
        XCTAssertFalse(unloaded)
        XCTAssertNil(loadedModel)

        try await transcriber.load(model: model)
        let reloaded = await transcriber.isLoaded
        XCTAssertTrue(reloaded)
    }

    func testNeverSettingKeepsTheModelLoaded() async throws {
        try XCTSkipUnless(ParakeetTranscriber.isDownloaded(model), "Parakeet v3 isn't downloaded on this Mac")
        let transcriber = Transcriber(idleDelay: { nil })
        try await transcriber.load(model: model)
        try await Task.sleep(for: .seconds(1))
        let loaded = await transcriber.isLoaded
        XCTAssertTrue(loaded)
    }

    func testSpeakerDiarizerIdleTimerUnloadsModelAfterDelay() async throws {
        let diarizer = SpeakerDiarizer(idleDelay: { 0.15 })
        await diarizer.simulateLoadedForTesting(.community1)
        let loaded = await diarizer.isLoaded
        let loadedModel = await diarizer.loadedModel
        XCTAssertTrue(loaded)
        XCTAssertEqual(loadedModel, .community1)

        try await Task.sleep(for: .seconds(0.4))
        let unloaded = await diarizer.isLoaded
        let remainingModel = await diarizer.loadedModel
        XCTAssertFalse(unloaded)
        XCTAssertNil(remainingModel)
    }

    func testSpeakerDiarizerNeverSettingKeepsModelLoaded() async throws {
        let diarizer = SpeakerDiarizer(idleDelay: { nil })
        await diarizer.simulateLoadedForTesting(.sortformer)
        try await Task.sleep(for: .seconds(0.25))
        let loaded = await diarizer.isLoaded
        let model = await diarizer.loadedModel
        XCTAssertTrue(loaded)
        XCTAssertEqual(model, .sortformer)
    }

    func testSpeakerDiarizerNewAnalysisCancelsPendingIdleUnloadAndReschedulesAfterCompletion() async throws {
        let diarizer = SpeakerDiarizer(idleDelay: { 0.15 })
        await diarizer.simulateLoadedForTesting(.community1)
        try await Task.sleep(for: .seconds(0.08))

        let remainedLoadedDuringAnalysis: Bool = try await diarizer.runAnalysisForTesting(model: .community1) {
            try await Task.sleep(for: .seconds(0.2))
            return true
        }
        XCTAssertTrue(remainedLoadedDuringAnalysis)
        let loadedRightAfter = await diarizer.isLoaded
        XCTAssertTrue(loadedRightAfter)

        try await Task.sleep(for: .seconds(0.35))
        let unloadedAfterIdle = await diarizer.isLoaded
        XCTAssertFalse(unloadedAfterIdle)
    }

    func testTranscriberLoadThrowsImmediatelyWhenTaskAlreadyCancelled() async {
        let transcriber = Transcriber(idleDelay: { nil })
        let task = Task {
            try await transcriber.load(model: "openai_whisper-tiny")
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled load should throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }
}

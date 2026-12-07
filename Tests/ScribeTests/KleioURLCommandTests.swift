import XCTest
@testable import Scribe

final class KleioURLCommandTests: XCTestCase {
    private func parse(_ string: String) -> KleioURLCommand? {
        KleioURLCommand.parse(URL(string: string)!)
    }

    func testRecordingCommandsParseWithModes() {
        XCTAssertEqual(parse("kleio://record/start?mode=meeting"), .startRecording(.meeting))
        XCTAssertEqual(parse("kleio://record/start?mode=mic"), .startRecording(.microphoneOnly))
        XCTAssertEqual(parse("kleio://record/start?mode=system"), .startRecording(.systemOnly))
        XCTAssertEqual(parse("kleio://record/start"), .startRecording(.meeting))
        XCTAssertEqual(parse("kleio://record/stop"), .stopRecording)
        XCTAssertEqual(parse("kleio://record/toggle?mode=mic"), .toggleRecording(.microphoneOnly))
        XCTAssertEqual(parse("KLEIO://Record/Toggle"), .toggleRecording(.meeting))
    }

    func testModeQueryParameterNameIsCaseInsensitive() {
        XCTAssertEqual(parse("kleio://record/start?MODE=mic"), .startRecording(.microphoneOnly))
        XCTAssertEqual(parse("kleio://record/start?Mode=SYSTEM"), .startRecording(.systemOnly))
        XCTAssertEqual(parse("kleio://record/toggle?mOdE=meeting"), .toggleRecording(.meeting))
        XCTAssertNil(parse("kleio://record/start?MODE=video"))
        XCTAssertNil(parse("kleio://record/start?MODE"))
    }

    func testRemovedDictationCommandIsRejectedAndOpenParses() {
        XCTAssertNil(parse("kleio://dictation/toggle"))
        XCTAssertEqual(parse("kleio://open"), .open)
    }

    func testForeignMalformedAndExtraPathURLsAreRejected() {
        XCTAssertNil(parse("https://record/start"))
        XCTAssertNil(parse("kleio://record/pause"))
        XCTAssertNil(parse("kleio://record"))
        XCTAssertNil(parse("kleio://record/start?mode=video"))
        XCTAssertNil(parse("kleio://record/start/extra"))
        XCTAssertNil(parse("kleio://record/stop/extra"))
        XCTAssertNil(parse("kleio://record/toggle/extra"))
        XCTAssertNil(parse("kleio://open/extra"))
        XCTAssertNil(parse("file:///tmp/audio.m4a"))
    }

    @MainActor
    func testDefaultAuthorizationBlocksUnlessApprovedOrOptedIn() {
        let suiteName = "KleioURLCommandTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(defaults.bool(forKey: KleioURLCommandHandler.urlCommandsEnabledKey))

        var promptCalls = 0
        // Denied without alwaysAllow
        XCTAssertFalse(KleioURLCommandHandler.defaultAuthorize(.startRecording(.meeting), defaults: defaults) { _ in
            promptCalls += 1
            return (allowed: false, alwaysAllow: false)
        })
        XCTAssertEqual(promptCalls, 1)
        XCTAssertFalse(defaults.bool(forKey: KleioURLCommandHandler.urlCommandsEnabledKey))

        // Denied even if suppression checkbox were checked does NOT enable persistence
        XCTAssertFalse(KleioURLCommandHandler.defaultAuthorize(.stopRecording, defaults: defaults) { _ in
            promptCalls += 1
            return (allowed: false, alwaysAllow: true)
        })
        XCTAssertEqual(promptCalls, 2)
        XCTAssertFalse(defaults.bool(forKey: KleioURLCommandHandler.urlCommandsEnabledKey))

        // Allowed once without alwaysAllow
        XCTAssertTrue(KleioURLCommandHandler.defaultAuthorize(.toggleRecording(.microphoneOnly), defaults: defaults) { _ in
            promptCalls += 1
            return (allowed: true, alwaysAllow: false)
        })
        XCTAssertEqual(promptCalls, 3)
        XCTAssertFalse(defaults.bool(forKey: KleioURLCommandHandler.urlCommandsEnabledKey))

        // Allowed with alwaysAllow persists opt-in and skips future prompts
        XCTAssertTrue(KleioURLCommandHandler.defaultAuthorize(.startRecording(.systemOnly), defaults: defaults) { _ in
            promptCalls += 1
            return (allowed: true, alwaysAllow: true)
        })
        XCTAssertEqual(promptCalls, 4)
        XCTAssertTrue(defaults.bool(forKey: KleioURLCommandHandler.urlCommandsEnabledKey))

        XCTAssertTrue(KleioURLCommandHandler.defaultAuthorize(.startRecording(.meeting), defaults: defaults) { _ in
            promptCalls += 1
            return (allowed: false, alwaysAllow: false)
        })
        XCTAssertEqual(promptCalls, 4)

        // Open never prompts
        defaults.set(false, forKey: KleioURLCommandHandler.urlCommandsEnabledKey)
        XCTAssertTrue(KleioURLCommandHandler.defaultAuthorize(.open, defaults: defaults) { _ in
            promptCalls += 1
            return (allowed: false, alwaysAllow: false)
        })
        XCTAssertEqual(promptCalls, 4)
    }

    @MainActor
    func testHandlerHonorsAuthorizationClosureForRecordingCommands() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("KleioURLHandler-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let library = LibraryStore(baseURL: tempDir)
        let queue = TranscriptionQueue()
        let recording = RecordingSession()
        let appState = AppState()

        var promptedCommands: [KleioURLCommand] = []
        let blockingHandler = KleioURLCommandHandler(
            recording: recording,
            library: library,
            queue: queue,
            appState: appState,
            authorize: { command in
                promptedCommands.append(command)
                return false
            }
        )

        XCTAssertFalse(blockingHandler.handle(.startRecording(.meeting)))
        XCTAssertFalse(blockingHandler.handle(.stopRecording))
        XCTAssertFalse(blockingHandler.handle(.toggleRecording(.microphoneOnly)))
        XCTAssertEqual(promptedCommands, [.startRecording(.meeting), .stopRecording, .toggleRecording(.microphoneOnly)])
        XCTAssertFalse(recording.isBusy)

        // Open bypasses authorization
        XCTAssertTrue(blockingHandler.handle(.open))
        XCTAssertEqual(promptedCommands.count, 3)

        var allowedCommands: [KleioURLCommand] = []
        let allowingHandler = KleioURLCommandHandler(
            recording: recording,
            library: library,
            queue: queue,
            appState: appState,
            authorize: { command in
                allowedCommands.append(command)
                return true
            }
        )
        XCTAssertTrue(allowingHandler.handle(.stopRecording))
        XCTAssertEqual(allowedCommands, [.stopRecording])
    }

    func testAppDelegateBuffersColdLaunchURLsAndFilesUntilWired() {
        let delegate = AppDelegate()
        let fileA = URL(fileURLWithPath: "/tmp/a.m4a")
        let fileB = URL(fileURLWithPath: "/tmp/b.m4a")
        let startURL = URL(string: "kleio://record/start?mode=mic")!
        let openURL = URL(string: "kleio://open")!

        delegate.handleOpenURLs([fileA, startURL])
        delegate.handleOpenURLs([openURL, fileB])

        var receivedFiles: [[URL]] = []
        delegate.onOpenFiles = { urls in receivedFiles.append(urls) }
        XCTAssertEqual(receivedFiles, [[fileA, fileB]])

        var receivedCommands: [KleioURLCommand] = []
        delegate.onCommandURL = { command in receivedCommands.append(command) }
        XCTAssertEqual(receivedCommands, [.startRecording(.microphoneOnly), .open])

        // Subsequent events dispatch directly without replaying earlier buffered items
        let fileC = URL(fileURLWithPath: "/tmp/c.m4a")
        delegate.handleOpenURLs([fileC, URL(string: "kleio://record/stop")!])
        XCTAssertEqual(receivedFiles, [[fileA, fileB], [fileC]])
        XCTAssertEqual(receivedCommands, [.startRecording(.microphoneOnly), .open, .stopRecording])
    }
}

import Foundation
import XCTest
@testable import Scribe

final class AutoRecordArbiterTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)

    private var configuration: AutoRecordConfiguration {
        AutoRecordConfiguration(
            enabled: true,
            leadMinutes: 2,
            lateJoinMinutes: 15,
            graceMinutes: 5,
            silenceMinutes: 3,
            confirmationSeconds: 3,
            countdownSeconds: 10
        )
    }

    private func event(
        id: String = "event-1",
        startOffset: TimeInterval = 120,
        duration: TimeInterval = 3_600
    ) -> AutoRecordEvent {
        AutoRecordEvent(
            eventID: id,
            title: "Planning call",
            start: origin.addingTimeInterval(startOffset),
            end: origin.addingTimeInterval(startOffset + duration),
            joinURL: URL(string: "https://meet.google.com/abc-defg-hij")
        )
    }

    @discardableResult
    private func advanceToCountdown(
        _ core: inout AutoRecordArbiterCore,
        event: AutoRecordEvent,
        configuration: AutoRecordConfiguration? = nil
    ) -> Date {
        let config = configuration ?? self.configuration
        _ = update(&core, at: origin, meetings: [event], configuration: config)
        _ = update(&core, at: origin, meetings: [event], configuration: config, process: true)
        _ = update(&core, at: origin.addingTimeInterval(1), meetings: [event], configuration: config, process: true, system: true)
        let confirmedAt = origin.addingTimeInterval(4)
        _ = update(&core, at: confirmedAt, meetings: [event], configuration: config, process: true, system: true)
        return confirmedAt
    }

    @discardableResult
    private func advanceToRecording(
        _ core: inout AutoRecordArbiterCore,
        event: AutoRecordEvent,
        configuration: AutoRecordConfiguration? = nil
    ) -> Date {
        let config = configuration ?? self.configuration
        let confirmedAt = advanceToCountdown(&core, event: event, configuration: config)
        let recordingAt = confirmedAt.addingTimeInterval(config.countdownSeconds)
        _ = update(&core, at: recordingAt, meetings: [event], configuration: config, process: true, system: true)
        return recordingAt
    }

    func testHappyPathArmsConfirmsCountsDownAndRecords() {
        var core = AutoRecordArbiterCore()
        let meeting = event()

        XCTAssertEqual(update(&core, at: origin, meetings: [meeting]), [])
        XCTAssertEqual(core.phase, .armed(meeting))

        XCTAssertEqual(update(&core, at: origin, meetings: [meeting], process: true), [.startMetering])
        XCTAssertEqual(core.phase, .confirming(meeting))

        XCTAssertEqual(update(&core, at: origin.addingTimeInterval(1), meetings: [meeting], process: true, system: true), [])
        XCTAssertEqual(
            update(&core, at: origin.addingTimeInterval(4), meetings: [meeting], process: true, system: true),
            [.stopMetering, .postCountdown(meeting)]
        )
        XCTAssertEqual(core.phase, .countdown(meeting, deadline: origin.addingTimeInterval(14)))

        XCTAssertEqual(
            update(&core, at: origin.addingTimeInterval(14), meetings: [meeting], process: true, system: true),
            [.startRecording(meeting)]
        )
        XCTAssertEqual(core.phase, .recording(meeting))
    }

    func testCountdownWaitsWhileBlockedThenStarts() {
        var core = AutoRecordArbiterCore()
        let meeting = event()
        let deadline = advanceToCountdown(&core, event: meeting).addingTimeInterval(configuration.countdownSeconds)

        for offset in [0.0, 60, 600] {
            XCTAssertEqual(
                update(&core, at: deadline.addingTimeInterval(offset), meetings: [meeting], process: true, system: true, blocked: true),
                []
            )
            XCTAssertEqual(core.phase, .countdown(meeting, deadline: deadline))
        }
        XCTAssertEqual(
            update(&core, at: deadline.addingTimeInterval(601), meetings: [meeting], process: true, system: true),
            [.startRecording(meeting)]
        )
        XCTAssertEqual(core.phase, .recording(meeting))
    }

    func testBlockedCountdownGivesUpAfterTheMeetingEnds() {
        var core = AutoRecordArbiterCore()
        let meeting = event(duration: 600)
        advanceToCountdown(&core, event: meeting)

        XCTAssertEqual(
            update(&core, at: meeting.end.addingTimeInterval(1), meetings: [meeting], process: true, blocked: true),
            []
        )
        XCTAssertEqual(core.phase, .idle)
        // The meeting is still inside its late-join window, but it must not count down again.
        _ = update(&core, at: meeting.end.addingTimeInterval(2), meetings: [meeting], process: true, system: true)
        XCTAssertEqual(core.phase, .idle)
    }

    func testStartNowSkipsCountdownWait() {
        var core = AutoRecordArbiterCore()
        let meeting = event()
        advanceToCountdown(&core, event: meeting)

        XCTAssertEqual(core.startNow(), [.startRecording(meeting)])
        XCTAssertEqual(core.phase, .recording(meeting))
    }

    func testCancelFromIdleArmedConfirmingAndCountdown() {
        let meeting = event()

        var idle = AutoRecordArbiterCore()
        XCTAssertEqual(idle.cancel(eventID: meeting.eventID), [])
        _ = update(&idle, at: origin, meetings: [meeting])
        XCTAssertEqual(idle.phase, .idle)

        var armed = AutoRecordArbiterCore()
        _ = update(&armed, at: origin, meetings: [meeting])
        XCTAssertEqual(armed.cancel(), [])
        XCTAssertEqual(armed.phase, .idle)

        var confirming = AutoRecordArbiterCore()
        _ = update(&confirming, at: origin, meetings: [meeting])
        _ = update(&confirming, at: origin, meetings: [meeting], process: true)
        XCTAssertEqual(confirming.cancel(), [.stopMetering])
        XCTAssertEqual(confirming.phase, .idle)

        var countdown = AutoRecordArbiterCore()
        advanceToCountdown(&countdown, event: meeting)
        XCTAssertEqual(countdown.cancel(), [])
        XCTAssertEqual(countdown.phase, .idle)
    }

    func testCancelFromRecordingAndStoppingRequestsStop() {
        let meeting = event()
        var recording = AutoRecordArbiterCore()
        advanceToRecording(&recording, event: meeting)
        XCTAssertEqual(recording.cancel(), [.stopRecording(.cancelled)])
        XCTAssertEqual(recording.phase, .stopping(meeting))

        XCTAssertEqual(recording.cancel(), [.stopRecording(.cancelled)])
        XCTAssertEqual(recording.phase, .stopping(meeting))
        _ = update(&recording, at: origin.addingTimeInterval(20), meetings: [meeting], process: true, recording: false)
        XCTAssertEqual(recording.phase, .idle)
    }

    func testLateJoinInsideWindowArmsAndOutsideWindowDoesNot() {
        let meeting = event(startOffset: 0)
        var inside = AutoRecordArbiterCore()
        _ = update(&inside, at: origin.addingTimeInterval(15 * 60), meetings: [meeting])
        XCTAssertEqual(inside.phase, .armed(meeting))

        var outside = AutoRecordArbiterCore()
        _ = update(&outside, at: origin.addingTimeInterval(15 * 60 + 1), meetings: [meeting])
        XCTAssertEqual(outside.phase, .idle)
    }

    func testOverlapNotifiesOnceAndNeverSwitchesSilently() {
        let first = event()
        let second = event(id: "event-2", startOffset: 130)
        var core = AutoRecordArbiterCore()
        let recordingAt = advanceToRecording(&core, event: first)

        XCTAssertEqual(
            update(&core, at: recordingAt.addingTimeInterval(1), meetings: [first, second], process: true, system: true, mic: true, recording: true),
            [.postOverlap(active: first, waiting: second)]
        )
        XCTAssertEqual(core.phase, .recording(first))
        XCTAssertEqual(
            update(&core, at: recordingAt.addingTimeInterval(2), meetings: [first, second], process: true, system: true, mic: true, recording: true),
            []
        )
    }

    func testStopAndSwitchStopsCurrentThenCountsDownForWaitingMeeting() {
        let first = event()
        let second = event(id: "event-2", startOffset: 180)
        var core = AutoRecordArbiterCore()
        let recordingAt = advanceToRecording(&core, event: first)

        XCTAssertEqual(core.stopAndSwitch(to: second), [.stopRecording(.switchMeeting)])
        XCTAssertEqual(core.phase, .stopping(first))
        XCTAssertEqual(
            update(&core, at: recordingAt.addingTimeInterval(1), meetings: [first, second], process: true, recording: false),
            [.postCountdown(second)]
        )
        XCTAssertEqual(core.phase, .countdown(second, deadline: recordingAt.addingTimeInterval(11)))
    }

    func testManualStopIsObserved() {
        let meeting = event()
        var core = AutoRecordArbiterCore()
        let recordingAt = advanceToRecording(&core, event: meeting)

        _ = update(&core, at: recordingAt.addingTimeInterval(1), meetings: [meeting], process: true, recording: false)
        XCTAssertEqual(core.phase, .stopping(meeting))
        XCTAssertEqual(core.lastStopReason, .manual)
        _ = update(&core, at: recordingAt.addingTimeInterval(2), meetings: [meeting], process: true, recording: false)
        XCTAssertEqual(core.phase, .idle)
    }

    func testScheduledEndPlusGraceStopsWhenQuiet() {
        let meeting = event(duration: 600)
        var core = AutoRecordArbiterCore()
        advanceToRecording(&core, event: meeting)
        let stopDate = meeting.end.addingTimeInterval(5 * 60)

        XCTAssertEqual(
            update(&core, at: stopDate, meetings: [meeting], process: true, recording: true),
            [.stopRecording(.scheduledEnd)]
        )
        XCTAssertEqual(core.lastStopReason, .scheduledEnd)
    }

    func testSustainedSilenceStopsBeforeScheduledEnd() {
        let meeting = event()
        var config = configuration
        config.silenceMinutes = 1
        var core = AutoRecordArbiterCore()
        let recordingAt = advanceToRecording(&core, event: meeting, configuration: config)
        _ = update(&core, at: recordingAt.addingTimeInterval(1), meetings: [meeting], configuration: config, process: true, recording: true)

        XCTAssertEqual(
            update(&core, at: recordingAt.addingTimeInterval(61), meetings: [meeting], configuration: config, process: true, recording: true),
            [.stopRecording(.silence)]
        )
        XCTAssertEqual(core.lastStopReason, .silence)
    }

    func testProcessQuitStopsRecording() {
        let meeting = event()
        var core = AutoRecordArbiterCore()
        let recordingAt = advanceToRecording(&core, event: meeting)

        XCTAssertEqual(
            update(&core, at: recordingAt.addingTimeInterval(1), meetings: [meeting], recording: true),
            [.stopRecording(.processQuit)]
        )
        XCTAssertEqual(core.lastStopReason, .processQuit)
    }

    func testPauseSuspendsSilenceAcrossRepeatedPauses() {
        let meeting = event()
        var config = configuration
        config.silenceMinutes = 1
        var core = AutoRecordArbiterCore()
        let start = advanceToRecording(&core, event: meeting, configuration: config)
        _ = update(&core, at: start, meetings: [meeting], configuration: config, process: true, recording: true)

        for offset in [20.0, 200] {
            XCTAssertEqual(update(&core, at: start.addingTimeInterval(offset), meetings: [meeting],
                                  configuration: config, process: true, recording: true, paused: true), [])
            XCTAssertEqual(core.phase, .recording(meeting))
        }
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(200), meetings: [meeting],
                              configuration: config, process: true, recording: true), [])
        _ = update(&core, at: start.addingTimeInterval(210), meetings: [meeting],
                   configuration: config, process: true, recording: true, paused: true)
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(400), meetings: [meeting],
                              configuration: config, process: true, recording: true), [])
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(429), meetings: [meeting],
                              configuration: config, process: true, recording: true), [])
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(430), meetings: [meeting],
                              configuration: config, process: true, recording: true), [.stopRecording(.silence)])
    }

    func testPauseBeforeSilenceStartsDoesNotAccumulatePausedTime() {
        let meeting = event()
        var config = configuration
        config.silenceMinutes = 1
        var core = AutoRecordArbiterCore()
        let start = advanceToRecording(&core, event: meeting, configuration: config)

        _ = update(&core, at: start, meetings: [meeting], configuration: config,
                   process: true, recording: true, paused: true)
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(200), meetings: [meeting],
                              configuration: config, process: true, recording: true), [])
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(259), meetings: [meeting],
                              configuration: config, process: true, recording: true), [])
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(260), meetings: [meeting],
                              configuration: config, process: true, recording: true), [.stopRecording(.silence)])
    }

    func testPausedRecordingWaitsToEvaluateScheduledEndUntilResume() {
        let meeting = event(duration: 600)
        var core = AutoRecordArbiterCore()
        let start = advanceToRecording(&core, event: meeting)
        let afterEnd = meeting.end.addingTimeInterval(5 * 60)

        _ = update(&core, at: start, meetings: [meeting], process: true, recording: true, paused: true)
        XCTAssertEqual(update(&core, at: afterEnd, meetings: [meeting], process: true,
                              recording: true, paused: true), [])
        XCTAssertEqual(core.phase, .recording(meeting))
        // Audio after resume still keeps a meeting running past its scheduled end.
        XCTAssertEqual(update(&core, at: afterEnd.addingTimeInterval(1), meetings: [meeting],
                              process: true, system: true, recording: true), [])
        XCTAssertEqual(update(&core, at: afterEnd.addingTimeInterval(2), meetings: [meeting],
                              process: true, recording: true), [.stopRecording(.scheduledEnd)])
    }

    func testProcessQuitWhilePausedWaitsUntilResume() {
        let meeting = event()
        var core = AutoRecordArbiterCore()
        let start = advanceToRecording(&core, event: meeting)

        XCTAssertEqual(update(&core, at: start.addingTimeInterval(1), meetings: [meeting],
                              recording: true, paused: true), [])
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(300), meetings: [meeting],
                              recording: true, paused: true), [])
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(301), meetings: [meeting],
                              recording: true), [.stopRecording(.processQuit)])
    }

    func testExplicitStopsStillWorkWhilePaused() {
        let meeting = event()
        var core = AutoRecordArbiterCore()
        let start = advanceToRecording(&core, event: meeting)
        _ = update(&core, at: start, meetings: [meeting], process: true, recording: true, paused: true)

        XCTAssertEqual(core.cancel(), [.stopRecording(.cancelled)])

        var disabledCore = AutoRecordArbiterCore()
        advanceToRecording(&disabledCore, event: meeting)
        var disabled = configuration
        disabled.enabled = false
        XCTAssertEqual(update(&disabledCore, at: start, meetings: [meeting], configuration: disabled,
                              process: true, recording: true, paused: true), [.stopRecording(.disabled)])
    }

    func testDisabledMasterToggleShortCircuitsAndStopsActiveAutoRecording() {
        let meeting = event()
        var disabled = configuration
        disabled.enabled = false
        var idle = AutoRecordArbiterCore()
        _ = update(&idle, at: origin, meetings: [meeting], configuration: disabled)
        XCTAssertEqual(idle.phase, .idle)

        var active = AutoRecordArbiterCore()
        let recordingAt = advanceToRecording(&active, event: meeting)
        XCTAssertEqual(
            update(&active, at: recordingAt, meetings: [meeting], configuration: disabled, process: true, recording: true),
            [.stopRecording(.disabled)]
        )
        XCTAssertEqual(active.phase, .stopping(meeting))
        _ = update(&active, at: recordingAt.addingTimeInterval(1), meetings: [meeting], configuration: disabled, recording: false)
        XCTAssertEqual(active.phase, .idle)
    }

    func testProcessEvidenceAllowsNativeAppsAndBrowsersOnlyForMeetOrTeamsLinks() {
        XCTAssertTrue(AudioProcessMonitor.hasConferencingProcess(
            runningBundleIDs: ["us.zoom.xos"],
            joinURL: nil
        ))
        XCTAssertTrue(AudioProcessMonitor.hasConferencingProcess(
            runningBundleIDs: ["com.apple.Safari"],
            joinURL: URL(string: "https://meet.google.com/abc-defg-hij")
        ))
        XCTAssertTrue(AudioProcessMonitor.hasConferencingProcess(
            runningBundleIDs: ["com.google.Chrome"],
            joinURL: URL(string: "https://teams.cloud.microsoft/l/meetup-join/123")
        ))
        XCTAssertTrue(AudioProcessMonitor.hasConferencingProcess(
            runningBundleIDs: ["com.google.Chrome"],
            joinURL: URL(string: "https://app.teams.cloud.microsoft/call")
        ))
        XCTAssertFalse(AudioProcessMonitor.hasConferencingProcess(
            runningBundleIDs: [],
            joinURL: URL(string: "https://teams.cloud.microsoft/l/meetup-join/123")
        ))
        XCTAssertFalse(AudioProcessMonitor.hasConferencingProcess(
            runningBundleIDs: ["com.apple.Safari"],
            joinURL: URL(string: "https://zoom.us/j/123")
        ))
        // Slack usually stays open all day, so it isn't evidence of a scheduled meeting.
        XCTAssertFalse(AudioProcessMonitor.hasConferencingProcess(
            runningBundleIDs: ["com.tinyspeck.slackmacgap"],
            joinURL: URL(string: "https://zoom.us/j/123")
        ))
    }

    func testOlderDocumentDecodesWithoutCalendarMetadata() throws {
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "title": "Old recording",
          "createdAt": "2026-01-02T03:04:05Z",
          "kind": "recording",
          "status": "ready",
          "duration": 1,
          "tracks": [],
          "segments": []
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(ScribeDocument.self, from: Data(json.utf8))

        XCTAssertNil(document.calendarEventID)
        XCTAssertNil(document.calendarEventTitle)
        XCTAssertFalse(document.isAutoRecording)
    }

    func testUnblockedCountdownCancelsWhenMeetingAlreadyEnded() {
        var core = AutoRecordArbiterCore()
        let meeting = event(duration: 600)
        advanceToCountdown(&core, event: meeting)

        // Simulates waking from sleep hours after the meeting ended with startBlocked == false.
        XCTAssertEqual(
            update(&core, at: meeting.end.addingTimeInterval(3_600), meetings: [meeting], process: true, system: true, blocked: false),
            []
        )
        XCTAssertEqual(core.phase, .idle)

        // Even if checked again while still within late-join window, cancelled meeting does not restart.
        var shortCore = AutoRecordArbiterCore()
        let shortMeeting = event(duration: 60)
        advanceToCountdown(&shortCore, event: shortMeeting)
        XCTAssertEqual(
            update(&shortCore, at: shortMeeting.end.addingTimeInterval(1), meetings: [shortMeeting], process: true, system: true, blocked: false),
            []
        )
        XCTAssertEqual(shortCore.phase, .idle)
        XCTAssertEqual(
            update(&shortCore, at: shortMeeting.end.addingTimeInterval(2), meetings: [shortMeeting], process: true, system: true, blocked: false),
            []
        )
        XCTAssertEqual(shortCore.phase, .idle)
    }

    func testWakeResetsAutoRecordSilenceTimer() {
        let meeting = event(duration: 7_200)
        var config = configuration
        config.silenceMinutes = 3
        var core = AutoRecordArbiterCore()
        let start = advanceToRecording(&core, event: meeting, configuration: config)

        // Accumulate 2 minutes of silence before sleep.
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(1), meetings: [meeting], configuration: config, process: true, recording: true), [])
        XCTAssertEqual(update(&core, at: start.addingTimeInterval(120), meetings: [meeting], configuration: config, process: true, recording: true), [])

        // Wake an hour later: sleep wall-clock time must not immediately trigger silence auto-stop.
        core.handleWake()
        let wakeTime = start.addingTimeInterval(3_600)
        XCTAssertEqual(update(&core, at: wakeTime, meetings: [meeting], configuration: config, process: true, recording: true), [])
        XCTAssertEqual(core.phase, .recording(meeting))
        XCTAssertEqual(update(&core, at: wakeTime.addingTimeInterval(179), meetings: [meeting], configuration: config, process: true, recording: true), [])
        XCTAssertEqual(
            update(&core, at: wakeTime.addingTimeInterval(180), meetings: [meeting], configuration: config, process: true, recording: true),
            [.stopRecording(.silence)]
        )
        XCTAssertEqual(core.lastStopReason, .silence)
    }

    @MainActor
    func testCancelDuringStartupStopsRecordingAndDoesNotWedge() async throws {
        let suiteName = "AutoRecordArbiterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let library = LibraryStore(baseURL: tempDir)
        let queue = TranscriptionQueue()
        let driver = SuspendedStartCaptureDriver()
        let session = RecordingSession(
            dependencies: RecordingSessionDependencies(
                makeCapture: { driver },
                availableDiskCapacity: { _ in 10_000_000_000 },
                audioDuration: { _ in 1 },
                enqueue: { _, _ in }
            ),
            defaults: defaults
        )
        let calendarSync = CalendarSync(defaults: defaults)
        let arbiter = AutoRecordArbiter()
        arbiter.configure(
            calendarSync: calendarSync,
            recording: session,
            library: library,
            queue: queue,
            startBlocked: { false },
            callPresence: { _ in nil }
        )

        // Enable flag directly on defaults (avoids EventKit prompt) so finish checks core.phase == .stopping.
        defaults.set(true, forKey: CalendarSync.autoRecordEnabledKey)
        let meeting = event()
        advanceToRecording(&arbiter.core, event: meeting)
        arbiter.run([.startRecording(meeting)])

        // Wait until RecordingSession is suspended inside capture.start().
        await driver.waitUntilStartEntered()
        XCTAssertTrue(arbiter.startInProgress)
        XCTAssertFalse(session.isRecording)

        // Cancel while startAutoRecording is still in flight.
        arbiter.handleNotificationAction(
            identifier: AutoRecordArbiter.cancelActionIdentifier,
            userInfo: ["eventID": meeting.eventID]
        )
        XCTAssertEqual(arbiter.phase, .stopping(meeting))
        XCTAssertEqual(arbiter.core.lastStopReason, .cancelled)
        XCTAssertEqual(driver.stopAudioCalls, 0)

        // Let capture.start() complete so RecordingSession transitions to isRecording == true.
        driver.resumeStart()

        // Wait for the startup Task and recording finalization to finish.
        for _ in 0..<100 where arbiter.startInProgress {
            try await Task.sleep(for: .milliseconds(5))
        }
        await session.waitForFinalization()

        XCTAssertFalse(arbiter.startInProgress)
        XCTAssertEqual(driver.stopAudioCalls, 1)
        XCTAssertFalse(session.isRecording)

        arbiter.tick()
        XCTAssertEqual(arbiter.phase, .idle)
    }

    @MainActor
    func testTransientMeteringErrorsResetForRetryWithoutSuspendingAutoRecord() throws {
        let suiteName = "AutoRecordArbiterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let calendarSync = CalendarSync(defaults: defaults)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let library = LibraryStore(baseURL: tempDir)
        let queue = TranscriptionQueue()
        let session = RecordingSession(defaults: defaults)
        let arbiter = AutoRecordArbiter()
        arbiter.configure(
            calendarSync: calendarSync,
            recording: session,
            library: library,
            queue: queue,
            startBlocked: { false },
            callPresence: { _ in nil }
        )

        let meeting = event()
        for transientError in [SystemAudioTap.TapError.configurationChanged, SystemAudioTap.TapError.ambiguousInput] {
            var core = AutoRecordArbiterCore()
            _ = update(&core, at: origin, meetings: [meeting])
            _ = update(&core, at: origin, meetings: [meeting], process: true)
            XCTAssertEqual(core.phase, .confirming(meeting))
            arbiter.core = core
            arbiter.meteringStarter = { _, _ in throw transientError }
            arbiter.run([.startMetering])

            XCTAssertEqual(arbiter.phase, .armed(meeting))
            XCTAssertNil(arbiter.lastProblem)
            XCTAssertNil(calendarSync.autoRecordProblem)
        }

        // Non-transient OSStatus errors still suspend auto-record and report a permission failure.
        var core = AutoRecordArbiterCore()
        _ = update(&core, at: origin, meetings: [meeting])
        _ = update(&core, at: origin, meetings: [meeting], process: true)
        arbiter.core = core
        arbiter.meteringStarter = { _, _ in throw SystemAudioTap.TapError.osStatus("create tap", -1) }
        arbiter.run([.startMetering])

        XCTAssertEqual(arbiter.phase, .idle)
        XCTAssertNotNil(arbiter.lastProblem)
        XCTAssertNotNil(calendarSync.autoRecordProblem)
    }

    @MainActor
    func testMeteringActivityExpiresAfterStaleInterval() {
        let arbiter = AutoRecordArbiter()
        arbiter.recordMeteringLevel(0.5, at: origin)
        XCTAssertTrue(arbiter.systemAudioActive)

        arbiter.expireStaleMeteringActivity(at: origin.addingTimeInterval(0.4))
        XCTAssertTrue(arbiter.systemAudioActive)

        arbiter.expireStaleMeteringActivity(at: origin.addingTimeInterval(0.6))
        XCTAssertFalse(arbiter.systemAudioActive)
    }

    private func update(
        _ core: inout AutoRecordArbiterCore,
        at date: Date,
        meetings: [AutoRecordEvent],
        configuration: AutoRecordConfiguration? = nil,
        process: Bool = false,
        system: Bool = false,
        mic: Bool = false,
        recording: Bool = false,
        paused: Bool = false,
        blocked: Bool = false
    ) -> [AutoRecordCommand] {
        core.update(
            now: date,
            meetings: meetings,
            configuration: configuration ?? self.configuration,
            processRunning: process,
            systemAudioActive: system,
            micAudioActive: mic,
            recordingActive: recording,
            isPaused: paused,
            startBlocked: blocked
        )
    }
}

@MainActor
private final class SuspendedStartCaptureDriver: RecordingCaptureDriving {
    var hasMicrophone = true
    var hasSystemAudio = true
    var stopAudioCalls = 0
    private var startEntered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?

    func requestMicrophonePermission() async -> Bool { true }
    func prepareVideo(_ mode: VideoCaptureMode) async throws {}

    func start(
        mode: RecordingMode,
        folder: URL,
        processes: [UInt32]?,
        clock: RecordingClock,
        muteSyncApplication: RecordingApplication?,
        onMuteState: @escaping @Sendable (MeetingMuteObservation) -> Void,
        onError: @escaping @Sendable (String) -> Void,
        onWarning: @escaping @Sendable (String) -> Void,
        onMicLevel: @escaping @Sendable (Float) -> Void,
        onSystemLevel: @escaping @Sendable (Float) -> Void,
        onFirstVideoFrame: @escaping @Sendable (TimeInterval) -> Void
    ) async throws {
        startEntered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        await withCheckedContinuation { continuation in
            startContinuation = continuation
        }
    }

    func waitUntilStartEntered() async {
        if startEntered { return }
        await withCheckedContinuation { continuation in
            enteredWaiter = continuation
        }
    }

    func resumeStart() {
        startContinuation?.resume()
        startContinuation = nil
    }

    func updateProcesses(_ processes: [UInt32]) throws {}
    func setPaused(_ paused: Bool) {}
    func stopAudio() { stopAudioCalls += 1 }
    func stopVideo() async throws -> RecordingVideoStopResult? { nil }
    func cancelStart() async { resumeStart() }
    func close() {}
}

import Foundation

extension MeetingMuteObservation {
    func effectiveState(at time: TimeInterval) -> MeetingMuteState {
        let readStart = readStartedAt ?? observedAt
        guard time.isFinite, observedAt.isFinite, readStart.isFinite, readStart <= observedAt,
              time >= observedAt, time - readStart <= MeetingMicrophoneGate.maximumObservationGap else {
            return .unavailable("The meeting microphone state is no longer available.")
        }
        if state == .unmuted, contextID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return .unavailable("The meeting could not be identified.")
        }
        return state
    }
}

/// Serializes native Accessibility reads away from capture and the main actor.
/// Stopping invalidates an in-flight read before it can authorize more audio.
final class MeetingMuteMonitor: @unchecked Sendable {
    private let application: RecordingApplication
    private let reader: any MeetingMuteReading
    private let gate: MeetingMicrophoneGate
    private let onUpdate: @Sendable (MeetingMuteObservation) -> Void
    private let queue = DispatchQueue(label: "Kleio.MeetingMute", qos: .userInitiated)
    private let lock = NSLock()
    private var active = true
    private var started = false
    private var reading = false
    private var needsRelease = false
    private var timer: DispatchSourceTimer?

    init(application: RecordingApplication, reader: any MeetingMuteReading = MeetingMuteReader(),
         gate: MeetingMicrophoneGate, onUpdate: @escaping @Sendable (MeetingMuteObservation) -> Void) {
        self.application = application
        self.reader = reader
        self.gate = gate
        self.onUpdate = onUpdate
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard active, timer == nil else { return }
        started = true
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.2, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.poll() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        lock.lock()
        let wasActive = active
        active = false
        let wasStarted = started
        timer?.cancel()
        timer = nil
        let shouldReleaseNow = wasActive && !wasStarted && !reading
        if wasActive && !shouldReleaseNow {
            needsRelease = true
        }
        lock.unlock()

        if shouldReleaseNow {
            reader.releaseAccessibility()
        } else if wasActive && wasStarted {
            queue.async { self.releaseIfNeeded() }
        }
    }

    // Called on the serial queue in production, directly with fake readers in tests.
    func poll() {
        lock.lock()
        guard active else {
            lock.unlock()
            return
        }
        reading = true
        lock.unlock()

        let observation = reader.read(application: application)

        lock.lock()
        reading = false
        guard active else {
            let shouldRelease = needsRelease
            needsRelease = false
            lock.unlock()
            if shouldRelease { reader.releaseAccessibility() }
            return
        }
        gate.record(state: observation.state, contextID: observation.contextID, at: observation.observedAt,
                    readStartedAt: observation.readStartedAt)
        onUpdate(observation)
        lock.unlock()
    }

    private func releaseIfNeeded() {
        lock.lock()
        let shouldRelease = needsRelease && !reading
        if shouldRelease { needsRelease = false }
        lock.unlock()
        if shouldRelease { reader.releaseAccessibility() }
    }

    deinit { timer?.cancel() }
}

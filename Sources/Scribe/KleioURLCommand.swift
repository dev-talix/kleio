import AppKit

/// A command carried by a `kleio://` URL, so other apps and launchers can drive recording without the UI.
enum KleioURLCommand: Equatable {
    case startRecording(RecordingMode)
    case stopRecording
    case toggleRecording(RecordingMode)
    case open

    static let scheme = "kleio"

    /// Whether executing this command requires explicit opt-in or interactive user approval.
    var requiresAuthorization: Bool {
        switch self {
        case .startRecording, .stopRecording, .toggleRecording:
            return true
        case .open:
            return false
        }
    }

    var actionDescription: String {
        switch self {
        case .startRecording(.meeting):
            return "start a meeting recording (microphone and system audio)"
        case .startRecording(.systemOnly):
            return "start a system audio recording"
        case .startRecording(.microphoneOnly):
            return "start a microphone recording"
        case .stopRecording:
            return "stop the current recording"
        case .toggleRecording(.meeting):
            return "toggle a meeting recording (microphone and system audio)"
        case .toggleRecording(.systemOnly):
            return "toggle a system audio recording"
        case .toggleRecording(.microphoneOnly):
            return "toggle a microphone recording"
        case .open:
            return "open Kleio"
        }
    }

    /// Accepted shapes:
    /// `kleio://record/start?mode=meeting|system|mic`, `kleio://record/stop`,
    /// `kleio://record/toggle?mode=…`, `kleio://open`.
    static func parse(_ url: URL) -> KleioURLCommand? {
        guard url.scheme?.lowercased() == scheme, let host = url.host?.lowercased() else { return nil }
        let pathSegments = url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
        // An absent mode means meeting; a misspelt one must not start the wrong recording.
        guard let mode = recordingMode(from: url) else { return nil }
        switch (host, pathSegments) {
        case ("record", ["start"]): return .startRecording(mode)
        case ("record", ["stop"]): return .stopRecording
        case ("record", ["toggle"]): return .toggleRecording(mode)
        case ("open", []): return .open
        default: return nil
        }
    }

    private static func recordingMode(from url: URL) -> RecordingMode? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let modeItems = items.filter { $0.name.lowercased() == "mode" }
        guard let modeItem = modeItems.first else { return .meeting }
        guard let raw = modeItem.value?.lowercased() else { return nil }
        switch raw {
        case "meeting": return .meeting
        case "system", "systemonly": return .systemOnly
        case "mic", "microphone", "microphoneonly": return .microphoneOnly
        default: return nil
        }
    }
}

@MainActor
struct KleioURLCommandHandler {
    static let urlCommandsEnabledKey = "urlCommandsEnabled"

    let recording: RecordingSession
    let library: LibraryStore
    let queue: TranscriptionQueue
    let appState: AppState
    let defaults: UserDefaults
    let authorize: (KleioURLCommand) -> Bool

    init(
        recording: RecordingSession,
        library: LibraryStore,
        queue: TranscriptionQueue,
        appState: AppState,
        defaults: UserDefaults = .standard,
        authorize: ((KleioURLCommand) -> Bool)? = nil
    ) {
        self.recording = recording
        self.library = library
        self.queue = queue
        self.appState = appState
        self.defaults = defaults
        self.authorize = authorize ?? { command in
            Self.defaultAuthorize(command, defaults: defaults)
        }
    }

    @discardableResult
    func handle(_ command: KleioURLCommand) -> Bool {
        if command.requiresAuthorization {
            guard authorize(command) else { return false }
        }
        switch command {
        case .startRecording(let mode):
            start(mode)
        case .stopRecording:
            stop()
        case .toggleRecording(let mode):
            if recording.isRecording { stop() } else { start(mode) }
        case .open:
            NSApp?.activate(ignoringOtherApps: true)
        }
        return true
    }

    static func defaultAuthorize(
        _ command: KleioURLCommand,
        defaults: UserDefaults = .standard,
        prompt: @MainActor (KleioURLCommand) -> (allowed: Bool, alwaysAllow: Bool) = presentAuthorizationAlert
    ) -> Bool {
        guard command.requiresAuthorization else { return true }
        if defaults.bool(forKey: urlCommandsEnabledKey) {
            return true
        }
        let decision = prompt(command)
        if decision.allowed && decision.alwaysAllow {
            defaults.set(true, forKey: urlCommandsEnabledKey)
        }
        return decision.allowed
    }

    private static func presentAuthorizationAlert(for command: KleioURLCommand) -> (allowed: Bool, alwaysAllow: Bool) {
        NSApp?.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Allow external Kleio command?"
        alert.informativeText = "Another app or link asked Kleio to \(command.actionDescription). Only allow this if you initiated the request."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Always allow kleio:// URL commands"
        let response = alert.runModal()
        let allowed = response == .alertFirstButtonReturn
        let alwaysAllow = alert.suppressionButton?.state == .on
        return (allowed, alwaysAllow)
    }

    private func start(_ mode: RecordingMode) {
        // Busy covers starting, finishing, and a pending save; a second start would be dropped anyway.
        guard !recording.isBusy else { return }
        Task {
            await recording.startUsingPreferences(mode: mode, library: library)
            if let id = recording.activeDocumentID { appState.select(document: id) }
        }
    }

    private func stop() {
        guard recording.isRecording, !recording.isStarting else { return }
        recording.stop(library: library, queue: queue)
    }
}

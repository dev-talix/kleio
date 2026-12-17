import Foundation
import WhisperKit

/// Loads a local model and transcribes audio files into timestamped
/// segments. Whisper models run through WhisperKit (argmaxinc/whisperkit-coreml
/// registry); Parakeet models run through `ParakeetTranscriber`. Proven core
/// adapted from Flo.
actor Transcriber {
    enum TranscriberError: Error, LocalizedError {
        case notLoaded
        case cancelled

        var errorDescription: String? {
            switch self {
            case .notLoaded: return "The transcription model isn't ready. Check the download in Settings → Models and try again."
            case .cancelled: return "Transcription was cancelled."
            }
        }
    }

    private var whisperKit: WhisperKit?
    private var parakeet: ParakeetTranscriber?
    private(set) var loadedModel: String?
    private var loadGeneration = 0
    private var vocabularyTerms: [String]?
    private var vocabularyTokens: [Int]?
    /// Read by WhisperKit's synchronous early-stop callback, which runs
    /// off-actor — hence a lock-guarded flag rather than actor state.
    private let cancelFlag = CancelFlag()

    var isLoaded: Bool { whisperKit != nil || parakeet != nil }

    /// Minutes without a load or transcription before the model is released
    /// to free memory. 0 keeps it loaded. The next `load(model:)` reloads it.
    static let idleUnloadMinutesKey = "unloadIdleModelMinutes"
    static let defaultIdleUnloadMinutes = 10

    private let idleDelay: @Sendable () -> TimeInterval?
    private var idleUnload: Task<Void, Never>?
    private var idleToken = 0
    private var activeTranscriptions = 0

    init(idleDelay: @escaping @Sendable () -> TimeInterval? = { Transcriber.configuredIdleDelay() }) {
        self.idleDelay = idleDelay
    }

    nonisolated static func configuredIdleDelay() -> TimeInterval? {
        let minutes = UserDefaults.standard.object(forKey: idleUnloadMinutesKey) as? Int ?? defaultIdleUnloadMinutes
        return minutes > 0 ? TimeInterval(minutes) * 60 : nil
    }

    /// Names and correction targets that Whisper should treat as prior text.
    /// Passing nil removes the bias.
    func setVocabulary(_ terms: [String]?) {
        vocabularyTerms = terms
        refreshVocabularyTokens()
    }

    /// Loads (and if needed downloads) the given model. Safe to call again
    /// with a different model name: the previous pipeline keeps serving until
    /// the replacement is ready, so a failed load never strands the app.
    func load(model: String) async throws {
        cancelIdleUnload()
        defer { scheduleIdleUnload() }
        try Task.checkCancellation()
        if loadedModel == model, isLoaded { return }
        loadGeneration += 1
        let generation = loadGeneration

        if ParakeetTranscriber.isParakeet(model) {
            let engine = try await ParakeetTranscriber.load(model: model)
            guard generation == loadGeneration else { return }
            parakeet = engine
            whisperKit = nil
        } else {
            // Without an explicit folder WhisperKit queries the remote catalog even on a cache hit.
            let folder = ModelManager.cachedWhisperFolder(for: model)
            let config = WhisperKitConfig(model: model, downloadBase: ModelManager.downloadBase,
                                          modelFolder: folder?.path, load: true, download: folder == nil)
            let pipe = try await WhisperKit(config)

            // The actor is reentrant across that await: last requested load wins.
            guard generation == loadGeneration else { return }
            whisperKit = pipe
            parakeet = nil
        }
        loadedModel = model
        refreshVocabularyTokens()
        try Task.checkCancellation()
    }

    nonisolated func cancelCurrent() {
        cancelFlag.set()
    }

    /// Transcribes an audio file (any AVFoundation-readable format) into
    /// timestamped segments. `onProgress` receives 0…1 completion estimates
    /// plus the latest decoded text for live preview.
    func transcribe(
        file url: URL,
        source: AudioSource,
        language: String?,
        translate: Bool,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [TranscriptSegment] {
        cancelIdleUnload()
        activeTranscriptions += 1
        defer {
            activeTranscriptions -= 1
            scheduleIdleUnload()
        }
        try Task.checkCancellation()
        if let parakeet, let loadedModel {
            return try await transcribe(file: url, with: parakeet, model: loadedModel, source: source,
                                        language: language, translate: translate, onProgress: onProgress)
        }
        guard let whisperKit else { throw TranscriberError.notLoaded }
        try Task.checkCancellation()
        cancelFlag.clear()

        // The queue already owns the configured ReplacementStore. Reading the
        // saved terms here keeps the prompt current without changing its API.
        setVocabulary(ReplacementStore.vocabularyTerms())

        var options = Self.decodingOptions(language: language, translate: translate, model: loadedModel)
        options.promptTokens = vocabularyTokens

        let duration = audioDuration(of: url)
        let flag = cancelFlag
        let engineProgress = whisperKit.progress
        let initialProgress = engineProgress.fractionCompleted
        let callback: TranscriptionCallback = { progress in
            // The engine tracks completed audio windows. Timestamp tokens in
            // provisional text restart in each window and cannot measure file progress.
            onProgress?(min(1, max(0, engineProgress.fractionCompleted - initialProgress)),
                        Transcriber.stripSpecialTokens(from: progress.text))
            // Returning false stops decoding early (cancellation).
            return flag.isSet ? false : nil
        }

        let results = try await whisperKit.transcribe(
            audioPath: url.path,
            decodeOptions: options,
            callback: callback
        )
        if cancelFlag.isSet { throw TranscriberError.cancelled }
        try Task.checkCancellation()

        return Self.segments(from: results, source: source, duration: Self.boundedDuration(duration))
    }

    private func cancelIdleUnload() {
        idleUnload?.cancel()
        idleUnload = nil
        idleToken += 1
    }

    /// The token makes a timer that already woke up harmless after any later
    /// load or transcription.
    private func scheduleIdleUnload() {
        cancelIdleUnload()
        guard isLoaded, let delay = idleDelay() else { return }
        let token = idleToken
        idleUnload = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.unloadIfIdle(token)
        }
    }

    private func unloadIfIdle(_ token: Int) {
        guard token == idleToken, activeTranscriptions == 0, let model = loadedModel else { return }
        whisperKit = nil
        parakeet = nil
        loadedModel = nil
        vocabularyTokens = nil
        idleUnload = nil
        DiagLog.log("unloaded idle transcription model %@", model)
    }

    /// Parakeet decoding runs in a child task so `cancelCurrent()` and a
    /// cancelled caller both stop it between chunks. Like the Whisper path,
    /// it expects one transcription at a time per `Transcriber`; the queue
    /// is serial.
    private func transcribe(
        file url: URL,
        with engine: ParakeetTranscriber,
        model: String,
        source: AudioSource,
        language: String?,
        translate: Bool,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async throws -> [TranscriptSegment] {
        let selectedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        try ParakeetTranscriber.validate(model: model, language: selectedLanguage, translate: translate)
        try Task.checkCancellation()
        cancelFlag.clear()
        let duration = audioDuration(of: url)
        let progress = onProgress.map { report in { @Sendable (fraction: Double) in report(fraction, "") } }
        let work = Task {
            try await engine.transcribe(file: url, source: source, language: selectedLanguage,
                                        duration: duration, onProgress: progress)
        }
        cancelFlag.onSet { work.cancel() }
        defer { cancelFlag.onSet(nil) }
        do {
            let segments = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            // Match the Whisper path: a cancel after the last chunk still wins.
            if cancelFlag.isSet { throw TranscriberError.cancelled }
            return segments
        } catch {
            if cancelFlag.isSet || error is CancellationError { throw TranscriberError.cancelled }
            throw error
        }
    }

    nonisolated static func decodingOptions(language: String?, translate: Bool, model: String?) -> DecodingOptions {
        let selectedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLanguage = selectedLanguage.flatMap { $0.isEmpty ? nil : $0 }
            ?? (model?.hasSuffix(".en") == true ? "en" : nil)
        return DecodingOptions(
            task: translate ? .translate : .transcribe,
            language: resolvedLanguage,
            temperature: 0,
            detectLanguage: resolvedLanguage == nil,
            wordTimestamps: true
        )
    }

    private func refreshVocabularyTokens() {
        guard let whisperKit, let tokenizer = whisperKit.tokenizer else {
            vocabularyTokens = nil
            return
        }
        let terms = (vocabularyTerms ?? []).filter { !$0.isEmpty }
        guard !terms.isEmpty else {
            vocabularyTokens = nil
            return
        }
        let tokens = tokenizer.encode(text: " Glossary: \(terms.joined(separator: ", ")).")
        vocabularyTokens = tokens.isEmpty ? nil : Array(tokens.prefix(96))
    }

    nonisolated static func boundedDuration(_ duration: TimeInterval) -> TimeInterval? {
        duration.isFinite && duration > 0 ? duration : nil
    }

    nonisolated static func segments(
        from results: [TranscriptionResult], source: AudioSource, duration: TimeInterval? = nil
    ) -> [TranscriptSegment] {
        if let duration, !duration.isFinite || duration <= 0 { return [] }
        var out: [TranscriptSegment] = []
        for result in results {
            for seg in result.segments {
                guard let interval = boundedInterval(start: seg.start, end: seg.end, duration: duration) else { continue }
                var text = stripSpecialTokens(from: seg.text)
                var rejectedWords = false
                let words = seg.words?.compactMap { word -> TranscriptWord? in
                    let clean = stripSpecialTokens(from: word.word)
                    guard !clean.isEmpty else { return nil }
                    guard let timing = boundedInterval(start: word.start, end: word.end, duration: duration) else {
                        rejectedWords = true
                        return nil
                    }
                    // Keep the leading space Whisper uses to join words.
                    let prefix = String(word.word.prefix(while: { $0.isWhitespace }))
                    return TranscriptWord(start: timing.start, end: timing.end,
                                          text: prefix + clean, probability: word.probability)
                }
                if rejectedWords {
                    // Removing timestamps must also remove the rejected words
                    // from the displayed text, including padded tail speech.
                    text = (words ?? []).map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard !text.isEmpty else { continue }
                out.append(TranscriptSegment(
                    start: interval.start,
                    end: interval.end,
                    text: text,
                    source: source,
                    words: words
                ))
            }
        }
        return out
    }

    private nonisolated static func boundedInterval(
        start: Float, end: Float, duration: TimeInterval?
    ) -> (start: TimeInterval, end: TimeInterval)? {
        let start = TimeInterval(start)
        let end = TimeInterval(end)
        guard start.isFinite, end.isFinite, end >= start,
              end > 0 || start == 0,
              duration.map({ start < $0 }) ?? true else { return nil }
        return (max(0, start), min(end, duration ?? end))
    }

    /// Whisper emits inline special tokens like <|startoftranscript|> and
    /// timestamp tokens <|0.00|>, plus bracketed noise markers.
    nonisolated static func stripSpecialTokens(from text: String) -> String {
        var result = text
        let patterns = [
            "<\\|[^|]*\\|>",
            "\\[[A-Z_ ]+\\]",
            "(?i)\\((?:music|laughs|laughter|applause|noise|silence|inaudible|coughs)\\)",
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return result
            .replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Lock-guarded bool readable from WhisperKit's synchronous callback thread.
/// An optional handler also cancels work that can't poll the flag.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var handler: (@Sendable () -> Void)?

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        let cancel = handler
        lock.unlock()
        cancel?()
    }

    /// Runs `cancel` on the next `set()`, or now if the flag is already set.
    func onSet(_ cancel: (@Sendable () -> Void)?) {
        lock.lock()
        handler = cancel
        let fire = value
        lock.unlock()
        if fire { cancel?() }
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        value = false
    }
}

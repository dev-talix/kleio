import Foundation
import SwiftUI
import WhisperKit

enum TranscriptionModelEngine: String, CaseIterable {
    case parakeet, whisper

    var title: String {
        switch self {
        case .parakeet: return "Parakeet"
        case .whisper: return "Whisper"
        }
    }

    var summary: String {
        switch self {
        case .parakeet: return "NVIDIA Parakeet through FluidAudio. Many times faster than Whisper, with punctuation. No vocabulary hints or translation."
        case .whisper: return "OpenAI Whisper through WhisperKit. Widest language coverage, vocabulary hints, and translation to English."
        }
    }
}

/// One entry in the curated model catalog.
struct TranscriptionModelInfo: Identifiable, Hashable {
    let variant: String
    let engine: TranscriptionModelEngine
    let displayName: String
    let detail: String
    let approxSizeMB: Int
    var id: String { variant }

    var sizeString: String {
        approxSizeMB >= 1000
            ? String(format: "%.1f GB", Double(approxSizeMB) / 1000)
            : "\(approxSizeMB) MB"
    }
}

/// Downloads, deletes, and selects transcription models. WhisperKit models
/// live in ~/Library/Application Support/Scribe/models/argmaxinc/whisperkit-coreml/
/// and Parakeet models in .../Scribe/models/FluidAudio/.
/// (~/Documents is deliberately avoided: iCloud "Optimize Mac Storage" can
/// evict model files into dataless stubs — the mysterious-failure lesson
/// learned in Flo.)
@MainActor
final class ModelManager: ObservableObject {
    nonisolated static let downloadBase: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Scribe", isDirectory: true)
    }()

    nonisolated static let modelsFolder = downloadBase.appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)

    nonisolated static let catalog: [TranscriptionModelInfo] = [
        parakeet("parakeet-tdt-0.6b-v3", "Parakeet v3", "Fastest, high accuracy · 25 European languages", 485),
        parakeet("parakeet-tdt-0.6b-v2", "Parakeet v2 (English)", "Fastest, best Parakeet accuracy for English", 465),
        parakeet("parakeet-tdt-ctc-110m", "Parakeet 110M (English)", "Smallest Parakeet model · English only", 230),
        parakeet("parakeet-tdt-0.6b-ja", "Parakeet (Japanese)", "Fast · Japanese only", 625),
        whisper("openai_whisper-tiny", "Tiny", "Fastest, lowest accuracy · multilingual", 80),
        whisper("openai_whisper-tiny.en", "Tiny (English)", "Fastest, lowest accuracy · English only", 80),
        whisper("openai_whisper-base", "Base", "Fast · multilingual", 150),
        whisper("openai_whisper-base.en", "Base (English)", "Fast · English only", 150),
        whisper("openai_whisper-small_216MB", "Small (compressed)", "Good balance, smaller download · multilingual", 217),
        whisper("openai_whisper-small", "Small", "Good balance · multilingual", 490),
        whisper("openai_whisper-small.en_217MB", "Small (English, compressed)", "Good balance, smaller download · English only", 218),
        whisper("openai_whisper-small.en", "Small (English)", "Good balance · English only", 490),
        whisper("openai_whisper-medium", "Medium", "High accuracy, slower · multilingual", 1500),
        whisper("openai_whisper-medium.en", "Medium (English)", "High accuracy, slower · English only", 1500),
        whisper("openai_whisper-large-v3_947MB", "Large v3 (compressed)", "Best accuracy, slowest, smaller download · multilingual", 948),
        whisper("openai_whisper-large-v3", "Large v3", "Best accuracy, slowest · multilingual", 3100),
        whisper("openai_whisper-large-v3-v20240930_626MB", "Large v3 Turbo (compressed)", "Near-best accuracy, much faster, smaller download · multilingual", 627),
        whisper("openai_whisper-large-v3-v20240930", "Large v3 Turbo", "Near-best accuracy, much faster · multilingual", 1600),
        whisper("openai_whisper-large-v3-v20240930_turbo", "Large v3 Turbo (Argmax build)", "Large v3 Turbo with Argmax's faster encoder · multilingual", 1640),
        whisper("distil-whisper_distil-large-v3_594MB", "Distil Large v3 (compressed)", "Large-class accuracy at small-class speed, smaller download · English only", 595),
        whisper("distil-whisper_distil-large-v3", "Distil Large v3", "Large-class accuracy at small-class speed · English only", 1500),
    ]

    nonisolated static func info(for variant: String) -> TranscriptionModelInfo? {
        catalog.first { $0.variant == variant }
    }

    nonisolated static func displayName(for variant: String) -> String {
        info(for: variant)?.displayName ?? variant
    }

    private nonisolated static func parakeet(_ variant: String, _ name: String, _ detail: String, _ sizeMB: Int) -> TranscriptionModelInfo {
        TranscriptionModelInfo(variant: variant, engine: .parakeet, displayName: name, detail: detail, approxSizeMB: sizeMB)
    }

    private nonisolated static func whisper(_ variant: String, _ name: String, _ detail: String, _ sizeMB: Int) -> TranscriptionModelInfo {
        TranscriptionModelInfo(variant: variant, engine: .whisper, displayName: name, detail: detail, approxSizeMB: sizeMB)
    }

    @Published private(set) var downloadedVariants: Set<String> = []
    @Published private(set) var downloadProgress: [String: Double] = [:]
    @Published private(set) var downloadErrors: [String: String] = [:]
    private var activeDownloadTokens: [String: UUID] = [:]
    @Published var selectedVariant: String {
        didSet { UserDefaults.standard.set(selectedVariant, forKey: "selectedModel") }
    }

    init() {
        selectedVariant = UserDefaults.standard.string(forKey: "selectedModel") ?? "openai_whisper-small.en"
        Self.seedFromFloIfAvailable()
        refresh()
        // If the stored selection was deleted on disk, fall back to any
        // downloaded model rather than forcing a surprise download.
        if !downloadedVariants.contains(selectedVariant), let fallback = fallbackVariant() {
            selectedVariant = fallback
        }
    }

    /// A downloaded model from the same engine first, so a Whisper user
    /// keeps translation and vocabulary hints, then Whisper, in catalog
    /// order. Seeding can add Parakeet models the user never chose.
    private func fallbackVariant() -> String? {
        let engine = Self.info(for: selectedVariant)?.engine ?? .whisper
        let ordered = Self.catalog.filter { $0.engine == engine } + Self.catalog.filter { $0.engine == .whisper }
        return ordered.map(\.variant).first(where: downloadedVariants.contains)
            ?? downloadedVariants.sorted().first
    }

    private nonisolated static func hasData(_ file: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber else { return false }
        return size.intValue > 0
    }

    nonisolated static func isWhisperModelComplete(at directory: URL) -> Bool {
        guard hasData(directory.appendingPathComponent("config.json")) else { return false }
        return ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy { component in
            let folder = directory.appendingPathComponent(component + ".mlmodelc")
            return hasData(folder.appendingPathComponent("coremldata.bin"))
                && hasData(folder.appendingPathComponent("model.mil"))
                && hasData(folder.appendingPathComponent("weights/weight.bin"))
        }
    }

    nonisolated static func cachedWhisperFolder(for variant: String, in root: URL = modelsFolder) -> URL? {
        guard variant.isSafeFileName else { return nil }
        let folder = root.appendingPathComponent(variant, isDirectory: true)
        return isWhisperModelComplete(at: folder) ? folder : nil
    }

    nonisolated static func hasTokenizer(for variant: String, folder: URL, base: URL = downloadBase) -> Bool {
        guard let tokenizer = tokenizerVariant(for: variant) else { return true }
        let hub = base.appendingPathComponent("models/openai/whisper-\(tokenizer.description)")
        return [hub, base, folder].contains { location in
            hasData(location.appendingPathComponent("tokenizer.json"))
                && (hasData(location.appendingPathComponent("tokenizer_config.json"))
                    || hasData(location.appendingPathComponent("config.json")))
        }
    }

    func refresh(loadedVariant: String? = nil) {
        if let loadedVariant { downloadErrors[loadedVariant] = nil }
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: Self.modelsFolder.path)) ?? []
        let installed = Set(contents.filter { name in
            guard let folder = Self.cachedWhisperFolder(for: name) else { return false }
            return Self.hasTokenizer(for: name, folder: folder)
        }).union(Self.catalog.filter { $0.engine == .parakeet && ParakeetTranscriber.isDownloaded($0.variant) }.map(\.variant))
        downloadedVariants = installed.subtracting(activeDownloadTokens.keys).subtracting(downloadErrors.keys)
    }

    func isDownloaded(_ variant: String) -> Bool {
        downloadedVariants.contains(variant)
    }

    /// An import during setup should use the user's first download, even if it is still running.
    func modelForTranscription() async throws -> String {
        guard !isDownloaded(selectedVariant), !downloadProgress.isEmpty else { return selectedVariant }
        for await progress in $downloadProgress.values {
            try Task.checkCancellation()
            if isDownloaded(selectedVariant) { return selectedVariant }
            if progress.isEmpty { break }
        }
        try Task.checkCancellation()
        throw Transcriber.TranscriberError.notLoaded
    }

    nonisolated static func tokenizerVariant(for variant: String) -> ModelVariant? {
        guard info(for: variant)?.engine == .whisper else { return nil }
        if variant.contains("large-v3") { return .largev3 }
        let name = variant.dropFirst("openai_whisper-".count).prefix { $0 != "_" }
        return ModelVariant.allCases.first { $0.description == name }
    }

    func download(_ variant: String) async {
        await runDownload(variant) { reportProgress in
            if ParakeetTranscriber.isParakeet(variant) {
                try await ParakeetTranscriber.download(variant, progress: reportProgress)
            } else {
                let folder: URL
                if let cached = Self.cachedWhisperFolder(for: variant) {
                    folder = cached
                } else {
                    folder = try await WhisperKit.download(
                        variant: variant, downloadBase: Self.downloadBase, from: "argmaxinc/whisperkit-coreml",
                        progressCallback: { reportProgress($0.fractionCompleted) }
                    )
                }
                // WhisperKit normally fetches the tokenizer on first transcription, which may be offline.
                if let tokenizer = Self.tokenizerVariant(for: variant) {
                    _ = try await ModelUtilities.loadTokenizer(for: tokenizer, tokenizerFolder: Self.downloadBase,
                                                              additionalSearchPaths: [folder])
                }
            }
        }
    }

    func runDownload(
        _ variant: String,
        operation: (@escaping @Sendable (Double) -> Void) async throws -> Void
    ) async {
        guard activeDownloadTokens[variant] == nil else { return }
        let token = UUID()
        activeDownloadTokens[variant] = token
        downloadErrors[variant] = nil
        downloadProgress[variant] = 0
        do {
            try await operation { [weak self] fraction in
                Task { @MainActor in
                    self?.updateDownloadProgress(fraction, for: variant, token: token)
                }
            }
        } catch {
            downloadErrors[variant] = error.localizedDescription
            DiagLog.log("model download failed for %@: %@", variant, error.localizedDescription)
        }
        activeDownloadTokens[variant] = nil
        refresh()
        defer { downloadProgress[variant] = nil }
        guard downloadErrors[variant] == nil else { return }
        if !isDownloaded(variant) {
            downloadErrors[variant] = "Some model files are missing. Try downloading again."
        } else if !isDownloaded(selectedVariant) {
            selectedVariant = variant
        }
    }

    private func updateDownloadProgress(_ fraction: Double, for variant: String, token: UUID) {
        guard activeDownloadTokens[variant] == token else { return }
        guard fraction.isFinite else { return }
        downloadProgress[variant] = min(1, max(0, fraction))
    }

    func delete(_ variant: String) {
        if ParakeetTranscriber.isParakeet(variant) {
            ParakeetTranscriber.delete(variant)
        } else {
            try? FileManager.default.removeItem(at: Self.modelsFolder.appendingPathComponent(variant))
        }
        refresh()
        if selectedVariant == variant, let fallback = fallbackVariant() {
            selectedVariant = fallback
        }
    }

    /// Flo (the user's dictation app) may already have Whisper or
    /// Parakeet models downloaded. Its folder kept the LocalFlow name when
    /// the app was renamed. Copy them over so Kleio works with no
    /// download; APFS clones the files instead of duplicating them.
    /// Static so the headless --transcribe path can seed too.
    nonisolated static func seedFromFloIfAvailable() {
        let flo = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalFlow/models", isDirectory: true)
        seed(from: flo.appendingPathComponent("argmaxinc/whisperkit-coreml", isDirectory: true), to: modelsFolder) {
            $0.hasPrefix("openai_") || $0.hasPrefix("distil-")
        }
        seed(from: flo.appendingPathComponent("openai", isDirectory: true),
             to: downloadBase.appendingPathComponent("models/openai", isDirectory: true)) { $0.hasPrefix("whisper-") }
        seed(from: flo.appendingPathComponent("FluidAudio", isDirectory: true),
             to: ParakeetTranscriber.modelsFolder) { $0.hasPrefix("parakeet") }
    }

    private nonisolated static func seed(from source: URL, to destination: URL, where include: (String) -> Bool) {
        let fm = FileManager.default
        guard let variants = try? fm.contentsOfDirectory(atPath: source.path) else { return }
        for variant in variants where include(variant) {
            let dest = destination.appendingPathComponent(variant)
            guard !fm.fileExists(atPath: dest.path) else { continue }
            try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
            do {
                try fm.copyItem(at: source.appendingPathComponent(variant), to: dest)
                DiagLog.log("seeded model %@ from Flo", variant)
            } catch {
                DiagLog.log("model seed failed for %@: %@", variant, error.localizedDescription)
            }
        }
    }
}

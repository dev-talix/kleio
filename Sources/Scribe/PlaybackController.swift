import Foundation
import AVFoundation
import SwiftUI

/// Plays a document's audio. Meeting recordings have two files (mic +
/// system); they're combined into one AVMutableComposition so both sides
/// play mixed, in sync, through a single scrubber.
@MainActor
final class PlaybackController: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var rate: Float = 1.0 {
        didSet {
            player?.defaultRate = rate
            if isPlaying { player?.rate = rate }
        }
    }
    @Published private(set) var documentID: UUID?
    @Published private(set) var waveformSamples: [Float] = []
    private var waveformTask: Task<Void, Never>?
    private var savedTimes: [UUID: TimeInterval] = [:]

    @Published private(set) var player: AVPlayer?
    @Published private(set) var lastError: String?
    private(set) var isScrubbing = false
    private static let scrubTolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
    private static let scrubThrottleInterval: TimeInterval = 0.05
    private var loadGeneration = UUID()
    private var seekGeneration: UInt64 = 0
    private var activeExactSeekGeneration: UInt64?
    private var isScrubSeekInFlight = false
    private var pendingScrubTime: TimeInterval?
    private var lastScrubSeekUptime: TimeInterval = 0
    private var scrubThrottleTask: Task<Void, Never>?
    private var statusObserver: NSKeyValueObservation?
    private var playbackObserver: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    func load(document: ScribeDocument, folder: URL? = nil) async {
        guard !Task.isCancelled, documentID != document.id else { return }
        unload()
        documentID = document.id
        let generation = loadGeneration
        let composition = AVMutableComposition()
        let folder = folder ?? LibraryStore.folder(for: document.id)
        var failures: [String] = []
        for track in document.tracks {
            do {
                try await Self.insert(url: folder.appendingPathComponent(track.fileName), type: .audio,
                    offset: track.startOffset ?? 0, into: composition)
            } catch { failures.append("\(track.fileName): \(error.localizedDescription)") }
        }
        for track in document.videoTracks ?? [] {
            do {
                try await Self.insert(url: folder.appendingPathComponent(track.fileName), type: .video,
                    offset: track.startOffset, into: composition)
            } catch { failures.append("\(track.fileName): \(error.localizedDescription)") }
        }
        guard generation == loadGeneration else { return }
        if Task.isCancelled { unload(); return }
        lastError = failures.isEmpty ? nil : "Some media could not be opened. " + failures.joined(separator: " ")
        guard !composition.tracks.isEmpty else { documentID = nil; return }

        let item = AVPlayerItem(asset: composition)
        let player = AVPlayer(playerItem: item)
        player.defaultRate = rate
        self.player = player
        let compositionDuration = composition.duration.seconds
        duration = compositionDuration.isFinite && compositionDuration >= 0 ? compositionDuration : 0
        let tracks = document.tracks.map {
            WaveformSampler.Track(url: folder.appendingPathComponent($0.fileName), startOffset: $0.startOffset ?? 0)
        }
        waveformTask = Task { [weak self, duration] in
            let samples = await WaveformSampler.samples(for: tracks, totalDuration: duration)
            guard !Task.isCancelled, self?.loadGeneration == generation else { return }
            self?.waveformSamples = samples
        }
        playbackObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard self?.loadGeneration == generation else { return }
                self?.isPlaying = player.timeControlStatus != .paused
            }
        }
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard self?.loadGeneration == generation else { return }
                self?.lastError = item.error?.localizedDescription ?? "Playback failed."
                self?.isPlaying = false
            }
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 10), queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                guard !self.isScrubbing, self.activeExactSeekGeneration == nil else { return }
                let seconds = time.seconds
                guard seconds.isFinite, seconds >= 0 else { return }
                self.currentTime = seconds
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                guard !self.isScrubbing else { return }
                self.isPlaying = false
                self.player?.seek(to: .zero)
                self.currentTime = 0
            }
        }
        if let time = savedTimes[document.id], time > 0 && time < duration {
            seek(to: time)
        }
    }

    private static func insert(url: URL, type: AVMediaType, offset: TimeInterval, into composition: AVMutableComposition) async throws {
        let asset = AVURLAsset(url: url)
        guard let source = try await asset.loadTracks(withMediaType: type).first else {
            throw NSError(domain: "Scribe.Playback", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No playable \(type == .video ? "video" : "audio") track."])
        }
        let range = try await source.load(.timeRange)
        guard let destination = composition.addMutableTrack(withMediaType: type,
            preferredTrackID: kCMPersistentTrackID_Invalid) else { return }
        // Preserve an asset's internal leading gap, such as video frames arriving after audio.
        let safeOffset = offset.isFinite && offset > 0 ? offset : 0
        let start = CMTime(seconds: safeOffset, preferredTimescale: 60_000) + range.start
        do {
            try destination.insertTimeRange(range, of: source, at: start)
            if type == .video { destination.preferredTransform = try await source.load(.preferredTransform) }
        } catch {
            composition.removeTrack(destination)
            throw error
        }
    }

    func unload() {
        if let documentID, player != nil { savedTimes[documentID] = currentTime }
        loadGeneration = UUID()
        waveformTask?.cancel()
        waveformTask = nil
        waveformSamples = []
        scrubThrottleTask?.cancel()
        scrubThrottleTask = nil
        pendingScrubTime = nil
        isScrubSeekInFlight = false
        activeExactSeekGeneration = nil
        isScrubbing = false
        lastScrubSeekUptime = 0
        statusObserver = nil
        playbackObserver = nil
        lastError = nil
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        player?.pause()
        player = nil
        timeObserver = nil
        endObserver = nil
        documentID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func togglePlay() {
        guard let player else { return }
        if isPlaying {
            pause()
        } else {
            player.rate = rate
            isPlaying = true
        }
    }

    func beginScrub(to time: TimeInterval) {
        scrub(to: time)
    }

    func scrub(to time: TimeInterval) {
        let clamped = clampedTime(time)
        isScrubbing = true
        activeExactSeekGeneration = nil
        currentTime = clamped
        guard player != nil else { return }
        pendingScrubTime = clamped
        dispatchCoalescedScrubSeekIfReady()
    }

    func endScrub(at time: TimeInterval) {
        seek(to: time, exact: true)
    }

    func seek(to time: TimeInterval, exact: Bool = true) {
        guard exact else {
            scrub(to: time)
            return
        }
        let clamped = clampedTime(time)
        scrubThrottleTask?.cancel()
        scrubThrottleTask = nil
        pendingScrubTime = nil
        isScrubSeekInFlight = false
        currentTime = clamped

        guard let player else {
            activeExactSeekGeneration = nil
            isScrubbing = false
            return
        }

        let generation = loadGeneration
        seekGeneration &+= 1
        let currentSeekGeneration = seekGeneration
        activeExactSeekGeneration = currentSeekGeneration

        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                guard self.seekGeneration == currentSeekGeneration else { return }
                self.activeExactSeekGeneration = nil
                self.isScrubbing = false
            }
        }
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    private func clampedTime(_ time: TimeInterval) -> TimeInterval {
        let validDuration = duration.isFinite && duration >= 0 ? duration : 0
        guard time.isFinite else { return 0 }
        return max(0, min(time, validDuration))
    }

    private func dispatchCoalescedScrubSeekIfReady() {
        guard isScrubbing, !isScrubSeekInFlight, let target = pendingScrubTime, let player else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastScrubSeekUptime
        if elapsed < Self.scrubThrottleInterval {
            guard scrubThrottleTask == nil else { return }
            let delayNanos = UInt64(max(0, Self.scrubThrottleInterval - elapsed) * 1_000_000_000)
            let generation = loadGeneration
            scrubThrottleTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delayNanos)
                guard !Task.isCancelled, let self, self.loadGeneration == generation else { return }
                self.scrubThrottleTask = nil
                self.dispatchCoalescedScrubSeekIfReady()
            }
            return
        }

        scrubThrottleTask?.cancel()
        scrubThrottleTask = nil
        pendingScrubTime = nil
        isScrubSeekInFlight = true
        lastScrubSeekUptime = now

        let generation = loadGeneration
        seekGeneration &+= 1
        let currentSeekGeneration = seekGeneration
        let tolerance = Self.scrubTolerance
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                guard self.seekGeneration == currentSeekGeneration else { return }
                self.isScrubSeekInFlight = false
                self.dispatchCoalescedScrubSeekIfReady()
            }
        }
    }
}

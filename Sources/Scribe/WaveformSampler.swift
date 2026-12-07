import Accelerate
import AVFoundation
import Foundation

/// Builds compact peak data beside a document's audio so opening playback does
/// not require decoding every file again.
enum WaveformSampler {
    struct Track: Sendable, Hashable {
        let url: URL
        let startOffset: TimeInterval

        init(url: URL, startOffset: TimeInterval = 0) {
            self.url = url
            self.startOffset = startOffset.isFinite && startOffset > 0 ? startOffset : 0
        }
    }

    private static let cacheFileName = "waveform.json"
    private static let framesPerRead: AVAudioFrameCount = 65_536
    private static let noiseFloor: Float = 1e-4

    static func samples(for audioURLs: [URL], bucketCount: Int = 1_000) async -> [Float] {
        await samples(
            for: audioURLs.map { Track(url: $0, startOffset: 0) },
            totalDuration: nil,
            bucketCount: bucketCount
        )
    }

    static func samples(
        for tracks: [Track],
        totalDuration: TimeInterval? = nil,
        bucketCount: Int = 1_000
    ) async -> [Float] {
        guard bucketCount > 0 else { return [] }
        guard !Task.isCancelled else { return [] }

        let work = Task.detached(priority: .utility) { () -> [Float] in
            guard !Task.isCancelled else { return [] }

            let fingerprint = fingerprint(for: tracks, totalDuration: totalDuration)
            let cacheURL = cacheURL(for: tracks)

            if let cacheURL,
               let cached = readCache(at: cacheURL),
               cached.fingerprint == fingerprint,
               cached.samples.count == bucketCount {
                return cached.samples
            }

            let openedTracks = openTracks(tracks)
            guard !Task.isCancelled else { return [] }

            let tracksEnd = openedTracks.map { $0.startOffset + $0.duration }.max() ?? 0
            let explicitDuration: TimeInterval
            if let totalDuration, totalDuration.isFinite, totalDuration > 0 {
                explicitDuration = totalDuration
            } else {
                explicitDuration = 0
            }
            let timelineDuration = max(tracksEnd, explicitDuration)

            var merged = Array(repeating: Float.zero, count: bucketCount)
            if timelineDuration > 0 {
                for opened in openedTracks {
                    guard !Task.isCancelled else { return [] }
                    accumulateTrack(
                        opened,
                        timelineDuration: timelineDuration,
                        bucketCount: bucketCount,
                        into: &merged
                    )
                }
            }

            guard !Task.isCancelled else { return [] }

            var overallPeak: Float = 0
            if !merged.isEmpty {
                vDSP_maxv(merged, 1, &overallPeak, vDSP_Length(merged.count))
            }

            if overallPeak.isFinite, overallPeak > noiseFloor {
                merged = merged.map { $0 / overallPeak }
            } else {
                merged = Array(repeating: .zero, count: bucketCount)
            }

            guard !Task.isCancelled else { return [] }
            if let cacheURL {
                write(Cache(fingerprint: fingerprint, samples: merged), to: cacheURL)
            }
            return merged
        }

        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private struct OpenedTrack {
        let file: AVAudioFile
        let startOffset: TimeInterval
        let sampleRate: Double
        let duration: TimeInterval
    }

    private static func openTracks(_ tracks: [Track]) -> [OpenedTrack] {
        tracks.compactMap { track in
            guard !Task.isCancelled else { return nil }
            guard let file = try? AVAudioFile(
                forReading: track.url,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            ), file.length > 0 else {
                return nil
            }
            let sampleRate = file.processingFormat.sampleRate
            guard sampleRate.isFinite, sampleRate > 0 else { return nil }
            let duration = Double(file.length) / sampleRate
            guard duration.isFinite, duration > 0 else { return nil }
            return OpenedTrack(
                file: file,
                startOffset: track.startOffset,
                sampleRate: sampleRate,
                duration: duration
            )
        }
    }

    private static func accumulateTrack(
        _ track: OpenedTrack,
        timelineDuration: TimeInterval,
        bucketCount: Int,
        into merged: inout [Float]
    ) {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: track.file.processingFormat,
            frameCapacity: framesPerRead
        ) else {
            return
        }

        var frameOffset: AVAudioFramePosition = 0

        while !Task.isCancelled {
            do {
                try track.file.read(into: buffer, frameCount: framesPerRead)
            } catch {
                break
            }

            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { break }
            guard let channels = buffer.floatChannelData else { break }
            let channelCount = Int(buffer.format.channelCount)
            guard channelCount > 0 else { break }

            var localStart = 0
            while localStart < frameLength {
                let startPosition = frameOffset + AVAudioFramePosition(localStart)
                let bucket = bucketIndex(
                    forFrame: startPosition,
                    startOffset: track.startOffset,
                    sampleRate: track.sampleRate,
                    timelineDuration: timelineDuration,
                    bucketCount: bucketCount
                )

                var localEnd: Int
                if bucket >= bucketCount - 1 {
                    localEnd = frameLength
                } else {
                    let nextBucketTime = (Double(bucket + 1) / Double(bucketCount)) * timelineDuration
                    let nextFrame = ceil((nextBucketTime - track.startOffset) * track.sampleRate)
                    let rawDelta = nextFrame - Double(frameOffset)
                    if !rawDelta.isFinite || rawDelta >= Double(frameLength) {
                        localEnd = frameLength
                    } else if rawDelta <= Double(localStart + 1) {
                        localEnd = localStart + 1
                    } else {
                        localEnd = Int(rawDelta)
                    }

                    while localEnd < frameLength && bucketIndex(
                        forFrame: frameOffset + AVAudioFramePosition(localEnd),
                        startOffset: track.startOffset,
                        sampleRate: track.sampleRate,
                        timelineDuration: timelineDuration,
                        bucketCount: bucketCount
                    ) == bucket {
                        localEnd += 1
                    }
                    while localEnd > localStart + 1 && bucketIndex(
                        forFrame: frameOffset + AVAudioFramePosition(localEnd - 1),
                        startOffset: track.startOffset,
                        sampleRate: track.sampleRate,
                        timelineDuration: timelineDuration,
                        bucketCount: bucketCount
                    ) > bucket {
                        localEnd -= 1
                    }
                }

                let sliceLength = vDSP_Length(localEnd - localStart)
                var bucketPeak = merged[bucket]
                for channel in 0..<channelCount {
                    var channelPeak: Float = 0
                    vDSP_maxmgv(
                        channels[channel].advanced(by: localStart),
                        1,
                        &channelPeak,
                        sliceLength
                    )
                    if channelPeak.isFinite, channelPeak > bucketPeak {
                        bucketPeak = channelPeak
                    }
                }
                merged[bucket] = bucketPeak
                localStart = localEnd
            }

            frameOffset += AVAudioFramePosition(frameLength)
        }
    }

    private static func bucketIndex(
        forFrame frame: AVAudioFramePosition,
        startOffset: TimeInterval,
        sampleRate: Double,
        timelineDuration: TimeInterval,
        bucketCount: Int
    ) -> Int {
        let timestamp = startOffset + Double(frame) / sampleRate
        let fraction = timestamp / timelineDuration
        guard fraction.isFinite, fraction > 0 else { return 0 }
        return min(bucketCount - 1, Int(fraction * Double(bucketCount)))
    }

    private static func fingerprint(for tracks: [Track], totalDuration: TimeInterval?) -> String {
        let durationKey: String
        if let totalDuration, totalDuration.isFinite, totalDuration > 0 {
            durationKey = String(format: "%.6f", totalDuration)
        } else {
            durationKey = "auto"
        }
        let sorted = tracks.sorted { lhs, rhs in
            if lhs.url.path != rhs.url.path { return lhs.url.path < rhs.url.path }
            return lhs.startOffset < rhs.startOffset
        }
        let trackLines = sorted.map { track in
            let attributes = try? FileManager.default.attributesOfItem(atPath: track.url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
            let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? -1
            let offsetKey = String(format: "%.6f", track.startOffset)
            return "\(track.url.lastPathComponent)|\(size)|\(modified)|\(offsetKey)"
        }
        return (["v2|\(durationKey)"] + trackLines).joined(separator: "\n")
    }

    private static func cacheURL(for tracks: [Track]) -> URL? {
        guard let first = tracks.first?.url.deletingLastPathComponent() else { return nil }
        let directory = first.standardizedFileURL
        guard tracks.allSatisfy({ $0.url.deletingLastPathComponent().standardizedFileURL == directory }) else {
            return nil
        }
        return directory.appendingPathComponent(cacheFileName)
    }

    private static func readCache(at url: URL) -> Cache? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Cache.self, from: data)
    }

    private static func write(_ cache: Cache, to url: URL) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private struct Cache: Codable {
        let fingerprint: String
        let samples: [Float]
    }
}

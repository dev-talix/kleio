import Foundation

/// Runs the model boundary separately from transcription so retries never
/// decode audio again or replace a user's corrected transcript.
enum SpeakerAnalysis {
    typealias Inference = @Sendable (URL, SpeakerDetectionModel, Int?) async throws -> SpeakerDiarization

    static func run(
        _ document: ScribeDocument,
        folder: URL,
        model: SpeakerDetectionModel,
        analyzeImports: Bool,
        splitAtSpeakerChanges: Bool = true,
        sampleSingleVoice: Bool = false,
        infer: Inference
    ) async -> ScribeDocument {
        var result = document
        result.rawSegments = document.rawSegments ?? document.segments
        result.speakerAnalysisError = nil
        result.speakerModelUsed = nil
        struct TrackKey: Hashable {
            let source: AudioSource
            let fileName: String
        }

        var attempted = false
        var errors: [String] = []
        var seenTracks = Set<TrackKey>()
        var sourceOrder: [AudioSource] = []
        var tracksBySource: [AudioSource: [AudioTrack]] = [:]
        var voiceprints: [String: [Float]] = [:]

        for track in document.tracks {
            // A microphone has one known source identity, including mic-only
            // recordings. Named podcast tracks also need no voice inference.
            guard track.source != .microphone, track.speakerName == nil,
                  track.source == .system || analyzeImports,
                  seenTracks.insert(TrackKey(source: track.source, fileName: track.fileName)).inserted else { continue }
            if tracksBySource[track.source] == nil {
                sourceOrder.append(track.source)
            }
            tracksBySource[track.source, default: []].append(track)
        }

        for source in sourceOrder {
            guard let tracks = tracksBySource[source], !tracks.isEmpty else { continue }
            let sourceSegments = result.segments.filter { $0.source == source }
            guard !sourceSegments.isEmpty else { continue }
            attempted = true
            if document.expectedRemoteSpeakerCount == 1 {
                for index in result.segments.indices where result.segments[index].source == source {
                    result.segments[index].speaker = "Speaker 1"
                    result.segments[index].speakerID = nil
                }
                result.speakerModelUsed = "single-remote-speaker"
                if sampleSingleVoice, model == .community1, tracks.count == 1 {
                    do {
                        let detection = try await infer(folder.appendingPathComponent(tracks[0].fileName), model, 1)
                        if detection.voiceprints.count == 1 {
                            voiceprints["Speaker 1"] = detection.voiceprints.values.first
                            result.speakerModelUsed = model.rawValue
                        }
                    } catch is CancellationError {
                        errors.append("Speaker analysis was cancelled.")
                    } catch {
                        // The caller already supplied the speaker count. A voice sample is optional.
                        DiagLog.log("Single speaker voice sample unavailable: %@", error.localizedDescription)
                    }
                }
                continue
            }
            do {
                var mergedIntervals: [SpeakerInterval] = []
                var detectedVoiceprints: [(scopedID: String, fallbackLabel: String?, embedding: [Float])] = []
                let scopePerTrack = tracks.count > 1

                for (trackIndex, track) in tracks.enumerated() {
                    try Task.checkCancellation()
                    let detection = try await infer(folder.appendingPathComponent(track.fileName), model, document.expectedRemoteSpeakerCount)
                    try Task.checkCancellation()
                    guard !detection.intervals.isEmpty else {
                        throw NSError(domain: "Scribe.SpeakerAnalysis", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "No speaker turns were detected. The transcript is preserved; try another speaker model or set the remote speaker count."])
                    }
                    let offset = track.startOffset ?? 0
                    for interval in detection.intervals {
                        let speakerID = scopePerTrack ? "\(trackIndex):\(interval.speakerID)" : interval.speakerID
                        mergedIntervals.append(
                            SpeakerInterval(speakerID: speakerID, start: interval.start + offset, end: interval.end + offset)
                        )
                    }
                    for (id, embedding) in detection.voiceprints {
                        let scopedID = scopePerTrack ? "\(trackIndex):\(id)" : id
                        let fallbackLabel = scopePerTrack ? nil : detection.speakerLabels[id]
                        detectedVoiceprints.append((scopedID: scopedID, fallbackLabel: fallbackLabel, embedding: embedding))
                    }
                }

                let assigned = SpeakerDiarizer.assignSpeakers(
                    to: sourceSegments, using: mergedIntervals, splitAtSpeakerChanges: splitAtSpeakerChanges
                )
                result.segments.removeAll { $0.source == source }
                result.segments.append(contentsOf: assigned)
                let mergedLabels = SpeakerDiarizer.speakerLabels(for: mergedIntervals)
                for entry in detectedVoiceprints {
                    if let label = entry.fallbackLabel ?? mergedLabels[entry.scopedID] {
                        voiceprints[label] = entry.embedding
                    }
                }
                result.speakerModelUsed = model.rawValue
            } catch {
                errors.append(error.localizedDescription)
                for index in result.segments.indices where result.segments[index].source == source {
                    result.segments[index].speaker = "Unanalyzed audio"
                    result.segments[index].speakerID = nil
                }
            }
        }
        result.segments.sort { $0.start < $1.start }
        // Only names attached to actual tracks/turns belong in detection.
        // Calendar names remain optional suggestions in the queue.
        result.speakers = document.speakers?.filter(\.isMicrophone)
        result.knownSpeakers = nil
        result.normalizeSpeakerIdentities()
        result.speakerAnalysisStatus = !errors.isEmpty ? .failed : attempted ? .complete : .notRequested
        result.speakerAnalysisError = errors.isEmpty ? nil : errors.joined(separator: "\n")
        result.speakerVoiceprints = voiceprints.isEmpty ? nil : voiceprints
        result.detectedSpeakers = result.speakers
        result.detectedSpeakerAssignments = result.segments.compactMap { segment in
            segment.speakerID.map { SpeakerAssignment(segmentID: segment.id, speakerID: $0) }
        }
        return result
    }

    /// Reconcile with the latest saved document after asynchronous work. A
    /// changed transcript or speaker list takes precedence over model output.
    static func applying(_ analysis: ScribeDocument, to current: ScribeDocument, basedOn baseline: ScribeDocument) -> ScribeDocument {
        var updated = current
        updated.speakerAnalysisStatus = analysis.speakerAnalysisStatus
        updated.speakerAnalysisError = analysis.speakerAnalysisError
        updated.speakerModelUsed = analysis.speakerModelUsed
        updated.rawSegments = current.rawSegments ?? analysis.rawSegments
        guard analysis.speakerAnalysisStatus != .failed else { return updated }
        updated.detectedSpeakers = analysis.detectedSpeakers
        updated.detectedSpeakerAssignments = analysis.detectedSpeakerAssignments
        updated.speakerVoiceprints = analysis.speakerVoiceprints
        // Older manifests can have named turns without a speaker edit flag.
        let hasNamedTurns = current.segments.contains { turn in
            guard turn.source != .microphone, let name = turn.speaker, !name.isEmpty,
                  name != turn.source.speakerLabel, !VoiceProfileStore.isPlaceholder(name) else { return false }
            return current.speakers?.first { $0.id == turn.speakerID }?.matchedVoiceLabel == nil
        }
        let hasEdits = current.speakerEditsApplied == true || hasNamedTurns
            || current.segments != baseline.segments || current.speakers != baseline.speakers
            || current.microphoneSpeakerName != baseline.microphoneSpeakerName
        if !hasEdits {
            updated.segments = analysis.segments
            updated.speakers = analysis.speakers
            updated.knownSpeakers = analysis.knownSpeakers
        } else {
            // The analysis may have split a turn while the user was editing
            // it. Detection evidence must reference the turns still on screen.
            updated.detectedSpeakerAssignments = current.segments.compactMap { segment in
                var durations: [UUID: TimeInterval] = [:]
                for detected in analysis.segments where detected.source == segment.source {
                    guard let id = detected.speakerID else { continue }
                    let overlap = max(0, min(segment.end, detected.end) - max(segment.start, detected.start))
                    if overlap > 0 { durations[id, default: 0] += overlap }
                }
                let winner = durations.sorted {
                    $0.value == $1.value ? $0.key.uuidString < $1.key.uuidString : $0.value > $1.value
                }.first?.key
                let matchingID = analysis.segments.first(where: { $0.id == segment.id })?.speakerID
                return (winner ?? matchingID).map { SpeakerAssignment(segmentID: segment.id, speakerID: $0) }
            }
        }
        return updated
    }
}

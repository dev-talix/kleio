import FluidAudio
import Foundation
import SwiftUI

struct VoiceProfile: Codable, Identifiable, Hashable {
    var name: String
    var centroids: [[Float]]
    var sampleCount: Int
    var updatedAt: Date
    var enrolled: Bool?

    var id: String { name }
}

enum VoiceMatchTier: Equatable {
    case apply
    case suggest
    case none
}

@MainActor
final class VoiceProfileStore: ObservableObject {
    static let shared = VoiceProfileStore()

    nonisolated static let voiceRecognitionEnabledKey = "voiceRecognitionEnabled"
    nonisolated static let autoApplyDistanceThreshold: Float = 0.35
    nonisolated static let suggestDistanceThreshold: Float = 0.45
    nonisolated static let centroidMergeDistanceThreshold: Float = autoApplyDistanceThreshold
    nonisolated static let maximumCentroids = 3
    nonisolated static let maximumAverageWeight = 20

    @Published private(set) var profiles: [VoiceProfile] = []
    @Published private(set) var lastError: String?

    var hasRememberedVoices: Bool { isRecognitionEnabled && profiles.contains { $0.enrolled == true } }

    private let fileURL: URL
    private let defaults: UserDefaults
    private var couldNotLoad = false

    init(fileURL: URL = VoiceProfileStore.defaultFileURL, defaults: UserDefaults = .standard) {
        self.fileURL = fileURL
        self.defaults = defaults
        load()
    }

    var isRecognitionEnabled: Bool {
        guard defaults.object(forKey: Self.voiceRecognitionEnabledKey) != nil else { return true }
        return defaults.bool(forKey: Self.voiceRecognitionEnabledKey)
    }

    @discardableResult
    func learn(name proposedName: String, embedding: [Float]) -> Bool {
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !couldNotLoad, isRecognitionEnabled, Self.isValid(embedding: embedding),
              !name.isEmpty, !Self.isPlaceholder(name) else { return false }

        var updated = profiles
        if let index = profileIndex(named: name), profiles[index].enrolled == true {
            let old = profiles[index]
            updated[index].centroids = Self.updatedCentroids(old.centroids, sampleCount: old.sampleCount, adding: embedding)
            updated[index].sampleCount += 1
            updated[index].updatedAt = Date()
        } else {
            // Older profiles predate explicit enrollment. Never mix those samples into a new choice.
            updated.removeAll { Self.namesMatch($0.name, name) }
            updated.append(VoiceProfile(name: name, centroids: [Self.normalized(embedding)],
                                        sampleCount: 1, updatedAt: Date(), enrolled: true))
        }
        return save(updated)
    }

    nonisolated static func isPlaceholder(_ name: String) -> Bool {
        name == "Uncertain speaker" || name == "Unanalyzed audio"
            || (name.hasPrefix("Speaker ") && Int(name.dropFirst(8)) != nil)
    }

    func match(embedding: [Float]) -> (name: String, tier: VoiceMatchTier)? {
        guard hasRememberedVoices, Self.isValid(embedding: embedding) else { return nil }
        var candidates: [(name: String, distance: Float)] = []
        for profile in profiles where profile.enrolled == true {
            let distances = profile.centroids.compactMap { sample -> Float? in
                guard sample.count == embedding.count, Self.isValid(embedding: sample) else { return nil }
                return Self.cosineDistance(embedding, sample)
            }
            if let distance = distances.min() { candidates.append((profile.name, distance)) }
        }
        candidates.sort { $0.distance < $1.distance }
        guard let best = candidates.first, Self.matchTier(for: best.distance) != .none else { return nil }
        // A nearly tied second person makes even a close match unsafe to apply.
        let ambiguous = candidates.count > 1 && candidates[1].distance - best.distance < 0.08
        return (best.name, ambiguous ? .suggest : Self.matchTier(for: best.distance))
    }

    func delete(name: String) {
        guard !couldNotLoad else { return }
        _ = save(profiles.filter { !Self.namesMatch($0.name, name) })
    }

    func renameProfile(from oldName: String, to proposedName: String) {
        guard !couldNotLoad else { return }
        let newName = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty,
              let sourceIndex = profileIndex(named: oldName) else { return }

        var profiles = self.profiles
        if Self.namesMatch(oldName, newName) {
            guard profiles[sourceIndex].name != newName else { return }
            profiles[sourceIndex].name = newName
            profiles[sourceIndex].updatedAt = Date()
            _ = save(profiles)
            return
        }

        let source = profiles.remove(at: sourceIndex)
        if let targetIndex = profiles.firstIndex(where: { Self.namesMatch($0.name, newName) }) {
            guard profiles[targetIndex].enrolled == source.enrolled else { return }
            var target = profiles[targetIndex]
            target.centroids = Array((target.centroids + source.centroids).suffix(Self.maximumCentroids))
            target.sampleCount += source.sampleCount
            target.updatedAt = Date()
            profiles[targetIndex] = target
        } else {
            var renamed = source
            renamed.name = newName
            renamed.updatedAt = Date()
            profiles.append(renamed)
        }
        _ = save(profiles)
    }

    func hasProfile(named name: String) -> Bool {
        profileIndex(named: name) != nil
    }

    nonisolated static func cosineDistance(_ lhs: [Float], _ rhs: [Float]) -> Float {
        SpeakerUtilities.cosineDistance(lhs, rhs)
    }

    nonisolated static func matchTier(for distance: Float) -> VoiceMatchTier {
        if distance < autoApplyDistanceThreshold { return .apply }
        if distance < suggestDistanceThreshold { return .suggest }
        return .none
    }

    /// Centroids are kept oldest first so adding a fourth microphone profile
    /// evicts the first one.
    nonisolated static func updatedCentroids(
        _ centroids: [[Float]],
        sampleCount: Int,
        adding embedding: [Float]
    ) -> [[Float]] {
        guard isValid(embedding: embedding) else { return centroids }
        let normalizedEmbedding = normalized(embedding)
        var result = centroids.filter { isValid(embedding: $0) }
        let compatibleIndices = result.indices.filter { result[$0].count == normalizedEmbedding.count }
        if let matchIndex = compatibleIndices.min(by: {
            cosineDistance(result[$0], normalizedEmbedding) < cosineDistance(result[$1], normalizedEmbedding)
        }), cosineDistance(result[matchIndex], normalizedEmbedding) < centroidMergeDistanceThreshold {
            let existing = normalized(result[matchIndex])
            let weight = Float(max(1, min(sampleCount, maximumAverageWeight)))
            let averaged = zip(existing, normalizedEmbedding).map { ($0 * weight + $1) / (weight + 1) }
            result[matchIndex] = normalized(averaged)
        } else {
            result.append(normalizedEmbedding)
        }
        return Array(result.suffix(maximumCentroids))
    }

    nonisolated static func normalized(_ embedding: [Float]) -> [Float] {
        let magnitude = embedding.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot()
        guard magnitude > 0, magnitude.isFinite else { return embedding }
        return embedding.map { $0 / magnitude }
    }

    nonisolated static func isValid(embedding: [Float]) -> Bool {
        !embedding.isEmpty && embedding.allSatisfy(\.isFinite)
            && embedding.contains(where: { $0 != 0 })
    }

    private nonisolated static let defaultFileURL: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Scribe/voice-profiles.json")
    }()

    private func profileIndex(named name: String) -> Int? {
        profiles.firstIndex { Self.namesMatch($0.name, name) }
    }

    nonisolated static func namesMatch(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    private func sortProfiles() {
        profiles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let data = try Data(contentsOf: fileURL)
            profiles = try decoder.decode([VoiceProfile].self, from: data).map { profile in
                var profile = profile
                profile.centroids = Array(profile.centroids.suffix(Self.maximumCentroids))
                return profile
            }
            sortProfiles()
        } catch {
            profiles = []
            couldNotLoad = true
            lastError = "Could not read saved voices. The existing file has been kept."
            DiagLog.log("failed to load voice profiles: %@", error.localizedDescription)
        }
    }

    private func save(_ updated: [VoiceProfile]) -> Bool {
        guard !couldNotLoad else { return false }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let sorted = updated.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            try encoder.encode(sorted).write(to: fileURL, options: .atomic)
            profiles = sorted
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }
}

extension ScribeDocument {
    // Calendar attendees appear in People before they have any turns.
    func isUnassignedAttendee(_ person: DocumentSpeaker) -> Bool {
        calendarEventID != nil && !person.isMicrophone
            && person.savedPersonID == nil && !segments.contains { $0.speakerID == person.id }
    }

    /// A merge or a reassigned turn can mix two voices. Use only an intact cluster.
    func voiceSample(for person: DocumentSpeaker) -> [Float]? {
        guard !person.isMicrophone, canEditSpeakers, speakerAnalysisStatus != .failed,
              speakerModelUsed == nil || speakerModelUsed == SpeakerDetectionModel.community1.rawValue,
              let prints = speakerVoiceprints, !prints.isEmpty else { return nil }
        let turns = segments.filter { $0.speakerID == person.id }
        guard let source = turns.first?.source, source != .microphone,
              !tracks.contains(where: { $0.source == source && $0.speakerName != nil }),
              turns.allSatisfy({ $0.source == source }),
              turns.reduce(0, { $0 + max(0, $1.end - $1.start) }) >= 3 else { return nil }
        let label: String
        if let assignments = detectedSpeakerAssignments, let detected = detectedSpeakers {
            let ids = Set(turns.map(\.id))
            guard let id = assignments.first(where: { ids.contains($0.segmentID) })?.speakerID,
                  Set(assignments.lazy.filter { $0.speakerID == id }.map(\.segmentID)) == ids,
                  let original = detected.first(where: { $0.id == id && !$0.isMicrophone }) else { return nil }
            label = original.matchedVoiceLabel ?? original.name
        } else {
            guard speakerEditsApplied != true else { return nil }
            label = person.matchedVoiceLabel ?? person.name
        }
        guard label.hasPrefix("Speaker "), Int(label.dropFirst(8)) != nil,
              let sample = prints[label], VoiceProfileStore.isValid(embedding: sample) else { return nil }
        return sample
    }

    @MainActor
    func voiceMatches(using store: VoiceProfileStore) -> [UUID: (name: String, tier: VoiceMatchTier)] {
        guard store.hasRememberedVoices, status == .ready, let people = speakers else { return [:] }
        var matches: [UUID: (name: String, tier: VoiceMatchTier)] = [:]
        for person in people where !person.isMicrophone && person.savedPersonID == nil && person.voiceMatchDismissed != true
            && person.matchedVoiceLabel == nil && person.name.hasPrefix("Speaker ") {
            guard Int(person.name.dropFirst(8)) != nil, let sample = voiceSample(for: person),
                  let match = store.match(embedding: sample),
                  !people.contains(where: { VoiceProfileStore.namesMatch($0.name, match.name) && !isUnassignedAttendee($0) })
            else { continue }
            matches[person.id] = match
        }
        let counts = Dictionary(grouping: matches.values, by: \.name)
        for (id, match) in matches where speakerEditsApplied == true || counts[match.name]?.count != 1 {
            matches[id]?.tier = .suggest
        }
        return matches
    }

    @MainActor
    mutating func recognizeVoices(using store: VoiceProfileStore) {
        let matches = voiceMatches(using: store)
        guard var people = speakers, matches.values.contains(where: { $0.tier == .apply }) else { return }
        for index in people.indices {
            guard let match = matches[people[index].id], match.tier == .apply else { continue }
            let original = people[index].name
            people[index].matchedVoiceLabel = original
            people[index].name = match.name
            knownSpeakers?.removeAll { $0 == original }
        }
        let appliedNames = matches.values.filter { $0.tier == .apply }.map(\.name)
        people.removeAll { person in
            appliedNames.contains { VoiceProfileStore.namesMatch(person.name, $0) } && isUnassignedAttendee(person)
        }
        knownSpeakers?.removeAll { name in appliedNames.contains { VoiceProfileStore.namesMatch(name, $0) } }
        speakers = people
        normalizeSpeakerIdentities()
    }
}

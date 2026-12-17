import SwiftUI

struct SpeakerLane: Identifiable, Equatable {
    let person: DocumentSpeaker
    var intervals: [Range<TimeInterval>]
    var id: UUID { person.id }

    static func lanes(in document: ScribeDocument, duration: TimeInterval) -> [SpeakerLane] {
        guard duration.isFinite, duration > 0 else { return [] }
        let people = Dictionary((document.speakers ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var lanes: [SpeakerLane] = []
        var indices: [UUID: Int] = [:]
        let turns = document.segments.filter { $0.start.isFinite && $0.end.isFinite }
        for turn in turns.sorted(by: { $0.start < $1.start }) {
            guard let id = turn.speakerID, let person = people[id] else { continue }
            let start = max(0, turn.start), end = min(duration, turn.end)
            guard end > start else { continue }
            if let index = indices[id] {
                if let previous = lanes[index].intervals.last, start <= previous.upperBound {
                    lanes[index].intervals.removeLast()
                    lanes[index].intervals.append(previous.lowerBound..<max(previous.upperBound, end))
                } else {
                    lanes[index].intervals.append(start..<end)
                }
            } else {
                indices[id] = lanes.count
                lanes.append(SpeakerLane(person: person, intervals: [start..<end]))
            }
        }
        return lanes
    }
}

/// The waveform is the recording mix clipped to each person's transcript turns.
struct SpeakerTimeline: View {
    @EnvironmentObject private var playback: PlaybackController
    let lanes: [SpeakerLane]
    let samples: [Float]
    let duration: TimeInterval
    let notes: [MeetingNote]
    let seek: (TimeInterval) -> Void
    private let rowHeight: CGFloat = 26
    private let labelWidth: CGFloat = 124

    var body: some View {
        ScrollView(.vertical) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(lanes) { lane in
                        Button {
                            if let first = lane.intervals.first { seek(first.lowerBound) }
                        } label: {
                            HStack(spacing: 6) {
                                SpeakerAvatar(person: lane.person, size: 21)
                                Text(lane.person.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(speakerTint(lane.person))
                                    .lineLimit(1)
                            }
                            .frame(width: labelWidth - 10, height: rowHeight, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Jump to \(lane.person.name)'s first turn")
                        .accessibilityLabel("First turn by \(lane.person.name)")
                    }
                }
                .frame(width: labelWidth, alignment: .leading)
                GeometryReader { geometry in
                    let width = geometry.size.width
                    let x = width * min(1, max(0, playback.currentTime / duration))
                    LaneWaveform(lanes: lanes, samples: samples, duration: duration, rowHeight: rowHeight)
                        .equatable()
                        .overlay(alignment: .topLeading) {
                            Rectangle().fill(.tint).frame(width: 2).offset(x: x - 1)
                            Circle().fill(.tint).frame(width: 7, height: 7).offset(x: x - 3.5, y: -2)
                        }
                        .overlay(alignment: .topLeading) {
                            ForEach(notes) { note in
                                Circle().fill(.orange).frame(width: 5, height: 5)
                                    .offset(x: width * min(1, max(0, note.time / duration)) - 2.5)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                playback.scrub(to: duration * value.location.x / max(1, width))
                            }
                            .onEnded { value in
                                seek(duration * value.location.x / max(1, width))
                            })
                        .accessibilityElement()
                        .accessibilityLabel("Speaker timeline")
                        .accessibilityValue("\(playback.currentTime.clockString) of \(duration.clockString)")
                        .accessibilityAdjustableAction { direction in
                            seek(playback.currentTime + (direction == .increment ? 5 : -5))
                        }
                }
            }
            .frame(height: CGFloat(lanes.count) * rowHeight)
            .padding(.vertical, 4)
            .padding(.trailing, 8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: CGFloat(min(lanes.count, 4)) * rowHeight + 8)
        .padding(.horizontal, 28)
        .padding(.bottom, 10)
    }
}

private struct LaneWaveform: View, Equatable {
    let lanes: [SpeakerLane]
    let samples: [Float]
    let duration: TimeInterval
    let rowHeight: CGFloat

    var body: some View {
        Canvas { context, size in
            let scale = size.width / duration
            let bars = StaticWaveformView.makeBarsPath(samples: samples, size: CGSize(width: size.width, height: 16))
            for lane in lanes {
                let tint = speakerTint(lane.person)
                context.fill(Path(CGRect(x: 0, y: rowHeight / 2, width: size.width, height: 1)),
                             with: .color(.secondary.opacity(0.18)))
                var clips = Path()
                for interval in lane.intervals {
                    let rect = CGRect(x: scale * interval.lowerBound, y: 3,
                                      width: max(2, scale * (interval.upperBound - interval.lowerBound)),
                                      height: rowHeight - 6)
                    clips.addRoundedRect(in: rect, cornerSize: CGSize(width: 4, height: 4))
                }
                context.fill(clips, with: .color(tint.opacity(samples.isEmpty ? 0.38 : 0.14)))
                var clipped = context
                clipped.clip(to: clips)
                clipped.translateBy(x: 0, y: (rowHeight - 16) / 2)
                clipped.fill(bars, with: .color(tint))
                context.translateBy(x: 0, y: rowHeight)
            }
        }
    }
}

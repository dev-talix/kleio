import SwiftUI
import AppKit
import AVKit

extension Notification.Name {
    static let summaryConfigurationDidChange = Notification.Name("KleioSummaryConfigurationDidChange")
}

/// Filters transcript segments and pinned notes by a case-insensitive query
/// before merging them into timeline order.
func filteredTranscriptTimelineRows(
    segments: [TranscriptSegment],
    notes: [MeetingNote],
    search: String
) -> [TranscriptTimelineRow] {
    guard !search.isEmpty else {
        return TranscriptTimelineRow.merged(segments: segments, notes: notes)
    }
    let query = search.lowercased()
    let matchingSegments = segments.filter { $0.text.lowercased().contains(query) }
    let matchingNotes = notes.filter { $0.text.lowercased().contains(query) }
    return TranscriptTimelineRow.merged(segments: matchingSegments, notes: matchingNotes)
}

/// Highlights case-insensitive occurrences of `query` in `text` without
/// interpreting Markdown or localization formatting tokens.
func highlightedTranscriptText(_ text: String, query: String) -> AttributedString {
    var attributed = AttributedString(text)
    guard !query.isEmpty else { return attributed }
    var searchStart = text.startIndex
    while searchStart < text.endIndex,
          let range = text.range(of: query, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
        if let attrStart = AttributedString.Index(range.lowerBound, within: attributed),
           let attrEnd = AttributedString.Index(range.upperBound, within: attributed) {
            attributed[attrStart..<attrEnd].backgroundColor = Color.yellow.opacity(0.35)
        }
        searchStart = range.upperBound
    }
    return attributed
}

/// Chooses visible headings without combining or rewriting transcript segments.
func transcriptSpeakerGroupStarts(in rows: [TranscriptTimelineRow]) -> Set<UUID> {
    var starts = Set<UUID>()
    var previous: TranscriptSegment?
    for row in rows {
        guard case .segment(let segment) = row else {
            previous = nil
            continue
        }
        let sameSpeaker: Bool
        if let previous, previous.source == segment.source {
            if previous.speakerID != nil || segment.speakerID != nil {
                sameSpeaker = previous.speakerID == segment.speakerID
            } else {
                sameSpeaker = previous.speaker == segment.speaker
            }
        } else {
            sameSpeaker = false
        }
        if !sameSpeaker { starts.insert(segment.id) }
        previous = segment
    }
    return starts
}

struct CallReadingPosition {
    enum Panel { case summary, notes }
    var panel: Panel = .summary
    var isOpen = true
    var scrollOffset: CGFloat = 0
    var following = true
    var hideTimeline = false
}

struct TranscriptView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var queue: TranscriptionQueue
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var replacements: ReplacementStore
    @EnvironmentObject private var appState: AppState
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openSettings) private var openSettings
    @ObservedObject private var savedPeople: SavedPeopleStore
    let document: ScribeDocument

    @MainActor
    init(document: ScribeDocument, savedPeople: SavedPeopleStore? = nil) {
        self.document = document
        _savedPeople = ObservedObject(wrappedValue: savedPeople ?? .shared)
    }

    @State private var summaryConfigured = false
    @AppStorage("aiProvider") private var aiProvider = SummaryService.Provider.anthropic.rawValue
    @AppStorage("aiOllamaModel") private var aiOllamaModel = ""
    @State private var transcriptSearch = ""
    @State private var replacementText = ""
    @State private var showFindReplace = false
    @State private var matchCase = false
    @State private var replaceResult: String?
    @State private var showPeople = false
    @ObservedObject private var voices = VoiceProfileStore.shared
    @AppStorage(VoiceProfileStore.voiceRecognitionEnabledKey) private var voiceRecognition = true
    @State private var suggestions: [UUID: String] = [:]
    @State private var showSearch = false
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editingSpeaker: DocumentSpeaker?
    @State private var showVideo = true
    @State private var newSpeakerName = ""
    @EnvironmentObject private var summaries: SummaryJobs
    private var summarizing: Bool { summaries.runningIDs.contains(document.id) }
    private var summaryRequestBlocked: Bool { summarizing || summaries.pendingSaveIDs.contains(document.id) }
    private var summaryError: String? { summaries.errors[document.id] }
    @State private var documentEditError: String?
    @State private var correctionSuggestions: [(wrong: String, right: String)] = []
    @State private var position = CallReadingPosition()
    @State private var scroll = ScrollPosition()
    @State private var restored = false
    @State private var focusComposer = false
    @State private var jumpTo: TranscriptTimelineRow.ID?
    @State private var lanes: [SpeakerLane] = []
    @State private var sourceTimes: [String: TimeInterval] = [:]
    @State private var narrowReader = false
    @State private var timelineRows: [TranscriptTimelineRow] = []
    @State private var groupStarts: Set<UUID> = []

    private var duration: TimeInterval {
        playback.documentID == document.id && playback.duration > 0 ? playback.duration : document.duration
    }

    private var panelVisible: Bool { position.isOpen || showPeople }

    private func updateTranscript() {
        filterRows()
        let times = document.segments.map(\.start) + (document.notes ?? []).map(\.time)
        sourceTimes = Dictionary(times.map { ($0.clockString, $0) }, uniquingKeysWith: min)
    }

    private func updateLanes() {
        lanes = SpeakerLane.lanes(in: document, duration: duration)
    }

    private func seek(_ time: TimeInterval) {
        let target = max(0, min(time, duration))
        playback.seek(to: target)
        position.following = true
        if narrowReader { showPeople = false; position.isOpen = false }
        if !transcriptSearch.isEmpty {
            transcriptSearch = ""
            filterRows()
        }
        if let id = TranscriptTiming.activeSegmentID(in: document.segments, at: target) {
            jumpTo = .segment(id)
        } else {
            jumpTo = timelineRows.min { abs($0.time - target) < abs($1.time - target) }?.id
        }
    }

    private func openPanel(_ panel: CallReadingPosition.Panel) {
        showPeople = false
        position.panel = panel
        position.isOpen = true
    }

    private func closePanel() {
        if showPeople { showPeople = false }
        else { position.isOpen = false }
    }

    private func compose(at time: TimeInterval) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        let drafts = library.drafts
        let key = DocumentDrafts.Key(documentID: document.id, field: .newNote)
        if drafts.text[key] == nil { drafts.noteTimes[document.id] = time }
        openPanel(.notes)
        focusComposer = true
    }

    private func filterRows() {
        timelineRows = filteredTranscriptTimelineRows(
            segments: document.segments,
            notes: document.notes ?? [],
            search: transcriptSearch
        )
        groupStarts = transcriptSearch.isEmpty ? transcriptSpeakerGroupStarts(in: timelineRows) : []
    }

    private var activeSegmentID: UUID? {
        guard playback.documentID == document.id else { return nil }
        return TranscriptTiming.activeSegmentID(in: document.segments, at: playback.currentTime)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let warning = document.transcriptionWarning {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Some audio is missing").font(.callout.weight(.semibold))
                        Text(warning).font(.callout).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            Divider()
            transcriptControls
            reader
            Divider()
            if let error = playback.lastError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(error).textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button("Retry playback") {
                        Task {
                            guard appState.selectedDocumentID == document.id else { return }
                            playback.unload()
                            await playback.load(document: document, folder: library.folder(for: document.id))
                        }
                    }
                }
                .font(.caption)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            PlayerBar(samples: playback.waveformSamples, seek: seek) { compose(at: playback.currentTime) }
        }
        .background(Theme.cardBackground)
        .toolbar { toolbarContent }
        .task(id: document.id) {
            guard !Task.isCancelled else { return }
            updateLanes()
            updateTranscript()
            refreshSummaryConfigured()
            do {
                try DocumentEditing.normalizeSpeakerIdentitiesOnOpen(documentID: document.id, library: library, voices: voices)
                refreshVoiceSuggestions()
            } catch {
                // Background housekeeping on open, not a user action: log it
                // instead of interrupting with an alert.
                DiagLog.log(
                    "speaker identity normalization on open failed for %@: %@",
                    document.id.uuidString, error.localizedDescription
                )
            }
            await playback.load(document: document, folder: library.folder(for: document.id))
        }
        .onAppear {
            if let saved = appState.readingPositions[document.id] {
                position = saved
            }
        }
        .onChange(of: document.segments) { _, _ in updateLanes(); updateTranscript() }
        .onChange(of: document.notes) { _, _ in updateTranscript() }
        .onChange(of: transcriptSearch) { _, _ in
            filterRows()
            if transcriptSearch.isEmpty && jumpTo == nil { scroll.scrollTo(y: position.scrollOffset) }
        }
        .onChange(of: duration) { _, _ in updateLanes() }
        .onChange(of: aiProvider) { _, _ in refreshSummaryConfigured() }
        .onChange(of: aiOllamaModel) { _, _ in refreshSummaryConfigured() }
        .onReceive(NotificationCenter.default.publisher(for: .summaryConfigurationDidChange)) { _ in
            refreshSummaryConfigured()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { _ in
            refreshSummaryConfigured()
        }
        .onChange(of: document.speakers) { _, _ in updateLanes(); refreshVoiceSuggestions() }
        .onChange(of: document.speakerAnalysisStatus) { _, _ in refreshVoiceSuggestions() }
        .onChange(of: voices.profiles) { _, _ in refreshVoiceSuggestions() }
        .onChange(of: voiceRecognition) { _, _ in refreshVoiceSuggestions() }
        .sheet(item: $editingSpeaker) { person in
            SpeakerNameSheet(speaker: person, savedPeople: savedPeople.people,
                             suggestion: suggestions[person.id],
                             canRemember: voiceRecognition && document.voiceSample(for: person) != nil,
                             voiceRecognition: voiceRecognition) { name, savedID, savePerson, remember in
                try saveSpeakerName(person.id, name: name, savedPersonID: savedID,
                                    savePerson: savePerson, remember: remember)
            }
        }
        .onDisappear {
            if library.document(id: document.id) != nil {
                appState.readingPositions[document.id] = position
            }
            if playback.documentID == document.id && playback.isScrubbing {
                playback.endScrub(at: playback.currentTime)
            }
            if playback.documentID == document.id && (appState.selection != .home || document.status != .ready) {
                playback.unload()
            }
        }
        .alert("Summary not saved", isPresented: summaryErrorBinding) {
            if summaries.pendingSaveIDs.contains(document.id) {
                Button("Retry Save") { summaries.retrySave(document.id) }
                Button("Show Recording Folder") {
                    NSWorkspace.shared.open(library.folder(for: document.id))
                }
            } else {
                Button("Open AI Settings") { SettingsPane.select(.ai); openSettings() }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(summaries.pendingSaveIDs.contains(document.id)
                 ? "The generated summary is still available. Check free disk space and access to the recording folder, then retry saving."
                 : summaryError ?? "")
        }
        .alert("Change not saved", isPresented: Binding(
            get: { documentEditError != nil },
            set: { if !$0 { documentEditError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(documentEditError ?? "")
        }
    }

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    DocumentTextField(key: .init(documentID: document.id, field: .title), saved: document.title,
                                      placeholder: "Title", axis: .horizontal)
                        .font(Theme.displayTitle(size: 26))
                    HStack(spacing: 16) {
                        Label(document.createdAt.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                        Label(duration.clockString, systemImage: "clock")
                        if let app = document.recordingAppName { Label(app, systemImage: "macwindow") }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(document.modelUsed.map { "Transcribed with " + ModelManager.displayName(for: $0) } ?? "Recording details")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button { showPeople.toggle() } label: {
                    HStack(spacing: 7) {
                        if lanes.isEmpty { Image(systemName: "person.2") }
                        else {
                            HStack(spacing: -7) {
                                ForEach(lanes.prefix(3)) { lane in
                                    SpeakerAvatar(person: lane.person, size: 27)
                                        .overlay(Circle().stroke(Theme.cardBackground, lineWidth: 1.5))
                                }
                            }
                        }
                        Text(suggestions.isEmpty ? "People" : "People (\(suggestions.count))")
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .foregroundStyle(showPeople || !suggestions.isEmpty ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help("Identify, remember or merge speakers")
                if lanes.count > 1 {
                    Button { position.hideTimeline.toggle() } label: {
                        Image(systemName: "waveform")
                            .foregroundStyle(position.hideTimeline ? Color.secondary : .accentColor)
                    }
                    .buttonStyle(.plain)
                    .help(position.hideTimeline ? "Show speaker timeline" : "Hide speaker timeline")
                    .accessibilityLabel(position.hideTimeline ? "Show speaker timeline" : "Hide speaker timeline")
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 16)

            if lanes.count > 1 && !position.hideTimeline {
                SpeakerTimeline(lanes: lanes, samples: playback.waveformSamples, duration: duration,
                                notes: document.notes ?? [], seek: seek)
            }
        }
    }

    private func closeSearch() {
        showSearch = false
        showFindReplace = false
        transcriptSearch = ""
    }

    private var readingTools: some View {
        HStack(spacing: 14) {
            Text("Transcript").font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 0)
            if !position.following && playback.isPlaying && !showSearch {
                Button("Follow") { seek(playback.currentTime) }
                    .help("Follow playback")
            }
            Button {
                if showSearch { searchFocused = true }
                else { showSearch = true }
            } label: { Image(systemName: "magnifyingglass") }
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityLabel("Find in transcript")
            .help("Find in transcript (⌘F)")
            Button { undoManager?.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(isAnalyzingSpeakers || undoManager?.canUndo != true)
                .accessibilityLabel("Undo")
                .help("Undo")
            if !panelVisible {
                Divider().frame(height: 16)
                Button { openPanel(.summary) } label: { Label("Summary", systemImage: "sparkles") }
                Button { openPanel(.notes) } label: { Label("Notes", systemImage: "note.text") }
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 28)
        .frame(height: 46)
    }

    private var panel: some View {
        VStack(spacing: 0) {
            if showPeople {
                peopleInspector.padding(.horizontal, 16)
            } else {
                HStack(spacing: 12) {
                    Picker("Call details", selection: $position.panel) {
                        Text("Summary").tag(CallReadingPosition.Panel.summary)
                        let count = document.notes?.count ?? 0
                        Text(count > 0 ? "Notes (\(count))" : "Notes").tag(CallReadingPosition.Panel.notes)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Button(action: closePanel) {
                        Image(systemName: "xmark").font(.callout).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(showSearch ? nil : .cancelAction)
                    .accessibilityLabel("Close side panel")
                    .help("Close side panel")
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                if position.panel == .summary {
                    summaryTab
                } else {
                    NotesTab(document: document, focusComposer: $focusComposer, seek: seek, delete: deleteNote)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.paperBackground)
        .overlay(alignment: .leading) { Divider() }
    }

    private var summaryTab: some View {
        Group {
            if let summary = document.summary, !summary.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if document.summaryIsStale == true {
                            Label("Transcript changed since this summary was generated", systemImage: "exclamationmark.circle")
                                .font(.headline)
                                .foregroundStyle(.orange)
                            Text("Regenerate the summary to use the latest transcript, notes, and speaker names.")
                                .foregroundStyle(.secondary)
                            DisclosureGroup("Show previous summary") {
                                SummaryMarkdownView(markdown: summary)
                                    .padding(.top, 8)
                            }
                        } else if let problem = SummaryService.outputProblem(summary) {
                            Label("This summary needs to be regenerated", systemImage: "exclamationmark.circle")
                                .font(.headline)
                                .foregroundStyle(.orange)
                            Text(problem)
                                .foregroundStyle(.secondary)
                            DisclosureGroup("Show previous output") {
                                SummaryMarkdownView(markdown: summary)
                                    .padding(.top, 8)
                            }
                        } else {
                            SummaryMarkdownView(markdown: summary, fontSize: 14, times: sourceTimes)
                                .lineSpacing(3)
                                .environment(\.summaryActions, SummaryActions(
                                    seek: seek, toggle: summaryRequestBlocked ? nil : toggleTask
                                ))
                        }
                        if !summarizing {
                            Button("Regenerate summary", action: summarize)
                                .buttonStyle(.link)
                                .disabled(summaryRequestBlocked || document.segments.isEmpty)
                                .padding(.top, 6)
                        }
                        if summarizing {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Button("Cancel") { summaries.cancel(document.id) }
                                Text("Summarizing…")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
            } else {
                VStack(spacing: 12) {
                    if summarizing {
                        ProgressView().controlSize(.small)
                        Text("Summarizing…").font(.headline)
                        Button("Cancel") { summaries.cancel(document.id) }
                    } else {
                        Image(systemName: "sparkles").font(.title2).foregroundStyle(.secondary)
                        Text("No summary yet").font(.headline)
                        if document.segments.isEmpty {
                            Text("A summary needs a transcript.").foregroundStyle(.secondary)
                        } else if summaryConfigured {
                            Button("Generate Summary", action: summarize)
                                .buttonStyle(.borderedProminent)
                                .disabled(summaryRequestBlocked)
                        } else {
                            Text("Choose a summary provider to get started.").foregroundStyle(.secondary)
                            Button("Open AI Settings") { SettingsPane.select(.ai); openSettings() }
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var reader: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 710
            let width = min(420, max(290, geometry.size.width * 0.37))
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    readingTools
                    if showVideo, !(document.videoTracks ?? []).isEmpty {
                        RecordingVideoView(player: playback.player)
                            .frame(height: min(220, geometry.size.height * 0.38))
                            .background(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .padding(.horizontal, 28)
                            .padding(.bottom, 12)
                    }
                    segmentList
                }
                .frame(maxWidth: .infinity)
                .allowsHitTesting(!(narrow && panelVisible))
                .accessibilityHidden(narrow && panelVisible)
                if !narrow && panelVisible {
                    panel.frame(width: width).transition(.move(edge: .trailing))
                }
            }
            .overlay(alignment: .trailing) {
                if narrow && panelVisible {
                    ZStack(alignment: .trailing) {
                        Color.black.opacity(0.12).onTapGesture { closePanel() }
                        panel.frame(width: min(360, geometry.size.width * 0.62))
                    }
                    .transition(.move(edge: .trailing))
                }
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: panelVisible)
            .onChange(of: narrow, initial: true) { _, compact in
                narrowReader = compact
                if compact && !showPeople && !focusComposer { position.isOpen = false }
            }
        }
    }

    private var transcriptControls: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showSearch || showFindReplace {
                HStack(spacing: 12) {
                    if showFindReplace {
                        findReplaceBar
                    } else {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Find in transcript", text: $transcriptSearch)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                        if !transcriptSearch.isEmpty {
                            let count = timelineRows.count
                            Text(count == 1 ? "1 result" : "\(count) results").foregroundStyle(.secondary)
                        }
                        Button("Replace") { showFindReplace = true }
                    }
                    Button {
                        closeSearch()
                    } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close search")
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.vertical, 10)
                .task(id: showFindReplace) {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    searchFocused = true
                }
                .onExitCommand(perform: closeSearch)
            }
            if !showPeople && (isAnalyzingSpeakers || document.speakerAnalysisStatus == .failed || !suggestions.isEmpty) {
                HStack(spacing: 12) {
                    if isAnalyzingSpeakers {
                        ProgressView().controlSize(.small)
                        Text(speakerAnalysisTitle)
                    } else if suggestions.count == 1, let (id, name) = suggestions.first,
                              let speaker = remoteSpeakers.first(where: { $0.id == id }) {
                        Label("Possible match for \(speaker.name)", systemImage: "waveform")
                        Spacer()
                        suggestionActions(speaker, name: name)
                    } else {
                        Label(suggestions.isEmpty ? speakerAnalysisTitle : "Possible voice matches", systemImage: "waveform")
                        Spacer()
                        Button("Review people") { showPeople = true }.buttonStyle(.link)
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                .padding(.vertical, 10)
            }
            if let suggestion = correctionSuggestions.first {
                correctionSuggestion(suggestion)
            }
        }
        .padding(.horizontal, 28)
    }

    private var segmentList: some View {
        let rows = timelineRows
        let showSpeaker = document.speakers?.isEmpty == false || document.hasSpeakerLabels
        let active = activeSegmentID
        let remote = remoteSpeakers
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        switch row {
                        case .segment(let segment):
                            SegmentRow(
                                segment: segment,
                                speakerName: document.speakerName(for: segment),
                                person: document.speakers?.first { $0.id == segment.speakerID },
                                availableSpeakers: remote,
                                showSpeaker: showSpeaker,
                                startsSpeakerGroup: !transcriptSearch.isEmpty || groupStarts.contains(segment.id),
                                canEditSpeaker: !isAnalyzingSpeakers,
                                isActive: segment.id == active,
                                highlight: transcriptSearch,
                                onSeek: { seek(segment.start) },
                                onAddNote: { compose(at: segment.start) },
                                editKey: .init(documentID: document.id, field: .segment(segment.id)),
                                suggest: { correctionSuggestions = $0 },
                                onSpeakerChange: { speakerID in
                                    _ = applySpeakerEdit("Assign speaker") { $0.assignSpeaker(to: segment.id, speakerID: speakerID) }
                                },
                                onRename: { editingSpeaker = document.speakers?.first { $0.id == segment.speakerID && !$0.isMicrophone } },
                                onMerge: { target in
                                    guard let source = segment.speakerID else { return }
                                    _ = applySpeakerEdit("Merge speakers") { $0.mergeSpeaker(id: source, into: target) }
                                }
                            )
                            .id(row.id)
                        case .note(let note):
                            MeetingNoteRow(
                                note: note,
                                highlight: transcriptSearch,
                                onSeek: { seek(note.time) },
                                editKey: .init(documentID: document.id, field: .note(note.id)),
                                onDelete: { deleteNote(note.id) }
                            )
                            .padding(.vertical, 6)
                            .id(row.id)
                        }
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: 740)
                .padding(.horizontal, 28)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity)
            }
            .overlay {
                if document.segments.isEmpty && (document.notes ?? []).isEmpty {
                    ContentUnavailableView(
                        "No speech detected",
                        systemImage: "waveform.slash",
                        description: Text("The audio didn't contain any recognizable speech.")
                    )
                } else if rows.isEmpty {
                    ContentUnavailableView.search(text: transcriptSearch)
                }
            }
            .scrollPosition($scroll)
            .onChange(of: timelineRows.isEmpty, initial: true) { _, empty in
                guard !restored, !empty else { return }
                restored = true
                if position.following, playback.isPlaying, let activeSegmentID {
                    proxy.scrollTo(TranscriptTimelineRow.ID.segment(activeSegmentID), anchor: .center)
                } else if let offset = appState.readingPositions[document.id]?.scrollOffset, offset > 0 {
                    scroll.scrollTo(y: offset)
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentOffset.y)
            } action: { _, offset in
                if restored && !showSearch { position.scrollOffset = offset }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { position.following = false }
            }
            .onChange(of: jumpTo) { _, target in
                if let target {
                    proxy.scrollTo(target, anchor: .center)
                    jumpTo = nil
                }
            }
            .onChange(of: active) { _, newValue in
                if let newValue, playback.isPlaying, !playback.isScrubbing,
                   position.following, !showSearch, !(NSApp.keyWindow?.firstResponder is NSTextView) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        proxy.scrollTo(TranscriptTimelineRow.ID.segment(newValue), anchor: .center)
                    }
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { appState.selection = .home } label: {
                Label("Recordings", systemImage: "chevron.left").labelStyle(.titleAndIcon)
            }
            .keyboardShortcut(showSearch || panelVisible ? nil : .cancelAction)
            .help("Back to recordings")
        }
        ToolbarItemGroup {
            Button {
                showFindReplace.toggle()
                showSearch = true
            } label: { Label("Find and replace", systemImage: "arrow.left.arrow.right") }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .help("Find and replace (⇧⌘F)")

            Button {
                copyTranscript()
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .help("Copy the full transcript")

            Menu {
                ForEach(ExportFormat.allCases) { format in
                    Button(format.displayName) {
                        Exporter.exportWithPanel(document, format: format)
                    }
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Export the transcript")

            if !(document.videoTracks ?? []).isEmpty {
                Button {
                    showVideo.toggle()
                } label: {
                    Label(showVideo ? "Hide video" : "Show video", systemImage: "video")
                }
            }

            Button {
                summarize()
            } label: {
                Label("Summarize", systemImage: "sparkles")
            }
            .help(summaryConfigured
                  ? "Generate an AI summary"
                  : "Choose a summary provider in Settings → AI Summaries")
            .disabled(summaryRequestBlocked || document.segments.isEmpty)
        }
    }

    private var summaryErrorBinding: Binding<Bool> {
        Binding(get: { summaryError != nil }, set: { if !$0 { summaries.dismissError(document.id) } })
    }

    private var findReplaceBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find", text: $transcriptSearch)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
            Image(systemName: "arrow.right")
                .foregroundStyle(.tertiary)
            TextField("Replace with", text: $replacementText)
                .textFieldStyle(.roundedBorder)
            Toggle("Match case", isOn: $matchCase)
                .toggleStyle(.checkbox)
                .fixedSize()
            Button("Replace All", action: replaceAll)
                .disabled(transcriptSearch.isEmpty)
            if let replaceResult {
                Text(replaceResult)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .font(.callout)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .padding(.top, 4)
    }

    private func correctionSuggestion(_ suggestion: (wrong: String, right: String)) -> some View {
        HStack(spacing: 8) {
            Text("Always replace '\(suggestion.wrong)' with '\(suggestion.right)'?")
                .font(.callout)
            Spacer()
            Button("Add") {
                _ = replacements.addRule(original: suggestion.wrong, replacement: suggestion.right)
                dismissCorrectionSuggestion()
            }
            .buttonStyle(.bordered)
            Button("Dismiss", action: dismissCorrectionSuggestion)
                .buttonStyle(.borderless)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10)))
        .padding(.top, 4)
    }

    private var remoteSpeakers: [DocumentSpeaker] {
        (document.speakers ?? []).filter { !$0.isMicrophone }
    }

    private var isAnalyzingSpeakers: Bool {
        document.speakerAnalysisStatus == .running || document.status == .transcribing
    }

    private func refreshVoiceSuggestions() {
        guard voiceRecognition, let current = library.document(id: document.id) else { suggestions = [:]; return }
        suggestions = current.voiceMatches(using: voices).mapValues(\.name)
    }

    private func edit(_ person: DocumentSpeaker) {
        showPeople = false
        editingSpeaker = person
    }

    private func suggestionActions(_ person: DocumentSpeaker, name: String) -> some View {
        HStack(spacing: 14) {
            Button("Use \(name)") {
                _ = applySpeakerEdit("Confirm voice match") { $0.renameSpeaker(id: person.id, to: name) }
            }
            .help("Apply to \(person.name) in this recording only")
            Button("Dismiss") {
                _ = applySpeakerEdit("Dismiss voice match") { $0.dismissVoiceSuggestion(for: person.id) }
            }
            .foregroundStyle(.secondary)
            .help("Skip this speaker in this recording")
        }
        .buttonStyle(.link)
        .disabled(isAnalyzingSpeakers)
    }

    private var speakerAnalysisTitle: String {
        if isAnalyzingSpeakers { return "Finding speakers on this Mac…" }
        switch document.speakerAnalysisStatus {
        case .complete:
            return document.expectedRemoteSpeakerCount == 1 ? "One other person" : "Speaker analysis complete"
        case .failed: return "Speaker analysis needs attention"
        default: return "Review and name the speakers in this recording"
        }
    }

    private var peopleInspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("People").font(.headline)
                        Spacer()
                        Button { showPeople = false } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(showSearch ? nil : .cancelAction)
                        .accessibilityLabel("Close people")
                        .help("Close people")
                    }
                    Text("Select a speaker to edit their name or remember their voice.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(spacing: 0) {
                    ForEach(document.speakers ?? []) { person in
                        HStack(spacing: 9) {
                            SpeakerAvatar(person: person, size: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                if person.isMicrophone {
                                    Text(person.name).font(.callout.weight(.medium))
                                } else {
                                    Button(person.name) { edit(person) }
                                        .buttonStyle(.plain)
                                        .font(.callout.weight(.medium))
                                        .disabled(isAnalyzingSpeakers)
                                }
                                Text(person.isMicrophone ? "Your microphone" : person.matchedVoiceLabel != nil ? "Voice match" : speakerTurnCount(person.id))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if person.isMicrophone {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .help("Your microphone always belongs to you")
                            } else {
                                Menu { speakerActions(person) } label: {
                                    Image(systemName: "ellipsis.circle")
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .frame(width: 22)
                                .disabled(isAnalyzingSpeakers)
                                .accessibilityLabel("Speaker actions for \(person.name)")
                                .help("Edit or merge this speaker")
                            }
                        }
                        .padding(11)
                        .contextMenu {
                            if !person.isMicrophone { speakerActions(person) }
                        }
                        if let suggestion = suggestions[person.id] {
                            suggestionActions(person, name: suggestion)
                                .padding(.bottom, 10)
                        }
                        if person.id != document.speakers?.last?.id {
                            Divider().padding(.leading, 50)
                        }
                    }
                }
                .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 16))

                if !remoteSpeakers.isEmpty {
                    Menu {
                        ForEach(remoteSpeakers) { target in
                            Button("Keep " + target.name) {
                                _ = applySpeakerEdit("Combine remote speakers") { $0.mergeAllRemoteSpeakers(into: target.id) }
                            }
                        }
                    } label: {
                        Label("Only one other person", systemImage: "person.crop.circle.badge.checkmark")
                            .font(.callout)
                    }
                    .disabled(isAnalyzingSpeakers || (remoteSpeakers.count == 1 && document.expectedRemoteSpeakerCount == 1))
                    .help("Combine all remote labels into the chosen person. You can undo this.")
                }
                HStack(spacing: 6) {
                    TextField("Add a speaker", text: $newSpeakerName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addSpeaker)
                    Button(action: addSpeaker) { Image(systemName: "plus.circle.fill") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Add speaker")
                        .help("Add speaker")
                        .disabled(newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .disabled(isAnalyzingSpeakers)
                if let error = savedPeople.lastError {
                    Text("Saved people: " + error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if document.segments.contains(where: { $0.source != .microphone }) {
                    Divider()
                    Text(speakerAnalysisTitle).font(.callout.weight(.medium))
                    if let error = document.speakerAnalysisError {
                        Text(error).font(.callout).textSelection(.enabled)
                    }
                    if !isAnalyzingSpeakers {
                        if SpeakerDiarizer.modelsReady(for: .selected) {
                            Button(document.speakerAnalysisStatus == .failed ? "Retry speaker analysis" : "Analyze speakers") {
                                queue.retrySpeakerAnalysis(document.id)
                            }
                            .disabled(document.segments.isEmpty || queue.pendingSaveIDs.contains(document.id))
                            Text("Keep your corrections and transcript. Community-1 can match remembered voices.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Download Community-1 to match voices on this Mac.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Speaker settings…") {
                    showPeople = false
                    SettingsPane.select(.speakers)
                    openSettings()
                }
                .buttonStyle(.link)
            }
            .padding(.vertical, 16)
        }
    }

    @ViewBuilder
    private func speakerActions(_ person: DocumentSpeaker) -> some View {
        Button("Edit name…") { edit(person) }
            .disabled(isAnalyzingSpeakers)
        if remoteSpeakers.contains(where: { $0.id != person.id }) {
            Menu("Merge into") {
                ForEach(remoteSpeakers.filter { $0.id != person.id }) { target in
                    Button(target.name) {
                        _ = applySpeakerEdit("Merge speakers") { $0.mergeSpeaker(id: person.id, into: target.id) }
                    }
                }
            }
            .disabled(isAnalyzingSpeakers)
        }
    }

    private func speakerTurnCount(_ id: UUID) -> String {
        let count = document.segments.filter { $0.speakerID == id }.count
        return count == 0 ? "Not assigned yet" : count == 1 ? "1 turn" : "\(count) turns"
    }

    private func refreshSummaryConfigured() {
        Task {
            summaryConfigured = await Task.detached(priority: .utility) { SummaryService.isConfigured }.value
        }
    }

    private func deleteNote(_ noteID: UUID) {
        do {
            _ = try DocumentEditing.deleteNote(noteID, documentID: document.id, library: library)
        } catch {
            documentEditError = error.localizedDescription
        }
    }

    private func dismissCorrectionSuggestion() {
        guard !correctionSuggestions.isEmpty else { return }
        correctionSuggestions.removeFirst()
    }

    private func addSpeaker() {
        if applySpeakerEdit("Add speaker", change: { $0.addRemoteSpeaker(name: newSpeakerName) != nil }) {
            newSpeakerName = ""
        }
    }

    private func saveSpeakerName(_ id: UUID, name: String, savedPersonID: UUID?, savePerson: Bool, remember: Bool) throws {
        let sample = library.document(id: document.id).flatMap { current in
            current.speakers?.first(where: { $0.id == id }).flatMap { current.voiceSample(for: $0) }
        }
        if remember && (sample == nil || !voices.isRecognitionEnabled) { throw DocumentEditing.Failure.speakerUnavailable }
        _ = try DocumentEditing.renameSpeaker(
            id,
            to: name,
            savedPersonID: savedPersonID,
            savePerson: savePerson,
            documentID: document.id,
            library: library,
            savedPeople: savedPeople,
            undoManager: undoManager,
            actionName: "Rename speaker",
            onUndoFailure: { [weak library] in library?.lastError = $0 }
        )
        if remember, let sample, !voices.learn(name: name, embedding: sample) {
            throw DocumentEditing.Failure.save("The name was saved, but the voice was not. " + (voices.lastError ?? "Try again."))
        }
    }

    private func applySpeakerEdit(_ actionName: String, change: (inout ScribeDocument) -> Bool) -> Bool {
        do {
            _ = try DocumentEditing.applySpeakerEdit(
                documentID: document.id,
                library: library,
                undoManager: undoManager,
                actionName: actionName,
                onUndoFailure: { [weak library] in library?.lastError = $0 },
                change: change
            )
            return true
        } catch {
            documentEditError = error.localizedDescription
            return false
        }
    }

    private func replaceAll() {
        guard !transcriptSearch.isEmpty, library.drafts.saveAll(in: library, documentID: document.id) else { return }
        let options: String.CompareOptions = matchCase ? [] : [.caseInsensitive]
        do {
            let changedSegments = try DocumentEditing.replaceAll(
                transcriptSearch,
                with: replacementText,
                options: options,
                documentID: document.id,
                library: library
            )
            replaceResult = changedSegments == 0
                ? "No segments changed"
                : changedSegments == 1 ? "1 segment changed" : "\(changedSegments) segments changed"
        } catch {
            replaceResult = nil
            documentEditError = error.localizedDescription
        }
    }

    private func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Exporter.render(document, as: .txt), forType: .string)
    }

    private func toggleTask(_ index: Int) {
        guard let original = document.summary, var latest = library.document(id: document.id),
              !summaryRequestBlocked, latest.summary == original, latest.summaryIsStale != true,
              let updated = SummaryMarkdown.togglingTask(in: original, block: index) else { return }
        latest.summary = updated
        library.update(latest)
    }

    private func summarize() {
        openPanel(.summary)
        guard summaryConfigured else {
            SettingsPane.select(.ai)
            openSettings()
            return
        }
        summaries.start(document.id)
    }

}

private struct SpeakerNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let speaker: DocumentSpeaker
    let savedPeople: [SavedPerson]
    let suggestion: String?
    let canRemember: Bool
    let voiceRecognition: Bool
    let onSave: (String, UUID?, Bool, Bool) throws -> Void
    @State private var remember = false
    @State private var name: String
    @State private var selectedPersonID: UUID?
    @State private var savePerson = false
    @State private var error: String?

    init(speaker: DocumentSpeaker, savedPeople: [SavedPerson], suggestion: String?,
         canRemember: Bool, voiceRecognition: Bool, onSave: @escaping (String, UUID?, Bool, Bool) throws -> Void) {
        self.suggestion = suggestion
        self.canRemember = canRemember
        self.voiceRecognition = voiceRecognition
        self.speaker = speaker
        self.savedPeople = savedPeople
        self.onSave = onSave
        _name = State(initialValue: speaker.name)
        _selectedPersonID = State(initialValue: speaker.savedPersonID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Name this speaker").font(.title2.bold())
                Text(speaker.matchedVoiceLabel == nil ? "A name change applies to this recording." : "Kleio matched this voice. You can correct the name here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 12) {
                if let suggestion {
                    Button("Use " + suggestion) { name = suggestion }
                        .buttonStyle(.link)
                }
                TextField("Speaker name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: name) { _, updated in
                        if let person = savedPeople.first(where: { $0.id == selectedPersonID }), person.name != updated {
                            selectedPersonID = nil
                        }
                    }
                Picker("Saved person", selection: $selectedPersonID) {
                    Text("Choose a saved person").tag(UUID?.none)
                    ForEach(savedPeople) { person in
                        Text(person.name).tag(Optional(person.id))
                    }
                }
                .onChange(of: selectedPersonID) { _, id in
                    if let person = savedPeople.first(where: { $0.id == id }) {
                        name = person.name
                        savePerson = false
                    }
                }
                if selectedPersonID == nil {
                    Toggle("Save name in People", isOn: remember ? .constant(true) : $savePerson)
                        .font(.callout).disabled(remember)
                }
                if canRemember {
                    Toggle("Remember this voice on this Mac", isOn: $remember)
                    Text("Use this name for clear voice matches. Review uncertain matches in People.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(voiceRecognition ? "Voice matching needs a distinct speaker with at least three seconds of speech. Use Analyze speakers with Community-1 in People." : "Voice matching is off in Speaker settings.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let label = speaker.matchedVoiceLabel {
                    Button("Remove voice match") { name = label; remember = false; savePerson = false }
                        .buttonStyle(.link)
                }
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save name") {
                    do {
                        try onSave(name, selectedPersonID, savePerson || remember, remember)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || (remember && VoiceProfileStore.isPlaceholder(name.trimmingCharacters(in: .whitespacesAndNewlines))))
            }
        }
        .padding(24)
        .frame(width: 400)
    }
}

struct DocumentTextField: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var replacements: ReplacementStore
    @FocusState private var focused: Bool
    let key: DocumentDrafts.Key
    let saved: String
    var placeholder = ""
    var axis: Axis = .vertical
    var focusOnAppear = false
    var suggest: ([(wrong: String, right: String)]) -> Void = { _ in }
    var onFinish: () -> Void = {}

    var body: some View {
        let drafts = library.drafts
        let failed = drafts.failed.contains(key)
        HStack(alignment: .firstTextBaseline) {
            TextField(placeholder, text: Binding(
                get: { drafts.text[key] ?? saved },
                set: { drafts.text[key] = $0 }
            ), axis: axis)
            .textFieldStyle(.plain)
            .focused($focused)
            .onAppear { if focusOnAppear { focused = true } }
            .onSubmit { commit() }
            .onChange(of: focused) { _, active in
                if !active && !drafts.failed.contains(key) { commit() }
            }
            .onDisappear {
                if drafts.text[key] != nil && !drafts.failed.contains(key) { commit() }
            }
            if failed {
                Button("Retry Save") { commit() }
                    .font(.caption)
                    .buttonStyle(.link)
                    .accessibilityLabel("Retry saving this edit")
                Button("Revert") {
                    drafts.discard(key)
                    onFinish()
                }
                .font(.caption)
                .buttonStyle(.link)
                .help("Discard this unsaved edit")
            }
        }
    }

    private func commit() {
        if library.drafts.save(key, in: library, rules: replacements.rules, suggest: suggest) { onFinish() }
    }
}

struct SegmentRow: View {
    let segment: TranscriptSegment
    let speakerName: String
    let person: DocumentSpeaker?
    let availableSpeakers: [DocumentSpeaker]
    let showSpeaker: Bool
    let startsSpeakerGroup: Bool
    let canEditSpeaker: Bool
    let isActive: Bool
    let highlight: String
    let onSeek: () -> Void
    let onAddNote: () -> Void
    let editKey: DocumentDrafts.Key
    let suggest: ([(wrong: String, right: String)]) -> Void
    let onSpeakerChange: (UUID) -> Void
    let onRename: () -> Void
    let onMerge: (UUID) -> Void

    @EnvironmentObject private var library: LibraryStore
    @State private var isEditing = false

    private var isMicrophone: Bool { segment.source == .microphone || person?.isMicrophone == true }

    var body: some View {
        let heading = showSpeaker && startsSpeakerGroup
        HStack(alignment: .top, spacing: 12) {
            if showSpeaker {
                ZStack {
                    if heading, let person { SpeakerAvatar(person: person, size: 34) }
                }
                .frame(width: 34)
            }
            VStack(alignment: .leading, spacing: 5) {
                if heading {
                    HStack(spacing: 8) {
                        if isMicrophone {
                            Text(speakerName)
                                .foregroundStyle(.blue)
                                .help("Your microphone always belongs to you")
                        } else {
                            Button(action: onRename) {
                                Text(speakerName.isEmpty ? "Speaker" : speakerName)
                                    .foregroundStyle(speakerTint(person))
                            }
                            .buttonStyle(.plain)
                            .disabled(!canEditSpeaker || person == nil)
                            .help("Edit the name or remember this voice")
                            if person?.matchedVoiceLabel != nil {
                                Image(systemName: "waveform.badge.checkmark")
                                    .foregroundStyle(speakerTint(person))
                                    .accessibilityLabel("Voice match")
                                    .help("Matched on this Mac. Click the name to correct it.")
                            }
                            Menu { speakerMenu } label: {
                                Image(systemName: "ellipsis").foregroundStyle(.secondary)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .frame(width: 20)
                            .disabled(!canEditSpeaker)
                            .accessibilityLabel("Speaker actions for " + speakerName)
                            .help("Rename, merge or reassign")
                        }
                        Spacer()
                        turnActions
                    }
                    .lineLimit(1)
                    .font(.system(size: 14, weight: .semibold))
                }
                if !highlight.isEmpty && !isEditing && !library.drafts.failed.contains(editKey) {
                    Text(highlightedTranscriptText(segment.text, query: highlight))
                        .font(.system(size: 16))
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { isEditing = true }
                } else {
                    DocumentTextField(key: editKey, saved: segment.text, focusOnAppear: isEditing,
                                      suggest: suggest, onFinish: { isEditing = false })
                        .font(.system(size: 16))
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !heading { turnActions }
        }
        .padding(.vertical, 6)
        .background {
            if isActive {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.accentColor.opacity(0.08))
                    .overlay(alignment: .leading) {
                        Capsule().fill(.tint).frame(width: 3).padding(.vertical, 8)
                    }
                    .padding(.horizontal, -10)
            }
        }
        .padding(.top, heading ? 6 : 0)
        .contextMenu {
            Button("Add note here", action: onAddNote)
            if !isMicrophone { speakerMenu }
        }
    }

    private var turnActions: some View {
        HStack(spacing: 12) {
            Button(action: onAddNote) {
                Image(systemName: "square.and.pencil").font(.callout)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Add note at \(segment.start.clockString)")
            .help("Add a note to this turn")
            Button(action: onSeek) {
                Text(segment.start.clockString)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Jump playback here")
        }
    }

    @ViewBuilder
    private var speakerMenu: some View {
        Button("Edit speaker name…", action: onRename)
            .disabled(!canEditSpeaker || person == nil)
        if availableSpeakers.contains(where: { $0.id != segment.speakerID }) {
            Menu("Merge this speaker into") {
                ForEach(availableSpeakers.filter { $0.id != segment.speakerID }) { target in
                    Button(target.name) { onMerge(target.id) }
                }
            }
            .disabled(!canEditSpeaker || person == nil)
            Divider()
            Menu("Assign this turn to") {
                ForEach(availableSpeakers) { target in
                    Button {
                        onSpeakerChange(target.id)
                    } label: {
                        if target.id == segment.speakerID {
                            Label(target.name, systemImage: "checkmark")
                        } else {
                            Text(target.name)
                        }
                    }
                }
            }
            .disabled(!canEditSpeaker)
        }
    }
}

private enum SpeakerPalette {
    private static let light: [NSColor] = [
        .init(srgbRed: 0.48, green: 0.30, blue: 0.66, alpha: 1),
        .init(srgbRed: 0.12, green: 0.43, blue: 0.32, alpha: 1),
        .init(srgbRed: 0.64, green: 0.32, blue: 0.07, alpha: 1),
        .init(srgbRed: 0.62, green: 0.26, blue: 0.42, alpha: 1),
        .init(srgbRed: 0.09, green: 0.43, blue: 0.49, alpha: 1),
        .init(srgbRed: 0.31, green: 0.35, blue: 0.62, alpha: 1)
    ]
    private static let dark: [NSColor] = [
        .init(srgbRed: 0.75, green: 0.64, blue: 0.92, alpha: 1),
        .init(srgbRed: 0.52, green: 0.77, blue: 0.64, alpha: 1),
        .init(srgbRed: 0.89, green: 0.69, blue: 0.43, alpha: 1),
        .init(srgbRed: 0.88, green: 0.59, blue: 0.71, alpha: 1),
        .init(srgbRed: 0.46, green: 0.76, blue: 0.81, alpha: 1),
        .init(srgbRed: 0.63, green: 0.67, blue: 0.93, alpha: 1)
    ]
    static let colors: [Color] = (0..<light.count).map { index in
        Color(nsColor: NSColor(name: nil) { appearance in
            Theme.isDark(appearance) ? dark[index] : light[index]
        })
    }
}

func speakerTint(_ person: DocumentSpeaker?) -> Color {
    guard let person, !person.isMicrophone else { return .blue }
    let hash = person.name.lowercased().unicodeScalars.reduce(UInt64(5_381)) { ($0 &* 33) &+ UInt64($1.value) }
    return SpeakerPalette.colors[Int(hash % UInt64(SpeakerPalette.colors.count))]
}

struct SpeakerAvatar: View {
    let person: DocumentSpeaker
    let size: CGFloat

    private var initials: String {
        if person.name.hasPrefix("Speaker "), let index = Int(person.name.dropFirst(8)) { return "\(index)" }
        let parts = person.name.split(whereSeparator: \.isWhitespace)
        guard let first = parts.first?.first else { return "?" }
        return (String(first) + (parts.count > 1 ? String(parts.last?.prefix(1) ?? "") : "")).uppercased()
    }

    var body: some View {
        let tint = speakerTint(person)
        Group {
            if person.isMicrophone { Image(systemName: "mic.fill") }
            else { Text(initials).lineLimit(1).minimumScaleFactor(0.6) }
        }
        .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .background(tint.opacity(0.14), in: Circle())
        .background(Theme.cardBackground, in: Circle())
        .accessibilityHidden(true)
    }
}

private struct RecordingVideoView: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }
}

struct MeetingNoteRow: View {
    let note: MeetingNote
    var highlight: String = ""
    let onSeek: () -> Void
    let editKey: DocumentDrafts.Key
    let onDelete: () -> Void

    @EnvironmentObject private var library: LibraryStore
    @State private var isEditing = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button(action: onSeek) {
                Text(note.time.clockString)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .help("Jump playback here")
            .frame(width: 56, alignment: .trailing)

            Button { isEditing = true } label: { Image(systemName: "note.text") }
                .buttonStyle(.plain)
                .foregroundStyle(.orange)
                .accessibilityLabel("Edit note")

            if isEditing || library.drafts.failed.contains(editKey) {
                DocumentTextField(key: editKey, saved: note.text, placeholder: "Note",
                                  focusOnAppear: isEditing, onFinish: { isEditing = false })
            } else if highlight.isEmpty {
                Text(verbatim: note.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(highlightedTranscriptText(note.text, query: highlight))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.10)))
        .contextMenu {
            Button("Edit") {
                isEditing = true
            }
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}

/// Bottom playback bar: transport controls, scrubber, and speed.
struct PlayerBar: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var recording: RecordingSession
    let samples: [Float]
    let seek: (TimeInterval) -> Void
    let addNote: () -> Void

    private static let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        HStack(spacing: 12) {
            Button { seek(playback.currentTime - 15) } label: {
                Image(systemName: "gobackward.15")
            }
            .accessibilityLabel("Back 15 seconds")
            .help("Back 15 seconds")

            Button { playback.togglePlay() } label: {
                Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(Color.accentColor)
            }
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
            .disabled(recording.isBusy || playback.player == nil)
            .help(recording.isBusy ? "Playback pauses during recording" : playback.isPlaying ? "Pause" : "Play")

            Button { seek(playback.currentTime + 15) } label: {
                Image(systemName: "goforward.15")
            }
            .accessibilityLabel("Forward 15 seconds")
            .help("Forward 15 seconds")

            Text(playback.currentTime.clockString)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()

            StaticWaveformView(
                samples: samples,
                progress: playback.duration > 0 ? playback.currentTime / playback.duration : 0,
                onScrubChanged: { playback.scrub(to: $0 * playback.duration) },
                onSeek: { seek($0 * playback.duration) }
            )
            .frame(height: 38)

            Text(playback.duration.clockString)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()

            Menu {
                ForEach(Self.rates, id: \.self) { rate in
                    Button {
                        playback.rate = rate
                    } label: {
                        HStack {
                            Text(rateLabel(rate))
                            if playback.rate == rate { Image(systemName: "checkmark") }
                        }
                    }
                }
            } label: {
                Text(rateLabel(playback.rate))
                    .font(.callout.monospacedDigit())
            }
            .menuStyle(.borderlessButton)
            .frame(width: 48)
            .help("Playback speed")
            Button(action: addNote) { Label("Add note", systemImage: "square.and.pencil") }
                .fixedSize()
                .buttonStyle(.bordered)
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .help("Add a note here (⇧⌘N)")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == 1.0 ? "1×" : String(format: "%g×", rate)
    }
}

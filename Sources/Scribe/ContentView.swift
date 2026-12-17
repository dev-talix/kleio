import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var modelManager: ModelManager
    @EnvironmentObject private var queue: TranscriptionQueue
    @EnvironmentObject private var recording: RecordingSession
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var importer: Importer
    @StateObject private var playback = PlaybackController()

    @State private var searchText = ""
    @State private var dropTargeted = false

    var body: some View {
        NavigationSplitView {
            SidebarView(searchText: $searchText)
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            detail
                .safeAreaInset(edge: .top, spacing: 0) {
                    if importer.isBusy {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Importing files, \(importer.completedFiles) of \(importer.totalFiles) finished")
                            Spacer()
                        }
                        .font(.callout).padding(12).background(.bar)
                    }
                    DocumentJobStatusView()
                    if recording.isRecording || recording.isFinalizing || recording.hasPendingSave {
                        RecordingStatusBar()
                    }
                }
        }
        .searchable(text: $searchText, placement: .sidebar, prompt: "Search recordings")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if appState.selection != .home {
                    RecordMenu()
                    ImportMenu()
                }
            }
        }
        .fileImporter(
            isPresented: $appState.showImporter,
            allowedContentTypes: Importer.supportedTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    importer.recordError(error.localizedDescription)
                }
            case .success(let urls):
                let mode = appState.importMode
                Task {
                    switch mode {
                    case .files:
                        let ids = await importer.importFiles(urls, library: library, queue: queue)
                        if let first = ids.first { appState.select(document: first) }
                    case .podcast:
                        if let id = await importer.importPodcast(urls, library: library, queue: queue) {
                            appState.select(document: id)
                        }
                    }
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        .overlay {
            if dropTargeted {
                DropOverlay()
            }
        }
        .environmentObject(playback)
        .onReceive(appState.$selection.removeDuplicates()) { selection in
            guard let id = playback.documentID else { return }
            if selection != .home && selection != .document(id) { playback.unload() }
        }
        .onReceive(library.$documents) { documents in
            let ids = Set(documents.map(\.id))
            appState.readingPositions = appState.readingPositions.filter { ids.contains($0.key) }
            guard let id = playback.documentID else { return }
            guard let current = documents.first(where: { $0.id == id }) else {
                playback.unload()
                return
            }
            if [.recording, .queued, .transcribing].contains(current.status)
                || (current.status != .ready && appState.selection == .home) { playback.unload() }
        }
        .onReceive(recording.$isStarting) { starting in
            if starting { playback.pause() }
        }
        .onDisappear { playback.unload() }
        .alert("Library Problem", isPresented: Binding(
            get: { library.lastError != nil },
            set: { if !$0 { library.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.lastError ?? "")
        }
        .alert("Recording Problem", isPresented: recordingErrorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(recording.lastError ?? "")
        }
        .alert("Import Problem", isPresented: Binding(
            get: { !importer.errors.isEmpty },
            set: { if !$0 { importer.dismissErrors() } }
        )) {
            Button("OK", role: .cancel) { importer.dismissErrors() }
        } message: {
            Text(importer.errors.joined(separator: "\n"))
        }
    }

    private var detail: some View {
        let selected = appState.selectedDocumentID.flatMap { library.document(id: $0) }
        let showHome = appState.selection == .home || (appState.selectedDocumentID != nil && selected == nil)
        return ZStack {
            // Keep the library's actual scroll position and filter while a call is open.
            HomeView(searchText: searchText)
                .opacity(showHome ? 1 : 0)
                .disabled(!showHome)
                .accessibilityHidden(!showHome)
                .allowsHitTesting(showHome)

            if let selected {
                DocumentDetailView(document: selected)
                    .id(selected.id)
                    .background(Theme.paperBackground)
            } else if case .meeting(let id) = appState.selection {
                MeetingDetailView(meetingID: id)
            }
        }
    }

    private var recordingErrorBinding: Binding<Bool> {
        Binding(
            get: { recording.lastError != nil },
            set: { if !$0 { recording.lastError = nil } }
        )
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in files {
                let (url, error): (URL?, Error?) = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { url, error in continuation.resume(returning: (url, error)) }
                }
                if let url {
                    urls.append(url.standardizedFileURL)
                } else {
                    importer.recordError(error?.localizedDescription ?? "Kleio couldn't read the dropped file. Try Import files.")
                }
            }
            let ids = await importer.importFiles(urls, library: library, queue: queue)
            if let first = ids.first { appState.select(document: first) }
        }
        return true
    }
}

private struct ImportMenu: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Menu {
            Button { appState.presentImporter(.files) } label: {
                Label("Audio or Video Files…", systemImage: "waveform")
            }
            Button { appState.presentImporter(.podcast) } label: {
                Label("Podcast Speaker Tracks…", systemImage: "person.2.wave.2")
            }
        } label: {
            Label("Import", systemImage: "square.and.arrow.down")
        }
        .help("Transcribe an audio or video file (⌘O)")
    }
}

/// The red Record button + mode menu in the toolbar.
struct RecordMenu: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var recording: RecordingSession
    @EnvironmentObject private var queue: TranscriptionQueue
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if recording.isRecording {
            Button {
                let id = recording.activeDocumentID
                recording.stop(library: library, queue: queue)
                if let id { appState.select(document: id) }
            } label: {
                Label("Stop", systemImage: "stop.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("Stop recording and transcribe")
            .disabled(recording.isFinalizing)
        } else {
            Menu {
                ForEach(RecordingMode.allCases) { mode in
                    Button {
                        start(mode)
                    } label: {
                        Label(mode.title, systemImage: mode.icon)
                    }
                }
            } label: {
                Label("Record", systemImage: "record.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("Start a new recording")
            .disabled(recording.isBusy)
        }
    }

    private func start(_ mode: RecordingMode) {
        Task {
            await recording.startUsingPreferences(mode: mode, library: library)
            if let id = recording.activeDocumentID { appState.select(document: id) }
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var calendarSync: CalendarSync
    @Binding var searchText: String

    private var filtered: [ScribeDocument] {
        guard !searchText.isEmpty else { return library.documents }
        return library.documents.filter { $0.matchesLibrarySearch(searchText) }
    }

    private var documentGroups: [DocumentGroup] {
        let calendar = Calendar.current
        let now = Date()
        let previousWeekStart = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now)) ?? now

        var today: [ScribeDocument] = []
        var yesterday: [ScribeDocument] = []
        var previous7Days: [ScribeDocument] = []
        var older: [ScribeDocument] = []

        for document in filtered {
            if calendar.isDateInToday(document.createdAt) {
                today.append(document)
            } else if calendar.isDateInYesterday(document.createdAt) {
                yesterday.append(document)
            } else if document.createdAt >= previousWeekStart {
                previous7Days.append(document)
            } else {
                older.append(document)
            }
        }

        return [
            DocumentGroup(title: "Today", documents: today),
            DocumentGroup(title: "Yesterday", documents: yesterday),
            DocumentGroup(title: "Previous 7 Days", documents: previous7Days),
            DocumentGroup(title: "Older", documents: older)
        ].filter { !$0.documents.isEmpty }
    }

    private var upcomingMeetings: [Meeting] {
        let now = Date()
        let cutoff = now.addingTimeInterval(7 * 24 * 60 * 60)
        return calendarSync.upcomingMeetings.filter { $0.start >= now && $0.start <= cutoff }
    }

    var body: some View {
        List(selection: $appState.selection) {
            Section {
                Label("Home", systemImage: "house")
                    .tag(MainSelection.home)
            }

            ForEach(documentGroups) { group in
                Section(group.title) {
                    ForEach(group.documents) { document in
                        SidebarRow(document: document)
                            .tag(MainSelection.document(document.id))
                    }
                }
            }

            // The section stays visible whenever sync is on, so an empty list
            // explains itself instead of silently vanishing.
            if calendarSync.isEnabled {
                Section("Upcoming") {
                    if calendarSync.authorizationStatus != .fullAccess {
                        Button {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Label("Grant calendar access…", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .help("Kleio needs Calendar access to show your upcoming events")
                    } else if upcomingMeetings.isEmpty {
                        Text("No events in the next 7 days")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(upcomingMeetings) { meeting in
                            UpcomingMeetingRow(meeting: meeting)
                                .tag(MainSelection.meeting(meeting.id))
                        }
                    }
                }
            }
            if !searchText.isEmpty && filtered.isEmpty {
                Text("No matching recordings")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SidebarSettingsButton()
        }
    }
}

/// Pinned below the sidebar list, aligned with the rows above it.
private struct SidebarSettingsButton: View {
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            SettingsLink {
                HStack(spacing: 8) {
                    Image(systemName: "gearshape")
                        .frame(width: 20)
                    Text("Settings")
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .help("Open Settings (⌘,)")
        }
    }
}

private struct DocumentGroup: Identifiable {
    let title: String
    let documents: [ScribeDocument]

    var id: String { title }
}

private struct UpcomingMeetingRow: View {
    let meeting: Meeting

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color(nsColor: meeting.calendarColor))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title)
                    .lineLimit(1)
                Text(MeetingPresentation.relativeStart(for: meeting.start))
                    .font(Theme.metaValue)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if let provider = MeetingPresentation.providerName(for: meeting.joinURL) {
                Text(provider)
                    .font(Theme.metaLabel)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}

struct SidebarRow: View {
    @EnvironmentObject private var queue: TranscriptionQueue
    let document: ScribeDocument

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            statusIcon
                .frame(width: 20, height: 20)
                .alignmentGuide(.firstTextBaseline) { dimensions in
                    dimensions[VerticalAlignment.center]
                }
            VStack(alignment: .leading, spacing: 5) {
                Text(document.title)
                    .font(.body.weight(.regular))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 7)
        .modifier(RecordingActions(document: document))
    }

    private var subtitle: String {
        let date = document.createdAt.formatted(date: .abbreviated, time: .shortened)
        switch document.status {
        case .recording: return "Recording…"
        case .queued: return "Waiting to transcribe…"
        case .transcribing:
            let pct = Int(((queue.progress[document.id] ?? 0) * 100).rounded())
            return "Transcribing… \(pct)%"
        case .failed: return "Failed, \(date)"
        case .recovered: return "Recovered, needs transcription"
        case .ready: return "\(date) · \(document.duration.clockString)"
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch document.status {
        case .recording:
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary)
        case .transcribing:
            ProgressView().controlSize(.small)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        case .recovered:
            Image(systemName: "bandage.fill").foregroundStyle(.orange)
        case .ready:
            Image(systemName: document.videoTracks?.isEmpty == false ? "video" : document.kind == .recording ? "waveform" : "doc.text")
                .foregroundStyle(.secondary)
        }
    }
}

private struct RecordingActions: ViewModifier {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var recording: RecordingSession
    @EnvironmentObject private var queue: TranscriptionQueue
    @EnvironmentObject private var summaries: SummaryJobs
    @EnvironmentObject private var appState: AppState
    let document: ScribeDocument
    @State private var confirmRemoval = false
    @State private var confirmReplacement = false

    private var isBusy: Bool {
        recording.activeDocumentID == document.id || library.hasPendingRecordingSave(document.id)
            || queue.currentDocumentID == document.id || queue.pendingSaveIDs.contains(document.id)
            || summaries.runningIDs.contains(document.id) || summaries.pendingSaveIDs.contains(document.id)
            || [.recording, .queued, .transcribing].contains(document.status)
    }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button(document.segments.isEmpty ? "Transcribe" : "Re-transcribe…") {
                    if document.segments.isEmpty { queue.enqueue(document.id) }
                    else { confirmReplacement = true }
                }
                .disabled(isBusy)
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([library.folder(for: document.id)])
                }
                Divider()
                Button("Move to Trash…", role: .destructive) { confirmRemoval = true }
                    .disabled(isBusy)
            }
            .confirmationDialog("Move \"\(document.title)\" to the Trash?", isPresented: $confirmRemoval) {
                Button("Move to Trash", role: .destructive) {
                    guard !isBusy, library.delete(document, moveToTrash: true) else { return }
                    if appState.selectedDocumentID == document.id { appState.selection = .home }
                }
            } message: {
                Text("This moves the recording, transcript, notes and summary to the Trash. Imported originals stay in place.")
            }
            .confirmationDialog("Replace the transcript for \"\(document.title)\"?", isPresented: $confirmReplacement) {
                Button("Re-transcribe", role: .destructive) {
                    guard !isBusy else { return }
                    queue.enqueue(document.id)
                }
            } message: {
                Text("A new transcript will replace your edits and speaker labels. The recording and notes will stay in your library.")
            }
    }
}

private struct LibraryPlayer: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if let id = playback.documentID, let document = library.document(id: id),
           playback.player != nil, playback.duration > 0 {
            Divider()
            HStack(spacing: 14) {
                Button { playback.togglePlay() } label: {
                    Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(Color.accentColor)
                }
                .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
                Button { appState.select(document: id) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(document.title).font(.headline).lineLimit(1)
                        Text("Return to call").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 205, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .help("Return to call")
                Text(playback.currentTime.clockString).monospacedDigit()
                StaticWaveformView(
                    samples: playback.waveformSamples,
                    progress: playback.currentTime / playback.duration,
                    onScrubChanged: { playback.scrub(to: $0 * playback.duration) },
                    onSeek: { playback.endScrub(at: $0 * playback.duration) }
                )
                .frame(height: 30)
                Text(playback.duration.clockString).monospacedDigit()
                Button { playback.unload() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close player")
                    .help("Close player")
            }
            .buttonStyle(.plain)
            .font(.callout)
            .padding(.horizontal, 28)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }
}

/// App shortcuts and capture options stay together so the target is visible before starting.
struct HomeView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var recording: RecordingSession
    @EnvironmentObject private var modelManager: ModelManager
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var calendarSync: CalendarSync
    @StateObject private var shortcuts = AppShortcutStore()
    @Environment(\.openSettings) private var openSettings
    @AppStorage("recordingVideoEnabled") private var videoEnabled = false
    @AppStorage("recordingVideoMode") private var videoMode = "window"
    @AppStorage("expectedRemoteSpeakerCount") private var speakerCount = 0
    @AppStorage("microphoneSpeakerName") private var microphoneName = "Me"
    @AppStorage("preferredInputDeviceUID") private var inputUID = ""
    @AppStorage(AudioDevices.preferredOutputDeviceUIDKey) private var outputUID = ""
    @AppStorage("meetingMuteSyncEnabled") private var meetingMuteSyncEnabled = false
    @AppStorage("speakerDetectionModel") private var speakerModel = "community1"
    @State private var devices = AudioDevices.inputDevices()
    @State private var outputDevices = AudioDevices.outputDevices()
    @State private var showCaptureSettings = false
    let searchText: String
    @State private var filter: RecordingFilter = .all

    private var canStart: Bool { !recording.isBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Recordings").font(Theme.displayTitle(size: 28))
                Spacer()
                ImportMenu().fixedSize()
                RecordMenu().fixedSize()
            }
            .controlSize(.large)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 20)
            .padding(.bottom, 16)
            .padding(.horizontal, 28)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if searchText.isEmpty {
                        recorder
                        if calendarSync.isEnabled && calendarSync.upcomingMeetings.contains(where: {
                            $0.isMeeting && Calendar.current.isDateInToday($0.start)
                        }) {
                            UpNextStrip()
                        }
                    }
                    recordingList
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 32)
            }
            if !recording.isBusy && appState.selection == .home { LibraryPlayer() }
        }
        .background(Theme.cardBackground)
    }

    private var recordingList: some View {
        let results = library.documents.filter { filter.includes($0) && $0.matchesLibrarySearch(searchText) }
        let grouped = Dictionary(grouping: results) { Calendar.current.startOfDay(for: $0.createdAt) }
        return LazyVStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 18) {
                ForEach(RecordingFilter.allCases, id: \.self) { category in
                    Button { filter = category } label: {
                        Text(category.rawValue)
                            .font(.system(size: 13, weight: filter == category ? .semibold : .medium))
                            .foregroundStyle(filter == category ? Color.primary : .secondary)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if filter == category { Capsule().fill(.tint).frame(height: 2) }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == category ? .isSelected : [])
                }
                Spacer()
                Text("\(results.count) \(results.count == 1 ? "recording" : "recordings")")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if results.isEmpty {
                Group {
                    if !searchText.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else if library.documents.isEmpty {
                        ContentUnavailableView("No recordings yet", systemImage: "waveform", description:
                            Text("Record a conversation or drop audio and video files here."))
                    } else {
                        ContentUnavailableView {
                            Label("No \(filter.rawValue.lowercased())", systemImage: "tray")
                        } actions: {
                            Button("Show all recordings") { filter = .all }
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 210)
            }
            ForEach(grouped.keys.sorted(by: >), id: \.self) { day in
                Text(Calendar.current.isDateInToday(day) ? "Today" : Calendar.current.isDateInYesterday(day)
                     ? "Yesterday" : day.formatted(date: .long, time: .omitted))
                    .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.top, 22).padding(.bottom, 4)
                ForEach(grouped[day] ?? []) { document in
                    RecordingRow(document: document)
                    Divider().padding(.leading, 52)
                }
            }
        }
    }

    @ViewBuilder
    private var modelControl: some View {
        if modelManager.downloadedVariants.isEmpty {
            Button {
                SettingsPane.select(.models)
                openSettings()
            } label: {
                if modelManager.downloadProgress.isEmpty {
                    Label("Choose model…", systemImage: "arrow.down.circle")
                } else {
                    HStack { ProgressView().controlSize(.small); Text("View downloads") }
                }
            }
            .buttonStyle(.link)
        } else {
            modelMenu
        }
    }

    private var modelMenu: some View {
        Menu {
            ForEach(TranscriptionModelEngine.allCases, id: \.self) { engine in
                let models = ModelManager.catalog.filter { $0.engine == engine && modelManager.isDownloaded($0.variant) }
                if !models.isEmpty {
                    Section(engine.title) {
                        ForEach(models) { model in
                            Button {
                                modelManager.selectedVariant = model.variant
                            } label: {
                                if model.variant == modelManager.selectedVariant {
                                    Label(model.displayName, systemImage: "checkmark")
                                } else { Text(model.displayName) }
                            }
                        }
                    }
                }
            }
            Divider()
            Button("Manage Models…") { SettingsPane.select(.models); openSettings() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                Text(ModelManager.displayName(for: modelManager.selectedVariant)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Transcription model")
        .accessibilityValue(ModelManager.displayName(for: modelManager.selectedVariant))
        .help("Transcription model")
    }

    private var recorder: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Quick record").font(.headline)
                Spacer()
                Button(action: addShortcut) { Label("Add app", systemImage: "plus") }
                    .buttonStyle(.link)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 112), spacing: 6)], alignment: .leading, spacing: 8) {
                Button { start(.microphoneOnly) } label: {
                    AppTile(title: "Voice memo") { captureIcon("mic.fill", tint: .orange) }
                }
                .help("Record your microphone only")
                Button { start(.meeting) } label: {
                    AppTile(title: "Mac audio") { captureIcon("desktopcomputer", tint: .blue) }
                }
                .help("Record every app and your microphone")
                ForEach(shortcuts.shortcuts) { shortcut in
                    Button { start(.meeting, shortcut: shortcut) } label: {
                        AppTile(title: shortcut.name) {
                            Image(nsImage: shortcut.icon).resizable().frame(width: 36, height: 36)
                        }
                    }
                    .help("Record \(shortcut.name) and your microphone. Browsers include all audible tabs.")
                    .contextMenu {
                        if let url = shortcut.applicationURL {
                            Button("Open \(shortcut.name)") { NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
                        }
                        Button("Remove Shortcut", role: .destructive) { shortcuts.remove(shortcut) }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!canStart)
            Divider()
            HStack(spacing: 14) {
                deviceSummary
                videoOptions
                Spacer(minLength: 0)
                modelControl
            }
            if modelManager.downloadedVariants.isEmpty, modelManager.downloadProgress.isEmpty {
                Text("Choose a transcription model to use Kleio offline.").foregroundStyle(.secondary).font(.callout)
            }
            speakerSetupNotices
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(Theme.paperBackground, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
    }

    private func captureIcon(_ icon: String, tint: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 32, height: 32)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
    }

    /// A disconnected choice falls back to the system default when recording starts.
    private func deviceName(_ uid: String, in devices: [AudioDevice]) -> String {
        devices.first { $0.uid == uid }?.name ?? "System default"
    }

    private var participantsLabel: String {
        speakerCount == 1 ? "1 other person" : speakerCount > 1 ? "\(speakerCount) other people" : "Auto-detect speakers"
    }

    private var deviceSummary: some View {
        Button { showCaptureSettings.toggle() } label: {
            Label("Recording options", systemImage: "slider.horizontal.3")
                .font(.callout.weight(.medium))
        }
        .buttonStyle(.plain)
        .disabled(!canStart)
        .accessibilityLabel("Recording options")
        .accessibilityValue("Microphone: \(deviceName(inputUID, in: devices)), output: \(deviceName(outputUID, in: outputDevices)), \(participantsLabel)")
        .help("Choose your microphone, headset, and number of other participants")
        .popover(isPresented: $showCaptureSettings, arrowEdge: .bottom) { captureSettings }
    }

    private var captureSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Recording options").font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                Text("Microphone").font(.callout.weight(.medium))
                Picker("Microphone", selection: $inputUID) {
                    Text("System default").tag("")
                    ForEach(devices) { Text($0.name).tag($0.uid) }
                }.labelsHidden()
                Text("Labelled as \(microphoneName.isEmpty ? "Me" : microphoneName) in transcripts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Headset or speakers").font(.callout.weight(.medium))
                Picker("Headset or speakers", selection: $outputUID) {
                    Text("System default").tag("")
                    ForEach(outputDevices) { Text($0.name).tag($0.uid) }
                }.labelsHidden()
                Text("Choose the device your call plays on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Other participants").font(.callout.weight(.medium))
                RemoteSpeakerCountPicker(selection: $speakerCount).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Follow meeting mute", isOn: $meetingMuteSyncEnabled)
                Text("Native test mode. Requires Accessibility access and a meeting app shortcut. When the control cannot be read, microphone saving pauses. Background browser tabs may be unavailable.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Not yet verified in live calls. Leave off until testing.")
                    .font(.caption).foregroundStyle(.secondary)
                if meetingMuteSyncEnabled {
                    Button("Open Accessibility Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }.controlSize(.regular)
                }
            }
        }
        .controlSize(.large)
        .padding(22)
        .frame(width: 340)
    }

    private var videoOptions: some View {
        HStack(spacing: 10) {
            if videoEnabled {
                Picker("Video source", selection: $videoMode) {
                    Text("Window").tag("window")
                    Text("Display").tag("display")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Toggle(isOn: $videoEnabled) {
                Label("Video", systemImage: videoEnabled ? "video.fill" : "video")
                    .font(.callout.weight(.medium))
            }
            .toggleStyle(.switch).controlSize(.small).fixedSize()
            .help("Also record a window or display chosen with the macOS picker")
        }
        .disabled(!canStart)
    }

    @ViewBuilder
    private var speakerSetupNotices: some View {
        if speakerModel == "sortformer", speakerCount != 1, !(2...4).contains(speakerCount) {
            Label("Choose 2 to 4 other people for Sortformer, or change the model in Settings → Speakers.", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
                .padding(.horizontal, 4)
        }
        if speakerCount != 1, !SpeakerDiarizer.modelsReady(for: SpeakerDetectionModel(rawValue: speakerModel) ?? .community1) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                Text("To tell remote voices apart, download a speaker model.")
                Spacer(minLength: 8)
                Button("Speaker settings…") { SettingsPane.select(.speakers); openSettings() }
                    .buttonStyle(.link).foregroundStyle(.tint).fixedSize()
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 4)
        }
    }

    private func start(_ mode: RecordingMode, shortcut: RecordingApplication? = nil) {
        guard canStart else { return }
        Task {
            await recording.startUsingPreferences(mode: mode, library: library, shortcut: shortcut)
            if let id = recording.activeDocumentID { appState.select(document: id) }
        }
    }

    private func addShortcut() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add shortcut"
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { return }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        shortcuts.add(RecordingApplication(bundleID: bundleID, name: name))
    }

}

/// One app shortcut inside the record card.
private struct AppTile<Icon: View>: View {
    let title: String
    @ViewBuilder let icon: Icon
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 8) {
            icon.frame(height: 38)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(hovering && isEnabled ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 12))
        .opacity(isEnabled ? 1 : 0.5)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }
}

struct RemoteSpeakerCountPicker: View {
    @Binding var selection: Int
    var body: some View {
        Picker("Other participants", selection: $selection) {
            Text("Detect automatically").tag(0)
            Text("One other person").tag(1)
            ForEach(2...12, id: \.self) { count in
                Text("\(count) other people").tag(count)
            }
        }
    }
}

enum RecordingFilter: String, CaseIterable {
    case all = "All", meetings = "Meetings", memos = "Voice memos", imports = "Imports"

    func includes(_ document: ScribeDocument) -> Bool {
        let memo = !document.tracks.isEmpty && document.tracks.allSatisfy { $0.source == .microphone }
        switch self {
        case .all: return true
        case .meetings: return document.kind == .recording && !memo
        case .memos: return document.kind == .recording && memo
        case .imports: return document.kind == .imported
        }
    }
}

extension ScribeDocument {
    func matchesLibrarySearch(_ query: String) -> Bool {
        query.isEmpty || title.localizedStandardContains(query)
            || speakers?.contains { $0.name.localizedStandardContains(query) } == true
            || notes?.contains { $0.text.localizedStandardContains(query) } == true
            || segments.contains { $0.text.localizedStandardContains(query) || $0.speaker?.localizedStandardContains(query) == true }
    }
}

private struct RecordingRow: View {
    @EnvironmentObject private var appState: AppState
    let document: ScribeDocument
    @State private var hovering = false

    var body: some View {
        Button {
            appState.select(document: document.id)
        } label: {
            HStack(spacing: 14) {
                sourceIcon.frame(width: 38)
                VStack(alignment: .leading, spacing: 5) {
                    Text(document.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(document.speakerAnalysisStatus == .failed && document.status == .ready
                         ? "Speakers need review" : document.recordingPreview)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if document.status == .ready {
                    let ids = Set(document.segments.compactMap(\.speakerID))
                    let people = (document.speakers ?? []).filter { ids.contains($0.id) }
                    HStack(spacing: -6) {
                        ForEach(people.prefix(3)) { person in
                            SpeakerAvatar(person: person, size: 26)
                                .overlay(Circle().stroke(Theme.cardBackground, lineWidth: 2))
                        }
                        if people.count > 3 { Text("+\(people.count - 3)").font(.caption).padding(.leading, 10) }
                    }
                    .help(people.map(\.name).joined(separator: ", "))
                }
                VStack(alignment: .trailing, spacing: 5) {
                    Text(document.createdAt.formatted(date: .omitted, time: .shortened))
                    Text(document.duration.clockString).monospacedDigit()
                }
                .font(.callout).foregroundStyle(.secondary).fixedSize().frame(minWidth: 70, alignment: .trailing)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 15)
            .padding(.horizontal, 8)
            .background(hovering ? Color.accentColor.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .modifier(RecordingActions(document: document))
    }

    @ViewBuilder
    private var sourceIcon: some View {
        if document.status == .failed || document.status == .recovered || document.speakerAnalysisStatus == .failed {
            Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.orange)
        } else if let id = document.recordingAppBundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable().frame(width: 36, height: 36).help(document.recordingAppName ?? "App recording")
        } else {
            let memo = RecordingFilter.memos.includes(document)
            Image(systemName: memo ? "mic.fill" : document.kind == .imported ? "doc.text.fill" : "waveform")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(memo ? Color.orange : .accentColor)
                .frame(width: 34, height: 34)
                .background((memo ? Color.orange : .accentColor).opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
        }
    }
}

struct DropOverlay: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.accentColor.opacity(0.08))
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 36))
                Text("Drop to transcribe")
                    .font(.title3.bold())
            }
            .foregroundStyle(Color.accentColor)
        }
        .padding(16)
        .allowsHitTesting(false)
    }
}

/// Routes a selected document to the right state view.
struct DocumentDetailView: View {
    let document: ScribeDocument
    @State private var showSavedTranscript = false

    var body: some View {
        if showSavedTranscript, !document.segments.isEmpty, [.failed, .recovered].contains(document.status) {
            VStack(spacing: 0) {
                HStack {
                    Label("Saved transcript", systemImage: "doc.text")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Review audio issue") { showSavedTranscript = false }
                        .buttonStyle(.borderless)
                }
                .font(.callout)
                .padding(.horizontal, 28)
                .padding(.vertical, 10)
                TranscriptView(document: document)
            }
        } else {
            switch document.status {
            case .ready:
                TranscriptView(document: document)
            case .queued, .transcribing:
                TranscribingView(document: document)
            case .failed, .recovered:
                RecordingProblemView(document: document, onViewTranscript: { showSavedTranscript = true })
            case .recording:
                ActiveRecordingView()
            }
        }
    }
}

struct TranscribingView: View {
    @EnvironmentObject private var queue: TranscriptionQueue
    @EnvironmentObject private var modelManager: ModelManager
    let document: ScribeDocument

    private var waiting: Bool { document.status == .queued }
    private var preparingModel: Bool { fraction == 0 && modelManager.downloadedVariants.isEmpty }
    private var needsSave: Bool { queue.pendingSaveIDs.contains(document.id) }
    private var fraction: Double { min(1, max(0, queue.progress[document.id] ?? 0)) }

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: needsSave ? "externaldrive.badge.exclamationmark" : "waveform")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(needsSave ? Color.orange : Color.accentColor)
                .frame(width: 64, height: 64)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 18))

            VStack(spacing: 8) {
                Text(needsSave ? "Waiting to save" : waiting ? "Waiting to transcribe"
                     : preparingModel ? "Preparing the model" : "Creating your transcript")
                    .font(.title2.weight(.semibold))
                Text(document.title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if !needsSave {
                ProgressView(value: waiting || fraction == 0 ? nil : fraction)
                    .progressViewStyle(.linear)
                    .frame(width: 280)
            }

            Text(needsSave ? "Retry saving to continue. Your recording is still available."
                 : waiting ? "This recording will start when the current task finishes."
                 : preparingModel ? "The first download needs an internet connection. Your recording stays on this Mac."
                 : "Processing audio on this Mac. You can browse your recordings while it finishes.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if needsSave {
                Button("Retry Save") { queue.retrySave(document.id) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Cancel") { queue.cancel(document.id) }
                    .buttonStyle(.bordered)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

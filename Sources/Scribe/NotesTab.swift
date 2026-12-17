import SwiftUI

struct NotesTab: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var playback: PlaybackController
    let document: ScribeDocument
    @Binding var focusComposer: Bool
    let seek: (TimeInterval) -> Void
    let delete: (UUID) -> Void

    @FocusState private var focused: Bool

    private var currentTime: TimeInterval {
        playback.documentID == document.id ? playback.currentTime : 0
    }

    private var key: DocumentDrafts.Key { .init(documentID: document.id, field: .newNote) }

    var body: some View {
        let drafts = library.drafts
        let notes = (document.notes ?? []).sorted { $0.time < $1.time }
        let time = drafts.noteTimes[document.id] ?? currentTime
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                TextField("Write a note here…", text: Binding(
                    get: { drafts.text[key] ?? "" },
                    set: { text in
                        if text.isEmpty {
                            if drafts.text[key] != nil { drafts.discard(key) }
                        } else {
                            if drafts.noteTimes[document.id] == nil { drafts.noteTimes[document.id] = currentTime }
                            drafts.text[key] = text
                        }
                    }
                ), axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit(addNote)
                .task(id: focusComposer) {
                    guard focusComposer else { return }
                    // The editor must be attached to the window before it can take keyboard focus.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    focused = true
                    focusComposer = false
                }
                HStack {
                    Label(time.clockString, systemImage: "pin")
                        .font(Theme.metaValue)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if drafts.noteTimes[document.id] != nil {
                        Button("Cancel") { drafts.discard(key) }.buttonStyle(.borderless)
                    }
                    Button(drafts.failed.contains(key) ? "Retry Save" : "Add note", action: addNote)
                        .buttonStyle(.borderedProminent)
                        .disabled((drafts.text[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
            .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(
                focused ? Color.accentColor : Color.secondary.opacity(0.25)))
            .padding(16)
            .onDisappear {
                if drafts.text[key] == nil { drafts.noteTimes[document.id] = nil }
            }

            if notes.isEmpty {
                VStack(spacing: 8) {
                    Text("No notes yet").font(.headline)
                    Text("Add a note to mark a moment in the recording.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(notes) { note in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Button { seek(note.time) } label: {
                                        Label(note.time.clockString, systemImage: "play.fill")
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                    }
                                    .buttonStyle(.link)
                                    .help("Jump to this note in the transcript")
                                    Spacer()
                                    Button(role: .destructive) { delete(note.id) } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Delete note at \(note.time.clockString)")
                                }
                                DocumentTextField(key: .init(documentID: document.id, field: .note(note.id)),
                                                  saved: note.text, placeholder: "Note")
                                    .font(.system(size: 14))
                                    .lineSpacing(3)
                            }
                            .padding(.vertical, 14)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func addNote() {
        if library.drafts.save(key, in: library) { focused = true }
    }
}

# Kleio user guide

[Back to the README](../README.md) · [Developer guide](development.md)

Recording, transcription, and speaker detection run on your Mac. Models need a one-time download.

## Record a meeting

### App audio and video

Add a shortcut on Home for Zoom, Teams, Slack, a browser, or another installed app. Kleio captures that app's audio and your microphone separately. Browser capture includes all audible tabs. If the app target fails, Kleio reports the failure instead of switching to all system audio.

To include video, turn it on and choose a window or display with the macOS picker. Kleio writes H.264 video alongside separate microphone and app audio. Audio, video, notes, pause/resume, and transcript seeking share a timeline.

Grant Microphone and System Audio Recording access when recording. Video uses the native screen-sharing picker and the corresponding macOS permission flow. Microphone-only voice memos and explicit all-Mac-audio recording are also available.

### Audio devices and microphone identity

Choose your microphone and headset or speakers in Settings → Audio Devices or Home → Recording options. App audio is captured through the output your call plays on. Kleio doesn't change your Mac's sound settings.

Set your display name in Settings → Speakers. Your microphone is always identified as you. Choose **One other person** to keep all remote speech under one name. With Community-1 installed, Kleio can still check for voices you chose to remember.

### Follow meeting mute

Enable this native test mode in Home → Recording options → Follow meeting mute. Kleio reads meeting controls through Accessibility. When it can't read the mute state, it pauses microphone recording and keeps recording remote audio.

This mode stays off by default, requires an app shortcut, and is not yet verified in live calls. Background browser tabs may be unreadable. See the [acceptance matrix](meeting-recorder-validation.md#native-mute-sync-test-mode).

### Capture recovery and save retries

Kleio writes audio progressively to CAF and saves an atomic document manifest before capture begins. Video uses a fragmented MOV and is finalized before transcription or normal quit. Capture and save errors are visible. Recovery depends on the media actually saved; it cannot guarantee recovery from every crash or disk failure.

Completed transcription, speaker analysis, and summary results remain in memory after a save failure. **Retry Save** uses that retained result. Pending saves block normal quit, and editing drafts stay open after a failed write.

## Review speakers and transcripts

Home groups your full library by date. Filter meetings, voice memos or imports, or search the sidebar for a title, speaker, note or transcript phrase. Open a recording to read the transcript. Press ⌘F to search or ⇧⌘F to replace text. Choose **Summary** or **Notes** in the side panel. Close the panel for a wider transcript. In a narrow window, the panel slides over the right side.

For calls with multiple speakers, each row above the transcript shows the recording waveform during that person's turns. Click a name to jump to their first turn, or drag across the timeline to seek. Playback includes everyone. The waveform button beside **People** hides or shows the timeline. Scroll away while listening to read at your own pace, then choose **Follow** to return to playback.

Click the pencil beside a line to pin a note to that turn. **Add note** in the player or ⇧⌘N pins it to the current playback time. Your draft stays with that recording while you switch panels or browse the library. Choose **Add note** to save it or **Cancel** to discard it. Kleio saves unfinished notes when you quit.

Choose **Recordings** to return to the library while listening. Use **Return to call** to reopen the transcript. Opening a different recording stops playback and keeps your place for this session.

Download speaker models in Settings → Speakers. Community-1 is the default and supports automatic counting or a supplied participant count. Sortformer v2.1 is an experimental alternative for a declared two to four remote participants. That count checks eligibility; it does not force an exact number of groups.

Click a remote speaker's name to rename them or choose a saved person. Use the ellipsis or context menu to merge labels, or combine all remote labels with **Only one other person**. Undo restores assignments without replacing transcript edits.

### Remember a voice

1. Choose **Community-1** in Settings → Speakers. For older recordings, imports or one-to-one calls without voice samples, open **People → Analyze speakers**. This requires the original audio. Kleio needs at least three seconds of speech assigned to a single distinct remote voice.
2. Click the speaker’s name, enter a name or choose a saved person, check **Remember this voice on this Mac**, then click **Save name**. Saving a name alone or correcting a label leaves voice profiles unchanged.
3. Kleio applies strong matches after analysis and when you open older transcripts with usable voice samples. A waveform with a checkmark appears beside an automatic name. Click the name to correct it, or choose **Remove voice match** and save. In **People**, accept a suggestion with **Use** or dismiss it for that recording.

Settings → Speakers lets you pause matching or forget a profile. Existing transcript labels and saved names stay in place. Matching runs locally. Library backups include voice profiles and recordings, including their detection data.

Speaker analysis can fail while the transcript remains available. Retry analysis without retranscribing or replacing your corrections. Uncertain audio is labelled for review.

Edit timestamped transcripts, search and replace words, seek through the waveform, adjust playback speed, and add meeting notes. Add reusable replacement rules in Settings → Find & Replace. Editing a word can suggest a new rule.

The native interface has light and dark appearances, saved app shortcuts, recent recordings, a people inspector, and recording controls that remain accessible while browsing.

Kleio saves changes to titles, transcript lines and existing notes when you leave the field or quit. If saving fails, the edit stays in memory and Kleio stays open. Choose **Retry Save** beside the edit or **Revert** to restore the saved text.

If you quit during a recording, Kleio saves the audio and video first. Reopen the recording and click **Transcribe recording** to start processing.

Right-click a recording on Home or in the sidebar to re-transcribe it or move it to the Trash. Kleio asks before replacing a transcript or moving the recording folder. The folder includes the media, transcript, notes and summary. Original files you imported stay where they were. Finish processing and retry any pending saves before moving a recording.

## Transcription models

On a new Mac, click **Choose model** on Home to open Settings → Models. Kleio selects the first model you download. To switch later, click **Use** next to a downloaded model. If a download fails, check the message under the model and click **Retry**.

The selected model applies to meetings, imports and watch folders. Whisper needs both the model and its tokenizer to work offline. Before going offline, transcribe a short clip to check your setup.

| Engine | Models and capabilities |
| --- | --- |
| Parakeet through FluidAudio | v3 supports 25 European languages; v2 and 110M support English; a Japanese model is also available. Parakeet has no vocabulary hints or translation. Unsupported languages or enabling Translate to English produce an error. Replacement rules still apply. |
| Whisper through WhisperKit | Tiny through Large v3, Large v3 Turbo, Distil Large v3, and compressed variants of Small, Large v3, Large v3 Turbo, and Distil. Whisper supports vocabulary hints and translation to English. |

**Unload model when idle** releases the transcription model after 1 to 60 minutes without a transcription. The default is 10 minutes; choose Never to keep it loaded. The next job reloads it. Speaker models stay loaded.

Kleio copies models already downloaded by Flo on launch, so those models do not need another download. Speaker analysis never downloads models implicitly.

## Import and export

Drop media on Home or choose **Import → Audio or Video Files**. In a batch, Kleio imports supported files and reports any it skips. **Podcast Speaker Tracks** creates a single recording with one file per speaker. If a track is unsupported, choose a supported file for that speaker and import the full set again.

Export TXT, Markdown, HTML, SRT, VTT, CSV, JSON, or copy to the clipboard. Watch folders can transcribe and export automatically. Automatic exports preserve existing files by choosing another filename. Retry a failed export without transcribing again.

See the [import and export flow](flows/import-and-export.md) for failure handling and validation evidence.

## Calendar and call detection

Optional Calendar integration and automatic call recording use a visible countdown. See the [auto-record plan](auto-record-plan.md) for the intended trigger behavior.

Call prompts appear in the bottom-left corner with **Audio** and **Audio + screen** choices. Enable Accessibility access in Settings → Call Detection. Candidate readers cover Slack Huddles, Teams, Google Meet, Zoom, and FaceTime. Live app detection remains unverified; hidden browser tabs may be unreadable. See the [call detection flow](flows/call-detection.md).

## Menu bar

Closing the window keeps recording, transcription, and call watching running. Kleio appears in the Dock while a window is open. Reopen it from the menu bar scroll icon.

## Summaries

Click a timestamp in a summary to jump to the source. Kleio links key points when a summary bullet starts with a timestamp that matches a transcript line or note. Check off action items in the summary to save their status. Regenerating replaces the summary, including its checkboxes.

Summaries are optional. Choose Apple Intelligence or Ollama locally, or configure a cloud provider in Settings → AI Summaries. Apple Intelligence requires macOS 26 or later and must be available on your Mac. Transcription always stays local.

Cloud summaries send transcript text, speaker names, notes, and recording context to the provider you choose. Claude, ChatGPT, and Cursor subscription summaries use the official `claude`, `codex`, or Cursor `agent` CLI. Kleio runs them with tools off, no MCP servers or plugins, no saved session, and an empty temporary folder. It never reads the CLI's credentials. Signing in from Settings → AI Summaries opens Terminal on the CLI's own login command.

Use a general-purpose instruction model. Kleio rejects the s1-mini text-cleanup model. Long transcripts are processed in bounded parts without discarding the end. Repeated, empty, oversized, or incomplete responses are rejected. These checks detect generation failures, not factual accuracy. Review summaries against the transcript before relying on decisions or action items.

Generation continues when you navigate to another recording. Later transcript, note, or speaker-name changes mark the saved summary out of date. Renaming a recording doesn't.

### API keys

Anthropic and OpenAI keep separate model settings and API keys. Settings → AI Summaries stores keys in the macOS Keychain. Older keys move there only after storage succeeds. If the old provider is unknown, choose it and use **Move Older Settings**. Keys stay out of library backups.

## Back up and restore

Finish active recording, imports, processing, and pending saves before starting a backup. In Settings → Library & Backup, use **Back Up Library** to create a `.kleiobackup` folder. It includes recording media, manifests, transcripts, summaries, notes, saved people, voice profiles, and selected local preferences. Downloaded models and credentials are excluded.

Use **Restore Backup** to select the backup. Kleio verifies file hashes and recording metadata before changing the library. Restore runs on the next launch and preserves the previous library in `~/Library/Application Support/Scribe/Backups/`.

Keep the selected backup in place until that launch finishes. An interrupted restore is recovered before the app opens its library. Copy backups to another drive for protection from drive failure.

## Current validation limits

Automated tests cover domain behavior and generated media. Real meeting accuracy, app/process behavior, permission flows, Bluetooth transitions, and long video sessions still need native acceptance testing. The [validation checklist](meeting-recorder-validation.md) records those checks and remaining release work.

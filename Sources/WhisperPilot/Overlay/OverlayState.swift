import Combine
import Foundation

/// Severity for in-app log entries.
enum LogLevel: String, Sendable, CaseIterable {
    case info, warn, error
}

struct LogEntry: Identifiable, Sendable {
    let id: UUID = UUID()
    let level: LogLevel
    let timestamp: Date
    let message: String
}

/// In-app log/alert buffer. Anything funneled through `wpInfo` / `wpWarn` / `wpError`
/// lands here, so users can see what's happening without an Xcode console attached.
@MainActor
final class LogBuffer: ObservableObject {
    static let shared = LogBuffer()

    /// Not `@Published`: every append would redraw the whole overlay. Views refresh
    /// at most twice a second through `schedulePublish`.
    private(set) var entries: [LogEntry] = []
    private var publishScheduled = false
    /// Increments whenever a `.warn` or `.error` is appended; the overlay watches this so
    /// it can surface a numeric badge without re-rendering the full list.
    @Published private(set) var unseenAlertCount: Int = 0

    private let maxEntries = 500

    private init() {}

    func append(_ level: LogLevel, _ message: String) {
        entries.append(LogEntry(level: level, timestamp: Date(), message: message))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        if level == .warn || level == .error {
            unseenAlertCount += 1
        }
        schedulePublish()
        // Mirror every entry into the on-disk crash log. The in-memory buffer
        // above is gone the instant the process dies; the file persists. On
        // next launch, `CrashLogger.logTail()` is what the user can paste into
        // a bug report when the app vanished without leaving a Cocoa dialog.
        CrashLogger.shared.writeLine("[\(level.rawValue.uppercased())] \(message)")
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            self.publishScheduled = false
            self.objectWillChange.send()
        }
    }

    func clearAlertBadge() {
        unseenAlertCount = 0
    }

    func clearAll() {
        entries.removeAll()
        objectWillChange.send()
        unseenAlertCount = 0
    }
}

/// Global helpers callable from any thread. Each one `print()`s (so the message reaches
/// Xcode's console regardless of OSLog filtering) and posts an entry to `LogBuffer.shared`
/// (so the message reaches the overlay even when no console is attached).
nonisolated func wpInfo(_ message: String) {
    print("[WP] \(message)")
    Task { @MainActor in LogBuffer.shared.append(.info, message) }
}

nonisolated func wpWarn(_ message: String) {
    print("[WP][WARN] \(message)")
    Task { @MainActor in LogBuffer.shared.append(.warn, message) }
}

nonisolated func wpError(_ message: String) {
    print("[WP][ERROR] \(message)")
    Task { @MainActor in LogBuffer.shared.append(.error, message) }
}

/// A source → target language pair for the pre-macOS-26 translation path,
/// carried as identifiers so no availability annotation is needed.
struct TranslationLanguagePair: Equatable, Sendable {
    let source: String
    let target: String
    /// Unique per listening session. The host view is keyed on it so every
    /// session gets a fresh `.translationTask`, even when the languages match
    /// the previous session's.
    let id = UUID()
}

enum OverlayStatus: Equatable, Sendable {
    case idle
    /// Pipeline is spinning up — permissions probed, audio capture being created, recognizer
    /// initializing. Lasts from Play-click until the first audio frame reaches the mixer.
    case starting
    case listening
    case thinking
    case streaming
    case needsPermission(PermissionKind)
    case needsAPIKey
    case error(String)

    /// Header state once no AI reply is left running. During startup it must go back
    /// to `.starting`, the only state the first audio frame promotes to `.listening`.
    static func afterAIReply(isRunning: Bool, isStartupWanted: Bool) -> OverlayStatus {
        if isRunning { return .listening }
        return isStartupWanted ? .starting : .idle
    }

    /// Header state once a startup has returned. A reply finishing during a startup that
    /// then failed would otherwise leave "Starting…" up forever, because only the first
    /// audio frame clears it.
    static func afterStartupReturned(current: OverlayStatus, isRunning: Bool, isPlayQueued: Bool) -> OverlayStatus {
        current == .starting && !isRunning && !isPlayQueued ? .idle : current
    }

    var isActive: Bool {
        switch self {
        case .starting, .listening, .thinking, .streaming: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .starting: return "Starting…"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .streaming: return "Speaking"
        case .needsPermission(.microphone): return "Microphone permission needed"
        case .needsPermission(.screenRecording): return "Screen Recording permission needed"
        case .needsPermission(.speechRecognition): return "Speech Recognition permission needed"
        case .needsPermission(.systemAudio): return "System audio permission needed"
        case .needsAPIKey: return "Add an API key in Settings"
        case .error(let message): return message
        }
    }
}

/// Inline button actions a system note can attach. The note's text gives the
/// user context; tapping the button dispatches one of these to the coordinator
/// (via `OverlayActions.runChatAction`). Add new cases here when you want to
/// surface a "fix" affordance from a diagnostic message without making the
/// user dig through Settings.
enum ChatMessageAction: String, Sendable {
    /// Flip `settings.forceScreenCaptureKitForSystemAudio` on and immediately
    /// restart listening so SCK takes over the system-audio capture path.
    /// Used by the no-transcripts watchdog when the symptom matches the
    /// "ProcessTap delivers silent frames" case.
    case enableForceSCKAndRestart
    /// Mute the microphone channel for the running session, shedding the mic
    /// recognizer's load. Posted by the Tier-1 safety valve when sustained load
    /// trips the soft brake; the user taps it to drop the mic side entirely
    /// (capture keeps running so the mic toggle re-enables it instantly).
    case shedMicrophoneForSession
    /// Copy the `xattr` command that clears the quarantine flag to the
    /// clipboard. Posted by the App Translocation check at launch — the app
    /// can't clear the flag itself (the translocated mount is read-only and the
    /// real path isn't reachable), so the most it can do is hand the user the
    /// exact command.
    case copyQuarantineFixCommand
}

struct ChatMessage: Identifiable, Equatable, Sendable {
    enum Role: String, Sendable { case user, assistant, system }
    enum Origin: String, Sendable {
        /// Triggered automatically by the question detector reading the transcript.
        case detectedQuestion
        /// User typed it in the composer.
        case userPrompt
        /// User pressed the "Help AI" button — manual scan-and-answer of recent
        /// transcript for an unanswered question. Acts like a typed prompt but the
        /// model is explicitly told to identify the question itself.
        case helpAI
        /// User pressed "Summary" — AI produces a recap of the meeting so far.
        case summary
        /// User pressed "Action items" — AI extracts commitments / TODOs from
        /// the conversation.
        case actionItems
        /// User pressed the "answer what's on screen" global shortcut (⌘⇧A by
        /// default) — a screenshot of the current display is sent and the AI
        /// answers whatever question is visible.
        case answerScreen
        /// User asked for feedback on their own performance in a finished session.
        case performanceFeedback
        /// User-visible system note (e.g. "AI paused").
        case system
    }
    /// Where the message renders in the overlay. User and assistant turns always go into
    /// `.ai`; system notes use whichever section is closest to the issue they describe.
    enum Category: String, Sendable {
        /// Above both AI and transcript sections — general announcements.
        case general
        /// Inside the AI lane — assistant chat, user prompts, AI-related system notes.
        case ai
        /// Below the transcript lane — capture/recognition-related system notes.
        case transcript
    }

    let id: UUID
    let role: Role
    let origin: Origin
    var text: String
    let timestamp: Date
    var isStreaming: Bool
    var category: Category
    /// Optional inline button rendered next to the text. When set, both
    /// `actionLabel` and `actionKind` must be non-nil — the label is what
    /// shows on the button, the kind is what gets dispatched on tap.
    var actionLabel: String? = nil
    var actionKind: ChatMessageAction? = nil
}

/// The counters the overlay header shows while listening, plus the optional
/// whole-Mac CPU reading. Only the header's readout observes this object.
@MainActor
final class ActivityCounters: ObservableObject {
    @Published var audioFrameCount: Int = 0
    @Published var transcriptCount: Int = 0
    /// Whole-Mac CPU usage, 0–100 % across all cores. Nil when the setting is off,
    /// when not listening, or before the first ~2 s sample is ready.
    @Published var systemCPUPercent: Int? = nil

    /// "120 audio · 4 transcripts" with " · CPU 37%" appended when a CPU reading
    /// exists. One line, so the CPU value takes no extra space in the header.
    nonisolated static func readoutText(audioFrames: Int, transcripts: Int, systemCPUPercent: Int?) -> String {
        countersText(audioFrames: audioFrames, transcripts: transcripts) + (cpuSuffix(systemCPUPercent) ?? "")
    }

    /// "120 audio · 4 transcripts" — the part that may truncate when narrow.
    nonisolated static func countersText(audioFrames: Int, transcripts: Int) -> String {
        "\(audioFrames) audio · \(transcripts) transcripts"
    }

    /// " · CPU 37%", or nil without a reading. Drawn as its own never-truncated
    /// text so a narrow overlay cuts the counters, not the value the user asked for.
    nonisolated static func cpuSuffix(_ systemCPUPercent: Int?) -> String? {
        systemCPUPercent.map { " · CPU \($0)%" }
    }
}

@MainActor
final class OverlayState: ObservableObject {
    @Published var status: OverlayStatus = .idle {
        didSet { statusContinuation.yield(status) }
    }
    @Published var transcript: [TranscriptSegment] = []
    /// Earlier lines of this session: lines that left the live buffer, and on resume
    /// the whole saved transcript. Shown above `transcript`, and changes rarely.
    @Published var transcriptHistory: [TranscriptSegment] = []
    @Published var permissionStatus: PermissionsSnapshot = PermissionsSnapshot()

    /// Whether the AI is currently allowed to be invoked. When paused, neither detected
    /// questions nor the auto-send timer fire — only explicit user prompts via the composer.
    @Published var isAIPaused: Bool = false
    @Published var composerText: String = ""

    /// Chronological chat history, oldest first. Capped well above a long meeting
    /// so the whole session stays visible without letting the list grow forever.
    @Published var messages: [ChatMessage] = []
    private let maxMessages = 600

    /// Header readout counters. They live in their own observable so a change redraws
    /// only the small text that shows them, not the whole overlay: `audioFrameCount`
    /// moves every 2 s and `transcriptCount` on every transcript publish, and as
    /// `@Published` members of this object each one redrew everything.
    let counters = ActivityCounters()
    var audioFrameCount: Int {
        get { counters.audioFrameCount }
        set { counters.audioFrameCount = newValue }
    }
    var transcriptCount: Int {
        get { counters.transcriptCount }
        set { counters.transcriptCount = newValue }
    }
    /// Whole-Mac CPU for the header readout. Lives in `counters` for the same
    /// reason as the counts: a new reading every ~2 s must not redraw everything.
    var systemCPUPercent: Int? {
        get { counters.systemCPUPercent }
        set { counters.systemCPUPercent = newValue }
    }
    /// True while the speech engine is being swapped for a new meeting language.
    /// Changes twice per switch, so publishing it here is cheap.
    @Published var isSwitchingSpokenLanguage: Bool = false
    /// Locale the speech engine is actually transcribing while listening; nil
    /// when not listening. Changes only at start, stop and on each switch.
    @Published var transcribingLocaleIdentifier: String? = nil
    /// Per-channel frame counters. Lets the no-frames watchdog tell the user
    /// *which* side of the pipeline is silent — e.g., "mic is delivering audio
    /// but ProcessTap hasn't produced a single system frame", which is the
    /// usual signature of an output-device routing problem (Bluetooth /
    /// aggregate / virtual driver) where capture starts cleanly but the
    /// macOS audio mixdown we tap doesn't include the playing audio.
    ///
    /// The per-channel counters below are deliberately not `@Published`: only the
    /// watchdog reads them, and publishing would redraw the whole overlay.
    var systemAudioFrameCount: Int = 0
    var microphoneFrameCount: Int = 0
    /// Per-channel finalized-transcript counters. Lets the no-transcripts
    /// watchdog tell the difference between "system audio is producing
    /// silent buffers" (frames > 0, sys transcripts == 0) and "user just
    /// hasn't said anything yet" (both transcript counts == 0).
    var systemTranscriptCount: Int = 0
    var microphoneTranscriptCount: Int = 0

    /// Per-channel mute. When true, captured frames for that channel are dropped before
    /// reaching VAD/transcription. Capture itself keeps running so the resume is instant.
    @Published var isMicrophoneMuted: Bool = false
    @Published var isSystemAudioMuted: Bool = false

    /// Non-nil while a macOS 15.0-25.x translation session should be live.
    ///
    /// Below macOS 26 a `TranslationSession` can only be produced by SwiftUI's
    /// `.translationTask`, so the overlay hosts a zero-size view bound to this
    /// pair and hands the resulting session back to the coordinator. Plain
    /// strings rather than the framework's `Locale.Language` so this property
    /// needs no availability annotation — the app still deploys to macOS 14.
    ///
    /// Always nil on macOS 26+, where the session is built directly by an actor.
    @Published var sequoiaTranslationPair: TranslationLanguagePair? = nil

    /// Latest resource reading published by the safety-valve monitor (~1.3 Hz) for the
    /// live Diagnostics readout. `nil` while not listening — the monitor only samples
    /// during a session, so the readout shows "—" when idle.
    @Published private(set) var resourceSample: ResourceSample? = nil
    /// Newest reading, always current. `resourceSample` above only follows it every
    /// few seconds, because each publish redraws the whole overlay.
    private(set) var latestResourceSample: ResourceSample? = nil
    private var resourcePublishGate = MinIntervalGate(interval: .seconds(3))

    func publishResourceSample(_ sample: ResourceSample?) {
        latestResourceSample = sample
        let changedKind = (sample == nil) != (resourceSample == nil)
            || sample?.thermalState != resourceSample?.thermalState
        if changedKind || resourcePublishGate.allow(at: .now) {
            if changedKind { _ = resourcePublishGate.allow(at: .now) }
            resourceSample = sample
            if sample == nil { resourcePublishGate.reset() }
        }
    }

    /// User-supplied context for this session — free-form notes plus attached files.
    /// Edited via the Context dropdown in the AI lane and persisted to disk by the
    /// coordinator on every change. Surfaces in every AI prompt as authoritative
    /// background material above the live transcript.
    @Published var sessionContext: SessionContext = SessionContext()
    /// The session `sessionContext` belongs to, or `nil` while a switch is still loading it.
    /// Not published because nothing draws it.
    var sessionContextOwner: SessionID?

    nonisolated let statusStream: AsyncStream<OverlayStatus>
    nonisolated private let statusContinuation: AsyncStream<OverlayStatus>.Continuation

    init() {
        var capturedContinuation: AsyncStream<OverlayStatus>.Continuation!
        self.statusStream = AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            capturedContinuation = continuation
        }
        self.statusContinuation = capturedContinuation
    }

    // MARK: - Chat manipulation

    @discardableResult
    func appendUserMessage(_ text: String) -> UUID {
        let msg = ChatMessage(id: UUID(), role: .user, origin: .userPrompt, text: text, timestamp: Date(), isStreaming: false, category: .ai)
        messages.append(msg)
        trim()
        return msg.id
    }

    /// Inserts a "what just fired" bubble for an auto-triggered prompt so the user can
    /// see which question was picked up by the detector or what was asked by Help AI.
    /// The actual AI reply still appears below it as a separate streaming assistant
    /// bubble. Intended origins: `.detectedQuestion`, `.helpAI`.
    @discardableResult
    func appendAutoTriggerPreamble(origin: ChatMessage.Origin, text: String) -> UUID {
        let msg = ChatMessage(id: UUID(), role: .user, origin: origin, text: text, timestamp: Date(), isStreaming: false, category: .ai)
        messages.append(msg)
        trim()
        return msg.id
    }

    /// With `replacing`, the new answer takes the old one's place in the list and
    /// shows its text until the first new words arrive, so the chat doesn't jump.
    @discardableResult
    func beginAssistantStream(origin: ChatMessage.Origin, replacing oldID: UUID? = nil) -> UUID {
        var msg = ChatMessage(id: UUID(), role: .assistant, origin: origin, text: "", timestamp: Date(), isStreaming: true, category: .ai)
        if let oldID, let idx = messages.firstIndex(where: { $0.id == oldID }) {
            msg.text = messages[idx].text
            messages[idx] = msg
            return msg.id
        }
        messages.append(msg)
        trim()
        return msg.id
    }

    func replaceText(of id: UUID, with text: String) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[idx].text = text
    }

    func appendDelta(to id: UUID, _ delta: String) {
        guard let idx = messages.lastIndex(where: { $0.id == id }) else { return }
        messages[idx].text.append(delta)
    }

    func finishAssistant(id: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[idx].isStreaming = false
    }

    @discardableResult
    func appendSystemNote(
        _ text: String,
        category: ChatMessage.Category = .general,
        actionLabel: String? = nil,
        actionKind: ChatMessageAction? = nil
    ) -> UUID {
        let msg = ChatMessage(
            id: UUID(),
            role: .system,
            origin: .system,
            text: text,
            timestamp: Date(),
            isStreaming: false,
            category: category,
            actionLabel: actionLabel,
            actionKind: actionKind
        )
        messages.append(msg)
        trim()
        return msg.id
    }

    func clearChat() {
        messages.removeAll()
    }

    func removeMessage(id: UUID) {
        messages.removeAll { $0.id == id }
    }

    private func trim() {
        var excess = messages.count - maxMessages
        guard excess > 0 else { return }
        // Never evict a message that is still streaming — once it's gone,
        // `appendDelta` can't find it and silently drops every remaining token
        // of the live reply. Evict the oldest finished messages instead; in the
        // (unlikely) case everything is streaming, allow a temporary overshoot.
        var idx = 0
        while excess > 0 && idx < messages.count {
            if messages[idx].isStreaming {
                idx += 1
            } else {
                messages.remove(at: idx)
                excess -= 1
            }
        }
    }
}

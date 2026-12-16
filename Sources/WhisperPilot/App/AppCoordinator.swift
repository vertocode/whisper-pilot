import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import ImageIO
import os
import OSLog
import Translation
import ScreenCaptureKit
import Speech
import UniformTypeIdentifiers

/// Owns every long-lived module. The only place that knows about concrete types.
@MainActor
final class AppCoordinator {
    let settings = SettingsStore()
    let permissions = PermissionsManager()
    let overlayState = OverlayState()
    /// App-wide context appended to every prompt regardless of session. Exposed for
    /// the Sessions home page to bind its `ContextDropdown` against. Persisted to
    /// `<App Support>/<bundle>/global-context.json` independently of any session.
    let globalContext = GlobalContextStore()
    /// Projects (folders of sessions with their own instructions and files). Shared with
    /// the Sessions window; prompts read the active session's project from here.
    let projects = ProjectsStore()

    private let log = Logger(subsystem: "com.whisperpilot.app", category: "Coordinator")

    /// Recreated at every `startListening`. `AudioMixer.output` is a single-use
    /// AsyncStream — once the previous session's consumer is cancelled, the same
    /// stream instance no longer reliably delivers frames to a new iterator. A
    /// fresh mixer (and therefore a fresh output stream) per session avoids the
    /// "loads forever, transcript never starts" symptom on the second session.
    private var audioMixer = AudioMixer()
    /// Recreated for the same reason as `audioMixer` — their `frames`
    /// `AsyncStream`s are single-iterator and the previous session's iteration
    /// (owned by the now-cancelled mixer consumer) leaves the stream in a state
    /// where the new mixer's iterator never receives the new buffers. Symptom
    /// was "first session transcribes fine, every subsequent session sits on a
    /// spinner / shows status .listening but produces no transcripts until the
    /// app is killed and relaunched."
    private var systemCapture = SystemAudioCapture()
    private var micCapture = MicrophoneCapture()
    /// When Core Audio Process Tap is in use, this stream is its output. The pipeline
    /// reads from whichever of `processTapFrames` or `systemCapture.frames` is active.
    private var processTapFrames: AsyncStream<AudioFrame>?
    private var processTapStop: (() -> Void)?
    private let vad = VoiceActivityDetector()
    private let transcriptBuffer = TranscriptBuffer()
    private let context = ConversationContext()
    /// Recreated at every `startListening`, same reasoning as `audioMixer` above:
    /// the events AsyncStream is single-use and a new pipeline needs a fresh one
    /// so trigger events from the new session aren't lost to a dead iterator.
    private var triggerEngine = TriggerEngine()

    /// The session's stable transcriber. The engine behind it can be swapped live by
    /// the overlay's PT | EN selector (see `RoutedTranscriber`).
    private var transcriber: RoutedTranscriber? {
        didSet { publishTranscribingLocale() }
    }
    /// Latest language picked in the overlay that the running engine hasn't caught
    /// up with yet. Switches run one at a time; only the newest pick is applied.
    private var requestedSpokenLocale: String?
    private var languageSwitchTask: Task<Void, Never>?
    /// Release of the engines of a session that was stopped (or a startup that
    /// was abandoned). The next ▶ waits on it, so a new model never loads while
    /// the previous one is still resident. Usually done within milliseconds.
    private var engineReleaseTask: Task<Bool, Never>?
    /// Routers behind `engineReleaseTask`, kept so a ▶ after a release that
    /// timed out can check again whether the model has gone since.
    private var releasingTranscribers: [RoutedTranscriber] = []
    /// Releases of engines that failed to start before any router held them
    /// and didn't confirm their model was freed. Startup waits for these too.
    private var unroutedEngineReleases: [Task<Void, Never>] = []
    /// True while live translation is stopped because a language switch is in
    /// flight; the switch run rebuilds it for the engine's language when done.
    private var translationPausedForLanguageSwitch = false
    /// Source locale the running translation queue was built for.
    private var translationSourceLocale: String?
    /// Download of the English model before a live switch to it (the old engine
    /// keeps transcribing meanwhile). Cancelled by Stop.
    private var spokenLanguageModelDownload: Task<Void, Error>?
    /// Last locale used for each selector language, so EN → PT → EN returns to
    /// en-GB rather than en-US for someone who picked en-GB in Settings.
    private var rememberedSpokenLocales: [SpokenLanguage: String] = [:]
    private var aiProvider: AIProvider?
    /// Model the active `aiProvider` was built with. Used to detect drift when the user
    /// changes the model in Settings (provider needs rebuilding) and to know what to
    /// migrate *away from* during a 404 auto-fallback.
    private var aiProviderModel: String?

    /// Fallback chain used when a model 404s mid-call (typically because Google retired
    /// it for new keys). We try the first entry that isn't the currently-failing model.
    /// Order is cheap-first so the auto-migration lands on the closest-equivalent option.
    private static let aiFallbackChain: [String] = [
        "gemini-2.5-flash",
        "gemini-2.5-flash-lite",
        "gemini-2.5-pro",
    ]

    private var consumerTasks: [Task<Void, Never>] = []
    private var transcriptPersistence = TranscriptPersistenceQueue()
    /// The newest `transcript.md` write. Each write waits for this one, so
    /// lines reach the file in the order they were decided.
    private var lastTranscriptWrite: Task<Void, Never>?
    /// Currently-streaming AI completions, keyed by the assistant message ID they
    /// render into. Tracked as a dictionary (not a single slot) because a follow-up
    /// detected question can arrive while the answer to the previous one is still
    /// streaming — and silently cancelling the in-flight reply produced the
    /// "responses cut mid-sentence" bug. Each completion finishes independently;
    /// `stopListening` cancels the whole set.
    private var inFlightCompletions: [UUID: Task<Void, Never>] = [:]

    /// Performance safety valve. The sampler reads this process's CPU / memory /
    /// thermal state; the governor turns a stream of those readings into a
    /// `.ok / .tier1Pause / .tier2Stop` decision. Both run only while listening —
    /// `startResourceMonitor` polls at ~1.3 Hz and feeds each sample (with a
    /// monotonic timestamp) into the governor.
    /// Rebuilt at each session start from the user's Settings thresholds (see
    /// `startResourceMonitor`), so threshold edits take effect on the next listen.
    /// Live translation scheduler. Non-nil only while a session is listening
    /// *and* translation is configured *and* the language pack is installed.
    /// Everything about the feature hangs off this being nil: no queue means no
    /// enqueueing, no session, no CPU, and `TranscriptSegment.translatedText`
    /// stays nil so the lane renders exactly as it did before the feature.
    private var translationQueue: TranslationQueue?
    /// Re-checks a language pack that macOS reported as missing at start.
    private var translationRetryTask: Task<Void, Never>?
    /// Identifies the newest retry, so an older one finishing never clears it.
    private var translationRetryToken = 0
    private var transcriptPublishThrottle = TrailingPublishThrottle(interval: .milliseconds(250))
    private var translationPublishTask: Task<Void, Never>?
    private var translationMissingNoteID: UUID?
    /// The macOS 15.0-25.x service awaiting a session from the overlay's
    /// SwiftUI host. Held as the un-gated protocol type because a stored
    /// property can't carry an availability annotation; `adoptTranslationSession`
    /// does the downcast inside a version check. Always nil on macOS 26+.
    private var pendingSequoiaTranslationService: (any TranslationProviding)?

    private var resourceGovernor = ResourceGovernor()
    private var resourceSampler: ResourceSampling = ResourceSampler()
    private var resourceMonitorTask: Task<Void, Never>?
    /// Whole-Mac CPU readout for the overlay header. Off by default; ticks from the
    /// resource monitor loop, so it never runs outside a listening session.
    private var systemCPUSampler = SystemCPUOverlaySampler()
    /// True once Tier-1 has engaged for the current high-load episode. Tier-1
    /// re-emits `.tier1Pause` on every sample while load stays high; this latch
    /// makes the side effects (pause AI, cancel completions, post the alert) fire
    /// once per episode and reset when load recovers.
    private var tier1Engaged = false
    /// ID of the Tier-1 "AI paused" inline alert, so it can be dismissed when load
    /// recovers or the session stops.
    private var tier1NoteID: UUID?
    /// True once Tier-2 has fired for the current session. `.tier2Stop` re-emits on
    /// every sample while the governor is in its terminal tier; this latch makes the
    /// async hard-stop kick off exactly once.
    private var tier2Engaged = false
    /// True when the valve (not the user) paused AI auto-suggestions, so recovery may
    /// auto-resume them. Cleared the moment the user toggles AI themselves during the
    /// episode — we never override an explicit user choice.
    private var tier1PausedAI = false
    /// Set while the valve itself is flipping `isAIPaused`, so the paused observer can
    /// distinguish valve-initiated changes from explicit user toggles.
    private var valveTogglingAI = false
    /// True when the valve (not the user) paused microphone transcription. Mic is
    /// the first thing shed under load — system audio ("Other") keeps transcribing —
    /// and it is resumed on recovery unless the user touched the mic toggle meanwhile.
    private var tier1MutedMic = false
    /// Set while the valve itself flips `isMicrophoneMuted`.
    private var valveTogglingMic = false
    /// When Tier-1 released while the mic was still valve-paused. The mic only
    /// comes back after load has stayed calm for `micResumeCalmSeconds` — the calm
    /// reading was taken without the mic recognizer, so resuming right away would
    /// flap it on and off every ~35 s.
    private var micCalmSince: ContinuousClock.Instant?
    private static let micResumeCalmSeconds: Double = 90

    /// IDs of currently-displayed watchdog warnings, so we can dismiss them when the
    /// underlying problem resolves itself (e.g. audio frames start flowing).
    private var noFramesWarningID: UUID?
    private var noTranscriptsWarningID: UUID?
    /// IDs of two startup notes shown while status is still `.starting`. Both get
    /// dismissed as soon as we leave `.starting` (either to `.listening` once a
    /// frame arrives, or to `.error` if something fails). Without these the user
    /// has no signal that a model download is in progress and they sit on a
    /// "loading forever" spinner on first launch.
    private var slowStartupNoteID: UUID?
    private var stuckStartupNoteID: UUID?
    /// ID of the "Transcription is running. Add a Gemini API key…" note. Tracking
    /// it lets us avoid appending a duplicate on a stop+start cycle within the
    /// same session, and dismiss it the moment a key is set.
    private var transcriptionOnlyNoteID: UUID?
    private var saveHealth = SaveHealth()
    private var saveFailureNoteID: UUID?
    /// Per-channel scheduled "cycle the recognizer" tasks, used to debounce VAD boundary
    /// events. Mid-sentence pauses (~0.4 s) shouldn't split a transcript line — only
    /// genuine end-of-utterance pauses should. A pending task is cancelled when speech
    /// resumes within the debounce window.
    private var pendingBoundaryTasks: [AudioChannel: Task<Void, Never>] = [:]
    private var settingsObserver: AnyCancellable?
    private var permissionsObserver: AnyCancellable?
    private var pausedObserver: AnyCancellable?
    /// Per-channel mute flags mirrored off the main actor. The mixer-output
    /// consumer is a detached task that checks mute state once per audio frame;
    /// reading the `@Published` flags directly would force a `MainActor.run` hop
    /// per frame. Instead these Combine sinks push every toggle change into a
    /// lock-protected cache the consumer reads synchronously with no actor hop.
    private let muteFlags = OSAllocatedUnfairLock(initialState: MuteFlags())
    private var micMuteObserver: AnyCancellable?
    private var systemMuteObserver: AnyCancellable?
    private let listeningActivity = ListeningActivity()
    private var wakeObserver: NSObjectProtocol?

    /// Plain value mirror of the overlay's two mute toggles, read by the audio
    /// pipeline consumer without touching the main actor.
    private struct MuteFlags: Sendable {
        var micMuted = false
        var systemMuted = false
    }
    /// Subscribes to `overlayState.$sessionContext` and schedules a debounced save.
    /// Manual debouncing rather than Combine's `.debounce` because the latter reads
    /// `currentSession?.id` at fire time, which lets a fast session switch route
    /// session A's pending save into session B's file. This sink instead captures
    /// the session ID synchronously per-emission via `scheduleContextSave`.
    private var sessionContextSaver: AnyCancellable?
    /// In-flight debounced save for the session context. Holding the session ID
    /// alongside the value means switching sessions can flush this to the correct
    /// file (the *old* one) before swapping `currentSession`.
    private var pendingContextSave: (id: SessionID, value: SessionContext, work: DispatchWorkItem)?
    /// Set during `openSession` so the just-loaded context value doesn't immediately
    /// schedule a write back (it would be a no-op, but avoids triggering touches).
    private var isLoadingSessionContext: Bool = false

    private(set) var isRunning = false
    /// Monotonic session counter, bumped on every start AND stop. Watchdog tasks
    /// capture the generation they were armed for and no-op if it moved on —
    /// without this, a quick stop→start left session N's 6 s/14 s watchdogs
    /// alive to fire against session N+1's counters (false "no audio" warnings,
    /// and in the worst case an auto-SCK switch bouncing the wrong session).
    private var sessionGeneration = 0
    /// One-shot override for the mic-mute default applied at session start.
    /// Set by `restartListening()` so an automatic bounce (silent-tap watchdog,
    /// capture-path switch) preserves the user's in-session mute instead of
    /// resetting it to the `alwaysTranscribeMic` default.
    private var pendingMicMuteRestore: Bool?
    /// True while `runStartup` is in progress. Prevents the user from double-clicking
    /// Play (or the disabled-but-still-clickable stop affordance) from re-entering startup
    /// while audio capture is mid-setup, which would leave duplicate captures running.
    private var isStartingUp: Bool { inProgressStartupGeneration != nil }
    /// Stop bumps `sessionGeneration` but can't interrupt a model load, so a startup can
    /// outlive its Stop. A mismatch with `sessionGeneration` means nobody wants it anymore.
    private var inProgressStartupGeneration: Int?
    private var isStartupLive: Bool { inProgressStartupGeneration == sessionGeneration }
    private var isStartupWanted: Bool { isStartupLive || queuedPlay.isQueued }
    private var queuedPlay = QueuedPlay()
    private var queuedPlayNoteID: UUID?
    /// A count, not a flag, because quit, the Sessions button and the resource valve can
    /// each be stopping at the same time.
    private var stopsInFlight = 0
    private(set) var currentSession: SessionMeta?
    var openingSessions = SessionCleanup.OpeningSessions()
    private var openGate = SessionOpenGate()
    /// The last open asked for. Each new open waits for it so two never run at once.
    private var openTask: Task<Void, Never>?
    /// Sessions that must not be deleted: the current one and any still opening.
    var sessionIDsInUse: Set<SessionID> {
        var ids = openingSessions.ids
        if let current = currentSession?.id { ids.insert(current) }
        return ids
    }
    /// Summaries of earlier sessions in the current session's project, loaded when the
    /// session opens. Nil when the session has no project or the project has no history.
    private var projectHistory: ProjectHistoryCache?
    /// Bumped on every history load or clear, so a slow load can tell it is out of date.
    private var projectHistoryGeneration = 0

    private struct ProjectHistoryCache {
        let sessionID: SessionID
        let projectID: UUID
        let includesOther: Bool
        let block: String
    }
    /// Title-and-summary jobs started when a session ends, so one session never has two.
    private var wrapUpTasks: [SessionID: Task<Void, Never>] = [:]
    /// The feedback reply being written, so a second click can't start another and a
    /// session switch can stop it.
    private var feedbackMessageID: UUID?
    private var feedbackRequestActive = false
    /// Reopens onboarding. Set by `AppDelegate`; the coordinator calls it when
    /// something needs a permission, instead of asking macOS itself.
    var requestSetup: (() -> Void)?

    init() {
        // Wire up the AI provider eagerly if the active model's vendor has a
        // key, so the composer works before/without ever clicking ▶ Play. AI
        // prompts are independent of listening.
        if let provider = makeProviderForActiveModel() {
            aiProvider = provider
            aiProviderModel = settings.activeModel
        }

        settingsObserver = settings.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.refreshDerivedState() }
        }

        // Onboarding can grant a permission while a "needs permission" banner is
        // up; follow the permission state so the banner clears on its own.
        permissionsObserver = permissions.$snapshot.dropFirst().sink { [weak self] snapshot in
            DispatchQueue.main.async { [weak self] in
                self?.overlayState.permissionStatus = snapshot
                self?.refreshDerivedState()
            }
        }

        pausedObserver = overlayState.$isAIPaused
            .removeDuplicates()
            .sink { [weak self] _ in
                // The toggle button itself is the visual indicator — no system note needed.
                // A change the valve didn't make is an explicit user choice, so stop
                // tracking it for auto-resume: recovery must never fight the user.
                guard let self, !self.valveTogglingAI else { return }
                self.tier1PausedAI = false
            }

        sessionContextSaver = overlayState.$sessionContext
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] (context: SessionContext) in
                self?.scheduleContextSave(context)
            }

        // Mirror the mute toggles into the off-main-actor cache so the per-frame
        // pipeline consumer never has to hop to the main actor to check them. The
        // `@Published` projected publisher delivers the newly-set value, so the
        // cache stays in sync the instant a toggle flips.
        micMuteObserver = overlayState.$isMicrophoneMuted
            .removeDuplicates()
            .sink { [weak self] muted in
                guard let self else { return }
                self.muteFlags.withLock { $0.micMuted = muted }
                // A change the valve didn't make is the user's call; never undo it.
                if !self.valveTogglingMic { self.tier1MutedMic = false }
            }
        systemMuteObserver = overlayState.$isSystemAudioMuted
            .removeDuplicates()
            .sink { [weak self] muted in
                self?.muteFlags.withLock { $0.systemMuted = muted }
            }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleWake() }
        }
    }

    /// Closing the lid or a long sleep can leave capture running but silent.
    /// After a wake with a session running, give audio a few seconds to resume
    /// and restart the capture if it did not.
    private func handleWake() {
        guard isRunning else { return }
        let generation = sessionGeneration
        let framesBefore = overlayState.audioFrameCount
        wpInfo("[Coordinator] Mac woke up while listening; checking that audio resumes")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: WakeRecovery.gracePeriodSeconds * 1_000_000_000)
            guard let self, self.isRunning, self.sessionGeneration == generation else { return }
            guard WakeRecovery.needsRestart(framesBefore: framesBefore, framesAfter: self.overlayState.audioFrameCount) else { return }
            wpWarn("[Coordinator] No audio after wake; restarting capture")
            self.overlayState.appendSystemNote("ℹ️ Audio stopped when your Mac woke up. Restarting the capture.", category: .transcript)
            await self.restartListening()
        }
    }

    /// Debounces saves of the session context to disk so typing bursts don't
    /// generate per-keystroke writes. Crucially, the target session ID is captured
    /// here at scheduling time, not at fire time — without that, a session switch
    /// during the debounce window would write the wrong session's content into the
    /// new session's `context.json`.
    private func scheduleContextSave(_ value: SessionContext) {
        if isLoadingSessionContext { return }
        // During a switch `currentSession` is already the new session but the panel still
        // holds the old context, so saving it now would overwrite the new session's file.
        guard let id = currentSession?.id, id == overlayState.sessionContextOwner else { return }

        if let pending = pendingContextSave {
            if pending.id == id {
                // Same session — just re-arm the timer with the latest value.
                pending.work.cancel()
            } else {
                // Different session somehow already has a pending save (race with
                // useSession). Flush it to its *captured* session before scheduling
                // the new one, so we never lose content or cross-write files.
                pending.work.cancel()
                let toSave = pending.value
                let oldID = pending.id
                Task { await SessionStore.shared.saveContext(toSave, to: oldID) }
            }
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.pendingContextSave else { return }
            let toSave = pending.value
            let targetID = pending.id
            self.pendingContextSave = nil
            Task { await SessionStore.shared.saveContext(toSave, to: targetID) }
        }
        pendingContextSave = (id: id, value: value, work: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Cancels any pending debounced save and writes its value to the session it
    /// was *captured for* — synchronously awaiting the save before returning so a
    /// caller about to swap `currentSession` knows the old session's content is
    /// safely on disk first.
    private func flushPendingContextSave() async {
        guard let pending = pendingContextSave else { return }
        pending.work.cancel()
        pendingContextSave = nil
        await SessionStore.shared.saveContext(pending.value, to: pending.id)
    }

    func bootstrap() async {
        log.info("Bootstrap")
        // Checked before the permissions snapshot, because when this fires it
        // is the *reason* the permissions look wrong: a translocated bundle
        // gets a fresh randomized path each launch, so TCC never recognizes it
        // and every grant appears to have been revoked.
        reportInstallLocationIfProblematic()
        await permissions.refresh()
        overlayState.permissionStatus = permissions.snapshot
        overlayState.status = .idle
        log.info("Permissions snapshot: mic=\(String(describing: self.permissions.snapshot.microphone), privacy: .public), screen=\(String(describing: self.permissions.snapshot.screenRecording), privacy: .public)")
    }

    /// Surfaces App Translocation as a first-class diagnostic instead of
    /// letting it present as "this app keeps losing its permissions".
    ///
    /// Posted as a `.general` note so it sits above both lanes — it's about the
    /// install, not about audio or the AI. Also written to the log so it shows
    /// up in a bug report even if the user never opens the overlay.
    private func reportInstallLocationIfProblematic() {
        guard InstallDiagnostics.isTranslocated else { return }
        wpWarn("[Install] Running from an App Translocation mount (\(InstallDiagnostics.currentBundlePath)) — TCC permissions cannot persist across launches until the quarantine flag is cleared.")
        overlayState.appendSystemNote(
            InstallDiagnostics.translocationMessage,
            category: .general,
            actionLabel: "Copy fix command",
            actionKind: .copyQuarantineFixCommand
        )
    }

    private var hardCeilingMonitor: HardCeilingMonitor?

    /// Refreshes the provider model lists once their saved copy is a day old. Needs the API keys
    /// in memory, so a vendor whose key is still locked in the Keychain is skipped until Settings opens.
    func refreshModelListsIfStale() async {
        await AIModelCatalog.shared.refreshIfStale(keys: [
            .gemini: settings.geminiAPIKey,
            .anthropic: settings.anthropicAPIKey
        ])
    }

    /// Starts the last-resort watchdog. It runs for the whole life of the app, whether or not
    /// anything is listening, and does not depend on the Settings switch for the soft valve.
    func startHardCeilingMonitor() {
        guard hardCeilingMonitor == nil else { return }
        let monitor = HardCeilingMonitor { [weak self] reason, sample in
            Task { @MainActor in await self?.emergencyShutdown(reason: reason, sample: sample) }
        }
        hardCeilingMonitor = monitor
        monitor.start()
    }

    /// The app is about to freeze the Mac: write what we have to disk and quit. If this
    /// hangs, `HardCeilingMonitor` ends the process on its own after a short deadline.
    private func emergencyShutdown(reason: HardCeilingReason, sample: ResourceSample) async {
        queuedPlay.clear()
        wpError("[Coordinator] Hard ceiling crossed (\(reason.label)): cpu=\(Int(sample.cpuPercent.rounded()))%, footprint=\(sample.memoryBytes / 1_000_000) MB. Saving the session and quitting.")
        captureOpenUtterances()
        await flushPendingContextSave()
        await flushPendingTranscriptLines()
        await projects.flush()
        NSApp.terminate(nil)
    }

    func shutdown() async {
        log.info("Shutdown")
        await stopListening()
        // The session context flush already happens inside `stopListening`. Global
        // context lives outside of any session, so make sure its in-flight debounce
        // is drained too — otherwise the last edit in the Sessions home page can
        // vanish when the app terminates mid-debounce.
        await globalContext.flush()
        await projects.flush()
    }

    private func refreshDerivedState() {
        // The CPU readout setting was switched off (or the header line hidden):
        // hide the value now; the monitor's next tick stops sampling.
        if overlayState.systemCPUPercent != nil,
           !settings.showSystemCPUInOverlay || settings.overlayCompactChrome {
            overlayState.systemCPUPercent = nil
        }
        // Sync the live `aiProvider` reference with the current active model
        // and whichever key its vendor needs. Runs whether or not we're
        // actively listening — composer prompts work independently.
        let provider = makeProviderForActiveModel()
        if let provider {
            // Rebuild on either: provider absent (key just added), or active
            // model changed (user picked a different one in Settings / the
            // overlay). Without the model check, switching mid-session had
            // no effect until the next app launch.
            if aiProvider == nil || aiProviderModel != settings.activeModel {
                aiProvider = provider
                aiProviderModel = settings.activeModel
            }
            // A key was set while the transcription-only note is on screen — dismiss
            // it now, otherwise it lingers as misleading "Add an API key" copy.
            dismissTranscriptionOnlyNote()
        } else if aiProvider != nil {
            aiProvider = nil
            aiProviderModel = nil
            overlayState.appendSystemNote("ℹ️ AI key for the selected model was removed. Transcription still running; AI features disabled until a key is added.", category: .general)
        }

        if !isRunning {
            switch overlayState.status {
            case .needsAPIKey:
                if provider != nil { overlayState.status = .idle }
            case .needsPermission(let kind):
                let granted = permissions.status(of: kind) == .granted
                if granted || (kind == .microphone && !settings.captureMicrophone) {
                    overlayState.status = .idle
                }
            default:
                break
            }
        }
    }

    // MARK: - Lifecycle

    func startListening() async {
        guard !isRunning, !isStartingUp else {
            wpInfo("[Coordinator] startListening: already running/starting, skipping")
            return
        }
        await runStartup()
        guard queuedPlay.take() else { return }
        dismissStartupNotes()
        await startListening()
    }

    private func runStartup() async {
        sessionGeneration += 1
        let startupGeneration = sessionGeneration
        inProgressStartupGeneration = startupGeneration
        defer {
            inProgressStartupGeneration = nil
            // A selector click during a startup that didn't make it is already in
            // the setting; the next ▶ uses it, so there's nothing to switch live.
            if !isRunning { requestedSpokenLocale = nil }
            overlayState.status = .afterStartupReturned(
                current: overlayState.status,
                isRunning: isRunning,
                isPlayQueued: queuedPlay.isQueued
            )
        }
        wpInfo("[Coordinator] ▶ startListening")
        // Fresh AsyncStream instances per session — see the property declarations
        // for why. Doing this here (rather than at `stopListening` time) keeps the
        // instances valid for any UI / debug code that reads them between sessions.
        audioMixer = AudioMixer()
        triggerEngine = TriggerEngine()
        systemCapture = SystemAudioCapture()
        micCapture = MicrophoneCapture()
        // VAD holds per-channel `isSpeaking` state; if the previous session ended
        // mid-utterance, that state lingers and the next session's first frames are
        // mis-classified (no `.speechStarted` until silence is detected first).
        await vad.reset()
        // Surface the "spinning up" state immediately so the user gets feedback on the
        // Play click. We hold .starting until the first audio frame arrives (in the
        // mixer-output consumer below) so the visible transition lines up with the
        // pipeline actually being live, not just with our setup code returning.
        overlayState.status = .starting
        // Kick off the startup watchdog BEFORE any awaits — `makeStartedTranscriber()`
        // can block for tens of seconds on first launch while macOS downloads the
        // on-device speech model, and the normal no-frames watchdog doesn't start
        // until after `isRunning = true`. Without this the user sits on an opaque
        // "Starting…" spinner with no signal at all.
        startStartupWatchdog()
        await permissions.refresh()
        guard startupGeneration == sessionGeneration else {
            await abortStartupCapture()
            return
        }
        overlayState.permissionStatus = permissions.snapshot

        // Every macOS permission is requested once, in onboarding. Pressing Play
        // must never open a system dialog, so a missing permission stops here and
        // points the user at Setup instead.
        if settings.captureMicrophone, permissions.snapshot.microphone != .granted {
            wpWarn("[Coordinator] microphone not allowed — stopping before capture starts")
            await blockStartup(
                for: .microphone,
                note: "⚠️ Microphone access isn't allowed. Open Setup to allow it, or turn off microphone capture in Settings → Capture."
            )
            return
        }
        // The locale is read once here so the permission check and the engine
        // agree even if the overlay's language selector is clicked mid-startup
        // (that click is applied as a live switch once startup finishes).
        let startupLocale = settings.localeIdentifier
        if !Self.usesParakeet(localeIdentifier: startupLocale), permissions.snapshot.speechRecognition != .granted {
            wpWarn("[Coordinator] speech recognition not allowed for a non-English locale — stopping before capture starts")
            await blockStartup(
                for: .speechRecognition,
                note: "⚠️ Speech Recognition isn't allowed, and it is needed to transcribe \(startupLocale). Open Setup to allow it."
            )
            return
        }

        // Surface what audio devices the OS is presenting before we start capture, so the
        // user can immediately see in Diagnostics whether they're using the device they
        // expected (built-in vs USB vs Bluetooth vs aggregate vs virtual).
        if let out = MicrophoneCapture.defaultOutputDeviceInfo() {
            wpInfo("Default output device: \(out.name ?? "unknown") (id=\(out.id))")
        }
        if let mic = MicrophoneCapture.defaultInputDeviceInfo() {
            wpInfo("Default input device: \(mic.name ?? "unknown") (id=\(mic.id))")
        }

        // Audio capture path. Prefer Core Audio Process Taps when available (macOS 14.4+):
        // pure audio capture, no Screen Recording prompt, no "screen is being recorded"
        // mode that breaks Live Captions and confuses some macOS audio routing setups.
        // ScreenCaptureKit remains the fallback for older OSes or when the tap fails.
        // The `forceScreenCaptureKitForSystemAudio` flag is auto-managed by the
        // silent-tap watchdog for Macs (some Mac mini configurations) where
        // ProcessTap creates without error but silently delivers zero frames —
        // once set, the SCK path is used instead, which triggers the Screen
        // Recording permission prompt and reliably captures audio there.
        if #available(macOS 14.4, *), !settings.forceScreenCaptureKitForSystemAudio {
            let pt = ProcessAudioCapture()
            do {
                try await pt.start()
                guard startupGeneration == sessionGeneration else {
                    pt.stop()
                    await abortStartupCapture()
                    return
                }
                processTapFrames = pt.frames
                processTapStop = { pt.stop() }
                wpInfo("[Coordinator] ✓ Using Core Audio Process Tap (audio-only, no screen recording)")
            } catch {
                guard startupGeneration == sessionGeneration else {
                    await abortStartupCapture()
                    return
                }
                wpWarn("Process Tap unavailable (\(error.localizedDescription)); falling back to ScreenCaptureKit")
            }
        } else if settings.forceScreenCaptureKitForSystemAudio {
            wpInfo("[Coordinator] ProcessTap skipped (forceScreenCaptureKitForSystemAudio = true — set by the silent-tap watchdog on a previous session)")
        }

        if processTapFrames == nil {
            // SCK fallback path — needs Screen Recording permission. If onboarding
            // never asked for it, probing would raise a brand-new system dialog
            // during Play, so send the user to Setup instead.
            let priorScreenRecording = permissions.snapshot.screenRecording
            if priorScreenRecording != .granted, !permissions.hasAskedForScreenRecording {
                wpWarn("[Coordinator] Screen Recording needed for the ScreenCaptureKit path but never requested — stopping")
                await blockStartup(
                    for: .screenRecording,
                    note: "⚠️ Hearing system audio on this Mac needs Screen Recording (audio only, no video is saved). Open Setup to allow it."
                )
                return
            }
            do {
                _ = try await SCShareableContent.current
                guard startupGeneration == sessionGeneration else {
                    await abortStartupCapture()
                    return
                }
                permissions.markScreenRecordingGranted()
                overlayState.permissionStatus = permissions.snapshot
                wpInfo("[Coordinator] ✓ Screen Recording probe passed (SCK fallback)")
                if priorScreenRecording != .granted {
                    wpInfo("Screen Recording permission detected on this run")
                }
            } catch {
                guard startupGeneration == sessionGeneration else {
                    await abortStartupCapture()
                    return
                }
                wpError("Screen Recording probe failed: \(error.localizedDescription)")
                overlayState.appendSystemNote("⚠️ Screen Recording isn't allowed. Turn on Whisper Pilot in System Settings → Privacy & Security → Screen & System Audio Recording. macOS may ask you to quit and reopen Whisper Pilot afterwards.", category: .general)
                overlayState.status = .needsPermission(.screenRecording)
                await abortStartupCapture()
                return
            }
        }

        // Transcription does NOT depend on the LLM — it runs locally. We deliberately
        // allow listening without a Gemini API key so users can use the app as a
        // standalone transcriber, or debug the audio pipeline independently of any AI
        // integration. AI features (detected-question triggers, auto-send, the composer)
        // noop until a key is present.
        wpInfo("[Coordinator] starting modules")
        // A language switch from the previous session may still be releasing or
        // loading a model; let it finish so two models are never resident at once.
        if let pendingSwitch = languageSwitchTask {
            // Not cancelled on Stop: the switch already releases what it built
            // once it sees the router stopped, and cancelling mid-load could
            // abandon an engine whose release then goes untracked.
            wpInfo("[Coordinator] waiting for the previous language switch to finish")
            overlayState.appendSystemNote("⏳ Finishing the previous language switch…", category: .general)
            await pendingSwitch.value
            guard startupGeneration == sessionGeneration else {
                await abortStartupCapture()
                return
            }
        }
        // Same for the engine of the session just stopped: its model goes first.
        let previousEngineReleased = await awaitPreviousEngineRelease()
        guard startupGeneration == sessionGeneration else {
            await abortStartupCapture()
            return
        }
        guard previousEngineReleased else {
            wpError("[Coordinator] previous speech engine still holds its model — not loading another")
            overlayState.status = .error("Previous speech engine still shutting down")
            dismissStartupNotes()
            overlayState.appendSystemNote(
                "⚠️ The previous speech engine is still freeing its memory, so a second one wasn't loaded on top of it. Press ▶ again in a few seconds.",
                category: .general
            )
            await abortStartupCapture()
            return
        }
        let channels = transcriptionChannels()
        let transcriber: RoutedTranscriber
        do {
            let engine = try await makeStartedTranscriber(localeIdentifier: startupLocale, channels: channels)
            transcriber = RoutedTranscriber(engine: engine, localeIdentifier: startupLocale, enabledChannels: channels)
        } catch {
            // Its model may outlive this failed start: the next ▶ waits for it.
            if let notReleased = error as? EngineNotReleasedError, let completion = notReleased.releaseCompletion {
                unroutedEngineReleases.append(completion)
            }
            guard startupGeneration == sessionGeneration else {
                await abortStartupCapture()
                return
            }
            wpError("Transcriber start failed: \(error.localizedDescription)")
            ErrorReporter.offer(kind: "transcriber-start", title: "Transcriber failed to start",
                                detail: "The transcriber could not start: \(error.localizedDescription)")
            overlayState.status = .error(error.localizedDescription)
            dismissStartupNotes()
            await abortStartupCapture()
            return
        }
        guard startupGeneration == sessionGeneration else {
            releaseTranscriber(transcriber)
            await abortStartupCapture()
            return
        }
        self.transcriber = transcriber

        // Presence check, not a read: pressing ▶ shouldn't cost a keychain
        // authorization dialog just to decide whether to show a note. The
        // secret itself is read later, only if an AI call actually happens.
        if aiProvider != nil {
            // Key present — make sure no stale "transcription-only" note is hanging
            // around from an earlier run in this session.
            dismissTranscriptionOnlyNote()
        } else if transcriptionOnlyNoteID == nil {
            // Append exactly once per session. Without this guard, a stop+start cycle
            // (or returning to the same session via the back button) would stack a
            // second identical note on top of the first.
            wpInfo("[Coordinator] no API key for active model — transcription-only mode")
            let keyLocked = settings.keychainAccess == .needsUnlock || settings.keychainAccess == .denied
            transcriptionOnlyNoteID = overlayState.appendSystemNote(
                keyLocked
                    ? "ℹ️ Transcription is running. Your API key is saved, but macOS hasn't let Whisper Pilot open it. Go to Settings → AI Provider and press “Allow Keychain access” to enable AI suggestions."
                    : "ℹ️ Transcription is running. Add an API key for the selected model in Settings to enable AI suggestions.",
                category: .general
            )
        }

        do {
            if processTapFrames == nil {
                try await systemCapture.start()
                guard startupGeneration == sessionGeneration else {
                    releaseTranscriber(transcriber)
                    self.transcriber = nil
                    await abortStartupCapture()
                    return
                }
                wpInfo("[Coordinator] systemCapture.start OK (SCK)")
            }
            if settings.captureMicrophone {
                micCapture.preferredDeviceUID = settings.microphoneDeviceUID
                try await micCapture.start()
                guard startupGeneration == sessionGeneration else {
                    releaseTranscriber(transcriber)
                    self.transcriber = nil
                    await abortStartupCapture()
                    return
                }
                wpInfo("[Coordinator] micCapture.start OK")
            } else {
                wpInfo("[Coordinator] microphone capture disabled in settings")
            }
        } catch {
            guard startupGeneration == sessionGeneration else {
                releaseTranscriber(transcriber)
                self.transcriber = nil
                await abortStartupCapture()
                return
            }
            wpError("Pipeline start failed: \(error.localizedDescription)")
            ErrorReporter.offer(kind: "pipeline-start", title: "Audio pipeline failed to start",
                                detail: "The audio pipeline could not start: \(error.localizedDescription)")
            overlayState.status = .error(error.localizedDescription)
            dismissStartupNotes()
            if let router = self.transcriber { releaseTranscriber(router) }
            self.transcriber = nil
            await abortStartupCapture()
            return
        }

        // Apply the "always transcribe my mic" default for this session. When off, the
        // mic channel starts muted (frames dropped before VAD/transcription) so the mic
        // recognizer doesn't run by default; system audio still transcribes. The user can
        // flip it on any time with the in-session mic toggle. Set before the pipeline so
        // the mute mirror is in place before the first frame is processed. An automatic
        // bounce (`restartListening`) restores the user's in-session choice instead.
        overlayState.isMicrophoneMuted = pendingMicMuteRestore ?? !settings.alwaysTranscribeMic
        pendingMicMuteRestore = nil

        startPipeline(transcriber: transcriber, ai: aiProvider)

        isRunning = true
        listeningActivity.begin()
        // Keep status as `.starting` here — the mixer-output consumer flips it to
        // `.listening` when the first audio frame arrives, so the UI's "ready" state
        // matches the moment audio is actually flowing rather than the moment our
        // setup returned. If audio never arrives, the 6-second watchdog surfaces a
        // warning so the user isn't left guessing.
        wpInfo("[Coordinator] ✓ Pipeline started, awaiting first audio frame")
        startNoFramesWatchdog()
        startResourceMonitor()
        Task { [weak self] in await self?.startTranslationIfNeeded() }
        // The PT | EN selector was clicked while starting up: apply it live now.
        // Comparing with the setting (not only the queued pick) also covers a
        // click that an earlier session's switch task saw and set aside.
        if requestedSpokenLocale == nil, !SpokenLanguage.sameLocale(settings.localeIdentifier, startupLocale) {
            requestedSpokenLocale = settings.localeIdentifier
        }
        drainSpokenLanguageRequests()
    }

    // MARK: - Live translation

    /// Builds the translation pipeline for this session, if it should exist at
    /// all. Every gate is a reason to stay nil, and staying nil is the whole
    /// "off costs nothing" guarantee — no session, no queue, no work.
    ///
    /// The source language is the transcription locale rather than anything
    /// detected per line: one transcriber instance serves both channels, so the
    /// app can only ever hear one language anyway. Detecting a language the
    /// recognizer can't transcribe would be theatre.
    private func startTranslationIfNeeded() async {
        guard translationQueue == nil else { return }
        // A language switch is swapping the engine; it rebuilds translation for
        // the new language once it is done.
        guard !translationPausedForLanguageSwitch else { return }
        guard settings.translationIsConfigured else { return }
        guard #available(macOS 15.0, *) else { return }

        // While listening, translate from what the engine actually transcribes
        // (the overlay selector can change it mid-session).
        let sourceIdentifier = transcriptionLocaleIdentifier
        let targetIdentifier = settings.translationTargetIdentifier
        guard !TranslationSupport.isSameLanguage(sourceIdentifier, targetIdentifier) else { return }
        let availability = await TranslationSupport.availability(
            from: sourceIdentifier, to: targetIdentifier)
        // A switch may have started, or another start won, while this waited.
        guard translationQueue == nil, !translationPausedForLanguageSwitch,
              SpokenLanguage.sameLocale(sourceIdentifier, transcriptionLocaleIdentifier)
        else { return }
        guard availability == .installed else {
            // Never prompt for a download here. The sheet can only be raised
            // from the SwiftUI `.translationTask` path in Settings, and mid-
            // meeting is the worst possible moment for a modal regardless.
            wpWarn("[Coordinator] live translation waiting: \(sourceIdentifier) → \(targetIdentifier) reported \(availability)")
            if translationMissingNoteID == nil {
                translationMissingNoteID = overlayState.appendSystemNote(
                    "Live translation is on, but the \(languageName(targetIdentifier)) language pack isn't installed. Open Settings → Translation to download it. Transcription is unaffected.",
                    category: .transcript
                )
            }
            retryTranslationWhenInstalled(from: sourceIdentifier, to: targetIdentifier)
            return
        }
        translationRetryTask?.cancel()
        translationRetryTask = nil
        if let note = translationMissingNoteID {
            overlayState.removeMessage(id: note)
            translationMissingNoteID = nil
        }
        guard
            let source = TranslationSupport.language(from: sourceIdentifier),
            let target = TranslationSupport.language(from: targetIdentifier)
        else { return }

        // Two ways to get a session, same feature either side. On 26+ the
        // service builds its own and owns it. Below that, no non-view init
        // exists, so we publish the pair and the overlay's `.translationTask`
        // host hands a session back through `adoptTranslationSession`.
        let service: any TranslationProviding
        if #available(macOS 26.0, *) {
            service = AppleTranslationService(source: source, target: target)
            overlayState.sequoiaTranslationPair = nil
        } else {
            let sequoia = SequoiaTranslationService()
            service = sequoia
            pendingSequoiaTranslationService = sequoia
            // Publishing the pair is what mounts the host and starts the
            // modifier. Translations issued before it lands are queued inside
            // the service rather than dropped.
            overlayState.sequoiaTranslationPair = TranslationLanguagePair(
                source: sourceIdentifier, target: targetIdentifier)
        }
        let buffer = transcriptBuffer
        let queue = TranslationQueue(provider: service) { [weak self] id, translated in
            await buffer.setTranslation(id: id, translated)
            // Republish so the row repaints with its translation. The
            // transcript consumer's own publish is driven by incoming audio; a
            // translation that lands during a pause would otherwise sit
            // invisible until the next word was spoken.
            await MainActor.run { [weak self] in self?.requestTranslationPublish() }
        }
        // Rows already on screen are never translated — enabling mid-session
        // applies forward only, so the toggle can't fire a burst of up to 150
        // calls and trip the very safety valve this feature hooks into.
        await queue.markBaseline(await buffer.snapshot())
        await queue.setPersistentFailureHandler { error in
            await MainActor.run {
                ErrorReporter.shared.report(
                    kind: "translation-failing",
                    title: "Live translation keeps failing",
                    detail: "Live translation failed several times in a row: \(error)"
                )
            }
        }
        translationQueue = queue
        translationSourceLocale = sourceIdentifier
        watchForMissingSequoiaSession()

        wpInfo("[Coordinator] live translation on: \(sourceIdentifier) → \(targetIdentifier)")
        // First call costs ~834 ms versus ~34 ms steady state. Paying it here,
        // during startup, keeps it off the first line the user actually cares
        // about.
        await queue.prewarm()
    }

    /// On macOS 15.0-25.x the session comes from a SwiftUI host. If it never
    /// arrives, translations wait silently forever, so check shortly after start.
    private func watchForMissingSequoiaSession() {
        guard #available(macOS 15.0, *),
              let service = pendingSequoiaTranslationService as? SequoiaTranslationService
        else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.pendingSequoiaTranslationService === service else { return }
            if await !service.hasSession {
                ErrorReporter.shared.report(
                    kind: "translation-no-session",
                    title: "Live translation session never started",
                    detail: "Live translation is on, but no translation session was created."
                )
            }
        }
    }

    /// The pack check can say "missing" for a pack that is installed (seen right
    /// after launch), or the user may download it mid-session. Either way,
    /// translation starts as soon as the pack shows up.
    private func retryTranslationWhenInstalled(from source: String, to target: String) {
        guard translationRetryTask == nil else { return }
        translationRetryToken &+= 1
        let token = translationRetryToken
        translationRetryTask = Task { [weak self] in
            let installed = await TranslationSupport.waitUntilInstalled(
                interval: .seconds(5),
                keepTrying: { [weak self] in
                    guard let self else { return false }
                    return await MainActor.run { self.isRunning && self.translationQueue == nil && self.settings.translationIsConfigured }
                },
                check: { await TranslationSupport.availability(from: source, to: target) }
            )
            guard let self else { return }
            // Clear only our own slot: a stop/rebuild may have replaced it with
            // a newer retry, which must stay cancellable.
            if self.translationRetryToken == token { self.translationRetryTask = nil }
            guard !Task.isCancelled else { return }
            if installed { await self.startTranslationIfNeeded() }
        }
    }

    /// `keepMissingNote`: a rebuild after a language switch keeps the "language
    /// pack isn't installed" note's id, so restarting doesn't stack a second copy
    /// (the target is unchanged, so the note still applies or gets removed).
    private func stopTranslation(keepMissingNote: Bool = false) async {
        translationRetryTask?.cancel()
        translationRetryTask = nil
        if !keepMissingNote { translationMissingNoteID = nil }
        translationSourceLocale = nil
        // Clearing the pair cancels the overlay's `.translationTask`, which
        // releases the session. Done first so nothing new can be issued against
        // a session that's going away.
        overlayState.sequoiaTranslationPair = nil
        // Release before dropping the reference. A translation issued before
        // the host delivered a session is parked on a `CheckedContinuation`
        // inside the service; discarding the service without resuming it leaks
        // that continuation, which Swift reports at runtime. Stopping during
        // startup — quick ▶ then ⏹ — is exactly when this happens.
        if #available(macOS 15.0, *),
           let sequoia = pendingSequoiaTranslationService as? SequoiaTranslationService {
            await sequoia.relinquish()
        }
        pendingSequoiaTranslationService = nil
        guard let queue = translationQueue else { return }
        translationQueue = nil
        await queue.stop()
        await flushPendingTranslationPublish()
    }

    private func requestTranslationPublish() {
        guard transcriptPublishThrottle.requestPublish() else { return }
        translationPublishTask = Task { [weak self] in
            while let remaining = self?.transcriptPublishThrottle.remaining(at: .now), remaining > .zero {
                try? await Task.sleep(for: remaining)
                if Task.isCancelled { return }
            }
            guard let self, self.transcriptPublishThrottle.takePending(at: .now) else { return }
            let snapshot = await self.transcriptBuffer.snapshot()
            guard !Task.isCancelled else { return }
            self.showTranscriptSnapshot(snapshot)
        }
    }

    /// Stopping would otherwise cancel a waiting publish and leave a translation
    /// that already arrived off the screen for good.
    private func flushPendingTranslationPublish() async {
        guard transcriptPublishThrottle.takePending(at: .now) else { return }
        translationPublishTask?.cancel()
        translationPublishTask = nil
        showTranscriptSnapshot(await transcriptBuffer.snapshot())
    }

    private func showTranscriptSnapshot(_ snapshot: [TranscriptSegment]) {
        // Assigning an @Published value always redraws the overlay, even when
        // nothing changed.
        if overlayState.transcript != snapshot { overlayState.transcript = snapshot }
    }

    /// Receives the `TranslationSession` produced by the overlay's SwiftUI host
    /// on macOS 15.0-25.x. `nil` means the host's task ended and the session is
    /// no longer usable.
    ///
    /// Takes `AnyObject?` because `OverlayActions` is reachable from code that
    /// still deploys to macOS 14 and can't name the type; the availability
    /// check and downcast live here.
    func adoptTranslationSession(_ object: AnyObject?) {
        guard #available(macOS 15.0, *) else { return }
        guard let service = pendingSequoiaTranslationService as? SequoiaTranslationService else { return }
        // A nil here is the previous host view finishing. It can arrive after
        // the next session's service exists, so it must not release that one;
        // `stopTranslation` already relinquishes the old service.
        guard let session = object as? TranslationSession else { return }
        // No prewarm here: `startTranslationIfNeeded` already called
        // `queue.prewarm()`, and on this path that call is parked inside the
        // service waiting for exactly this session. Adopting releases it.
        Task { await service.adopt(session) }
    }

    /// Reacts to the enable toggle being flipped during a live session. The
    /// target language deliberately does *not* apply live — the session is
    /// built from one fixed pair, and swapping it mid-meeting would leave the
    /// lane holding two languages.
    func translationSettingsChanged() {
        Task { [weak self] in
            guard let self else { return }
            guard self.isRunning else { return }
            if self.settings.translationIsConfigured {
                await self.startTranslationIfNeeded()
            } else {
                await self.stopTranslation()
            }
        }
    }

    private func languageName(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    // MARK: - Meeting language (overlay PT | EN selector)

    /// The overlay's PT | EN selector. Always updates the persisted
    /// `localeIdentifier`, so Settings, the transcript chips, translation and the
    /// next session all follow. While listening it also swaps the speech engine
    /// live — capture, session, transcript, chat and mute states are untouched.
    func selectSpokenLanguage(_ language: SpokenLanguage) {
        let current = settings.localeIdentifier
        let currentLanguage = SpokenLanguage(localeIdentifier: current)
        // Same language: keep its region as is. Otherwise return to the region
        // last used for that language (en-GB stays en-GB across EN → PT → EN).
        let base = currentLanguage == language ? current : (rememberedSpokenLocales[language] ?? current)
        let target = language.localeIdentifier(preservingRegionFrom: base)
        if let currentLanguage, currentLanguage != language {
            rememberedSpokenLocales[currentLanguage] = current
        }
        if current != target {
            wpInfo("[Coordinator] meeting language set to \(target) from the overlay (was \(current))")
            settings.localeIdentifier = target
        }
        // Not listening: the setting alone is the change; the next ▶ uses it.
        guard isRunning || isStartingUp else { return }
        requestedSpokenLocale = target
        drainSpokenLanguageRequests()
    }

    /// Runs queued language switches one at a time. Rapid clicks collapse into
    /// the newest pick. Started on a click, or at the end of a startup during
    /// which the selector was clicked. No timers: it only runs while there is
    /// a pick to apply.
    private func drainSpokenLanguageRequests() {
        guard languageSwitchTask == nil, isRunning, requestedSpokenLocale != nil else { return }
        overlayState.isSwitchingSpokenLanguage = true
        languageSwitchTask = Task { @MainActor [weak self] in
            await self?.runSpokenLanguageSwitches()
            self?.translationPausedForLanguageSwitch = false
            self?.overlayState.isSwitchingSpokenLanguage = false
            self?.publishTranscribingLocale()
            self?.languageSwitchTask = nil
        }
    }

    private func runSpokenLanguageSwitches() async {
        // Bound to the session it started in: after Stop → ▶ this task may still
        // be finishing, and a click meant for the new session must stay queued
        // for that session's own drain rather than be consumed here.
        let generation = sessionGeneration
        while sessionGeneration == generation {
            while let target = requestedSpokenLocale {
                guard sessionGeneration == generation else { return }
                requestedSpokenLocale = nil
                guard isRunning, stopsInFlight == 0 else { return }
                await switchSpokenLanguage(to: target)
            }
            // Once, after the last queued pick (switched, skipped or refused):
            // make translation match what the engine now transcribes.
            guard isRunning, sessionGeneration == generation, let router = transcriber else { return }
            if SpokenLanguage.translationNeedsRebuild(
                pausedForSwitch: translationPausedForLanguageSwitch,
                translationSource: translationSourceLocale,
                engineLocale: router.localeIdentifier
            ) {
                translationPausedForLanguageSwitch = false
                await stopTranslation(keepMissingNote: true)
                if isRunning, sessionGeneration == generation {
                    await startTranslationIfNeeded()
                }
            }
            // A pick that arrived during the rebuild is applied by this same
            // task (the click's own drain saw it running and left it queued).
            if requestedSpokenLocale == nil { return }
        }
    }

    /// One live switch. The router holds incoming audio, releases the old engine
    /// (and its model) before the new one loads, then replays the held audio into
    /// the new engine — see `RoutedTranscriber.switchEngine`.
    private func switchSpokenLanguage(to target: String) async {
        guard let router = transcriber, !router.isStopped else { return }
        let previous = router.localeIdentifier
        guard !SpokenLanguage.sameLocale(previous, target) else { return }
        let generation = sessionGeneration
        let targetName = spokenLanguageName(target)
        let previousName = spokenLanguageName(previous)

        // Apple's engines (every non-English locale) need Speech Recognition.
        // Check before touching the running engine so a refusal costs nothing.
        if !Self.usesParakeet(localeIdentifier: target), !speechRecognitionAllowed() {
            wpWarn("[Coordinator] meeting language switch to \(target) refused: Speech Recognition not allowed")
            revertSpokenLanguageSetting(failed: target, restoredTo: previous)
            overlayState.appendSystemNote(
                "⚠️ Can't switch to \(targetName): Speech Recognition isn't allowed, and it is needed to transcribe \(targetName). Still transcribing in \(previousName). Open Setup to allow it.",
                category: .general
            )
            return
        }

        // English runs on Parakeet. If its ~600 MB model isn't cached yet, fetch
        // it first — download only, nothing is loaded — while the current engine
        // keeps transcribing, so the switch itself is just a cache load.
        if Self.usesParakeet(localeIdentifier: target), !ParakeetTranscriber.isModelCached() {
            wpInfo("[Coordinator] English model not cached — downloading before switching")
            overlayState.appendSystemNote(
                "⬇️ Downloading the English speech model before switching. Still transcribing in \(previousName) meanwhile.",
                category: .general
            )
            let download = Task<Void, Error> {
                try await ParakeetTranscriber.downloadModelIfNeeded(statusNote: { [weak self] note in
                    Task { @MainActor [weak self] in
                        self?.overlayState.appendSystemNote(note, category: .general)
                    }
                })
            }
            spokenLanguageModelDownload = download
            let result = await download.result
            spokenLanguageModelDownload = nil
            guard isRunning, sessionGeneration == generation else { return }
            if case .failure(let error) = result {
                wpWarn("[Coordinator] English model download failed: \(error.localizedDescription)")
                revertSpokenLanguageSetting(failed: target, restoredTo: previous)
                overlayState.appendSystemNote(
                    "⚠️ Couldn't download the English speech model (\(error.localizedDescription)). Still transcribing in \(previousName).",
                    category: .general
                )
                return
            }
            // Picked something else while it downloaded: that pick wins.
            guard requestedSpokenLocale == nil else { return }
        }

        // Same for Apple's engine: if the target locale's on-device model isn't
        // installed, fetch it now while the current engine keeps transcribing,
        // rather than during the switch while audio is being held. Best effort:
        // if this fails, the switch itself reports it and restores the language.
        if !Self.usesParakeet(localeIdentifier: target) {
            if #available(macOS 26.0, *) {
                let locale = Locale(identifier: target)
                if await SpeechAnalyzerTranscriber.needsAssetInstall(for: locale) {
                    guard isRunning, sessionGeneration == generation else { return }
                    wpInfo("[Coordinator] \(target) speech model not installed — installing before switching")
                    overlayState.appendSystemNote(
                        "⬇️ Downloading the \(targetName) speech model before switching. Still transcribing in \(previousName) meanwhile.",
                        category: .general
                    )
                    let download = Task<Void, Error> {
                        try await SpeechAnalyzerTranscriber.installAssetsIfNeeded(for: locale)
                    }
                    spokenLanguageModelDownload = download
                    let result = await download.result
                    spokenLanguageModelDownload = nil
                    guard isRunning, sessionGeneration == generation else { return }
                    if case .failure(let error) = result {
                        wpWarn("[Coordinator] \(target) speech model install failed (\(error.localizedDescription)); trying the switch anyway")
                    }
                    guard requestedSpokenLocale == nil else { return }
                }
            }
        }

        // Translation is built for one source language. Stop it now so lines in
        // the new language never reach the old pair; the switch run rebuilds it
        // once, after the last queued pick.
        if !translationPausedForLanguageSwitch {
            translationPausedForLanguageSwitch = true
            await stopTranslation(keepMissingNote: true)
        }

        wpInfo("[Coordinator] switching meeting language live: \(previous) → \(target)")
        let outcome = await router.switchEngine(to: target) { [weak self] locale, channels in
            guard let self else { throw CancellationError() }
            return try await self.makeStartedTranscriber(localeIdentifier: locale, channels: channels)
        }
        publishTranscribingLocale()
        switch outcome {
        case .unchanged, .cancelled:
            return
        case .switched:
            wpInfo("[Coordinator] meeting language now \(target)")
            overlayState.appendSystemNote("🌐 Meeting language switched to \(targetName).", category: .general)
        case .restoredPrevious(let reason):
            revertSpokenLanguageSetting(failed: target, restoredTo: previous)
            overlayState.appendSystemNote(
                "⚠️ Couldn't switch to \(targetName) (\(reason)). Still transcribing in \(previousName).",
                category: .general
            )
        case .failed(let reason):
            // Neither language's engine would start. A session that looks live
            // but transcribes nothing is worse than an honest stop. The setting
            // goes back even if the session was stopped meanwhile, so the next
            // ▶ doesn't fail the same way.
            revertSpokenLanguageSetting(failed: target, restoredTo: previous)
            guard isRunning, sessionGeneration == generation else { return }
            ErrorReporter.offer(kind: "transcriber-switch", title: "Speech engine failed while switching language",
                                detail: "Switching the meeting language failed and the previous engine could not restart: \(reason)")
            await stopListening()
            overlayState.appendSystemNote(
                "⚠️ Transcription stopped: couldn't start speech recognition for \(targetName) or \(previousName) (\(reason)). Press ▶ to try again.",
                category: .general
            )
        case .oldEngineNotReleased:
            // The previous engine didn't confirm its model was freed (seen only
            // under extreme load). Loading another could leave two in memory, so
            // stop honestly instead. The setting keeps the pick: the next ▶ loads
            // only that model.
            guard isRunning, sessionGeneration == generation else { return }
            ErrorReporter.offer(kind: "transcriber-switch-release", title: "Speech engine didn't release its model while switching language",
                                detail: "Switching the meeting language to \(target) stopped: the \(previous) engine didn't release its model in time.")
            await stopListening()
            overlayState.appendSystemNote(
                "⚠️ Transcription stopped: the \(previousName) speech engine didn't free its memory in time, so \(targetName) wasn't loaded on top of it. Press ▶ to continue in \(targetName).",
                category: .general
            )
        }
    }

    /// Puts the setting back after a switch that didn't happen — unless the user
    /// already picked something else, which then wins.
    private func revertSpokenLanguageSetting(failed target: String, restoredTo previous: String) {
        guard requestedSpokenLocale == nil, settings.localeIdentifier == target else { return }
        settings.localeIdentifier = previous
    }

    /// The locale being transcribed while listening, else the setting.
    private var transcriptionLocaleIdentifier: String {
        transcriber?.localeIdentifier ?? settings.localeIdentifier
    }

    /// Mirrors the engine's locale for the overlay selector. Publishes only on
    /// change, which happens at start, stop and per switch.
    private func publishTranscribingLocale() {
        let locale = transcriber?.localeIdentifier
        if overlayState.transcribingLocaleIdentifier != locale {
            overlayState.transcribingLocaleIdentifier = locale
        }
    }

    private func speechRecognitionAllowed() -> Bool {
        permissions.snapshot.speechRecognition == .granted
            || SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    private func spokenLanguageName(_ identifier: String) -> String {
        SpokenLanguage(localeIdentifier: identifier)?.displayName ?? languageName(identifier)
    }

    // MARK: - Performance safety valve

    /// Begins polling the resource sampler while listening. Runs at ~1.3 Hz and
    /// only for the lifetime of the session — torn down in `stopListening`, so an
    /// idle app never samples. Each reading is stamped with a monotonic elapsed
    /// time (the governor needs a non-decreasing clock for its sustain windows)
    /// and fed to the governor; the returned decision is mapped to an action.
    private func startResourceMonitor() {
        resourceMonitorTask?.cancel()
        // Rebuild the governor from the current Settings thresholds so user edits
        // (CPU% / memory cap) apply to this session. `.reset()` is implied by the
        // fresh instance, but we keep it explicit for the per-episode latches below.
        resourceGovernor = ResourceGovernor(config: settings.resourceGovernorConfig)
        resourceGovernor.reset()
        tier1Engaged = false
        tier2Engaged = false
        tier1PausedAI = false
        tier1MutedMic = false
        resourceMonitorTask = Task { @MainActor [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(750))
                guard let self, self.isRunning, !Task.isCancelled else { return }
                // Sampler and governor are accessed through `self` (MainActor) so
                // the non-Sendable governor is never captured by this @Sendable task.
                let sample = self.resourceSampler.sample()
                // Publish for the live Diagnostics readout on every tick — independent
                // of the valve, so the numbers update even when the valve is disabled.
                self.overlayState.publishResourceSample(sample)
                // Whole-Mac CPU for the overlay header: off by default, and when
                // off this reads nothing at all. Samples every ~2 s otherwise.
                self.tickSystemCPUReadout()
                // Valve disabled in Settings: sample for the readout only, never trip
                // the governor (reverts to the old no-limit behavior).
                guard self.settings.safetyValveEnabled else {
                    // Valve switched off mid-episode: give the mic back right away.
                    self.resumeValveMutedMic(note: nil)
                    continue
                }
                let elapsed = start.duration(to: .now)
                let seconds = Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) * 1e-18
                self.handleResourceDecision(self.resourceGovernor.evaluate(sample, at: seconds))
            }
        }
    }

    /// One resource-monitor tick for the overlay's whole-Mac CPU readout. The
    /// value lives in `ActivityCounters`, so a new reading redraws only the
    /// header's counters line, never the whole overlay.
    private func tickSystemCPUReadout() {
        let shouldSample = SystemCPUOverlaySampler.shouldSample(
            settingEnabled: settings.showSystemCPUInOverlay,
            isListening: isRunning,
            readoutVisible: !settings.overlayCompactChrome
        )
        switch systemCPUSampler.tick(shouldSample: shouldSample, read: SystemCPUTicksReader.read) {
        case .keep:
            break
        case .clear:
            if overlayState.systemCPUPercent != nil { overlayState.systemCPUPercent = nil }
        case .show(let percent):
            if overlayState.systemCPUPercent != percent { overlayState.systemCPUPercent = percent }
        }
    }

    /// Stops the resource monitor and clears the valve's per-session state. Called
    /// from `stopListening` so the next session starts with a clean governor.
    private func stopResourceMonitor() {
        resourceMonitorTask?.cancel()
        resourceMonitorTask = nil
        systemCPUSampler.reset()
        if overlayState.systemCPUPercent != nil { overlayState.systemCPUPercent = nil }
        resourceGovernor.reset()
        // Clear the live readout — the monitor only samples while listening, so an
        // idle session shows "—" rather than a stale last reading.
        overlayState.publishResourceSample(nil)
        if tier1Engaged {
            dismissTier1Note()
            tier1Engaged = false
        }
        // If the valve (not the user) paused AI, lift that pause on teardown so a
        // resumed session never starts silently throttled by a stale valve decision.
        if tier1PausedAI && overlayState.isAIPaused {
            valveTogglingAI = true
            overlayState.isAIPaused = false
            valveTogglingAI = false
        }
        tier1PausedAI = false
        // Same for a valve-paused mic: the next session must honour the user's setting.
        resumeValveMutedMic(note: nil)
    }

    private func handleResourceDecision(_ decision: ResourceDecision) {
        switch decision {
        case .ok:
            // Load recovered after Tier-1: clear the latch and its alert so a later
            // episode can re-engage, then resume auto-suggestions if the valve was
            // the one that paused them — restoring auto-detection without a session
            // restart. If the user toggled AI themselves during the episode,
            // `tier1PausedAI` is already false, so we leave their choice alone.
            if tier1Engaged {
                dismissTier1Note()
                tier1Engaged = false
                // Restore full-rate translation alongside the AI resume. Safe
                // to send unconditionally — `setMode` is a no-op when the mode
                // is already `.partials`.
                if let queue = translationQueue {
                    Task { await queue.setMode(.partials) }
                }
                if tier1PausedAI && overlayState.isAIPaused {
                    valveTogglingAI = true
                    overlayState.isAIPaused = false
                    valveTogglingAI = false
                    overlayState.appendSystemNote(
                        "✅ System load back to normal — AI auto-suggestions resumed.",
                        category: .ai
                    )
                }
                tier1PausedAI = false
                if tier1MutedMic { micCalmSince = .now }
            }
            if tier1MutedMic, let calm = micCalmSince,
               calm.duration(to: .now) >= .seconds(Self.micResumeCalmSeconds) {
                resumeValveMutedMic(note: "✅ System load back to normal — mic transcription resumed.")
            }
        case .tier1Pause:
            engageTier1()
        case .tier2Stop:
            engageTier2()
        }
    }

    /// Tier-1 soft brake: pause AI auto-detection, cancel any in-flight AI
    /// completions, and surface an inline alert with a one-tap mic-shed button.
    /// Core transcription is deliberately untouched — only auxiliary AI work backs
    /// off. Explicit user AI actions (composer, Help AI, Summary, Action Items)
    /// keep working because they don't consult `isAIPaused`.
    private func engageTier1() {
        micCalmSince = nil
        guard !tier1Engaged else { return }
        tier1Engaged = true
        let reason = resourceGovernor.trigger?.label ?? "load"
        wpWarn("[Coordinator] Tier-1 safety valve engaged by \(reason) — \(resourceSampleSummary()); pausing AI auto-suggestions")
        // Pause auto-detect / auto-send. The trigger-events consumer checks this.
        // Only mark the pause as valve-owned (eligible for auto-resume on recovery)
        // when we actually flip it — if the user had already paused AI, that's their
        // choice and recovery must not silently resume it. `valveTogglingAI` brackets
        // the assignment so the paused observer reads it as valve-initiated.
        if !overlayState.isAIPaused {
            valveTogglingAI = true
            overlayState.isAIPaused = true
            valveTogglingAI = false
            tier1PausedAI = true
        }
        // Shed the second recognizer first: pause mic transcription (system audio
        // keeps transcribing). Skipped when the user already muted the mic.
        let shedMic = !overlayState.isMicrophoneMuted && settings.captureMicrophone
        if shedMic {
            valveTogglingMic = true
            overlayState.isMicrophoneMuted = true
            valveTogglingMic = false
            tier1MutedMic = true
            wpWarn("[Coordinator] Mic transcription paused to save resources (\(reason))")
        }
        // Cancel streaming AI replies to free their CPU immediately. Transcription
        // (a separate consumer task) keeps running.
        for task in inFlightCompletions.values { task.cancel() }
        inFlightCompletions.removeAll()
        // Degrade translation rather than killing it: someone relying on
        // captions to follow a meeting loses far more from them disappearing
        // than from them lagging. Finals-only cuts the call rate roughly 5-10x
        // and restores automatically when load recovers.
        if let queue = translationQueue {
            Task { await queue.setMode(.finalsOnly) }
        }
        tier1NoteID = overlayState.appendSystemNote(
            "⚠️ \(tier1Headline(reason)) — \(shedMic ? "Mic transcription paused to save resources (system audio still transcribes; it resumes once load stays low) and " : "")AI auto-suggestions paused to keep transcription smooth.\(translationQueue != nil ? " Live translation switched to completed lines only." : "") Manual prompts (composer, Help AI, Summary, Action items) still work. Resume auto-suggestions any time with the AI toggle.",
            category: .ai,
            actionLabel: shedMic ? nil : "Disable my mic for this session",
            actionKind: shedMic ? nil : .shedMicrophoneForSession
        )
    }

    /// Unmutes the mic if (and only if) the valve muted it and the user hasn't
    /// touched the toggle since.
    private func resumeValveMutedMic(note: String?) {
        micCalmSince = nil
        guard tier1MutedMic else { return }
        tier1MutedMic = false
        guard overlayState.isMicrophoneMuted else { return }
        valveTogglingMic = true
        overlayState.isMicrophoneMuted = false
        valveTogglingMic = false
        wpInfo("[Coordinator] Mic transcription resumed (load recovered or session ended)")
        if let note { overlayState.appendSystemNote(note, category: .ai) }
    }

    private func tier1Headline(_ trigger: String) -> String {
        resourceGovernor.trigger == .thermal ? "Your Mac is running hot" : "High \(trigger)"
    }

    private func tier2Cause(_ trigger: String) -> String {
        if resourceGovernor.trigger == .thermal {
            return overlayState.latestResourceSample?.thermalState == .critical
                ? "thermal state is critical"
                : "your Mac stayed too hot for too long"
        }
        return "\(trigger) stayed far too high"
    }

    private func resourceSampleSummary() -> String {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        guard let sample = overlayState.latestResourceSample else { return "no sample, cores=\(cores)" }
        return "cpu=\(Int(sample.cpuPercent.rounded()))% (100=1 core), memory=\(sample.memoryBytes / 1_000_000) MB, thermal=\(sample.thermalState.rawValue), cores=\(cores)"
    }

    private func dismissTier1Note() {
        if let id = tier1NoteID {
            overlayState.removeMessage(id: id)
            tier1NoteID = nil
        }
    }

    /// Tier-2 hard stop: sustained overload after Tier-1, or thermal pressure
    /// (`.serious`/`.critical`). Posts a clear alert, then routes through the normal
    /// `stopListening` teardown so capture, recognizers, and the monitor shut down
    /// exactly as a manual Stop would — dropping CPU to near-idle. The transcript and
    /// chat survive (stop preserves them), so the user can resume with ▶ when load
    /// eases. Latched so the repeated `.tier2Stop` decisions only trigger one stop.
    private func engageTier2() {
        guard !tier2Engaged else { return }
        tier2Engaged = true
        let reason = resourceGovernor.trigger?.label ?? "load"
        wpWarn("[Coordinator] Tier-2 safety valve engaged by \(reason) — \(resourceSampleSummary()); stopping listening")
        // Post the alert BEFORE teardown. `stopListening` preserves the transcript and
        // chat messages (it only zeroes counters and drops startup notes), so this note
        // remains visible after the stop to explain why listening ended.
        overlayState.appendSystemNote(
            "🛑 Listening stopped automatically: \(tier2Cause(reason)). Your transcript and session are saved; press ▶ to resume when load eases.",
            category: .ai
        )
        // stopListening is async; hop off this synchronous decision handler. It tears
        // down the monitor (cancelling the polling task) as part of normal teardown.
        Task { @MainActor [weak self] in
            await self?.stopListening()
        }
    }

    /// Mutes the microphone channel for the running session in response to the
    /// Tier-1 alert's button. Reuses the existing per-channel mute (frames are
    /// dropped before VAD/transcription, so the mic recognizer stops being fed)
    /// rather than persisting a setting — the choice is scoped to this session and
    /// reversible via the mic toggle.
    func shedMicrophoneForSession() {
        guard !overlayState.isMicrophoneMuted else { return }
        overlayState.isMicrophoneMuted = true
        overlayState.appendSystemNote(
            "ℹ️ Microphone muted for this session to reduce load. Re-enable it any time with the mic toggle.",
            category: .ai
        )
    }

    /// Surfaces visible warnings when the audio or transcription pipeline is silent. Two
    /// staged checks: 6 seconds for "is audio flowing at all", then 14 seconds to confirm
    /// transcripts started. The 14s gate fires only if audio is flowing — that's the case
    /// where SFSpeechRecognizer is the bottleneck and the user needs a concrete next step.
    private func startNoFramesWatchdog() {
        let generation = sessionGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.isRunning, self.sessionGeneration == generation else { return }
            let sysCount = self.overlayState.systemAudioFrameCount
            let micCount = self.overlayState.microphoneFrameCount
            let outName = MicrophoneCapture.defaultOutputDeviceInfo()?.name ?? "unknown"
            let method = self.processTapFrames != nil ? "Core Audio Process Tap" : "ScreenCaptureKit"
            if self.overlayState.audioFrameCount == 0 {
                let micHint = self.settings.captureMicrophone
                    ? "Microphone capture is on — speak audibly into the mic, or play system audio through your default output device (“\(outName)”)."
                    : "Microphone capture is off. Either enable Capture Microphone in Settings → Capture so your voice is transcribed, or play system audio through your default output device (“\(outName)”)."
                let message = "No audio frames after 6 seconds. \(method) is set up but isn't receiving any audio. \(micHint) If system audio is what's missing, also check that Whisper Pilot is on in System Settings → Privacy & Security → Screen & System Audio Recording. Virtual / aggregate / Bluetooth output devices sometimes bypass the macOS audio mixdown that we capture from."
                wpWarn(message)
                self.noFramesWarningID = self.overlayState.appendSystemNote("⚠️ \(message)", category: .transcript)
            } else if sysCount == 0 && micCount > 0 {
                // Mic is delivering, system is not. Classic ProcessTap / output-device
                // routing problem — the audio you're playing isn't going through the
                // mixdown we tap into. Tell the user exactly what's happening so they
                // don't waste time wondering whether it's a transcription bug.
                let message = "Microphone is delivering audio (\(micCount) frames) but no system audio frames have arrived via \(method). Your audio is likely playing through an output device (“\(outName)”) whose route bypasses the macOS audio mixdown — typical for Bluetooth headsets, virtual / aggregate devices, and some external DACs. Try switching your output to the built-in speakers temporarily, or play audio through a different app, to confirm."
                wpWarn(message)
                self.noFramesWarningID = self.overlayState.appendSystemNote("⚠️ \(message)", category: .transcript)
            } else if sysCount > 0 && micCount == 0 && self.settings.captureMicrophone {
                // The reverse: system audio works but mic doesn't, even though
                // capture mic is enabled. Most likely a permission or device
                // selection problem.
                let message = "System audio is being captured (\(sysCount) frames) but no microphone frames have arrived. Check System Settings → Privacy & Security → Microphone, and confirm the input device in Settings → Devices points at the mic you're using."
                wpWarn(message)
                self.noFramesWarningID = self.overlayState.appendSystemNote("⚠️ \(message)", category: .transcript)
            } else if self.overlayState.transcriptCount == 0 {
                let message = "Audio is flowing (sys=\(sysCount), mic=\(micCount) frames) but no transcripts yet. Speak audibly or play a clearly-spoken video."
                wpWarn(message)
                self.noTranscriptsWarningID = self.overlayState.appendSystemNote("⚠️ \(message)", category: .transcript)
            }
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 14_000_000_000)
            guard let self, self.isRunning, self.sessionGeneration == generation else { return }
            if self.overlayState.audioFrameCount > 0, self.overlayState.transcriptCount == 0 {
                let locale = self.settings.localeIdentifier
                let message = "Still no transcripts after 14 seconds (locale=\(locale)). Likely causes: (a) Speech Recognition not authorized — check System Settings → Privacy & Security → Speech Recognition; (b) wrong locale — open Settings → General → Locale and try \"en-US\"; (c) the audio is silent or non-speech. Open the 🐞 Diagnostics panel to see RMS values per buffer."
                wpWarn(message)
                self.noTranscriptsWarningID = self.overlayState.appendSystemNote("⚠️ \(message)", category: .transcript)
            }

            // Specific case: system audio frames are flowing but produce no
            // transcripts, while mic transcripts work fine — the classic
            // "ProcessTap reads an empty mixdown" scenario on Macs where the
            // output device (USB / Bluetooth / aggregate) bypasses the global
            // audio mixdown. The audio in the captured buffer is bit-for-bit
            // zero, so no amount of gain helps. Switching to ScreenCaptureKit
            // uses a different capture mechanism and reliably works in this
            // setup. When Screen Recording permission is already granted we
            // make the switch automatically (persisted, so future sessions
            // start on the working path); otherwise switching would fire the
            // macOS permission prompt, so we ask first via a one-click note.
            let sysFrames = self.overlayState.systemAudioFrameCount
            let sysTranscripts = self.overlayState.systemTranscriptCount
            let micTranscripts = self.overlayState.microphoneTranscriptCount
            let usingProcessTap = (self.processTapFrames != nil)
            let forceSCKAlreadyOn = self.settings.forceScreenCaptureKitForSystemAudio
            if usingProcessTap,
               !forceSCKAlreadyOn,
               sysFrames > 100,
               sysTranscripts == 0,
               micTranscripts > 0 {
                let message = "System audio frames are arriving (sys=\(sysFrames)) but contain silence — the macOS audio mixdown that Core Audio Process Tap reads from looks empty. This usually happens when the Mac's output device (USB headset, Bluetooth headphones, aggregate / virtual driver) routes audio in a way that bypasses the mixdown, or when system audio access was refused in System Settings → Privacy & Security → Screen & System Audio Recording. ScreenCaptureKit uses a different capture path that works around it."
                wpWarn(message)
                if self.permissions.snapshot.screenRecording == .granted {
                    self.settings.forceScreenCaptureKitForSystemAudio = true
                    self.overlayState.appendSystemNote(
                        "🔧 System audio wasn't reaching the transcriber via the default capture path — switched to ScreenCaptureKit automatically and restarting the session. This choice is remembered.",
                        category: .transcript
                    )
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        // If the user hit Stop in the gap since the watchdog
                        // fired, honor it — don't resurrect a stopped session.
                        guard self.isRunning, self.sessionGeneration == generation else { return }
                        await self.restartListening()
                    }
                } else {
                    self.overlayState.appendSystemNote(
                        "⚠️ \(message) Switching needs macOS Screen Recording permission (audio only — no video is recorded).",
                        category: .transcript,
                        actionLabel: "Switch capture path & retry",
                        actionKind: .enableForceSCKAndRestart
                    )
                }
            }
        }
    }

    /// Dismiss the audio-not-flowing warning, if any. Called when the first frame arrives.
    private func dismissNoFramesWarning() {
        if let id = noFramesWarningID {
            overlayState.removeMessage(id: id)
            noFramesWarningID = nil
        }
    }

    /// Dismiss the "transcription is running, add a Gemini key" note. Called when a
    /// key gets set (via Settings) or when a fresh session starts.
    private func dismissTranscriptionOnlyNote() {
        if let id = transcriptionOnlyNoteID {
            overlayState.removeMessage(id: id)
            transcriptionOnlyNoteID = nil
        }
    }

    /// Dismiss the slow / stuck startup notes once startup actually progresses
    /// (status leaves `.starting`). Called from the mixer-output consumer's
    /// first-frame branch and from any startup-failure path.
    private func dismissStartupNotes() {
        if let id = queuedPlayNoteID {
            overlayState.removeMessage(id: id)
            queuedPlayNoteID = nil
        }
        if let id = slowStartupNoteID {
            overlayState.removeMessage(id: id)
            slowStartupNoteID = nil
        }
        if let id = stuckStartupNoteID {
            overlayState.removeMessage(id: id)
            stuckStartupNoteID = nil
        }
    }

    /// Watchdog for the "first run on a fresh install" hang. The existing
    /// `startNoFramesWatchdog` only runs after `isRunning = true`, which means it
    /// never fires when `makeStartedTranscriber()` is the thing blocking — and
    /// that's exactly when first-launch model downloads on macOS 26 (SpeechAnalyzer)
    /// can take 30s–2min. Without this, the user just stares at a "Starting…"
    /// spinner with no clue what's happening.
    ///
    /// Fires only while `status == .starting`, so it auto-cancels itself once
    /// startup completes (or fails).
    private func startStartupWatchdog() {
        let generation = sessionGeneration
        // ~8s: gentle nudge — "this is taking a while, here's probably why".
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, self.sessionGeneration == generation else { return }
            guard self.overlayState.status == .starting else { return }
            let message = "Startup is taking longer than usual. On a fresh install macOS may be downloading on-device speech recognition models in the background — this can take 30 seconds to a few minutes. Hang tight."
            wpInfo(message)
            self.slowStartupNoteID = self.overlayState.appendSystemNote("ℹ️ \(message)", category: .general)
        }

        // ~30s: louder warning with actionable diagnostics. By this point either the
        // model download is genuinely slow (slow network) or something more serious
        // is blocking (permission prompt dismissed, recognizer unavailable for the
        // chosen locale, etc.).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, self.sessionGeneration == generation else { return }
            guard self.overlayState.status == .starting else { return }
            let locale = self.settings.localeIdentifier
            // Only suggest an alternate locale when the current one isn't already
            // en-US — telling the user "try en-US" while they're *on* en-US is
            // exactly the kind of useless hint that wastes their time during a
            // real bug hunt.
            let localeHint = locale.lowercased().hasPrefix("en-us")
                ? "the chosen locale (\(locale)) might not have a working on-device model on this Mac — try another locale (e.g. en-GB) in Settings → General → Locale"
                : "the chosen locale (\(locale)) might not be supported on this Mac — try \"en-US\" in Settings → General → Locale"
            let micHint = self.settings.captureMicrophone
                ? "no audio is reaching the recognizer — speak into your mic, or play system audio through your default output device"
                : "Capture Microphone is off and no system audio is playing — enable mic capture in Settings → Capture, or start playing audio"
            let message = "Still starting after 30 seconds. Possible causes: (a) \(micHint); (b) the on-device speech model is downloading on a slow connection — wait a bit longer; (c) Speech Recognition permission was denied — check System Settings → Privacy & Security → Speech Recognition; (d) \(localeHint). Click ⏹ to abort."
            wpWarn(message)
            self.stuckStartupNoteID = self.overlayState.appendSystemNote("⚠️ \(message)", category: .general)
        }
    }

    /// Dismiss the no-transcripts warning, if any. Called when the first transcript arrives.
    private func dismissNoTranscriptsWarning() {
        if let id = noTranscriptsWarningID {
            overlayState.removeMessage(id: id)
            noTranscriptsWarningID = nil
        }
    }

    /// Releases whatever audio capture an aborted `startListening` already
    /// started. Every early-return failure path after capture setup calls this;
    /// individual stops are idempotent for capture that never started.
    private func abortStartupCapture() async {
        if let stop = processTapStop {
            stop()
            processTapStop = nil
            processTapFrames = nil
        }
        await systemCapture.stop()
        await micCapture.stop()
    }

    /// Stops `router` right away (no more audio in, no more updates out) and
    /// tracks its engines' release for the next startup to wait on.
    private func releaseTranscriber(_ router: RoutedTranscriber) {
        let release = router.stopReleasingModel(timeout: RoutedTranscriber.releaseTimeout)
        let earlier = engineReleaseTask
        releasingTranscribers.append(router)
        engineReleaseTask = Task {
            let released = await release.value
            let earlierReleased = await earlier?.value ?? true
            return released && earlierReleased
        }
    }

    /// Waits for the engines of earlier sessions to free their models. Returns
    /// as soon as they have (immediately when nothing is pending). False if one
    /// may still be resident after the bounded wait; nothing new may load then.
    ///
    /// Relies on startup having awaited `languageSwitchTask` first: a switch
    /// interrupted by Stop can register an unreleased engine on its (already
    /// stopped) router *after* that router's own release task finished, so the
    /// routers are re-checked even when the task reported success.
    private func awaitPreviousEngineRelease() async -> Bool {
        let routers = releasingTranscribers
        let release = engineReleaseTask
        let failedStarts = unroutedEngineReleases
        if !failedStarts.isEmpty {
            guard await EngineRelease.wait(for: failedStarts, timeout: Self.engineReleaseRecheck) else { return false }
            unroutedEngineReleases.removeAll { failedStarts.contains($0) }
        }
        guard release != nil || !routers.isEmpty else { return true }
        var released = await release?.value ?? true
        if released {
            // Free when nothing is pending: one lock read per stopped router.
            for router in routers where router.hasUnreleasedEngines {
                if !(await router.waitForRetiredEngines(timeout: Self.engineReleaseRecheck)) {
                    released = false
                    break
                }
            }
        } else {
            // The bounded wait gave up (now or on an earlier ▶). The model may
            // have gone since: check each engine that didn't confirm again.
            released = true
            for router in routers {
                if !(await router.waitForRetiredEngines(timeout: Self.engineReleaseRecheck)) {
                    released = false
                    break
                }
            }
        }
        guard released else { return false }
        if let release, engineReleaseTask == release { engineReleaseTask = nil }
        releasingTranscribers.removeAll { router in routers.contains { $0 === router } }
        return true
    }

    private static let engineReleaseRecheck: Duration = .seconds(2)

    /// `endsSession` is false for automatic restarts, which are not the user finishing a session.
    func stopListening(endsSession: Bool = true) async {
        queuedPlay.clear()
        let hasActivePipeline = isRunning || isStartingUp || transcriber != nil || processTapStop != nil
        guard hasActivePipeline else {
            // Context can be edited before Play or after Stop. Quitting while idle
            // must still drain its debounce instead of dropping the last keystrokes.
            await flushPendingContextSave()
            await flushPendingTranscriptLines()
            return
        }
        stopsInFlight += 1
        defer { stopsInFlight -= 1 }
        sessionGeneration += 1
        // An in-flight language switch sees the router stopped below and releases
        // whatever it built; a queued one has no session left to apply to.
        requestedSpokenLocale = nil
        // A model download for a pending switch is no longer needed now.
        spokenLanguageModelDownload?.cancel()
        log.info("⏹ stopListening")
        // Nothing reads the transcriber's stream once the consumers are
        // cancelled, so take the line still being spoken first.
        let openUtterances = captureOpenUtterances()
        for task in consumerTasks { task.cancel() }
        consumerTasks.removeAll()
        for task in pendingBoundaryTasks.values { task.cancel() }
        pendingBoundaryTasks.removeAll()
        for task in inFlightCompletions.values { task.cancel() }
        inFlightCompletions.removeAll()
        // Stop the safety-valve monitor and clear its per-session state so an idle
        // app never polls and the next session starts with a clean governor.
        stopResourceMonitor()
        // Tear the translation session down before the transcript flush below,
        // so no late translation can land on a row that's already on disk.
        await stopTranslation()
        // Persist any in-flight context edit before tearing the session down so the
        // last few keystrokes of the user's notes don't disappear on stop.
        await flushPendingContextSave()
        await commitOpenUtterances(openUtterances)
        // Same idea for transcript.md: the deferred-write scheme only flushes a
        // pending utterance when the *next* segment arrives, so the very last
        // utterance of the session needs an explicit flush here or it would
        // never make it to disk.
        await flushPendingTranscriptLines()

        if let stop = processTapStop {
            stop()
            processTapStop = nil
            processTapFrames = nil
        } else {
            await systemCapture.stop()
        }
        await micCapture.stop()
        // Capture is stopped; the engine stops now and lets go of its model in
        // the background. The next ▶ waits for that (see `startListening`).
        if let router = transcriber { releaseTranscriber(router) }
        transcriber = nil
        // aiProvider stays alive across stop/start so the composer keeps working.

        isRunning = false
        listeningActivity.end()
        overlayState.status = .idle
        overlayState.audioFrameCount = 0
        overlayState.transcriptCount = 0
        overlayState.systemAudioFrameCount = 0
        overlayState.microphoneFrameCount = 0
        overlayState.systemTranscriptCount = 0
        overlayState.microphoneTranscriptCount = 0
        // Tear down any startup notes still floating from a stuck startup that the
        // user just bailed out of with Stop.
        dismissStartupNotes()
        if endsSession { scheduleSessionWrapUp() }
    }

    /// After a session ends: write a short recap, and a title if nobody named the session.
    /// Runs in the background and gives up quietly on any failure.
    private func scheduleSessionWrapUp() {
        guard let session = currentSession, let ai = aiProvider,
              wrapUpTasks[session.id] == nil else { return }
        wrapUpTasks[session.id] = Task { [weak self] in
            await self?.wrapUp(sessionID: session.id, ai: ai)
            self?.wrapUpTasks[session.id] = nil
        }
    }

    private func wrapUp(sessionID: SessionID, ai: AIProvider) async {
        let store = SessionStore.shared
        guard let meta = await store.metadata(for: sessionID) else { return }
        let bytes = await store.transcriptByteCount(sessionID)
        let includeOther = settings.includeSystemAudioInPrompt
        let saved = await store.loadSummary(sessionID)
        let summaryIsCurrent = saved?.transcriptBytes == bytes && (includeOther || saved?.excludesOther == true)
        guard meta.canAutoTitle || !summaryIsCurrent else { return }
        var transcript = await store.loadTranscriptMarkdown(sessionID)
        if !includeOther { transcript = SessionStore.strippingOtherSpeaker(transcript) }
        guard let result = await SessionTitler.generate(using: ai, transcriptMarkdown: transcript) else { return }
        if let summary = result.summary {
            await store.saveSummary(
                SessionSummary(summary: summary, transcriptBytes: bytes, generatedAt: Date(), excludesOther: !includeOther),
                for: sessionID
            )
        }
        if let title = result.title,
           let updated = await store.applyAutoTitle(title, to: sessionID),
           currentSession?.id == sessionID {
            currentSession?.displayName = updated.displayName
            currentSession?.titleSource = updated.titleSource
        }
    }

    /// The Sessions window changed this session's name or project. Keeps the live copy in
    /// step so the next prompt uses the right project.
    func sessionMetaDidChange(_ meta: SessionMeta) async {
        guard currentSession?.id == meta.id else { return }
        let projectChanged = currentSession?.projectID != meta.projectID
        currentSession?.displayName = meta.displayName
        currentSession?.titleSource = meta.titleSource
        currentSession?.projectID = meta.projectID
        if projectChanged {
            projectHistory = nil
            projectHistoryGeneration += 1
            await loadProjectHistory(for: meta)
        }
    }

    private func loadProjectHistory(for session: SessionMeta) async {
        projectHistoryGeneration += 1
        let generation = projectHistoryGeneration
        projectHistory = nil
        guard let projectID = session.projectID else { return }
        let includeOther = settings.includeSystemAudioInPrompt
        let entries = await SessionStore.shared.projectHistoryEntries(
            projectID: projectID,
            excluding: session.id,
            includeOther: includeOther
        )
        let block = ProjectHistory.block(entries: entries, budget: PromptBuilder.projectHistoryBudget)
        // The user may have switched sessions or projects while this loaded.
        guard generation == projectHistoryGeneration,
              currentSession?.id == session.id,
              currentSession?.projectID == projectID,
              let block else { return }
        projectHistory = ProjectHistoryCache(
            sessionID: session.id,
            projectID: projectID,
            includesOther: includeOther,
            block: block
        )
    }

    /// The cached history, only if it belongs to the open session and its current project
    /// and respects the "Other" speaker setting.
    private func currentProjectHistoryBlock() -> String? {
        guard let cache = projectHistory,
              cache.sessionID == currentSession?.id,
              cache.projectID == currentSession?.projectID,
              settings.includeSystemAudioInPrompt || !cache.includesOther else { return nil }
        return cache.block
    }

    func toggleListening() async {
        switch queuedPlay.press(
            isRunning: isRunning,
            isStartingUp: isStartingUp,
            isStartupLive: isStartupLive,
            isStopping: stopsInFlight > 0
        ) {
        case .ignore:
            return
        case .start:
            await startListening()
        case .stop:
            await stopListening()
        case .queueStart:
            wpInfo("[Coordinator] Play pressed while a cancelled startup finishes; starting when it returns")
            overlayState.status = .starting
            queuedPlayNoteID = overlayState.appendSystemNote("ℹ️ Finishing the previous start. Listening will begin right after.", category: .general)
        case .cancelQueuedStart:
            if overlayState.status == .starting { overlayState.status = .idle }
            dismissStartupNotes()
        }
    }

    /// Stop + start on behalf of an automatic recovery path (silent-tap watchdog,
    /// capture-path switch). Unlike a user-initiated stop/start, this preserves
    /// in-session state the user set — currently the mic mute toggle.
    func restartListening() async {
        // A valve-paused mic isn't the user's choice; don't carry it into the restart.
        pendingMicMuteRestore = overlayState.isMicrophoneMuted && !tier1MutedMic
        await stopListening(endsSession: false)
        await startListening()
    }

    func toggleAIPaused() {
        overlayState.isAIPaused.toggle()
    }

    /// Opens a session from the Sessions window. Opens run one at a time, and an open
    /// that a newer one has replaced stops at its next check instead of loading.
    func openSession(_ session: SessionMeta, resumed: Bool) async {
        let open = openGate.begin()
        let previous = openTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.openGate.isCurrent(open) else { return }
            // If a different session is already running, stop it first so we don't mix audio.
            if self.isRunning, self.currentSession?.id != session.id {
                await self.stopListening()
            }
            await self.useSession(session, resumed: resumed, open: open)
        }
        openTask = task
        await task.value
        if openGate.isCurrent(open) { openTask = nil }
    }

    /// Activate a session — either fresh or resumed. Always wipes the overlay's live
    /// transcript and chat first so switching sessions never leaks the previous session's
    /// content into the new one's UI. On resume we then rehydrate both lanes from the
    /// session's `transcript.md` / `chat.md` and hand the raw markdown to the AI context
    /// so the model sees prior history on its next prompt.
    private func useSession(_ session: SessionMeta, resumed: Bool, open: Int) async {
        // Re-selecting the current session shouldn't wipe its in-memory state — that
        // would discard the live transcript the user is actively building. Just keep
        // running with whatever is already loaded.
        guard openGate.needsOpen(session.id, current: currentSession?.id) else { return }

        // Flush any debounced session-context save BEFORE swapping `currentSession`.
        // Without this, a fast switch from A→B after typing in A would either lose
        // A's edit (if the debounce gets reset by the load-emission for B) or
        // worse, write A's content into B's file. The flush captures the *old*
        // session's ID from the pending save record itself.
        await flushPendingContextSave()
        // Same reason for the pending transcript line: flush it to the *old*
        // session's transcript.md before we change `currentSession`, otherwise
        // the in-flight utterance would land in the new session's file.
        await flushPendingTranscriptLines()
        guard openGate.isCurrent(open) else { return }
        // The just-persisted dedup memory belongs to the old session's file.
        transcriptPersistence.forgetPersistedLines()
        detectedBubbles.removeAll()
        supersededQuestions.removeAll()

        // A remembered Play belongs to the session it was pressed in. Left queued, the
        // meeting would be recorded into this one. No await may sit between this and the swap.
        if queuedPlay.take() {
            dismissStartupNotes()
            if overlayState.status == .starting { overlayState.status = .idle }
        }
        currentSession = session
        openGate.switched(to: session.id)
        // The panel still shows the old session's context until the load below finishes.
        // A file read that ends in that gap must be dropped, even when switching back to
        // the session it was attached to, or the old context would be saved over this one.
        overlayState.sessionContextOwner = nil
        translationPublishTask?.cancel()
        translationPublishTask = nil
        transcriptPublishThrottle.reset()
        overlayState.transcript = []
        overlayState.transcriptHistory = []
        if let id = feedbackMessageID { inFlightCompletions[id]?.cancel() }
        feedbackMessageID = nil
        overlayState.clearChat()
        // `clearChat()` wipes the messages array but our tracked note IDs are
        // separate state — nil them out so the next `startListening` doesn't see
        // a stale ID and skip its (now legitimately needed) re-append.
        transcriptionOnlyNoteID = nil
        noFramesWarningID = nil
        noTranscriptsWarningID = nil
        saveHealth = SaveHealth()
        saveFailureNoteID = nil
        slowStartupNoteID = nil
        stuckStartupNoteID = nil
        queuedPlayNoteID = nil
        // The Tier-1 alert lives in the chat that `clearChat()` just wiped; drop
        // the stale ID and latch so the valve can re-alert cleanly in the new session.
        tier1NoteID = nil
        tier1Engaged = false
        tier2Engaged = false
        tier1PausedAI = false
        // Unmute a valve-paused mic before forgetting we paused it.
        resumeValveMutedMic(note: nil)
        overlayState.transcriptCount = 0
        overlayState.audioFrameCount = 0
        overlayState.systemAudioFrameCount = 0
        overlayState.microphoneFrameCount = 0
        overlayState.systemTranscriptCount = 0
        overlayState.microphoneTranscriptCount = 0
        await transcriptBuffer.clear()
        await context.reset()

        // Hydrate the session-level context (user notes + attached files) from disk.
        // `isLoadingSessionContext` suppresses the debounced saver so the load itself
        // doesn't trigger a write back. Always set the published value, even when the
        // loaded context is empty, so the dropdown reflects the new session cleanly.
        let loadedContext = await SessionStore.shared.loadContext(session.id)
        guard openGate.isCurrent(open) else { return }
        isLoadingSessionContext = true
        overlayState.sessionContext = loadedContext
        isLoadingSessionContext = false
        overlayState.sessionContextOwner = session.id

        if resumed {
            let transcript = await SessionStore.shared.loadTranscriptMarkdown(session.id)
            let chat = await SessionStore.shared.loadChatMarkdown(session.id)
            let segments = await SessionStore.shared.loadTranscriptSegments(session.id)
            let messages = await SessionStore.shared.loadChatMessages(session.id)
            guard openGate.isCurrent(open) else { return }
            // Saved lines go to the history list: the live list is replaced by the
            // buffer on every update, which would wipe them as soon as anyone spoke.
            overlayState.transcriptHistory = TranscriptHistoryCap.capped(segments)
            overlayState.messages = messages
            // Strip persisted translation lines before the model sees this.
            // `seedFromMarkdown` assigns the raw blob straight into the prompt
            // with no parsing, so leaving them in would ship both languages of
            // the whole prior transcript on every resumed prompt — roughly
            // double the prior-transcript tokens, for zero information gain
            // (the models are already fluent in the target language).
            let transcriptForAI = SessionStore.strippingTranslations(transcript)
            let chatForAI = SessionStore.strippingChatMetadata(chat)
            await context.seedFromMarkdown(transcript: transcriptForAI, chat: chatForAI)
        }

        guard openGate.isCurrent(open) else { return }
        await loadProjectHistory(for: session)
        guard openGate.isCurrent(open) else { return }

        // Apply the session's stored model selection. On resume we honor the
        // value saved when the session was last used; on a brand-new session
        // we lock the current global default in so the session is reproducible
        // across resumes even if the user changes the default later.
        if let storedID = session.selectedModel,
           AIModelRegistry.model(for: storedID) != nil {
            if settings.activeModel != storedID {
                settings.activeModel = storedID
            }
        } else {
            // Persist the current global default onto the session so future
            // resumes are stable. Doing this in `useSession` keeps the write
            // co-located with all other session-hydration side effects.
            await SessionStore.shared.setSelectedModel(settings.activeModel, for: session.id)
            currentSession?.selectedModel = settings.activeModel
        }
        openGate.finished()
    }

    /// Called by the overlay's in-session model picker. Updates the global
    /// active model (so the next provider rebuild uses it) and persists the
    /// choice onto the current session so resuming later brings it back.
    /// No-op when the model id isn't in the registry — defends against a
    /// stale stored id surviving a future model-name change.
    func selectModel(_ modelID: String) {
        guard let model = AIModelRegistry.model(for: modelID) else { return }
        let previous = settings.activeModel
        let changed = previous != modelID
        if changed {
            settings.activeModel = modelID
        }
        if let id = currentSession?.id {
            Task { await SessionStore.shared.setSelectedModel(modelID, for: id) }
            currentSession?.selectedModel = modelID
        }
        // Brief confirmation so the user knows the click took effect — the
        // chip color flip alone is easy to miss when the menu closes. Only
        // post on actual change; re-picking the same model is a no-op and
        // shouldn't clutter the AI lane.
        guard changed else { return }
        let previousName = AIModelRegistry.model(for: previous)?.displayName ?? previous
        let nextName = model.displayName
        overlayState.appendSystemNote(
            "🔀 Switched AI model: \(previousName) → \(nextName).",
            category: .ai
        )
    }

    /// User typed something in the composer. Always honored even when AI is paused.
    /// When `withScreenshot` is true, we capture the current display via ScreenCaptureKit
    /// and ship it as a multimodal `inline_data` part so the model can reason about what
    /// the user is looking at.
    func sendUserPrompt(_ raw: String, withScreenshot: Bool = false) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let ai = aiProvider else {
            overlayState.appendSystemNote(self.aiUnavailableNote, category: .ai)
            return
        }
        let displayedText = withScreenshot ? "\(text) 📸" : text
        overlayState.appendUserMessage(displayedText)
        let history = chatHistorySnapshot(excludingLast: true)
        let sessionID = currentSession?.id

        Task { [weak self] in
            guard let self else { return }
            await self.persistChatTurn(
                role: "You",
                text: text + (withScreenshot ? "\n_(screenshot attached)_" : ""),
                origin: .userPrompt,
                to: sessionID
            )
            await self.absorbPendingTranscripts()
            let snapshot = await self.context.snapshotWithPrior()
            var prompt = PromptBuilder.buildUserQuery(
                context: self.filteredSnapshot(snapshot),
                history: self.filteredHistory(history),
                query: text,
                style: self.settings.responseStyle,
                withScreenshot: withScreenshot
            )

            if withScreenshot {
                switch await self.captureScreenJPEG() {
                case .image(let imageData):
                    prompt.imageJPEGBase64 = imageData.base64EncodedString()
                    wpInfo("Screenshot captured (\(imageData.count) bytes)")
                case .needsSetup:
                    // The setup note is already in the chat; the question still goes out without the screen.
                    wpWarn("Screenshot skipped: Screen Recording not requested yet; sending text-only")
                case .failed:
                    self.overlayState.appendSystemNote("⚠️ Couldn't capture screen — sending without it. Make sure Screen Recording permission is granted.", category: .ai)
                    wpWarn("Screenshot capture failed; falling back to text-only")
                }
            }
            await self.runCompletion(prompt: prompt, ai: ai, origin: .userPrompt, sessionID: sessionID)
        }
    }

    /// "Help AI" button: the user thinks Other asked something that wasn't answered.
    /// A silent AI check reads the latest turn first. If every question there is
    /// already answered (or being answered) by the auto-detector, the click does
    /// nothing and nothing shows on screen. Otherwise the AI answers it. Honored even
    /// when AI is paused — it's an explicit manual invocation, like the composer.
    func requestHelpAI() {
        guard let ai = aiProvider else {
            overlayState.appendSystemNote(self.aiUnavailableNote, category: .ai)
            return
        }
        wpInfo("[Coordinator] Help AI requested")
        let history = chatHistorySnapshot(excludingLast: false)
        let handled = handledForHelpAI()
        let sessionID = currentSession?.id
        Task { [weak self] in
            guard let self else { return }
            await self.absorbPendingTranscripts()
            let snapshot = self.filteredSnapshot(await self.context.snapshotWithPrior())
            let filteredHistory = self.filteredHistory(history)
            do {
                let check = PromptBuilder.buildHelpAICheck(context: snapshot, history: filteredHistory, handled: handled)
                guard PromptBuilder.parseHelpAICheck(try await ai.quickCheck(check)) else {
                    wpInfo("[Coordinator] Help AI ignored — latest question already handled")
                    return
                }
            } catch {
                // Missing a real question is worse than one extra answer.
                wpWarn("Help AI check failed, answering anyway: \(error.localizedDescription)")
            }
            self.overlayState.status = .thinking
            let prompt = PromptBuilder.buildHelpAI(
                context: snapshot,
                history: filteredHistory,
                handled: handled,
                style: self.settings.responseStyle
            )
            await self.runCompletion(prompt: prompt, ai: ai, origin: .helpAI, sessionID: sessionID)
        }
    }

    /// The last few auto-detected questions and the replies shown for them or for
    /// earlier Help AI clicks. A question still streaming counts as handled too,
    /// because its question bubble is added before the answer starts.
    private func handledForHelpAI() -> [String] {
        overlayState.messages.suffix(12).compactMap { msg -> String? in
            guard msg.origin == .detectedQuestion || msg.origin == .helpAI, !msg.text.isEmpty else { return nil }
            switch msg.role {
            case .user where msg.origin == .detectedQuestion: return "Question: \(msg.text)"
            case .assistant: return "Reply: \(String(msg.text.prefix(200)))"
            default: return nil
            }
        }
    }

    /// "Summary" button — recap the meeting from the live transcript + AI chat.
    /// Same plumbing as Help AI: flush pending transcripts so the snapshot is
    /// current, then call the model with the dedicated summary prompt.
    func requestSummary() {
        guard let ai = aiProvider else {
            overlayState.appendSystemNote(self.aiUnavailableNote, category: .ai)
            return
        }
        overlayState.appendAutoTriggerPreamble(
            origin: .summary,
            text: "Summarizing the meeting so far…"
        )
        overlayState.status = .thinking
        wpInfo("[Coordinator] Summary requested")
        let history = chatHistorySnapshot(excludingLast: false)
        let sessionID = currentSession?.id
        Task { [weak self] in
            guard let self else { return }
            await self.persistChatTurn(
                role: "You",
                text: "Summarizing the meeting so far…",
                origin: .summary,
                to: sessionID
            )
            await self.absorbPendingTranscripts()
            let snapshot = await self.context.snapshotWithPrior()
            let prompt = PromptBuilder.buildSummary(
                context: self.filteredSnapshot(snapshot),
                history: self.filteredHistory(history)
            )
            await self.runCompletion(prompt: prompt, ai: ai, origin: .summary, sessionID: sessionID)
        }
    }

    /// "Action items" button — pull explicit commitments / asks out of the
    /// transcript. The prompt instructs the model to say "no action items
    /// found" verbatim if nothing qualifies, so the user always gets a
    /// definitive answer instead of a hedged "maybe…" reply.
    func requestActionItems() {
        guard let ai = aiProvider else {
            overlayState.appendSystemNote(self.aiUnavailableNote, category: .ai)
            return
        }
        overlayState.appendAutoTriggerPreamble(
            origin: .actionItems,
            text: "Extracting action items from the transcript…"
        )
        overlayState.status = .thinking
        wpInfo("[Coordinator] Action items requested")
        let history = chatHistorySnapshot(excludingLast: false)
        let sessionID = currentSession?.id
        Task { [weak self] in
            guard let self else { return }
            await self.persistChatTurn(
                role: "You",
                text: "Extracting action items from the transcript…",
                origin: .actionItems,
                to: sessionID
            )
            await self.absorbPendingTranscripts()
            let snapshot = await self.context.snapshotWithPrior()
            let prompt = PromptBuilder.buildActionItems(
                context: self.filteredSnapshot(snapshot),
                history: self.filteredHistory(history)
            )
            await self.runCompletion(prompt: prompt, ai: ai, origin: .actionItems, sessionID: sessionID)
        }
    }

    /// Feedback on the user's own lines for a finished session. Shows the saved feedback
    /// when there is one; `regenerate` asks the model again and replaces it.
    func requestPerformanceFeedback(regenerate: Bool) {
        guard !isRunning, !isStartingUp, let session = currentSession else { return }
        guard !feedbackRequestActive else { return }
        feedbackRequestActive = true
        let sessionID = session.id
        Task { [weak self] in
            guard let self else { return }
            defer { self.feedbackRequestActive = false }
            let store = SessionStore.shared
            let includeOther = self.settings.includeSystemAudioInPrompt
            let bytes = await store.transcriptByteCount(sessionID)
            // Feedback written for an older transcript, or for different audio, is stale.
            if !regenerate, let saved = await store.loadFeedback(sessionID),
               saved.transcriptBytes == bytes, saved.excludesOther.map({ $0 == !includeOther }) ?? true,
               self.currentSession?.id == sessionID {
                let id = self.overlayState.beginAssistantStream(origin: .performanceFeedback)
                self.overlayState.replaceText(of: id, with: saved.text)
                self.overlayState.finishAssistant(id: id)
                return
            }
            guard let ai = self.aiProvider else {
                self.overlayState.appendSystemNote(self.aiUnavailableNote, category: .ai)
                return
            }
            var transcript = await store.loadTranscriptMarkdown(sessionID)
            if !includeOther { transcript = SessionStore.strippingOtherSpeaker(transcript) }
            guard self.currentSession?.id == sessionID, !self.isRunning else { return }
            guard let prompt = PerformanceFeedback.prompt(transcriptMarkdown: transcript) else {
                self.overlayState.appendSystemNote("ℹ️ There is nothing from you in this session to give feedback on.", category: .ai)
                return
            }
            wpInfo("[Coordinator] Performance feedback requested")
            self.overlayState.status = .thinking
            var messageID: UUID?
            var finishedCleanly = false
            await self.runCompletion(
                prompt: prompt, ai: ai, origin: .performanceFeedback, sessionID: sessionID,
                onStart: { id in
                    messageID = id
                    self.feedbackMessageID = id
                },
                onFinish: { finishedCleanly = true }
            )
            // The bubble is gone when another session opened meanwhile, so nothing is saved then.
            // A cut-off or failed reply is not saved either.
            guard finishedCleanly, let messageID,
                  let text = self.overlayState.messages.first(where: { $0.id == messageID })?.text,
                  PerformanceFeedback.isSavable(text) else { return }
            await store.saveFeedback(
                SessionFeedback(text: text, generatedAt: Date(), transcriptBytes: bytes, excludesOther: !includeOther),
                for: sessionID
            )
        }
    }

    /// "Answer what's on screen" global shortcut (⌘⇧A by default). Captures the
    /// current display, attaches it to a dedicated prompt, and asks the AI to
    /// answer whatever question is visible — multiple-choice or free text — or to
    /// say there's no question and offer to help. Honored even when AI is paused
    /// and even when no listening session is running: it's an explicit, manual
    /// invocation that's independent of the audio pipeline. Requires Screen
    /// Recording permission (same as the composer's "See my screen").
    func answerScreen() {
        guard let ai = aiProvider else {
            overlayState.appendSystemNote(self.aiUnavailableNote, category: .ai)
            return
        }
        overlayState.appendAutoTriggerPreamble(
            origin: .answerScreen,
            text: "Reading your screen…"
        )
        overlayState.status = .thinking
        wpInfo("[Coordinator] Answer-screen requested")
        let history = chatHistorySnapshot(excludingLast: false)
        let sessionID = currentSession?.id
        Task { [weak self] in
            guard let self else { return }
            await self.persistChatTurn(
                role: "You",
                text: "Reading your screen…",
                origin: .answerScreen,
                to: sessionID
            )
            await self.absorbPendingTranscripts()
            let snapshot = await self.context.snapshotWithPrior()
            var prompt = PromptBuilder.buildAnswerScreen(
                context: self.filteredSnapshot(snapshot),
                history: self.filteredHistory(history),
                style: self.settings.responseStyle
            )
            let capture = await self.captureScreenJPEG()
            guard case .image(let imageData) = capture else {
                if case .failed = capture {
                    self.overlayState.appendSystemNote("⚠️ Couldn't capture your screen. Grant Screen Recording permission in System Settings → Privacy & Security → Screen Recording, then try again.", category: .ai)
                }
                // Nothing to answer without the screen — drop back out of the
                // thinking state so the pill doesn't hang.
                if self.overlayState.status == .thinking {
                    self.overlayState.status = .afterAIReply(isRunning: self.isRunning, isStartupWanted: self.isStartupWanted)
                }
                return
            }
            prompt.imageJPEGBase64 = imageData.base64EncodedString()
            wpInfo("Answer-screen screenshot captured (\(imageData.count) bytes)")
            await self.runCompletion(prompt: prompt, ai: ai, origin: .answerScreen, sessionID: sessionID)
        }
    }

    /// Resolves which `CGDirectDisplayID` screen capture should target. A non-zero
    /// `screenCaptureDisplayID` pins capture to that specific monitor regardless of
    /// where the user is looking; `0` means "follow the monitor the pointer is on".
    private func resolvedCaptureDisplayID() -> CGDirectDisplayID {
        let configured = settings.screenCaptureDisplayID
        if configured != 0 { return configured }
        return ScreenEnumerator.currentPointerDisplayID()
    }

    /// Captures the configured display via ScreenCaptureKit, downsamples to ≤1280 px wide so
    /// we don't ship 4K frames to the model, and JPEG-encodes at quality 0.7. Returns nil
    /// if Screen Recording permission isn't granted or no display is shareable.
    private func captureScreenJPEG(maxWidth: Int = 1280, quality: CGFloat = 0.7) async -> ScreenCaptureOutcome {
        // Screen Recording is requested in onboarding. If it never was, capturing
        // here would raise a surprise system dialog, so send the user to Setup.
        await permissions.refresh()
        if permissions.snapshot.screenRecording != .granted, !permissions.hasAskedForScreenRecording {
            overlayState.appendSystemNote("⚠️ Reading your screen needs Screen Recording, which hasn't been allowed yet. Open Setup to allow it (no video is saved).", category: .ai)
            requestSetup?()
            return .needsSetup
        }
        do {
            let content = try await SCShareableContent.current
            guard !content.displays.isEmpty else { return .failed }
            // On a multi-monitor setup, pick the display the user configured (a
            // specific monitor) or, when set to follow, the one the pointer is on.
            // If the configured monitor was disconnected, fall back to the first
            // available display so capture still produces *something*.
            let targetID = resolvedCaptureDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == targetID })
                ?? content.displays.first else { return .failed }
            if settings.screenCaptureDisplayID != 0, display.displayID != settings.screenCaptureDisplayID {
                wpWarn("Screen capture: configured monitor (id=\(settings.screenCaptureDisplayID)) not connected — using display id=\(display.displayID) instead")
            }
            // Exclude Whisper Pilot's own windows (chiefly the floating overlay) from
            // the capture. Otherwise the overlay — which we bring to front to show the
            // answer when the ⌘⇧A shortcut fires — would occlude the very question the
            // user wants read, and the composer's "See my screen" would ship a picture
            // of our own UI sitting on top of the user's content.
            let ownBundleID = Bundle.main.bundleIdentifier
            let excluded = content.applications.filter { $0.bundleIdentifier == ownBundleID }
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.width = display.width
            config.height = display.height
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let resized = downsample(cgImage, maxWidth: maxWidth) ?? cgImage
            return jpegData(from: resized, quality: quality).map(ScreenCaptureOutcome.image) ?? .failed
        } catch {
            log.error("Screenshot capture failed: \(String(describing: error), privacy: .public)")
            return .failed
        }
    }

    private func downsample(_ image: CGImage, maxWidth: Int) -> CGImage? {
        let width = image.width
        guard width > maxWidth else { return image }
        let scale = CGFloat(maxWidth) / CGFloat(width)
        let newWidth = maxWidth
        let newHeight = Int((CGFloat(image.height) * scale).rounded())
        guard let space = image.colorSpace,
              let context = CGContext(
                data: nil,
                width: newWidth,
                height: newHeight,
                bitsPerComponent: image.bitsPerComponent,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: image.bitmapInfo.rawValue
              ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return context.makeImage()
    }

    private func jpegData(from cgImage: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func persistChatTurn(
        role: String,
        text: String,
        origin: ChatMessage.Origin,
        to sessionID: SessionID?
    ) async {
        guard let sessionID else { return }
        let result = await SessionStore.shared.appendChatTurn(
            role: role,
            text: text,
            origin: origin,
            at: Date(),
            to: sessionID
        )
        recordSaveResult(result)
    }

    /// Saves what the user saw of an assistant reply, including a cut-off one.
    private func persistAssistantReply(
        messageId: UUID,
        incomplete: Bool,
        origin: ChatMessage.Origin,
        sessionID: SessionID?
    ) async {
        guard let text = overlayState.messages.first(where: { $0.id == messageId })?.text,
              let toSave = AssistantTurnText.persisted(text, incomplete: incomplete) else { return }
        await persistChatTurn(role: "Assistant", text: toSave, origin: origin, to: sessionID)
    }

    /// Shows one persistent banner when writes to the session folder start
    /// failing, and replaces it with a short note once they work again.
    private func recordSaveResult(_ result: Result<Void, Error>) {
        switch saveHealth.record(result) {
        case .none:
            break
        case .started(let reason):
            wpError("Session save failing: \(reason)")
            saveFailureNoteID = overlayState.appendSystemNote(SaveHealth.bannerText(reason: reason), category: .general)
        case .recovered:
            wpInfo("Session save recovered")
            if let id = saveFailureNoteID { overlayState.removeMessage(id: id) }
            saveFailureNoteID = nil
            overlayState.appendSystemNote(SaveHealth.recoveredText, category: .general)
        }
    }

    /// Snapshots the recent assistant↔user chat as `[ChatTurn]` for prompt context. Drops
    /// system notes (those are user-facing UI affordances, not part of the conversation).
    private func chatHistorySnapshot(excludingLast: Bool) -> [ChatTurn] {
        var msgs = overlayState.messages
        if excludingLast, !msgs.isEmpty {
            msgs.removeLast()
        }
        return msgs.compactMap { msg -> ChatTurn? in
            switch msg.role {
            case .user: return ChatTurn(role: .user, text: msg.text)
            case .assistant where !msg.text.isEmpty: return ChatTurn(role: .assistant, text: msg.text)
            default: return nil
            }
        }
    }

    // MARK: - Transcriber selection

    /// Constructs and starts a transcription provider, best engine first:
    ///
    /// 1. **Parakeet Unified 0.6B** (FluidAudio, CoreML on the Neural Engine) for
    ///    English locales — 1.79% WER on LibriSpeech test-clean with punctuation,
    ///    the same accuracy class as Meet/Teams server captions. Falls through if
    ///    the one-time ~600 MB model download or the CoreML load fails.
    /// 2. **`SpeechAnalyzer`** (macOS 26+) — Apple's long-form engine; supports
    ///    every locale Apple ships a model for.
    /// 3. **`SFSpeechRecognizer`** legacy path on older systems.
    ///
    /// Throws only when every applicable path fails.
    ///
    /// Takes the locale and channels explicitly (rather than reading Settings) so a
    /// live language switch builds its engine for the requested language with the
    /// same channels the running session was started with.
    private func makeStartedTranscriber(
        localeIdentifier: String,
        channels: Set<AudioChannel>
    ) async throws -> TranscriptionProvider {
        let locale = Locale(identifier: localeIdentifier)

        // Set when Parakeet fails; the note is posted only once an Apple engine
        // actually starts, so we never claim a fallback that didn't happen.
        var parakeetFailure: Error?
        func announceFallbackIfNeeded() {
            guard let parakeetFailure else { return }
            overlayState.appendSystemNote(EngineFallbackNote.text(for: parakeetFailure), category: .general)
        }

        // Parakeet is English-only; other locales go straight to the Apple engines.
        if Self.usesParakeet(localeIdentifier: localeIdentifier) {
            let parakeet = ParakeetTranscriber(statusNote: { [weak self] note in
                Task { @MainActor [weak self] in
                    self?.overlayState.appendSystemNote(note, category: .general)
                }
            })
            do {
                try await parakeet.start(enabledChannels: channels)
                wpInfo("[Coordinator] using Parakeet Unified (FluidAudio) transcriber (channels=\(channels))")
                return parakeet
            } catch {
                wpWarn("[Coordinator] Parakeet start failed (\(error.localizedDescription)); falling back to Apple speech engines")
                parakeetFailure = error
                // A partly loaded model must be gone before a fallback loads.
                guard await parakeet.stopAndWaitForRelease(timeout: RoutedTranscriber.releaseTimeout) else {
                    throw EngineNotReleasedError(releaseCompletion: parakeet.releaseCompletion)
                }
            }
        } else {
            wpInfo("[Coordinator] locale \(localeIdentifier) is not English — using Apple speech engines")
        }

        if #available(macOS 26.0, *) {
            let modern = SpeechAnalyzerTranscriber(locale: locale)
            do {
                try await modern.start(enabledChannels: channels)
                wpInfo("[Coordinator] using SpeechAnalyzer (macOS 26+) transcriber (channels=\(channels))")
                announceFallbackIfNeeded()
                return modern
            } catch {
                wpWarn("[Coordinator] SpeechAnalyzer start failed (\(error.localizedDescription)); falling back to SFSpeechRecognizer")
                guard await modern.stopAndWaitForRelease(timeout: RoutedTranscriber.releaseTimeout) else {
                    throw EngineNotReleasedError(releaseCompletion: modern.releaseCompletion)
                }
            }
        }
        let legacy = AppleSpeechTranscriber(locale: locale)
        try await legacy.start(enabledChannels: channels)
        wpInfo("[Coordinator] using SFSpeechRecognizer transcriber (channels=\(channels))")
        announceFallbackIfNeeded()
        return legacy
    }

    /// Tell the transcriber only about channels we'll actually feed. Without
    /// the mic flag, an unused mic pipe still spins up its own recognizer task
    /// that fires "No speech detected" after a silent timeout — pure noise in
    /// the user's log and a misleading signal during debugging.
    private func transcriptionChannels() -> Set<AudioChannel> {
        var channels: Set<AudioChannel> = [.system]
        if settings.captureMicrophone { channels.insert(.microphone) }
        return channels
    }

    // MARK: - Self-test

    /// Generates speech with `AVSpeechSynthesizer`, feeds the resulting audio buffers
    /// directly into a fresh `AppleSpeechTranscriber`, and reports whether transcripts come
    /// back. This exercises the recognition pipeline in isolation from audio capture, so
    /// it answers the question: "is the recognizer broken, or is audio capture broken?"
    /// User-runnable from the Diagnostics panel.
    func runRecognitionSelfTest() async {
        let phrase = "Hello world. This is the Whisper Pilot self test."
        overlayState.appendSystemNote("🧪 Running recognition self-test…", category: .transcript)
        wpInfo("Self-test starting: synthesizing \"\(phrase)\"")

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        wpInfo("Self-test: auth status = \(authStatus.rawValue) (\(authStatus))")
        switch authStatus {
        case .authorized: break
        case .notDetermined:
            let granted: Bool = await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
            }
            if !granted {
                overlayState.appendSystemNote("❌ Self-test failed: Speech Recognition permission was not granted.", category: .transcript)
                return
            }
        case .denied, .restricted:
            overlayState.appendSystemNote("❌ Self-test failed: Speech Recognition is denied or restricted. Enable it in System Settings → Privacy & Security → Speech Recognition.", category: .transcript)
            return
        @unknown default:
            overlayState.appendSystemNote("❌ Self-test failed: unknown authorization state.", category: .transcript)
            return
        }

        // Inspect what the recognizer actually offers for the chosen locale.
        if let probe = SFSpeechRecognizer(locale: settings.locale) {
            wpInfo("Self-test: recognizer for \(settings.localeIdentifier) — isAvailable=\(probe.isAvailable), supportsOnDeviceRecognition=\(probe.supportsOnDeviceRecognition)")
        } else {
            wpError("Self-test: SFSpeechRecognizer init returned nil for \(settings.localeIdentifier)")
        }

        let testTranscriber = AppleSpeechTranscriber(locale: settings.locale, autoRestart: false)
        do {
            // Self-test only synthesizes mic-channel audio, so don't bother
            // spinning up the system-channel recognizer pipe.
            try await testTranscriber.start(enabledChannels: [.microphone])
        } catch {
            overlayState.appendSystemNote("❌ Self-test failed: couldn't start recognizer (\(error.localizedDescription)).", category: .transcript)
            return
        }

        // Stream collector
        actor Collector {
            var text = ""
            func set(_ t: String) { text = t }
            func snapshot() -> String { text }
        }
        let collector = Collector()
        let collectorTask = Task {
            for await update in testTranscriber.transcripts {
                await collector.set(update.text)
                if update.isFinal { return }
            }
        }

        // Snapshot the log buffer offset so we can find new errors that show up during this test.
        let preTestLogCount = LogBuffer.shared.entries.count

        // Synthesize and feed
        let synth = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: phrase)
        utterance.rate = 0.45
        utterance.voice = AVSpeechSynthesisVoice(language: settings.localeIdentifier)
            ?? AVSpeechSynthesisVoice(language: "en-US")

        let canonical = CanonicalAudioFormat.make()
        var buffersFed = 0
        var rmsAccum: Double = 0
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var done = false
            var converter: AVAudioConverter?
            var sourceFormat: AVAudioFormat?
            synth.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if !done { done = true; cont.resume() }
                    return
                }
                if sourceFormat?.isEqual(pcm.format) != true {
                    sourceFormat = pcm.format
                    converter = AVAudioConverter(from: pcm.format, to: canonical)
                }
                guard let converter else { return }
                let outputCapacity = AVAudioFrameCount(Double(pcm.frameLength) * canonical.sampleRate / pcm.format.sampleRate) + 1024
                guard let out = AVAudioPCMBuffer(pcmFormat: canonical, frameCapacity: outputCapacity) else { return }
                // Reset before each chunk — without this the converter latches into a
                // terminal "stream ended" state after the first endOfStream and yields
                // 0 frames forever after. Same fix as `MicrophoneCapture.handle`.
                converter.reset()
                var error: NSError?
                var consumed = false
                converter.convert(to: out, error: &error) { _, status in
                    if consumed { status.pointee = .endOfStream; return nil }
                    consumed = true
                    status.pointee = .haveData
                    return pcm
                }
                if error == nil, out.frameLength > 0 {
                    testTranscriber.feed(out, channel: .system)
                    buffersFed += 1
                    rmsAccum += Double(Self.computeRMS(out))
                }
            }
        }
        let avgRMS = buffersFed > 0 ? rmsAccum / Double(buffersFed) : 0
        wpInfo("Self-test: fed \(buffersFed) buffers, avg RMS = \(String(format: "%.5f", avgRMS))")

        // Wait for the recognizer to flush.
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        collectorTask.cancel()
        testTranscriber.stop()

        let result = await collector.snapshot()
        wpInfo("Self-test result: \"\(result)\"")

        if !result.isEmpty {
            overlayState.appendSystemNote("✅ Self-test passed: recognizer produced \"\(result)\". The recognition pipeline works. If live transcription still fails, the bug is in audio capture / routing — your default output device isn't exposing audio to the macOS mixdown that we capture from.", category: .transcript)
            return
        }

        // Pull recognition errors that were logged during this run.
        let newEntries = Array(LogBuffer.shared.entries.dropFirst(preTestLogCount))
        let recognitionErrors = newEntries
            .filter { $0.level == .error && $0.message.contains("recognition error") }
            .map { $0.message }
        let errorTail = recognitionErrors.isEmpty ? "no recognizer errors logged" : "last error: \(recognitionErrors.last ?? "")"

        overlayState.appendSystemNote("""
        ❌ Self-test failed: recognizer received \(buffersFed) synthesized buffers (avg RMS=\(String(format: "%.4f", avgRMS))) but produced no transcripts. \
        \(errorTail). \
        Common causes: Speech Recognition denied (System Settings → Privacy & Security → Speech Recognition), wrong locale (try en-US), or the locale's on-device model isn't installed.
        """, category: .transcript)
    }

    /// Mic Test — bypasses our pipeline entirely. Spins up an AVAudioEngine, taps the
    /// input, records 3 seconds, and reports the RMS. If RMS≈0 here, the microphone is
    /// genuinely delivering silent buffers (TCC denial / wrong device / muted input);
    /// if RMS is healthy, our pipeline is at fault.
    func runMicTest() async {
        overlayState.appendSystemNote("🎤 Mic test running for 3 seconds — speak now.", category: .transcript)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            let granted: Bool = await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { cont.resume(returning: $0) }
            }
            if !granted {
                overlayState.appendSystemNote("❌ Mic test failed: microphone permission was not granted.", category: .transcript)
                return
            }
        case .denied, .restricted:
            overlayState.appendSystemNote("❌ Mic test failed: microphone permission is denied. Enable Whisper Pilot under System Settings → Privacy & Security → Microphone.", category: .transcript)
            return
        @unknown default: return
        }

        if let info = MicrophoneCapture.defaultInputDeviceInfo() {
            wpInfo("Mic test: input device = \(info.name ?? "unknown") (id=\(info.id))")
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        wpInfo("Mic test: format \(format.sampleRate) Hz, \(format.channelCount) ch")

        let lock = NSLock()
        var sumSq: Double = 0
        var sampleCount: Int = 0
        var peakRMS: Float = 0

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channelData = buffer.floatChannelData else { return }
            let channels = Int(buffer.format.channelCount)
            let frames = Int(buffer.frameLength)
            var localSum: Double = 0
            var localCount = 0
            for c in 0..<channels {
                let ptr = channelData[c]
                for i in 0..<frames {
                    let s = Double(ptr[i])
                    localSum += s * s
                    localCount += 1
                }
            }
            guard localCount > 0 else { return }
            let chunkRMS = Float((localSum / Double(localCount)).squareRoot())
            lock.lock()
            sumSq += localSum
            sampleCount += localCount
            if chunkRMS > peakRMS { peakRMS = chunkRMS }
            lock.unlock()
        }

        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            overlayState.appendSystemNote("❌ Mic test failed: engine.start threw \(error.localizedDescription)", category: .transcript)
            return
        }

        try? await Task.sleep(nanoseconds: 3_000_000_000)
        input.removeTap(onBus: 0)
        engine.stop()

        let avgRMS = sampleCount > 0 ? sqrt(sumSq / Double(sampleCount)) : 0
        let summary = "samples=\(sampleCount), avg RMS=\(String(format: "%.5f", avgRMS)), peak chunk RMS=\(String(format: "%.5f", peakRMS))"
        wpInfo("Mic test: \(summary)")

        if avgRMS < 0.001 {
            overlayState.appendSystemNote("❌ Mic test FAILED — silent audio. \(summary). Microphone is delivering empty buffers. Likely cause: wrong input device. Open System Settings → Sound → Input, pick the right microphone, raise Input Volume.", category: .transcript)
        } else if avgRMS < 0.005 {
            overlayState.appendSystemNote("⚠️ Mic test BARELY THERE — \(summary). Mic is capturing but very quietly. Speak louder, raise Input Volume in Sound settings, or move closer.", category: .transcript)
        } else {
            overlayState.appendSystemNote("✅ Mic test PASSED — mic is capturing real audio. \(summary). If transcription still fails, the recognizer (not capture) is the bug.", category: .transcript)
        }
    }

    /// System Audio Test — captures via Core Audio Process Tap for 3 seconds and reports
    /// RMS. If RMS≈0, the audio you hear isn't actually going through the macOS audio
    /// mixdown that taps and SCK both read from (typical with virtual / aggregate /
    /// some Bluetooth devices).
    func runSystemAudioTest() async {
        overlayState.appendSystemNote("🔊 System audio test running for 3 seconds — make sure audio is playing.", category: .transcript)
        if let out = MicrophoneCapture.defaultOutputDeviceInfo() {
            wpInfo("Audio test: output device = \(out.name ?? "unknown") (id=\(out.id))")
        }

        guard #available(macOS 14.4, *) else {
            overlayState.appendSystemNote("⚠️ System audio test requires macOS 14.4 or later (Process Tap). Falling back to ScreenCaptureKit isn't supported by this test.", category: .transcript)
            return
        }
        let pt = ProcessAudioCapture()
        do {
            try await pt.start()
        } catch {
            overlayState.appendSystemNote("❌ Audio test failed at start: \(error.localizedDescription)", category: .transcript)
            return
        }

        // OSAllocatedUnfairLock is the async-safe replacement for NSLock — Sendable, and
        // its `withLock` is statically rejected if the closure suspends. NSLock can't be
        // used from an async function under Swift 6 strict concurrency.
        let stats = OSAllocatedUnfairLock(initialState: RMSAccumulator())

        let frameTask = Task {
            for await frame in pt.frames {
                guard let channelData = frame.buffer.floatChannelData else { continue }
                let channels = Int(frame.buffer.format.channelCount)
                let frames = Int(frame.buffer.frameLength)
                var localSum: Double = 0
                var localCount = 0
                for c in 0..<channels {
                    let ptr = channelData[c]
                    for i in 0..<frames {
                        let s = Double(ptr[i])
                        localSum += s * s
                        localCount += 1
                    }
                }
                guard localCount > 0 else { continue }
                let chunkRMS = Float((localSum / Double(localCount)).squareRoot())
                // Re-bind to immutable lets so the @Sendable withLock closure captures
                // copies rather than var references (Swift 6 rejects var capture).
                let frameSum = localSum
                let frameCount = localCount
                stats.withLock { acc in
                    acc.sumSq += frameSum
                    acc.sampleCount += frameCount
                    if chunkRMS > acc.peakRMS { acc.peakRMS = chunkRMS }
                }
            }
        }

        try? await Task.sleep(nanoseconds: 3_000_000_000)
        frameTask.cancel()
        pt.stop()

        let snapshot = stats.withLock { $0 }
        let sumSq = snapshot.sumSq
        let sampleCount = snapshot.sampleCount
        let peakRMS = snapshot.peakRMS
        let avgRMS = sampleCount > 0 ? sqrt(sumSq / Double(sampleCount)) : 0
        let outName = MicrophoneCapture.defaultOutputDeviceInfo()?.name ?? "unknown"
        let summary = "samples=\(sampleCount), avg RMS=\(String(format: "%.5f", avgRMS)), peak chunk RMS=\(String(format: "%.5f", peakRMS)), default output=\"\(outName)\""
        wpInfo("Audio test: \(summary)")

        if avgRMS < 0.001 {
            overlayState.appendSystemNote("❌ System audio test FAILED — silent capture. \(summary). The audio you're hearing isn't reaching the macOS mixdown we capture from. Common causes: Bluetooth headphones using a codec that bypasses the mix, BlackHole/Loopback/aggregate device set as default output, or HDMI display audio. Switch the default output to built-in speakers or wired headphones via System Settings → Sound → Output.", category: .transcript)
        } else {
            overlayState.appendSystemNote("✅ System audio test PASSED — audio is reaching us. \(summary). If transcription still fails on real meeting audio, the recognizer is the bug.", category: .transcript)
        }
    }

    /// Accumulator for the diagnostic audio tests. Lives inside an `OSAllocatedUnfairLock`
    /// so the for-await loop body can update it without violating Swift 6 strict
    /// concurrency (NSLock can't be used from an async context).
    private struct RMSAccumulator {
        var sumSq: Double = 0
        var sampleCount: Int = 0
        var peakRMS: Float = 0
    }

    /// RMS over a Float32 PCM buffer; used for self-test diagnostics only.
    private static func computeRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        let pointer = channelData.pointee
        var sum: Float = 0
        for i in 0..<frames { sum += pointer[i] * pointer[i] }
        return (sum / Float(frames)).squareRoot()
    }

    // MARK: - Wiring

    private func startPipeline(transcriber: TranscriptionProvider, ai: AIProvider?) {
        let mixer = audioMixer
        let vad = vad
        let buffer = transcriptBuffer
        let context = context
        let engine = triggerEngine

        // Source the system audio from whichever capture path is currently active. Process
        // Tap is preferred (audio-only, set up above when on macOS 14.4+); SCK is the fallback.
        let systemStream = processTapFrames ?? systemCapture.frames
        let micStream = micCapture.frames

        consumerTasks.append(Task.detached {
            await mixer.run(systemFrames: systemStream, micFrames: micStream)
        })

        // Snapshot the mute-flag cache once; the lock is Sendable so the detached
        // consumer can read it per frame without hopping to the main actor.
        let muteFlags = self.muteFlags
        // VAD events go to the main actor through an unbounded, ordered stream
        // instead of being awaited inline. Awaiting `handleVADEvent` (main actor)
        // from the audio loop stalled audio consumption whenever the main thread
        // was busy; the bounded mixer stream then silently evicted audio and the
        // transcript skipped ahead. Events are rare (speech start/end), so the
        // stream stays tiny.
        let (vadEvents, vadEventSink) = AsyncStream<VoiceActivityEvent>.makeStream()
        consumerTasks.append(Task { [weak self] in
            for await event in vadEvents {
                await self?.handleVADEvent(event)
            }
        })
        consumerTasks.append(Task.detached { [weak self] in
            defer {
                vadEventSink.finish()
                AudioDropMonitor.shared.flushSummary()
            }
            // Per-channel arrival time of the last frame, to log capture stalls.
            var lastFrameAt: [AudioChannel: ContinuousClock.Instant] = [:]
            // Counters accumulate locally and flush to `OverlayState` every 2 s.
            // Previously each frame spawned a `Task { @MainActor }` to
            // bump per-channel counts and a `MainActor.run` to read mute state —
            // a main-actor hop per audio frame, the dominant standing CPU cost of
            // the live pipeline. Now we touch the main actor at most once
            // every 2 s regardless of frame rate.
            var framesProcessed = 0
            var vadLogSampler = EventLogSampler()
            var systemFrames = 0
            var micFrames = 0
            var lastCounterPublish: ContinuousClock.Instant = .now
            // The transcriber gets ~100 ms buffers instead of every 10–40 ms capture
            // buffer. VAD below still sees the original small frames.
            var coalescers: [AudioChannel: AudioFrameCoalescer] = [:]
            for await frame in mixer.output {
                framesProcessed += 1
                let arrivedAt = ContinuousClock.now
                if let previous = lastFrameAt[frame.channel], arrivedAt - previous >= .milliseconds(1500) {
                    wpWarn("Pipeline: no \(frame.channel) audio for \(arrivedAt - previous) — capture stalled (transcript gap)")
                }
                lastFrameAt[frame.channel] = arrivedAt
                switch frame.channel {
                case .system: systemFrames += 1
                case .microphone: micFrames += 1
                }
                if framesProcessed == 1 {
                    wpInfo("Pipeline: first audio frame received (channel=\(frame.channel))")
                    let firstSys = systemFrames
                    let firstMic = micFrames
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.overlayState.audioFrameCount = 1
                        self.overlayState.systemAudioFrameCount = firstSys
                        self.overlayState.microphoneFrameCount = firstMic
                        self.dismissNoFramesWarning()
                        // Dismiss the "this is taking a while" startup notes —
                        // the pipeline is clearly alive now.
                        self.dismissStartupNotes()
                        // First real audio frame — promote from the "starting" loading
                        // state to "listening". Guard against overwriting later states
                        // (thinking/streaming/error) in case something else changed
                        // status while we were spinning up.
                        if self.overlayState.status == .starting {
                            self.overlayState.status = .listening
                        }
                    }
                    lastCounterPublish = .now
                } else {
                    // Flush the absolute counters every 2 s so the watchdog still sees
                    // which side is silent and the Diagnostics frame counts still move.
                    let now = arrivedAt
                    if now - lastCounterPublish >= .seconds(2) {
                        lastCounterPublish = now
                        let total = framesProcessed
                        let sys = systemFrames
                        let mic = micFrames
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.overlayState.audioFrameCount = total
                            self.overlayState.systemAudioFrameCount = sys
                            self.overlayState.microphoneFrameCount = mic
                        }
                    }
                }
                // Per-channel mute gate. When muted, the captured frame is dropped before
                // VAD/transcription so the recognizer doesn't waste cycles on audio the
                // user has explicitly silenced. Reads the cached flags — no actor hop.
                let isMuted = muteFlags.withLock { flags in
                    switch frame.channel {
                    case .microphone: return flags.micMuted
                    case .system: return flags.systemMuted
                    }
                }
                if isMuted {
                    for held in coalescers[frame.channel]?.flush() ?? [] {
                        transcriber.feed(held, channel: frame.channel)
                    }
                    continue
                }
                let event = await vad.feed(frame)
                for merged in coalescers[frame.channel, default: AudioFrameCoalescer()].append(frame.buffer) {
                    transcriber.feed(merged, channel: frame.channel)
                }
                if let event {
                    if case .speechEnded(let endedChannel, _, _, _) = event {
                        for held in coalescers[endedChannel]?.flush() ?? [] {
                            transcriber.feed(held, channel: endedChannel)
                        }
                    }
                    if let represented = vadLogSampler.record() {
                        wpInfo(represented > 1 ? "VAD: \(event) (\(represented) events since last log)" : "VAD: \(event)")
                    }
                    vadEventSink.yield(event)
                }
            }
            for (channel, var coalescer) in coalescers {
                for held in coalescer.flush() {
                    transcriber.feed(held, channel: channel)
                }
            }
            wpInfo("Pipeline: mixer stream ended after \(framesProcessed) frames")
        })

        consumerTasks.append(Task { [weak self] in
            var transcriptsSeen = 0
            // Per-channel throttle for live question scoring. Feeding the trigger
            // engine on every partial re-scores the same growing hypothesis dozens
            // of times a second; debouncing to ~0.5 s of new speech (while still
            // always scoring finalized segments) keeps detection latency under half
            // a second without the per-partial CPU churn.
            var lastQuestionConsider: [AudioChannel: ContinuousClock.Instant] = [:]
            for await update in transcriber.transcripts {
                // Before the first await below, so finals are decided in arrival
                // order.
                self?.queueTranscriptPersistence(update)
                await buffer.apply(update)
                // Feed every system-channel partial straight to the trigger engine so
                // `pendingCandidate` is kept fresh as the recognizer hypothesizes. By
                // the time VAD reports speech-end, the latest text is already scored
                // and ready to fire — no waiting for finalization, which is what made
                // detected questions arrive 30s late.
                // Forward both channels to the trigger engine if their per-channel
                // toggle is on. Engine state is per-channel, so concurrent
                // candidates on Other and Me can coexist without clobbering.
                let autoDetectChannel = await MainActor.run { [weak self] in
                    self?.shouldAutoDetectQuestion(on: update.channel) ?? false
                }
                if autoDetectChannel {
                    // Always score finalized segments; for partials, only every
                    // ~0.5 s per channel so a fast-growing hypothesis doesn't
                    // re-trigger scoring on every recognizer callback.
                    let now = ContinuousClock.now
                    let last = lastQuestionConsider[update.channel]
                    let dueByTime = last.map { now - $0 >= .milliseconds(500) } ?? true
                    if update.isFinal || dueByTime {
                        lastQuestionConsider[update.channel] = now
                        let liveSegment = TranscriptSegment(
                            id: update.id,
                            text: update.text,
                            isFinal: update.isFinal,
                            channel: update.channel,
                            startedAt: update.timestamp,
                            updatedAt: update.timestamp
                        )
                        await engine.consider(segment: liveSegment)
                    }
                }
                // The display always shows every transcript line; only AI context
                // absorption is gated. With `includeSystemAudioInPrompt` off, the
                // user still sees what "Other" said but the model doesn't, which
                // is exactly the token-saving knob the user asked for.
                let absorbIntoAIContext: Bool
                if update.channel == .system {
                    absorbIntoAIContext = await MainActor.run { [weak self] in
                        self?.settings.includeSystemAudioInPrompt ?? true
                    }
                } else {
                    absorbIntoAIContext = true
                }
                if absorbIntoAIContext {
                    await context.absorb(update)
                }
                // Republish the live transcript at ~3–4 Hz (was 10 Hz). Finals still
                // publish immediately so a completed line never waits on the timer.
                let now = ContinuousClock.now
                if update.isFinal || self?.transcriptPublishThrottle.isDue(at: now) ?? true {
                    let snapshot = await buffer.snapshot()
                    let evicted = await buffer.takeEvicted()
                    if !evicted.isEmpty, let state = self?.overlayState {
                        state.transcriptHistory = TranscriptHistoryCap.capped(state.transcriptHistory + evicted)
                    }
                    if let state = self?.overlayState {
                        // Assigning an @Published value always redraws the overlay, even
                        // when nothing changed (a partial that repeats the last text).
                        if state.transcript != snapshot { state.transcript = snapshot }
                        state.transcriptCount = transcriptsSeen + 1
                    }
                    self?.transcriptPublishThrottle.recordPublish(at: now)
                    // Feed the same snapshot to the translation queue. Diffing
                    // it against what was last translated is what makes
                    // containment merges and roll-ups — which rewrite rows
                    // *after* they commit — re-translate without either path
                    // being hooked. Nil queue (feature off) costs one
                    // main-actor property read.
                    if let queue = await MainActor.run(body: { self?.translationQueue }) {
                        await queue.ingest(snapshot)
                    }
                }
                transcriptsSeen += 1
                if transcriptsSeen == 1 {
                    self?.overlayState.transcriptCount = 1
                    wpInfo("First transcript update received")
                    self?.dismissNoTranscriptsWarning()
                }
                // Per-channel finalized-transcript counters. The watchdog uses
                // these to tell apart "ProcessTap is delivering silent buffers
                // → no system transcripts" from "user just hasn't spoken yet
                // → no mic transcripts" — they have very different remedies.
                if update.isFinal {
                    let channel = update.channel
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch channel {
                        case .system: self.overlayState.systemTranscriptCount += 1
                        case .microphone: self.overlayState.microphoneTranscriptCount += 1
                        }
                    }
                }
            }
        })

        let pipelineGeneration = sessionGeneration
        consumerTasks.append(Task { [weak self] in
            for await trigger in engine.events {
                guard let self else { return }
                if self.overlayState.isAIPaused {
                    wpInfo("[Coordinator] trigger fired but AI is paused — skipping")
                    continue
                }
                // Defense-in-depth: re-check the per-channel toggle here in case
                // the user disabled the relevant side after the engine queued
                // this candidate. Without this, a setting change wouldn't take
                // effect until the next cooldown window.
                if !self.shouldAutoDetectQuestion(on: trigger.channel) {
                    wpInfo("[Coordinator] trigger fired on \(trigger.channel) but auto-detect for that channel is disabled — skipping")
                    continue
                }
                guard let liveAI = self.aiProvider else {
                    wpInfo("[Coordinator] trigger fired but no API key for active model — skipping")
                    continue
                }
                // Each question runs on its own, so a new question (or a longer
                // version of one) doesn't wait for the previous answer to finish.
                let origin = DetectedQuestionOrigin(generation: pipelineGeneration, sessionID: self.currentSession?.id)
                Task { [weak self] in
                    await self?.answerDetectedQuestion(trigger, ai: liveAI, origin: origin)
                }
            }
        })
    }

    /// The question and answer bubbles shown for each auto-detected question, by
    /// question text, so a longer version of the same question can replace them.
    private var detectedBubbles: [String: (question: UUID, answer: UUID?, at: Date)] = [:]
    /// Questions replaced while their own AI check was still running, oldest first.
    private var supersededQuestions: [String] = []
    /// Hard limits so these never grow over a long meeting. Far above real use.
    private static let maxDetectedBubbles = 32
    private static let maxSupersededQuestions = 32

    private func canStillAnswer(_ origin: DetectedQuestionOrigin) -> Bool {
        origin.canAnswer(
            generation: sessionGeneration,
            sessionID: currentSession?.id,
            isAIPaused: overlayState.isAIPaused
        )
    }

    private func answerDetectedQuestion(_ trigger: TriggerEvent, ai: AIProvider, origin: DetectedQuestionOrigin) async {
        if trigger.needsCheck {
            do {
                guard try await ai.isQuestionToAnswer(trigger.text) else {
                    wpInfo("[Coordinator] possible question rejected by the AI check — skipping")
                    supersededQuestions.removeAll { $0 == trigger.text }
                    return
                }
            } catch {
                // Missing a real interview question is worse than one extra
                // answer, and the answer call will surface the error if it's real.
                wpWarn("Question check failed, answering anyway: \(error.localizedDescription)")
            }
        }
        if let index = supersededQuestions.firstIndex(of: trigger.text) {
            supersededQuestions.remove(at: index)
            return
        }
        guard canStillAnswer(origin) else {
            wpInfo("[Coordinator] detected question dropped — session ended or AI paused during its check")
            return
        }
        let earlierBubbles = trigger.supersedes.flatMap(takeDetectedBubbles(for:))
        self.log.info("→ Trigger fired, building prompt")
        // Surface the detected question as a user-style bubble in the AI pane so
        // the user can see *what* the detector picked up — without this, a fired
        // trigger only shows up as an unlabeled assistant reply, and a failed call
        // shows up as nothing at all.
        let sessionID = currentSession?.id
        let questionID: UUID
        if let earlierBubbles {
            // The fuller question takes the cut-off one's place.
            questionID = earlierBubbles.question
            overlayState.replaceText(of: questionID, with: trigger.text)
        } else {
            questionID = overlayState.appendAutoTriggerPreamble(origin: .detectedQuestion, text: trigger.text)
        }
        detectedBubbles = detectedBubbles.filter { Date().timeIntervalSince($0.value.at) < 60 }
        if detectedBubbles.count >= Self.maxDetectedBubbles,
           let oldest = detectedBubbles.min(by: { $0.value.at < $1.value.at })?.key {
            detectedBubbles.removeValue(forKey: oldest)
        }
        detectedBubbles[trigger.text] = (questionID, nil, Date())
        overlayState.status = .thinking
        await persistChatTurn(role: "You", text: trigger.text, origin: .detectedQuestion, to: sessionID)
        await absorbPendingTranscripts()
        let snapshot = await context.snapshotWithPrior()
        guard canStillAnswer(origin) else {
            wpInfo("[Coordinator] detected question dropped before its answer started")
            if inFlightCompletions.isEmpty, case .thinking = overlayState.status {
                overlayState.status = isRunning ? .listening : .idle
            }
            return
        }
        let history = chatHistorySnapshot(excludingLast: false)
        let prompt = PromptBuilder.build(
            context: filteredSnapshot(snapshot),
            history: filteredHistory(history),
            question: trigger.text,
            style: settings.responseStyle
        )
        await runCompletion(
            prompt: prompt,
            ai: ai,
            origin: .detectedQuestion,
            sessionID: sessionID,
            replacingAnswer: earlierBubbles?.answer,
            onStart: { [weak self] answerID in
                if self?.detectedBubbles[trigger.text] != nil {
                    self?.detectedBubbles[trigger.text]?.answer = answerID
                }
            }
        )
    }

    /// Hands back the bubbles of a question that was cut short, so the full version
    /// can reuse them. When they don't exist yet (its AI check is still running),
    /// remembers to drop that question once the check ends.
    private func takeDetectedBubbles(for questionText: String) -> (question: UUID, answer: UUID?)? {
        guard let bubbles = detectedBubbles.removeValue(forKey: questionText) else {
            if !supersededQuestions.contains(questionText) {
                supersededQuestions.append(questionText)
                if supersededQuestions.count > Self.maxSupersededQuestions {
                    supersededQuestions.removeFirst()
                }
            }
            return nil
        }
        wpInfo("[Coordinator] replacing the answer to a question that was cut short")
        return (bubbles.question, bubbles.answer)
    }

    /// Debounce between a VAD speech-end event and the utterance-boundary
    /// notification. Combined with the VAD's own 0.4 s hangover, a ~1.5 s pause
    /// starts a new transcript line — the split cadence Meet/Teams captions use.
    /// Short mid-sentence pauses cancel the pending boundary when speech resumes.
    /// Only the legacy SFSpeech engine acts on the notification (it cycles its
    /// recognition task at the boundary, which is also the restart point that
    /// avoids its ~1-minute task limit); SpeechAnalyzer segments on its own and
    /// ignores it.
    private static let utteranceBoundaryDebounceSeconds: TimeInterval = 1.1

    private func handleVADEvent(_ event: VoiceActivityEvent) async {
        await triggerEngine.absorb(event)

        switch event {
        case .speechStarted(let channel, _):
            pendingBoundaryTasks[channel]?.cancel()
            pendingBoundaryTasks[channel] = nil
        case .speechEnded(let channel, _, _, _):
            pendingBoundaryTasks[channel]?.cancel()
            let delay = Self.utteranceBoundaryDebounceSeconds
            let task = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.transcriber?.notifyVADBoundary(channel: channel)
                self.pendingBoundaryTasks[channel] = nil
            }
            pendingBoundaryTasks[channel] = task
        }

        // Hand the most recent segment on the VAD event's channel to the trigger
        // engine regardless of finalization state — `.auto` SFSpeech mode can
        // delay finalization by tens of seconds, and we want the trigger to
        // fire on the post-utterance VAD pause, not on the eventual finalize.
        // Gated on the per-channel auto-detect toggle so we don't waste cycles
        // scoring segments on a channel the user has disabled.
        // Only on speech end: on speech start the last segment is the utterance
        // that just finished, and re-queuing it would fire it after the new one.
        if case .speechEnded(let vadChannel, _, _, _) = event,
           shouldAutoDetectQuestion(on: vadChannel),
           let last = await transcriptBuffer.lastSegment(on: vadChannel) {
            await triggerEngine.consider(segment: last)
        }
    }

    /// Centralized lookup so the trigger gating logic stays in one place. Used
    /// at the source (before calling `engine.consider`) and at the sink (before
    /// firing the AI), so a settings flip mid-conversation takes effect on the
    /// next event in either direction.
    private func shouldAutoDetectQuestion(on channel: AudioChannel) -> Bool {
        switch channel {
        case .system: return settings.autoDetectQuestionsFromOther
        case .microphone: return settings.autoDetectQuestionsFromMe
        }
    }

    private func runCompletion(
        prompt: Prompt,
        ai: AIProvider,
        origin: ChatMessage.Origin,
        sessionID: SessionID?,
        hasAttemptedFallback: Bool = false,
        replacingAnswer: UUID? = nil,
        onStart: ((UUID) -> Void)? = nil,
        onFinish: (() -> Void)? = nil
    ) async {
        // Reserve the assistant bubble + register the task BEFORE starting the stream
        // so concurrent completions each have their own slot in `inFlightCompletions`
        // and their own message ID. Multiple completions can stream in parallel —
        // this is intentional: a follow-up detected question shouldn't cut off the
        // previous answer.
        let messageId = overlayState.beginAssistantStream(origin: origin, replacing: replacingAnswer)
        // Cancelled only after its bubble is gone, so the old reply isn't saved to chat.md.
        if let replacingAnswer { inFlightCompletions[replacingAnswer]?.cancel() }
        onStart?(messageId)
        overlayState.status = .streaming
        let task = Task { [weak self] in
            guard let self else { return }
            var replacesOldText = replacingAnswer != nil
            let pacer = StreamDeltaPacer(interval: .milliseconds(100)) { text in
                if replacesOldText {
                    replacesOldText = false
                    self.overlayState.replaceText(of: messageId, with: text)
                } else {
                    self.overlayState.appendDelta(to: messageId, text)
                }
            }
            do {
                // Flushes on every way out of the stream, including errors, so
                // everything below reads the full text of the bubble.
                let pumped = try await pacer.pump(ai.streamCompletion(prompt: prompt))
                let deltaCount = pumped.deltaCount
                let finishReason = pumped.finishReason
                let receivedFinish = pumped.receivedFinish
                // A cancelled stream ends quietly with no finish event. That is a
                // cancel, not a cut-off reply, so it must not raise the warning.
                if Task.isCancelled, !receivedFinish { throw CancellationError() }
                self.log.info("Stream complete (\(deltaCount) deltas, reason=\(String(describing: finishReason), privacy: .public))")
                let emptyReply = deltaCount == 0
                if emptyReply {
                    wpWarn("AI stream ended with no text (origin=\(origin))")
                    self.fillEmptyAssistant(messageId, with: "⚠️ The AI returned an empty reply.")
                }
                self.overlayState.finishAssistant(id: messageId)
                if !emptyReply, finishReason.diagnosticMessage == nil { onFinish?() }
                if let diagnostic = finishReason.diagnosticMessage {
                    // Non-clean finishes are loud failures the user needs to know
                    // about — otherwise a MAX_TOKENS cut looks like a model that
                    // just stopped mid-thought for no reason.
                    self.overlayState.appendSystemNote("⚠️ AI reply was incomplete — \(diagnostic).", category: .ai)
                    wpWarn("AI stream finished with non-stop reason: \(diagnostic)")
                }
                if !emptyReply {
                    await self.persistAssistantReply(
                        messageId: messageId,
                        incomplete: finishReason.diagnosticMessage != nil,
                        origin: origin,
                        sessionID: sessionID
                    )
                }
            } catch is CancellationError {
                let cancelledEmpty = self.fillEmptyAssistant(messageId, with: "Reply cancelled before it started.")
                self.overlayState.finishAssistant(id: messageId)
                if !cancelledEmpty { await self.persistAssistantReply(messageId: messageId, incomplete: true, origin: origin, sessionID: sessionID) }
            } catch {
                // 404 means the selected model isn't reachable on this key — almost always
                // because Google retired it for new users (e.g. `gemini-2.0-flash`). Try
                // the next entry in the fallback chain once before surfacing the error.
                if !hasAttemptedFallback,
                   case let GeminiError.http(status, _) = error,
                   status == 404,
                   let (fromModel, newAI) = self.migrateToFallbackModel() {
                    let note = "ℹ️ Model \(fromModel) is unavailable on your API key. Auto-switched to \(self.settings.activeModel) and retrying."
                    self.overlayState.appendSystemNote(note, category: .ai)
                    wpInfo("AI model fallback: \(fromModel) → \(self.settings.activeModel)")
                    // Drop this task from the in-flight map BEFORE recursing — the
                    // recursive call registers its own new entry, and we don't want
                    // the outer cleanup-on-exit below to fire twice for one logical
                    // request.
                    self.inFlightCompletions[messageId] = nil
                    // Retry in the same bubble, or the failed attempt stays on screen as an empty "…".
                    await self.runCompletion(
                        prompt: prompt,
                        ai: newAI,
                        origin: origin,
                        sessionID: sessionID,
                        hasAttemptedFallback: true,
                        replacingAnswer: messageId,
                        onStart: onStart,
                        onFinish: onFinish
                    )
                    return
                }
                let message = error.localizedDescription
                wpError("AI stream failed (origin=\(origin)): \(message)")
                // Show the failure in the bubble itself: the separate note below is
                // de-duplicated for auto-detected questions, which left repeat
                // failures as a bare "…" bubble forever.
                let failedEmpty = self.fillEmptyAssistant(messageId, with: "⚠️ \(message)")
                self.overlayState.finishAssistant(id: messageId)
                let note = "⚠️ \(message)"
                // Auto-triggered questions can fail back to back for the same reason;
                // one note is enough. Anything the user asked for always shows.
                if origin == .detectedQuestion, RepeatedNote.isRepeat(note, in: self.overlayState.messages) {
                    wpInfo("Skipped a repeated AI error note")
                } else {
                    self.overlayState.appendSystemNote(note, category: .ai)
                }
                if !failedEmpty {
                    await self.persistAssistantReply(messageId: messageId, incomplete: true, origin: origin, sessionID: sessionID)
                }
            }
            self.completionFinished(messageId: messageId)
        }
        inFlightCompletions[messageId] = task
        await task.value
    }

    /// Puts `text` in an assistant bubble that never received any content, so a
    /// failed or cancelled reply doesn't render as a permanent "…".
    /// Returns true when it filled the bubble — callers then skip saving that
    /// placeholder to chat.md as if the model had said it.
    @discardableResult
    private func fillEmptyAssistant(_ id: UUID, with text: String) -> Bool {
        guard let message = overlayState.messages.first(where: { $0.id == id }),
              message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        overlayState.replaceText(of: id, with: text)
        return true
    }

    /// Called by every non-fallback exit path of `runCompletion`. Removes the task
    /// from the in-flight map and, only when nothing else is still streaming, flips
    /// the status pill back to `.listening` (`.starting` during a wanted startup, or
    /// `.idle` if we've been stopped in the meantime). With concurrent completions, we can't just unconditionally
    /// flip after each one — that would prematurely declare "done" while another
    /// stream is still arriving.
    private func completionFinished(messageId: UUID) {
        inFlightCompletions[messageId] = nil
        guard inFlightCompletions.isEmpty else { return }
        switch overlayState.status {
        case .streaming, .thinking, .error:
            overlayState.status = .afterAIReply(isRunning: isRunning, isStartupWanted: isStartupWanted)
        default:
            break
        }
    }

    /// Same test `makeStartedTranscriber` uses to pick Parakeet. Parakeet runs
    /// on the Neural Engine and needs no Speech Recognition permission.
    private static func usesParakeet(localeIdentifier: String) -> Bool {
        localeIdentifier.lowercased().hasPrefix("en")
    }

    /// Stops a Play press that can't proceed for lack of a permission. The
    /// banner's "Open Setup" button reopens onboarding; nothing here asks macOS.
    private func blockStartup(for kind: PermissionKind, note: String) async {
        overlayState.appendSystemNote(note, category: .general)
        overlayState.status = .needsPermission(kind)
        await abortStartupCapture()
    }

    /// Why the AI can't run right now, worded for the person reading it.
    private var aiUnavailableNote: String {
        switch settings.keychainAccess {
        case .needsUnlock, .denied:
            return "⚠️ Your API key is saved, but macOS hasn't let Whisper Pilot open it. Go to Settings → AI Provider and press “Allow Keychain access”."
        case .noKeysStored, .ready:
            return "⚠️ Add an API key for the selected model in Settings to use the AI."
        }
    }

    /// Build an `AIProvider` for whatever `settings.activeModel` resolves to,
    /// using the right API key for the model's vendor. Returns `nil` if the
    /// vendor's key isn't configured — callers treat that as "AI disabled".
    ///
    /// Centralized so every place that needs to spin up a provider (init,
    /// `refreshDerivedState`, the fallback retry) goes through the same
    /// vendor-aware path. Without this, adding Claude would mean N if/elses
    /// scattered across the coordinator.
    private func makeProviderForActiveModel() -> AIProvider? {
        let modelID = settings.activeModel
        guard let model = AIModelRegistry.model(for: modelID) else { return nil }
        switch model.vendor {
        case .gemini:
            guard let key = settings.geminiAPIKey, !key.isEmpty else { return nil }
            return GeminiProvider(apiKey: key, model: modelID)
        case .anthropic:
            guard let key = settings.anthropicAPIKey, !key.isEmpty else { return nil }
            return AnthropicProvider(apiKey: key, model: modelID)
        }
    }

    /// Picks the next Gemini model from `aiFallbackChain` that isn't the
    /// currently-failing one, updates `settings.activeModel` (so the UI
    /// reflects the migration and the choice persists), and rebuilds
    /// `aiProvider`. Returns `(oldModel, newProvider)` or `nil` if no Gemini
    /// API key is configured.
    ///
    /// Scoped to Gemini because Anthropic doesn't have the same
    /// silently-retired-models problem — a 404 from Claude almost always
    /// means a bad model id rather than a billing-tier difference, and
    /// flipping Sonnet→Opus behind the user's back would silently change
    /// the cost model.
    private func migrateToFallbackModel() -> (String, AIProvider)? {
        guard let key = settings.geminiAPIKey, !key.isEmpty else { return nil }
        let current = settings.activeModel
        // Only Gemini models participate in the fallback chain.
        guard AIModelRegistry.model(for: current)?.vendor == .gemini else { return nil }
        guard let next = Self.aiFallbackChain.first(where: { $0 != current }) else { return nil }
        settings.activeModel = next
        let provider = GeminiProvider(apiKey: key, model: next)
        aiProvider = provider
        aiProviderModel = next
        return (current, provider)
    }

    // MARK: - AI prompt filtering

    private func queueTranscriptPersistence(_ update: TranscriptUpdate) {
        if let finished = transcriptPersistence.accept(update) {
            enqueueTranscriptWrites([finished])
        }
    }

    /// Flush every channel's pending transcript line to disk and wait for all
    /// writes to land. Called on stop so the last utterance of a session —
    /// which by definition has no "next segment" to push it out — still makes
    /// it into transcript.md.
    private func flushPendingTranscriptLines() async {
        enqueueTranscriptWrites(transcriptPersistence.drain())
        await lastTranscriptWrite?.value
    }

    private func enqueueTranscriptWrites(_ lines: [TranscriptPersistenceQueue.Line]) {
        guard !lines.isEmpty, let sessionID = currentSession?.id else { return }
        let previousWrite = lastTranscriptWrite
        lastTranscriptWrite = Task { [weak self] in
            await previousWrite?.value
            for line in lines {
                await self?.writeTranscriptLine(line, to: sessionID)
            }
        }
    }

    private func writeTranscriptLine(_ line: TranscriptPersistenceQueue.Line, to sessionID: SessionID) async {
        // Record whatever translation exists at flush time. Flushing is
        // deferred until the *next* utterance arrives, which is typically
        // seconds after the 400 ms debounce has landed, so in practice the
        // translation is there. When it isn't — the last line of a session,
        // say — the source is written alone and never retrofitted; a file that
        // silently rewrites itself is worse than one line without a mirror.
        let translation = translationQueue == nil
            ? nil
            : await transcriptBuffer.translation(forID: line.id)
        let result = await SessionStore.shared.appendTranscriptLine(
            channel: line.channel,
            text: line.text,
            translation: translation,
            translationLanguage: translation == nil ? nil : settings.translationTargetIdentifier,
            at: line.timestamp,
            to: sessionID
        )
        recordSaveResult(result)
    }

    /// Force the active transcriber to flush any in-progress partials as
    /// synthetic finals, then synchronously absorb them into `ConversationContext`
    /// before we snapshot for a prompt build. Without this, a user who speaks
    /// and then immediately asks the AI gets "I don't know what you said" —
    /// SFSpeech doesn't naturally emit `isFinal=true` until it hits its silence
    /// timeout (~30–60s later), and `context.absorb` only ingests finals.
    ///
    /// Direct absorb (rather than relying on the async transcripts-stream
    /// consumer) is essential: we need the context snapshot taken immediately
    /// after this call to include the freshly-flushed lines.
    private func absorbPendingTranscripts() async {
        guard let transcriber else { return }
        await absorbIntoContext(transcriber.collectPendingFinals())
    }

    private func absorbIntoContext(_ updates: [TranscriptUpdate]) async {
        for update in updates {
            // Respect the same per-channel inclusion gates the normal consumer
            // applies — system-audio prompt inclusion can be toggled off in
            // Settings, in which case the model shouldn't see system lines.
            let shouldAbsorb: Bool
            if update.channel == .system {
                shouldAbsorb = settings.includeSystemAudioInPrompt
            } else {
                shouldAbsorb = true
            }
            if shouldAbsorb {
                await context.absorb(update)
            }
        }
    }

    /// Queues the lines the transcriber is still holding open for transcript.md.
    /// Synchronous, and it doesn't touch the audio going into the engine, so
    /// Stop and the emergency exit never wait on speech recognition. Words the
    /// engine hasn't decoded yet are not included. A copy of each line also
    /// goes through the transcript stream, which is harmless: the queue
    /// recognizes the same id and keeps one line.
    @discardableResult
    private func captureOpenUtterances() -> [TranscriptUpdate] {
        guard let transcriber else { return [] }
        let open = transcriber.collectPendingFinals()
        for update in open { queueTranscriptPersistence(update) }
        return open
    }

    /// The consumer that would normally do this is already cancelled. Without
    /// it the row stays gray, and an automatic restart would erase it from the
    /// screen and from the AI's context even though it is saved on disk.
    private func commitOpenUtterances(_ updates: [TranscriptUpdate]) async {
        guard !updates.isEmpty else { return }
        for update in updates { await transcriptBuffer.apply(update) }
        await absorbIntoContext(updates)
        let snapshot = await transcriptBuffer.snapshot()
        let evicted = await transcriptBuffer.takeEvicted()
        if !evicted.isEmpty {
            overlayState.transcriptHistory = TranscriptHistoryCap.capped(overlayState.transcriptHistory + evicted)
        }
        if overlayState.transcript != snapshot { overlayState.transcript = snapshot }
    }

    /// Applies the user's "include transcript in prompt" and "include chat history
    /// in prompt" toggles to the snapshot before it's handed to PromptBuilder.
    /// Live transcript lines, extracted topics, and resumed prior transcript
    /// markdown are gated on the transcript flag; resumed prior chat markdown is
    /// gated on the chat-history flag. `entities` is kept either way — it's a tiny
    /// derived list and useful for the model's continuity even when both sections
    /// are otherwise excluded.
    private func filteredSnapshot(_ snapshot: ConversationSnapshot) -> ConversationSnapshot {
        let includeT = settings.includeTranscriptInPrompt
        let includeH = settings.includeChatHistoryInPrompt
        // The session context block (user notes + attached files) isn't gated by any
        // toggle — it's an explicit choice the user made to attach this material, so
        // they presumably want it in every prompt until they remove it.
        var enriched = snapshot
        enriched.sessionContextBlock = overlayState.sessionContext.promptBlock
        enriched.globalContextBlock = globalContext.context.promptBlock
        let project = projects.project(id: currentSession?.projectID)
        enriched.projectContextBlock = project?.promptBlock
        enriched.projectHistoryBlock = project?.usesPriorSessions == true ? currentProjectHistoryBlock() : nil
        return ConversationSnapshot(
            recentLines: includeT ? enriched.recentLines : [],
            topics: includeT ? enriched.topics : [],
            entities: enriched.entities,
            priorTranscriptMarkdown: includeT ? snapshot.priorTranscriptMarkdown : nil,
            priorChatMarkdown: includeH ? snapshot.priorChatMarkdown : nil,
            sessionContextBlock: enriched.sessionContextBlock,
            globalContextBlock: enriched.globalContextBlock,
            projectContextBlock: enriched.projectContextBlock,
            projectHistoryBlock: enriched.projectHistoryBlock
        )
    }

    /// Drops the prior-turn chat history when the user has disabled it. Used by
    /// every PromptBuilder call so the toggle takes effect uniformly.
    private func filteredHistory(_ history: [ChatTurn]) -> [ChatTurn] {
        settings.includeChatHistoryInPrompt ? history : []
    }
}

/// Result of a screen capture. `needsSetup` means the user was already told
/// (with an "Open Setup" route), so callers must not add a second message.
private enum ScreenCaptureOutcome {
    case image(Data)
    case needsSetup
    case failed
}

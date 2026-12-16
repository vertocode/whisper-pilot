import AVFoundation
import Foundation

/// The one transcriber object the audio pipeline holds for a whole session. It
/// forwards everything to the engine that is currently active, and lets the
/// coordinator swap that engine mid-session — the overlay's PT | EN selector —
/// without stopping audio capture or the session.
///
/// Why a forwarder instead of swapping `AppCoordinator.transcriber`: the
/// pipeline's detached audio consumer captures the transcriber once at session
/// start and the transcript consumer iterates one `transcripts` stream. Both
/// must keep working across a switch, so the object they hold stays the same and
/// only what is behind it changes.
///
/// A switch, in order (see `switchEngine`):
/// 1. Hold: incoming audio for both channels is kept here, in order, instead of
///    reaching any engine (bounded per channel; the oldest is dropped past it).
///    VAD boundaries that fall inside the hold are kept in the same queue.
/// 2. Retire: the old engine's open lines are flushed as finals, then it is
///    stopped and the switch waits for it to release its model. Its relay stays
///    live during that drain and for a short bounded grace after it (until the
///    old engine's stream ends) so its last words still reach the transcript;
///    after that, a generation bump makes anything late from it be ignored.
///    If the old engine can't confirm its model is gone, the switch stops here
///    (`oldEngineNotReleased`) rather than load a second model. That engine's
///    release stays tracked (`pendingReleases`), so stopping the router — and
///    the coordinator's next ▶ — waits for it too (`stopReleasingModel`).
/// 3. Build the new engine. Only now does a new model load — two are never
///    resident at once.
/// 4. Install: replay the held audio and boundaries in order (off the main
///    thread, yielding as it goes), then forward live.
/// If the new engine can't start, the previous language's engine is rebuilt the
/// same way so the session keeps transcribing.
final class RoutedTranscriber: TranscriptionProvider, @unchecked Sendable {
    enum SwitchOutcome: Sendable {
        /// Now transcribing in the requested locale.
        case switched
        /// The engine was already on that locale; nothing happened.
        case unchanged
        /// The new engine failed; the previous locale's engine is back.
        case restoredPrevious(String)
        /// Neither engine could start. The router holds no engine; stop the session.
        case failed(String)
        /// The old engine didn't confirm it let go of its model, so no new one was
        /// loaded (that could put two models in memory). The router holds no
        /// engine; stop the session.
        case oldEngineNotReleased
        /// The router was stopped during the switch; everything built was released.
        case cancelled
    }

    let transcripts: AsyncStream<TranscriptUpdate>
    private let continuation: AsyncStream<TranscriptUpdate>.Continuation

    /// Default cap on audio held per channel while engines swap. A model load
    /// from the local cache takes a few seconds; 30 s leaves a wide margin and
    /// costs at most ~2 MB per channel at 16 kHz mono Float32.
    static let defaultMaxHeldSecondsPerChannel: Double = 30
    /// Longest a switch waits for the old engine to free its model.
    static let releaseTimeout: Duration = .seconds(6)
    /// After the old engine released its model, how long its relay may keep
    /// forwarding trailing results before it is cut off. Ends early as soon as
    /// the old engine's stream finishes (Parakeet and SpeechAnalyzer finish it
    /// once released), so this bound only matters for the legacy engine.
    static let relayDrainGrace: Duration = .seconds(1)

    /// What arrives while engines swap, in arrival order.
    enum HeldItem {
        case audio(AVAudioPCMBuffer, AudioChannel, seconds: Double)
        case boundary(AudioChannel)

        var channel: AudioChannel {
            switch self {
            case .audio(_, let channel, _), .boundary(let channel): return channel
            }
        }

        var isAudio: Bool {
            if case .audio = self { return true }
            return false
        }
    }

    private let lock = NSLock()
    private let maxHeldSecondsPerChannel: Double
    private let enabledChannelsValue: Set<AudioChannel>
    private var active: TranscriptionProvider?
    private var activeLocale: String
    /// Bumped whenever an engine is installed or retired. Each relay carries the
    /// generation it was started for and stops forwarding once that is stale.
    private var generation = 0
    private var relayTask: Task<Void, Never>?
    private var isHolding = false
    private var held: [HeldItem] = []
    private var heldSeconds: [AudioChannel: Double] = [:]
    private var droppedWhileHolding = 0
    private var stopped = false
    /// Engines that were retired without confirming their model was released
    /// (`oldEngineNotReleased`, or a stop that timed out). Each task ends once
    /// that model is actually gone; nothing new may load until they all have.
    private var pendingReleases: [Task<Void, Never>] = []

    /// `engine` must already be started (the coordinator starts it so a failure
    /// surfaces before capture begins) with exactly `enabledChannels`.
    init(
        engine: TranscriptionProvider,
        localeIdentifier: String,
        enabledChannels: Set<AudioChannel>,
        maxHeldSecondsPerChannel: Double = RoutedTranscriber.defaultMaxHeldSecondsPerChannel
    ) {
        var captured: AsyncStream<TranscriptUpdate>.Continuation!
        self.transcripts = AsyncStream(bufferingPolicy: .bufferingNewest(256)) { c in captured = c }
        self.continuation = captured
        self.activeLocale = localeIdentifier
        self.enabledChannelsValue = enabledChannels
        self.maxHeldSecondsPerChannel = maxHeldSecondsPerChannel
        self.active = engine
        generation = 1
        relayTask = Self.makeRelay(for: engine, generation: 1, router: self)
    }

    // MARK: - State

    /// Locale of the engine that is (or was last) installed.
    var localeIdentifier: String { lock.withLock { activeLocale } }
    var enabledChannels: Set<AudioChannel> { enabledChannelsValue }
    var isStopped: Bool { lock.withLock { stopped } }
    var isSwitching: Bool { lock.withLock { isHolding } }

    // MARK: - TranscriptionProvider

    /// The inner engine is started before it is handed over, so there is nothing
    /// to start here.
    func start(enabledChannels: Set<AudioChannel>) async throws {}

    func stop() {
        lock.lock()
        stopped = true
        let engine = active
        active = nil
        isHolding = false
        held.removeAll()
        heldSeconds.removeAll()
        generation += 1
        let relay = relayTask
        relayTask = nil
        lock.unlock()
        relay?.cancel()
        engine?.stop()
        continuation.finish()
    }

    @discardableResult
    func stopAndWaitForRelease(timeout: Duration) async -> Bool {
        await stopReleasingModel(timeout: timeout).value
    }

    /// Stops the router now (nothing more is fed or forwarded once this
    /// returns) and returns a task that ends when every engine this router ran
    /// has let go of its model: the active one, plus any a refused switch left
    /// behind. True once all are released; false if one may still be resident
    /// after `timeout` — `waitForRetiredEngines` can check again later.
    func stopReleasingModel(timeout: Duration) -> Task<Bool, Never> {
        let engine: TranscriptionProvider? = lock.withLock {
            let current = active
            active = nil
            return current
        }
        // `stop()` finds no engine and only tears the router down; the engine
        // itself is stopped in the task so its release can be awaited.
        stop()
        return Task.detached { [self] in
            if let engine, !(await engine.stopAndWaitForRelease(timeout: timeout)) {
                if let completion = engine.releaseCompletion { self.addPendingRelease(completion) }
                return false
            }
            return await self.waitForRetiredEngines(timeout: timeout)
        }
    }

    /// Waits (at most `timeout`) for engines retired without a confirmed
    /// release. True when none is left. Cheap when there are none.
    func waitForRetiredEngines(timeout: Duration) async -> Bool {
        let pending: [Task<Void, Never>] = lock.withLock { pendingReleases }
        guard !pending.isEmpty else { return true }
        guard await EngineRelease.wait(for: pending, timeout: timeout) else { return false }
        lock.withLock { pendingReleases.removeAll { pending.contains($0) } }
        return true
    }

    var hasUnreleasedEngines: Bool { lock.withLock { !pendingReleases.isEmpty } }

    private func addPendingRelease(_ task: Task<Void, Never>) {
        lock.withLock { pendingReleases.append(task) }
    }

    /// Stops an engine the router never installed (it was stopped meanwhile).
    /// If its release isn't confirmed in time, it is tracked like a retired
    /// engine so the coordinator's next ▶ still waits for that model to go.
    private func releaseOrTrack(_ engine: TranscriptionProvider, timeout: Duration) async {
        if !(await engine.stopAndWaitForRelease(timeout: timeout)),
           let completion = engine.releaseCompletion {
            addPendingRelease(completion)
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer, channel: AudioChannel) {
        // Forwarded while holding the lock so a switch that starts between
        // "read the engine" and "feed it" can never strand a buffer in a retired
        // engine. Engine `feed`s only enqueue, so the lock is held briefly.
        lock.lock()
        defer { lock.unlock() }
        if stopped { return }
        if isHolding {
            holdLocked(buffer, channel: channel)
            return
        }
        active?.feed(buffer, channel: channel)
    }

    func notifyVADBoundary(channel: AudioChannel) {
        let engine: TranscriptionProvider? = lock.withLock {
            if stopped { return nil }
            if isHolding {
                // Kept in order with the held audio so the new engine gets the
                // same utterance cuts the old one would have.
                held.append(.boundary(channel))
                return nil
            }
            return active
        }
        engine?.notifyVADBoundary(channel: channel)
    }

    func collectPendingFinals() -> [TranscriptUpdate] {
        let engine = lock.withLock { active }
        return engine?.collectPendingFinals() ?? []
    }

    // MARK: - Switching

    /// Swaps the engine to one built for `localeIdentifier`. Runs on the main
    /// actor because `makeEngine` is the coordinator's engine factory; the router's
    /// own state is lock-protected, so the pipeline keeps feeding meanwhile.
    /// The caller must not run two switches at once (the coordinator serializes).
    @MainActor
    func switchEngine(
        to localeIdentifier: String,
        releaseTimeout: Duration = RoutedTranscriber.releaseTimeout,
        relayDrainGrace: Duration = RoutedTranscriber.relayDrainGrace,
        makeEngine: (String, Set<AudioChannel>) async throws -> TranscriptionProvider
    ) async -> SwitchOutcome {
        let previousLocale = self.localeIdentifier
        guard !SpokenLanguage.sameLocale(previousLocale, localeIdentifier) else { return .unchanged }
        guard beginHoldingAudio() else { return .cancelled }

        let released = await retireActiveEngine(releaseTimeout: releaseTimeout, relayDrainGrace: relayDrainGrace)
        if isStopped { return .cancelled }
        guard released else {
            // Loading the next model now could leave two resident. Report it
            // and let the caller end the session honestly; audio stays held
            // (bounded) until it stops the router.
            wpError("[Router] previous engine didn't release its model; not loading \(localeIdentifier)")
            return .oldEngineNotReleased
        }

        let channels = enabledChannelsValue
        let newFailure: Error
        do {
            let engine = try await makeEngine(localeIdentifier, channels)
            if await install(engine, localeIdentifier: localeIdentifier) { return .switched }
            // Stopped while the model loaded: don't let it outlive the session.
            await releaseOrTrack(engine, timeout: releaseTimeout)
            return .cancelled
        } catch {
            newFailure = error
        }
        // The failed engine may still hold its model: track it (even if the
        // router was stopped meanwhile, so the next ▶ waits for it), and don't
        // rebuild the previous one on top of it.
        if let notReleased = newFailure as? EngineNotReleasedError {
            if let completion = notReleased.releaseCompletion { addPendingRelease(completion) }
            return isStopped ? .cancelled : .oldEngineNotReleased
        }
        if isStopped { return .cancelled }

        wpWarn("[Router] engine for \(localeIdentifier) failed to start (\(newFailure.localizedDescription)); restoring \(previousLocale)")
        do {
            let engine = try await makeEngine(previousLocale, channels)
            if await install(engine, localeIdentifier: previousLocale) {
                return .restoredPrevious(newFailure.localizedDescription)
            }
            await releaseOrTrack(engine, timeout: releaseTimeout)
            return .cancelled
        } catch {
            if let notReleased = error as? EngineNotReleasedError, let completion = notReleased.releaseCompletion {
                addPendingRelease(completion)
            }
            if isStopped { return .cancelled }
            wpError("[Router] could not restore \(previousLocale) either: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    /// Step 1: from now on audio is held here instead of reaching an engine.
    /// False once the router is stopped.
    func beginHoldingAudio() -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            isHolding = true
            droppedWhileHolding = 0
            return true
        }
    }

    /// Step 2: flush, stop and release the active engine. Returns false when
    /// the engine didn't confirm its model was released; no other model may be
    /// loaded then.
    @discardableResult
    func retireActiveEngine(
        releaseTimeout: Duration,
        relayDrainGrace: Duration = RoutedTranscriber.relayDrainGrace
    ) async -> Bool {
        let engine: TranscriptionProvider? = lock.withLock {
            let current = active
            active = nil
            return current
        }
        guard let engine else { return true }
        // Open lines become finals now, while this engine's relay is still
        // current. They are also yielded directly so they land even if the relay
        // hasn't caught up; consumers key by id, so the copy merges in place.
        for update in engine.collectPendingFinals() {
            yieldIfRunning(update)
        }
        // The relay stays current through the drain, so the last words the old
        // engine decodes on teardown (Parakeet's lookahead) are kept.
        let released = await engine.stopAndWaitForRelease(timeout: releaseTimeout)
        if !released, let completion = engine.releaseCompletion {
            // Kept so stopping the router (and the next ▶) waits for this model
            // to actually go before any other loads.
            addPendingRelease(completion)
        }
        // Then let the relay forward what the engine emitted last. It ends by
        // itself once the engine's stream finishes; the grace only bounds the
        // wait for engines whose stream stays open after stopping.
        if released, let relay = lock.withLock({ relayTask }) {
            _ = await EngineRelease.wait(for: [relay], timeout: relayDrainGrace)
        }
        let relay: Task<Void, Never>? = lock.withLock {
            generation += 1
            let relay = relayTask
            relayTask = nil
            return relay
        }
        relay?.cancel()
        return released
    }

    /// Step 4: replay held audio into `engine` in arrival order, then forward
    /// live. Returns false if the router was stopped; the caller then owns
    /// `engine` and must stop it.
    ///
    /// Not main-actor bound, so the replay (up to 2 × 30 s of audio, each feed
    /// possibly a format conversion) runs off the main thread, and it yields
    /// every few items so it never hogs a thread either.
    func install(_ engine: TranscriptionProvider, localeIdentifier: String) async -> Bool {
        let started: Bool = lock.withLock {
            guard !stopped else { return false }
            generation += 1
            relayTask?.cancel()
            relayTask = Self.makeRelay(for: engine, generation: generation, router: self)
            return true
        }
        guard started else { return false }

        // Replay in batches outside the lock so the pipeline isn't blocked while
        // seconds of audio are pushed in; whatever arrives meanwhile is held
        // behind the batch and goes out in the next round, keeping order.
        while true {
            switch takeHeldBatchOrGoLive(engine, localeIdentifier: localeIdentifier) {
            case .stopped:
                return false
            case .live(let dropped):
                if dropped > 0 {
                    wpWarn("[Router] dropped \(dropped) held audio buffer(s) while switching engines (over \(Int(maxHeldSecondsPerChannel)) s per channel)")
                }
                return true
            case .replay(let batch):
                for (index, item) in batch.enumerated() {
                    switch item {
                    case .audio(let buffer, let channel, _):
                        engine.feed(buffer, channel: channel)
                    case .boundary(let channel):
                        engine.notifyVADBoundary(channel: channel)
                    }
                    if index % Self.replayYieldInterval == Self.replayYieldInterval - 1 {
                        await Task.yield()
                    }
                }
            }
        }
    }

    static let replayYieldInterval = 50

    private enum InstallStep {
        case stopped
        case live(dropped: Int)
        case replay([HeldItem])
    }

    /// One locked step of `install`: hand out what is held, or — when nothing
    /// is left — make `engine` active and stop holding.
    private func takeHeldBatchOrGoLive(_ engine: TranscriptionProvider, localeIdentifier: String) -> InstallStep {
        lock.withLock { () -> InstallStep in
            if stopped { return .stopped }
            if held.isEmpty {
                active = engine
                activeLocale = localeIdentifier
                isHolding = false
                let dropped = droppedWhileHolding
                droppedWhileHolding = 0
                return .live(dropped: dropped)
            }
            let batch = held
            held.removeAll()
            heldSeconds.removeAll()
            return .replay(batch)
        }
    }

    // MARK: - Private

    /// Capture hands every frame over in a freshly allocated buffer (the
    /// converters allocate per call, and `AudioFrameCoalescer` gives up ownership
    /// of what it returns), so holding a reference is safe without a copy.
    private func holdLocked(_ buffer: AVAudioPCMBuffer, channel: AudioChannel) {
        let rate = buffer.format.sampleRate
        let seconds = rate > 0 ? Double(buffer.frameLength) / rate : 0
        held.append(.audio(buffer, channel, seconds: seconds))
        heldSeconds[channel, default: 0] += seconds
        var dropped = false
        while heldSeconds[channel, default: 0] > maxHeldSecondsPerChannel,
              let oldest = held.firstIndex(where: { $0.isAudio && $0.channel == channel }),
              case .audio(_, _, let oldestSeconds) = held[oldest] {
            heldSeconds[channel, default: 0] -= oldestSeconds
            held.remove(at: oldest)
            droppedWhileHolding += 1
            dropped = true
        }
        // A boundary ahead of this channel's oldest kept audio cuts nothing the
        // new engine will hear; dropping them keeps the queue bounded too.
        if dropped, let firstAudio = held.firstIndex(where: { $0.isAudio && $0.channel == channel }) {
            held = held.enumerated()
                .filter { $0.offset >= firstAudio || $0.element.isAudio || $0.element.channel != channel }
                .map(\.element)
        }
    }

    private func yieldIfRunning(_ update: TranscriptUpdate) {
        lock.withLock {
            guard !stopped else { return }
            continuation.yield(update)
        }
    }

    /// Forwards `update` if `generation` is still current. False ends the relay.
    fileprivate func forward(_ update: TranscriptUpdate, generation: Int) -> Bool {
        lock.withLock {
            guard !stopped, generation == self.generation else { return false }
            continuation.yield(update)
            return true
        }
    }

    /// Relays one engine's updates into the router's single stream. Holds the
    /// engine's stream, not the engine, so a retired engine can deinit.
    private static func makeRelay(
        for engine: TranscriptionProvider,
        generation: Int,
        router: RoutedTranscriber
    ) -> Task<Void, Never> {
        let stream = engine.transcripts
        return Task.detached { [weak router] in
            for await update in stream {
                guard let router, router.forward(update, generation: generation) else { return }
            }
        }
    }

    deinit {
        relayTask?.cancel()
        active?.stop()
        continuation.finish()
    }
}

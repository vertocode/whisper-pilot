import AVFoundation
import FluidAudio
import Foundation

/// Streaming transcription via FluidAudio's Parakeet Unified 0.6B CoreML engine
/// (FastConformer-RNNT, int8 encoder on the Neural Engine). One
/// `StreamingUnifiedAsrManager` per channel — independent actors with independent
/// rolling buffers, so mic and system audio never share decoder state.
///
/// Versus the Apple engines (`SpeechAnalyzerTranscriber` / `AppleSpeechTranscriber`):
/// - Meaningfully lower WER — 1.79% aggregate on LibriSpeech test-clean with
///   punctuation and capitalization, the same accuracy class as the server-side
///   ASR behind Meet/Teams captions. This engine exists purely for transcript
///   quality; the Apple paths remain as fallbacks.
/// - True streaming: ~2 s theoretical latency (1.04 s chunk + 1.04 s right
///   context), stable partials, no task-restart machinery, no silence-timeout
///   failure mode, designed to run for hours.
/// - English-only. The coordinator only selects this engine for English locales.
///
/// The engine emits one continuous token stream per channel with per-token audio
/// timings; `TranscriptStreamSegmenter` turns that stream into utterance-sized
/// segments (pause-based cuts on the decoder's own timings). Models (~600 MB)
/// auto-download from Hugging Face on first use and are cached under
/// Application Support/FluidAudio.
final class ParakeetTranscriber: TranscriptionProvider, @unchecked Sendable {
    let transcripts: AsyncStream<TranscriptUpdate>
    private let continuation: AsyncStream<TranscriptUpdate>.Continuation
    /// User-visible status reporting (model download progress). Called on
    /// arbitrary threads; the coordinator hops to the main actor.
    private let statusNote: @Sendable (String) -> Void

    private let mutex = NSLock()
    private var pipes: [AudioChannel: Pipe] = [:]
    private var isStopped = false
    /// Pumps of pipes already stopped; each holds its models until it ends.
    private var retiredPumps: [Task<Void, Never>] = []

    init(statusNote: @escaping @Sendable (String) -> Void = { _ in }) {
        self.statusNote = statusNote
        var captured: AsyncStream<TranscriptUpdate>.Continuation!
        self.transcripts = AsyncStream(bufferingPolicy: .bufferingNewest(256)) { c in captured = c }
        self.continuation = captured
    }

    func start(enabledChannels: Set<AudioChannel>) async throws {
        wpInfo("Parakeet.start (channels=\(enabledChannels))")

        // Build sequentially: the first manager's load triggers the one-time
        // model download; the second then loads from the same cache instead of
        // racing a duplicate download of the same ~600 MB bundle.
        var built: [AudioChannel: Pipe] = [:]
        do {
            for channel in [AudioChannel.system, .microphone] where enabledChannels.contains(channel) {
                built[channel] = try await Pipe.make(
                    channel: channel,
                    sink: continuation,
                    statusNote: statusNote
                )
            }
        } catch {
            // If the second channel's build throws, the first pipe is already
            // pumping and holds its multi-hundred-MB ASR manager alive — finish
            // it before propagating or it leaks for the app's lifetime.
            for pipe in built.values { pipe.finish() }
            throw error
        }

        let stopped: Bool = mutex.withLock {
            if !isStopped {
                for (channel, pipe) in built { pipes[channel] = pipe }
            }
            return isStopped
        }
        if stopped {
            for pipe in built.values { pipe.finish() }
            return
        }
        wpInfo("Parakeet: channel pipes ready (\(built.keys.map(String.init(describing:)).sorted()))")
    }

    func stop() {
        _ = detachAndFinishPipes()
    }

    /// Extra wait after a release timeout, once the pumps were told to abandon
    /// their backlog. Teardown then only decodes the lookahead already appended.
    static let forcedReleaseTimeout: Duration = .seconds(3)

    /// Stops, then waits for each channel's pump to run its teardown
    /// (`manager.finish()` + `cleanup()`), which is when the ASR models are
    /// actually let go. Used by a live language switch so the next engine's model
    /// never loads while this one's is still in memory.
    ///
    /// A pump drains its whole input queue before teardown. Under heavy CPU load
    /// that backlog can outlast `timeout`; the pumps are then cancelled, which
    /// abandons the undecoded backlog (its audio is lost; the alternative is two
    /// models resident) and goes straight to teardown, and the wait repeats.
    /// Returns false only if even that didn't finish in time.
    @discardableResult
    func stopAndWaitForRelease(timeout: Duration) async -> Bool {
        let detached = detachAndFinishPipes()
        let pumps = detached.compactMap(\.pumpCompletion)
        if await EngineRelease.wait(for: pumps, timeout: timeout) {
            wpInfo("Parakeet: models released")
            // Every producer is done: end the stream so a relay reading it
            // drains what is buffered and then ends instead of waiting.
            continuation.finish()
            return true
        }
        wpWarn("Parakeet: models not released within \(timeout) — abandoning the undecoded backlog")
        for pipe in detached { pipe.abandonBacklog() }
        if await EngineRelease.wait(for: pumps, timeout: Self.forcedReleaseTimeout) {
            wpInfo("Parakeet: models released after abandoning the backlog")
            continuation.finish()
            return true
        }
        wpError("Parakeet: models still not released after abandoning the backlog")
        return false
    }

    // MARK: - Model cache (download without loading)

    /// Where FluidAudio caches models by default — the same base
    /// `StreamingUnifiedAsrManager.loadModels(progressHandler:)` uses when no
    /// directory is given, which is how `Pipe.make` calls it.
    private static var modelsBaseDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// The streaming encoder bundle for the configuration `Pipe.make` uses
    /// (`StreamingUnifiedAsrManager()` defaults: int8 encoder, default context).
    private static var encoderFileName: String {
        ModelNames.ParakeetUnified.streamingEncoderFile(
            precision: .int8, contextSuffix: UnifiedConfig().contextSuffix)
    }

    /// True when the model is in the local cache, i.e. `start` won't download.
    /// Same file check FluidAudio's own loader makes before deciding to download.
    static func isModelCached() -> Bool {
        let encoder = modelsBaseDirectory
            .appendingPathComponent(Repo.parakeetUnified.folderName, isDirectory: true)
            .appendingPathComponent(encoderFileName)
        return FileManager.default.fileExists(atPath: encoder.path)
    }

    /// Downloads the model into the cache if missing, without loading it — no
    /// model becomes resident. Lets a live switch to English fetch the ~600 MB
    /// bundle while the current engine keeps transcribing.
    static func downloadModelIfNeeded(statusNote: @escaping @Sendable (String) -> Void) async throws {
        guard !isModelCached() else { return }
        wpInfo("Parakeet: model not cached — downloading without loading")
        let milestones = ProgressMilestones()
        try await ModelHub.download(
            Repo.parakeetUnified,
            to: modelsBaseDirectory,
            additionalModelNames: [encoderFileName],
            progressHandler: { progress in
                let quarter = Int(progress.fractionCompleted * 4)
                if milestones.shouldAnnounce(quarter) {
                    let percent = Int(progress.fractionCompleted * 100)
                    statusNote("⬇️ Downloading the high-accuracy speech model (one-time, ~600 MB) — \(percent)%")
                }
            }
        )
        guard isModelCached() else {
            throw TranscriberError.unavailable("en (Parakeet model download incomplete)")
        }
        wpInfo("Parakeet: model downloaded")
    }

    private func detachAndFinishPipes() -> [Pipe] {
        mutex.lock()
        isStopped = true
        let current = Array(pipes.values)
        pipes.removeAll()
        mutex.unlock()
        for pipe in current { pipe.finish() }
        let pumps = current.compactMap(\.pumpCompletion)
        mutex.withLock { retiredPumps += pumps }
        wpInfo("Parakeet: stopped")
        return current
    }

    /// Ends once every stopped pipe's pump has run its teardown (models freed).
    var releaseCompletion: Task<Void, Never>? {
        let pumps = mutex.withLock { retiredPumps }
        guard !pumps.isEmpty else { return nil }
        return Task.detached { for pump in pumps { await pump.value } }
    }

    func feed(_ buffer: AVAudioPCMBuffer, channel: AudioChannel) {
        mutex.lock()
        let pipe = pipes[channel]
        mutex.unlock()
        pipe?.feed(buffer)
    }

    /// The segmenter cuts on the decoder's own token timings (pause detection),
    /// which is more reliable than the energy VAD's estimate — its boundary
    /// events are advisory here, same as for `SpeechAnalyzerTranscriber`.
    func notifyVADBoundary(channel: AudioChannel) {}

    func collectPendingFinals() -> [TranscriptUpdate] {
        mutex.lock()
        let current = pipes
        mutex.unlock()
        return current.values.compactMap { $0.takePendingFinal() }
    }

    deinit {
        // Dropping the transcriber without an explicit `stop()` must still end
        // the channel pumps — each holds its ASR manager alive until finished.
        for pipe in pipes.values { pipe.finish() }
        continuation.finish()
    }
}

/// One channel's engine + pump: an input stream of canonical 16 kHz mono buffers
/// consumed by a single task that feeds the ASR actor, drains decoded token
/// timings into the segmenter, and emits `TranscriptUpdate`s.
private final class Pipe: @unchecked Sendable {
    let channel: AudioChannel
    private let manager: StreamingUnifiedAsrManager
    private let inputContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation
    private let sink: AsyncStream<TranscriptUpdate>.Continuation
    private let statusNote: @Sendable (String) -> Void

    private let mutex = NSLock()
    private let segmenter = TranscriptStreamSegmenter()
    private var isFinished = false
    /// Seconds of audio appended to the engine so far. The decoded frontier
    /// trails this by the engine's chunk + right-context lookahead.
    private var appendedSeconds: TimeInterval = 0
    private let lookaheadSeconds: TimeInterval
    private var lastVolatileText = ""
    private var consecutiveErrors = 0
    private static let maxConsecutiveErrors = 20
    /// The pump task; it ends after the engine's teardown, so awaiting it is
    /// how a caller knows the models are gone.
    private var pumpTask: Task<Void, Never>?
    var pumpCompletion: Task<Void, Never>? { mutex.withLock { pumpTask } }

    static func make(
        channel: AudioChannel,
        sink: AsyncStream<TranscriptUpdate>.Continuation,
        statusNote: @escaping @Sendable (String) -> Void
    ) async throws -> Pipe {
        let manager = StreamingUnifiedAsrManager()

        // Progress notes only at coarse milestones — this fires only on the
        // first-ever launch (or after the user clears the cache).
        let milestones = ProgressMilestones()
        try await manager.loadModels(progressHandler: { progress in
            let quarter = Int(progress.fractionCompleted * 4)
            if milestones.shouldAnnounce(quarter) {
                let percent = Int(progress.fractionCompleted * 100)
                statusNote("⬇️ Downloading the high-accuracy speech model (one-time, ~600 MB) — \(percent)%")
            }
        })
        wpInfo("Parakeet.\(channel): models loaded (\(await manager.displayName))")

        let (inputStream, inputContinuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(
            bufferingPolicy: .bufferingNewest(2048)
        )
        let engineConfig = await manager.config
        let pipe = Pipe(
            channel: channel,
            manager: manager,
            inputContinuation: inputContinuation,
            sink: sink,
            statusNote: statusNote,
            lookaheadSeconds: Double(engineConfig.chunkSamples + engineConfig.rightSamples) / 16_000.0
        )
        pipe.startPump(input: inputStream)
        return pipe
    }

    private init(
        channel: AudioChannel,
        manager: StreamingUnifiedAsrManager,
        inputContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation,
        sink: AsyncStream<TranscriptUpdate>.Continuation,
        statusNote: @escaping @Sendable (String) -> Void,
        lookaheadSeconds: TimeInterval
    ) {
        self.channel = channel
        self.manager = manager
        self.inputContinuation = inputContinuation
        self.sink = sink
        self.statusNote = statusNote
        self.lookaheadSeconds = lookaheadSeconds
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        mutex.lock()
        if isFinished { mutex.unlock(); return }
        mutex.unlock()
        if case .dropped(let evicted) = inputContinuation.yield(buffer) {
            AudioDropMonitor.shared.recordDrop(stage: "Parakeet.\(channel).input", buffer: evicted)
        }
    }

    func finish() {
        mutex.lock()
        if isFinished { mutex.unlock(); return }
        isFinished = true
        mutex.unlock()
        inputContinuation.finish()
    }

    /// Release-timeout path: stop decoding the queued input and go straight to
    /// teardown, which still runs `manager.finish()` (only the audio already
    /// appended) and `cleanup()`, so the models are let go.
    func abandonBacklog() {
        finish()
        let task = mutex.withLock { pumpTask }
        task?.cancel()
    }

    /// Pre-prompt synthetic flush — same contract as the Apple transcribers:
    /// emit the in-progress utterance as `isFinal=true` so final-gated consumers
    /// (AI context, transcript.md) ingest it now; the segmenter keeps the
    /// segment open, and later emissions under the same id merge in place.
    func takePendingFinal() -> TranscriptUpdate? {
        mutex.lock()
        let pending = segmenter.takePendingFinal()
        mutex.unlock()
        guard let pending else { return nil }
        let update = TranscriptUpdate(
            id: pending.segmentId,
            text: pending.text,
            isFinal: true,
            channel: channel,
            timestamp: Date()
        )
        sink.yield(update)
        wpInfo("Parakeet.\(channel) flushed synthetic FINAL (\(pending.text.count) chars)")
        return update
    }

    private func startPump(input: AsyncStream<AVAudioPCMBuffer>) {
        let task = Task.detached { [weak self, channel] in
            guard let self else { return }
            var buffersFed = 0
            for await buffer in input {
                // Cancelled by `abandonBacklog`: skip the queued audio.
                if Task.isCancelled { break }
                buffersFed += 1
                if buffersFed == 1 {
                    wpInfo("Parakeet.\(channel) FIRST buffer (frames=\(buffer.frameLength))")
                }
                do {
                    let started = ContinuousClock.now
                    try await self.manager.appendAudio(buffer)
                    try await self.manager.processBufferedAudio()
                    let took = ContinuousClock.now - started
                    if took >= .seconds(1) {
                        wpWarn("Parakeet.\(channel) slow decode: \(took) for \(buffer.frameLength) frames — transcript will lag (CPU contention?)")
                    }
                    self.mutex.withLock {
                        self.appendedSeconds += buffer.format.sampleRate > 0
                            ? Double(buffer.frameLength) / buffer.format.sampleRate
                            : 0
                        self.consecutiveErrors = 0
                    }
                    let timings = await self.manager.consumeTokenTimings()
                    self.absorbAndEmit(timings)
                } catch {
                    let failures: Int = self.mutex.withLock {
                        self.consecutiveErrors += 1
                        return self.consecutiveErrors
                    }
                    wpError("Parakeet.\(channel) processing error (#\(failures)): \(error.localizedDescription)")
                    if failures >= Self.maxConsecutiveErrors {
                        wpError("Parakeet.\(channel) too many consecutive errors — stopping this channel")
                        ErrorReporter.offer(kind: "parakeet-stopped", title: "High-accuracy transcription stopped after repeated errors",
                                            detail: "High-accuracy transcription stopped after repeated errors: \(error.localizedDescription)")
                        // The other channel keeps running, so without a visible
                        // note this failure is indistinguishable from "the other
                        // side just went quiet".
                        let who = channel == .system ? "the other party (system audio)" : "your microphone"
                        self.statusNote("⚠️ High-accuracy transcription for \(who) hit repeated errors and stopped. Press Stop, then Play, to restart it.")
                        break
                    }
                }
            }

            // Teardown: flush the engine's remaining lookahead audio, then close
            // whatever utterance is still open so the last words the user heard
            // on screen also land in context / transcript.md.
            do {
                _ = try await self.manager.finish()
                let tail = await self.manager.consumeTokenTimings()
                self.absorbAndEmit(tail, decodedEverything: true)
            } catch {
                wpWarn("Parakeet.\(channel) finish threw: \(error.localizedDescription)")
            }
            let final = self.mutex.withLock { self.segmenter.finish() }
            if let final { self.emitFinal(final) }
            await self.manager.cleanup()
            wpInfo("Parakeet.\(channel) pump ended after \(buffersFed) buffers")
        }
        mutex.withLock { pumpTask = task }
    }

    private func absorbAndEmit(_ timings: [TokenTiming], decodedEverything: Bool = false) {
        mutex.lock()
        let tokens = timings.map {
            StreamToken(piece: $0.token, startTime: $0.startTime, endTime: $0.endTime)
        }
        var finals = segmenter.absorb(tokens)
        // Idle cut runs against the decoded frontier: everything appended minus
        // the engine's fixed lookahead (all of it is decoded after finish()).
        let decodedThrough = decodedEverything ? appendedSeconds : appendedSeconds - lookaheadSeconds
        if let idle = segmenter.tick(decodedThrough: decodedThrough) {
            finals.append(idle)
        }
        let volatileText = segmenter.currentText
        let volatileChanged = volatileText != lastVolatileText && !volatileText.isEmpty
        if volatileChanged { lastVolatileText = volatileText }
        if !finals.isEmpty && volatileText.isEmpty { lastVolatileText = "" }
        let volatileId = segmenter.segmentId
        mutex.unlock()

        for final in finals { emitFinal(final) }
        if volatileChanged {
            sink.yield(TranscriptUpdate(
                id: volatileId,
                text: volatileText,
                isFinal: false,
                channel: channel,
                timestamp: Date()
            ))
        }
    }

    private func emitFinal(_ final: SegmenterFinal) {
        sink.yield(TranscriptUpdate(
            id: final.segmentId,
            text: final.text,
            isFinal: true,
            channel: channel,
            timestamp: Date()
        ))
        wpInfo("Parakeet.\(channel) FINAL (\(final.text.count) chars)")
    }
}

/// Thread-safe "announce each milestone once" latch for download progress.
private final class ProgressMilestones: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1

    func shouldAnnounce(_ milestone: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard milestone > last else { return false }
        last = milestone
        return true
    }
}

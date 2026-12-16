import AVFoundation
import Foundation
@testable import WhisperPilot

/// Shared, ordered record of what fake engines and factories were asked to do.
private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    var all: [String] { lock.withLock { entries } }
    func index(of entry: String) -> Int? { all.firstIndex(of: entry) }
}

/// Minimal engine: records start/stop and every fed buffer's marker (its first sample).
/// `releases: false` simulates an engine whose model is still resident when the
/// release wait gives up. `tailOnRelease` is emitted during the release wait,
/// like a decoder's last words on teardown.
private final class FakeEngine: TranscriptionProvider, @unchecked Sendable {
    let name: String
    let transcripts: AsyncStream<TranscriptUpdate>
    private let continuation: AsyncStream<TranscriptUpdate>.Continuation
    private let log: CallLog
    private let releases: Bool
    private let tailOnRelease: String?
    private let lock = NSLock()
    private var fedMarkers: [(Int, AudioChannel)] = []
    private var eventLog: [String] = []
    private var pendingFinal: TranscriptUpdate?

    init(_ name: String, log: CallLog, releases: Bool = true, tailOnRelease: String? = nil) {
        self.name = name
        self.log = log
        self.releases = releases
        self.tailOnRelease = tailOnRelease
        let (stream, sink) = AsyncStream<TranscriptUpdate>.makeStream()
        self.transcripts = stream
        self.continuation = sink
    }

    var fed: [Int] { lock.withLock { fedMarkers.map(\.0) } }
    /// Feeds ("a<marker>") and VAD boundaries ("b") in the order they arrived,
    /// suffixed with the channel ("/s" system, "/m" microphone).
    var events: [String] { lock.withLock { eventLog } }
    func fed(on channel: AudioChannel) -> [Int] { lock.withLock { fedMarkers.filter { $0.1 == channel }.map(\.0) } }
    func setPendingFinal(_ update: TranscriptUpdate) { lock.withLock { pendingFinal = update } }
    func emit(_ text: String, isFinal: Bool = true) {
        continuation.yield(TranscriptUpdate(id: UUID(), text: text, isFinal: isFinal, channel: .system, timestamp: Date()))
    }

    func start(enabledChannels: Set<AudioChannel>) async throws { log.add("\(name).start") }
    func stop() {
        log.add("\(name).stop")
        // Like the real engines once released: no more output, stream ends.
        if releases { continuation.finish() }
    }
    func stopAndWaitForRelease(timeout: Duration) async -> Bool {
        if let tailOnRelease {
            continuation.yield(TranscriptUpdate(id: UUID(), text: tailOnRelease, isFinal: true, channel: .system, timestamp: Date()))
        }
        stop()
        log.add("\(name).released=\(releases)")
        return releases
    }
    func feed(_ buffer: AVAudioPCMBuffer, channel: AudioChannel) {
        let marker = Int(buffer.floatChannelData?[0][0] ?? -1)
        lock.withLock {
            fedMarkers.append((marker, channel))
            eventLog.append("a\(marker)/\(channel == .system ? "s" : "m")")
        }
    }
    func notifyVADBoundary(channel: AudioChannel) {
        lock.withLock { eventLog.append("b/\(channel == .system ? "s" : "m")") }
    }
    func collectPendingFinals() -> [TranscriptUpdate] {
        let pending: TranscriptUpdate? = lock.withLock {
            let value = pendingFinal
            pendingFinal = nil
            return value
        }
        guard let pending else { return [] }
        continuation.yield(pending)
        return [pending]
    }
}

/// Collects the router's output stream.
private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    func add(_ text: String) { lock.withLock { texts.append(text) } }
    var all: [String] { lock.withLock { texts } }
}

extension SmokeTestRunner {
    /// 100 ms of 16 kHz mono audio whose first sample is `marker`.
    fileprivate static func markedBuffer(_ marker: Int) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        buffer.frameLength = 1_600
        buffer.floatChannelData![0][0] = Float(marker)
        return buffer
    }

    /// Polls `condition` for up to ~1 s (relays deliver asynchronously).
    fileprivate static func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @MainActor
    static func runSpokenLanguageSuite() async {
        await suite("Meeting language: PT/EN mapping") {
            await expect(SpokenLanguage(localeIdentifier: "pt-BR") == .portuguese, "pt-BR is Portuguese")
            await expect(SpokenLanguage(localeIdentifier: "pt_PT") == .portuguese, "pt_PT (underscore) is Portuguese")
            await expect(SpokenLanguage(localeIdentifier: "PT") == .portuguese, "bare PT is Portuguese")
            await expect(SpokenLanguage(localeIdentifier: "en-US") == .english, "en-US is English")
            await expect(SpokenLanguage(localeIdentifier: "en_GB") == .english, "en_GB is English")
            await expect(SpokenLanguage(localeIdentifier: "es-ES") == nil, "Spanish is neither")
            await expect(SpokenLanguage(localeIdentifier: "fr") == nil, "French is neither")
            await expect(SpokenLanguage(localeIdentifier: "") == nil, "empty is neither")

            await expect(SpokenLanguage.portuguese.localeIdentifier(preservingRegionFrom: "pt-PT") == "pt-PT", "pt-PT is kept when picking PT")
            await expect(SpokenLanguage.portuguese.localeIdentifier(preservingRegionFrom: "pt-BR") == "pt-BR", "pt-BR is kept")
            await expect(SpokenLanguage.portuguese.localeIdentifier(preservingRegionFrom: "en-GB") == "pt-BR", "from English → pt-BR")
            await expect(SpokenLanguage.portuguese.localeIdentifier(preservingRegionFrom: "pt") == "pt-BR", "region-less pt → pt-BR")
            await expect(SpokenLanguage.portuguese.localeIdentifier(preservingRegionFrom: "es-ES") == "pt-BR", "from Spanish → pt-BR")
            await expect(SpokenLanguage.english.localeIdentifier(preservingRegionFrom: "en-GB") == "en-GB", "en-GB is kept when picking EN")
            await expect(SpokenLanguage.english.localeIdentifier(preservingRegionFrom: "en_US") == "en_US", "an existing en_US setting is left alone")
            await expect(SpokenLanguage.english.localeIdentifier(preservingRegionFrom: "pt-PT") == "en-US", "from Portuguese → en-US")
            await expect(SpokenLanguage.english.localeIdentifier(preservingRegionFrom: "en-Latn") == "en-US", "a script is not a region")
            await expect(SpokenLanguage.english.localeIdentifier(preservingRegionFrom: "fr-FR") == "en-US", "from French → en-US")

            await expect(SpokenLanguage.sameLocale("en_US", "en-us"), "same locale ignores case and separator")
            await expect(!SpokenLanguage.sameLocale("en-US", "en-GB"), "different regions are different locales")
            await expect(SpokenLanguage.portuguese.shortLabel == "PT" && SpokenLanguage.english.shortLabel == "EN", "selector labels")
        }

        await suite("Meeting language: live engine switch") {
            let log = CallLog()
            let output = OutputBox()
            let e1 = FakeEngine("E1", log: log)
            let router = RoutedTranscriber(engine: e1, localeIdentifier: "en-US", enabledChannels: [.system, .microphone])
            let reader = Task.detached {
                for await update in router.transcripts { output.add(update.text) }
            }

            router.feed(markedBuffer(1), channel: .system)
            await expect(e1.fed == [1], "audio goes to the active engine")
            e1.emit("hello")
            await expect(await eventually { output.all.contains("hello") }, "active engine's updates reach the router stream")

            e1.setPendingFinal(TranscriptUpdate(id: UUID(), text: "open line", isFinal: true, channel: .system, timestamp: Date()))
            var e2: FakeEngine?
            let outcome = await router.switchEngine(to: "pt-BR") { locale, channels in
                log.add("make(\(locale))")
                // The pipeline keeps feeding while the new model loads.
                router.feed(markedBuffer(2), channel: .system)
                router.feed(markedBuffer(3), channel: .microphone)
                router.feed(markedBuffer(4), channel: .system)
                let engine = FakeEngine("E2", log: log)
                try await engine.start(enabledChannels: channels)
                e2 = engine
                return engine
            }
            if case .switched = outcome {
                await expect(true, "switch succeeded")
            } else {
                await expect(false, "switch should succeed (got \(outcome))")
            }
            let order = log.all
            if let stop = log.index(of: "E1.stop"), let make = log.index(of: "make(pt-BR)"), let start = log.index(of: "E2.start") {
                await expect(stop < make && make < start, "old engine stops before the new one is built (\(order))")
            } else {
                await expect(false, "missing calls in \(order)")
            }
            await expect(e1.fed == [1], "the old engine gets no audio once the switch begins")
            await expect(e2?.fed == [2, 3, 4], "held audio is replayed to the new engine in order (got \(String(describing: e2?.fed)))")
            await expect(e2?.fed(on: .system) == [2, 4] && e2?.fed(on: .microphone) == [3], "per-channel order kept")
            await expect(router.localeIdentifier == "pt-BR", "router reports the new locale")
            await expect(!router.isSwitching, "live forwarding resumed")
            await expect(await eventually { output.all.contains("open line") }, "the old engine's open line was flushed as a final")

            router.feed(markedBuffer(5), channel: .system)
            await expect(e2?.fed.last == 5, "new audio goes straight to the new engine")

            e1.emit("late from old")
            e2?.emit("olá")
            await expect(await eventually { output.all.contains("olá") }, "new engine's updates reach the router stream")
            try? await Task.sleep(for: .milliseconds(50))
            await expect(!output.all.contains("late from old"), "updates from the replaced engine are ignored")

            let same = await router.switchEngine(to: "pt_br") { _, _ in
                log.add("unexpected make")
                return FakeEngine("X", log: log)
            }
            if case .unchanged = same {
                await expect(!log.all.contains("unexpected make"), "switching to the current locale does nothing")
            } else {
                await expect(false, "same-locale switch should be a no-op (got \(same))")
            }

            router.stop()
            await expect(log.all.contains("E2.stop"), "stop releases the active engine")
            router.feed(markedBuffer(6), channel: .system)
            await expect(e2?.fed.last == 5, "nothing is fed after stop")
            _ = await reader.value
            await expect(true, "router stream finishes on stop")
        }

        await suite("Meeting language: failed switch restores the previous engine") {
            let log = CallLog()
            let e1 = FakeEngine("E1", log: log)
            let router = RoutedTranscriber(engine: e1, localeIdentifier: "en-US", enabledChannels: [.system])
            _ = router.beginHoldingAudio()
            router.feed(markedBuffer(7), channel: .system)
            var restored: FakeEngine?
            struct NoPermission: Error {}
            // beginHoldingAudio above simulates audio held from the start of a switch.
            let outcome = await router.switchEngine(to: "pt-BR") { locale, _ in
                log.add("make(\(locale))")
                if locale == "pt-BR" { throw NoPermission() }
                let engine = FakeEngine("E1b", log: log)
                restored = engine
                return engine
            }
            if case .restoredPrevious = outcome {
                await expect(true, "failure reports restoredPrevious")
            } else {
                await expect(false, "expected restoredPrevious (got \(outcome))")
            }
            await expect(router.localeIdentifier == "en-US", "still transcribing in the previous language")
            await expect(restored?.fed == [7], "held audio went to the restored engine")
            await expect(log.all == ["E1.stop", "E1.released=true", "make(pt-BR)", "make(en-US)"], "one model at a time (\(log.all))")
            router.stop()
        }

        await suite("Meeting language: stop during a switch releases the new engine") {
            let log = CallLog()
            let router = RoutedTranscriber(engine: FakeEngine("E1", log: log), localeIdentifier: "pt-BR", enabledChannels: [.system])
            let outcome = await router.switchEngine(to: "en-US") { _, _ in
                router.stop()   // Stop pressed while the model loads
                return FakeEngine("E2", log: log)
            }
            if case .cancelled = outcome {
                await expect(true, "switch reports cancelled")
            } else {
                await expect(false, "expected cancelled (got \(outcome))")
            }
            await expect(log.all.contains("E2.stop"), "the engine built during the switch is stopped, not resurrected")
            await expect(router.isStopped, "router stays stopped")
        }

        await suite("Meeting language: held audio is bounded") {
            let log = CallLog()
            let router = RoutedTranscriber(
                engine: FakeEngine("E1", log: log), localeIdentifier: "en-US",
                enabledChannels: [.system, .microphone], maxHeldSecondsPerChannel: 0.25
            )
            _ = router.beginHoldingAudio()
            for marker in 1...5 { router.feed(markedBuffer(marker), channel: .system) }
            router.feed(markedBuffer(9), channel: .microphone)
            await router.retireActiveEngine(releaseTimeout: .seconds(1))
            let e2 = FakeEngine("E2", log: log)
            await expect(router.install(e2, localeIdentifier: "pt-BR"), "install succeeds")
            await expect(e2.fed(on: .system) == [4, 5], "only the newest 0.25 s per channel is kept (got \(e2.fed(on: .system)))")
            await expect(e2.fed(on: .microphone) == [9], "the other channel isn't affected by one channel's overflow")
            router.stop()
        }

        await suite("Meeting language: unreleased old engine blocks the new model") {
            let log = CallLog()
            let stuck = FakeEngine("E1", log: log, releases: false)
            let router = RoutedTranscriber(engine: stuck, localeIdentifier: "pt-BR", enabledChannels: [.system])
            let outcome = await router.switchEngine(to: "en-US", releaseTimeout: .milliseconds(10)) { locale, _ in
                log.add("make(\(locale))")
                return FakeEngine("E2", log: log)
            }
            if case .oldEngineNotReleased = outcome {
                await expect(true, "switch reports the old engine wasn't released")
            } else {
                await expect(false, "expected oldEngineNotReleased (got \(outcome))")
            }
            await expect(!log.all.contains { $0.hasPrefix("make(") }, "no engine is built while the old one may be resident (\(log.all))")
            await expect(log.all == ["E1.stop", "E1.released=false"], "only the old engine's stop ran (\(log.all))")
            router.feed(markedBuffer(1), channel: .system)
            await expect(stuck.fed.isEmpty, "the unreleased engine gets no more audio")
            router.stop()
            await expect(router.isStopped, "the caller can still stop the router cleanly")
        }

        await suite("Meeting language: held VAD boundaries replay in order") {
            let log = CallLog()
            let router = RoutedTranscriber(engine: FakeEngine("E1", log: log), localeIdentifier: "pt-BR", enabledChannels: [.system, .microphone])
            var e2: FakeEngine?
            let outcome = await router.switchEngine(to: "en-US") { _, _ in
                router.feed(markedBuffer(1), channel: .system)
                router.notifyVADBoundary(channel: .system)
                router.feed(markedBuffer(2), channel: .microphone)
                router.feed(markedBuffer(3), channel: .system)
                router.notifyVADBoundary(channel: .microphone)
                let engine = FakeEngine("E2", log: log)
                e2 = engine
                return engine
            }
            if case .switched = outcome {
                await expect(true, "switch succeeded")
            } else {
                await expect(false, "switch should succeed (got \(outcome))")
            }
            await expect(e2?.events == ["a1/s", "b/s", "a2/m", "a3/s", "b/m"],
                         "audio and boundaries reach the new engine in arrival order (got \(String(describing: e2?.events)))")
            router.notifyVADBoundary(channel: .system)
            await expect(e2?.events.last == "b/s", "boundaries go straight to the engine after the switch")
            router.stop()
        }

        await suite("Meeting language: overflow drops stale held boundaries") {
            let log = CallLog()
            let router = RoutedTranscriber(
                engine: FakeEngine("E1", log: log), localeIdentifier: "en-US",
                enabledChannels: [.system], maxHeldSecondsPerChannel: 0.25
            )
            _ = router.beginHoldingAudio()
            router.feed(markedBuffer(1), channel: .system)
            router.notifyVADBoundary(channel: .system)
            router.feed(markedBuffer(2), channel: .system)
            router.notifyVADBoundary(channel: .system)
            router.feed(markedBuffer(3), channel: .system)
            router.feed(markedBuffer(4), channel: .system)   // drops 1, then 2; their boundaries go too
            await router.retireActiveEngine(releaseTimeout: .seconds(1))
            let e2 = FakeEngine("E2", log: log)
            await expect(router.install(e2, localeIdentifier: "pt-BR"), "install succeeds")
            await expect(e2.events == ["a3/s", "a4/s"], "no boundary is left ahead of the oldest kept audio (got \(e2.events))")
            router.stop()
        }

        await suite("Meeting language: old engine's trailing words are kept") {
            let log = CallLog()
            let output = OutputBox()
            let e1 = FakeEngine("E1", log: log, tailOnRelease: "last words")
            let router = RoutedTranscriber(engine: e1, localeIdentifier: "en-US", enabledChannels: [.system])
            let reader = Task.detached {
                for await update in router.transcripts { output.add(update.text) }
            }
            let started = ContinuousClock.now
            _ = await router.switchEngine(to: "pt-BR") { _, _ in FakeEngine("E2", log: log) }
            let took = ContinuousClock.now - started
            await expect(await eventually { output.all.contains("last words") }, "output emitted while the old engine released reaches the transcript")
            await expect(took < .milliseconds(900), "the drain ends as soon as the old stream finishes, not at the grace bound (took \(took))")
            router.stop()
            _ = await reader.value
        }

        await suite("Meeting language: translation follows the engine") {
            await expect(SpokenLanguage.translationNeedsRebuild(pausedForSwitch: true, translationSource: nil, engineLocale: "en-US"),
                         "stopped for a switch → rebuild, even if the switch was skipped or refused")
            await expect(SpokenLanguage.translationNeedsRebuild(pausedForSwitch: true, translationSource: "en-US", engineLocale: "en-US"),
                         "stopped for a switch → rebuild even when back on the same language (EN → PT → EN)")
            await expect(SpokenLanguage.translationNeedsRebuild(pausedForSwitch: false, translationSource: "en-US", engineLocale: "pt-BR"),
                         "a translation built for another language is rebuilt")
            await expect(!SpokenLanguage.translationNeedsRebuild(pausedForSwitch: false, translationSource: "en_US", engineLocale: "en-US"),
                         "matching translation is left alone")
            await expect(!SpokenLanguage.translationNeedsRebuild(pausedForSwitch: false, translationSource: nil, engineLocale: "pt-BR"),
                         "no translation running and none stopped → nothing to do")

            await expect(SpokenLanguage.selectorLocale(setting: "en-US", transcribing: "pt-BR", isSwitching: false) == "pt-BR",
                         "while listening the selector shows the language being transcribed")
            await expect(SpokenLanguage.selectorLocale(setting: "en-US", transcribing: "pt-BR", isSwitching: true) == "en-US",
                         "during a switch it shows the pick being applied")
            await expect(SpokenLanguage.selectorLocale(setting: "en-US", transcribing: nil, isSwitching: false) == "en-US",
                         "when idle it shows the setting")
        }
    }
}

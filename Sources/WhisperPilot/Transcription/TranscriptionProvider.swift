import AVFoundation
import Foundation

struct TranscriptUpdate: Sendable, Hashable, Identifiable {
    let id: UUID
    let text: String
    let isFinal: Bool
    let channel: AudioChannel
    let timestamp: Date
}

protocol TranscriptionProvider: AnyObject, Sendable {
    var transcripts: AsyncStream<TranscriptUpdate> { get }
    /// Spin up recognizer pipes for the given channels only. Callers should pass
    /// just the channels whose audio will actually be fed in — creating an idle
    /// pipe for an unused channel produces misleading "No speech detected"
    /// log noise from a recognizer that's correctly timing out on empty input.
    func start(enabledChannels: Set<AudioChannel>) async throws
    func stop()
    func feed(_ buffer: AVAudioPCMBuffer, channel: AudioChannel)
    /// Tells the transcriber that an utterance boundary was detected on this channel
    /// (e.g. by VAD on speech end). Implementations should finalize the current segment
    /// so the next partial begins a new transcript line — without this, dictation-mode
    /// recognizers tend to keep overwriting one ever-growing segment.
    func notifyVADBoundary(channel: AudioChannel)
    /// Collect synthetic `isFinal=true` updates for any in-progress partials the
    /// recognizer hasn't naturally finalized yet, yield them via the `transcripts`
    /// stream (so the buffer + transcript.md catch up), and return them so the
    /// coordinator can directly absorb them into the AI context BEFORE building a
    /// prompt. Without this, a user who speaks and immediately asks the AI gets
    /// "I don't know what you said" because partials never reached
    /// `ConversationContext` (which gates on `isFinal=true`). Idempotent: a second
    /// call with no new partial in between returns an empty array.
    func collectPendingFinals() -> [TranscriptUpdate]
    /// `stop()`, then wait (at most `timeout`) until the engine has actually let go
    /// of its model, so a replacement engine never loads while this one is still
    /// resident. Returns true once the model is released, false if it may still
    /// be resident (the caller must then not load another model). Engines whose
    /// teardown is synchronous, or whose model lives outside the process, use the
    /// default: just `stop()`, which releases immediately.
    @discardableResult
    func stopAndWaitForRelease(timeout: Duration) async -> Bool
    /// After a stop: a task that ends once the model is actually released, for
    /// a caller that has to keep waiting after `stopAndWaitForRelease` gave up
    /// (returned false). Nil when nothing is left to wait for.
    var releaseCompletion: Task<Void, Never>? { get }
}

extension TranscriptionProvider {
    @discardableResult
    func stopAndWaitForRelease(timeout: Duration) async -> Bool {
        stop()
        return true
    }

    var releaseCompletion: Task<Void, Never>? { nil }
}

/// An engine that failed to start didn't confirm its model was freed, so no
/// other engine was loaded on top of it (two models must never be resident).
struct EngineNotReleasedError: LocalizedError {
    /// Ends once that model is actually gone (the engine's `releaseCompletion`);
    /// whoever catches this must keep it so the next load waits for it.
    let releaseCompletion: Task<Void, Never>?

    var errorDescription: String? {
        "the speech engine that failed is still freeing its memory; press ▶ again in a few seconds"
    }
}

/// Waits for engine teardown tasks with a deadline, without ever blocking past it.
enum EngineRelease {
    /// Returns true when every task finished within `timeout`. A task that is
    /// still running after the deadline keeps running; only the wait ends.
    static func wait(for tasks: [Task<Void, Never>], timeout: Duration) async -> Bool {
        guard !tasks.isEmpty else { return true }
        let once = ResumeOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let timer = Task.detached {
                try? await Task.sleep(for: timeout)
                if once.claim() { continuation.resume(returning: false) }
            }
            Task.detached {
                for task in tasks { await task.value }
                if once.claim() {
                    timer.cancel()
                    continuation.resume(returning: true)
                }
            }
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

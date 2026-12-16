import Foundation

/// Counter-based gate for high-frequency log lines. Lets the first `leading` events
/// through, then only every `every`th one, reporting how many were seen since the last
/// logged line. Pure value type: no clock, timers or shared state. Keep it as a local
/// `var` in the single loop that consumes the events.
struct EventLogSampler {
    let leading: Int
    let every: Int
    private var total = 0
    private var sinceLast = 0

    init(leading: Int = 3, every: Int = 100) {
        self.leading = max(0, leading)
        self.every = max(1, every)
    }

    /// Returns the number of events represented by this log line (including the
    /// current one), or nil when the event should not be logged.
    mutating func record() -> Int? {
        total += 1
        sinceLast += 1
        guard total <= leading || (total - leading) % every == 0 else { return nil }
        defer { sinceLast = 0 }
        return sinceLast
    }
}

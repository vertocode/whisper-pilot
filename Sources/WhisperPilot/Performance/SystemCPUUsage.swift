import Darwin
import Foundation

/// Cumulative CPU tick counters for the whole Mac, summed over every core, as
/// reported by `host_statistics(HOST_CPU_LOAD_INFO)`. Each counter is a
/// `natural_t` (UInt32) that only grows and wraps around on overflow.
struct SystemCPUTicks: Equatable, Sendable {
    var user: UInt32
    var system: UInt32
    var idle: UInt32
    var nice: UInt32
}

/// Turns two consecutive `SystemCPUTicks` readings into the Mac's overall CPU
/// usage, 0–100 % across all cores (what Activity Monitor shows as total
/// usage), not this app's own CPU. Pure value type so the math is testable.
struct SystemCPUUsageCalculator {
    private var previous: SystemCPUTicks?

    /// Records `ticks` and returns the usage since the previous reading. Nil for
    /// the first reading (nothing to compare against) and when no ticks elapsed
    /// in between (the caller keeps showing what it already shows).
    mutating func update(with ticks: SystemCPUTicks) -> Double? {
        defer { previous = ticks }
        guard let previous else { return nil }
        // `&-` keeps the delta right when a counter wraps past UInt32.max.
        let user = UInt64(ticks.user &- previous.user)
        let system = UInt64(ticks.system &- previous.system)
        let nice = UInt64(ticks.nice &- previous.nice)
        let idle = UInt64(ticks.idle &- previous.idle)
        let busy = user + system + nice
        let total = busy + idle
        guard total > 0 else { return nil }
        return min(100, max(0, Double(busy) / Double(total) * 100))
    }

    mutating func reset() {
        previous = nil
    }

    /// Whole-number percent for display.
    static func displayPercent(_ percent: Double) -> Int {
        Int(min(100, max(0, percent)).rounded())
    }
}

/// Reads the whole-Mac tick counters. `host_statistics` fills a caller-owned
/// struct, so nothing is allocated and nothing needs freeing apart from the
/// host port reference `mach_host_self()` hands out.
enum SystemCPUTicksReader {
    static func read() -> SystemCPUTicks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let kr = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rawPtr in
                host_statistics(host, host_flavor_t(HOST_CPU_LOAD_INFO), rawPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        // Indexed by CPU_STATE_USER (0), CPU_STATE_SYSTEM (1), CPU_STATE_IDLE (2), CPU_STATE_NICE (3).
        return SystemCPUTicks(
            user: info.cpu_ticks.0,
            system: info.cpu_ticks.1,
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3
        )
    }
}

/// Decides when the overlay's whole-Mac CPU readout samples, and what it shows.
///
/// Driven by the per-session resource monitor tick (~750 ms) — there is no timer
/// of its own. It samples only when `shouldSample` says so (setting on, listening,
/// readout visible) and then only every `ticksPerSample` ticks (~2 s). When the
/// gate closes it forgets its baseline and tells the caller to clear the value,
/// so turning the setting back on never compares against a stale reading.
struct SystemCPUOverlaySampler {
    enum Output: Equatable {
        /// Leave the readout as it is.
        case keep
        /// Hide the readout (setting turned off or session ended).
        case clear
        /// Show this whole-number percent.
        case show(Int)
    }

    let ticksPerSample: Int
    private var calculator = SystemCPUUsageCalculator()
    private var ticksUntilSample = 0
    private var isActive = false

    init(ticksPerSample: Int = 3) {
        self.ticksPerSample = max(1, ticksPerSample)
    }

    /// The single gate for sampling: only with the setting on, while a session is
    /// listening, and while the header line that shows it is visible.
    static func shouldSample(settingEnabled: Bool, isListening: Bool, readoutVisible: Bool = true) -> Bool {
        settingEnabled && isListening && readoutVisible
    }

    /// `read` is only called when a sample is actually due — never while the
    /// gate is closed, so the off state costs nothing.
    mutating func tick(shouldSample: Bool, read: () -> SystemCPUTicks?) -> Output {
        guard shouldSample else {
            guard isActive else { return .keep }
            reset()
            return .clear
        }
        isActive = true
        if ticksUntilSample > 0 {
            ticksUntilSample -= 1
            return .keep
        }
        ticksUntilSample = ticksPerSample - 1
        guard let ticks = read(), let percent = calculator.update(with: ticks) else { return .keep }
        return .show(SystemCPUUsageCalculator.displayPercent(percent))
    }

    mutating func reset() {
        calculator.reset()
        ticksUntilSample = 0
        isActive = false
    }
}

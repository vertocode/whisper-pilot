import Combine
import Foundation
@testable import WhisperPilot

extension SmokeTestRunner {
    @MainActor
    static func runSystemCPUOverlaySuite() async {
        await suite("Overlay CPU readout: setting") {
            let name = "wp-smoke-cpu-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            defaults.removePersistentDomain(forName: name)
            let fresh = SettingsStore(defaults: defaults, secrets: FakeSecretStore())
            await expect(fresh.showSystemCPUInOverlay == false, "CPU readout is off by default")
            fresh.showSystemCPUInOverlay = true
            let relaunched = SettingsStore(defaults: defaults, secrets: FakeSecretStore())
            await expect(relaunched.showSystemCPUInOverlay, "turning it on persists")
            defaults.removePersistentDomain(forName: name)
        }

        await suite("Overlay CPU readout: sampling gate") {
            await expect(!SystemCPUOverlaySampler.shouldSample(settingEnabled: false, isListening: true), "setting off: no sampling")
            await expect(!SystemCPUOverlaySampler.shouldSample(settingEnabled: true, isListening: false), "not listening: no sampling")
            await expect(!SystemCPUOverlaySampler.shouldSample(settingEnabled: false, isListening: false), "off and idle: no sampling")
            await expect(!SystemCPUOverlaySampler.shouldSample(settingEnabled: true, isListening: true, readoutVisible: false), "hidden readout (compact): no sampling")
            await expect(SystemCPUOverlaySampler.shouldSample(settingEnabled: true, isListening: true), "on and listening: samples")

            var sampler = SystemCPUOverlaySampler(ticksPerSample: 3)
            var reads = 0
            var idle: UInt32 = 0
            var busy: UInt32 = 0
            func read() -> SystemCPUTicks? {
                reads += 1
                busy += 25
                idle += 75
                return SystemCPUTicks(user: busy, system: 0, idle: idle, nice: 0)
            }
            for _ in 0..<10 {
                _ = sampler.tick(shouldSample: false, read: read)
            }
            await expect(reads == 0, "gate closed: the Mach counters are never read (got \(reads))")

            let first = sampler.tick(shouldSample: true, read: read)
            await expect(first == .keep && reads == 1, "first open tick primes the baseline without showing a value")
            let skipped = [sampler.tick(shouldSample: true, read: read), sampler.tick(shouldSample: true, read: read)]
            await expect(skipped == [.keep, .keep] && reads == 1, "in-between ticks don't read (~2 s cadence)")
            let shown = sampler.tick(shouldSample: true, read: read)
            await expect(shown == .show(25) && reads == 2, "third tick later shows the percent (got \(shown))")

            let cleared = sampler.tick(shouldSample: false, read: read)
            await expect(cleared == .clear, "closing the gate clears the readout once")
            await expect(sampler.tick(shouldSample: false, read: read) == .keep, "then stays quiet")
            await expect(reads == 2, "no reads after the gate closed")
            let reprimed = sampler.tick(shouldSample: true, read: read)
            await expect(reprimed == .keep && reads == 3, "reopening starts from a fresh baseline")
        }

        await suite("Overlay CPU readout: math") {
            var calc = SystemCPUUsageCalculator()
            let base = SystemCPUTicks(user: 1_000, system: 500, idle: 8_000, nice: 10)
            await expect(calc.update(with: base) == nil, "first sample has nothing to compare against")

            let half = SystemCPUTicks(user: 1_030, system: 515, idle: 8_050, nice: 15)
            await expect(calc.update(with: half) == 50, "busy 50 of 100 ticks = 50%")

            let allIdle = SystemCPUTicks(user: 1_030, system: 515, idle: 8_150, nice: 15)
            await expect(calc.update(with: allIdle) == 0, "only idle ticks = 0%")

            let allBusy = SystemCPUTicks(user: 1_100, system: 545, idle: 8_150, nice: 15)
            await expect(calc.update(with: allBusy) == 100, "only busy ticks = 100%")

            await expect(calc.update(with: allBusy) == nil, "no ticks elapsed: no new value")

            var wrap = SystemCPUUsageCalculator()
            _ = wrap.update(with: SystemCPUTicks(user: UInt32.max - 9, system: 0, idle: UInt32.max - 4, nice: 0))
            let wrapped = wrap.update(with: SystemCPUTicks(user: 10, system: 0, idle: 15, nice: 0))
            await expect(wrapped == 50, "counters wrapping past UInt32.max still give the right delta (got \(String(describing: wrapped)))")

            var reset = SystemCPUUsageCalculator()
            _ = reset.update(with: base)
            reset.reset()
            await expect(reset.update(with: half) == nil, "reset forgets the baseline")

            await expect(SystemCPUUsageCalculator.displayPercent(37.4) == 37, "rounds down below .5")
            await expect(SystemCPUUsageCalculator.displayPercent(37.5) == 38, "rounds up at .5")
            await expect(SystemCPUUsageCalculator.displayPercent(140) == 100, "clamped to 100")
            await expect(SystemCPUUsageCalculator.displayPercent(-3) == 0, "clamped to 0")

            await expect(
                ActivityCounters.readoutText(audioFrames: 120, transcripts: 4, systemCPUPercent: 37)
                    == "120 audio · 4 transcripts · CPU 37%",
                "CPU rides on the counters line"
            )
            await expect(
                ActivityCounters.readoutText(audioFrames: 120, transcripts: 4, systemCPUPercent: nil)
                    == "120 audio · 4 transcripts",
                "no reading, no CPU text"
            )
            await expect(ActivityCounters.cpuSuffix(37) == " · CPU 37%", "CPU suffix is its own (never truncated) piece")
            await expect(ActivityCounters.cpuSuffix(nil) == nil, "no reading, no suffix")
            await expect(ActivityCounters.countersText(audioFrames: 120, transcripts: 4) == "120 audio · 4 transcripts",
                         "counters part alone")

            #if os(macOS)
            let ticks = SystemCPUTicksReader.read()
            await expect(ticks != nil, "host_statistics(HOST_CPU_LOAD_INFO) returns ticks")
            #endif
        }

        await suite("Overlay CPU readout: redraw isolation") {
            let state = OverlayState()
            var overlayRedraws = 0
            var readoutRedraws = 0
            let overlayWatch = state.objectWillChange.sink { _ in overlayRedraws += 1 }
            let readoutWatch = state.counters.objectWillChange.sink { _ in readoutRedraws += 1 }

            for percent in [12, 37, 99] {
                state.systemCPUPercent = percent
            }
            state.systemCPUPercent = nil

            await expect(overlayRedraws == 0, "CPU updates must not redraw the whole overlay (got \(overlayRedraws))")
            await expect(readoutRedraws == 4, "the counters readout sees every CPU update (got \(readoutRedraws))")
            state.systemCPUPercent = 5
            await expect(state.counters.systemCPUPercent == 5, "systemCPUPercent reads back through the state")

            overlayWatch.cancel()
            readoutWatch.cancel()
        }
    }
}

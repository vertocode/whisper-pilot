import Foundation
@testable import WhisperPilot

extension SmokeTestRunner {
    @MainActor
    static func runVADLogThrottleSuite() async {
        await suite("VAD log throttle") {
            var sampler = EventLogSampler(leading: 3, every: 100)
            var lines: [Int] = []
            for _ in 1...1000 {
                if let n = sampler.record() { lines.append(n) }
            }
            await expect(lines.count <= 13, "1000 events log at most 13 lines (got \(lines.count))")
            await expect(lines.first == 1, "the first event is logged on its own")
            await expect(Array(lines.prefix(3)) == [1, 1, 1], "leading events are each logged")
            await expect(lines.dropFirst(3).allSatisfy { $0 == 100 }, "later lines summarize 100 events each")
            await expect(lines.count == 12, "3 leading + 9 summaries (got \(lines.count))")
            await expect(lines.reduce(0, +) == 903, "logged counts stay exact; 97 events pending (got \(lines.reduce(0, +)))")

            var small = EventLogSampler(leading: 1, every: 1)
            await expect(small.record() == 1 && small.record() == 1, "every:1 logs every event")
        }
    }
}

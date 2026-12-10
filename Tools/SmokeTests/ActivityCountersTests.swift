import Combine
import Foundation
@testable import WhisperPilot

extension SmokeTestRunner {
    @MainActor
    static func runActivityCountersSuite() async {
        await suite("OverlayState header counters") {
            let state = OverlayState()
            var overlayRedraws = 0
            var readoutRedraws = 0
            let overlayWatch = state.objectWillChange.sink { _ in overlayRedraws += 1 }
            let readoutWatch = state.counters.objectWillChange.sink { _ in readoutRedraws += 1 }

            for i in 1...20 {
                state.audioFrameCount = i * 100
                state.transcriptCount = i
            }
            state.audioFrameCount = 0
            state.transcriptCount = 0

            await expect(overlayRedraws == 0, "counter updates must not redraw the whole overlay (got \(overlayRedraws))")
            await expect(readoutRedraws == 42, "the readout still sees every counter update (got \(readoutRedraws))")

            state.audioFrameCount = 7
            state.transcriptCount = 3
            await expect(state.audioFrameCount == 7 && state.counters.audioFrameCount == 7, "audioFrameCount reads back through the state")
            await expect(state.transcriptCount == 3 && state.counters.transcriptCount == 3, "transcriptCount reads back through the state")

            state.isAIPaused = true
            await expect(overlayRedraws == 1, "other published state still redraws the overlay")

            overlayWatch.cancel()
            readoutWatch.cancel()
        }
    }
}

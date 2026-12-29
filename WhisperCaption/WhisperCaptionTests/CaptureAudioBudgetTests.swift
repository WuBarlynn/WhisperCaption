import Foundation
import Testing
@testable import WhisperCaption

struct CaptureAudioBudgetTests {
    @Test("Concurrent small callbacks cannot exceed two seconds or resume after a gap")
    func concurrentProducersAreBounded() {
        let budget = CaptureAudioBudget()
        DispatchQueue.concurrentPerform(iterations: 1000) { _ in _ = budget.retain(160) }
        #expect(budget.queuedSamples == 32000)
        budget.consume(16000)
        #expect(!budget.retain(160), "Once a frame is lost, the session must end instead of hiding the gap")
        #expect(budget.shouldNotifyFailure())
        #expect(!budget.shouldNotifyFailure())
    }
    @Test("Credit follows samples rather than number of device callbacks")
    func differentBlockSizesReturnExactCredit() {
        let small = CaptureAudioBudget(), large = CaptureAudioBudget()
        for _ in 0..<200 { #expect(small.retain(160)) }
        for _ in 0..<10 { #expect(large.retain(3200)) }
        #expect(small.queuedSamples == large.queuedSamples)
        small.consume(1600); large.consume(1600)
        #expect(small.retain(1600)); #expect(large.retain(1600))
        #expect(small.queuedSamples == 32000 && large.queuedSamples == 32000)
    }
}

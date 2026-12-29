import Foundation

/// Count actual 16 kHz samples across callback and consumer queues. An overflow is terminal:
/// accepting later samples would hide a gap in the remote session's timeline.
nonisolated final class CaptureAudioBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var queued = 0
    private var failed = false
    private var notified = false
    var queuedSamples: Int { lock.withLock { queued } }
    func retain(_ count: Int) -> Bool {
        lock.withLock {
            guard !failed, (1...3200).contains(count), queued + count <= 32000 else { failed = true; return false }
            queued += count; return true
        }
    }
    func consume(_ count: Int) { lock.withLock { queued = max(0, queued - count) } }
    func shouldNotifyFailure() -> Bool {
        lock.withLock {
            failed = true
            guard !notified else { return false }
            notified = true; return true
        }
    }
}

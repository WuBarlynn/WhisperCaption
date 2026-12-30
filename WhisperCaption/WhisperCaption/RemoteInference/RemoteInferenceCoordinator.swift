import Foundation
import Combine
import SystemConfiguration
import WhisperLANCore
import WhisperLANTransport

/// One authenticated phone and one model session serve both original capture sources.
@MainActor final class RemoteInferenceCoordinator: ObservableObject {
    static let shared = RemoteInferenceCoordinator()
    /// Shared by launch-time service startup and the manual pairing controls.
    static var defaultHost: String {
        (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" } ?? ""
    }
    let hub: LANHub
    init(hub: LANHub) { self.hub = hub }
    convenience init() { self.init(hub: LANHub()) }
    @Published private(set) var status = "Connect a paired iPhone and load an English model on it."
    private var session: MediaSender?
    private var channels: [CaptionSource: RemoteCaptionChannel] = [:]
    private var origin = Date()
    var failure: String? { session == nil ? "iPhone session is closed." : session?.failure }
    var isActive: Bool { session != nil }
    var isBilingual: Bool { session?.version == 5 }
    var onFailure: ((String) -> Void)?

    func start(microphone: Bool, bilingual: Bool = false) async throws {
        channels.removeAll()
        let next = try await hub.startMedia(microphone: microphone, bilingual: bilingual)
        session = next; origin = Date()
        status = bilingual
            ? "iPhone · \(next.model ?? "") · 双向 · 系统 en → zh-Hans · 麦克风 zh → en"
            : "iPhone · \(next.model ?? "") · English · \(microphone ? "system + microphone" : "system")"
        next.onCaption = { [weak self, weak next] source, value in
            guard let self, let next, self.session === next else { return }
            let source: CaptionSource = source == .system ? .system : .microphone
            let language: Language = source == .system ? .en : (next.version == 5 ? .zh : .en)
            let caption = Caption(id: value.segmentID, source: source, text: value.text, language: language, isFinal: value.isFinal,
                startedAt: self.origin.addingTimeInterval(next.captionStartSeconds(source: source == .system ? .system : .microphone, caption: value)),
                updatedAt: Date(), revision: value.revision, mediaSessionID: next.id, mediaStreamID: value.streamID)
            if let channel = self.channels[source], value.start.value >= channel.minimumSample,
               case .dropped = channel.continuation.yield(caption) {
                Task { await next.cancel(reason: "Caption consumer is too slow. Stop and restart iPhone recognition.") }
            }
        }
        next.onFailure = { [weak self] reason in self?.status = reason; self?.onFailure?(reason) }
    }
    func makeEngine(source: CaptionSource) -> RemoteWhisperEngine? {
        guard let session else { return nil }
        let channel = RemoteCaptionChannel(); channels[source] = channel
        return RemoteWhisperEngine(source: source, session: session, channel: channel)
    }
    func finish() async -> String? {
        guard let session else { return nil }
        var failure: String?
        do {
            for stream in session.streams { try await session.end(source: stream.source) }
            try await session.waitForFinish()
        } catch {
            failure = session.failure ?? "iPhone session ended before the last caption."
            status = failure!
            await session.cancel(reason: failure!)
        }
        for channel in channels.values { channel.continuation.finish() }
        self.session = nil; channels.removeAll()
        if failure == nil { status = "All captions received. Ready for another session." }
        return failure
    }
    func abort(_ reason: String) async {
        await session?.cancel(reason: reason)
        for channel in channels.values { channel.continuation.finish() }
        session = nil; channels.removeAll()
    }
}

/// The continuation is thread-safe; mutations of the cutoff belong to MainActor.
@MainActor final class RemoteCaptionChannel {
    let stream: AsyncStream<Caption>
    let continuation: AsyncStream<Caption>.Continuation
    var minimumSample: UInt64 = 0
    init() { (stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(8)) }
}

actor RemoteWhisperEngine: TranscriptionEngine {
    static let supportedLanguages: [Language] = [.en]
    nonisolated let captions: AsyncStream<Caption>
    private let source: AudioSource
    private let session: MediaSender
    private let channel: RemoteCaptionChannel
    private var state: WhisperLoadState = .idle
    private var closed = false
    private var pending: [Float] = []
    private var captureNoted = false
    private let bilingual: Bool
    @MainActor init(source: CaptionSource, session: MediaSender, channel: RemoteCaptionChannel) {
        self.source = source == .system ? .system : .microphone
        self.session = session; self.channel = channel; captions = channel.stream
        self.bilingual = session.version == 5
    }
    /// Called with the capture callback's monotonic timestamp before the first frame.
    func noteCaptureStart(hostTimeUS: UInt64) async {
        guard bilingual, !captureNoted else { return }
        captureNoted = true
        do { try await session.noteCaptureStart(source: source, hostTimeUS: hostTimeUS) }
        catch {
            state = .failed("iPhone 时间锚发送失败。")
            await session.cancel(reason: "iPhone 时间锚发送失败，请重新开始。")
        }
    }
    func prepare() async { state = await session.failure.map { .failed($0) } ?? .ready }
    func loadStateSnapshot() -> WhisperLoadState { state }
    func ingest(_ samples: [Float]) async {
        guard !closed else { return }
        do {
            guard samples.count <= 3200 else { throw TransportError.busy }
            pending.append(contentsOf: samples)
            while pending.count >= 1600 {
                let frame = Array(pending.prefix(1600)); pending.removeFirst(1600)
                try await session.ingest(frame, source: source)
            }
        }
        catch {
            state = .failed("iPhone audio transport stopped.")
            await session.cancel(reason: "iPhone audio transport stopped. Check the phone and reconnect.")
        }
    }
    func flushAudio() async {
        guard !closed, !pending.isEmpty else { return }
        let tail = pending; pending.removeAll()
        do { try await session.ingest(tail, source: source) }
        catch { await session.cancel(reason: "iPhone disconnected before the last audio frame.") }
    }
    func reset() {
        // v5 treats a screenshot as a marker. Resetting here would hide audio
        // captured across the image, so only the legacy v4 path keeps the cutoff.
        guard !bilingual else { return }
        Task { @MainActor [session, channel, source] in channel.minimumSample = session.position(source: source) }
    }
    func close() {
        closed = true; pending.removeAll()
        Task { @MainActor [channel] in channel.continuation.finish() }
    }
}

import Foundation
import Testing
import WhisperLANCore
@testable import WhisperLANTransport
@testable import WhisperCaption

@MainActor
@Suite("iPhone engine integration", .serialized)
struct RemoteInferenceTests {
    @Test("iPhone mode never opens Mac translation sessions and stale phone translations cannot overwrite revised text")
    func phoneTranslationReplacesLocalSessions() async throws {
        let settings = SettingsStore()
        let oldPhone = settings.useIPhoneForTranscription, oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        let oldBilingual = settings.bilingualSubtitlesEnabled
        let oldMic = settings.autoTranslateMicrophone
        defer {
            settings.useIPhoneForTranscription = oldPhone; settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget; settings.bilingualSubtitlesEnabled = oldBilingual
            settings.autoTranslateMicrophone = oldMic
        }
        // This test targets the legacy v4 English path; isolate it from the user's
        // bilingual preference persisted in UserDefaults.
        settings.useIPhoneForTranscription = true; settings.translationEnabled = true; settings.translationTargetLanguage = .zh
        settings.bilingualSubtitlesEnabled = false
        let stream = CaptionStream()
        var draft = WhisperCaption.Caption(source: .system, text: "Old original", language: .en)
        stream.receiveEngineCaption(draft, remote: true)
        var held: CheckedContinuation<PhoneTranslation, Never>?
        var calls = 0
        let translator = CaptionTranslator(stream: stream, settings: settings) { text, source, target, audioSource, captionID in
            #expect(audioSource == .system)
            #expect(captionID == draft.id)
            calls += 1
            if calls == 1 { return await withCheckedContinuation { held = $0 } }
            return PhoneTranslation(original: text, translated: "新译文", source: source, target: target)
        }
        defer { held?.resume(returning: .init(original: "", translated: "", source: "en", target: "zh-Hans")) }
        #expect(translator.sourcesNeedingTranslation.isEmpty)
        try await until { held != nil }
        draft.text = "New original"; stream.receiveEngineCaption(draft, remote: true)
        held?.resume(returning: .init(original: "Old original", translated: "旧译文", source: "en", target: "zh-Hans")); held = nil
        try await until { stream.captions.first?.translation == "新译文" }
        #expect(stream.captions.first?.text == "New original")
        #expect(translator.sourcesNeedingTranslation.isEmpty)
        let completed = calls
        try await Task.sleep(for: .milliseconds(250))
        #expect(calls == completed, "Unchanged draft should not be translated repeatedly")
        settings.useIPhoneForTranscription = false
        try await until { !translator.sourcesNeedingTranslation.isEmpty }
    }

    @Test("Production caption path keeps repeated dual-source drafts bounded")
    func repeatedDraftUpdatesStayBounded() {
        let stream = CaptionStream()
        let system = UUID(), mic = UUID()
        let start = Date()
        for index in 0..<10_000 {
            for source in [CaptionSource.system, .microphone] {
                stream.receiveEngineCaption(.init(id: source == .system ? system : mic, source: source,
                    text: "Revised words \(index)", language: .en), remote: true)
            }
            #expect(stream.captions.count == 2)
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 10, "20k draft updates took \(elapsed)s")
        #expect(stream.captions.allSatisfy { $0.text == "Revised words 9999" })
        stream.discardRemoteDraft(source: .system); stream.discardRemoteDraft(source: .microphone)
        #expect(stream.captions.isEmpty)
        print("AUDIT production_caption_updates=20000 max_visible_drafts=2 wall_seconds=\(elapsed)")
    }
    @Test("Two remote engines preserve source, flush short tails and round-trip original history captions")
    func remoteEnginesUseOriginalCaptionSchema() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.adapter-server." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.adapter-phone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base.en" }
        phone.releaseModel = {}
        phone.transcribeAudio = { _, samples in samples.first! > 0 ? "System original sentence." : "Microphone original sentence." }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Adapter fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let coordinator = RemoteInferenceCoordinator(hub: hub)
        try await coordinator.start(microphone: true)
        let system = try #require(coordinator.makeEngine(source: .system))
        let microphone = try #require(coordinator.makeEngine(source: .microphone))
        await system.prepare(); await microphone.prepare()
        #expect(await system.loadStateSnapshot() == .ready)
        #expect(await microphone.loadStateSnapshot() == .ready)
        let systemResults = Task { var result: [WhisperCaption.Caption] = []; for await caption in system.captions { result.append(caption) }; return result }
        let micResults = Task { var result: [WhisperCaption.Caption] = []; for await caption in microphone.captions { result.append(caption) }; return result }
        // Capture produces small chunks, below the 200 ms transport frame size.
        for _ in 0..<8 {
            await system.ingest(Array(repeating: 0.1, count: 200))
            await microphone.ingest(Array(repeating: -0.2, count: 200))
        }
        await system.flushAudio(); await microphone.flushAudio()
        #expect(await coordinator.finish() == nil)
        await system.close(); await microphone.close()
        let systems = await systemResults.value, mics = await micResults.value
        #expect(systems.count == 1); #expect(mics.count == 1)
        let sys = try #require(systems.first), mic = try #require(mics.first)
        #expect(sys.source == .system); #expect(mic.source == .microphone)
        #expect(sys.text == "System original sentence."); #expect(mic.text == "Microphone original sentence.")
        #expect(sys.language == .en && mic.language == .en)
        #expect(sys.isFinal && mic.isFinal)
        #expect(sys.translation == nil && mic.translation == nil)
        let restored = try JSONDecoder().decode([WhisperCaption.Caption].self, from: JSONEncoder().encode([sys, mic]))
        #expect(restored == [sys, mic])
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 80, sentenceAware: true)
        let output = splitter.process(sys, config: config) + splitter.process(mic, config: config)
        #expect(output.contains { $0.source == .system && $0.text == sys.text })
        #expect(output.contains { $0.source == .microphone && $0.text == mic.text })
    }
    @Test("Remote live captions revise in place before final and use the original presentation and translation schema")
    func liveCaptionAdapter() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.live-adapter-server." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.live-adapter-phone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.livePreview = true; phone.reserveModel = { "base.en" }; phone.releaseModel = {}
        var calls = 0
        phone.transcribeAudio = { _, _ in calls += 1; return calls == 1 ? "I scream" : "Ice cream is ready." }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Live adapter")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let coordinator = RemoteInferenceCoordinator(hub: hub)
        try await coordinator.start(microphone: false)
        let engine = try #require(coordinator.makeEngine(source: .system))
        let presentation = CaptionStream()
        var received: [WhisperCaption.Caption] = []
        let pump = Task {
            for await caption in engine.captions {
                received.append(caption); presentation.receiveEngineCaption(caption, remote: true)
            }
        }
        for _ in 0..<5 { await engine.ingest(Array(repeating: 0.1, count: 3200)) }
        try await until { received.count == 1 }
        #expect(!received[0].isFinal); #expect(presentation.captions.count == 1)
        #expect(presentation.captions[0].text == "I scream")
        presentation.setTranslation("模拟译文", sourceText: "I scream", language: .zh, forCaptionID: received[0].id)
        #expect(presentation.captions[0].translation == "模拟译文")
        #expect(await coordinator.finish() == nil); await pump.value
        #expect(received.count == 2); #expect(received[0].id == received[1].id)
        #expect(received[1].isFinal); #expect(presentation.captions.count == 1)
        #expect(presentation.captions[0].text == "Ice cream is ready.")
        #expect(presentation.captions[0].translation == nil, "Final text must not inherit a translation of incorrect draft words")
        await engine.close()
    }

    @Test("Remote drafts remain replaceable and stay out of history until final")
    func remoteDraftPersistence() throws {
        let temp = try TempHistory.make(); defer { temp.cleanup() }
        let settings = SettingsStore(); settings.activeChatID = nil
        let stream = CaptionStream(); stream.attach(settings: settings, history: temp.store)
        let id = UUID()
        func value(_ text: String, final: Bool = false) -> WhisperCaption.Caption {
            .init(id: id, source: .system, text: text, language: .en, isFinal: final)
        }
        stream.receiveEngineCaption(value(String(repeating: "provisional words ", count: 100)), remote: true)
        #expect(stream.captions.count == 1, "Drafts must not be committed by the bubble character limit")
        stream.receiveEngineCaption(value("Corrected sentence."), remote: true)
        #expect(stream.captions.count == 1); #expect(stream.captions[0].text == "Corrected sentence.")
        stream.flushNow()
        #expect(temp.store.load(id: stream.activeSession.id)?.captions.isEmpty == true)
        stream.receiveEngineCaption(value("Final sentence.", final: true), remote: true)
        stream.flushNow()
        let saved = try #require(temp.store.load(id: stream.activeSession.id))
        #expect(saved.captions.count == 1); #expect(saved.captions[0].text == "Final sentence.")
    }

    @Test("Empty final, deletion and cancellation retract remote drafts without resurrecting words")
    func retractRemoteDrafts() {
        let stream = CaptionStream()
        var draft = WhisperCaption.Caption(source: .system, text: "Possible words", language: .en)
        stream.receiveEngineCaption(draft, remote: true)
        var final = draft; final.text = ""; final.isFinal = true
        stream.receiveEngineCaption(final, remote: true); #expect(stream.captions.isEmpty)
        draft = .init(source: .system, text: "Next draft", language: .en)
        stream.receiveEngineCaption(draft, remote: true); stream.deleteCaption(draft.id)
        draft.isFinal = true; stream.receiveEngineCaption(draft, remote: true)
        #expect(stream.captions.isEmpty)
        draft = .init(source: .system, text: "Before screenshot", language: .en)
        stream.receiveEngineCaption(draft, remote: true)
        stream.appendScreenshot(pngData: CaptionFixtures.tinyPNG, label: "Snapshot")
        draft.isFinal = true; stream.receiveEngineCaption(draft, remote: true)
        #expect(stream.captions.map(\.text) == ["Snapshot"])
        draft = .init(source: .microphone, text: "Cancelled draft", language: .en)
        stream.receiveEngineCaption(draft, remote: true); stream.discardRemoteDraft(source: .microphone)
        draft.isFinal = true; stream.receiveEngineCaption(draft, remote: true)
        #expect(stream.captions.map(\.text) == ["Snapshot"])
    }

    private func until(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw NSError(domain: "RemoteInferenceTests", code: 1) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

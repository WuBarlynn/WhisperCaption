import Foundation
import OSLog
import Observation
import SwiftUI
import Translation
import WhisperLANTransport
import WhisperLANCore

/// Auto-translates SYSTEM-side captions through Apple's on-device
/// Translation framework when the user has opted in via Settings →
/// Translation (or the top-level "Translation" menu).
///
/// Lives at app scope, alongside `CaptionStream` and `SettingsStore`.
/// The translation engine itself is driven by SwiftUI: Apple only
/// exposes a session through the `.translationTask` view modifier, so
/// `TranslationHostView` mounts one invisible View per source language
/// and hands us the session on each (re)configuration.
///
/// Why one session per source language (not source:nil auto-detect):
///   Passing `source: nil` causes Apple's framework to show a system
///   dialog — "The language could not be automatically detected" — when
///   it's unsure about the input. Using explicit source languages derived
///   from the active language selection avoids the dialog entirely and
///   produces better translations.
///
/// Lifecycle:
///   1. User flips Translation ON in Settings or the menu.
///      → `recomputeConfigurations()` builds one
///        `TranslationSession.Configuration(source: <lang>, target: <target>)`
///        for each source language in the active selection (excluding the
///        target itself, e.g. target→target would be useless).
///      → `TranslationHostView` renders one `TranslationPairView` per
///        entry; each mounts a `.translationTask` and calls our
///        `run(session:source:)` when the session opens.
///   2. `run(session:source:)` loops while not cancelled:
///        - Drains every caption of that source language needing
///          translation right now.
///        - Sleeps 250 ms when the queue is empty.
///   3. User changes target language → configurations recompute →
///      SwiftUI cancels old sessions, opens new ones with new target.
///   4. User changes language selection → configurations recompute →
///      sessions for removed source languages close; new ones open.
///   5. User toggles Translation OFF → `configurations` empties →
///      all sessions close; existing translations remain visible.
///
/// Skipped captions (never enqueued):
///   - mic side — translation is a "what the other side just said" feature;
///   - source language equals target — excluded from sessions entirely;
///   - finalized + already translated to current target — idempotent.
///
/// Interim (non-final) captions DO get translated, live, every poll.
/// The `inFlight` throttle caps us at one outstanding request per
/// caption ID, and we drop interim text below 4 visible characters.
@MainActor
@Observable
final class CaptionTranslator {

    @ObservationIgnored private let log = Log.CaptionTranslator

    @ObservationIgnored private weak var stream: CaptionStream?
    @ObservationIgnored private weak var settings: SettingsStore?

    /// One configuration per source language. The key is the source
    /// language; the value is `Configuration(source: <lang>, target: <target>)`.
    /// Empty means "Translation is off or no sessions needed".
    /// `TranslationHostView` observes this to mount/unmount `.translationTask`
    /// modifiers — one per entry — so each source language gets its own
    /// Apple session with an explicit source locale.
    private(set) var configurations: [Language: TranslationSession.Configuration] = [:]

    /// Caption IDs currently being translated (any session). Shared across
    /// all sessions so two sessions don't translate the same caption race.
    @ObservationIgnored private var inFlight: Set<UUID> = []

    /// Caption IDs whose translation Apple has refused (e.g. "language pair
    /// not supported on this device"). Cleared on target/selection change.
    @ObservationIgnored private var permanentlyFailed: Set<UUID> = []

    /// Caption IDs the user explicitly asked to translate from the Main HUD
    /// context menu, keyed by the source language they chose (or the source
    /// detected on the caption itself). Manual requests bypass every auto-
    /// pipeline filter — they always run, even for mic-side captions, even
    /// when auto-translation is OFF, even when the source language isn't in
    /// the user's active language selection. Entries are removed once the
    /// translation lands (or permanently fails).
    @ObservationIgnored private var pendingManual: [UUID: Language] = [:]

    @ObservationIgnored private let remoteTranslate: (String, String, String, WhisperLANCore.AudioSource, UUID) async throws -> PhoneTranslation
    @ObservationIgnored private let bilingualTranslate: (BilingualTranslationRequest) async throws -> BilingualTranslationReceipt
    @ObservationIgnored private let confirmBilingual: (BilingualTranslationReceipt) async -> Bool
    @ObservationIgnored private let discardBilingual: (BilingualTranslationReceipt) async -> Void
    init(stream: CaptionStream, settings: SettingsStore,
         remoteTranslate: @escaping (String, String, String, WhisperLANCore.AudioSource, UUID) async throws -> PhoneTranslation = { text, source, target, audioSource, captionID in
             try await RemoteInferenceCoordinator.shared.hub.translate(text: text, source: source, target: target, audioSource: audioSource, captionID: captionID)
         },
         bilingualTranslate: @escaping (BilingualTranslationRequest) async throws -> BilingualTranslationReceipt = {
             try await RemoteInferenceCoordinator.shared.hub.translateBilingual($0)
         },
         confirmBilingual: @escaping (BilingualTranslationReceipt) async -> Bool = {
             await RemoteInferenceCoordinator.shared.hub.confirmBilingual($0)
         },
         discardBilingual: @escaping (BilingualTranslationReceipt) async -> Void = { receipt in
             await RemoteInferenceCoordinator.shared.hub.discardBilingual(receipt)
         }) {
        self.remoteTranslate = remoteTranslate
        self.bilingualTranslate = bilingualTranslate
        self.confirmBilingual = confirmBilingual
        self.discardBilingual = discardBilingual
        self.stream = stream
        self.settings = settings
        recomputeConfigurations()
        observeSettings()
    }

    @ObservationIgnored private var remoteTask: Task<Void, Never>?
    @ObservationIgnored private var remoteTranslated: [UUID: String] = [:]
    @ObservationIgnored private var remoteFailures: [UUID: Date] = [:]
    @ObservationIgnored private var remoteInFlight: Set<UUID> = []
    @ObservationIgnored private var policyEpoch: UInt64 = 1
    @ObservationIgnored private var lastRemoteSource: CaptionSource?
    @ObservationIgnored private var sourceWaitingSince: [CaptionSource: Date] = [:]
    @ObservationIgnored private var consecutiveManual = 0
    @ObservationIgnored private var lastDraftRequestAt: [UUID: Date] = [:]
    @ObservationIgnored private(set) var unsyncedCaptionIDs: Set<UUID> = []

    // MARK: - Configuration

    /// Rebuilds `configurations` from current settings, selection, and any
    /// pending manual requests. Source languages = (auto pipeline's selection
    /// minus target) ∪ (manual queue's source languages minus target). The
    /// auto half contributes only when `translationEnabled` is on; manual
    /// entries always contribute. Each surviving entry becomes one
    /// `.translationTask` session in `TranslationHostView`.
    ///
    /// `permanentlyFailed` is intentionally NOT reset here: this rebuild
    /// runs on every manual request and on auto-pipeline toggles, but a
    /// caption that Apple refused once still won't translate. The reset
    /// belongs to the settings-observation callback below, where target /
    /// selection changes might legitimately resurrect a previously-failed
    /// caption.
    private func recomputeConfigurations() {
        guard let settings, let stream else {
            configurations = [:]
            return
        }

        if settings.useIPhoneForTranscription {
            configurations = [:] // Unmount every Mac TranslationSession, including manual sessions.
            if remoteTask == nil {
                remoteTask = Task { [weak self] in
                    while !Task.isCancelled {
                        guard await self?.translateNextRemote() == true else { return }
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    }
                }
            }
            return
        }
        remoteTask?.cancel(); remoteTask = nil
        remoteTranslated.removeAll(); remoteFailures.removeAll()
        let target = settings.translationTargetLanguage
        let targetLocale = Locale.Language(identifier: target.bcp47)

        var sourceLangs: Set<Language> = []

        if settings.translationEnabled {
            sourceLangs.formUnion(stream.languages.selectedLanguages.subtracting([target]))
        }

        // Manual entries always contribute their source language, regardless
        // of auto pipeline state.
        sourceLangs.formUnion(pendingManual.values)
        sourceLangs.remove(target) // target→target is never a session.

        var newConfigs: [Language: TranslationSession.Configuration] = [:]
        for lang in sourceLangs {
            newConfigs[lang] = TranslationSession.Configuration(
                source: Locale.Language(identifier: lang.bcp47),
                target: targetLocale
            )
        }
        configurations = newConfigs

        let sources = sourceLangs.map(\.rawValue).sorted().joined(separator: "+")
        let manualCount = pendingManual.count
        log.info("translation reconfigured: [\(sources, privacy: .public)] → \(target.rawValue, privacy: .public) (manual=\(manualCount))")
    }

    /// Re-arms after each fire; observes translation settings AND the active
    /// language selection (selection change → different source languages needed).
    private func observeSettings() {
        withObservationTracking { [weak self] in
            guard let self, let settings = self.settings else { return }
            _ = settings.useIPhoneForTranscription
            _ = settings.translationEnabled
            _ = settings.translationTargetLanguage
            _ = settings.bilingualSubtitlesEnabled
            _ = settings.autoTranslateSystem
            _ = settings.autoTranslateMicrophone
            _ = self.stream?.languages.selectedLanguages
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                if self?.settings?.useIPhoneForTranscription == true { self?.policyEpoch &+= 1 }
                self?.permanentlyFailed.removeAll()
                self?.recomputeConfigurations()
                self?.observeSettings()
            }
        }
    }

    // MARK: - Manual requests (Main HUD context menu)

    /// Enqueues a one-shot translation for `captionID` using `sourceLanguage`
    /// as the explicit source. Used by the Main HUD right-click "Translate"
    /// action. The request bypasses every auto-pipeline filter: it runs even
    /// for mic-side captions, when Translation is OFF, or when the source
    /// language isn't in the active selection.
    ///
    /// If a session for `sourceLanguage` isn't already mounted, a fresh
    /// configuration is added and `TranslationHostView` will mount the
    /// corresponding `.translationTask`. Re-translating an already-translated
    /// caption is a valid use case (target language changed since the last
    /// translation) — the old text stays visible until the new one lands.
    func requestManualTranslation(captionID: UUID, sourceLanguage: Language) {
        remoteTranslated.removeValue(forKey: captionID); remoteFailures.removeValue(forKey: captionID)
        pendingManual[captionID] = sourceLanguage
        permanentlyFailed.remove(captionID)
        recomputeConfigurations()
    }

    // MARK: - Queue

    /// Source languages that currently have an active session, in a stable
    /// order so `ForEach` in the host view doesn't thrash on dict key sets.
    var sourcesNeedingTranslation: [Language] {
        configurations.keys.sorted { $0.rawValue < $1.rawValue }
    }

    /// Captions that need translation by the given source-language session.
    /// Two paths feed the queue:
    ///
    ///   * **Manual** — user picked "Translate" in the bubble context menu.
    ///     Routes by the explicit source the user (or `caption.language`)
    ///     provided; bypasses all auto-pipeline filters (mic side, isFinal,
    ///     translation-enabled, language-selection membership).
    ///
    ///   * **Auto** — the CC HUD pipeline. Routes by `caption.language ==
    ///     source`, system side only, only while `translationEnabled` is on,
    ///     skip captions already translated to the current target.
    private func pending(for source: Language) -> [Caption] {
        guard let stream, let settings, !settings.useIPhoneForTranscription else { return [] }
        let target = settings.translationTargetLanguage

        return stream.captions.filter { cap in
            let trimmed = cap.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            if inFlight.contains(cap.id) { return false }
            if permanentlyFailed.contains(cap.id) { return false }

            // Manual path wins outright when the user explicitly enqueued
            // this caption. The chosen source must match this session's
            // language; otherwise some OTHER source session owns the work.
            if let manualSource = pendingManual[cap.id] {
                return manualSource == source
            }

            // Auto pipeline.
            guard settings.translationEnabled else { return false }
            guard cap.source == .system else { return false }
            if !cap.isFinal && trimmed.count < Self.minInterimChars { return false }
            if cap.isFinal, cap.translation != nil, cap.translationLanguage == target {
                return false
            }
            guard let lang = cap.language else { return false }
            return lang == source
        }
    }

    /// Minimum interim text length before we bother translating. Short
    /// interim chunks produce unstable single-char results that flicker.
    private static let minInterimChars = 4

    // MARK: - Remote bilingual queue

    private struct RemotePiece {
        let text: String
        let span: TranslationSpan
    }
    private struct RemoteCandidate {
        let caption: Caption
        let manual: Bool
    }
    private func hasChinese(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }
    private func visibleUnits(_ text: String) -> Int {
        text.filter { $0.isLetter || $0.isNumber }.count
    }
    private func draftEligible(_ cap: Caption, bilingual: Bool) -> Bool {
        if bilingual, cap.source == .microphone { return hasChinese(cap.text) }
        return visibleUnits(cap.text) >= 4
    }
    private func translationTarget(for cap: Caption, bilingual: Bool) -> String {
        guard bilingual else { return settings?.translationTargetLanguage.bcp47 ?? "en" }
        return cap.source == .system ? "zh-Hans" : "en"
    }
    private func translationSource(for cap: Caption, bilingual: Bool) -> String {
        guard bilingual else { return cap.language?.bcp47 ?? "en" }
        return cap.source == .system ? "en" : "zh-Hans"
    }
    private func languageCode(_ target: String) -> Language? {
        target == "zh-Hans" ? .zh : Language(rawValue: target)
    }
    private func automaticEnabled(_ source: CaptionSource, settings: SettingsStore, bilingual: Bool) -> Bool {
        guard settings.translationEnabled else { return false }
        guard bilingual else { return source == .system }
        return source == .system ? settings.autoTranslateSystem : settings.autoTranslateMicrophone
    }
    private func candidates(_ source: CaptionSource, settings: SettingsStore, bilingual: Bool) -> [RemoteCandidate] {
        guard let stream else { return [] }
        let target = source == .system && bilingual ? "zh-Hans" : (bilingual ? "en" : settings.translationTargetLanguage.bcp47)
        var finals: [Caption] = []
        var draft: Caption?
        for cap in stream.captions.suffix(64) where cap.source == source && cap.imageFilename == nil {
            let trimmed = cap.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !remoteInFlight.contains(cap.id),
                  remoteFailures[cap.id].map({ Date().timeIntervalSince($0) >= 5 }) ?? true else { continue }
            let manual = pendingManual[cap.id] != nil
            guard manual || automaticEnabled(source, settings: settings, bilingual: bilingual) else { continue }
            if !manual, remoteTranslated[cap.id] == target + "|" + cap.text + "|" + String(cap.revision),
               cap.isFinal, cap.translationLanguage == languageCode(target) { continue }
            if cap.isFinal { finals.append(cap) }
            else if draftEligible(cap, bilingual: bilingual),
                    Date().timeIntervalSince(lastDraftRequestAt[cap.id] ?? .distantPast) >= 0.6 { draft = cap }
        }
        finals.sort { $0.updatedAt < $1.updatedAt }
        if finals.count > 8 { finals = Array(finals.prefix(8)) }
        var result = finals.map { RemoteCandidate(caption: $0, manual: pendingManual[$0.id] != nil) }
        if let draft { result.append(RemoteCandidate(caption: draft, manual: pendingManual[draft.id] != nil)) }
        return result
    }
    private func nextRemoteCandidate(settings: SettingsStore, bilingual: Bool) -> RemoteCandidate? {
        let system = candidates(.system, settings: settings, bilingual: bilingual)
        let microphone = candidates(.microphone, settings: settings, bilingual: bilingual)
        for (source, list) in [(CaptionSource.system, system), (.microphone, microphone)] {
            if list.isEmpty { sourceWaitingSince[source] = nil }
            else if sourceWaitingSince[source] == nil { sourceWaitingSince[source] = Date() }
        }
        let systemManual = system.first { $0.manual }
        let microphoneManual = microphone.first { $0.manual }
        if let manual = systemManual ?? microphoneManual {
            let other = manual.caption.source == .system ? microphone : system
            if consecutiveManual >= 2, let final = other.first(where: { $0.caption.isFinal && !$0.manual }) {
                return final
            }
            return manual
        }
        let preferred: CaptionSource = lastRemoteSource == .system ? .microphone : .system
        let preferredList = preferred == .system ? system : microphone
        let otherList = preferred == .system ? microphone : system
        // A source that has waited longer than 1.5 s takes the next free slot.
        let waiting = [(CaptionSource.system, system.first), (.microphone, microphone.first)].compactMap { entry -> (CaptionSource, RemoteCandidate, TimeInterval)? in
            let (source, value) = entry
            guard let value, let since = sourceWaitingSince[source] else { return nil }
            return (source, value, Date().timeIntervalSince(since))
        }.sorted { $0.2 > $1.2 }
        if let oldest = waiting.first, oldest.0 != lastRemoteSource, oldest.2 >= 1.5 {
            return oldest.1
        }
        return preferredList.first ?? otherList.first
    }
    private func remotePieces(for cap: Caption) -> [RemotePiece] {
        let text = cap.text
        let pieces = CaptionPunctuation.split(text)
        var cursor = text.startIndex
        var result: [RemotePiece] = []
        for piece in pieces {
            guard let range = text.range(of: piece.text, range: cursor..<text.endIndex) else { continue }
            let start = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
            let end = start + piece.text.utf8.count
            result.append(RemotePiece(text: piece.text, span: TranslationSpan(segmentID: cap.id,
                segmentRevision: cap.revision, pieceStart: start, pieceEnd: end, bubbleStart: start, bubbleEnd: end)))
            cursor = range.upperBound
        }
        if result.isEmpty {
            result = [RemotePiece(text: text, span: TranslationSpan(segmentID: cap.id, segmentRevision: cap.revision,
                pieceStart: 0, pieceEnd: text.utf8.count, bubbleStart: 0, bubbleEnd: text.utf8.count))]
        }
        return result
    }
    private func graphemeChunks(_ piece: RemotePiece) -> [RemotePiece] {
        guard piece.text.utf8.count > 4096 else { return [piece] }
        var result: [RemotePiece] = []
        var current = ""
        var offset = piece.span.pieceStart
        for character in piece.text {
            let bytes = String(character).utf8.count
            if !current.isEmpty, current.utf8.count + bytes > 4096 {
                let end = offset + current.utf8.count
                result.append(RemotePiece(text: current, span: TranslationSpan(segmentID: piece.span.segmentID,
                    segmentRevision: piece.span.segmentRevision, pieceStart: offset, pieceEnd: end, bubbleStart: offset, bubbleEnd: end)))
                offset = end; current = ""
            }
            current.append(character)
        }
        if !current.isEmpty {
            let end = offset + current.utf8.count
            result.append(RemotePiece(text: current, span: TranslationSpan(segmentID: piece.span.segmentID,
                segmentRevision: piece.span.segmentRevision, pieceStart: offset, pieceEnd: end, bubbleStart: offset, bubbleEnd: end)))
        }
        return result
    }
    private func batches(_ pieces: [RemotePiece]) -> [[RemotePiece]] {
        var result: [[RemotePiece]] = [], current: [RemotePiece] = [], bytes = 0
        for piece in pieces.flatMap(graphemeChunks) {
            if !current.isEmpty, current.count >= 32 || bytes + piece.text.utf8.count > 4096 {
                result.append(current); current = []; bytes = 0
            }
            current.append(piece); bytes += piece.text.utf8.count
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
    private func stillValid(_ cap: Caption, policy: UInt64) -> Caption? {
        guard policyEpoch == policy, let stream,
              let current = stream.captions.first(where: { $0.id == cap.id }),
              current.text == cap.text, current.revision == cap.revision,
              current.mediaSessionID == cap.mediaSessionID else { return nil }
        return current
    }
    private func translateBatch(_ cap: Caption, pieces: [RemotePiece], batchIndex: Int, scope: TranslationScope,
                                depth: Int, policy: UInt64, bilingual: Bool) async throws -> String? {
        let text = pieces.map(\.text).reduce("", CaptionPunctuation.join)
        let request = BilingualTranslationRequest(text: text,
            source: translationSource(for: cap, bilingual: bilingual),
            target: translationTarget(for: cap, bilingual: bilingual),
            audioSource: cap.source == .system ? .system : .microphone,
            captionID: cap.id, mediaSessionID: scope == .live ? cap.mediaSessionID : nil,
            streamID: scope == .live ? (cap.mediaStreamID ?? 0) : 0,
            bubbleRevision: cap.revision, policyEpoch: policy,
            spans: scope == .live ? pieces.map(\.span) : [],
            batchID: "\(cap.id.uuidString)-\(cap.revision)-\(batchIndex)", scope: scope)
        do {
            let receipt = try await bilingualTranslate(request)
            guard stillValid(cap, policy: policy) != nil else {
                await discardBilingual(receipt)
                return nil
            }
            if scope == .live, await confirmBilingual(receipt) == false {
                unsyncedCaptionIDs.insert(cap.id)
            }
            return receipt.translation.translated
        } catch BilingualTranslationError.rejected(let reason) where reason == "too_large" {
            guard depth < 4, pieces.count > 1 else { throw BilingualTranslationError.rejected(reason) }
            let middle = pieces.count / 2
            let left = try await translateBatch(cap, pieces: Array(pieces[..<middle]), batchIndex: batchIndex * 2,
                                                scope: scope, depth: depth + 1, policy: policy, bilingual: bilingual)
            let right = try await translateBatch(cap, pieces: Array(pieces[middle...]), batchIndex: batchIndex * 2 + 1,
                                                 scope: scope, depth: depth + 1, policy: policy, bilingual: bilingual)
            guard let left, let right else { return nil }
            return CaptionPunctuation.join(left, right)
        }
    }
    /// Bounded remote scan: one actual request at a time, per-source finals and a
    /// single newest draft, with manual requests unable to starve the other side.
    private func translateNextRemote() async -> Bool {
        guard let settings, let stream, settings.useIPhoneForTranscription else { return false }
        let bilingual = settings.bilingualSubtitlesEnabled
        if !bilingual { return await translateNextRemoteLegacy(settings) }
        guard let candidate = nextRemoteCandidate(settings: settings, bilingual: bilingual) else { return true }
        let cap = candidate.caption
        remoteInFlight.insert(cap.id)
        defer { remoteInFlight.remove(cap.id) }
        let policy = policyEpoch
        let target = translationTarget(for: cap, bilingual: bilingual)
        // Drafts are translated as history repairs: the phone returns text without
        // touching its timeline, and the Mac can show an early translation while
        // the user is still speaking. The final still goes through live+commit.
        let scope: TranslationScope = cap.isFinal && cap.mediaSessionID != nil && RemoteInferenceCoordinator.shared.isActive ? .live : .history
        if !cap.isFinal { lastDraftRequestAt[cap.id] = Date() }
        let plan = batches(remotePieces(for: cap))
        var translated: [String] = []
        var failed = false
        for (index, batch) in plan.enumerated() {
            if Task.isCancelled { return false }
            guard stillValid(cap, policy: policy) != nil else { failed = true; break }
            do {
                guard let value = try await translateBatch(cap, pieces: batch, batchIndex: index,
                                                           scope: scope, depth: 0, policy: policy,
                                                           bilingual: bilingual) else { failed = true; break }
                translated.append(value)
            } catch {
                failed = true; break
            }
        }
        if !failed, let current = stillValid(cap, policy: policy) {
            let combined = translated.reduce("", CaptionPunctuation.join)
            if !combined.isEmpty {
                stream.setTranslation(combined, sourceText: current.text,
                                      language: languageCode(target) ?? .en, forCaptionID: current.id,
                                      revision: current.revision, mediaSessionID: current.mediaSessionID)
                remoteTranslated[current.id] = target + "|" + current.text + "|" + String(current.revision)
                pendingManual.removeValue(forKey: current.id)
                unsyncedCaptionIDs.remove(current.id)
            }
        } else if !Task.isCancelled {
            remoteFailures[cap.id] = Date()
        }
        consecutiveManual = candidate.manual ? consecutiveManual + 1 : 0
        lastRemoteSource = cap.source
        let retained = Set(stream.captions.suffix(64).map(\.id)).union(pendingManual.keys)
        remoteTranslated = remoteTranslated.filter { retained.contains($0.key) }
        remoteFailures = remoteFailures.filter { retained.contains($0.key) }
        unsyncedCaptionIDs = unsyncedCaptionIDs.filter { retained.contains($0) }
        lastDraftRequestAt = lastDraftRequestAt.filter { retained.contains($0.key) }
        return true
    }

    /// v4/compatibility path: one target language, system-side auto translation.
    private func translateNextRemoteLegacy(_ settings: SettingsStore) async -> Bool {
        guard let stream else { return false }
        let target = settings.translationTargetLanguage
        let recent = Array(stream.captions.suffix(64))
        let recentIDs = Set(recent.map(\.id))
        let candidates = recent + (pendingManual.isEmpty ? [] : stream.captions.filter { pendingManual[$0.id] != nil && !recentIDs.contains($0.id) })
        let work = candidates.filter { cap in
            let source = pendingManual[cap.id] ?? cap.language
            guard let source, source != target, !cap.text.isEmpty, cap.imageFilename == nil,
                  pendingManual[cap.id] != nil || (settings.translationEnabled && cap.source == .system),
                  cap.isFinal || cap.text.count >= Self.minInterimChars,
                  remoteFailures[cap.id].map({ Date().timeIntervalSince($0) >= 5 }) ?? true else { return false }
            let key = target.bcp47 + "|" + cap.text
            return remoteTranslated[cap.id] != key && !(cap.isFinal && cap.translation != nil && cap.translationLanguage == target && pendingManual[cap.id] == nil)
        }.sorted { a, b in
            if (pendingManual[a.id] != nil) != (pendingManual[b.id] != nil) { return pendingManual[a.id] != nil }
            if a.isFinal != b.isFinal { return a.isFinal }
            return a.updatedAt > b.updatedAt
        }
        if let cap = work.first, let source = pendingManual[cap.id] ?? cap.language {
            do {
                let result = try await remoteTranslate(cap.text, source.bcp47, target.bcp47,
                                                       cap.source == .system ? .system : .microphone, cap.id)
                try Task.checkCancellation()
                guard settings.useIPhoneForTranscription else { return false }
                if settings.translationTargetLanguage == target {
                    stream.setTranslation(result.translated, sourceText: result.original, language: target, forCaptionID: cap.id)
                    remoteTranslated[cap.id] = target.bcp47 + "|" + result.original
                    if stream.captions.first(where: { $0.id == cap.id })?.text == result.original {
                        pendingManual.removeValue(forKey: cap.id)
                    }
                }
            } catch {
                if Task.isCancelled { return false }
                remoteFailures[cap.id] = Date()
            }
            let retained = Set(stream.captions.suffix(64).map(\.id)).union(pendingManual.keys)
            remoteTranslated = remoteTranslated.filter { retained.contains($0.key) }
            remoteFailures = remoteFailures.filter { retained.contains($0.key) }
        }
        return true
    }

    // MARK: - Run loop

    /// Driven by a `.translationTask` modifier for one specific source
    /// language. Returns when the task is cancelled (configuration changed,
    /// session closed, or module unmounted).
    func run(session: TranslationSession, source: Language) async {
        guard let stream, let settings else { return }
        let target = settings.translationTargetLanguage

        log.info("session opened: \(source.rawValue, privacy: .public) → \(target.rawValue, privacy: .public)")

        while !Task.isCancelled {
            guard !settings.useIPhoneForTranscription else { return }
            let work = pending(for: source)
            if work.isEmpty {
                try? await Task.sleep(nanoseconds: 250_000_000) // 250 ms
                continue
            }
            for cap in work {
                if Task.isCancelled { return }
                // Bail if target changed — the session for the new target
                // will handle any remaining work.
                guard settings.translationTargetLanguage == target else { return }
                guard !inFlight.contains(cap.id) else { continue }
                inFlight.insert(cap.id)
                let wasManual = pendingManual[cap.id] != nil
                do {
                    let captureText = cap.text
                    let response = try await session.translate(captureText)
                    guard !settings.useIPhoneForTranscription else { inFlight.remove(cap.id); return }
                    let translated = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !translated.isEmpty {
                        // Hand the source text we actually translated back
                        // to the store. If the bubble's text changed while
                        // we were awaiting, `setTranslation` will drop the
                        // result and we'll re-translate next poll.
                        stream.setTranslation(translated, sourceText: captureText, language: target, forCaptionID: cap.id)
                    }
                    if wasManual {
                        pendingManual.removeValue(forKey: cap.id)
                    }
                } catch {
                    log.warning("translate failed for \(cap.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    permanentlyFailed.insert(cap.id)
                    if wasManual {
                        // Don't requeue forever — surface the failure and let
                        // the user retry via the menu (Re-translate clears
                        // permanentlyFailed before re-enqueueing).
                        pendingManual.removeValue(forKey: cap.id)
                    }
                }
                inFlight.remove(cap.id)
                if wasManual {
                    // Drop the source-language session if it's no longer
                    // serving auto OR any other manual request.
                    recomputeConfigurations()
                }
            }
        }

        log.info("session closed: \(source.rawValue, privacy: .public) → \(target.rawValue, privacy: .public)")
    }
}

// MARK: - Environment plumbing

/// Optional carrier so bubble-level views can call `requestManualTranslation`
/// without the full singleton being plumbed through every parent. The value
/// is set at the WindowGroup root from `WhisperCaptionApp`; views read it via
/// `@Environment(\.captionTranslator)`.
private struct CaptionTranslatorKey: EnvironmentKey {
    static let defaultValue: CaptionTranslator? = nil
}

extension EnvironmentValues {
    var captionTranslator: CaptionTranslator? {
        get { self[CaptionTranslatorKey.self] }
        set { self[CaptionTranslatorKey.self] = newValue }
    }
}

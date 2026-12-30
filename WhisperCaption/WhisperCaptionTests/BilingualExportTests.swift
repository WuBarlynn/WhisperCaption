import Testing
import Foundation
@testable import WhisperCaption

@Suite("Bilingual history export")
struct BilingualExportTests {
    @Test("Original export omits translations and bilingual export writes each one once")
    @MainActor
    func bilingualExportKeepsOneTranslationPerFinalBubble() throws {
        var session = ChatSession(id: "export-fixture")
        let finals = [
            Caption(source: .system, text: "Could we move the meeting?", language: .en, isFinal: true,
                    translation: "我们可以改会议时间吗？", translationLanguage: .zh),
            Caption(source: .microphone, text: "可以，改到三点。", language: .zh, isFinal: true,
                    translation: "Yes, move it to three.", translationLanguage: .en),
            Caption(source: .system, text: "Draft that must not export", language: .en, isFinal: false)
        ]
        session.captions = finals
        let original = ChatExporter.markdown(for: session, mode: .original)
        #expect(!original.contains("我们可以改会议时间吗？"))
        #expect(!original.contains("Yes, move it to three."))
        #expect(!original.contains("Draft that must not export"))

        let bilingual = ChatExporter.markdown(for: session, mode: .bilingual)
        #expect(bilingual.contains("我们可以改会议时间吗？"))
        #expect(bilingual.contains("Yes, move it to three."))
        #expect(bilingual.components(separatedBy: "我们可以改会议时间吗？").count == 2)
        #expect(bilingual.components(separatedBy: "Yes, move it to three.").count == 2)
        #expect(!bilingual.contains("Draft that must not export"))
    }
}

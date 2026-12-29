import Testing
import Vision
import CoreML
import WhisperLANTransport
@testable import WhisperCaption

@MainActor struct PairingQRCodeTests {
    @Test("Pairing QR survives rendering and decodes to the exact pinned offer")
    func roundTrip() async throws {
        let longHost = Array(repeating: String(repeating: "a", count: 63), count: 3).joined(separator: ".") + "." + String(repeating: "b", count: 61)
        for host in ["mac.local", "2001:db8::1", longHost] {
            let offer = PairingOffer(macId: UUID(), host: host, port: 49173, pin: String(repeating: "a", count: 64), secret: Data(repeating: 7, count: 32))
            let payload = try offer.text(), image = try #require(PairingQRCode.image(for: payload))
            // The settings card displays a 320-point code. Check even a 1x-sized rendition.
            let canvas = try #require(CGContext(data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            canvas.interpolationQuality = .none; canvas.draw(image, in: CGRect(x: 0, y: 0, width: 320, height: 320))
            let rendered = try #require(canvas.makeImage())
            // Keep image decoding off MainActor so it cannot delay networking test deadlines.
            let result = try await Task.detached {
                let request = VNDetectBarcodesRequest(); request.symbologies = [.qr]
                let cpu = try #require(MLComputeDevice.allComputeDevices.first { if case .cpu = $0 { return true }; return false })
                request.setComputeDevice(cpu, for: .main)
                try VNImageRequestHandler(cgImage: rendered).perform([request])
                return request.results?.first?.payloadStringValue
            }.value
            let decoded = try #require(result)
            #expect(decoded == payload)
            let parsed = try PairingOffer.parse(decoded)
            #expect(parsed.pairingId == offer.pairingId && parsed.certificateSha256 == offer.certificateSha256)
            #expect(parsed.pairingSecret == offer.pairingSecret && parsed.host == host)
        }
    }
    @Test("QR renderer refuses unrelated or malformed payloads")
    func invalidPayloads() {
        for text in ["", "https://example.com", "{}", String(repeating: "x", count: 4097)] {
            #expect(PairingQRCode.image(for: text) == nil)
        }
    }
}

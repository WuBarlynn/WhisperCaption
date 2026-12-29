import CoreImage
import CoreImage.CIFilterBuiltins
import WhisperLANTransport

enum PairingQRCode {
    /// Render only a valid pairing offer. The image and its short-lived secret stay in memory.
    static func image(for text: String) -> CGImage? {
        guard (try? PairingOffer.parse(text)) != nil else { return nil }
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(text.utf8); generator.correctionLevel = "M"
        guard let code = generator.outputImage else { return nil }
        let scaled = code.transformed(by: CGAffineTransform(scaleX: 4, y: 4))
        guard let pixels = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        // Four modules of white quiet zone on every side, independent of the surrounding theme.
        let margin = 16, side = pixels.width + margin * 2
        guard let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        canvas.setFillColor(CGColor(gray: 1, alpha: 1)); canvas.fill(CGRect(x: 0, y: 0, width: side, height: side))
        canvas.interpolationQuality = .none
        canvas.draw(pixels, in: CGRect(x: margin, y: margin, width: pixels.width, height: pixels.height))
        return canvas.makeImage()
    }
}

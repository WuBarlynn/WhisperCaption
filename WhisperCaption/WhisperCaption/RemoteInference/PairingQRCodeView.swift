import SwiftUI

struct PairingQRCodeView: View {
    let text: String
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.none).scaledToFit()
                    .frame(maxWidth: 320, maxHeight: 320)
                    .accessibilityLabel("iPhone pairing QR code. Use the text option if scanning is unavailable.")
            } else {
                Text("QR code unavailable. Copy the pairing text below.").font(.caption)
            }
        }
        .onChange(of: text, initial: true) { _, text in image = PairingQRCode.image(for: text) }
    }
}

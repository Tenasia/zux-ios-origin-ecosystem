import SwiftUI
import CoreImage.CIFilterBuiltins
import OrbitKit

struct PairingView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            Text(model.pairingTargetName.map { "Pair with \($0)" } ?? "Pair a device").font(.headline)
            if let uri = model.pairingURI, let qr = Self.qrImage(uri) {
                Image(nsImage: qr).interpolation(.none).resizable()
                    .frame(width: 180, height: 180)
                    .padding(12)
                    .background(.white, in: .rect(cornerRadius: 18))
                    .accessibilityLabel("Pairing QR code")
            }
            if let code = model.pairingCode {
                Text("\(code.prefix(3)) \(code.suffix(3))")
                    .font(.system(size: 32, weight: .semibold))
                    .monospacedDigit()
                    .tracking(-0.9)
            }
            Text("Scan the QR code or enter the code on the other device. It expires in 2 minutes.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let bluetooth = model.bluetoothPairing {
                Text(bluetooth.status).font(.caption).multilineTextAlignment(.center)
                Text("Mac ID: \(bluetooth.fingerprint)").font(.caption.monospaced())
            } else if model.pairingURI != nil {
                Button("Show on Bluetooth") { model.beginBluetoothPairing() }
            }
            Button("Cancel") { model.cancelPairing() }
        }
        .frame(maxWidth: .infinity)
    }

    static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

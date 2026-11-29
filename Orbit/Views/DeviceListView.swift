import SwiftUI
import OrbitKit

extension DeviceKind {
    var symbol: String {
        switch self {
        case .mac: "laptopcomputer"
        case .phone: "iphone"
        case .tablet: "ipad"
        }
    }
}

struct DeviceListView: View {
    let model: AppModel
    let checkForUpdates: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.pairingCode != nil {
                PairingView(model: model)
            } else {
                list
            }
            Divider()
            Button("Check for Updates…", action: checkForUpdates).buttonStyle(.plain)
            Button("Quit Orbit") { NSApplication.shared.terminate(nil) }.buttonStyle(.plain)
        }
        .padding(12)
        .frame(width: 300)
    }

    @ViewBuilder private var list: some View {
        if let error = model.errorText {
            Text(error).font(.caption).foregroundStyle(.red)
        }
        Text("Devices").font(.headline)
        if model.paired.isEmpty {
            Text("No paired devices").foregroundStyle(.secondary)
        }
        ForEach(model.paired) { device in
            HStack {
                Circle().fill(model.isOnline(device.id) ? Color.green : Color.gray.opacity(0.5)).frame(width: 8, height: 8)
                Image(systemName: device.kind.symbol)
                Text(device.name)
                Spacer()
            }
            .contextMenu { Button("Unpair") { model.unpair(device) } }
        }
        Text("Nearby").font(.headline).padding(.top, 4)
        if model.nearby.isEmpty {
            Text("No new devices found").foregroundStyle(.secondary)
        }
        ForEach(model.nearby) { peer in
            HStack {
                Image(systemName: peer.kind.symbol)
                Text(peer.name)
                Spacer()
                Button("Pair") { model.beginPairing() }
            }
        }
    }
}

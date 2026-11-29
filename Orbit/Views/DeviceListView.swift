import SwiftUI
import UniformTypeIdentifiers
import ServiceManagement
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
    @State private var zoneTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.pairingCode != nil {
                PairingView(model: model)
            } else {
                list
            }
            Divider()
            Button("Send File…") { model.pickAndSend() }.buttonStyle(.plain)
            SettingsLink { Text("Settings…") }.buttonStyle(.plain)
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
                Text(device.name).lineLimit(1)
                if model.isMirroring(device.id) {
                    Label("Mirror", systemImage: "rectangle.on.rectangle").font(.caption2).foregroundStyle(Color.accentColor)
                }
                Spacer()
                if model.isOnline(device.id) { AudioControls(model: model, device: device) }
            }
            .contentShape(Rectangle())
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in model.handleDrop(providers, on: device); return true }
            .contextMenu {
                Toggle("Accept screen from this device", isOn: Binding(get: { device.receiveScreen }, set: { model.setReceiveScreen(device, $0) }))
                Toggle("Auto-accept from this device", isOn: Binding(get: { device.autoAccept }, set: { model.setAutoAccept(device, $0) }))
                Button("Unpair") { model.unpair(device) }
            }
        }
        dropZone
        transfers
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

    private var dropZone: some View {
        VStack(spacing: 6) {
            if model.pendingURLs.isEmpty {
                Text("Drop files here").foregroundStyle(.secondary)
            } else {
                Text("Send \(model.pendingURLs.count) file(s) to:").font(.caption)
                ForEach(model.onlineDevices) { device in Button(device.name) { model.choose(device) } }
                Button("Cancel") { model.cancelPending() }
            }
            if let notice = model.notice { Text(notice).font(.caption).foregroundStyle(.orange) }
        }
        .frame(maxWidth: .infinity, minHeight: 56)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4]))
            .foregroundStyle(zoneTargeted ? Color.accentColor : Color.secondary.opacity(0.5)))
        .onDrop(of: [.fileURL], isTargeted: $zoneTargeted) { providers in model.handleDrop(providers, on: nil); return true }
    }

    @ViewBuilder private var transfers: some View {
        ForEach(model.active) { t in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Image(systemName: t.direction == .incoming ? "arrow.down.circle" : "arrow.up.circle")
                    Text("\(t.title) · \(t.peerName)").lineLimit(1)
                    Spacer()
                    Button { model.cancel(t) } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in ProgressView(value: t.progress.fractionCompleted) }
            }
        }
        if !model.recent.isEmpty {
            Text("Recent").font(.headline).padding(.top, 4)
            ForEach(model.recent) { r in
                HStack {
                    Image(systemName: r.ok ? "checkmark.circle" : "exclamationmark.triangle").foregroundStyle(r.ok ? Color.green : Color.orange)
                    Text("\(r.title) · \(r.peerName)").lineLimit(1)
                    Spacer()
                    Text(r.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}


/// Speaker toggle (receive this device's audio), volume and a level meter polled at about 15 Hz.
struct AudioControls: View {
    let model: AppModel
    let device: PairedDevice

    var body: some View {
        HStack(spacing: 6) {
            if model.supportsAudioRx(device.id) {
                let on = model.isSendingMacAudio(device.id)
                Button { model.setSendMacAudio(device, !on) } label: {
                    Image(systemName: "airplayaudio").foregroundStyle(on ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(on ? "Sending this Mac's audio to this device. Click to stop." : "Send this Mac's audio to this device.")
            }
            Button { model.setReceiveAudio(device, !device.receiveAudio) } label: {
                Image(systemName: device.receiveAudio ? "speaker.wave.2.fill" : "speaker.slash")
                    .foregroundStyle(device.receiveAudio ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(device.receiveAudio ? "Playing this device's audio on this Mac. Click to turn off." : "Not playing this device's audio. Click to turn on.")
            Slider(value: Binding(get: { device.volume }, set: { model.setVolume(device, $0) }), in: 0...1)
                .frame(width: 70).controlSize(.mini).disabled(!device.receiveAudio)
            TimelineView(.periodic(from: .now, by: 1.0 / 15)) { _ in
                let level = min(1, Double(model.audioLevel(device.id)) * 3) // RMS of music sits well below full scale
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    Capsule().fill(level > 0.85 ? Color.orange : Color.green).frame(width: 30 * level)
                }
                .frame(width: 30, height: 5)
                .opacity(model.isReceivingAudio(device.id) ? 1 : 0.3)
            }
        }
    }
}

struct SettingsView: View {
    let model: AppModel
    @State private var output: String?
    @State private var latency = 60

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(get: { model.loginItem.isOn }, set: { model.loginItem.setEnabled($0) }))
                if model.loginItem.status == .requiresApproval {
                    HStack {
                        Text("Waiting for approval in System Settings").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items settings") { LoginItem.openSystemSettings() }
                    }
                }
                if let error = model.loginItem.error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            Picker("Send Mac audio", selection: Binding(get: { model.audioMode }, set: { model.setAudioMode($0) })) {
                Text("Mirror (this Mac keeps playing)").tag(TapMode.mirror)
                Text("Move (only the device plays)").tag(TapMode.move)
            }
            HStack {
                Text("System Audio Recording")
                Spacer()
                Text(model.tapStatusText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Button("Open") { model.openAudioCaptureSettings() }
            }
            Button("Permissions and setup…") { model.showOnboarding() }
            Button("Copy Diagnostics") { model.copyDiagnostics() }
            Picker("Audio output", selection: $output) {
                Text("System default").tag(String?.none)
                ForEach(model.outputDevices) { Text($0.name).tag(Optional($0.uid)) }
            }
            .onChange(of: output) { _, uid in model.setOutput(uid: uid) }
            Picker("Audio latency", selection: $latency) {
                ForEach(AudioMixer.latencyPresets, id: \.ms) { Text("\($0.name) (\($0.ms) ms)").tag($0.ms) }
            }
            .onChange(of: latency) { _, ms in model.setLatency(ms: ms) }
        }
        .formStyle(.grouped)
        .frame(width: 420).padding()
        .onAppear { output = model.outputUID; latency = model.latencyMs; model.loginItem.refresh() }
    }
}

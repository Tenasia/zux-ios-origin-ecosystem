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
    let showSettings: () -> Void
    let checkForUpdates: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var zoneTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image("OrbitMark")
                    .resizable().scaledToFit()
                    .frame(width: 23, height: 23)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text("Orbit")
                    .font(.system(size: 23, weight: .semibold))
                    .tracking(-0.7)
                    .accessibilityAddTraits(.isHeader)
            }

            if model.pairingCode != nil {
                PairingView(model: model)
            } else {
                Button { model.pickAndSend() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "paperplane")
                            .offset(x: 0.75, y: -0.5)
                            .accessibilityHidden(true)
                        Text("Send Files…")
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 22)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.onlineDevices.isEmpty)

                ScrollView { content }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: 320)
            }

            footer
        }
        .padding(16)
        .frame(width: 384)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if model.pairingCode == nil {
                Button { model.beginPairing() } label: {
                    Label("Pair a Device…", systemImage: "plus")
                }
            }
            Spacer(minLength: 0)
            Button(action: showSettings) {
                Label("Settings", systemImage: "gearshape")
            }
            Menu {
                Toggle("Keep mirror on top", isOn: Binding(
                    get: { model.mirrorPinned }, set: { model.setMirrorPinned($0) }
                ))
                Button("Check for Updates…", action: checkForUpdates)
                Divider()
                Button("Quit Orbit") { NSApplication.shared.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis")
                    .accessibilityLabel("More options")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .font(.callout.weight(.medium))
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background {
            if reduceTransparency {
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color(nsColor: .controlBackgroundColor))
            } else if #available(macOS 26, *) {
                Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 18))
            } else {
                RoundedRectangle(cornerRadius: 18).fill(.regularMaterial)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            dropZone
            if let error = model.errorText {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            incomingOffers
            VStack(alignment: .leading, spacing: 6) {
                Text("Devices").font(.headline).accessibilityAddTraits(.isHeader)
                if model.paired.isEmpty {
                    Text("No paired devices").foregroundStyle(.secondary)
                }
                ForEach(model.paired) { device in
                    deviceRow(device)
                }
            }
            transfers
            if !model.nearby.isEmpty {
                Text("Nearby").font(.headline)
                ForEach(model.nearby) { peer in
                    HStack {
                        Image(systemName: peer.kind.symbol)
                        Text(peer.name)
                        Spacer()
                        Button("Pair") { model.beginPairing(with: peer) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func deviceRow(_ device: PairedDevice) -> some View {
        let online = model.isOnline(device.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: device.kind.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(.quaternary.opacity(0.55), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(online ? Color.green : Color.secondary)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(online ? "Online" : "Offline")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .help(device.name)
                .layoutPriority(1)
                Spacer(minLength: 6)
                if online {
                    Button("Send Files…") { model.pickAndSend(to: device) }
                        .buttonStyle(.bordered)
                        .font(.callout.weight(.medium))
                        .fixedSize()
                        .accessibilityHint("Choose files to send to \(device.name)")
                }
            }
            if online {
                HStack(spacing: 8) {
                    if model.isMirroring(device.id) {
                        Button { model.showMirror(device.id) } label: {
                            Image(systemName: "rectangle.on.rectangle").foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Show this device’s mirror window")
                        .accessibilityLabel("Show mirror window")
                    }
                    if model.supportsScreenRx(device.id) { screenControl(device) }
                    if model.supportsDeskControl(device.id) { deskControl(device) }
                }
                .font(.callout.weight(.medium))
                AudioControls(model: model, device: device)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.38), in: .rect(cornerRadius: 20))
        .contentShape(.rect(cornerRadius: 20))
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard online else { return false }
            model.handleDrop(providers, on: device)
            return true
        }
        .contextMenu {
            Toggle("Accept screen from this device", isOn: Binding(get: { device.receiveScreen }, set: { model.setReceiveScreen(device, $0) }))
            Toggle("Auto-accept from this device", isOn: Binding(get: { device.autoAccept }, set: { model.setAutoAccept(device, $0) }))
            Button("Unpair") { model.unpair(device) }
        }
    }

    private func deskControl(_ device: PairedDevice) -> some View {
        Menu {
            if model.desk.peer == device.id {
                Button("Stop keyboard & mouse sharing") { model.desk.stop() }
            } else if model.canShareDesk(device.id) {
                Button("Tablet to the left") { model.shareDesk(with: device, edge: .left) }
                Button("Tablet to the right") { model.shareDesk(with: device, edge: .right) }
            } else {
                Text("Allow this Mac’s keyboard & mouse in Orbit on the tablet.")
            }
        } label: {
            Image(systemName: model.desk.peer == device.id ? "keyboard.fill" : "keyboard")
                .foregroundStyle(model.desk.peer == device.id ? Color.accentColor : Color.primary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Share keyboard & mouse across a screen edge. Escape returns to the Mac.")
        .accessibilityLabel("Share keyboard and mouse")
    }

    @ViewBuilder private func screenControl(_ device: PairedDevice) -> some View {
        if model.screenShareTarget == device.id {
            Button { model.stopScreenShare() } label: {
                Image(systemName: "stop.circle.fill").foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .help("Stop sharing this Mac’s screen")
            .accessibilityLabel("Stop screen sharing")
        } else {
            Menu {
                Button("Share a Display…") { model.shareScreen(to: device, window: false) }
                Button("Share a Window…") { model.shareScreen(to: device, window: true) }
                if model.extendedDisplayEnabled, device.kind == .tablet {
                    Button("Share an Extended Display…") { model.extendScreen(to: device) }
                }
            } label: { Image(systemName: "display") }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.preparingScreenShare || model.screenShareTarget != nil)
            .help("Share this Mac’s screen")
            .accessibilityLabel("Share screen with \(device.name)")
        }
    }

    @ViewBuilder private var incomingOffers: some View {
        if !model.notifier.offers.isEmpty {
            Text("Incoming").font(.headline)
            ForEach(model.notifier.offers, id: \.id) { offer in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(offer.title) from \(offer.peerName)").lineLimit(2)
                    HStack {
                        Button("Accept") { model.notifier.resolve(offer.id, .accept) }
                        Button("Decline") { model.notifier.resolve(offer.id, .decline) }
                    }
                }
            }
        }
    }

    private var dropZone: some View {
        VStack(spacing: 6) {
            Label(
                model.onlineDevices.isEmpty
                    ? "Open Orbit on your phone or tablet on the same Wi-Fi."
                    : "Drop files here to choose a device",
                systemImage: model.onlineDevices.isEmpty ? "wifi" : "tray.and.arrow.down"
            )
            .font(.callout.weight(.medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            if let notice = model.notice ?? model.screenShareError { Text(notice).font(.caption).foregroundStyle(.orange) }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 54)
        .background(zoneTargeted ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.035),
                    in: .rect(cornerRadius: 20))
        .contentShape(.rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20)
            .strokeBorder(zoneTargeted ? Color.accentColor : Color.secondary.opacity(0.45),
                          style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            .allowsHitTesting(false))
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


/// Audio directions are independent. Incoming volume and level belong to the device-to-Mac stream.
struct AudioControls: View {
    let model: AppModel
    let device: PairedDevice

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if model.supportsAudioRx(device.id) {
                    Toggle(isOn: Binding(
                        get: { model.isSendingMacAudio(device.id) },
                        set: { model.setSendMacAudio(device, $0) }
                    )) {
                        Label("Send Mac Audio", systemImage: "speaker.wave.2")
                    }
                    .help("Play this Mac’s audio on \(device.name).")
                }
                Toggle(isOn: Binding(
                    get: { device.receiveAudio },
                    set: { model.setReceiveAudio(device, $0) }
                )) {
                    Label("Allow Device Audio", systemImage: "speaker")
                }
                .help("Allow \(device.name) to send audio to this Mac.")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .font(.callout.weight(.medium))

            HStack(spacing: 8) {
                Text("Device volume").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(get: { device.volume }, set: { model.setVolume(device, $0) }), in: 0...1)
                    .frame(width: 88)
                    .controlSize(.small)
                    .disabled(!device.receiveAudio)
                    .accessibilityLabel("Volume from \(device.name)")
                TimelineView(.periodic(from: .now, by: 1.0 / 15)) { _ in
                    let level = min(1, Double(model.audioLevel(device.id)) * 3)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.25))
                        Capsule().fill(level > 0.85 ? Color.orange : Color.green).frame(width: 30 * level)
                    }
                    .frame(width: 30, height: 5)
                    .opacity(model.isReceivingAudio(device.id) ? 1 : 0.3)
                }
                .accessibilityHidden(true)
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
            Section("File sharing") {
                LabeledContent("Download folder") {
                    Text(model.downloadFolder.path(percentEncoded: false))
                        .lineLimit(1).truncationMode(.middle)
                        .help(model.downloadFolder.path)
                }
                HStack {
                    Button("Choose Folder…") { model.chooseDownloadFolder() }
                    Button("Use Default") { model.resetDownloadFolder() }
                }
            }
            Section("Screen sharing") {
                Toggle("Keep mirror windows on top", isOn: Binding(get: { model.mirrorPinned }, set: { model.setMirrorPinned($0) }))
                Picker("Outgoing video codec", selection: Binding(get: { model.screenCodec }, set: { model.setScreenCodec($0) })) {
                    Text("HEVC").tag(ScreenCodec.hevc)
                    Text("H.264").tag(ScreenCodec.h264)
                }
                ForEach(model.paired) { device in
                    Toggle("Accept screen from \(device.name)", isOn: Binding(
                        get: { device.receiveScreen }, set: { model.setReceiveScreen(device, $0) }
                    ))
                }
            }
            Section("Labs") {
                Toggle("Enable extended display sharing", isOn: Binding(
                    get: { model.extendedDisplayEnabled }, set: { model.setExtendedDisplay($0) }
                ))
                if model.extendedDisplayEnabled {
                    LabeledContent("Extended display size") {
                        TextField("Width", value: Binding(get: { model.extendedWidth },
                            set: { model.setExtendedSize(width: $0, height: model.extendedHeight) }), format: .number.grouping(.never))
                            .frame(width: 64).accessibilityLabel("Width in pixels")
                        Text("×")
                        TextField("Height", value: Binding(get: { model.extendedHeight },
                            set: { model.setExtendedSize(width: model.extendedWidth, height: $0) }), format: .number.grouping(.never))
                            .frame(width: 64).accessibilityLabel("Height in pixels")
                    }
                }
            }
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
        .frame(width: 510, height: 570).padding()
        .onAppear { output = model.outputUID; latency = model.latencyMs; model.loginItem.refresh() }
    }
}

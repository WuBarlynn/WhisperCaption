import SwiftUI
import WhisperLANTransport

struct IPhoneSettingsCard: View {
    @Environment(SettingsStore.self) private var store
    @Environment(CaptionStream.self) private var stream
    @ObservedObject private var hub = RemoteInferenceCoordinator.shared.hub
    @ObservedObject private var coordinator = RemoteInferenceCoordinator.shared
    @State private var host = RemoteInferenceCoordinator.defaultHost
    var body: some View {
        @Bindable var store = store
        SettingsCard(title: "iPhone recognition", footer: "English only. Your system audio and enabled Mac microphone are sent to the paired iPhone over the local network. Keep its app open and load a model there. Live drafts update before final captions; Translation also runs locally on the iPhone; the Mac displays the returned original and translation. Update both apps to 0.5.0 for live captions. Changes apply on next Start.") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Use iPhone for speech recognition", isOn: $store.useIPhoneForTranscription)
                    .disabled(stream.state.isRunning || stream.state.isBusy)
                if store.useIPhoneForTranscription {
                    Text(hub.status).textSelection(.enabled)
                    if hub.running { Text("Discover as: \(hub.discoveryName)").font(.caption).textSelection(.enabled) }
                    Text(hub.translationStatus).font(.caption).foregroundStyle(.secondary)
                    Text(coordinator.status).font(.caption).foregroundStyle(.secondary)
                    TextField("Mac hostname or LAN IP", text: $host).disabled(hub.running)
                    HStack {
                        Button(hub.running ? "Stop pairing service" : "Start pairing service") {
                            if hub.running { hub.stop() } else { hub.start(host: host) }
                        }.disabled(stream.state.isRunning || stream.state.isBusy)
                        Button("Pair iPhone") { hub.beginPairing() }.disabled(!hub.running || stream.state.isRunning)
                    }
                    if !hub.pairingText.isEmpty {
                        Text("Scan with the iPhone app, then allow pairing here. This code expires after 120 seconds.").font(.caption)
                        PairingQRCodeView(text: hub.pairingText)
                        DisclosureGroup("Pair using text instead") {
                            Text(hub.pairingText).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                        Button("Cancel pairing") { hub.cancelPairing() }
                    }
                    if let name = hub.pendingName {
                        HStack {
                            Text("Request: \(name)")
                            Button("Allow") { Task { await hub.approve() } }
                            Button("Reject") { hub.reject() }
                        }
                    }
                    if let name = hub.connectedName { Text("Connected: \(name)").foregroundStyle(.green) }
                    DisclosureGroup("Transport open-source licenses") {
                        Text((Bundle.main.url(forResource: "TransportNotices", withExtension: "txt")
                            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }) ?? "License file unavailable")
                            .font(.caption).textSelection(.enabled)
                    }
                    ForEach(hub.peers) { peer in
                        HStack {
                            Text(peer.name)
                            Text(String(peer.remoteId.uuidString.prefix(8))).font(.caption)
                            Button("Revoke", role: .destructive) { hub.revoke(peer.id) }
                        }
                    }
                }
            }
        }
    }
}

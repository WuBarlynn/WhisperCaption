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
        SettingsCard(title: "iPhone recognition", footer: "Audio is sent only to the paired iPhone on the local network. English mode keeps the v4 path and needs an .en model. 中英双向字幕 needs v5 on both ends plus a multilingual base/small model, and keeps the original target-language preference. Live drafts update before finals; translation runs locally on the iPhone. Changes apply on next Start.") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Use iPhone for speech recognition", isOn: $store.useIPhoneForTranscription)
                    .disabled(stream.state.isRunning || stream.state.isBusy)
                if store.useIPhoneForTranscription {
                    Toggle("中英双向字幕", isOn: $store.bilingualSubtitlesEnabled)
                        .disabled(stream.state.isRunning || stream.state.isBusy)
                    if store.bilingualSubtitlesEnabled {
                        Text("系统声音 en → 简体中文 · Mac 麦克风 zh → English。采集前会核对 v5 协商与手机多语模型；任一条件不足时停止启动，不发送 PCM。")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("自动翻译系统声音", isOn: $store.autoTranslateSystem)
                        Toggle("自动翻译麦克风", isOn: $store.autoTranslateMicrophone)
                        Text("两路开关仍受总翻译开关控制。关闭总开关后只显示原文，可右键逐条补译；退出双向模式时恢复原目标语言偏好。")
                            .font(.caption).foregroundStyle(.secondary)
                        if hub.connectedName != nil, !hub.supportsBilingual {
                            Label("已连接的手机尚未协商 v5 双向能力，请升级手机端后重新连接。", systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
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

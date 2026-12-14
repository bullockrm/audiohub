import AVFoundation
import SwiftUI

struct SetupView: View {
    @EnvironmentObject var router: AudioRouter

    var body: some View {
        Form {
            Section("Loopback driver") {
                LabeledContent("Installed", value: router.driverInstalled ? "Yes" : "No")
                LabeledContent("Loaded by macOS", value: router.driverLoaded ? "Yes" : "No")
                HStack {
                    Button(router.driverInstalled ? "Reinstall driver…" : "Install driver…") { router.installDriver() }
                    if router.driverInstalled {
                        Button("Uninstall…") { router.uninstallDriver() }
                    }
                }
                Text("Installing asks for your administrator password and restarts the Mac's audio service, so sound cuts out for a second or two. If the devices do not appear afterwards, restart the Mac once.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Permissions") {
                LabeledContent("Microphone", value: micText)
                if router.micStatus == .notDetermined {
                    Button("Ask for access") { router.requestMicrophoneAccess() }
                } else if router.micStatus != .authorized {
                    Button("Open microphone settings") { router.openMicrophoneSettings() }
                }
                Text("macOS counts reading a virtual device as microphone access. AudioHub never records your microphone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open system audio recording settings") { router.openAudioCaptureSettings() }
                Text("Needed to capture individual apps. Allow AudioHub under Privacy & Security, System Audio Recording Only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("System output") {
                Toggle("Make AudioHub Output the Mac's default output", isOn: Binding(
                    get: { router.state.takeOverDefaultOutput },
                    set: { router.setTakeOverDefault($0) }))
                Text("This is what lets the volume keys control monitors that have no volume control of their own. When you quit AudioHub, your real output is restored.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("AudioHub Output follows the output I pick in macOS", isOn: Binding(
                    get: { router.state.mainFollowsSystemOutput },
                    set: { value in router.mutate { $0.mainFollowsSystemOutput = value } }))
                Button("Restore my real output now") { router.restoreDefaultOutputNow() }
                    .help("Use this if AudioHub quit unexpectedly and there is no sound")
            }

            Section("Output priority") {
                Toggle("Switch automatically when a higher-priority output connects", isOn: Binding(
                    get: { router.state.autoSwitchOutput },
                    set: { value in router.mutate(structural: false) { $0.autoSwitchOutput = value } }))
                ForEach(router.state.outputPriority, id: \.self) { uid in
                    HStack(spacing: 8) {
                        Circle().fill(router.isConnected(uid) ? Color.green : Color.gray).frame(width: 8, height: 8)
                        Text(router.displayName(forKnown: uid))
                        if !router.isConnected(uid) {
                            Text("not connected").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { router.movePriority(uid, by: -1) } label: { Image(systemName: "arrow.up") }
                            .buttonStyle(.borderless)
                        Button { router.movePriority(uid, by: 1) } label: { Image(systemName: "arrow.down") }
                            .buttonStyle(.borderless)
                        Button { router.removeFromPriority(uid) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                let candidates = router.candidatesForPriority
                if !candidates.isEmpty {
                    Menu("Add output…") {
                        ForEach(candidates, id: \.uid) { item in
                            Button(item.name) { router.addToPriority(item.uid) }
                        }
                    }
                    .fixedSize()
                }
                Text("Best first. When a listed output connects and ranks above the one AudioHub Output is using, AudioHub Output moves to it. When the output in use disconnects, the best connected one takes over. Choosing an output by hand always wins until the next connect or disconnect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Timing") {
                Toggle("Auto-align latency", isOn: Binding(
                    get: { router.state.autoAlignLatency },
                    set: { value in router.mutate(structural: false) { $0.autoAlignLatency = value } }))
                Text("Delays faster outputs so speakers, displays and headphones are heard together, and tells macOS how late sound arrives so video players can keep picture and sound in sync.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Sample rate", selection: Binding(
                    get: { router.state.sampleRate },
                    set: { value in router.mutate { $0.sampleRate = value } })
                ) {
                    ForEach([44100.0, 48000.0, 88200.0, 96000.0], id: \.self) {
                        Text(String(format: "%g kHz", $0 / 1000)).tag($0)
                    }
                }
                .frame(width: 220)
                Picker("IO buffer", selection: Binding(
                    get: { router.state.ioBufferFrames },
                    set: { router.setIOBufferFrames($0) })
                ) {
                    Text("System default").tag(0)
                    ForEach([32, 64, 128, 256, 512, 1024], id: \.self) { Text("\($0) samples").tag($0) }
                }
                .frame(width: 220)
                Text("Buffer size for AudioHub's own routing. Smaller means less delay to your outputs but more CPU and a higher risk of clicks. 64 or 128 suits live work. Changing it restarts audio briefly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("General") {
                Toggle("Open at login", isOn: Binding(
                    get: { router.launchAtLogin },
                    set: { router.setLaunchAtLogin($0) }))
            }

            if let message = router.actionMessage {
                Section { Text(message).font(.callout) }
            }

            Section {
                HStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 28, height: 28)
                    Text("AudioHub \(Self.version)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
    }

    private static let version: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }()

    private var micText: String {
        switch router.micStatus {
        case .authorized: return "Allowed"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        case .notDetermined: return "Not asked yet"
        @unknown default: return "Unknown"
        }
    }
}

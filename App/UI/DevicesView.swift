import SwiftUI

/// Name, volume, size and removal of one virtual device. Routing is drawn below it by `PatchBay`.
struct DeviceCard: View {
    @EnvironmentObject var router: AudioRouter
    let device: VirtualDevice
    @ViewState private var name = ""
    @ViewState private var confirmDelete = false

    var body: some View {
        let level = router.level(device.uid)
        let present = router.virtualInfo(device.uid) != nil

        VStack(alignment: .leading, spacing: 8) {
            // Title row
            HStack(spacing: 8) {
                if device.isMain {
                    Text(device.name).font(.headline)
                    Text("system default")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                } else {
                    TextField("Name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .font(.headline)
                        .frame(maxWidth: 220)
                        .onSubmit { router.renameDevice(device.uid, to: name) }
                }
                if !present {
                    Text(router.driverLoaded ? "starting…" : "not available")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if device.live {
                    Text("0 ms reported")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Live devices report zero latency, like BlackHole. Audio written to it can be read back in the same IO cycle.")
                } else if let latency = router.deviceLatencyMs[device.uid], latency > 0 {
                    Text("≈ \(Int(latency)) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Delay between an app playing to this device and the sound leaving the outputs. Reported to macOS so video can compensate.")
                }
                if !device.isMain {
                    Button { router.setLive(device.uid, !device.live) } label: {
                        Text("LIVE")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(device.live ? Color.white : Color.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(device.live ? Color.red : Color.secondary.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                        .help("For live production (Logic, Dante, a stream encoder). Reports zero latency like BlackHole, outputs it plays to are never delayed to line up with others, and its channel count is locked so it is never recreated under a running app.")
                    Menu {
                        Button("Add 2 channels") { router.setPairs(device.uid, device.pairs + 1) }
                            .disabled(device.pairs >= AudioHubIDs.maxPairsPerDevice)
                        Button("Remove last 2 channels") { router.setPairs(device.uid, device.pairs - 1) }
                            .disabled(device.pairs <= 1)
                    } label: {
                        Text("\(device.channels) ch").font(.caption.monospacedDigit())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(device.live)
                    .help(device.live ? "Turn off Live to change the channel count." : "Changing the channel count recreates the device. Audio on it stops for a moment, and apps such as Logic must be restarted (or re-select the device) to see the new size.")
                    Button { confirmDelete.toggle() } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .disabled(device.live)
                        .help(device.live ? "Turn off Live to remove this device." : "Remove this device")
                }
            }

            if confirmDelete {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Remove \(device.name)? Its routes go too, and apps using it in other programs lose it.")
                        .font(.caption)
                    Spacer()
                    Button("Cancel") { confirmDelete = false }.controlSize(.small)
                    Button("Remove") { router.removeDevice(device.uid) }
                        .controlSize(.small)
                        .tint(.red)
                        .buttonStyle(.borderedProminent)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
            }

            // Volume
            HStack(spacing: 8) {
                Button {
                    router.setDeviceMute(device.uid, !level.mute)
                } label: {
                    Image(systemName: level.mute ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 18)
                }
                .buttonStyle(.borderless)
                .disabled(!present)
                Slider(
                    value: Binding(get: { Double(level.scalar) }, set: { router.setDeviceVolume(device.uid, scalar: Float($0)) }),
                    in: 0...1)
                    .disabled(!present)
                    .doubleClickReset(
                        Binding(get: { Double(level.scalar) }, set: { router.setDeviceVolume(device.uid, scalar: Float($0)) }),
                        to: 1)
                Text(level.mute ? "muted" : formatDB(level.db, signed: false) + " dB")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .trailing)
            }
            if device.isMain {
                MainOutputPicker()
                Text("The keyboard volume keys and the menu bar slider control this volume.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
        .onAppear { name = device.name }
        .onChange(of: device.name) { _, new in name = new }
    }
}

/// Where AudioHub Output plays: pick an output here instead of in System Settings.
struct MainOutputPicker: View {
    @EnvironmentObject var router: AudioRouter

    var body: some View {
        HStack(spacing: 8) {
            Text("Main output").font(.caption).foregroundStyle(.secondary)
            Picker("Main output", selection: Binding(
                get: { router.systemTargetUID ?? "" },
                set: { if !$0.isEmpty { router.setMainOutput($0) } })
            ) {
                if router.systemTargetUID == nil { Text("Choose…").tag("") }
                ForEach(router.hardwareOutputs) { Text($0.name).tag($0.uid) }
            }
            .labelsHidden()
            .frame(maxWidth: 260)
            Spacer()
        }
    }
}

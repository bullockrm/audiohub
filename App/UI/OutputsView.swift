import SwiftUI

/// One output at a time: preset, parametric EQ, volume, balance, delay.
struct OutputsView: View {
    @EnvironmentObject var router: AudioRouter
    @ViewState private var selectedUID: String?

    var body: some View {
        VStack(spacing: 0) {
            let outputs = orderedOutputs
            HStack(spacing: 8) {
                Text("Output").font(.caption).foregroundStyle(.secondary)
                Picker("Output", selection: Binding(
                    get: { current(in: outputs) ?? "" },
                    set: { selectedUID = $0 })
                ) {
                    ForEach(outputs) { output in
                        Text(label(output)).tag(output.uid)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 320)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()

            if let uid = current(in: outputs), let info = outputs.first(where: { $0.uid == uid }) {
                OutputEditor(info: info).id(uid)
            } else {
                EmptyState(symbol: "speaker.slash", title: "No outputs", message: "Connect an output device.")
            }
        }
    }

    /// Running outputs first, then the rest by name.
    private var orderedOutputs: [AudioDeviceInfo] {
        router.allOutputs.sorted {
            let a = router.isRunning(output: $0.uid), b = router.isRunning(output: $1.uid)
            if a != b { return a }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func current(in outputs: [AudioDeviceInfo]) -> String? {
        if let selectedUID, outputs.contains(where: { $0.uid == selectedUID }) { return selectedUID }
        return outputs.first?.uid
    }

    private func label(_ output: AudioDeviceInfo) -> String {
        var text = output.name
        if router.isRunning(output: output.uid) { text += "  (active)" }
        return text
    }
}

struct OutputEditor: View {
    @EnvironmentObject var router: AudioRouter
    let info: AudioDeviceInfo

    @ViewState private var selectedBand: UUID?
    @ViewState private var isNaming = false
    @ViewState private var newName = ""

    private var uid: String { info.uid }

    var body: some View {
        let settings = router.outputSettings(uid)
        let status = router.presetStatus(uid)

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                statusRow

                // Presets
                HStack(spacing: 8) {
                    presetMenu(status: status)
                    Button("Flat") { router.applyPreset(PresetLibrary.flatID, to: uid) }.controlSize(.small)
                    Spacer()
                    Toggle("EQ", isOn: eqBinding(\.enabled)).toggleStyle(.switch).controlSize(.small)
                }
                if isNaming {
                    HStack {
                        TextField("Preset name", text: $newName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(saveName)
                        Button("Save", action: saveName)
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Cancel") { isNaming = false }
                    }
                }

                // Graph and bands
                EQGraph(eq: eqSettings, selected: $selectedBand)
                HStack(spacing: 8) {
                    Text("Preamp").font(.caption)
                    Slider(value: eqBinding(\.preampDB), in: -24...12).frame(width: 160)
                        .doubleClickReset(eqBinding(\.preampDB), to: 0)
                    Text(formatDB(settings.eq.preampDB) + " dB")
                        .font(.caption.monospacedDigit())
                        .frame(width: 60, alignment: .leading)
                    Spacer()
                    Text("Drag the dots. Double-click the graph to add a band.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                EQBandTable(eq: eqSettings, selected: $selectedBand)

                // Filters
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("Filters")
                    EQFilterRow(title: "High-pass", filter: filterBinding(\.hpf), range: 10...2000)
                    EQFilterRow(title: "Low-pass", filter: filterBinding(\.lpf), range: 1000...22000)
                }

                Divider()

                // Output stage
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("Output")
                    HStack(spacing: 8) {
                        Text("Volume").font(.caption).frame(width: 62, alignment: .leading)
                        Slider(value: binding(\.volumeDB), in: -60...12)
                            .doubleClickReset(binding(\.volumeDB), to: 0)
                        Text(formatDB(settings.volumeDB) + " dB")
                            .font(.caption.monospacedDigit())
                            .frame(width: 64, alignment: .trailing)
                        Toggle("Mute", isOn: binding(\.mute)).toggleStyle(.checkbox)
                    }
                    HStack(spacing: 8) {
                        Text("Balance").font(.caption).frame(width: 62, alignment: .leading)
                        Slider(value: binding(\.balance), in: -1...1)
                            .doubleClickReset(binding(\.balance), to: 0)
                        Text(balanceText(settings.balance))
                            .font(.caption.monospacedDigit())
                            .frame(width: 64, alignment: .trailing)
                        Toggle("Limiter", isOn: binding(\.limiter))
                            .toggleStyle(.checkbox)
                            .help("Stops boosted EQ from clipping")
                    }
                    HStack(spacing: 8) {
                        Text("Delay").font(.caption).frame(width: 62, alignment: .leading)
                        Slider(value: binding(\.delayMs), in: -100...500)
                            .doubleClickReset(binding(\.delayMs), to: 0)
                        NumberField(value: binding(\.delayMs), digits: 0...0, width: 56)
                        Text("ms").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(router.state.autoAlignLatency
                         ? "AudioHub already lines up all outputs automatically. Use this to nudge this output earlier or later than the others, for example to fix a display that delays its own picture."
                         : "Extra delay for this output. Negative values need Auto-align latency (Setup tab).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
        }
    }

    // MARK: Pieces

    private var statusRow: some View {
        HStack(spacing: 10) {
            Circle().fill(statusColor).frame(width: 9, height: 9)
            Text(statusText).font(.caption)
            if let latency = router.outputLatencyMs(uid) {
                Text("≈ \(Int(latency)) ms").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .help("Estimated delay from an app to this output, including AudioHub's alignment")
            }
            Spacer()
            if router.isRunning(output: uid) {
                VStack(spacing: 3) {
                    LevelMeter(peak: { router.outputPeaks(uid).left })
                    LevelMeter(peak: { router.outputPeaks(uid).right })
                }
                .frame(width: 130)
            }
            Button("Forget settings") { router.forgetOutput(uid) }
                .controlSize(.small)
                .help("Reset this output's EQ, volume and delay")
        }
    }

    private var statusColor: Color {
        if router.error(forOutput: uid) != nil { return .orange }
        return router.isRunning(output: uid) ? .green : .gray
    }

    private var statusText: String {
        if let error = router.error(forOutput: uid) { return error }
        if router.isRunning(output: uid) { return "Active" }
        return "Idle: nothing is routed here. Switch this output on for a device on the Devices tab."
    }

    private func presetMenu(status: (preset: EQPreset?, modified: Bool)) -> some View {
        Menu {
            Section("Built-in") {
                ForEach(PresetLibrary.builtIn) { preset in
                    Button(preset.name) { router.applyPreset(preset.id, to: uid) }
                }
            }
            if !router.state.userPresets.isEmpty {
                Section("Yours") {
                    ForEach(router.state.userPresets) { preset in
                        Button(preset.name) { router.applyPreset(preset.id, to: uid) }
                    }
                }
                Menu("Delete preset") {
                    ForEach(router.state.userPresets) { preset in
                        Button(preset.name, role: .destructive) { router.deletePreset(preset.id) }
                    }
                }
            }
            Divider()
            Button("Save current as preset…") {
                newName = ""
                isNaming = true
            }
        } label: {
            Label(presetTitle(status), systemImage: "slider.horizontal.3")
        }
        .fixedSize()
    }

    private func presetTitle(_ status: (preset: EQPreset?, modified: Bool)) -> String {
        guard let preset = status.preset else { return "Custom" }
        return status.modified ? "\(preset.name) (edited)" : preset.name
    }

    private func balanceText(_ balance: Float) -> String {
        if abs(balance) < 0.01 { return "Centre" }
        return balance < 0 ? "L \(Int(-balance * 100))" : "R \(Int(balance * 100))"
    }

    private func saveName() {
        router.savePreset(named: newName, from: uid)
        isNaming = false
    }

    // MARK: Bindings

    private func binding<T>(_ keyPath: WritableKeyPath<OutputSettings, T>) -> Binding<T> {
        Binding(
            get: { router.outputSettings(uid)[keyPath: keyPath] },
            set: { value in router.updateOutput(uid) { $0[keyPath: keyPath] = value } })
    }

    private var eqSettings: Binding<EQSettings> {
        Binding(
            get: { router.outputSettings(uid).eq },
            set: { value in router.updateOutput(uid) { $0.eq = value } })
    }

    private func eqBinding<T>(_ keyPath: WritableKeyPath<EQSettings, T>) -> Binding<T> {
        Binding(
            get: { router.outputSettings(uid).eq[keyPath: keyPath] },
            set: { value in router.updateOutput(uid) { $0.eq[keyPath: keyPath] = value } })
    }

    private func filterBinding(_ keyPath: WritableKeyPath<EQSettings, CutFilter>) -> Binding<CutFilter> {
        eqBinding(keyPath)
    }
}

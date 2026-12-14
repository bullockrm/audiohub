import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Apps: leave them alone (they play to the system output) or send each to a channel pair of one
/// of your virtual devices.
struct AppsView: View {
    @EnvironmentObject var router: AudioRouter
    @ViewState private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Search apps", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Spacer()
                Menu {
                    Toggle("Show all processes", isOn: Binding(
                        get: { router.state.showAllProcesses },
                        set: { value in router.mutate(structural: false) { $0.showAllProcesses = value } }))
                    let hidden = router.hiddenApps
                    if !hidden.isEmpty {
                        Divider()
                        Menu("Hidden apps (\(hidden.count))") {
                            ForEach(hidden, id: \.id) { app in
                                Button("Show \(app.name)") {
                                    router.updateApp(app.id) { $0.hidden = false }
                                }
                            }
                        }
                    }
                } label: {
                    Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Button {
                    addApp()
                } label: {
                    Label("Add app…", systemImage: "plus")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Text("Apps you do not route play to the system output. To give an app its own route, add it to a virtual device on the Routing tab; it is then silent on the system output.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            Divider()

            let rows = filteredRows
            if rows.isEmpty {
                EmptyState(
                    symbol: "waveform.slash",
                    title: search.isEmpty ? "No apps are using audio" : "No match",
                    message: search.isEmpty
                        ? "Apps appear here when they play sound. Use Add app… to pin one that is not running."
                        : "Nothing matches \"\(search)\".")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            AppStripRow(row: row)
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private var filteredRows: [AppRow] {
        let all = router.appRows
        guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        if panel.runModal() == .OK, let url = panel.url { router.addApp(at: url) }
    }
}

struct AppStripRow: View {
    @EnvironmentObject var router: AudioRouter
    let row: AppRow

    var body: some View {
        let strip = router.strip(row.id)
        HStack(spacing: 10) {
            Group {
                if let icon = row.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "app.dashed").resizable().scaledToFit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.name).lineLimit(1)
                    if row.isPlaying {
                        Image(systemName: "waveform").font(.caption2).foregroundStyle(.green)
                    } else if !row.isRunning {
                        Text("not running").font(.caption2).foregroundStyle(.secondary)
                    }
                    if strip.pinned {
                        Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
                if strip.isRouted {
                    LevelMeter(peak: { router.appPeak(row.id) }).frame(width: 110)
                }
            }
            .frame(width: 150, alignment: .leading)

            DestinationLabel(strip: strip)

            Spacer(minLength: 0)

            if strip.isRouted {
                HStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { Double(strip.gainDB) },
                            set: { v in router.updateApp(row.id) { $0.gainDB = Float(v) } }),
                        in: -24...12)
                        .frame(width: 90)
                        .doubleClickReset(
                            Binding(
                                get: { strip.gainDB },
                                set: { v in router.updateApp(row.id) { $0.gainDB = v } }),
                            to: 0)
                    Text(formatDB(strip.gainDB))
                        .font(.system(size: 10, design: .monospaced))
                        .frame(width: 34, alignment: .trailing)
                    Button {
                        router.updateApp(row.id) { $0.mute.toggle() }
                    } label: {
                        Image(systemName: strip.mute ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 18)
                    }
                    .buttonStyle(.borderless)
                    .help(strip.mute ? "Unmute" : "Mute")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contextMenu {
            Button(strip.pinned ? "Unpin" : "Pin to the list") {
                router.updateApp(row.id, name: row.name) { $0.pinned.toggle() }
            }
            Button("Hide this app") {
                router.updateApp(row.id, name: row.name) {
                    $0.hidden = true
                    $0.pinned = false
                }
                if strip.isRouted { router.clearRoutes(row.id) }
            }
        }
    }
}

/// Where an app plays. Routing is changed on the Routing tab.
struct DestinationLabel: View {
    @EnvironmentObject var router: AudioRouter
    let strip: AppStrip

    var body: some View {
        Label(text, systemImage: strip.isRouted ? "arrow.triangle.branch" : "speaker.wave.2")
            .font(.caption)
            .foregroundStyle(strip.isRouted ? .primary : .secondary)
            .lineLimit(1)
            .frame(width: 170, alignment: .leading)
            .help("Change where apps play on the Routing tab")
    }

    private var text: String {
        guard let first = strip.routes.first else { return "System audio" }
        let names = strip.routes.map(\.targetUID).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let name = router.displayName(first.targetUID)
        return names.count > 1 ? "\(name) + \(names.count - 1) more" : name
    }
}

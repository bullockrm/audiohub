import AppKit
import SwiftUI

struct RootView: View {
    @EnvironmentObject var router: AudioRouter
    @ViewState private var tab: Tab = .routing

    enum Tab: String, CaseIterable, Identifiable {
        case routing = "Routing"
        case apps = "Apps"
        case outputs = "Outputs"
        case setup = "Setup"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar()
            Divider()
            Picker("Section", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            Group {
                switch tab {
                case .routing: RoutingView()
                case .apps: AppsView()
                case .outputs: OutputsView()
                case .setup: SetupView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            FooterBar()
        }
        .frame(width: 660, height: 720)
    }
}

// MARK: - Header and footer

struct HeaderBar: View {
    @EnvironmentObject var router: AudioRouter

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "slider.vertical.3").font(.title2)
            VStack(alignment: .leading, spacing: 1) {
                Text("AudioHub").font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Toggle(
                "Enabled",
                isOn: Binding(get: { router.state.engineEnabled }, set: { router.setEngineEnabled($0) })
            )
            .toggleStyle(.switch)
            .labelsHidden()
            .help("Turn AudioHub off to hear your Mac's audio completely untouched")
        }
        .padding(12)
    }

    private var subtitle: String {
        guard router.state.engineEnabled else { return "Off: audio is untouched" }
        guard router.driverLoaded else { return "Loopback driver not loaded (Setup tab)" }
        if let target = router.systemTargetUID {
            let name = router.displayName(target)
            return router.isRunning(output: target) ? "System audio to \(name)" : "\(name): not running"
        }
        return "No output device"
    }
}

struct FooterBar: View {
    @EnvironmentObject var router: AudioRouter

    var body: some View {
        HStack(spacing: 8) {
            if let first = router.problems.first {
                Label(first, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .help(router.problems.joined(separator: "\n"))
            }
            Spacer()
            Button("Retry") { router.reconfigureNow(force: true) }
                .controlSize(.small)
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .controlSize(.small)
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

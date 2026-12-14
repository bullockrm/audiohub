import SwiftUI

/// All routing on one screen: sources on the left (System audio, virtual devices, apps), destinations
/// on the right (outputs, and virtual devices for other programs to record), cables between them.
struct RoutingView: View {
    @EnvironmentObject var router: AudioRouter

    var body: some View {
        ScrollViewReader { scroller in
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Drag between ports to connect. Hover a cable and click × to remove it. Click a port for its connections.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !router.driverLoaded {
                            Label("The AudioHub driver is not loaded, so its devices do not exist yet. Install it on the Setup tab.",
                                  systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        DeviceCard(device: router.state.devices[0])
                        PatchBay()
                        Text("A dashed cable is the automatic route from System audio to the main output. Changing what feeds an output restarts that output for a moment.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        Divider().padding(.vertical, 4)
                        HStack {
                            Text("Virtual devices").font(.headline)
                            Spacer()
                            Button {
                                router.addDevice(named: "AudioHub Device \(router.state.devices.count)")
                                if let added = router.state.devices.last {
                                    withAnimation { scroller.scrollTo(added.uid, anchor: .top) }
                                }
                            } label: {
                                Label("New device", systemImage: "plus")
                            }
                            .controlSize(.small)
                            .disabled(router.state.devices.count >= AudioHubIDs.maxDevices)
                        }
                        Text("Only needed when another program has to pick a device by name: a stream encoder or call app recording a mix, or a DAW playing into AudioHub. Each one appears on both sides above.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ForEach(router.state.devices.dropFirst()) { device in
                            DeviceCard(device: device).id(device.uid)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

// MARK: - Patch bay

private enum Port: Hashable {
    /// An app (bundle ID / process key). Apps have one stereo port.
    case app(String)
    /// A channel pair of a virtual device as a source (AudioHub Output is "System audio").
    case device(String, Int)
    /// A channel pair of a destination: an output, or a virtual device other programs record.
    case dest(String, Int)
}

private struct PortFramesKey: PreferenceKey {
    static let defaultValue: [Port: CGRect] = [:]
    static func reduce(value: inout [Port: CGRect], nextValue: () -> [Port: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct Cable: Hashable {
    let from: Port
    let to: Port
    var automatic = false
    var dim = false
}

private struct OutputNode: Identifiable {
    let id: String
    let name: String
    let connected: Bool
    let pairCount: Int
    let visiblePairs: [Int]
    /// Virtual devices are always listed; outputs only while something plays on them.
    let removable: Bool
}

struct PatchBay: View {
    @EnvironmentObject var router: AudioRouter

    @ViewState private var frames: [Port: CGRect] = [:]
    @ViewState private var drag: (from: Port, point: CGPoint)?
    /// Outputs and apps added with the "Add" menus that have no cable yet.
    @ViewState private var addedOutputs: [String] = []
    @ViewState private var addedApps: [String] = []
    @ViewState private var expanded: Set<String> = []
    @ViewState private var hovered: Cable?

    private static let space = "patchbay"
    /// How far a port pokes out of its card.
    private static let portInset: CGFloat = -15

    var body: some View {
        let apps = appRows
        let cables = self.cables
        let connected = Set(cables.flatMap { [$0.from, $0.to] })
        let outputs = outputNodes(cables)
        let virtualDests = virtualDestinations(cables)

        HStack(alignment: .top, spacing: 0) {
            sourcesColumn(apps, cables: cables, connected: connected).frame(width: 220, alignment: .leading)
            Spacer(minLength: 60)
            destinationsColumn(outputs, virtualDests, connected: connected).frame(width: 236, alignment: .leading)
        }
        // Drawn straight from the preference, so cables follow the ports in the same frame.
        .overlayPreferenceValue(PortFramesKey.self) { frames in
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for cable in cables {
                        guard case let (a, b)? = ends(of: cable, in: frames) else { continue }
                        let hot = cable == hovered
                        context.stroke(
                            curve(from: a, to: b),
                            with: .color(Color.accentColor.opacity(cable.dim ? 0.3 : 0.85)),
                            style: StrokeStyle(lineWidth: hot ? 4 : 2, lineCap: .round, dash: cable.automatic ? [5, 4] : []))
                    }
                    if let drag, let a = frames[drag.from] {
                        context.stroke(
                            curve(from: CGPoint(x: a.midX, y: a.midY), to: drag.point),
                            with: .color(Color.accentColor.opacity(0.6)),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 3]))
                    }
                }
                .allowsHitTesting(false)

                if let cable = hovered, drag == nil, case let (a, b)? = ends(of: cable, in: frames) {
                    Button { remove(cable) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.red)
                    }
                    .buttonStyle(.plain)
                    .help(cable.automatic ? "Remove (System audio stops following the main output)" : "Remove this connection")
                    // The curve is symmetric, so its midpoint is halfway between the ends.
                    .position(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                }
            }
        }
        .coordinateSpace(.named(Self.space))
        .onContinuousHover(coordinateSpace: .named(Self.space)) { phase in
            switch phase {
            case .active(let point): hovered = cable(near: point, in: cables)
            case .ended: hovered = nil
            }
        }
        .onPreferenceChange(PortFramesKey.self) { frames = $0 } // for hit-testing drops and hover
    }

    // MARK: Columns

    private func sourcesColumn(_ apps: [AppRow], cables: [Cable], connected: Set<Port>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Sources")
            ForEach(router.state.devices) { device in
                DeviceSourceNode(
                    device: device,
                    visiblePairs: visiblePairs(device.uid, count: device.pairs, used: cables.compactMap {
                        if case let .device(uid, pair) = $0.from, uid == device.uid { return pair } else { return nil }
                    }),
                    expanded: expandedBinding("src:" + device.uid)
                ) { pair in
                    port(.device(device.uid, pair), connected: connected.contains(.device(device.uid, pair)))
                        .padding(.trailing, Self.portInset)
                }
            }
            ForEach(apps) { row in
                SourceNode(row: row, remove: {
                    addedApps.removeAll { $0 == row.id }
                    router.clearRoutes(row.id)
                }) {
                    port(.app(row.id), connected: connected.contains(.app(row.id))).padding(.trailing, Self.portInset)
                }
            }
            Menu {
                let shown = Set(apps.map(\.id))
                let candidates = router.appRows.filter { !shown.contains($0.id) }
                ForEach(candidates) { row in
                    Button(row.name) { addedApps.append(row.id) }
                }
                if candidates.isEmpty { Text("No other apps") }
            } label: {
                Label("Add app", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)
            .help("Give an app its own route. Apps without one play as part of System audio.")
        }
    }

    private func destinationsColumn(_ outputs: [OutputNode], _ virtualDests: [OutputNode], connected: Set<Port>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Outputs")
            ForEach(outputs) { destinationNode($0, connected: connected) }
            if outputs.isEmpty {
                Text("Not playing anywhere").font(.caption).foregroundStyle(.secondary)
            }
            Menu {
                let shown = Set(outputs.map(\.id))
                let candidates = router.allOutputs.filter { !$0.isAudioHub && !shown.contains($0.uid) }
                ForEach(candidates) { output in
                    Button(output.name) { addedOutputs.append(output.uid) }
                }
                if candidates.isEmpty { Text("No other outputs") }
            } label: {
                Label("Add output", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)

            if !virtualDests.isEmpty {
                SectionTitle("To other programs").padding(.top, 6)
                ForEach(virtualDests) { destinationNode($0, connected: connected) }
            }
        }
    }

    private func destinationNode(_ node: OutputNode, connected: Set<Port>) -> some View {
        OutputNodeView(
            node: node,
            expanded: expandedBinding("dst:" + node.id),
            remove: node.removable ? {
                addedOutputs.removeAll { $0 == node.id }
                router.disconnectEverything(into: node.id)
            } : nil
        ) { pair in
            port(.dest(node.id, pair), connected: connected.contains(.dest(node.id, pair)))
                .padding(.leading, Self.portInset)
        }
    }

    private func expandedBinding(_ key: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(key) }, set: { if $0 { expanded.insert(key) } else { expanded.remove(key) } })
    }

    // MARK: Ports

    private func port(_ port: Port, connected: Bool) -> some View {
        let target = drag.map { canJoin($0.from, port) } ?? false
        return Circle()
            .fill(connected ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
            .overlay(Circle().stroke(connected || target ? Color.accentColor : Color.secondary, lineWidth: target ? 3 : 1.5))
            .frame(width: 11, height: 11)
            .padding(5)
            .contentShape(Rectangle())
            .background(GeometryReader { geo in
                Color.clear.preference(key: PortFramesKey.self, value: [port: geo.frame(in: .named(Self.space))])
            })
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
                    .onChanged { drag = (port, $0.location) }
                    .onEnded { value in
                        drag = nil
                        if hypot(value.translation.width, value.translation.height) < 4 {
                            let items = menu(for: port)
                            Task { @MainActor in PopupMenu.show(items) }
                        } else if let hit = frames.first(where: { $0.value.insetBy(dx: -6, dy: -6).contains(value.location) }) {
                            join(port, hit.key)
                        }
                    }
            )
    }

    private func canJoin(_ a: Port, _ b: Port) -> Bool {
        switch (a, b) {
        case let (.app, .dest(uid, _)), let (.dest(uid, _), .app):
            return uid != AudioHubIDs.mainDeviceUID
        case let (.device(device, _), .dest(uid, _)), let (.dest(uid, _), .device(device, _)):
            return router.canLink(device: device, output: uid)
        default:
            return false
        }
    }

    private func join(_ a: Port, _ b: Port) {
        guard canJoin(a, b) else { return }
        switch (a, b) {
        case let (.app(app), .dest(uid, pair)), let (.dest(uid, pair), .app(app)):
            router.addRoute(app, name: appName(app), AppRoute(targetUID: uid, pair: pair))
            addedApps.removeAll { $0 == app }
        case let (.device(device, pair), .dest(uid, outputPair)), let (.dest(uid, outputPair), .device(device, pair)):
            router.connect(device: device, pair: pair, output: uid, outputPair: outputPair)
        default:
            break
        }
        addedOutputs.removeAll { if case let .dest(uid, _) = b { return $0 == uid } else { return false } }
    }

    // MARK: Port menus

    /// Every destination with its pair count: outputs first, then virtual devices.
    private var allDestinations: [(uid: String, name: String, pairs: Int)] {
        router.allOutputs.filter { !$0.isAudioHub }.map { ($0.uid, $0.name, max($0.outputChannels / 2, 1)) }
            + router.state.devices.dropFirst().map { ($0.uid, $0.name, $0.pairs) }
    }

    private func menu(for port: Port) -> [PopupMenuItem] {
        switch port {
        case .app(let app):
            let routes = router.strip(app).routes
            var items: [PopupMenuItem] = [.header("Play \(appName(app)) on")]
            for d in allDestinations {
                let used = routes.filter { $0.targetUID == d.uid }.map(\.pair)
                let toggle = { (pair: Int) in
                    let route = AppRoute(targetUID: d.uid, pair: pair)
                    if routes.contains(route) { router.removeRoute(app, route) } else { router.addRoute(app, name: appName(app), route) }
                }
                if d.pairs == 1 {
                    items.append(PopupMenuItem(title: d.name, checked: !used.isEmpty) { toggle(0) })
                } else {
                    items.append(PopupMenuItem(title: d.name, checked: !used.isEmpty, children: (0..<d.pairs).map { pair in
                        PopupMenuItem(title: VirtualDevice.pairName(pair), checked: used.contains(pair)) { toggle(pair) }
                    }))
                }
            }
            items.append(.separator)
            items.append(PopupMenuItem(title: "Back to System audio", checked: routes.isEmpty) { router.clearRoutes(app) })
            return items

        case let .device(device, pair):
            let name = router.state.device(device).map { $0.isMain ? "System audio" : "\($0.name) · \($0.pairLabel(pair))" } ?? device
            var items: [PopupMenuItem] = [.header("Play \(name) on")]
            for d in allDestinations where d.uid != device {
                let used = router.outputPairs(device: device, pair: pair, output: d.uid)
                let enabled = !used.isEmpty || router.canLink(device: device, output: d.uid)
                let toggle = { (outputPair: Int) in
                    if used.contains(outputPair) {
                        router.disconnect(device: device, pair: pair, output: d.uid, outputPair: outputPair)
                    } else {
                        router.connect(device: device, pair: pair, output: d.uid, outputPair: outputPair)
                    }
                }
                if d.pairs == 1 {
                    items.append(PopupMenuItem(title: d.name, checked: !used.isEmpty, enabled: enabled) { toggle(0) })
                } else {
                    items.append(PopupMenuItem(
                        title: d.name, checked: !used.isEmpty, enabled: enabled,
                        children: (0..<d.pairs).map { outputPair in
                            PopupMenuItem(title: VirtualDevice.pairName(outputPair), checked: used.contains(outputPair)) { toggle(outputPair) }
                        }))
                }
            }
            if items.count == 1 { items.append(.header("No outputs available")) }
            return items

        case let .dest(uid, outputPair):
            let pairs = allDestinations.first { $0.uid == uid }?.pairs ?? 1
            let title = pairs == 1 ? router.displayName(uid) : "\(router.displayName(uid)) · \(VirtualDevice.pairName(outputPair))"
            var items: [PopupMenuItem] = [.header("\(title) plays")]
            for device in router.state.devices where device.uid != uid {
                let enabled = router.canLink(device: device.uid, output: uid)
                for pair in 0..<device.pairs {
                    let on = router.hasLink(device: device.uid, pair: pair, output: uid, outputPair: outputPair)
                    let name = device.isMain ? "System audio" : "\(device.name) · \(device.pairLabel(pair))"
                    items.append(PopupMenuItem(title: name, checked: on, enabled: on || enabled) {
                        if on {
                            router.disconnect(device: device.uid, pair: pair, output: uid, outputPair: outputPair)
                        } else {
                            router.connect(device: device.uid, pair: pair, output: uid, outputPair: outputPair)
                        }
                    })
                }
            }
            let apps = router.appRows
            if !apps.isEmpty {
                let route = AppRoute(targetUID: uid, pair: outputPair)
                items.append(.separator)
                items.append(PopupMenuItem(title: "Apps", children: apps.map { row in
                    let on = router.strip(row.id).routes.contains(route)
                    return PopupMenuItem(title: row.name, checked: on) {
                        if on { router.removeRoute(row.id, route) } else { router.addRoute(row.id, name: row.name, route) }
                    }
                }))
            }
            if addedOutputs.contains(uid) {
                items.append(.separator)
                items.append(PopupMenuItem(title: "Remove from this view") { addedOutputs.removeAll { $0 == uid } })
            }
            return items
        }
    }

    // MARK: Actions

    private func remove(_ cable: Cable) {
        hovered = nil
        switch (cable.from, cable.to) {
        case let (.app(app), .dest(uid, pair)):
            router.removeRoute(app, AppRoute(targetUID: uid, pair: pair))
        case let (.device(device, pair), .dest(uid, outputPair)):
            router.disconnect(device: device, pair: pair, output: uid, outputPair: outputPair)
        default:
            break
        }
    }

    // MARK: Data

    private func ends(of cable: Cable, in frames: [Port: CGRect]) -> (CGPoint, CGPoint)? {
        guard let a = frames[cable.from], let b = frames[cable.to] else { return nil }
        return (CGPoint(x: a.midX, y: a.midY), CGPoint(x: b.midX, y: b.midY))
    }

    /// The cable passing within a few points of `point`, if any.
    private func cable(near point: CGPoint, in cables: [Cable]) -> Cable? {
        var best: (cable: Cable, distance: CGFloat)?
        for cable in cables {
            guard case let (a, b)? = ends(of: cable, in: frames) else { continue }
            let path = curve(from: a, to: b)
            // Sample the curve; 32 points is plenty at these lengths.
            for i in 0...32 {
                guard let p = path.trimmedPath(from: 0, to: CGFloat(i) / 32).currentPoint else { continue }
                let d = hypot(p.x - point.x, p.y - point.y)
                if d < 8, d < (best?.distance ?? .infinity) { best = (cable, d) }
            }
        }
        return best?.cable
    }

    private func appName(_ id: String) -> String {
        router.appRows.first { $0.id == id }?.name ?? router.strip(id).name ?? id
    }

    /// Apps with their own routes, plus ones just added from the menu.
    private var appRows: [AppRow] {
        let rows = router.appRows
        return rows.filter { router.strip($0.id).isRouted }
            + addedApps.compactMap { id in rows.first { $0.id == id && !router.strip(id).isRouted } }
    }

    /// All pairs when there are few (or the node is expanded), otherwise just the used ones.
    private func visiblePairs(_ key: String, count: Int, used: [Int]) -> [Int] {
        guard count > 4, !expanded.contains("src:" + key), !expanded.contains("dst:" + key) else { return Array(0..<count) }
        let set = Set(used)
        return set.isEmpty ? [0] : set.sorted()
    }

    private func usedPairs(of uid: String, in cables: [Cable]) -> [Int] {
        cables.compactMap { if case let .dest(d, pair) = $0.to, d == uid { return pair } else { return nil } }
    }

    /// Real outputs (and other programs' virtual devices such as BlackHole or Dante) with something
    /// playing on them, in the order they were connected (the automatic main output first), then
    /// ones added from the menu without a cable yet.
    private func outputNodes(_ cables: [Cable]) -> [OutputNode] {
        let links = router.effectiveLinks.filter { !router.state.isVirtual($0.outputUID) }
        var uids: [String] = []
        for link in links.filter(router.isAutomatic) + links where !uids.contains(link.outputUID) {
            uids.append(link.outputUID)
        }
        let appTargets = router.state.apps.sorted { $0.key < $1.key }.flatMap { $0.value.routes.map(\.targetUID) }
        for uid in appTargets where !router.state.isVirtual(uid) && !uids.contains(uid) { uids.append(uid) }
        uids += addedOutputs.filter { !uids.contains($0) }

        return uids.map { uid in
            let info = router.devices.device(uid: uid)
            let used = usedPairs(of: uid, in: cables)
            let count = info.map { max($0.outputChannels / 2, 1) } ?? ((used.max() ?? 0) + 1)
            return OutputNode(id: uid, name: router.displayName(uid), connected: info != nil, pairCount: count,
                              visiblePairs: visiblePairs(uid, count: count, used: used), removable: true)
        }
    }

    /// AudioHub's own extra devices, always listed so things can be sent to them.
    private func virtualDestinations(_ cables: [Cable]) -> [OutputNode] {
        router.state.devices.dropFirst().map { device in
            OutputNode(id: device.uid, name: device.name, connected: router.virtualInfo(device.uid) != nil,
                       pairCount: device.pairs,
                       visiblePairs: visiblePairs(device.uid, count: device.pairs, used: usedPairs(of: device.uid, in: cables)),
                       removable: false)
        }
    }

    private var cables: [Cable] {
        var result: [Cable] = []
        for link in router.effectiveLinks {
            result.append(Cable(
                from: .device(link.deviceUID, link.pair), to: .dest(link.outputUID, link.outputPair),
                automatic: router.isAutomatic(link), dim: router.outputSettings(link.outputUID).mute))
        }
        for row in router.appRows {
            let strip = router.strip(row.id)
            for route in strip.routes {
                result.append(Cable(from: .app(row.id), to: .dest(route.targetUID, route.pair), dim: strip.mute))
            }
        }
        return result
    }

    private func curve(from a: CGPoint, to b: CGPoint) -> Path {
        let dx = max(abs(b.x - a.x) * 0.5, 24) * (b.x >= a.x ? 1 : -1)
        var path = Path()
        path.move(to: a)
        path.addCurve(to: b, control1: CGPoint(x: a.x + dx, y: a.y), control2: CGPoint(x: b.x - dx, y: b.y))
        return path
    }
}

// MARK: - Nodes

/// An app: meter, gain and mute, with its output port on the right.
private struct SourceNode<PortView: View>: View {
    @EnvironmentObject var router: AudioRouter
    let row: AppRow
    let remove: () -> Void
    @ViewBuilder let port: () -> PortView

    var body: some View {
        let strip = router.strip(row.id)
        let gain = Binding(get: { strip.gainDB }, set: { v in router.updateApp(row.id) { $0.gainDB = v } })
        HStack(spacing: 6) {
            Group {
                if let icon = row.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "app.dashed").resizable().scaledToFit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 3) {
                    Text(row.name).font(.caption.weight(.semibold)).lineLimit(1)
                    if !row.isRunning {
                        Text("off").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button {
                        router.updateApp(row.id) { $0.mute.toggle() }
                    } label: {
                        Image(systemName: strip.mute ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(strip.mute ? Color.orange : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(strip.mute ? "Unmute" : "Mute")
                    RemoveButton(help: "Remove all of this app's routes (it plays with System audio again)", action: remove)
                }
                LevelMeter(peak: { router.appPeak(row.id) }, height: 3)
                Slider(value: gain, in: -24...12)
                    .controlSize(.mini)
                    .doubleClickReset(gain, to: 0)
                    .help("Gain \(formatDB(strip.gainDB)) dB. Double-click to reset.")
            }
            port()
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
    }
}

/// A virtual device as a source (System audio is AudioHub Output), with one port per channel pair.
private struct DeviceSourceNode<PortView: View>: View {
    @EnvironmentObject var router: AudioRouter
    let device: VirtualDevice
    let visiblePairs: [Int]
    @Binding var expanded: Bool
    @ViewBuilder let port: (Int) -> PortView

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: device.isMain ? "macwindow" : "rectangle.connected.to.line.below").frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(device.isMain ? "System audio" : device.name).font(.caption.weight(.semibold)).lineLimit(1)
                        if device.live {
                            Text("LIVE").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Capsule().fill(Color.red))
                        }
                    }
                    Text(device.isMain ? "Apps without their own route" : "What programs play into it")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if device.pairs == 1 { port(0) }
            }
            if device.pairs > 1 {
                ForEach(visiblePairs, id: \.self) { pair in
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        Text(VirtualDevice.pairName(pair)).font(.caption2.monospacedDigit())
                        port(pair)
                    }
                }
                if device.pairs > 4 {
                    Button(expanded ? "Show used channels" : "Show all \(device.channels) channels") { expanded.toggle() }
                        .buttonStyle(.link)
                        .font(.caption2)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
    }
}

/// A destination (an output, or a virtual device for other programs to record): meter, volume and
/// mute, with one input port per channel pair.
private struct OutputNodeView<PortView: View>: View {
    @EnvironmentObject var router: AudioRouter
    let node: OutputNode
    @Binding var expanded: Bool
    let remove: (() -> Void)?
    @ViewBuilder let port: (Int) -> PortView

    var body: some View {
        let settings = router.outputSettings(node.id)
        let volume = Binding(get: { settings.volumeDB }, set: { v in router.updateOutput(node.id) { $0.volumeDB = v } })
        // A virtual device can also be fed by apps mixed straight into it.
        let running = router.isRunning(output: node.id) || router.isRunning(injector: node.id)

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(router.error(forOutput: node.id) != nil ? Color.orange : (running ? Color.green : Color.gray))
                    .frame(width: 7, height: 7)
                Text(node.name).font(.caption.weight(.semibold)).lineLimit(1)
                if !node.connected {
                    Text("disconnected").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button {
                    router.updateOutput(node.id) { $0.mute.toggle() }
                } label: {
                    Image(systemName: settings.mute ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(settings.mute ? Color.orange : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(settings.mute ? "Unmute" : "Mute")
                if let remove { RemoveButton(help: "Remove everything playing here", action: remove) }
            }
            .help(router.error(forOutput: node.id) ?? "")
            if running {
                VStack(spacing: 2) {
                    LevelMeter(peak: { router.outputPeaks(node.id).left }, height: 3)
                    LevelMeter(peak: { router.outputPeaks(node.id).right }, height: 3)
                }
            }
            HStack(spacing: 4) {
                Slider(value: volume, in: -60...12)
                    .controlSize(.mini)
                    .doubleClickReset(volume, to: 0)
                Text(formatDB(settings.volumeDB))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }
            ForEach(node.visiblePairs, id: \.self) { pair in
                HStack(spacing: 4) {
                    port(pair)
                    Text(node.pairCount == 1 ? "Stereo" : VirtualDevice.pairName(pair))
                        .font(.caption2.monospacedDigit())
                    Spacer(minLength: 0)
                }
            }
            if node.pairCount > 4 {
                Button(expanded ? "Show used channels" : "Show all \(node.pairCount * 2) channels") { expanded.toggle() }
                    .buttonStyle(.link)
                    .font(.caption2)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
    }
}

private struct RemoveButton: View {
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(help)
    }
}

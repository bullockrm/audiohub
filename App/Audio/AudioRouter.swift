import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import ServiceManagement

/// One row in the Apps list.
struct AppRow: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
    let isRunning: Bool
    let isPlaying: Bool
    let kind: AudioApp.Kind?
}

/// Current volume state of a virtual device, as stored in the driver's controls.
struct DeviceLevel: Equatable {
    var db: Float
    var scalar: Float
    var mute: Bool

    /// Gain applied in our signal chain (silence at the bottom of the control's range).
    var isSilent: Bool { mute || db <= -79.5 }
}

/// The brain of the app.
///
///   Apps / system  ->  virtual devices (channel pairs)  ->  outputs (real or virtual)
///
/// * The system mix reaches a virtual device by itself: AudioHub Output is the Mac's default
///   output, so everything an app plays lands in it.
/// * Apps can also be pulled out with a process tap and written into any other virtual device
///   (an `InjectorEngine` per device).
/// * Every output that is fed by at least one virtual-device pair gets an `OutputEngine`: EQ,
///   volume, delay, then the output device.
///
/// Engines are rebuilt only when their *structure* changes (who feeds whom); everything else (EQ,
/// gains, delays) is pushed live to the realtime side.
@MainActor
final class AudioRouter: ObservableObject {
    static let shared = AudioRouter()

    @Published var state: AppState {
        didSet { if state != oldValue { store.scheduleSave(state) } }
    }
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var driverInstalled = DriverInstaller.isInstalled
    @Published private(set) var driverLoaded = DriverControl.isLoaded
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// Reading a virtual device's input counts as microphone access to macOS.
    @Published private(set) var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published private(set) var deviceLevels: [String: DeviceLevel] = [:]
    @Published private(set) var deviceLatencyMs: [String: Double] = [:]
    @Published var actionMessage: String?

    let devices = DeviceMonitor()
    let catalog = AudioProcessCatalog()

    private let store = StateStore.shared
    private var outputEngines: [String: OutputEngine] = [:]
    private var injectorEngines: [String: InjectorEngine] = [:]
    private var failed: [String: (config: String, attempts: Int)] = [:]
    private var lastPushed: [DriverDevice]?
    private var failedPush: [DriverDevice]?
    private var driverPushInFlight = false
    private let driverQueue = audioTeardownQueue
    private var volumeWatches: [String: (object: AudioObjectID, listeners: [PropertyListener])] = [:]
    private var iconCache: [String: NSImage] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var serviceListener: PropertyListener?
    private var reconfigureTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var started = false
    private var seenHardware: Set<String>?
    private var rateWatches: [String: (object: AudioObjectID, listener: PropertyListener)] = [:]

    private init() {
        var loaded = StateStore.shared.load()
        loaded.normalize()
        self.state = loaded

        devices.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        catalog.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        devices.onChange = { [weak self] in self?.devicesChanged() }
        catalog.onChange = { [weak self] in self?.scheduleReconfigure() }

        // coreaudiod restarted (driver install, crash): every tap, aggregate and device is gone.
        serviceListener = PropertyListener(
            object: CA.system,
            address: CA.address(kAudioHardwarePropertyServiceRestarted)
        ) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.lastPushed = nil
                self.volumeWatches.removeAll()
                self.devices.refresh()
                self.reconfigureNow(force: true)
            }
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        devices.refresh()
        catalog.refresh()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { self.shutdown() }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.devices.refresh()
                self?.reconfigureNow(force: true)
            }
        }
        requestMicrophoneAccess()
        reconfigureNow()
    }

    func requestMicrophoneAccess() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        guard micStatus == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                self.reconfigureNow(force: true)
            }
        }
    }

    func shutdown() {
        reconfigureTask?.cancel()
        retryTask?.cancel()
        for engine in injectorEngines.values { engine.stop() } // destroys the taps, so apps are unmuted
        for engine in outputEngines.values { engine.stop() }
        injectorEngines.removeAll()
        outputEngines.removeAll()
        restoreDefaultOutput()
        store.saveNow(state)
    }

    func setTakeOverDefault(_ take: Bool) {
        state.takeOverDefaultOutput = take
        if !take { restoreDefaultOutput() }
        reconfigureNow(force: true)
    }

    func setEngineEnabled(_ enabled: Bool) {
        state.engineEnabled = enabled
        if !enabled { restoreDefaultOutput() }
        reconfigureNow(force: true)
    }

    // MARK: - Mutations

    /// Applies a change, re-validates the state, and rebuilds engines when `structural`.
    func mutate(structural: Bool = true, _ change: (inout AppState) -> Void) {
        var copy = state
        change(&copy)
        copy.normalize()
        state = copy
        if structural { scheduleReconfigure() } else { pushParameters() }
    }

    // MARK: - Devices

    var hardwareOutputs: [AudioDeviceInfo] { devices.outputDevices.filter(\.isHardware) }

    /// Everything that can be an output: real devices and AudioHub's own virtual devices.
    var allOutputs: [AudioDeviceInfo] { devices.outputDevices.filter { $0.isHardware || $0.isAudioHub } }

    func virtualInfo(_ uid: String) -> AudioDeviceInfo? { devices.device(uid: uid).flatMap { $0.isAudioHub ? $0 : nil } }

    /// The real output "AudioHub Output" plays on while it follows the system output.
    var systemTargetUID: String? {
        guard state.mainFollowsSystemOutput else { return nil }
        let hardware = hardwareOutputs
        if let uid = state.lastRealOutputUID, hardware.contains(where: { $0.uid == uid }) { return uid }
        if let current = devices.defaultOutput, current.isHardware { return current.uid }
        return bestFallbackOutput()
    }

    /// Where audio goes when the output in use is gone: the best connected output in the priority
    /// list, then the one used before it, then the built-in speakers, then any real device.
    /// Virtual drivers such as BlackHole come last, because they make no sound.
    func bestFallbackOutput() -> String? {
        let hardware = hardwareOutputs
        if let uid = state.outputPriority.first(where: { id in hardware.contains { $0.uid == id } }) { return uid }
        if let uid = state.previousOutputUID, hardware.contains(where: { $0.uid == uid }) { return uid }
        return hardware.first { $0.transportType == kAudioDeviceTransportTypeBuiltIn }?.uid
            ?? hardware.first { $0.transportType != kAudioDeviceTransportTypeVirtual }?.uid
            ?? hardware.first?.uid
    }

    /// Stored links plus the automatic one from AudioHub Output to the system's real output.
    var effectiveLinks: [Link] {
        var links = state.links
        if let target = systemTargetUID {
            let automatic = Link(
                deviceUID: AudioHubIDs.mainDeviceUID, pair: 0, outputUID: target,
                outputPair: outputSettings(target).channelPair)
            if !links.contains(where: { $0.id == automatic.id }) { links.append(automatic) }
        }
        return links
    }

    func isAutomatic(_ link: Link) -> Bool {
        link.deviceUID == AudioHubIDs.mainDeviceUID && link.pair == 0 && link.outputUID == systemTargetUID
            && link.outputPair == outputSettings(link.outputUID).channelPair
            && !state.links.contains(where: { $0.id == link.id })
    }

    func hasLink(device: String, pair: Int, output: String, outputPair: Int = 0) -> Bool {
        effectiveLinks.contains {
            $0.deviceUID == device && $0.pair == pair && $0.outputUID == output && $0.outputPair == outputPair
        }
    }

    /// Output pairs of `output` that this device pair currently plays on.
    func outputPairs(device: String, pair: Int, output: String) -> [Int] {
        effectiveLinks
            .filter { $0.deviceUID == device && $0.pair == pair && $0.outputUID == output }
            .map(\.outputPair)
            .sorted()
    }

    func canLink(device: String, output: String) -> Bool { !state.wouldLoop(device: device, output: output) }

    func toggleLink(device: String, pair: Int, output: String, outputPair: Int = 0) {
        if hasLink(device: device, pair: pair, output: output, outputPair: outputPair) {
            // The automatic link is switched off by turning "follow system output" off.
            let link = Link(deviceUID: device, pair: pair, outputUID: output, outputPair: outputPair)
            if isAutomatic(link) {
                mutate { $0.mainFollowsSystemOutput = false }
            } else {
                mutate {
                    $0.links.removeAll {
                        $0.deviceUID == device && $0.pair == pair && $0.outputUID == output && $0.outputPair == outputPair
                    }
                }
            }
        } else if canLink(device: device, output: output) {
            mutate { $0.links.append(Link(deviceUID: device, pair: pair, outputUID: output, outputPair: outputPair)) }
        }
    }

    /// Connects a device pair to an output pair (used by the patchbay). The automatic route from
    /// AudioHub Output to the main output is moved to the new output pair rather than doubled.
    func connect(device: String, pair: Int, output: String, outputPair: Int) {
        guard !hasLink(device: device, pair: pair, output: output, outputPair: outputPair),
              canLink(device: device, output: output)
        else { return }
        let automatic = device == AudioHubIDs.mainDeviceUID && pair == 0 && output == systemTargetUID
            && !state.links.contains { $0.deviceUID == device && $0.pair == 0 && $0.outputUID == output }
        if automatic {
            updateOutput(output, structural: true) { $0.channelPair = outputPair }
        } else {
            mutate { $0.links.append(Link(deviceUID: device, pair: pair, outputUID: output, outputPair: outputPair)) }
        }
    }

    func disconnect(device: String, pair: Int, output: String, outputPair: Int) {
        guard hasLink(device: device, pair: pair, output: output, outputPair: outputPair) else { return }
        toggleLink(device: device, pair: pair, output: output, outputPair: outputPair)
    }

    /// Removes every route from `device` to `output`. For the automatic route this turns off
    /// "follow system output", as unticking it always has.
    func disconnectAll(device: String, output: String) {
        let automatic = effectiveLinks.contains { $0.deviceUID == device && $0.outputUID == output && isAutomatic($0) }
        mutate { s in
            s.links.removeAll { $0.deviceUID == device && $0.outputUID == output }
            if automatic { s.mainFollowsSystemOutput = false }
        }
    }

    /// Removes everything playing on `output`: device routes (as `disconnectAll`) and app routes.
    func disconnectEverything(into output: String) {
        let automatic = effectiveLinks.contains { $0.outputUID == output && isAutomatic($0) }
        mutate { s in
            s.links.removeAll { $0.outputUID == output }
            for id in s.apps.keys { s.apps[id]?.routes.removeAll { $0.targetUID == output } }
            if automatic { s.mainFollowsSystemOutput = false }
        }
    }

    func setLinkGain(_ link: Link, gainDB: Float) {
        mutate(structural: false) { s in
            if let i = s.links.firstIndex(where: { $0.id == link.id }) {
                s.links[i].gainDB = gainDB
            } else if isAutomatic(link) {
                var copy = link
                copy.gainDB = gainDB
                s.links.append(copy)
            }
        }
    }

    func addDevice(named name: String) {
        let uid = AudioHubIDs.deviceUIDPrefix + "dev." + UUID().uuidString.prefix(8).lowercased()
        mutate { $0.devices.append(VirtualDevice(uid: uid, name: name.isEmpty ? "AudioHub Device" : name)) }
    }

    func renameDevice(_ uid: String, to name: String) {
        guard uid != AudioHubIDs.mainDeviceUID else { return }
        mutate { s in
            if let i = s.devices.firstIndex(where: { $0.uid == uid }) {
                s.devices[i].name = name.trimmingCharacters(in: .whitespaces)
            }
        }
    }

    func setPairs(_ uid: String, _ pairs: Int) {
        guard uid != AudioHubIDs.mainDeviceUID, state.device(uid)?.live != true else { return }
        mutate { s in
            if let i = s.devices.firstIndex(where: { $0.uid == uid }) { s.devices[i].pairs = pairs }
        }
    }

    func setLive(_ uid: String, _ live: Bool) {
        guard uid != AudioHubIDs.mainDeviceUID else { return }
        mutate { s in
            if let i = s.devices.firstIndex(where: { $0.uid == uid }) { s.devices[i].live = live }
        }
    }

    func setIOBufferFrames(_ frames: Int) {
        mutate { $0.ioBufferFrames = max(frames, 0) }
    }

    func removeDevice(_ uid: String) {
        guard uid != AudioHubIDs.mainDeviceUID, state.device(uid)?.live != true else { return }
        mutate { s in
            s.devices.removeAll { $0.uid == uid }
            s.links.removeAll { $0.deviceUID == uid || $0.outputUID == uid }
            s.outputs[uid] = nil
        }
    }

    func level(_ uid: String) -> DeviceLevel { deviceLevels[uid] ?? DeviceLevel(db: 0, scalar: 1, mute: false) }

    func setDeviceVolume(_ uid: String, scalar: Float) {
        guard let info = virtualInfo(uid) else { return }
        DriverControl.setVolumeScalar(info.id, min(max(scalar, 0), 1))
    }

    func setDeviceMute(_ uid: String, _ mute: Bool) {
        guard let info = virtualInfo(uid) else { return }
        DriverControl.setMuted(info.id, mute)
    }

    // MARK: - Output settings and presets

    var allPresets: [EQPreset] { PresetLibrary.builtIn + state.userPresets }

    func preset(id: UUID?) -> EQPreset? {
        guard let id else { return nil }
        return allPresets.first { $0.id == id }
    }

    func outputSettings(_ uid: String) -> OutputSettings { state.outputs[uid] ?? OutputSettings() }

    func displayName(_ uid: String) -> String {
        devices.device(uid: uid)?.name ?? state.outputs[uid]?.name ?? state.device(uid)?.name ?? uid
    }

    func updateOutput(_ uid: String, structural: Bool = false, _ change: (inout OutputSettings) -> Void) {
        mutate(structural: structural) { s in
            var settings = s.outputs[uid] ?? OutputSettings()
            change(&settings)
            settings.name = displayName(uid)
            s.outputs[uid] = settings
        }
    }

    func presetStatus(_ uid: String) -> (preset: EQPreset?, modified: Bool) {
        let settings = outputSettings(uid)
        guard let preset = preset(id: settings.presetID) else { return (nil, false) }
        return (preset, !settings.eq.sameCurve(as: preset.eq))
    }

    func applyPreset(_ id: UUID, to uid: String) {
        guard let preset = preset(id: id) else { return }
        updateOutput(uid) {
            $0.eq = preset.eq.withFreshIDs()
            $0.presetID = id
        }
    }

    @discardableResult
    func savePreset(named name: String, from uid: String) -> EQPreset? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let preset = EQPreset(name: trimmed, eq: outputSettings(uid).eq.withFreshIDs())
        mutate(structural: false) { $0.userPresets.append(preset) }
        updateOutput(uid) { $0.presetID = preset.id }
        return preset
    }

    func renamePreset(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutate(structural: false) { s in
            if let i = s.userPresets.firstIndex(where: { $0.id == id }) { s.userPresets[i].name = trimmed }
        }
    }

    func deletePreset(_ id: UUID) {
        mutate(structural: false) { s in
            s.userPresets.removeAll { $0.id == id }
            for uid in Array(s.outputs.keys) where s.outputs[uid]?.presetID == id { s.outputs[uid]?.presetID = nil }
        }
    }

    func forgetOutput(_ uid: String) {
        mutate(structural: false) { $0.outputs[uid] = nil }
    }

    // MARK: - Apps

    func strip(_ id: String) -> AppStrip { state.apps[id] ?? AppStrip() }

    func updateApp(_ id: String, name: String? = nil, structural: Bool = false, _ change: (inout AppStrip) -> Void) {
        mutate(structural: structural) { s in
            var strip = s.apps[id] ?? AppStrip()
            change(&strip)
            if let name { strip.name = name }
            s.apps[id] = strip
        }
    }

    /// Plays an app on one more target (a virtual device pair or an output pair).
    func addRoute(_ id: String, name: String, _ route: AppRoute) {
        updateApp(id, name: name, structural: true) { if !$0.routes.contains(route) { $0.routes.append(route) } }
    }

    func removeRoute(_ id: String, _ route: AppRoute) {
        updateApp(id, structural: true) { $0.routes.removeAll { $0 == route } }
    }

    /// Removes every route to `target`, or all of them (back to AudioHub Output) when `target` is nil.
    func clearRoutes(_ id: String, to target: String? = nil) {
        updateApp(id, structural: true) { strip in strip.routes.removeAll { target == nil || $0.targetUID == target } }
    }

    func addApp(at url: URL) {
        guard let bundle = Bundle(url: url) else { return }
        let id = bundle.bundleIdentifier ?? "path:" + url.path
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        updateApp(id, name: name) { $0.pinned = true; $0.hidden = false }
    }

    /// Apps worth showing: ordinary apps, anything already routed or pinned, and (optionally)
    /// everything. Hidden apps are left out.
    var appRows: [AppRow] {
        var rows: [AppRow] = []
        var seen = Set<String>()
        for app in catalog.apps {
            seen.insert(app.id)
            let strip = state.apps[app.id]
            if strip?.hidden == true { continue }
            let interesting = app.kind == .app || strip?.isRouted == true || strip?.pinned == true
            guard interesting || state.showAllProcesses else { continue }
            rows.append(AppRow(id: app.id, name: app.name, icon: icon(forPath: app.appPath),
                               isRunning: true, isPlaying: app.isPlaying, kind: app.kind))
        }
        let idle = state.apps
            .filter { !seen.contains($0.key) && !$0.value.hidden && ($0.value.isRouted || $0.value.pinned) }
            .sorted { ($0.value.name ?? $0.key).localizedStandardCompare($1.value.name ?? $1.key) == .orderedAscending }
        for (id, strip) in idle {
            rows.append(AppRow(id: id, name: strip.name ?? id, icon: nil, isRunning: false, isPlaying: false, kind: nil))
        }
        return rows
    }

    /// Apps the user hid, so they can be brought back.
    var hiddenApps: [(id: String, name: String)] {
        var result: [(id: String, name: String)] = []
        for (id, strip) in state.apps where strip.hidden {
            let name = strip.name ?? catalog.apps.first(where: { $0.id == id })?.name ?? id
            result.append((id: id, name: name))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func icon(forPath path: String?) -> NSImage? {
        guard let path else { return nil }
        if let cached = iconCache[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 24, height: 24)
        iconCache[path] = image
        return image
    }

    // MARK: - Main output choice and priority

    /// Name of an output, even when it is not connected right now.
    func displayName(forKnown uid: String) -> String {
        devices.device(uid: uid)?.name ?? state.knownOutputs[uid] ?? uid
    }

    /// Outputs (connected or remembered) not yet in the priority list.
    var candidatesForPriority: [(uid: String, name: String)] {
        var all = state.knownOutputs
        for d in hardwareOutputs { all[d.uid] = d.name }
        return all
            .filter { !state.outputPriority.contains($0.key) }
            .map { (uid: $0.key, name: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func isConnected(_ uid: String) -> Bool { hardwareOutputs.contains { $0.uid == uid } }

    /// Chooses where AudioHub Output plays, without touching System Settings.
    func setMainOutput(_ uid: String) {
        guard isConnected(uid) else { return }
        mutate { s in
            s.lastRealOutputUID = uid
            s.mainFollowsSystemOutput = true
        }
    }

    func addToPriority(_ uid: String) {
        guard !state.outputPriority.contains(uid) else { return }
        mutate(structural: false) { $0.outputPriority.append(uid) }
    }

    func removeFromPriority(_ uid: String) {
        mutate(structural: false) { $0.outputPriority.removeAll { $0 == uid } }
    }

    func movePriority(_ uid: String, by offset: Int) {
        mutate(structural: false) { s in
            guard let i = s.outputPriority.firstIndex(of: uid) else { return }
            let j = min(max(i + offset, 0), s.outputPriority.count - 1)
            guard j != i else { return }
            s.outputPriority.swapAt(i, j)
        }
    }

    private func priorityRank(_ uid: String?) -> Int {
        guard let uid, let i = state.outputPriority.firstIndex(of: uid) else { return Int.max }
        return i
    }

    /// Remembers output names, then reacts to outputs that arrived or left:
    /// - a listed output that ranks above the current one takes over;
    /// - if the current one disappeared, the best remaining listed output takes over.
    private func applyOutputPriority() {
        let hardware = hardwareOutputs
        let connected = Set(hardware.map(\.uid))

        var names = state.knownOutputs
        for d in hardware where names[d.uid] != d.name { names[d.uid] = d.name }
        if names != state.knownOutputs { state.knownOutputs = names }

        defer { seenHardware = connected }
        guard let previous = seenHardware, state.mainFollowsSystemOutput else { return }

        // The output AudioHub Output was using has gone: move to the best remaining one.
        if let used = state.lastRealOutputUID, previous.contains(used), !connected.contains(used) {
            if let next = bestFallbackOutput() { state.lastRealOutputUID = next }
            return
        }

        // A listed output connected and ranks above the current one: switch to it.
        guard state.autoSwitchOutput else { return }
        let arrived = connected.subtracting(previous)
        let current = systemTargetUID
        if let best = arrived
            .filter({ priorityRank($0) != Int.max })
            .min(by: { priorityRank($0) < priorityRank($1) }),
           priorityRank(best) < priorityRank(current) {
            state.lastRealOutputUID = best
        }
    }

    private func devicesChanged() {
        manageDefaultOutput()
        applyOutputPriority()
        let installed = DriverInstaller.isInstalled
        if installed != driverInstalled { driverInstalled = installed }
        let loaded = DriverControl.isLoaded
        if loaded != driverLoaded { driverLoaded = loaded }
        scheduleReconfigure()
    }

    // MARK: - Reconfiguration

    /// Coalesces bursts of changes (an app opening several helper processes, a device appearing).
    func scheduleReconfigure(after delay: Double = 0.3) {
        reconfigureTask?.cancel()
        reconfigureTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.reconfigureNow()
        }
    }

    func reconfigureNow(force: Bool = false) {
        reconfigureTask?.cancel()
        if force { failed.removeAll() }

        if syncDriver() { return } // resumes once the driver has applied the change
        manageDefaultOutput()
        syncVolumeWatches()

        let enabled = state.engineEnabled
        let infos = Dictionary(devices.outputDevices.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })

        // ---- desired structure ----
        var wantedOutputs: [String: OutputConfig] = [:]
        var wantedInjectors: [String: InjectorConfig] = [:]

        if enabled {
            var feedsByOutput: [String: [FeedSpec]] = [:]
            for link in effectiveLinks {
                guard infos[link.deviceUID]?.isAudioHub == true, infos[link.outputUID] != nil else { continue }
                feedsByOutput[link.outputUID, default: []].append(FeedSpec(deviceUID: link.deviceUID, pair: link.pair, outputPair: link.outputPair))
            }
            // Apps routed straight to an output are tapped inside that output's engine.
            var tapsByOutput: [String: [TapFeedSpec]] = [:]
            for app in catalog.apps {
                for route in state.apps[app.id]?.routes ?? [] where !state.isVirtual(route.targetUID) {
                    guard infos[route.targetUID] != nil else { continue }
                    tapsByOutput[route.targetUID, default: []].append(
                        TapFeedSpec(appID: app.id, processes: app.processObjects, outputPair: route.pair))
                }
            }
            for uid in Set(feedsByOutput.keys).union(tapsByOutput.keys) {
                let sorted = (feedsByOutput[uid] ?? []).sorted { ($0.deviceUID, $0.pair, $0.outputPair) < ($1.deviceUID, $1.pair, $1.outputPair) }
                let taps = (tapsByOutput[uid] ?? []).sorted { ($0.appID, $0.outputPair) < ($1.appID, $1.outputPair) }
                wantedOutputs[uid] = OutputConfig(
                    outputUID: uid,
                    feeds: sorted,
                    taps: taps,
                    sampleRate: state.sampleRate,
                    bufferFrames: state.ioBufferFrames)
            }

            var sourcesByDevice: [String: [SourceSpec]] = [:]
            for app in catalog.apps {
                for route in state.apps[app.id]?.routes ?? [] where state.isVirtual(route.targetUID) {
                    guard infos[route.targetUID]?.isAudioHub == true else { continue }
                    sourcesByDevice[route.targetUID, default: []].append(
                        SourceSpec(id: app.id, processes: app.processObjects, pair: route.pair))
                }
            }
            for (uid, sources) in sourcesByDevice {
                guard let device = state.device(uid) else { continue }
                wantedInjectors[uid] = InjectorConfig(
                    deviceUID: uid, channels: device.channels,
                    sources: sources.sorted { ($0.id, $0.pair) < ($1.id, $1.pair) },
                    sampleRate: state.sampleRate,
                    bufferFrames: state.ioBufferFrames)
            }
        }

        // ---- reconcile ----
        var newErrors: [String: String] = [:]
        var needsRetry = false

        // Injectors first: they must be writing into a device before an output reads it.
        for uid in injectorEngines.keys where wantedInjectors[uid] == nil {
            injectorEngines[uid]?.stopAsync()
            injectorEngines[uid] = nil
        }
        for (uid, config) in wantedInjectors {
            let key = "inj:" + uid
            let engine = injectorEngines[uid] ?? InjectorEngine()
            injectorEngines[uid] = engine
            if engine.isRunning, engine.config == config { continue }
            if shouldSkip(key, config) { newErrors[key] = errors[key]; continue }
            do {
                try engine.start(config, devices: infos)
                failed[key] = nil
            } catch {
                record(key, config, error, &newErrors, &needsRetry)
            }
        }

        for uid in outputEngines.keys where wantedOutputs[uid] == nil {
            outputEngines[uid]?.stopAsync()
            outputEngines[uid] = nil
        }
        for (uid, config) in wantedOutputs {
            let key = "out:" + uid
            let engine = outputEngines[uid] ?? OutputEngine()
            outputEngines[uid] = engine
            if engine.isCurrent(config, infos) { continue }
            if engine.isRunning { failed[key] = nil } // its device was replaced: rebuild on the new one
            if shouldSkip(key, config) { newErrors[key] = errors[key]; continue }
            do {
                try engine.start(config, devices: infos)
                failed[key] = nil
            } catch {
                record(key, config, error, &newErrors, &needsRetry)
            }
        }

        if errors != newErrors { errors = newErrors }
        if needsRetry { scheduleRetry() }
        syncRateWatches(infos)

        pushParameters()
        updateLatencies()
    }

    /// Bluetooth headphones change sample rate when a call starts or ends (call mode is narrow-band).
    /// The running engine was built for the old rate, so restart it on the new one.
    private func syncRateWatches(_ infos: [String: AudioDeviceInfo]) {
        for (uid, watch) in rateWatches where outputEngines[uid] == nil || infos[uid]?.id != watch.object {
            rateWatches[uid] = nil
        }
        for (uid, engine) in outputEngines where engine.isRunning && rateWatches[uid] == nil {
            guard let info = infos[uid] else { continue }
            let listener = PropertyListener(
                object: info.id,
                address: CA.address(kAudioDevicePropertyNominalSampleRate)
            ) { [weak self] in
                Task { @MainActor in self?.outputRateChanged(uid) }
            }
            rateWatches[uid] = (info.id, listener)
        }
    }

    private func outputRateChanged(_ uid: String) {
        guard let engine = outputEngines[uid], engine.isRunning, let info = devices.device(uid: uid) else { return }
        let rate = CA.scalar(info.id, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) ?? 0
        // Our own start-up sets the rate too; only react when it no longer matches what we built for.
        guard rate > 0, abs(rate - engine.sampleRate) > 1 else { return }
        engine.stopAsync()
        failed["out:" + uid] = nil
        scheduleReconfigure(after: 0.8)
    }

    private func shouldSkip(_ key: String, _ config: Any) -> Bool {
        guard let previous = failed[key] else { return false }
        return previous.config == String(describing: config)
    }

    private func record(_ key: String, _ config: Any, _ error: Error, _ errors: inout [String: String], _ retry: inout Bool) {
        let attempts = (failed[key]?.attempts ?? 0) + 1
        failed[key] = (String(describing: config), attempts)
        errors[key] = error.localizedDescription
        if attempts < 3 { retry = true }
    }

    /// Transient failures (a device still waking up, a tap racing a process) get a couple more tries.
    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self else { return }
            for key in Array(self.failed.keys) { self.failed[key]?.config = "" } // allow one more attempt
            self.reconfigureNow()
        }
    }

    // MARK: - Driver sync

    private func driverDevices() -> [DriverDevice] {
        state.devices.map {
            DriverDevice(
                uid: $0.uid, name: $0.name, channels: $0.channels,
                latencyFrames: Int((deviceLatencyMs[$0.uid] ?? 0) / 1000 * state.sampleRate))
        }
    }

    /// Makes the driver's device list match ours (and keeps the startup file in step).
    ///
    /// Removing or resizing a device while our own aggregate devices are still running on it makes
    /// coreaudiod wait for them, which froze the app. So those engines are stopped first and the
    /// change is sent off the main thread; the reconfigure then resumes by itself.
    /// Returns true while such a change is in flight.
    @discardableResult
    private func syncDriver() -> Bool {
        if driverPushInFlight { return true }
        let wanted = driverDevices()
        guard wanted != lastPushed else {
            let loaded = DriverControl.isLoaded
            if loaded != driverLoaded { driverLoaded = loaded }
            return false
        }
        if let failedPush, failedPush == wanted { return false }

        let old = lastPushed ?? []
        let changed = Set(old.filter { o in
            !wanted.contains { $0.uid == o.uid && $0.channels == o.channels && $0.name == o.name }
        }.map(\.uid))

        if changed.isEmpty {
            // Additions and latency updates are safe to send inline.
            do {
                try DriverControl.push(wanted)
                lastPushed = wanted
                DriverControl.writeConfigFile(wanted)
                devices.refresh()
            } catch {
                // Driver not installed or not loaded yet; the device monitor retries when devices change.
            }
            let loaded = DriverControl.isLoaded
            if loaded != driverLoaded { driverLoaded = loaded }
            return false
        }

        stopEngines(using: changed)
        driverPushInFlight = true
        driverQueue.async { [weak self] in
            let result = Result { try DriverControl.push(wanted) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.driverPushInFlight = false
                switch result {
                case .success:
                    self.lastPushed = wanted
                    self.failedPush = nil
                    DriverControl.writeConfigFile(wanted)
                case .failure:
                    self.failedPush = wanted
                }
                self.devices.refresh()
                let loaded = DriverControl.isLoaded
                if loaded != self.driverLoaded { self.driverLoaded = loaded }
                // Let coreaudiod publish the new device list before engines start on it.
                self.scheduleReconfigure(after: 0.6)
            }
        }
        return true
    }

    /// Stops every engine that reads or writes one of these virtual devices.
    private func stopEngines(using uids: Set<String>) {
        for uid in Array(injectorEngines.keys) where uids.contains(uid) {
            injectorEngines[uid]?.stopAsync()
            injectorEngines[uid] = nil
            failed["inj:" + uid] = nil
        }
        for uid in Array(outputEngines.keys) {
            guard let engine = outputEngines[uid] else { continue }
            let feedsChanged = engine.config?.feeds.contains { uids.contains($0.deviceUID) } ?? false
            if uids.contains(uid) || feedsChanged {
                engine.stopAsync()
                outputEngines[uid] = nil
                failed["out:" + uid] = nil
            }
        }
    }

    // MARK: - Default output

    /// While AudioHub runs, AudioHub Output is the Mac's default output; whatever real device the
    /// user (or macOS, on a headphone plug-in) picks becomes the device AudioHub Output plays on.
    private func manageDefaultOutput() {
        guard state.engineEnabled, state.takeOverDefaultOutput,
              let main = devices.device(uid: AudioHubIDs.mainDeviceUID),
              let current = devices.defaultOutput
        else { return }

        if current.isHardware {
            if state.lastRealOutputUID != current.uid { state.lastRealOutputUID = current.uid }
            devices.setDefaultOutput(main)
        }
    }

    /// Puts the Mac's default output back on a real device (used on quit, when AudioHub is switched
    /// off, and from the Setup tab if AudioHub ever exits unexpectedly).
    func restoreDefaultOutput() {
        guard let current = devices.defaultOutput, current.isAudioHub else { return }
        let hardware = hardwareOutputs
        let target = hardware.first { $0.uid == state.lastRealOutputUID }
            ?? hardware.first { $0.transportType == kAudioDeviceTransportTypeBuiltIn }
            ?? hardware.first
        if let target { devices.setDefaultOutput(target) }
    }

    func restoreDefaultOutputNow() {
        restoreDefaultOutput()
        devices.refresh()
    }

    // MARK: - Volume keys and device volume

    private func syncVolumeWatches() {
        var present: [String: AudioDeviceInfo] = [:]
        for d in devices.outputDevices where d.isAudioHub { present[d.uid] = d }

        for (uid, watch) in volumeWatches where present[uid]?.id != watch.object {
            volumeWatches[uid] = nil
        }
        for (uid, info) in present where volumeWatches[uid] == nil {
            // First sight of this device (or it was re-created): restore its remembered volume.
            if let stored = state.device(uid) {
                DriverControl.setVolumeScalar(info.id, stored.volumeScalar)
                DriverControl.setMuted(info.id, stored.mute)
            }
            let handler: () -> Void = { [weak self] in
                Task { @MainActor in self?.readLevel(uid) }
            }
            let scope = kAudioObjectPropertyScopeOutput
            volumeWatches[uid] = (
                info.id,
                [
                    PropertyListener(object: info.id, address: CA.address(kAudioDevicePropertyVolumeScalar, scope: scope), handler: handler),
                    PropertyListener(object: info.id, address: CA.address(kAudioDevicePropertyMute, scope: scope), handler: handler),
                ])
            readLevel(uid)
        }
        for uid in Array(deviceLevels.keys) where present[uid] == nil { deviceLevels[uid] = nil }
    }

    private func readLevel(_ uid: String) {
        guard let info = devices.device(uid: uid), info.isAudioHub else { return }
        let scalar = DriverControl.volumeScalar(info.id) ?? 1
        let level = DeviceLevel(
            db: DriverControl.volumeDB(info.id) ?? 0,
            scalar: scalar,
            mute: DriverControl.isMuted(info.id) ?? false)
        if deviceLevels[uid] != level { deviceLevels[uid] = level }

        if let i = state.devices.firstIndex(where: { $0.uid == uid }),
           state.devices[i].volumeScalar != scalar || state.devices[i].mute != level.mute {
            state.devices[i].volumeScalar = scalar
            state.devices[i].mute = level.mute
        }
        pushParameters()
    }

    // MARK: - Live parameters and latency

    /// Per-output extra delay so every output is heard at the same moment, plus the user's offsets.
    private func computeDelays() -> [String: Float] {
        let running = outputEngines.filter { $0.value.isRunning }
        var result: [String: Float] = [:]
        // Outputs fed by a live device play as early as they can: only the manual offset applies,
        // and they do not hold the other outputs back either.
        let liveFed = Set(running.compactMap { uid, engine in
            engine.config?.feeds.contains { state.device($0.deviceUID)?.live == true } == true ? uid : nil
        })
        for uid in liveFed { result[uid] = min(max(outputSettings(uid).delayMs, 0), 1000) }
        if state.autoAlignLatency {
            let running = running.filter { !liveFed.contains($0.key) }
            var target = 0.0
            for (uid, engine) in running {
                target = max(target, engine.baseLatencyMs - Double(outputSettings(uid).delayMs))
            }
            for (uid, engine) in running {
                let manual = Double(outputSettings(uid).delayMs)
                result[uid] = Float(min(max(target + manual - engine.baseLatencyMs, 0), 1000))
            }
        } else {
            for (uid, _) in running { result[uid] = min(max(outputSettings(uid).delayMs, 0), 1000) }
        }
        return result
    }

    func pushParameters() {
        let delays = computeDelays()
        let links = effectiveLinks

        for (uid, engine) in outputEngines where engine.isRunning {
            guard let config = engine.config else { continue }
            let feeds: [(gainDB: Float, on: Bool)] = config.feeds.map { feed in
                let link = links.first {
                    $0.deviceUID == feed.deviceUID && $0.pair == feed.pair && $0.outputUID == uid
                        && $0.outputPair == feed.outputPair
                }
                let lvl = level(feed.deviceUID)
                return ((link?.gainDB ?? 0) + (lvl.isSilent ? 0 : lvl.db), !lvl.isSilent)
            } + config.taps.map { tap in
                let s = strip(tap.appID)
                return (s.gainDB, !s.mute)
            }
            engine.apply(settings: outputSettings(uid), delayMs: delays[uid] ?? 0, feeds: feeds)
        }

        for (_, engine) in injectorEngines where engine.isRunning {
            guard let config = engine.config else { continue }
            let strips: [(pair: Int, gainDB: Float, mute: Bool)] = config.sources.map {
                let s = strip($0.id)
                return ($0.pair, s.gainDB, s.mute)
            }
            engine.apply(strips: strips)
        }
    }

    /// Reports each virtual device's end-to-end delay to the driver so video players can compensate.
    private func updateLatencies() {
        let delays = computeDelays()
        var perDevice: [String: Double] = [:]
        for (uid, engine) in outputEngines where engine.isRunning {
            guard let config = engine.config else { continue }
            let total = engine.baseLatencyMs + Double(delays[uid] ?? 0)
            for feed in config.feeds { perDevice[feed.deviceUID] = max(perDevice[feed.deviceUID] ?? 0, total) }
        }
        // Quantise so tiny differences do not make the driver republish constantly.
        let quantised = perDevice.mapValues { ($0 / 2).rounded() * 2 }
        let current = Dictionary(uniqueKeysWithValues: state.devices.map { ($0.uid, deviceLatencyMs[$0.uid] ?? 0) })
        var next: [String: Double] = [:]
        // Live devices report zero, like BlackHole, so a DAW does not compensate for our monitoring path.
        for d in state.devices { next[d.uid] = d.live ? 0 : quantised[d.uid] ?? 0 }
        if next != current {
            deviceLatencyMs = next
            syncDriver()
        }
    }

    /// Estimated end-to-end delay of one output, for display.
    func outputLatencyMs(_ uid: String) -> Double? {
        guard let engine = outputEngines[uid], engine.isRunning else { return nil }
        return engine.baseLatencyMs + Double(computeDelays()[uid] ?? 0)
    }

    func isRunning(output uid: String) -> Bool { outputEngines[uid]?.isRunning ?? false }
    func isRunning(injector uid: String) -> Bool { injectorEngines[uid]?.isRunning ?? false }

    func error(forOutput uid: String) -> String? { errors["out:" + uid] }
    func error(forDevice uid: String) -> String? { errors["inj:" + uid] }

    /// All current problems as readable lines.
    var problems: [String] {
        errors.keys.sorted().compactMap { key in
            guard let message = errors[key] else { return nil }
            let uid = String(key.dropFirst(4))
            return "\(displayName(uid)): \(message)"
        }
    }

    // MARK: - Meters

    func outputPeaks(_ uid: String) -> (left: Float, right: Float) {
        guard let engine = outputEngines[uid], engine.isRunning else { return (0, 0) }
        return (engine.peak(channel: 0), engine.peak(channel: 1))
    }

    /// Loudest level of an app across all its routes.
    func appPeak(_ appID: String) -> Float {
        guard let routes = state.apps[appID]?.routes, !routes.isEmpty else { return 0 }
        var level: Float = 0
        for uid in Set(routes.map(\.targetUID)) {
            if let engine = injectorEngines[uid], let sources = engine.config?.sources {
                for (i, source) in sources.enumerated() where source.id == appID { level = max(level, engine.peak(source: i)) }
            }
            if let engine = outputEngines[uid], let config = engine.config {
                for (i, tap) in config.taps.enumerated() where tap.appID == appID {
                    level = max(level, engine.feedPeak(config.feeds.count + i))
                }
            }
        }
        return level
    }

    // MARK: - Setup actions

    func installDriver() {
        actionMessage = nil
        do {
            try DriverInstaller.install()
            actionMessage = "Driver installed. Audio restarts for a moment while macOS reloads."
        } catch {
            actionMessage = error.localizedDescription
        }
        refreshAfterDriverChange()
    }

    func uninstallDriver() {
        actionMessage = nil
        restoreDefaultOutput()
        do {
            try DriverInstaller.uninstall()
            actionMessage = "Driver removed."
        } catch {
            actionMessage = error.localizedDescription
        }
        refreshAfterDriverChange()
    }

    private func refreshAfterDriverChange() {
        driverInstalled = DriverInstaller.isInstalled
        lastPushed = nil
        failedPush = nil
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            self?.driverLoaded = DriverControl.isLoaded
            self?.devices.refresh()
            self?.reconfigureNow(force: true)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            actionMessage = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAudioCaptureSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security",
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }
}

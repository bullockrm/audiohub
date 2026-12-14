import Foundation

// MARK: - Identifiers

enum AudioHubIDs {
    static let appBundleID = "local.audiohub.app"
    static let driverBundleID = "local.audiohub.loopback"
    static let driverBundleName = "AudioHubLoopback.driver"
    /// "AudioHub Output": always exists, becomes the Mac's default output.
    static let mainDeviceUID = "local.audiohub.main"
    /// Every device published by the driver starts with this prefix.
    static let deviceUIDPrefix = "local.audiohub."
    static let configDirectory = "/Library/Application Support/AudioHub"
    static let configFile = configDirectory + "/devices.plist"

    static let maxDevices = 16
    static let maxPairsPerDevice = 32 // 64 channels
}

// MARK: - EQ

enum BandType: Int, Codable, CaseIterable, Identifiable {
    case peak = 0
    case lowShelf = 1
    case highShelf = 2
    case notch = 3

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .peak: return "Peak"
        case .lowShelf: return "Low shelf"
        case .highShelf: return "High shelf"
        case .notch: return "Notch"
        }
    }
    var hasGain: Bool { self != .notch }
}

struct EQBand: Codable, Equatable, Identifiable {
    var id = UUID()
    var enabled = true
    var type: BandType = .peak
    var freq: Float = 1000
    var gain: Float = 0
    var q: Float = 1.0

    init(type: BandType = .peak, freq: Float = 1000, gain: Float = 0, q: Float = 1.0) {
        self.type = type
        self.freq = freq
        self.gain = gain
        self.q = q
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        type = try c.decodeIfPresent(BandType.self, forKey: .type) ?? .peak
        freq = try c.decodeIfPresent(Float.self, forKey: .freq) ?? 1000
        gain = try c.decodeIfPresent(Float.self, forKey: .gain) ?? 0
        q = try c.decodeIfPresent(Float.self, forKey: .q) ?? 1
    }

    /// Same sound, ignoring identity.
    func sameSound(as other: EQBand) -> Bool {
        enabled == other.enabled && type == other.type && freq == other.freq && gain == other.gain && q == other.q
    }
}

struct CutFilter: Codable, Equatable {
    var enabled = false
    var freq: Float
    /// 1...4 sections = 12, 24, 36, 48 dB per octave.
    var sections = 2

    var slopeDBPerOctave: Int { sections * 12 }

    init(enabled: Bool = false, freq: Float, sections: Int = 2) {
        self.enabled = enabled
        self.freq = freq
        self.sections = sections
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        freq = try c.decodeIfPresent(Float.self, forKey: .freq) ?? 100
        sections = min(max(try c.decodeIfPresent(Int.self, forKey: .sections) ?? 2, 1), 4)
    }
}

struct EQSettings: Codable, Equatable {
    static let maxBands = 16

    var enabled = true
    var preampDB: Float = 0
    var bands: [EQBand] = []
    var hpf = CutFilter(freq: 80)
    var lpf = CutFilter(freq: 18000)

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        preampDB = try c.decodeIfPresent(Float.self, forKey: .preampDB) ?? 0
        bands = Array((try c.decodeIfPresent([EQBand].self, forKey: .bands) ?? []).prefix(EQSettings.maxBands))
        hpf = try c.decodeIfPresent(CutFilter.self, forKey: .hpf) ?? CutFilter(freq: 80)
        lpf = try c.decodeIfPresent(CutFilter.self, forKey: .lpf) ?? CutFilter(freq: 18000)
    }

    /// True when the curve, preamp and filters match, ignoring band identity.
    func sameCurve(as other: EQSettings) -> Bool {
        guard enabled == other.enabled, preampDB == other.preampDB, hpf == other.hpf, lpf == other.lpf,
              bands.count == other.bands.count
        else { return false }
        return zip(bands, other.bands).allSatisfy { $0.sameSound(as: $1) }
    }

    /// A copy whose bands have new identities, so two users of one preset never share band IDs.
    func withFreshIDs() -> EQSettings {
        var copy = self
        for i in copy.bands.indices { copy.bands[i].id = UUID() }
        return copy
    }

    /// Adds a band in the widest gap between existing bands (or at 1 kHz when empty).
    mutating func addBand() {
        guard bands.count < EQSettings.maxBands else { return }
        let freqs = bands.map { Double($0.freq) }.sorted()
        var best = 1000.0
        if !freqs.isEmpty {
            let edges = [20.0] + freqs + [20000.0]
            var widest = 0.0
            for (a, b) in zip(edges, edges.dropFirst()) {
                let span = log(b / a)
                if span > widest {
                    widest = span
                    best = (a * b).squareRoot()
                }
            }
        }
        bands.append(EQBand(type: .peak, freq: Float(best), gain: 0, q: 1.0))
    }
}

struct EQPreset: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var eq: EQSettings
    var isBuiltIn = false

    private enum CodingKeys: String, CodingKey { case id, name, eq }

    init(id: UUID = UUID(), name: String, eq: EQSettings, isBuiltIn: Bool = false) {
        self.id = id
        self.name = name
        self.eq = eq
        self.isBuiltIn = isBuiltIn
    }
}

enum PresetLibrary {
    static let flatID = UUID(uuidString: "A0000000-0000-4000-8000-000000000001")!

    /// Built-in presets live in code and are never written to disk.
    static let builtIn: [EQPreset] = [
        make("A0000000-0000-4000-8000-000000000001", "Flat") { _ in },
        make("A0000000-0000-4000-8000-000000000002", "Bass Boost") {
            $0.preampDB = -4
            $0.bands = [EQBand(type: .lowShelf, freq: 100, gain: 6, q: 0.71)]
        },
        make("A0000000-0000-4000-8000-000000000003", "Treble Boost") {
            $0.preampDB = -4
            $0.bands = [EQBand(type: .highShelf, freq: 6000, gain: 5, q: 0.71)]
        },
        make("A0000000-0000-4000-8000-000000000004", "Vocal Clarity") {
            $0.preampDB = -2
            $0.bands = [
                EQBand(type: .peak, freq: 250, gain: -2, q: 1.0),
                EQBand(type: .peak, freq: 3000, gain: 3, q: 1.0),
                EQBand(type: .highShelf, freq: 10000, gain: 1, q: 0.71),
            ]
        },
        make("A0000000-0000-4000-8000-000000000005", "Loudness") {
            $0.preampDB = -5
            $0.bands = [
                EQBand(type: .lowShelf, freq: 80, gain: 5, q: 0.71),
                EQBand(type: .peak, freq: 1000, gain: -1.5, q: 0.7),
                EQBand(type: .highShelf, freq: 8000, gain: 4, q: 0.71),
            ]
        },
        make("A0000000-0000-4000-8000-000000000006", "Spoken Word") {
            $0.preampDB = -2
            $0.hpf = CutFilter(enabled: true, freq: 90, sections: 2)
            $0.bands = [
                EQBand(type: .peak, freq: 200, gain: -3, q: 1.0),
                EQBand(type: .peak, freq: 3000, gain: 3, q: 1.0),
            ]
        },
        make("A0000000-0000-4000-8000-000000000007", "Headphone Comfort") {
            $0.preampDB = -2
            $0.bands = [
                EQBand(type: .lowShelf, freq: 120, gain: 2, q: 0.71),
                EQBand(type: .peak, freq: 6000, gain: -2, q: 1.5),
                EQBand(type: .highShelf, freq: 10000, gain: -1, q: 0.71),
            ]
        },
        make("A0000000-0000-4000-8000-000000000008", "Rumble Filter") {
            $0.hpf = CutFilter(enabled: true, freq: 35, sections: 2)
        },
    ]

    private static func make(_ uuid: String, _ name: String, _ build: (inout EQSettings) -> Void) -> EQPreset {
        var eq = EQSettings()
        build(&eq)
        return EQPreset(id: UUID(uuidString: uuid)!, name: name, eq: eq, isBuiltIn: true)
    }
}

// MARK: - Virtual devices and routing

struct VirtualDevice: Codable, Equatable, Identifiable {
    var uid: String
    var name: String
    /// Stereo pairs. Channel count is `pairs * 2`.
    var pairs = 1
    /// The device's volume and mute controls live in the driver; these are remembered so they
    /// survive a driver restart.
    var volumeScalar: Float = 1
    var mute = false
    /// For live production (Logic, Dante, a stream encoder): reports zero latency like BlackHole,
    /// outputs it feeds are never delayed for alignment, and its channel count is locked so the
    /// device is never recreated under a running DAW. Never set on the main device.
    var live = false

    init(uid: String, name: String, pairs: Int = 1, live: Bool = false) {
        self.uid = uid
        self.name = name
        self.pairs = pairs
        self.live = live
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decode(String.self, forKey: .uid)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        pairs = try c.decodeIfPresent(Int.self, forKey: .pairs) ?? 1
        volumeScalar = try c.decodeIfPresent(Float.self, forKey: .volumeScalar) ?? 1
        mute = try c.decodeIfPresent(Bool.self, forKey: .mute) ?? false
        live = try c.decodeIfPresent(Bool.self, forKey: .live) ?? false
    }

    var id: String { uid }
    var channels: Int { pairs * 2 }
    var isMain: Bool { uid == AudioHubIDs.mainDeviceUID }

    static let main = VirtualDevice(uid: AudioHubIDs.mainDeviceUID, name: "AudioHub Output")

    static func pairName(_ pair: Int) -> String { "Ch \(pair * 2 + 1)-\(pair * 2 + 2)" }
    func pairLabel(_ pair: Int) -> String { pairs == 1 ? "Stereo" : Self.pairName(pair) }
}

/// Audio flowing from one channel pair of a virtual device to an output device.
struct Link: Codable, Equatable, Hashable, Identifiable {
    var deviceUID: String
    /// Stereo pair of the virtual device that is the source.
    var pair: Int
    var outputUID: String
    /// Stereo pair of the output device that receives it. -1 only in files from older versions,
    /// which used one pair per output; `AppState.normalize()` fills it in.
    var outputPair: Int = 0
    var gainDB: Float = 0

    init(deviceUID: String, pair: Int, outputUID: String, outputPair: Int = 0, gainDB: Float = 0) {
        self.deviceUID = deviceUID
        self.pair = pair
        self.outputUID = outputUID
        self.outputPair = outputPair
        self.gainDB = gainDB
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceUID = try c.decode(String.self, forKey: .deviceUID)
        pair = try c.decode(Int.self, forKey: .pair)
        outputUID = try c.decode(String.self, forKey: .outputUID)
        outputPair = try c.decodeIfPresent(Int.self, forKey: .outputPair) ?? -1
        gainDB = try c.decodeIfPresent(Float.self, forKey: .gainDB) ?? 0
    }

    var id: String { "\(deviceUID)|\(pair)|\(outputUID)|\(outputPair)" }
}

/// Where one app plays. `targetUID` is either an AudioHub virtual device (the app is mixed into
/// that device, for other programs to record) or any other output (the app plays there directly,
/// through that output's EQ, without a virtual device in between).
struct AppRoute: Codable, Equatable, Hashable {
    var targetUID: String
    /// Stereo pair of the target.
    var pair: Int

    init(targetUID: String, pair: Int) {
        self.targetUID = targetUID
        self.pair = pair
    }
}

/// Per-app routing. An app with no routes is left alone: it plays wherever macOS sends it,
/// which is AudioHub Output while AudioHub is running. An app with routes is captured with a
/// process tap (muted at its normal output) and played on each route.
struct AppStrip: Codable, Equatable {
    var routes: [AppRoute] = []
    var gainDB: Float = 0
    var mute = false
    /// Remembered so a routed app that is not running still has a readable name.
    var name: String?
    var hidden = false
    var pinned = false

    var isRouted: Bool { !routes.isEmpty }

    init() {}

    private enum CodingKeys: String, CodingKey { case routes, destination, gainDB, mute, name, hidden, pinned }
    private struct LegacyDestination: Decodable { var deviceUID: String; var pair: Int }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let routes = try c.decodeIfPresent([AppRoute].self, forKey: .routes) {
            self.routes = routes
        } else if let old = try c.decodeIfPresent(LegacyDestination.self, forKey: .destination) {
            routes = [AppRoute(targetUID: old.deviceUID, pair: old.pair)] // before app routes existed
        }
        gainDB = try c.decodeIfPresent(Float.self, forKey: .gainDB) ?? 0
        mute = try c.decodeIfPresent(Bool.self, forKey: .mute) ?? false
        name = try c.decodeIfPresent(String.self, forKey: .name)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(routes, forKey: .routes)
        try c.encode(gainDB, forKey: .gainDB)
        try c.encode(mute, forKey: .mute)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(hidden, forKey: .hidden)
        try c.encode(pinned, forKey: .pinned)
    }
}

// MARK: - Per-output settings

/// Everything that shapes the sound of one output device, remembered by device UID so plugging in
/// headphones or switching speakers recalls the right curve, volume and delay.
struct OutputSettings: Codable, Equatable {
    var name = ""
    var eq = EQSettings()
    var volumeDB: Float = 0
    var mute = false
    var balance: Float = 0
    var limiter = true
    /// Manual latency offset. With auto-align on, this shifts the output relative to the others.
    var delayMs: Float = 0
    var presetID: UUID?
    /// Which stereo pair of the device this output plays on (0 = channels 1-2).
    var channelPair = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        eq = try c.decodeIfPresent(EQSettings.self, forKey: .eq) ?? EQSettings()
        volumeDB = try c.decodeIfPresent(Float.self, forKey: .volumeDB) ?? 0
        mute = try c.decodeIfPresent(Bool.self, forKey: .mute) ?? false
        balance = try c.decodeIfPresent(Float.self, forKey: .balance) ?? 0
        limiter = try c.decodeIfPresent(Bool.self, forKey: .limiter) ?? true
        delayMs = try c.decodeIfPresent(Float.self, forKey: .delayMs) ?? 0
        presetID = try c.decodeIfPresent(UUID.self, forKey: .presetID)
        channelPair = max(try c.decodeIfPresent(Int.self, forKey: .channelPair) ?? 0, 0)
    }
}

// MARK: - Persisted app state

struct AppState: Codable, Equatable {
    /// Bumped when the file format changes incompatibly; older files are set aside, not read.
    static let schemaVersion = 2

    var schema = AppState.schemaVersion
    var engineEnabled = true
    /// Make AudioHub Output the Mac's default output while AudioHub runs.
    var takeOverDefaultOutput = true
    /// AudioHub Output plays on whichever real output you pick in macOS (or the last one used).
    var mainFollowsSystemOutput = true
    /// Delay faster outputs so every output is heard at the same moment.
    var autoAlignLatency = true
    /// IO buffer size for AudioHub's own engines, in frames. 0 leaves it to the system.
    var ioBufferFrames = 0
    var sampleRate: Double = 48000
    var showAllProcesses = false
    var lastRealOutputUID: String? {
        didSet { if let old = oldValue, old != lastRealOutputUID { previousOutputUID = old } }
    }
    /// The output used before the current one, so unplugging headphones goes back to it.
    var previousOutputUID: String?
    /// Switch AudioHub Output to a newly connected output that ranks higher in `outputPriority`.
    var autoSwitchOutput = true
    /// Output UIDs, best first. Unlisted outputs never trigger an automatic switch.
    var outputPriority: [String] = []
    /// Names of outputs seen so far, so disconnected ones still have a name in the priority list.
    var knownOutputs: [String: String] = [:]
    var devices: [VirtualDevice] = [VirtualDevice.main]
    var links: [Link] = []
    var outputs: [String: OutputSettings] = [:]
    var userPresets: [EQPreset] = []
    var apps: [String: AppStrip] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        guard version == AppState.schemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: c, debugDescription: "state file from an older version")
        }
        engineEnabled = try c.decodeIfPresent(Bool.self, forKey: .engineEnabled) ?? true
        takeOverDefaultOutput = try c.decodeIfPresent(Bool.self, forKey: .takeOverDefaultOutput) ?? true
        mainFollowsSystemOutput = try c.decodeIfPresent(Bool.self, forKey: .mainFollowsSystemOutput) ?? true
        autoAlignLatency = try c.decodeIfPresent(Bool.self, forKey: .autoAlignLatency) ?? true
        ioBufferFrames = max(try c.decodeIfPresent(Int.self, forKey: .ioBufferFrames) ?? 0, 0)
        sampleRate = try c.decodeIfPresent(Double.self, forKey: .sampleRate) ?? 48000
        showAllProcesses = try c.decodeIfPresent(Bool.self, forKey: .showAllProcesses) ?? false
        lastRealOutputUID = try c.decodeIfPresent(String.self, forKey: .lastRealOutputUID)
        previousOutputUID = try c.decodeIfPresent(String.self, forKey: .previousOutputUID)
        autoSwitchOutput = try c.decodeIfPresent(Bool.self, forKey: .autoSwitchOutput) ?? true
        outputPriority = try c.decodeIfPresent([String].self, forKey: .outputPriority) ?? []
        knownOutputs = try c.decodeIfPresent([String: String].self, forKey: .knownOutputs) ?? [:]
        devices = try c.decodeIfPresent([VirtualDevice].self, forKey: .devices) ?? [VirtualDevice.main]
        links = try c.decodeIfPresent([Link].self, forKey: .links) ?? []
        outputs = try c.decodeIfPresent([String: OutputSettings].self, forKey: .outputs) ?? [:]
        userPresets = try c.decodeIfPresent([EQPreset].self, forKey: .userPresets) ?? []
        apps = try c.decodeIfPresent([String: AppStrip].self, forKey: .apps) ?? [:]
        normalize()
    }

    // MARK: Lookups

    func device(_ uid: String) -> VirtualDevice? { devices.first { $0.uid == uid } }

    func isVirtual(_ uid: String) -> Bool { devices.contains { $0.uid == uid } }

    // MARK: Invariants

    /// Keeps the state self-consistent: main device first and 1 pair, unique UIDs, sane sizes,
    /// links only between things that exist, and no routing loops.
    mutating func normalize() {
        var seen = Set<String>()
        var clean: [VirtualDevice] = []
        var main = devices.first { $0.isMain } ?? VirtualDevice.main
        main.pairs = 1
        main.live = false
        main.name = VirtualDevice.main.name
        clean.append(main)
        seen.insert(main.uid)
        for var d in devices where !d.isMain {
            guard !d.uid.isEmpty, !seen.contains(d.uid), clean.count < AudioHubIDs.maxDevices else { continue }
            d.pairs = min(max(d.pairs, 1), AudioHubIDs.maxPairsPerDevice)
            if d.name.trimmingCharacters(in: .whitespaces).isEmpty { d.name = "AudioHub Device" }
            clean.append(d)
            seen.insert(d.uid)
        }
        devices = clean

        var linkSeen = Set<String>()
        var kept: [Link] = []
        for var link in links {
            if link.outputPair < 0 { link.outputPair = outputs[link.outputUID]?.channelPair ?? 0 }
            link.outputPair = max(link.outputPair, 0)
            guard let source = device(link.deviceUID), link.pair >= 0, link.pair < source.pairs,
                  link.outputUID != link.deviceUID, !linkSeen.contains(link.id)
            else { continue }
            if isVirtual(link.outputUID), Self.reachable(from: link.outputUID, to: link.deviceUID, in: kept) {
                continue // would close a loop
            }
            linkSeen.insert(link.id)
            kept.append(link)
        }
        links = kept

        // App routes: unique, valid pairs, and never AudioHub Output itself (unrouted apps already play there).
        for (id, strip) in apps {
            var routeSeen = Set<AppRoute>()
            let kept = strip.routes.filter { r in
                guard r.pair >= 0, !r.targetUID.isEmpty, r.targetUID != AudioHubIDs.mainDeviceUID,
                      routeSeen.insert(r).inserted else { return false }
                if let d = device(r.targetUID) { return r.pair < d.pairs }
                // Other AudioHub UIDs are devices that were removed.
                return !r.targetUID.hasPrefix(AudioHubIDs.deviceUIDPrefix)
            }
            if kept != strip.routes { apps[id]?.routes = kept }
        }
    }

    /// True if audio from `from` can already reach `to` through `links`.
    static func reachable(from: String, to: String, in links: [Link]) -> Bool {
        var stack = [from]
        var visited = Set<String>()
        while let current = stack.popLast() {
            if current == to { return true }
            guard visited.insert(current).inserted else { continue }
            for link in links where link.deviceUID == current { stack.append(link.outputUID) }
        }
        return false
    }

    /// Whether adding a link from `device` to `output` would create a loop.
    func wouldLoop(device: String, output: String) -> Bool {
        if device == output { return true }
        return isVirtual(output) && Self.reachable(from: output, to: device, in: links)
    }

    func hasLink(device: String, pair: Int, output: String, outputPair: Int = 0) -> Bool {
        links.contains { $0.deviceUID == device && $0.pair == pair && $0.outputUID == output && $0.outputPair == outputPair }
    }
}

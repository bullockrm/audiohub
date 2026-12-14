import AHDSP
import AudioToolbox
import CoreAudio
import Foundation

// MARK: - EQ bridge to the C core

extension EQSettings {
    /// The C description of this EQ.
    func makeParams() -> AHEqParams {
        var p = AHEqParams()
        ah_eq_defaults(&p)
        p.enabled = enabled
        p.preampDB = preampDB
        let n = min(bands.count, Int(AH_EQ_MAX_BANDS))
        p.bandCount = UInt32(n)
        withUnsafeMutableBytes(of: &p.bands) { raw in
            let buffer = raw.bindMemory(to: AHBand.self)
            for i in 0..<n {
                let b = bands[i]
                buffer[i] = AHBand(enabled: b.enabled, type: Int32(b.type.rawValue), freqHz: b.freq, gainDB: b.gain, q: b.q)
            }
        }
        p.hpf = AHCutFilter(enabled: hpf.enabled, freqHz: hpf.freq, sections: UInt32(hpf.sections))
        p.lpf = AHCutFilter(enabled: lpf.enabled, freqHz: lpf.freq, sections: UInt32(lpf.sections))
        return p
    }

    /// Response sampled at many frequencies in one go (builds the C description once).
    func responseCurve(at frequencies: [Double], sampleRate: Double = 48000) -> [Double] {
        var p = makeParams()
        return frequencies.map { ah_eq_response_db(&p, sampleRate, $0) }
    }

    /// Magnitude response in dB of the whole EQ (filters and bands, not preamp), for drawing.
    func responseDB(at frequency: Double, sampleRate: Double = 48000) -> Double {
        var p = makeParams()
        return ah_eq_response_db(&p, sampleRate, frequency)
    }
}

// MARK: - Shared aggregate-device plumbing

/// Tearing down aggregate devices and taps can block while coreaudiod finishes in-flight I/O, so it
/// never runs on the main thread. One serial queue also orders it ahead of driver changes.
let audioTeardownQueue = DispatchQueue(label: "local.audiohub.audio-teardown")

private enum Aggregate {
    /// Waits briefly for a freshly created aggregate to publish its streams, then checks that the
    /// first buffers are the ones we expect. Aggregates list sub-device streams in sub-device order,
    /// and the DSP glue relies on that.
    static func waitForLayout(
        _ aggregate: AudioObjectID,
        input expectedInput: [Int],
        output expectedOutput: [Int]
    ) throws {
        for _ in 0..<60 {
            let inputs = CA.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeInput)
            let outputs = CA.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeOutput)
            if inputs.count >= expectedInput.count, Array(inputs.prefix(expectedInput.count)) == expectedInput,
               outputs.count >= expectedOutput.count, Array(outputs.prefix(expectedOutput.count)) == expectedOutput {
                return
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let inputs = CA.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeInput)
        let outputs = CA.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeOutput)
        throw AudioError("Unexpected aggregate device layout (in \(inputs), out \(outputs); wanted in \(expectedInput), out \(expectedOutput))")
    }

    static func destroy(aggregate: inout AudioObjectID, proc: inout AudioDeviceIOProcID?) {
        if aggregate != CA.unknown {
            if let p = proc {
                _ = AudioDeviceStop(aggregate, p)
                _ = AudioDeviceDestroyIOProcID(aggregate, p)
            }
            _ = AudioHardwareDestroyAggregateDevice(aggregate)
        }
        proc = nil
        aggregate = CA.unknown
    }
}

// MARK: - Process taps

/// One process tap: an app's audio, muted at its normal destination while the tap is being read.
struct ProcessTap {
    let id: AudioObjectID
    let uuid: String
    /// How many AudioBuffers it occupies in an aggregate's input (1 interleaved, N planar).
    let buffers: Int
    let channels: Int

    static func create(name: String, processes: [AudioObjectID]) throws -> ProcessTap {
        let tap = CATapDescription()
        tap.name = "AudioHub \(name)"
        tap.processes = processes
        tap.isExclusive = false
        tap.isMixdown = true
        tap.isMono = false
        tap.isPrivate = true
        tap.muteBehavior = .mutedWhenTapped
        tap.deviceUID = nil
        tap.stream = 0

        var tapID = CA.unknown
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "Creating audio tap for \(name)")
        let format = CA.scalar(tapID, kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        let planar = ((format?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = Int(max(format?.mChannelsPerFrame ?? 2, 1))
        return ProcessTap(id: tapID, uuid: tap.uuid.uuidString, buffers: planar ? channels : 1, channels: channels)
    }

    /// Unmutes the apps.
    static func destroy(_ ids: [AudioObjectID]) {
        for id in ids { _ = AudioHardwareDestroyProcessTap(id) }
    }

    static func tapList(_ taps: [ProcessTap]) -> [[String: Any]] {
        taps.map { [kAudioSubTapUIDKey: $0.uuid, kAudioSubTapDriftCompensationKey: true] }
    }
}

// MARK: - Output engine

struct FeedSpec: Equatable {
    let deviceUID: String
    let pair: Int
    /// Stereo pair of the output device this feed plays on (0 = channels 1-2).
    let outputPair: Int
}

/// An app played straight to this output through its own process tap.
struct TapFeedSpec: Equatable {
    let appID: String
    let processes: [AudioObjectID]
    let outputPair: Int
}

struct OutputConfig: Equatable {
    let outputUID: String
    let feeds: [FeedSpec]
    let taps: [TapFeedSpec]
    let sampleRate: Double
    /// Requested IO buffer size in frames (0 = system default).
    let bufferFrames: Int
}

/// One DSP chain (EQ, volume, ...) per output pair in use. They share one aggregate device and one
/// IO callback; each writes only its own pair of channels.
private final class BusSet {
    let outs: [OpaquePointer]
    /// The same pointers in manually managed memory, so the realtime callback never touches ARC.
    let raw: UnsafeMutablePointer<OpaquePointer?>

    init(_ outs: [OpaquePointer]) {
        self.outs = outs
        raw = UnsafeMutablePointer<OpaquePointer?>.allocate(capacity: max(outs.count, 1))
        for (i, o) in outs.enumerated() { raw[i] = o }
    }

    deinit {
        for o in outs { ah_out_destroy(o) }
        raw.deallocate()
    }
}

/// Plays virtual-device channel pairs and tapped apps to one output device.
///
///   virtual device input streams + app taps  (drift-compensated to the output's clock)
///     -> aggregate device input
///     -> ah_out_process_abl()   (feed gain, preamp, EQ, volume, balance, limiter, delay)
///     -> aggregate device output (= the output device, on the chosen channel pair)
///
/// Main-thread only. The realtime callback touches only the C object, through a raw pointer.
final class OutputEngine {
    private(set) var config: OutputConfig?
    private(set) var sampleRate: Double = 0
    /// Estimated delay of this path (output hardware plus our buffers), in milliseconds.
    private(set) var baseLatencyMs: Double = 0

    private var buses: BusSet?
    /// For each entry of `config.feeds` and then `config.taps`: which bus handles it and its index
    /// inside that bus.
    private var feedRoutes: [(bus: Int, index: Int)] = []
    private var tapIDs: [AudioObjectID] = []
    private var aggregateID = CA.unknown
    private var procID: AudioDeviceIOProcID?
    /// Core Audio object IDs of the output and feed devices this engine was built on.
    private(set) var deviceIDs: [AudioObjectID] = []

    deinit { stop() }

    var isRunning: Bool { procID != nil }

    /// The object IDs `config` would be built on right now. A device that disconnects and comes back
    /// (Bluetooth headphones, a monitor waking up) keeps its UID but gets a new object ID, and the old
    /// aggregate goes silent, so the router compares these to decide whether to rebuild.
    static func deviceIDs(_ config: OutputConfig, _ devices: [String: AudioDeviceInfo]) -> [AudioObjectID] {
        var uids = [config.outputUID]
        for feed in config.feeds where !uids.contains(feed.deviceUID) { uids.append(feed.deviceUID) }
        return uids.map { devices[$0]?.id ?? CA.unknown }
    }

    /// Running on the same device objects as `devices` describes, with its aggregate still alive.
    func isCurrent(_ config: OutputConfig, _ devices: [String: AudioDeviceInfo]) -> Bool {
        isRunning && self.config == config && deviceIDs == Self.deviceIDs(config, devices)
            && CA.scalar(aggregateID, kAudioDevicePropertyDeviceIsAlive, default: UInt32(0)) != 0
    }

    func start(_ config: OutputConfig, devices: [String: AudioDeviceInfo]) throws {
        stop()
        do {
            try startUnchecked(config, devices)
            self.config = config
            deviceIDs = Self.deviceIDs(config, devices)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        Aggregate.destroy(aggregate: &aggregateID, proc: &procID)
        ProcessTap.destroy(tapIDs)
        tapIDs = []
        // The IO proc is gone, so nothing reads the DSP objects any more.
        buses = nil
        feedRoutes = []
        config = nil
        deviceIDs = []
    }

    /// Like stop(), but the slow part runs on `audioTeardownQueue`. The engine is idle straight away.
    func stopAsync() {
        let aggregate = aggregateID, proc = procID, held = buses, taps = tapIDs
        aggregateID = CA.unknown
        procID = nil
        buses = nil
        tapIDs = []
        feedRoutes = []
        config = nil
        deviceIDs = []
        guard aggregate != CA.unknown || held != nil || !taps.isEmpty else { return }
        audioTeardownQueue.async {
            var a = aggregate, p = proc
            Aggregate.destroy(aggregate: &a, proc: &p)
            ProcessTap.destroy(taps)
            withExtendedLifetime(held) {} // the DSP objects are freed only after the IO proc is gone
        }
    }

    private func startUnchecked(_ config: OutputConfig, _ devices: [String: AudioDeviceInfo]) throws {
        guard let output = devices[config.outputUID] else { throw AudioError("The output device is not available") }
        let feedCount = config.feeds.count + config.taps.count
        guard feedCount > 0 else { throw AudioError("Nothing feeds this output") }
        guard feedCount <= Int(AH_MAX_FEEDS) else { throw AudioError("Too many sources feed one output") }

        var feedDevices: [AudioDeviceInfo] = []
        for feed in config.feeds {
            guard let device = devices[feed.deviceUID] else { throw AudioError("A virtual device is not available") }
            if !feedDevices.contains(where: { $0.uid == device.uid }) { feedDevices.append(device) }
        }

        // Aggregate sub-devices must share a rate. Move everything to the chosen engine rate when it
        // is offered; otherwise the aggregate follows the output device.
        CA.ensureRate(output.id, config.sampleRate)
        for device in feedDevices { CA.ensureRate(device.id, config.sampleRate) }

        // One tap per app played here directly.
        var taps: [ProcessTap] = []
        for spec in config.taps {
            let tap = try ProcessTap.create(name: spec.appID, processes: spec.processes)
            tapIDs.append(tap.id)
            taps.append(tap)
        }

        let subDevices: [[String: Any]] =
            feedDevices.map { [kAudioSubDeviceUIDKey: $0.uid, kAudioSubDeviceDriftCompensationKey: 1] }
            + [[kAudioSubDeviceUIDKey: output.uid]]
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AudioHub to \(output.name)",
            kAudioAggregateDeviceUIDKey: "agg.audiohub." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
        ]
        if !taps.isEmpty {
            description[kAudioAggregateDeviceTapAutoStartKey] = true
            description[kAudioAggregateDeviceTapListKey] = ProcessTap.tapList(taps)
        }
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID), "Creating aggregate device")

        try Aggregate.waitForLayout(
            aggregateID,
            input: feedDevices.map(\.inputChannels),
            output: feedDevices.map(\.outputChannels))

        // Taps are the last input buffers, after the virtual devices and any inputs of the output device.
        let tapBuffers = taps.reduce(0) { $0 + $1.buffers }
        let expectedInputs = feedDevices.count + CA.bufferChannels(output.id, scope: kAudioObjectPropertyScopeInput).count + tapBuffers
        var inputCount = CA.bufferChannels(aggregateID, scope: kAudioObjectPropertyScopeInput).count
        for _ in 0..<60 where inputCount < expectedInputs {
            Thread.sleep(forTimeInterval: 0.02)
            inputCount = CA.bufferChannels(aggregateID, scope: kAudioObjectPropertyScopeInput).count
        }
        guard inputCount >= expectedInputs else {
            throw AudioError("The app taps did not appear on the aggregate device (\(inputCount) of \(expectedInputs) inputs)")
        }
        var tapStarts: [Int] = []
        var next = inputCount - tapBuffers
        for tap in taps {
            tapStarts.append(next)
            next += tap.buffers
        }
        CA.setBufferFrames(aggregateID, config.bufferFrames)

        // Where each stereo result goes: skip the virtual devices' own output buffers, then walk the
        // output device's buffers to the requested channel pair (falling back to the first pair).
        let outputBuffers = Array(CA.bufferChannels(aggregateID, scope: kAudioObjectPropertyScopeOutput).dropFirst(feedDevices.count))
        func sink(forPair wanted: Int) -> (buffer: Int, channel: Int)? {
            for pair in [wanted, 0] {
                var remaining = pair * 2
                for (index, channels) in outputBuffers.enumerated() {
                    if remaining < channels { return (feedDevices.count + index, remaining) }
                    remaining -= channels
                }
            }
            return nil
        }

        let rate = CA.scalar(aggregateID, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) ?? 0
        sampleRate = rate > 0 ? rate : config.sampleRate

        // One bus per output pair in use. Feed indices run over config.feeds, then config.taps.
        let outputPairs = config.feeds.map(\.outputPair) + config.taps.map(\.outputPair)
        let pairs = Array(Set(outputPairs)).sorted()
        var outs: [OpaquePointer] = []
        var routes = [(bus: Int, index: Int)](repeating: (0, 0), count: feedCount)
        for (busIndex, pair) in pairs.enumerated() {
            guard let target = sink(forPair: pair) else {
                outs.forEach { ah_out_destroy($0) }
                throw AudioError("\(output.name) has no output channels")
            }
            let members = outputPairs.indices.filter { outputPairs[$0] == pair }
            guard let dsp = ah_out_create(sampleRate, UInt32(members.count)) else {
                outs.forEach { ah_out_destroy($0) }
                throw AudioError("Could not allocate the DSP chain")
            }
            outs.append(dsp)
            for (local, feedIndex) in members.enumerated() {
                if feedIndex < config.feeds.count {
                    let feed = config.feeds[feedIndex]
                    let deviceIndex = feedDevices.firstIndex { $0.uid == feed.deviceUID } ?? 0
                    ah_out_map_feed(dsp, UInt32(local), UInt32(deviceIndex), UInt32(feed.pair * 2))
                } else {
                    let t = feedIndex - config.feeds.count
                    let start = UInt32(tapStarts[t])
                    if taps[t].buffers >= 2 {
                        ah_out_map_feed_planar(dsp, UInt32(local), start, start + 1)
                    } else if taps[t].channels == 1 {
                        ah_out_map_feed_planar(dsp, UInt32(local), start, start) // mono tap
                    } else {
                        ah_out_map_feed(dsp, UInt32(local), start, 0)
                    }
                }
                routes[feedIndex] = (busIndex, local)
            }
            ah_out_map_sink(dsp, UInt32(target.buffer), UInt32(target.channel))
        }
        let set = BusSet(outs)
        buses = set
        feedRoutes = routes

        let hardwareFrames = CA.fixedLatencyFrames(output.id, scope: kAudioObjectPropertyScopeOutput)
        let bufferFrames = CA.bufferFrames(aggregateID)
        baseLatencyMs = Double(hardwareFrames + 2 * bufferFrames) / sampleRate * 1000

        let raw = set.raw
        let count = outs.count
        let block: AudioDeviceIOBlock = { _, inInputData, _, outOutputData, _ in
            // The first bus clears the output buffers; the others add their own pair.
            for i in 0..<count {
                guard let bus = raw[i] else { continue }
                if i == 0 {
                    ah_out_process_abl(bus, inInputData, outOutputData)
                } else {
                    ah_out_process_abl_add(bus, inInputData, outOutputData)
                }
            }
        }
        var proc: AudioDeviceIOProcID?
        // A nil queue runs the block directly on the HAL's realtime IO thread.
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil, block), "Creating IO proc")
        procID = proc
        try check(AudioDeviceStart(aggregateID, proc), "Starting audio")
    }

    /// Pushes settings to the realtime side. Cheap enough to call on every edit.
    /// `feeds` is in the same order as `config.feeds` followed by `config.taps`.
    func apply(settings: OutputSettings, delayMs: Float, feeds: [(gainDB: Float, on: Bool)]) {
        guard let buses else { return }
        var eq = settings.eq.makeParams()
        for out in buses.outs {
            ah_out_set_eq(out, &eq)
            ah_out_set_master(out, settings.volumeDB, settings.mute, settings.balance, settings.limiter, delayMs)
        }
        for (i, feed) in feeds.enumerated() where i < feedRoutes.count {
            let route = feedRoutes[i]
            ah_out_set_feed(buses.outs[route.bus], UInt32(route.index), feed.gainDB, feed.on)
        }
    }

    /// Level of one feed (same indexing as `apply`), after its gain. Resets when read.
    func feedPeak(_ index: Int) -> Float {
        guard let buses, index < feedRoutes.count else { return 0 }
        let route = feedRoutes[index]
        return ah_out_feed_peak(buses.outs[route.bus], UInt32(route.index))
    }

    func peak(channel: Int) -> Float {
        guard let buses else { return 0 }
        var level: Float = 0
        for out in buses.outs { level = max(level, ah_out_peak(out, UInt32(channel))) }
        return level
    }
}

// MARK: - Injector engine

struct SourceSpec: Equatable {
    /// The app's stable id (bundle ID or path key).
    let id: String
    let processes: [AudioObjectID]
    let pair: Int
}

struct InjectorConfig: Equatable {
    let deviceUID: String
    let channels: Int
    let sources: [SourceSpec]
    let sampleRate: Double
    /// Requested IO buffer size in frames (0 = system default).
    let bufferFrames: Int
}

/// Captures apps with process taps (muting them at their normal output) and writes them into the
/// channel pairs of one virtual device.
///
///   taps -> aggregate input -> ah_mix_process_abl() -> aggregate output (= the virtual device)
final class InjectorEngine {
    private(set) var config: InjectorConfig?

    private var mixer: OpaquePointer?
    private var tapIDs: [AudioObjectID] = []
    private var aggregateID = CA.unknown
    private var procID: AudioDeviceIOProcID?

    deinit { stop() }

    var isRunning: Bool { procID != nil }

    func start(_ config: InjectorConfig, devices: [String: AudioDeviceInfo]) throws {
        stop()
        do {
            try startUnchecked(config, devices)
            self.config = config
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        Aggregate.destroy(aggregate: &aggregateID, proc: &procID)
        ProcessTap.destroy(tapIDs) // unmutes the apps
        tapIDs.removeAll()
        if let mixer { ah_mix_destroy(mixer) }
        mixer = nil
        config = nil
    }

    /// Like stop(), but the slow part runs on `audioTeardownQueue`. Apps are unmuted when it finishes.
    func stopAsync() {
        let aggregate = aggregateID, proc = procID, taps = tapIDs, dsp = mixer
        aggregateID = CA.unknown
        procID = nil
        tapIDs = []
        mixer = nil
        config = nil
        guard aggregate != CA.unknown || !taps.isEmpty || dsp != nil else { return }
        audioTeardownQueue.async {
            var a = aggregate, p = proc
            Aggregate.destroy(aggregate: &a, proc: &p)
            ProcessTap.destroy(taps)
            if let dsp { ah_mix_destroy(dsp) }
        }
    }

    private func startUnchecked(_ config: InjectorConfig, _ devices: [String: AudioDeviceInfo]) throws {
        guard let device = devices[config.deviceUID] else { throw AudioError("The virtual device is not available") }
        guard !config.sources.isEmpty else { throw AudioError("Nothing to capture") }
        guard config.sources.count <= Int(AH_MAX_SOURCES) else { throw AudioError("Too many apps routed to one device") }

        CA.ensureRate(device.id, config.sampleRate)

        // 1. One tap per app. Tapped audio is muted at its original destination.
        var taps: [ProcessTap] = []
        for spec in config.sources {
            let tap = try ProcessTap.create(name: spec.id, processes: spec.processes)
            tapIDs.append(tap.id)
            taps.append(tap)
        }

        // 2. Private aggregate: the virtual device (main clock, we write to its output) plus the taps.
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AudioHub into \(device.name)",
            kAudioAggregateDeviceUIDKey: "agg.audiohub." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: ProcessTap.tapList(taps),
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID), "Creating aggregate device")
        try Aggregate.waitForLayout(aggregateID, input: [device.inputChannels], output: [device.outputChannels])
        CA.setBufferFrames(aggregateID, config.bufferFrames)

        // 3. Mixer at the aggregate's sample rate.
        let rate = CA.scalar(aggregateID, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) ?? 0
        guard let mix = ah_mix_create(rate > 0 ? rate : config.sampleRate, UInt32(config.sources.count), UInt32(device.outputChannels)) else {
            throw AudioError("Could not allocate the mixer")
        }
        mixer = mix

        // Taps are normally interleaved stereo (one buffer each); planar taps use one buffer per channel.
        for (index, tap) in taps.enumerated() {
            ah_mix_set_tap_buffers(mix, UInt32(index), UInt32(tap.buffers))
        }
        for (index, spec) in config.sources.enumerated() {
            ah_mix_set_source(mix, UInt32(index), UInt32(spec.pair), 0, false)
        }

        let raw = mix
        let block: AudioDeviceIOBlock = { _, inInputData, _, outOutputData, _ in
            ah_mix_process_abl(raw, inInputData, outOutputData)
        }
        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil, block), "Creating IO proc")
        procID = proc
        try check(AudioDeviceStart(aggregateID, proc), "Starting audio")
    }

    /// `strips` must be in the same order as `config.sources`.
    func apply(strips: [(pair: Int, gainDB: Float, mute: Bool)]) {
        guard let mixer else { return }
        for (i, s) in strips.enumerated() {
            ah_mix_set_source(mixer, UInt32(i), UInt32(s.pair), s.gainDB, s.mute)
        }
    }

    func peak(source: Int) -> Float {
        guard let mixer else { return 0 }
        return ah_mix_source_peak(mixer, UInt32(source))
    }
}

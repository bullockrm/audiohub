import AudioToolbox
import CoreAudio
import Foundation

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let transportType: UInt32
    let outputChannels: Int
    let inputChannels: Int

    /// One of the virtual devices published by this app's driver.
    var isAudioHub: Bool { uid.hasPrefix(AudioHubIDs.deviceUIDPrefix) }
    /// A real device AudioHub can play to: not ours, and not an aggregate.
    var isHardware: Bool { !isAudioHub && !isAggregate }
    /// Aggregate / multi-output devices cannot be nested inside the aggregate we build.
    var isAggregate: Bool { transportType == kAudioDeviceTransportTypeAggregate }
}

/// Tracks the list of output devices and the system default output.
@MainActor
final class DeviceMonitor: ObservableObject {
    @Published private(set) var outputDevices: [AudioDeviceInfo] = []
    @Published private(set) var defaultOutput: AudioDeviceInfo?

    /// Called after every refresh (even if nothing changed); the router de-duplicates.
    var onChange: (() -> Void)?

    private var listeners: [PropertyListener] = []

    init() {
        let refresh: () -> Void = { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        listeners = [
            PropertyListener(object: CA.system, address: CA.address(kAudioHardwarePropertyDevices), handler: refresh),
            PropertyListener(object: CA.system, address: CA.address(kAudioHardwarePropertyDefaultOutputDevice), handler: refresh),
        ]
        refresh()
    }

    /// Makes `device` the Mac's default output (and system-sound output).
    func setDefaultOutput(_ device: AudioDeviceInfo) {
        CA.setScalar(CA.system, kAudioHardwarePropertyDefaultOutputDevice, value: device.id)
        CA.setScalar(CA.system, kAudioHardwarePropertyDefaultSystemOutputDevice, value: device.id)
    }

    func device(uid: String) -> AudioDeviceInfo? { outputDevices.first { $0.uid == uid } }

    func refresh() {
        var found: [AudioDeviceInfo] = []
        for id in CA.array(CA.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self) {
            guard let uid = CA.string(id, kAudioDevicePropertyDeviceUID),
                  let name = CA.string(id, kAudioObjectPropertyName)
            else { continue }

            let outputs = CA.channelCount(id, scope: kAudioObjectPropertyScopeOutput)
            guard outputs > 0 else { continue }
            let inputs = CA.channelCount(id, scope: kAudioObjectPropertyScopeInput)
            let transport = CA.scalar(id, kAudioDevicePropertyTransportType, default: UInt32(0)) ?? 0

            found.append(AudioDeviceInfo(
                id: id, uid: uid, name: name, transportType: transport,
                outputChannels: outputs, inputChannels: inputs))
        }
        found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let defaultID = CA.scalar(CA.system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(0)) ?? 0
        let current = found.first { $0.id == defaultID }

        if found != outputDevices { outputDevices = found }
        if current != defaultOutput { defaultOutput = current }
        onChange?()
    }
}

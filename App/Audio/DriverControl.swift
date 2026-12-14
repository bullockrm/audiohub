import CoreAudio
import Foundation

/// What the driver needs to know about one virtual device.
struct DriverDevice: Equatable {
    var uid: String
    var name: String
    var channels: Int
    /// Estimated delay (frames) between an app writing to the device and sound leaving the speakers.
    var latencyFrames: Int
}

/// Talks to the loopback driver: pushes the device list to it and reads and writes the volume and
/// mute controls that macOS (volume keys, menu bar slider) moves.
enum DriverControl {
    /// 'ahcf': the driver's configuration property on its plug-in object.
    static let configSelector: AudioObjectPropertySelector = 0x6168_6366

    /// The driver's plug-in object, if coreaudiod has loaded the driver.
    static func pluginObject() -> AudioObjectID? {
        var addr = CA.address(kAudioHardwarePropertyPlugInForBundleID)
        var bundle: CFString = AudioHubIDs.driverBundleID as CFString
        var plugin = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioValueTranslation>.size)

        let status = withUnsafeMutablePointer(to: &bundle) { bundlePtr in
            withUnsafeMutablePointer(to: &plugin) { pluginPtr -> OSStatus in
                var translation = AudioValueTranslation(
                    mInputData: UnsafeMutableRawPointer(bundlePtr),
                    mInputDataSize: UInt32(MemoryLayout<CFString>.size),
                    mOutputData: UnsafeMutableRawPointer(pluginPtr),
                    mOutputDataSize: UInt32(MemoryLayout<AudioObjectID>.size))
                return AudioObjectGetPropertyData(CA.system, &addr, 0, nil, &size, &translation)
            }
        }
        return (status == noErr && plugin != AudioObjectID(kAudioObjectUnknown)) ? plugin : nil
    }

    static var isLoaded: Bool { pluginObject() != nil }

    private static func propertyList(_ devices: [DriverDevice]) -> [[String: Any]] {
        devices.map {
            ["uid": $0.uid, "name": $0.name, "channels": $0.channels, "latency": $0.latencyFrames]
        }
    }

    /// Tells the driver which devices should exist. Devices appear, disappear or change size live.
    static func push(_ devices: [DriverDevice]) throws {
        guard let plugin = pluginObject() else {
            throw AudioError("The AudioHub driver is not loaded. Install it on the Setup tab.")
        }
        var addr = CA.address(configSelector)
        var value: CFArray = propertyList(devices) as CFArray
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectSetPropertyData(plugin, &addr, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        try check(status, "Sending the device list to the driver")
    }

    /// Writes the list where the driver reads it at startup, so devices exist even before the app
    /// runs. Best effort: the directory is created (and made writable) by the driver installer.
    @discardableResult
    static func writeConfigFile(_ devices: [DriverDevice]) -> Bool {
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: propertyList(devices), format: .xml, options: 0)
        else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: AudioHubIDs.configFile), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: Volume and mute (output scope, main element)

    static func volumeDB(_ device: AudioObjectID) -> Float? {
        CA.scalar(device, kAudioDevicePropertyVolumeDecibels, scope: kAudioObjectPropertyScopeOutput, default: Float32(0))
    }

    static func volumeScalar(_ device: AudioObjectID) -> Float? {
        CA.scalar(device, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, default: Float32(0))
    }

    static func setVolumeScalar(_ device: AudioObjectID, _ value: Float) {
        CA.setScalar(device, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, value: Float32(value))
    }

    static func isMuted(_ device: AudioObjectID) -> Bool? {
        CA.scalar(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, default: UInt32(0)).map { $0 != 0 }
    }

    static func setMuted(_ device: AudioObjectID, _ muted: Bool) {
        CA.setScalar(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, value: UInt32(muted ? 1 : 0))
    }
}

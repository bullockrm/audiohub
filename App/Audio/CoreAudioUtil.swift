import AudioToolbox
import CoreAudio
import Foundation

// MARK: - Errors

struct AudioError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Renders an OSStatus as its four-character code when it has one ('!dev'), else as a number.
func fourCC(_ status: OSStatus) -> String {
    let n = UInt32(bitPattern: status)
    let bytes = [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }), let s = String(bytes: bytes, encoding: .ascii) {
        return "'\(s)'"
    }
    return "\(status)"
}

func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    guard status == noErr else {
        throw AudioError("\(what()) failed (OSStatus \(status) \(fourCC(status)))")
    }
}

// MARK: - Property access

/// Thin helpers over the C property API. Everything returns nil / empty on failure
/// instead of throwing, because devices can disappear at any moment.
enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// Reads a fixed-size value (integers, floats, plain structs).
    static func scalar<T>(
        _ id: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        default initial: T
    ) -> T? {
        var addr = address(selector, scope: scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    /// Reads a CFString property.
    static func string(
        _ id: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var addr = address(selector, scope: scope)
        var cf: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &cf) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let cf else { return nil }
        return cf as String
    }

    /// Reads an array of fixed-size elements (object lists, etc.).
    static func array<T>(
        _ id: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        of type: T.Type
    ) -> [T] {
        var addr = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            var bytes = size
            let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &bytes, buffer.baseAddress!)
            initialized = status == noErr ? Int(bytes) / MemoryLayout<T>.stride : 0
        }
    }

    /// Total channel count of a device in one scope (input or output).
    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Maps a PID to its Core Audio process object (nil if the process has no audio connection).
    static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var qualifier = pid
        var object = unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            system, &addr, UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &object)
        return (status == noErr && object != unknown) ? object : nil
    }
}

// MARK: - Property listeners

/// Registers a block listener and removes it again on deinit.
final class PropertyListener {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init(
        object: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue = .main,
        handler: @escaping () -> Void
    ) {
        self.object = object
        self.address = address
        self.queue = queue
        self.block = { _, _ in handler() }
        var addr = address
        _ = AudioObjectAddPropertyListenerBlock(object, &addr, queue, block)
    }

    deinit {
        var addr = address
        _ = AudioObjectRemovePropertyListenerBlock(object, &addr, queue, block)
    }
}

// MARK: - More helpers

extension CA {
    /// Writes a fixed-size value. Returns the OSStatus.
    @discardableResult
    static func setScalar<T>(
        _ id: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        value: T
    ) -> OSStatus {
        var addr = address(selector, scope: scope)
        var v = value
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<T>.size), &v)
    }

    /// Channel count of each stream buffer of a device in one scope, in buffer order.
    static func bufferChannels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    /// Frames of delay a device adds in one direction: device latency + safety offset + the first
    /// stream's latency. (Buffer size is separate.)
    static func fixedLatencyFrames(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        let device = Int(scalar(id, kAudioDevicePropertyLatency, scope: scope, default: UInt32(0)) ?? 0)
        let safety = Int(scalar(id, kAudioDevicePropertySafetyOffset, scope: scope, default: UInt32(0)) ?? 0)
        let streams = array(id, kAudioDevicePropertyStreams, scope: scope, of: AudioObjectID.self)
        let stream = streams.first.map {
            Int(scalar($0, kAudioStreamPropertyLatency, default: UInt32(0)) ?? 0)
        } ?? 0
        return device + safety + stream
    }

    static func bufferFrames(_ id: AudioObjectID) -> Int {
        Int(scalar(id, kAudioDevicePropertyBufferFrameSize, default: UInt32(0)) ?? 0)
    }

    /// Asks for an IO buffer size (clamped to what the device allows). 0 leaves it alone.
    static func setBufferFrames(_ id: AudioObjectID, _ frames: Int) {
        guard frames > 0 else { return }
        var wanted = Double(frames)
        if let range = scalar(id, kAudioDevicePropertyBufferFrameSizeRange, default: AudioValueRange()) {
            wanted = min(max(wanted, range.mMinimum), range.mMaximum)
        }
        _ = setScalar(id, kAudioDevicePropertyBufferFrameSize, value: UInt32(wanted))
    }

    /// Nominal sample rates a device offers.
    static func supportedRates(_ id: AudioObjectID) -> [Double] {
        let ranges = array(id, kAudioDevicePropertyAvailableNominalSampleRates, of: AudioValueRange.self)
        return ranges.flatMap { r in r.mMinimum == r.mMaximum ? [r.mMinimum] : [r.mMinimum, r.mMaximum] }
    }

    /// Switches a device to `rate` when it offers it. Returns the rate it ends up at.
    @discardableResult
    static func ensureRate(_ id: AudioObjectID, _ rate: Double) -> Double {
        let current = scalar(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) ?? 0
        if abs(current - rate) < 1 { return current }
        let rates = supportedRates(id)
        if rates.contains(where: { abs($0 - rate) < 1 }) || rates.isEmpty {
            setScalar(id, kAudioDevicePropertyNominalSampleRate, value: Float64(rate))
            return scalar(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) ?? current
        }
        return current
    }
}

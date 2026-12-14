// AudioHub loopback driver: an Audio Server Plug-in that publishes configurable,
// BlackHole-style virtual devices. Whatever an app plays to a device's output side comes
// back out of the same device's input side, bit-for-bit, so other apps (DAWs, OBS, the
// AudioHub app itself) can record it.
//
// Built on libASPL (vendored in ThirdParty/libASPL, MIT).
//
// Devices
//   The set of devices is configuration, not code:
//     - "AudioHub Output" (UID local.audiohub.main) always exists. It is the device the
//       app makes the Mac's default output. Its volume and mute controls are what the
//       keyboard volume keys and the menu bar slider move.
//     - Any number of extra devices, each with its own name and an even channel count.
//   Every device has output-scope volume and mute controls. The controls only store
//   values; the AudioHub app reads them and applies them in its own signal chain.
//
// Configuration
//   * At load the driver reads /Library/Application Support/AudioHub/devices.plist
//     (an array of {uid, name, channels, latency}), if it can. The driver runs in
//     coreaudiod's sandbox, so if that file is unreadable it falls back to just
//     "AudioHub Output" and relies on the app.
//   * The app sets the custom property 'ahcf' (a property list, same shape) on the
//     plug-in object whenever the device set changes. The driver diffs it against what
//     exists: devices appear, disappear or change channel count live.
//   * 'latency' (frames) is the app's estimate of the full delay between an app writing
//     to the device and the sound leaving the speakers. It is published as the output
//     stream latency so players can shift video to match.
//
// Data path (see LoopbackRing.hpp):
//   OnWriteMixedOutput()  -> ring buffer, indexed by the HAL sample timestamp
//   OnReadClientInput()   <- same ring buffer, at the (earlier) input timestamp
// Using the HAL timestamps keeps the two sides aligned without any drift logic,
// because input and output of one device share one clock. Gaps are zero-filled so an
// idle writer never replays old audio.

#include "LoopbackRing.hpp"

#include <aspl/Driver.hpp>

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace {

constexpr Float64 kDefaultRate = 48000.0;
constexpr Float64 kRates[] = {44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0};

constexpr const char* kMainUID = "local.audiohub.main";
constexpr const char* kMainName = "AudioHub Output";
constexpr const char* kAppBundleID = "local.audiohub.app";
constexpr const char* kConfigFile = "/Library/Application Support/AudioHub/devices.plist";

// 'ahcf' on the plug-in object: get/set the device configuration (CFPropertyList).
constexpr AudioObjectPropertySelector kConfigSelector = 0x61686366;

constexpr UInt32 kMaxDevices = 16;
constexpr UInt32 kMaxChannels = 64;

struct DeviceConfig
{
    std::string uid;
    std::string name;
    UInt32 channels = 2;
    UInt32 latencyFrames = 0;
};

AudioStreamBasicDescription MakeFormat(Float64 rate, UInt32 channels)
{
    AudioStreamBasicDescription f = {};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags =
        kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBitsPerChannel = 32;
    f.mChannelsPerFrame = channels;
    f.mBytesPerFrame = static_cast<UInt32>(sizeof(Float32)) * channels;
    f.mFramesPerPacket = 1;
    f.mBytesPerPacket = f.mBytesPerFrame;
    return f;
}

std::vector<AudioStreamRangedDescription> AllFormats(UInt32 channels)
{
    std::vector<AudioStreamRangedDescription> list;
    for (Float64 rate : kRates) {
        AudioStreamRangedDescription d = {};
        d.mFormat = MakeFormat(rate, channels);
        d.mSampleRateRange.mMinimum = rate;
        d.mSampleRateRange.mMaximum = rate;
        list.push_back(d);
    }
    return list;
}

// ---------------------------------------------------------------------------
// I/O handler: the loopback ring buffer
// ---------------------------------------------------------------------------

class LoopbackHandler final : public aspl::ControlRequestHandler, public aspl::IORequestHandler
{
public:
    explicit LoopbackHandler(UInt32 channels)
        : channels_(channels)
        , ring_(channels)
    {
    }

    // Control thread, before the first I/O cycle.
    OSStatus OnStartIO() override
    {
        ring_.Reset();
        return kAudioHardwareNoError;
    }

    // Realtime thread: the mixed output of all clients.
    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&,
        Float64,
        Float64 timestamp,
        const void* bytes,
        UInt32 bytesCount) override
    {
        ring_.Write(static_cast<int64_t>(timestamp),
            static_cast<const Float32*>(bytes),
            bytesCount / (sizeof(Float32) * channels_));
    }

    // Realtime thread: what a client reading the device's input side receives.
    // Every reader sees the same data; nothing is consumed.
    void OnReadClientInput(const std::shared_ptr<aspl::Client>&,
        const std::shared_ptr<aspl::Stream>&,
        Float64,
        Float64 timestamp,
        void* bytes,
        UInt32 bytesCount) override
    {
        ring_.Read(static_cast<int64_t>(timestamp),
            static_cast<Float32*>(bytes),
            bytesCount / (sizeof(Float32) * channels_));
    }

private:
    const UInt32 channels_;
    LoopbackRing ring_;
};

// ---------------------------------------------------------------------------
// Device and stream with multi-rate support.
//
// libASPL keeps the device's nominal sample rate and its streams' formats
// independent. HAL clients change rate either through the device property or
// through a stream format, so we mirror each into the other.
// ---------------------------------------------------------------------------

class LoopbackStream final : public aspl::Stream
{
public:
    LoopbackStream(std::shared_ptr<const aspl::Context> context,
        std::shared_ptr<aspl::Device> device,
        const aspl::StreamParameters& params)
        : aspl::Stream(std::move(context), std::move(device), params)
    {
    }

    void SetRateCallback(std::function<void(Float64)> cb) { onRate_ = std::move(cb); }

    // Called by the device while it applies a new nominal rate (inside a
    // configuration change). Bypasses our overrides on purpose.
    void ApplyRate(Float64 rate)
    {
        auto physical = GetPhysicalFormat();
        physical.mSampleRate = rate;
        aspl::Stream::SetPhysicalFormatImpl(physical);

        auto virtualFormat = GetVirtualFormat();
        virtualFormat.mSampleRate = rate;
        aspl::Stream::SetVirtualFormatImpl(virtualFormat);
    }

protected:
    OSStatus SetPhysicalFormatImpl(const AudioStreamBasicDescription& format) override
    {
        const OSStatus status = aspl::Stream::SetPhysicalFormatImpl(format);
        if (status == kAudioHardwareNoError && onRate_) {
            onRate_(format.mSampleRate);
        }
        return status;
    }

    OSStatus SetVirtualFormatImpl(const AudioStreamBasicDescription& format) override
    {
        const OSStatus status = aspl::Stream::SetVirtualFormatImpl(format);
        if (status == kAudioHardwareNoError && onRate_) {
            onRate_(format.mSampleRate);
        }
        return status;
    }

private:
    std::function<void(Float64)> onRate_;
};

class LoopbackDevice final : public aspl::Device
{
public:
    LoopbackDevice(std::shared_ptr<const aspl::Context> context,
        const aspl::DeviceParameters& params,
        UInt32 channels)
        : aspl::Device(std::move(context), params)
        , channels_(channels)
    {
    }

    // Must be called once the object is owned by a shared_ptr.
    void BuildStreams(UInt32 outputLatencyFrames)
    {
        const auto self = std::static_pointer_cast<LoopbackDevice>(shared_from_this());
        const std::weak_ptr<LoopbackDevice> weakSelf = self;

        for (auto direction : {aspl::Direction::Input, aspl::Direction::Output}) {
            aspl::StreamParameters sp;
            sp.Direction = direction;
            sp.StartingChannel = 1;
            sp.Format = MakeFormat(kDefaultRate, channels_);
            sp.Latency = direction == aspl::Direction::Output ? outputLatencyFrames : 0;

            auto stream = std::make_shared<LoopbackStream>(
                GetContext(), std::static_pointer_cast<aspl::Device>(self), sp);

            stream->SetAvailablePhysicalFormatsAsync(AllFormats(channels_));
            stream->SetAvailableVirtualFormatsAsync(AllFormats(channels_));
            stream->SetRateCallback([weakSelf](Float64 rate) {
                if (auto device = weakSelf.lock()) {
                    device->OnStreamRate(rate);
                }
            });

            AddStreamAsync(stream);
            streams_.push_back(stream);
        }

        std::vector<AudioValueRange> ranges;
        for (Float64 rate : kRates) {
            ranges.push_back(AudioValueRange{rate, rate});
        }
        SetAvailableSampleRatesAsync(ranges);

        // Volume and mute controls. They store values only; the AudioHub app applies them.
        aspl::VolumeControlParameters volume;
        volume.Scope = kAudioObjectPropertyScopeOutput;
        volume.MinRawVolume = 0;
        volume.MaxRawVolume = 100;
        volume.MinDecibelVolume = -80.0f;
        volume.MaxDecibelVolume = 0.0f;
        volumeControl_ = AddVolumeControlAsync(volume);
        volumeControl_->SetScalarValue(1.0f);

        aspl::MuteControlParameters mute;
        mute.Scope = kAudioObjectPropertyScopeOutput;
        muteControl_ = AddMuteControlAsync(mute);
    }

    void OnStreamRate(Float64 rate)
    {
        if (rate != GetNominalSampleRate()) {
            SetNominalSampleRateAsync(rate);
        }
    }

    // The output stream's latency is what players add when they sync video to audio.
    void SetOutputLatency(UInt32 frames)
    {
        if (streams_.size() >= 2) {
            streams_[1]->SetLatencyAsync(frames);
        }
    }

protected:
    OSStatus SetNominalSampleRateImpl(Float64 rate) override
    {
        const OSStatus status = aspl::Device::SetNominalSampleRateImpl(rate);
        if (status == kAudioHardwareNoError) {
            for (auto& stream : streams_) {
                stream->ApplyRate(rate);
            }
        }
        return status;
    }

private:
    const UInt32 channels_;
    std::vector<std::shared_ptr<LoopbackStream>> streams_;
    std::shared_ptr<aspl::VolumeControl> volumeControl_;
    std::shared_ptr<aspl::MuteControl> muteControl_;
};

// ---------------------------------------------------------------------------
// Configuration <-> CoreFoundation
// ---------------------------------------------------------------------------

std::string ToStdString(CFTypeRef value)
{
    if (!value || CFGetTypeID(value) != CFStringGetTypeID()) {
        return {};
    }
    const auto str = static_cast<CFStringRef>(value);
    const CFIndex length = CFStringGetLength(str);
    const CFIndex capacity = CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8) + 1;
    std::vector<char> buffer(static_cast<size_t>(capacity));
    if (!CFStringGetCString(str, buffer.data(), capacity, kCFStringEncodingUTF8)) {
        return {};
    }
    return std::string(buffer.data());
}

UInt32 ToUInt32(CFTypeRef value, UInt32 fallback)
{
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return fallback;
    }
    SInt64 n = 0;
    if (!CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt64Type, &n) || n < 0) {
        return fallback;
    }
    return static_cast<UInt32>(std::min<SInt64>(n, 0x7fffffff));
}

std::vector<DeviceConfig> ParseConfig(CFPropertyListRef plist)
{
    std::vector<DeviceConfig> result;
    if (!plist || CFGetTypeID(plist) != CFArrayGetTypeID()) {
        return result;
    }
    const auto array = static_cast<CFArrayRef>(plist);
    for (CFIndex i = 0; i < CFArrayGetCount(array); i++) {
        const CFTypeRef item = CFArrayGetValueAtIndex(array, i);
        if (!item || CFGetTypeID(item) != CFDictionaryGetTypeID()) {
            continue;
        }
        const auto dict = static_cast<CFDictionaryRef>(item);
        DeviceConfig cfg;

        CFStringRef k;
        k = CFStringCreateWithCString(nullptr, "uid", kCFStringEncodingUTF8);
        cfg.uid = ToStdString(CFDictionaryGetValue(dict, k));
        CFRelease(k);
        k = CFStringCreateWithCString(nullptr, "name", kCFStringEncodingUTF8);
        cfg.name = ToStdString(CFDictionaryGetValue(dict, k));
        CFRelease(k);
        k = CFStringCreateWithCString(nullptr, "channels", kCFStringEncodingUTF8);
        cfg.channels = ToUInt32(CFDictionaryGetValue(dict, k), 2);
        CFRelease(k);
        k = CFStringCreateWithCString(nullptr, "latency", kCFStringEncodingUTF8);
        cfg.latencyFrames = ToUInt32(CFDictionaryGetValue(dict, k), 0);
        CFRelease(k);

        if (!cfg.uid.empty()) {
            result.push_back(std::move(cfg));
        }
    }
    return result;
}

CFPropertyListRef BuildConfigPlist(const std::vector<DeviceConfig>& configs)
{
    CFMutableArrayRef array = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (const auto& cfg : configs) {
        CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
            nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

        auto setString = [&](const char* key, const std::string& value) {
            CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
            CFStringRef v = CFStringCreateWithCString(nullptr, value.c_str(), kCFStringEncodingUTF8);
            CFDictionarySetValue(dict, k, v);
            CFRelease(k);
            CFRelease(v);
        };
        auto setNumber = [&](const char* key, UInt32 value) {
            CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
            SInt64 n = value;
            CFNumberRef v = CFNumberCreate(nullptr, kCFNumberSInt64Type, &n);
            CFDictionarySetValue(dict, k, v);
            CFRelease(k);
            CFRelease(v);
        };

        setString("uid", cfg.uid);
        setString("name", cfg.name);
        setNumber("channels", cfg.channels);
        setNumber("latency", cfg.latencyFrames);
        CFArrayAppendValue(array, dict);
        CFRelease(dict);
    }
    return array;
}

std::vector<DeviceConfig> ReadConfigFile()
{
    std::vector<DeviceConfig> result;
    FILE* file = std::fopen(kConfigFile, "rb");
    if (!file) {
        return result;
    }
    std::vector<UInt8> bytes;
    UInt8 chunk[4096];
    size_t n;
    while ((n = std::fread(chunk, 1, sizeof(chunk), file)) > 0 && bytes.size() < (1u << 20)) {
        bytes.insert(bytes.end(), chunk, chunk + n);
    }
    std::fclose(file);
    if (bytes.empty()) {
        return result;
    }

    CFDataRef data = CFDataCreate(nullptr, bytes.data(), static_cast<CFIndex>(bytes.size()));
    if (!data) {
        return result;
    }
    CFPropertyListRef plist =
        CFPropertyListCreateWithData(nullptr, data, kCFPropertyListImmutable, nullptr, nullptr);
    CFRelease(data);
    if (plist) {
        result = ParseConfig(plist);
        CFRelease(plist);
    }
    return result;
}

// ---------------------------------------------------------------------------
// Device manager: owns the live devices and diffs configuration changes into them.
// ---------------------------------------------------------------------------

class DeviceManager
{
public:
    DeviceManager(std::shared_ptr<aspl::Context> context, std::shared_ptr<aspl::Plugin> plugin)
        : context_(std::move(context))
        , plugin_(std::move(plugin))
    {
    }

    void Apply(std::vector<DeviceConfig> wanted)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        Sanitize(wanted);

        // Remove devices that are gone or whose shape changed.
        for (auto it = entries_.begin(); it != entries_.end();) {
            const auto match = std::find_if(wanted.begin(), wanted.end(), [&](const DeviceConfig& c) {
                return c.uid == it->config.uid;
            });
            const bool keep = match != wanted.end() && match->channels == it->config.channels &&
                match->name == it->config.name;
            if (keep) {
                ++it;
            } else {
                plugin_->RemoveDevice(it->device);
                it = entries_.erase(it);
            }
        }

        // Add new devices, update latency of existing ones.
        for (const auto& cfg : wanted) {
            auto existing = std::find_if(entries_.begin(), entries_.end(), [&](const Entry& e) {
                return e.config.uid == cfg.uid;
            });
            if (existing == entries_.end()) {
                entries_.push_back(Create(cfg));
            } else if (existing->config.latencyFrames != cfg.latencyFrames) {
                existing->device->SetOutputLatency(cfg.latencyFrames);
                existing->config.latencyFrames = cfg.latencyFrames;
            }
        }
    }

    CFPropertyListRef Snapshot() const
    {
        std::lock_guard<std::mutex> lock(mutex_);
        std::vector<DeviceConfig> list;
        for (const auto& e : entries_) {
            list.push_back(e.config);
        }
        return BuildConfigPlist(list);
    }

private:
    struct Entry
    {
        DeviceConfig config;
        std::shared_ptr<LoopbackDevice> device;
    };

    // Valid, unique, bounded, and always containing the main device (first).
    static void Sanitize(std::vector<DeviceConfig>& list)
    {
        std::vector<DeviceConfig> clean;

        DeviceConfig main;
        main.uid = kMainUID;
        main.name = kMainName;
        for (const auto& c : list) {
            if (c.uid == kMainUID) {
                main.latencyFrames = c.latencyFrames;
            }
        }
        clean.push_back(main);

        for (auto c : list) {
            if (c.uid == kMainUID || c.uid.empty() || clean.size() >= kMaxDevices) {
                continue;
            }
            const bool dup = std::any_of(clean.begin(), clean.end(),
                [&](const DeviceConfig& o) { return o.uid == c.uid; });
            if (dup) {
                continue;
            }
            if (c.name.empty()) {
                c.name = "AudioHub Device";
            }
            c.channels = std::min(std::max<UInt32>(c.channels, 2), kMaxChannels);
            c.channels += c.channels % 2; // even
            clean.push_back(std::move(c));
        }
        list = std::move(clean);
    }

    Entry Create(const DeviceConfig& cfg)
    {
        const bool isMain = cfg.uid == kMainUID;

        aspl::DeviceParameters params;
        params.Name = cfg.name;
        params.Manufacturer = "AudioHub";
        params.DeviceUID = cfg.uid;
        params.ModelUID = "local.audiohub.virtual";
        params.ConfigurationApplicationBundleID = kAppBundleID;
        params.SampleRate = static_cast<UInt32>(kDefaultRate);
        params.ChannelCount = cfg.channels;
        params.CanBeDefault = true;
        params.CanBeDefaultForSystemSounds = isMain;
        params.EnableMixing = true;
        params.Latency = 0;
        params.SafetyOffset = 0;

        auto device = std::make_shared<LoopbackDevice>(context_, params, cfg.channels);
        device->BuildStreams(cfg.latencyFrames);

        auto handler = std::make_shared<LoopbackHandler>(cfg.channels);
        device->SetControlHandler(handler);
        device->SetIOHandler(handler);

        plugin_->AddDevice(device);
        return Entry{cfg, device};
    }

    std::shared_ptr<aspl::Context> context_;
    std::shared_ptr<aspl::Plugin> plugin_;
    mutable std::mutex mutex_;
    std::vector<Entry> entries_;
};

// ---------------------------------------------------------------------------
// Driver assembly
// ---------------------------------------------------------------------------

struct DriverState
{
    std::shared_ptr<aspl::Driver> driver;
    std::shared_ptr<DeviceManager> manager;
};

DriverState CreateDriver()
{
    auto context = std::make_shared<aspl::Context>();
    auto plugin = std::make_shared<aspl::Plugin>(context);
    auto manager = std::make_shared<DeviceManager>(context, plugin);

    // Initial devices: the config file if we can read it, otherwise just the main device.
    manager->Apply(ReadConfigFile());

    // Live changes from the app.
    std::weak_ptr<DeviceManager> weak = manager;
    plugin->RegisterCustomProperty(kConfigSelector,
        std::function<CFPropertyListRef()>([weak]() -> CFPropertyListRef {
            if (auto m = weak.lock()) {
                return m->Snapshot();
            }
            return BuildConfigPlist({});
        }),
        std::function<void(CFPropertyListRef)>([weak](CFPropertyListRef value) {
            if (auto m = weak.lock()) {
                m->Apply(ParseConfig(value));
            }
        }));

    DriverState state;
    state.driver = std::make_shared<aspl::Driver>(context, plugin);
    state.manager = manager;
    return state;
}

} // namespace

extern "C" __attribute__((visibility("default"))) void* AudioHubDriverEntryPoint(
    CFAllocatorRef allocator, CFUUIDRef typeUUID)
{
    // 443ABAB8-E7B3-491A-B985-BEB9187030DB
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }

    // Keep the driver (and with it the whole object tree) alive for the life of coreaudiod.
    static DriverState state = CreateDriver();
    return state.driver->GetReference();
}

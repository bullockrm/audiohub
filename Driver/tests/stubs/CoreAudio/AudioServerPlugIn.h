#pragma once
#include <cstdint>
#include <cstddef>
#include <CoreFoundation/CoreFoundation.h>
typedef int32_t OSStatus; typedef uint32_t UInt32; typedef int32_t SInt32; typedef uint64_t UInt64; typedef int64_t SInt64; typedef uint8_t UInt8; typedef int16_t SInt16;
typedef double Float64; typedef float Float32; typedef UInt32 AudioObjectID; typedef UInt32 AudioClassID; typedef UInt32 AudioObjectPropertySelector; typedef UInt32 AudioObjectPropertyScope; typedef UInt32 AudioObjectPropertyElement;
typedef UInt32 AudioDeviceClockAlgorithmSelector; typedef UInt32 AudioStreamTerminalType;
struct AudioStreamBasicDescription { Float64 mSampleRate; UInt32 mFormatID, mFormatFlags, mBytesPerPacket, mFramesPerPacket, mBytesPerFrame, mChannelsPerFrame, mBitsPerChannel, mReserved; };
struct AudioValueRange { Float64 mMinimum, mMaximum; };
struct AudioStreamRangedDescription { AudioStreamBasicDescription mFormat; AudioValueRange mSampleRateRange; };
struct AudioChannelDescription { UInt32 a,b; float c[3]; };
struct AudioObjectPropertyAddress { AudioObjectPropertySelector mSelector; AudioObjectPropertyScope mScope; AudioObjectPropertyElement mElement; };
struct AudioServerPlugInIOCycleInfo { Float64 a; };
struct AudioServerPlugInClientInfo { UInt32 mClientID; int32_t mProcessID; Boolean mIsNativeEndian; UInt32 mBundleID; };
typedef int32_t HRESULT; typedef uint32_t ULONG; typedef void* LPVOID; typedef int REFIID; struct AudioServerPlugInDriverInterface { void* _reserved; };
typedef AudioServerPlugInDriverInterface** AudioServerPlugInDriverRef; typedef AudioServerPlugInDriverInterface* const* AudioServerPlugInDriverRefConst;
struct AudioServerPlugInHostInterface;
typedef const AudioServerPlugInHostInterface* AudioServerPlugInHostRef;
enum { kAudioFormatLinearPCM=1, kAudioFormatFlagIsFloat=1, kAudioFormatFlagsNativeEndian=0, kAudioFormatFlagIsPacked=8, kAudioFormatFlagIsSignedInteger=4, kAudioFormatFlagIsNonInterleaved=32 };
extern CFUUIDRef kAudioServerPlugInTypeUUID;
enum : UInt32 { kAudioObjectUnknown=0, kAudioObjectPlugInObject=1, kAudioHardwareNoError=0, kAudioHardwareUnspecifiedError=1, kAudioHardwareUnsupportedOperationError=2, kAudioDeviceUnsupportedFormatError=3,
 kAudioObjectPropertyElementMaster=0, kAudioObjectPropertyElementMain=0, kAudioObjectPropertyScopeGlobal=1, kAudioObjectPropertyScopeInput=2, kAudioObjectPropertyScopeOutput=3, kAudioObjectPropertyScopePlayThrough=4,
 kAudioDeviceClockAlgorithmSimpleIIR=1, kAudioStreamTerminalTypeMicrophone=1, kAudioStreamTerminalTypeSpeaker=2 };
struct AudioServerPlugInCustomPropertyInfo { AudioObjectPropertySelector mSelector; UInt32 mPropertyDataType, mQualifierDataType; };


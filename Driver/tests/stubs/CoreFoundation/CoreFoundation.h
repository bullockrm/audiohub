#pragma once
#include <cstdint>
#include <cstddef>
struct __CFString; typedef const __CFString* CFStringRef; typedef const void* CFAllocatorRef; typedef const void* CFUUIDRef;  typedef const void* CFTypeRef;
typedef const void* CFPropertyListRef; typedef const void* CFURLRef; typedef const void* CFDictionaryRef; typedef const void* CFDataRef; typedef const void* CFArrayRef;
typedef bool Boolean;
Boolean CFEqual(CFTypeRef, CFTypeRef);

// ---- extra stand-ins used by Driver.cpp's configuration parsing (declarations only) ----
typedef long CFIndex;
typedef unsigned long CFTypeID;
typedef unsigned int CFStringEncoding;
typedef int CFNumberType;
typedef unsigned long CFOptionFlags;
struct __CFNumber; typedef const __CFNumber* CFNumberRef;
typedef void* CFMutableArrayRef;
typedef void* CFMutableDictionaryRef;
typedef const void* CFArrayCallBacksPtr;
struct CFArrayCallBacks_ {}; struct CFDictionaryKeyCallBacks_ {}; struct CFDictionaryValueCallBacks_ {};
extern const CFArrayCallBacks_ kCFTypeArrayCallBacks;
extern const CFDictionaryKeyCallBacks_ kCFTypeDictionaryKeyCallBacks;
extern const CFDictionaryValueCallBacks_ kCFTypeDictionaryValueCallBacks;
constexpr CFStringEncoding kCFStringEncodingUTF8 = 0x08000100;
constexpr CFNumberType kCFNumberSInt64Type = 4;
constexpr CFOptionFlags kCFPropertyListImmutable = 0;

CFTypeID CFGetTypeID(CFTypeRef);
CFTypeID CFStringGetTypeID(); CFTypeID CFNumberGetTypeID(); CFTypeID CFArrayGetTypeID(); CFTypeID CFDictionaryGetTypeID();
CFIndex CFStringGetLength(CFStringRef);
CFIndex CFStringGetMaximumSizeForEncoding(CFIndex, CFStringEncoding);
Boolean CFStringGetCString(CFStringRef, char*, CFIndex, CFStringEncoding);
CFStringRef CFStringCreateWithCString(CFAllocatorRef, const char*, CFStringEncoding);
Boolean CFNumberGetValue(CFNumberRef, CFNumberType, void*);
CFNumberRef CFNumberCreate(CFAllocatorRef, CFNumberType, const void*);
CFIndex CFArrayGetCount(CFArrayRef);
const void* CFArrayGetValueAtIndex(CFArrayRef, CFIndex);
CFMutableArrayRef CFArrayCreateMutable(CFAllocatorRef, CFIndex, const CFArrayCallBacks_*);
void CFArrayAppendValue(CFMutableArrayRef, const void*);
const void* CFDictionaryGetValue(CFDictionaryRef, const void*);
CFMutableDictionaryRef CFDictionaryCreateMutable(CFAllocatorRef, CFIndex, const CFDictionaryKeyCallBacks_*, const CFDictionaryValueCallBacks_*);
void CFDictionarySetValue(CFMutableDictionaryRef, const void*, const void*);
CFDataRef CFDataCreate(CFAllocatorRef, const uint8_t*, CFIndex);
CFPropertyListRef CFPropertyListCreateWithData(CFAllocatorRef, CFDataRef, CFOptionFlags, void*, void*);
void CFRelease(CFTypeRef);

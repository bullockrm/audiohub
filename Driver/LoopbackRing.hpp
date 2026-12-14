// Timestamp-indexed ring buffer used by the loopback devices.
//
// Header-only and free of any CoreAudio / libASPL dependency so it can be unit-tested
// anywhere (Driver/tests/test_ring.cpp).
//
// Frames are addressed by their HAL sample time modulo the ring length. Because the
// input and output sides of one device share a clock, the reader finds exactly what
// the writer stored for the same sample time, with no cursor or drift logic. The ring
// remembers where the writer last ended so it can:
//   - zero-fill the span the writer skipped (an idle writer never replays old audio),
//   - hand out silence for frames that were never written or have been overwritten.
//
// Write() and Read() are realtime-safe (no locks, no allocation). Reset() is not.
// One writer and any number of readers; nothing is consumed by reading.
#pragma once

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <vector>

class LoopbackRing
{
public:
    // Must exceed the gap between the HAL's output time (ahead) and input time (behind)
    // plus a few I/O buffers. 64k frames is ~1.4 s at 48 kHz.
    static constexpr int64_t kFrames = 65536;

    explicit LoopbackRing(uint32_t channels)
        : channels_(channels)
        , data_(static_cast<size_t>(kFrames) * channels, 0.0f)
    {
    }

    uint32_t channels() const { return channels_; }

    // Control thread, before I/O starts.
    void Reset()
    {
        std::fill(data_.begin(), data_.end(), 0.0f);
        lastEnd_.store(0, std::memory_order_relaxed);
        hasWritten_.store(false, std::memory_order_release);
    }

    // Store `frames` interleaved frames at sample time `start`.
    void Write(int64_t start, const float* src, int64_t frames)
    {
        if (frames <= 0) {
            return;
        }
        const int64_t end = start + frames;
        const bool had = hasWritten_.load(std::memory_order_acquire);
        int64_t prevEnd = had ? lastEnd_.load(std::memory_order_relaxed) : end;

        if (had) {
            if (start + kFrames < prevEnd) {
                // Timeline jumped backwards by more than a ring: start over.
                std::fill(data_.begin(), data_.end(), 0.0f);
                prevEnd = start;
            } else if (start > prevEnd) {
                // The writer was idle: the skipped span is silence.
                ZeroRange(std::max(prevEnd, start - kFrames), start);
            }
        }

        ForEachRun(start, frames, [&](size_t ringFrame, int64_t offset, int64_t run) {
            std::memcpy(&data_[ringFrame * channels_],
                src + offset * channels_,
                static_cast<size_t>(run) * channels_ * sizeof(float));
        });

        lastEnd_.store(std::max(prevEnd, end), std::memory_order_relaxed);
        hasWritten_.store(true, std::memory_order_release);
    }

    // Fill `dst` with `frames` frames starting at sample time `start`. Frames that were
    // never written, or were overwritten by newer data, read as silence.
    void Read(int64_t start, float* dst, int64_t frames) const
    {
        if (frames <= 0) {
            return;
        }
        std::memset(dst, 0, static_cast<size_t>(frames) * channels_ * sizeof(float));
        if (!hasWritten_.load(std::memory_order_acquire)) {
            return;
        }

        const int64_t lastEnd = lastEnd_.load(std::memory_order_relaxed);
        const int64_t validStart = std::max(start, lastEnd - kFrames);
        const int64_t validEnd = std::min(start + frames, lastEnd);
        if (validEnd <= validStart) {
            return;
        }

        ForEachRun(validStart, validEnd - validStart, [&](size_t ringFrame, int64_t offset, int64_t run) {
            std::memcpy(dst + (validStart - start + offset) * channels_,
                &data_[ringFrame * channels_],
                static_cast<size_t>(run) * channels_ * sizeof(float));
        });
    }

private:
    // Calls fn(ringFrameIndex, offsetInRange, runLength) for each contiguous piece of
    // the half-open frame range [start, start + count) of the circular buffer.
    template <class Fn>
    static void ForEachRun(int64_t start, int64_t count, Fn&& fn)
    {
        int64_t done = 0;
        while (done < count) {
            const int64_t pos = ((start + done) % kFrames + kFrames) % kFrames;
            const int64_t run = std::min(count - done, kFrames - pos);
            fn(static_cast<size_t>(pos), done, run);
            done += run;
        }
    }

    void ZeroRange(int64_t from, int64_t to)
    {
        if (to <= from) {
            return;
        }
        ForEachRun(from, to - from, [&](size_t ringFrame, int64_t, int64_t run) {
            std::memset(&data_[ringFrame * channels_], 0, static_cast<size_t>(run) * channels_ * sizeof(float));
        });
    }

    const uint32_t channels_;
    std::vector<float> data_;
    std::atomic<int64_t> lastEnd_{0};
    std::atomic<bool> hasWritten_{false};
};

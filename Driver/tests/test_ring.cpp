// Unit tests for LoopbackRing (Driver/LoopbackRing.hpp). Pure C++17; no CoreAudio needed.
#include "../LoopbackRing.hpp"

#include <cstdio>
#include <vector>

static int g_checks = 0, g_failures = 0;
#define CHECK(cond, ...)                                                      \
    do {                                                                      \
        g_checks++;                                                           \
        if (!(cond)) {                                                        \
            g_failures++;                                                     \
            std::printf("  FAIL line %d: %s -- ", __LINE__, #cond);           \
            std::printf(__VA_ARGS__);                                         \
            std::printf("\n");                                                \
        }                                                                     \
    } while (0)

using Frames = std::vector<float>;
constexpr int64_t kRing = LoopbackRing::kFrames;

// A unique value for every (frame, channel) so any misplaced sample is detected.
static float Value(int64_t frame, uint32_t ch) { return static_cast<float>((frame % 9973) + 1) + 0.001f * ch; }

static Frames MakeBlock(int64_t startFrame, int64_t frames, uint32_t channels)
{
    Frames b(static_cast<size_t>(frames * channels));
    for (int64_t i = 0; i < frames; i++)
        for (uint32_t c = 0; c < channels; c++)
            b[static_cast<size_t>(i * channels + c)] = Value(startFrame + i, c);
    return b;
}

static void Write(LoopbackRing& r, int64_t ts, int64_t frames)
{
    const auto b = MakeBlock(ts, frames, r.channels());
    r.Write(ts, b.data(), frames);
}

static Frames Read(const LoopbackRing& r, int64_t ts, int64_t frames)
{
    Frames out(static_cast<size_t>(frames * r.channels()), -7.0f); // poison: Read must overwrite everything
    r.Read(ts, out.data(), frames);
    return out;
}

static bool AllZero(const Frames& f, size_t from, size_t to)
{
    for (size_t i = from; i < to; i++)
        if (f[i] != 0.0f) return false;
    return true;
}

static void TestBasic(uint32_t ch)
{
    std::printf("basic round trip, %u ch\n", ch);
    LoopbackRing r(ch);
    r.Reset();

    auto silent = Read(r, 0, 256);
    CHECK(AllZero(silent, 0, silent.size()), "fresh ring reads silence");

    const int64_t T = 1000, N = 512;
    Write(r, T, N);

    auto got = Read(r, T, N);
    CHECK(got == MakeBlock(T, N, ch), "exact round trip");

    auto early = Read(r, T - 100, 200);
    CHECK(AllZero(early, 0, 100 * ch), "frames before the first write are silent");
    auto expect = MakeBlock(T, 100, ch);
    CHECK(std::equal(expect.begin(), expect.end(), early.begin() + 100 * ch), "overlap is correct");

    auto late = Read(r, T + N - 50, 100);
    CHECK(AllZero(late, 50 * ch, late.size()), "frames not yet written are silent");
    expect = MakeBlock(T + N - 50, 50, ch);
    CHECK(std::equal(expect.begin(), expect.end(), late.begin()), "tail of the data");

    CHECK(Read(r, T, N) == got, "a second reader sees the same data (nothing consumed)");
}

static void TestWrap()
{
    std::printf("wrap-around\n");
    const uint32_t ch = 2;
    LoopbackRing r(ch);
    r.Reset();

    const int64_t T = kRing - 100, N = 300; // crosses the end of the ring
    Write(r, T, N);
    CHECK(Read(r, T, N) == MakeBlock(T, N, ch), "block spanning the ring boundary");

    // keep streaming for several ring lengths with the writer 2048 frames ahead of the reader
    int64_t t = T + N;
    bool ok = true;
    for (int i = 0; i < 2000 && ok; i++) {
        const int64_t n = 480;
        Write(r, t + 2048, n);
        auto got = Read(r, t, n);
        if (t >= T + N + 2048) ok = (got == MakeBlock(t, n, ch));
        t += n;
    }
    CHECK(ok, "continuous streaming across many ring lengths");
}

static void TestGapsAndStaleData()
{
    std::printf("gaps and stale data\n");
    const uint32_t ch = 2;
    LoopbackRing r(ch);
    r.Reset();

    Write(r, 0, 512);
    Write(r, 5000, 512); // writer idle for a while
    auto gap = Read(r, 600, 1000);
    CHECK(AllZero(gap, 0, gap.size()), "the skipped span reads as silence");
    CHECK(Read(r, 5000, 512) == MakeBlock(5000, 512, ch), "data after the gap is intact");

    Write(r, 5000 + 3 * kRing, 256); // jump forward by more than a ring
    auto old = Read(r, 5000, 512);
    CHECK(AllZero(old, 0, old.size()), "data older than the ring is never replayed");
    CHECK(Read(r, 5000 + 3 * kRing, 256) == MakeBlock(5000 + 3 * kRing, 256, ch), "newest data readable");

    Write(r, 0, 256); // timeline restarts at 0
    CHECK(Read(r, 0, 256) == MakeBlock(0, 256, ch), "timeline restart is handled");
    auto leftover = Read(r, 5000 + 3 * kRing, 256);
    CHECK(AllZero(leftover, 0, leftover.size()), "nothing survives a timeline restart");
}

static void TestResetClears()
{
    std::printf("Reset clears the ring\n");
    LoopbackRing r(2);
    r.Reset();
    Write(r, 100, 512);
    r.Reset();
    auto got = Read(r, 100, 512);
    CHECK(AllZero(got, 0, got.size()), "no audio survives a restart");
}

static void TestOddSizes()
{
    std::printf("odd sizes\n");
    LoopbackRing r(2);
    r.Reset();
    Write(r, 10, 0);                       // zero-length write is a no-op
    auto got = Read(r, 10, 0);             // zero-length read is a no-op
    CHECK(got.empty(), "zero-length read");
    Write(r, 10, 1);
    CHECK(Read(r, 10, 1) == MakeBlock(10, 1, 2), "single frame");
    Write(r, 11, 4000);                    // large block
    CHECK(Read(r, 11, 4000) == MakeBlock(11, 4000, 2), "large block");
}

int main()
{
    TestBasic(2);
    TestBasic(16);
    TestWrap();
    TestGapsAndStaleData();
    TestResetClears();
    TestOddSizes();
    std::printf("\n%d checks, %d failures\n", g_checks, g_failures);
    return g_failures ? 1 : 0;
}

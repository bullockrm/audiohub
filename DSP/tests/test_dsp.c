/*
 * Unit tests for the AudioHub DSP core. Portable C; run with scripts/test_dsp.sh
 * (also works under -fsanitize=address,undefined and -fsanitize=thread).
 */
#include "../include/AHDSP.h"

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_failures = 0;
static int g_checks = 0;

#define CHECK(cond, ...)                                                          \
    do {                                                                          \
        g_checks++;                                                               \
        if (!(cond)) {                                                            \
            g_failures++;                                                         \
            printf("  FAIL %s:%d: %s -- ", __FILE__, __LINE__, #cond);            \
            printf(__VA_ARGS__);                                                  \
            printf("\n");                                                         \
        }                                                                         \
    } while (0)

#define SR 48000.0
#define TWO_PI 6.283185307179586

static void flat(AHOutput *o)
{
    AHEqParams eq;
    ah_eq_defaults(&eq);
    ah_out_set_eq(o, &eq);
    ah_out_set_master(o, 0, false, 0, false, 0);
}

/* Interleaved stereo sine (same on L and R) through feed 0; returns steady-state RMS gain in dB of L. */
static double measure_db(AHOutput *o, double freq, float amp, uint32_t total, uint32_t block)
{
    float *in = (float *)malloc(sizeof(float) * 2 * block);
    float *out = (float *)malloc(sizeof(float) * 2 * block);
    double phase = 0.0, inc = TWO_PI * freq / SR;
    double sumIn = 0, sumOut = 0;
    uint32_t counted = 0;

    for (uint32_t done = 0; done < total; done += block) {
        for (uint32_t i = 0; i < block; i++) {
            const float s = amp * (float)sin(phase);
            phase += inc;
            in[2 * i] = in[2 * i + 1] = s;
        }
        AHSource src = {{in, in + 1}, 2, block};
        AHSink sink = {{out, out + 1}, 2};
        ah_out_process(o, &src, 1, &sink, block);
        if (done >= total / 2) {
            for (uint32_t i = 0; i < block; i++) {
                sumIn += (double)in[2 * i] * in[2 * i];
                sumOut += (double)out[2 * i] * out[2 * i];
                counted++;
            }
        }
    }
    free(in);
    free(out);
    if (counted == 0 || sumIn == 0) return -999;
    return 10.0 * log10((sumOut + 1e-30) / sumIn);
}

static AHOutput *make(void)
{
    AHOutput *o = ah_out_create(SR, 2);
    flat(o);
    return o;
}

static AHBand band(int type, float f, float g, float q)
{
    AHBand b = {true, type, f, g, q};
    return b;
}

/* ------------------------------------------------------------------------ */

static void test_band_shapes(void)
{
    printf("band shapes\n");
    AHEqParams eq;
    ah_eq_defaults(&eq);

    eq.bandCount = 1;
    eq.bands[0] = band(AH_BAND_PEAK, 1000, 6, 1.0f);
    CHECK(fabs(ah_eq_response_db(&eq, SR, 1000) - 6.0) < 0.05, "peak centre");
    CHECK(fabs(ah_eq_response_db(&eq, SR, 60)) < 0.3, "peak far below");
    CHECK(fabs(ah_eq_response_db(&eq, SR, 16000)) < 0.3, "peak far above");

    eq.bands[0] = band(AH_BAND_PEAK, 1000, -9, 4.0f);
    CHECK(fabs(ah_eq_response_db(&eq, SR, 1000) + 9.0) < 0.05, "cut centre");
    /* higher Q is narrower */
    AHEqParams wide = eq;
    wide.bands[0].q = 0.5f;
    CHECK(fabs(ah_eq_response_db(&wide, SR, 1500)) > fabs(ah_eq_response_db(&eq, SR, 1500)), "Q narrows");

    eq.bands[0] = band(AH_BAND_LOW_SHELF, 200, 6, 0.707f);
    CHECK(fabs(ah_eq_response_db(&eq, SR, 20) - 6.0) < 0.3, "low shelf plateau");
    CHECK(fabs(ah_eq_response_db(&eq, SR, 6000)) < 0.3, "low shelf above");
    CHECK(fabs(ah_eq_response_db(&eq, SR, 200) - 3.0) < 0.4, "low shelf midpoint");

    eq.bands[0] = band(AH_BAND_HIGH_SHELF, 4000, -8, 0.707f);
    CHECK(fabs(ah_eq_response_db(&eq, SR, 18000) + 8.0) < 0.6, "high shelf plateau");
    CHECK(fabs(ah_eq_response_db(&eq, SR, 100)) < 0.3, "high shelf below");

    eq.bands[0] = band(AH_BAND_NOTCH, 1000, 0, 8.0f);
    CHECK(ah_eq_response_db(&eq, SR, 1000) < -40.0, "notch depth");
    CHECK(fabs(ah_eq_response_db(&eq, SR, 100)) < 0.2, "notch far");

    /* a zero-gain peak band is inert */
    eq.bands[0] = band(AH_BAND_PEAK, 1000, 0, 1.0f);
    CHECK(ah_eq_response_db(&eq, SR, 1000) == 0.0, "zero gain is identity");

    /* disabled band and disabled EQ */
    eq.bands[0] = band(AH_BAND_PEAK, 1000, 12, 1.0f);
    eq.bands[0].enabled = false;
    CHECK(ah_eq_response_db(&eq, SR, 1000) == 0.0, "disabled band");
    eq.bands[0].enabled = true;
    eq.enabled = false;
    CHECK(ah_eq_response_db(&eq, SR, 1000) == 0.0, "disabled EQ");

    /* above-Nyquist frequency is clamped, not NaN */
    eq.enabled = true;
    eq.bands[0] = band(AH_BAND_PEAK, 30000, 6, 1.0f);
    CHECK(isfinite(ah_eq_response_db(&eq, SR, 10000)), "finite near Nyquist");
    eq.bands[0] = band(AH_BAND_PEAK, -5, 6, 1.0f);
    CHECK(isfinite(ah_eq_response_db(&eq, SR, 100)), "finite with negative freq");
    eq.bands[0] = band(AH_BAND_PEAK, 1000, 500, 0.0f);
    CHECK(isfinite(ah_eq_response_db(&eq, SR, 1000)) && ah_eq_response_db(&eq, SR, 1000) <= 18.1, "gain and Q clamped");
}

static void test_cut_filters(void)
{
    printf("high-pass / low-pass\n");
    const double expect[5] = {0, 12.3, 24.1, 36.1, 48.2}; /* dB at half / double the corner */
    for (uint32_t n = 1; n <= 4; n++) {
        AHEqParams eq;
        ah_eq_defaults(&eq);
        eq.hpf.enabled = true;
        eq.hpf.freqHz = 100;
        eq.hpf.sections = n;
        CHECK(fabs(ah_eq_response_db(&eq, SR, 100) + 3.01) < 0.2, "HPF corner n=%u: %f", n, ah_eq_response_db(&eq, SR, 100));
        CHECK(fabs(-ah_eq_response_db(&eq, SR, 50) - expect[n]) < 1.0, "HPF slope n=%u: %f", n, ah_eq_response_db(&eq, SR, 50));
        CHECK(fabs(ah_eq_response_db(&eq, SR, 2000)) < 0.1, "HPF passband n=%u", n);

        ah_eq_defaults(&eq);
        eq.lpf.enabled = true;
        eq.lpf.freqHz = 2000;
        eq.lpf.sections = n;
        CHECK(fabs(ah_eq_response_db(&eq, SR, 2000) + 3.01) < 0.3, "LPF corner n=%u: %f", n, ah_eq_response_db(&eq, SR, 2000));
        CHECK(fabs(-ah_eq_response_db(&eq, SR, 4000) - expect[n]) < 1.5, "LPF slope n=%u: %f", n, ah_eq_response_db(&eq, SR, 4000));
        CHECK(fabs(ah_eq_response_db(&eq, SR, 100)) < 0.1, "LPF passband n=%u", n);
    }
    AHEqParams eq;
    ah_eq_defaults(&eq);
    eq.hpf.enabled = true;
    eq.hpf.sections = 99; /* clamps */
    CHECK(isfinite(ah_eq_response_db(&eq, SR, 20)), "sections clamp");
    eq.hpf.sections = 0;
    CHECK(isfinite(ah_eq_response_db(&eq, SR, 20)), "sections floor");
}

static void test_processing_matches_response(void)
{
    printf("processing matches the response curve\n");
    AHEqParams eq;
    ah_eq_defaults(&eq);
    eq.bandCount = 3;
    eq.bands[0] = band(AH_BAND_PEAK, 1000, 6, 1.0f);
    eq.bands[1] = band(AH_BAND_LOW_SHELF, 120, -4, 0.707f);
    eq.bands[2] = band(AH_BAND_HIGH_SHELF, 9000, 5, 0.707f);
    eq.hpf = (AHCutFilter){true, 60, 2};
    eq.lpf = (AHCutFilter){true, 14000, 1};

    const double freqs[] = {40, 100, 1000, 3000, 10000, 15000};
    for (size_t i = 0; i < sizeof(freqs) / sizeof(freqs[0]); i++) {
        AHOutput *o = make();
        ah_out_set_eq(o, &eq);
        const double got = measure_db(o, freqs[i], 0.1f, 48000, 480);
        const double want = ah_eq_response_db(&eq, SR, freqs[i]);
        CHECK(fabs(got - want) < 0.15, "%.0f Hz: got %.3f want %.3f", freqs[i], got, want);
        ah_out_destroy(o);
    }

    /* preamp is applied outside the response curve */
    AHOutput *o = make();
    AHEqParams pre;
    ah_eq_defaults(&pre);
    pre.preampDB = -6.0206f;
    ah_out_set_eq(o, &pre);
    CHECK(fabs(measure_db(o, 1000, 0.1f, 9600, 480) + 6.0206) < 0.02, "preamp");
    ah_out_destroy(o);
}

static void test_transparency_and_feeds(void)
{
    printf("transparency, feeds, master\n");
    AHOutput *o = make();
    float in[2 * 256], out[2 * 256];
    for (int i = 0; i < 256; i++) {
        in[2 * i] = 0.5f * sinf(i * 0.1f);
        in[2 * i + 1] = -0.25f * sinf(i * 0.07f);
    }
    AHSource src = {{in, in + 1}, 2, 256};
    AHSink sink = {{out, out + 1}, 2};
    ah_out_process(o, &src, 1, &sink, 256);
    float worst = 0;
    for (int i = 0; i < 512; i++) worst = fmaxf(worst, fabsf(out[i] - in[i]));
    CHECK(worst < 1e-6f, "flat chain is transparent (%g)", worst);

    /* feed gain: -6.0206 dB halves */
    ah_out_set_feed(o, 0, -6.0206f, true);
    for (int k = 0; k < 4; k++) ah_out_process(o, &src, 1, &sink, 256); /* let the ramp finish */
    worst = 0;
    for (int i = 0; i < 512; i++) worst = fmaxf(worst, fabsf(out[i] - 0.5f * in[i]));
    CHECK(worst < 1e-4f, "feed gain (%g)", worst);

    /* feed off -> silence */
    ah_out_set_feed(o, 0, 0, false);
    for (int k = 0; k < 4; k++) ah_out_process(o, &src, 1, &sink, 256);
    worst = 0;
    for (int i = 0; i < 512; i++) worst = fmaxf(worst, fabsf(out[i]));
    CHECK(worst == 0.0f, "feed off is silent");
    ah_out_destroy(o);

    /* two feeds sum; planar and mono layouts */
    o = ah_out_create(SR, 3);
    flat(o);
    float a[64], b[64], c[64], d[64], ol[64], orr[64];
    for (int i = 0; i < 64; i++) {
        a[i] = 0.1f;
        b[i] = 0.2f;
        c[i] = 0.3f;
        d[i] = 0.0f;
    }
    AHSource feeds[3] = {{{a, b}, 1, 64},  /* planar L=a R=b */
                         {{c, c}, 1, 64},  /* mono */
                         {{d, NULL}, 1, 0}}; /* empty */
    AHSink sk = {{ol, orr}, 1};
    ah_out_process(o, feeds, 3, &sk, 64);
    CHECK(fabsf(ol[63] - 0.4f) < 1e-6f && fabsf(orr[63] - 0.5f) < 1e-6f, "sum L=%f R=%f", ol[63], orr[63]);

    /* mono sink averages */
    float mono[64];
    AHSink ms = {{mono, NULL}, 1};
    ah_out_process(o, feeds, 3, &ms, 64);
    CHECK(fabsf(mono[10] - 0.45f) < 1e-6f, "mono sink average");

    /* per-feed peaks follow each feed's gain and reset when read */
    ah_out_set_feed(o, 1, -6.0206f, true);
    for (int k = 0; k < 4; k++) ah_out_process(o, feeds, 3, &sk, 64); /* let the ramp finish */
    (void)ah_out_feed_peak(o, 0);
    (void)ah_out_feed_peak(o, 1);
    ah_out_process(o, feeds, 3, &sk, 64);
    CHECK(fabsf(ah_out_feed_peak(o, 0) - 0.2f) < 1e-5f, "feed 0 peak");
    CHECK(fabsf(ah_out_feed_peak(o, 1) - 0.15f) < 1e-4f, "feed 1 peak after gain");
    CHECK(ah_out_feed_peak(o, 2) == 0.0f, "empty feed peak");
    CHECK(ah_out_feed_peak(o, 0) == 0.0f, "feed peak resets");
    CHECK(ah_out_feed_peak(o, AH_MAX_FEEDS) == 0.0f, "bad feed");
    ah_out_set_feed(o, 1, 0, true);
    for (int k = 0; k < 4; k++) ah_out_process(o, feeds, 3, &sk, 64);

    /* a feed shorter than the block leaves the rest silent */
    AHSource shortFeed = {{c, c}, 1, 10};
    ah_out_process(o, &shortFeed, 1, &sk, 64);
    CHECK(fabsf(ol[5] - 0.3f) < 1e-6f && ol[20] == 0.0f, "short feed");
    ah_out_destroy(o);
}

static void test_master(void)
{
    printf("volume, mute, balance, limiter, meters\n");
    AHOutput *o = make();
    float in[2 * 480], out[2 * 480];
    for (int i = 0; i < 480; i++) in[2 * i] = in[2 * i + 1] = 0.4f;
    AHSource src = {{in, in + 1}, 2, 480};
    AHSink sink = {{out, out + 1}, 2};

    ah_out_set_master(o, -6.0206f, false, 0, false, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    CHECK(fabsf(out[2 * 479] - 0.2f) < 1e-4f, "volume");

    ah_out_set_master(o, 0, true, 0, false, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    CHECK(out[2 * 479] == 0.0f && out[2 * 479 + 1] == 0.0f, "mute");

    ah_out_set_master(o, -90, false, 0, false, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    CHECK(out[2 * 479] == 0.0f, "volume floor is silence");

    ah_out_set_master(o, 0, false, 1.0f, false, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    CHECK(out[2 * 479] == 0.0f && fabsf(out[2 * 479 + 1] - 0.4f) < 1e-5f, "balance right");
    ah_out_set_master(o, 0, false, -1.0f, false, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    CHECK(fabsf(out[2 * 479] - 0.4f) < 1e-5f && out[2 * 479 + 1] == 0.0f, "balance left");

    /* volume change is ramped (no single-sample jump) */
    ah_out_set_master(o, 0, false, 0, false, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    ah_out_set_master(o, -40, false, 0, false, 0);
    ah_out_process(o, &src, 1, &sink, 480);
    float maxStep = 0;
    for (int i = 1; i < 480; i++) maxStep = fmaxf(maxStep, fabsf(out[2 * i] - out[2 * (i - 1)]));
    CHECK(maxStep < 0.01f, "ramped volume (%g)", maxStep);

    /* limiter */
    for (int i = 0; i < 480; i++) in[2 * i] = in[2 * i + 1] = 2.0f * sinf(i * 0.2f);
    ah_out_set_master(o, 0, false, 0, true, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    float pk = 0;
    for (int i = 0; i < 960; i++) pk = fmaxf(pk, fabsf(out[i]));
    CHECK(pk <= 0.9801f && pk > 0.5f, "limited peak %g", pk);
    ah_out_set_master(o, 0, false, 0, false, 0);
    for (int k = 0; k < 3; k++) ah_out_process(o, &src, 1, &sink, 480);
    pk = 0;
    for (int i = 0; i < 960; i++) pk = fmaxf(pk, fabsf(out[i]));
    CHECK(pk > 1.9f, "limiter off passes (%g)", pk);

    /* meters */
    (void)ah_out_peak(o, 0);
    (void)ah_out_peak(o, 1);
    for (int i = 0; i < 480; i++) in[2 * i] = in[2 * i + 1] = 0.25f;
    ah_out_process(o, &src, 1, &sink, 480);
    CHECK(fabsf(ah_out_peak(o, 0) - 0.25f) < 1e-5f, "peak L");
    CHECK(ah_out_peak(o, 0) == 0.0f, "peak resets");
    CHECK(ah_out_peak(o, 7) == 0.0f, "bad channel");
    ah_out_destroy(o);
}

static void test_delay(void)
{
    printf("delay\n");
    AHOutput *o = make();
    ah_out_set_master(o, 0, false, 0, false, 10.0f); /* 480 frames */
    enum { N = 2000 };
    static float in[2 * N], out[2 * N];
    in[2 * 100] = in[2 * 100 + 1] = 1.0f;
    AHSource src = {{in, in + 1}, 2, N};
    AHSink sink = {{out, out + 1}, 2};
    ah_out_process(o, &src, 1, &sink, N);
    int at = -1;
    for (int i = 0; i < N; i++)
        if (out[2 * i] > 0.5f) at = i;
    CHECK(at == 100 + 480, "impulse delayed by 480 frames (got %d)", at);

    /* delay survives block boundaries */
    ah_out_destroy(o);
    o = make();
    ah_out_set_master(o, 0, false, 0, false, 5.0f); /* 240 frames */
    memset(in, 0, sizeof(in));
    in[2 * 10] = 1.0f;
    at = -1;
    for (int blk = 0; blk < 4; blk++) {
        AHSource s2 = {{in + 2 * 0, in + 1}, 2, 100};
        float tmp[2 * 100];
        AHSink k2 = {{tmp, tmp + 1}, 2};
        ah_out_process(o, &s2, 1, &k2, 100);
        for (int i = 0; i < 100; i++)
            if (tmp[2 * i] > 0.5f) at = blk * 100 + i;
        memset(in, 0, sizeof(in)); /* impulse only in the first block */
    }
    CHECK(at == 10 + 240, "delay across blocks (got %d)", at);

    /* max delay clamps instead of overflowing */
    ah_out_set_master(o, 0, false, 0, false, 99999.0f);
    ah_out_process(o, &src, 1, &sink, N);
    CHECK(isfinite(out[0]), "huge delay is safe");
    ah_out_destroy(o);
}

static void test_glide_and_stress(void)
{
    printf("glide and stress\n");
    AHOutput *o = make();
    enum { B = 256 };
    float in[2 * B], out[2 * B];
    AHSource src = {{in, in + 1}, 2, B};
    AHSink sink = {{out, out + 1}, 2};
    double phase = 0;
    float prev = 0, maxStep = 0;
    AHEqParams eq;
    ah_eq_defaults(&eq);

    for (int blk = 0; blk < 300; blk++) {
        if (blk == 50) {
            eq.bandCount = 1;
            eq.bands[0] = band(AH_BAND_PEAK, 1000, 12, 1.0f);
            ah_out_set_eq(o, &eq);
        }
        if (blk == 150) {
            eq.bands[0].freqHz = 3000;
            eq.bands[0].gainDB = -12;
            ah_out_set_eq(o, &eq);
        }
        for (int i = 0; i < B; i++) {
            in[2 * i] = in[2 * i + 1] = 0.1f * (float)sin(phase);
            phase += TWO_PI * 440.0 / SR;
        }
        ah_out_process(o, &src, 1, &sink, B);
        for (int i = 0; i < B; i++) {
            CHECK(isfinite(out[2 * i]), "finite");
            if (blk > 5) maxStep = fmaxf(maxStep, fabsf(out[2 * i] - prev));
            prev = out[2 * i];
        }
    }
    CHECK(maxStep < 0.1f, "no clicks when parameters change (%g)", maxStep);

    /* hammer with random parameters, limiter on: always finite and under the ceiling */
    srand(7);
    AHOutput *s = ah_out_create(44100, 2);
    ah_out_set_master(s, 0, false, 0, true, 0);
    float peak = 0;
    for (int blk = 0; blk < 1500; blk++) {
        ah_eq_defaults(&eq);
        eq.bandCount = (uint32_t)(rand() % 20); /* intentionally can exceed the max */
        for (uint32_t i = 0; i < AH_EQ_MAX_BANDS; i++) {
            eq.bands[i] = band(rand() % 4, 10.0f + (float)(rand() % 22000), (float)(rand() % 60) - 30.0f,
                               (float)(rand() % 200) / 10.0f);
            eq.bands[i].enabled = (rand() % 5) != 0;
        }
        eq.hpf = (AHCutFilter){(rand() % 3) == 0, 20.0f + (float)(rand() % 500), (uint32_t)(rand() % 6)};
        eq.lpf = (AHCutFilter){(rand() % 3) == 0, 1000.0f + (float)(rand() % 20000), (uint32_t)(rand() % 6)};
        eq.preampDB = (float)(rand() % 60) - 30.0f;
        ah_out_set_eq(s, &eq);
        for (int i = 0; i < B; i++) in[2 * i] = in[2 * i + 1] = (float)((rand() % 2000) - 1000) / 1500.0f;
        ah_out_process(s, &src, 1, &sink, B);
        for (int i = 0; i < 2 * B; i++) {
            CHECK(isfinite(out[i]), "finite under random params");
            peak = fmaxf(peak, fabsf(out[i]));
        }
    }
    CHECK(peak <= 0.9801f, "limited under stress (%g)", peak);
    ah_out_destroy(s);
    ah_out_destroy(o);
}

static void test_chunking(void)
{
    printf("chunking\n");
    enum { N = 20000 };
    static float in[2 * N], a[2 * N], b[2 * N];
    for (int i = 0; i < N; i++) in[2 * i] = in[2 * i + 1] = 0.3f * sinf(i * 0.05f);
    AHEqParams eq;
    ah_eq_defaults(&eq);
    eq.bandCount = 1;
    eq.bands[0] = band(AH_BAND_PEAK, 800, 6, 1.2f);

    AHOutput *o1 = make();
    ah_out_set_eq(o1, &eq);
    AHSource src = {{in, in + 1}, 2, N};
    AHSink sink = {{a, a + 1}, 2};
    ah_out_process(o1, &src, 1, &sink, N); /* one huge call, internally chunked */

    AHOutput *o2 = make();
    ah_out_set_eq(o2, &eq);
    for (int off = 0; off < N; off += 500) {
        AHSource s = {{in + 2 * off, in + 2 * off + 1}, 2, 500};
        AHSink k = {{b + 2 * off, b + 2 * off + 1}, 2};
        ah_out_process(o2, &s, 1, &k, 500);
    }
    float worst = 0;
    for (int i = 0; i < 2 * N; i++) worst = fmaxf(worst, fabsf(a[i] - b[i]));
    CHECK(worst < 1e-5f, "same result however the stream is chopped (%g)", worst);
    ah_out_destroy(o1);
    ah_out_destroy(o2);
}

static void test_mixer(void)
{
    printf("mixer\n");
    AHMixer *m = ah_mix_create(SR, 3, 4);
    float a[64], b[64], c[64], out[4 * 64];
    for (int i = 0; i < 64; i++) {
        a[i] = 0.1f;
        b[i] = 0.2f;
        c[i] = 0.3f;
    }
    AHSource s[3] = {{{a, a}, 1, 64}, {{b, c}, 1, 64}, {{c, c}, 1, 64}};

    ah_mix_set_source(m, 0, 0, 0, false);
    ah_mix_set_source(m, 1, 1, 0, false);
    ah_mix_set_source(m, 2, 1, 0, true); /* muted */
    ah_mix_process(m, s, 3, out, 64);
    CHECK(fabsf(out[4 * 10 + 0] - 0.1f) < 1e-6f && fabsf(out[4 * 10 + 1] - 0.1f) < 1e-6f, "pair 0");
    CHECK(fabsf(out[4 * 10 + 2] - 0.2f) < 1e-6f && fabsf(out[4 * 10 + 3] - 0.3f) < 1e-6f, "pair 1, muted source ignored");

    /* two sources into one pair sum; gain applies */
    ah_mix_set_source(m, 2, 1, -6.0206f, false);
    ah_mix_process(m, s, 3, out, 64);
    ah_mix_process(m, s, 3, out, 64);
    CHECK(fabsf(out[4 * 63 + 2] - (0.2f + 0.15f)) < 1e-4f, "sum + gain (%f)", out[4 * 63 + 2]);

    /* out-of-range pair is ignored, output stays defined */
    ah_mix_set_source(m, 0, 5, 0, false);
    ah_mix_process(m, s, 3, out, 64);
    ah_mix_process(m, s, 3, out, 64);
    CHECK(out[4 * 10] == 0.0f, "pair out of range ignored");

    /* interleaved source and short source */
    float inter[2 * 64];
    for (int i = 0; i < 64; i++) {
        inter[2 * i] = 0.5f;
        inter[2 * i + 1] = -0.5f;
    }
    AHSource si[3] = {{{inter, inter + 1}, 2, 20}, {{NULL, NULL}, 1, 0}, {{NULL, NULL}, 1, 0}};
    ah_mix_set_source(m, 0, 0, 0, false);
    ah_mix_process(m, si, 3, out, 64);
    ah_mix_process(m, si, 3, out, 64);
    CHECK(fabsf(out[4 * 5] - 0.5f) < 1e-6f && fabsf(out[4 * 5 + 1] + 0.5f) < 1e-6f, "interleaved source");
    CHECK(out[4 * 30] == 0.0f, "short source leaves silence");

    /* meters */
    (void)ah_mix_source_peak(m, 0);
    ah_mix_process(m, si, 3, out, 64);
    CHECK(fabsf(ah_mix_source_peak(m, 0) - 0.5f) < 1e-6f, "source peak");
    CHECK(ah_mix_source_peak(m, 0) == 0.0f, "source peak resets");
    ah_mix_destroy(m);

    /* stereo device */
    m = ah_mix_create(SR, 1, 2);
    float o2[2 * 64];
    ah_mix_process(m, s, 1, o2, 64);
    CHECK(fabsf(o2[2 * 3] - 0.1f) < 1e-6f, "2ch device");
    ah_mix_destroy(m);
}

/* ---- concurrency ---------------------------------------------------------- */

static AHOutput *g_out;
static atomic_bool g_run;

static void *rt_thread(void *arg)
{
    (void)arg;
    enum { B = 128 };
    float in[2 * B], out[2 * B];
    for (int i = 0; i < B; i++) in[2 * i] = in[2 * i + 1] = 0.2f * sinf(i * 0.3f);
    AHSource src = {{in, in + 1}, 2, B};
    AHSink sink = {{out, out + 1}, 2};
    long bad = 0;
    while (atomic_load(&g_run)) {
        ah_out_process(g_out, &src, 1, &sink, B);
        for (int i = 0; i < 2 * B; i++)
            if (!isfinite(out[i])) bad++;
    }
    return (void *)bad;
}

static void test_concurrency(void)
{
    printf("concurrent updates\n");
    g_out = make();
    atomic_store(&g_run, true);
    pthread_t t;
    pthread_create(&t, NULL, rt_thread, NULL);
    AHEqParams eq;
    for (int i = 0; i < 4000; i++) {
        ah_eq_defaults(&eq);
        eq.bandCount = (uint32_t)(i % 8) + 1;
        for (uint32_t b = 0; b < eq.bandCount; b++) eq.bands[b] = band(b % 4, 100.0f + 90.0f * (float)b, (float)((i + (int)b) % 24) - 12.0f, 1.0f);
        ah_out_set_eq(g_out, &eq);
        ah_out_set_master(g_out, -(float)(i % 30), (i % 17) == 0, 0, true, (float)(i % 5));
        ah_out_set_feed(g_out, 0, (float)(i % 6) - 3.0f, (i % 11) != 0);
    }
    atomic_store(&g_run, false);
    void *bad = NULL;
    pthread_join(t, &bad);
    CHECK(bad == NULL, "no non-finite samples while parameters change (%ld)", (long)bad);
    ah_out_destroy(g_out);
}

int main(void)
{
    test_band_shapes();
    test_cut_filters();
    test_processing_matches_response();
    test_transparency_and_feeds();
    test_master();
    test_delay();
    test_glide_and_stress();
    test_chunking();
    test_mixer();
    test_concurrency();
    printf("\n%d checks, %d failures\n", g_checks, g_failures);
    return g_failures ? 1 : 0;
}

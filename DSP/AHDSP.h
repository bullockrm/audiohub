/*
 * AHDSP - real-time DSP for AudioHub. Pure C11; builds and unit-tests on any platform.
 *
 * Two realtime objects:
 *
 *   AHOutput  One output destination (a real or virtual device).
 *             feeds (stereo pairs read from virtual devices, or tapped apps)
 *               -> feed gain/mute -> sum -> preamp -> parametric EQ (HPF, LPF, up to
 *               16 bands) -> output volume / mute / balance -> limiter -> delay -> sink
 *
 *   AHMixer   Writes captured app audio into the channel pairs of a virtual device.
 *             sources (one per tapped app) -> gain/mute -> summed into channel pair N
 *
 * Threading (both objects):
 *   - create / destroy / ah_*_set_*: main thread only, one writer at a time.
 *   - ah_*_process / ah_*_process_abl: one realtime thread. No locks, no allocation.
 *   - peak getters: any thread (atomics).
 *   Parameters travel main -> realtime through a lock-free triple buffer, and EQ
 *   coefficients glide to new values, so edits never click.
 */
#ifndef AHDSP_H
#define AHDSP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __APPLE__
#include <CoreAudio/CoreAudioTypes.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define AH_EQ_MAX_BANDS 16
#define AH_CUT_MAX_SECTIONS 4 /* 4 sections = 48 dB/octave */
#define AH_MAX_FEEDS 32
#define AH_MAX_SOURCES 32
#define AH_MAX_DELAY_SEC 1.0
#define AH_MAX_FRAMES 8192 /* internal scratch size; longer blocks are chunked */

/* ---- parametric EQ description ------------------------------------------- */

typedef enum {
    AH_BAND_PEAK = 0,
    AH_BAND_LOW_SHELF = 1,
    AH_BAND_HIGH_SHELF = 2,
    AH_BAND_NOTCH = 3
} AHBandType;

typedef struct {
    bool enabled;
    int32_t type; /* AHBandType */
    float freqHz; /* 10 .. 0.45*sampleRate */
    float gainDB; /* -18 .. +18 (ignored for notch) */
    float q;      /* 0.1 .. 18 */
} AHBand;

typedef struct {
    bool enabled;
    float freqHz;
    uint32_t sections; /* 1..4  => 12, 24, 36, 48 dB/octave (Butterworth) */
} AHCutFilter;

typedef struct {
    bool enabled;      /* false bypasses HPF, LPF and all bands (preamp still applies) */
    float preampDB;    /* -24 .. +12 */
    uint32_t bandCount;
    AHBand bands[AH_EQ_MAX_BANDS];
    AHCutFilter hpf;
    AHCutFilter lpf;
} AHEqParams;

/* Flat EQ: enabled, no bands, HPF 80 Hz / LPF 18 kHz present but switched off. */
void ah_eq_defaults(AHEqParams *p);

/* Combined magnitude response (HPF, LPF, bands; not preamp) in dB at freqHz. */
double ah_eq_response_db(const AHEqParams *p, double sampleRate, double freqHz);

/* ---- biquad helpers (exposed for tests / UI) ------------------------------ */

typedef struct {
    double b0, b1, b2, a1, a2; /* normalised, a0 == 1 */
} AHBiquad;

void ah_band_biquad(AHBiquad *out, double sampleRate, const AHBand *band);
double ah_biquad_response_db(const AHBiquad *c, double sampleRate, double freqHz);

/* ---- audio buffers --------------------------------------------------------- */

/* A source: interleaved (ch[0]=base, ch[1]=base+1, stride=channels), planar
 * (separate ch[0]/ch[1], stride=1) or mono (ch[0]==ch[1], stride=1). */
typedef struct {
    const float *ch[2];
    uint32_t stride;
    uint32_t frames; /* frames actually available */
} AHSource;

/* A sink. ch[1] may be NULL for a mono destination (then L+R is averaged). */
typedef struct {
    float *ch[2];
    uint32_t stride;
} AHSink;

/* ======================================================================== */
/* AHOutput                                                                  */
/* ======================================================================== */

typedef struct AHOutput AHOutput;

AHOutput *ah_out_create(double sampleRate, uint32_t feedCount);
void ah_out_destroy(AHOutput *o); /* stop realtime processing first */

void ah_out_set_eq(AHOutput *o, const AHEqParams *eq);

void ah_out_set_master(AHOutput *o,
                       float volumeDB, /* <= -80 is silence */
                       bool mute,
                       float balance, /* -1 (left) .. +1 (right) */
                       bool limiter,
                       float delayMs); /* 0 .. 1000 */

/* Gain (dB) and on/off of one feed. A feed that is off contributes silence. */
void ah_out_set_feed(AHOutput *o, uint32_t feed, float gainDB, bool on);

void ah_out_process(AHOutput *o,
                    const AHSource *feeds,
                    uint32_t feedCount,
                    const AHSink *sink,
                    uint32_t frames);

/* Peak of output channel 0/1 since the last call (before the delay). Resets to 0. */
float ah_out_peak(AHOutput *o, uint32_t channel);
/* Peak of one feed after its gain, since the last call. Resets to 0. */
float ah_out_feed_peak(AHOutput *o, uint32_t feed);

#ifdef __APPLE__
/*
 * CoreAudio glue for an aggregate-device IOProc. Where each feed lives in the
 * aggregate's input buffer list, and where the stereo result goes in its output
 * buffer list, is set up front (before IO starts):
 *   feed f  = input buffer `inBuffer`, channels `channelOffset`, `channelOffset+1`
 *   sink    = output buffer `outBuffer`, channels `channelOffset`, `channelOffset+1`
 * Every output buffer is zeroed; only the sink pair is written.
 */
void ah_out_map_feed(AHOutput *o, uint32_t feed, uint32_t inBuffer, uint32_t channelOffset);
/* A feed whose left and right live in two mono input buffers (a planar process tap). Pass the
   same buffer twice for a mono feed. */
void ah_out_map_feed_planar(AHOutput *o, uint32_t feed, uint32_t leftBuffer, uint32_t rightBuffer);
void ah_out_map_sink(AHOutput *o, uint32_t outBuffer, uint32_t channelOffset);
void ah_out_process_abl(AHOutput *o, const AudioBufferList *in, AudioBufferList *out);
/* Same, but leaves the other output channels alone: for a second AHOutput writing a different pair
   of the same buffers after ah_out_process_abl() has run. */
void ah_out_process_abl_add(AHOutput *o, const AudioBufferList *in, AudioBufferList *out);
#endif

/* ======================================================================== */
/* AHMixer                                                                   */
/* ======================================================================== */

typedef struct AHMixer AHMixer;

/* outChannels: channel count of the virtual device being written (even, >= 2). */
AHMixer *ah_mix_create(double sampleRate, uint32_t sourceCount, uint32_t outChannels);
void ah_mix_destroy(AHMixer *m);

/* destPair 0 writes channels 0/1, 1 writes 2/3, ... */
void ah_mix_set_source(AHMixer *m, uint32_t source, uint32_t destPair, float gainDB, bool mute);

/* Mix into an interleaved buffer of outChannels channels (zeroed first). */
void ah_mix_process(AHMixer *m,
                    const AHSource *sources,
                    uint32_t sourceCount,
                    float *out,
                    uint32_t frames);

float ah_mix_source_peak(AHMixer *m, uint32_t source);

#ifdef __APPLE__
/* Number of AudioBuffers each tap occupies (1 interleaved, N planar). Call before IO. */
void ah_mix_set_tap_buffers(AHMixer *m, uint32_t source, uint32_t buffers);
/* Taps are the LAST input buffers; the first output buffer receives the mix. */
void ah_mix_process_abl(AHMixer *m, const AudioBufferList *in, AudioBufferList *out);
#endif

#ifdef __cplusplus
}
#endif

#endif /* AHDSP_H */

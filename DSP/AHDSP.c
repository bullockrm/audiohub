#include "AHDSP.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define AH_PI 3.14159265358979323846
#define AH_DIRTY 4u
#define AH_LIMIT_CEILING 0.98f
#define AH_LIMIT_RELEASE_SEC 0.12
#define AH_SUB 32          /* EQ coefficients glide once per sub-block of this many frames */
#define AH_GLIDE 0.12      /* fraction of the remaining distance covered per sub-block */

#define AH_HPF_BASE 0
#define AH_LPF_BASE AH_CUT_MAX_SECTIONS
#define AH_BAND_BASE (2 * AH_CUT_MAX_SECTIONS)
#define AH_SLOTS (AH_BAND_BASE + AH_EQ_MAX_BANDS)

static const AHBiquad kIdentity = {1.0, 0.0, 0.0, 0.0, 0.0};

static inline float clampf(float v, float lo, float hi)
{
    if (v != v) return lo; /* NaN */
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float db_to_lin(float db)
{
    return powf(10.0f, db / 20.0f);
}

static inline void atomic_peak_max(_Atomic float *slot, float v)
{
    if (v > atomic_load_explicit(slot, memory_order_relaxed)) {
        atomic_store_explicit(slot, v, memory_order_relaxed);
    }
}

/* ======================================================================== */
/* Filter design (RBJ cookbook)                                              */
/* ======================================================================== */

static void normalise(AHBiquad *c, double b0, double b1, double b2, double a0, double a1, double a2)
{
    c->b0 = b0 / a0;
    c->b1 = b1 / a0;
    c->b2 = b2 / a0;
    c->a1 = a1 / a0;
    c->a2 = a2 / a0;
}

static double clamp_freq(double f, double sr)
{
    const double hi = 0.45 * sr;
    if (!(f == f)) return 1000.0;
    return f < 10.0 ? 10.0 : (f > hi ? hi : f);
}

static void design_cut(AHBiquad *c, double sr, double freq, double q, bool high)
{
    const double w0 = 2.0 * AH_PI * clamp_freq(freq, sr) / sr;
    const double cw = cos(w0);
    const double alpha = sin(w0) / (2.0 * q);
    if (high) {
        normalise(c, (1.0 + cw) / 2.0, -(1.0 + cw), (1.0 + cw) / 2.0, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
    } else {
        normalise(c, (1.0 - cw) / 2.0, 1.0 - cw, (1.0 - cw) / 2.0, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
    }
}

void ah_band_biquad(AHBiquad *c, double sr, const AHBand *band)
{
    const double freq = clamp_freq(band->freqHz, sr);
    const double q = clampf(band->q, 0.1f, 18.0f);
    const double gain = clampf(band->gainDB, -18.0f, 18.0f);

    const double A = pow(10.0, gain / 40.0);
    const double w0 = 2.0 * AH_PI * freq / sr;
    const double cw = cos(w0);
    const double alpha = sin(w0) / (2.0 * q);
    const double tsa = 2.0 * sqrt(A) * alpha;

    switch (band->type) {
    case AH_BAND_LOW_SHELF:
        normalise(c,
                  A * ((A + 1) - (A - 1) * cw + tsa),
                  2 * A * ((A - 1) - (A + 1) * cw),
                  A * ((A + 1) - (A - 1) * cw - tsa),
                  (A + 1) + (A - 1) * cw + tsa,
                  -2 * ((A - 1) + (A + 1) * cw),
                  (A + 1) + (A - 1) * cw - tsa);
        break;
    case AH_BAND_HIGH_SHELF:
        normalise(c,
                  A * ((A + 1) + (A - 1) * cw + tsa),
                  -2 * A * ((A - 1) + (A + 1) * cw),
                  A * ((A + 1) + (A - 1) * cw - tsa),
                  (A + 1) - (A - 1) * cw + tsa,
                  2 * ((A - 1) - (A + 1) * cw),
                  (A + 1) - (A - 1) * cw - tsa);
        break;
    case AH_BAND_NOTCH:
        normalise(c, 1.0, -2.0 * cw, 1.0, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
        break;
    case AH_BAND_PEAK:
    default:
        normalise(c, 1.0 + alpha * A, -2.0 * cw, 1.0 - alpha * A, 1.0 + alpha / A, -2.0 * cw, 1.0 - alpha / A);
        break;
    }
}

double ah_biquad_response_db(const AHBiquad *c, double sr, double freq)
{
    const double w = 2.0 * AH_PI * freq / sr;
    const double cw = cos(w), sw = sin(w);
    const double c2 = cos(2.0 * w), s2 = sin(2.0 * w);

    const double nr = c->b0 + c->b1 * cw + c->b2 * c2;
    const double ni = -(c->b1 * sw + c->b2 * s2);
    const double dr = 1.0 + c->a1 * cw + c->a2 * c2;
    const double di = -(c->a1 * sw + c->a2 * s2);

    const double mag = sqrt((nr * nr + ni * ni) / (dr * dr + di * di));
    return 20.0 * log10(mag);
}

void ah_eq_defaults(AHEqParams *p)
{
    memset(p, 0, sizeof(*p));
    p->enabled = true;
    p->hpf.enabled = false;
    p->hpf.freqHz = 80.0f;
    p->hpf.sections = 2;
    p->lpf.enabled = false;
    p->lpf.freqHz = 18000.0f;
    p->lpf.sections = 2;
    for (int i = 0; i < AH_EQ_MAX_BANDS; i++) {
        p->bands[i].enabled = true;
        p->bands[i].type = AH_BAND_PEAK;
        p->bands[i].freqHz = 1000.0f;
        p->bands[i].q = 1.0f;
    }
}

/* Fills the fixed slot layout: 4 HPF, 4 LPF, 16 band slots. Inactive slots are identity. */
static void build_slots(const AHEqParams *p, double sr, AHBiquad tgt[AH_SLOTS], bool active[AH_SLOTS])
{
    for (int s = 0; s < AH_SLOTS; s++) {
        tgt[s] = kIdentity;
        active[s] = false;
    }
    if (!p->enabled) return;

    for (int pass = 0; pass < 2; pass++) {
        const AHCutFilter *cf = pass == 0 ? &p->hpf : &p->lpf;
        if (!cf->enabled) continue;
        uint32_t n = cf->sections < 1 ? 1 : (cf->sections > AH_CUT_MAX_SECTIONS ? AH_CUT_MAX_SECTIONS : cf->sections);
        const int base = pass == 0 ? AH_HPF_BASE : AH_LPF_BASE;
        const double order = 2.0 * n;
        for (uint32_t k = 1; k <= n; k++) {
            /* Butterworth: Q_k = 1 / (2 cos((2k-1) pi / (2 N))) */
            const double q = 1.0 / (2.0 * cos((2.0 * k - 1.0) * AH_PI / (2.0 * order)));
            design_cut(&tgt[base + (int)k - 1], sr, cf->freqHz, q, pass == 0);
            active[base + (int)k - 1] = true;
        }
    }

    const uint32_t nb = p->bandCount > AH_EQ_MAX_BANDS ? AH_EQ_MAX_BANDS : p->bandCount;
    for (uint32_t i = 0; i < nb; i++) {
        const AHBand *b = &p->bands[i];
        if (!b->enabled) continue;
        if (b->type != AH_BAND_NOTCH && fabsf(b->gainDB) < 0.01f) continue;
        ah_band_biquad(&tgt[AH_BAND_BASE + i], sr, b);
        active[AH_BAND_BASE + i] = true;
    }
}

double ah_eq_response_db(const AHEqParams *p, double sr, double freq)
{
    AHBiquad tgt[AH_SLOTS];
    bool active[AH_SLOTS];
    build_slots(p, sr, tgt, active);
    double total = 0.0;
    for (int s = 0; s < AH_SLOTS; s++) {
        if (active[s]) total += ah_biquad_response_db(&tgt[s], sr, freq);
    }
    return total;
}

/* ======================================================================== */
/* AHOutput                                                                  */
/* ======================================================================== */

typedef struct {
    /* user-facing */
    AHEqParams eq;
    float volumeDB;
    bool mute;
    float balance;
    bool limiter;
    float delayMs;
    float feedGainDB[AH_MAX_FEEDS];
    bool feedOn[AH_MAX_FEEDS];

    /* derived on the main thread so the realtime thread only reads */
    AHBiquad tgt[AH_SLOTS];
    bool active[AH_SLOTS];
    float preLin;
    float outL, outR;
    float feedLin[AH_MAX_FEEDS];
    uint32_t delayFrames;
    double limitRelease;
} OutParams;

struct AHOutput {
    double sampleRate;
    uint32_t feedCount;
    uint32_t delayCapacity;

    /* main thread */
    OutParams shadow;
    uint32_t writeIdx;

    /* triple buffer */
    OutParams slots[3];
    _Atomic uint32_t middle;

    /* realtime-thread state */
    uint32_t readIdx;
    bool primed;
    AHBiquad cur[AH_SLOTS];
    bool live[AH_SLOTS];
    double z1[2][AH_SLOTS];
    double z2[2][AH_SLOTS];
    float prevFeedLin[AH_MAX_FEEDS];
    float prevPreLin;
    float prevOutL, prevOutR;
    float limiterEnv;
    float *scratch[2];
    float *delayBuf[2];
    uint32_t delayWrite;
    uint32_t prevDelayFrames;

    /* meters */
    _Atomic float outPeak[2];
    _Atomic float feedPeak[AH_MAX_FEEDS];

#ifdef __APPLE__
    uint32_t feedInBuffer[AH_MAX_FEEDS];
    uint32_t feedChannel[AH_MAX_FEEDS];
    /* != UINT32_MAX: planar feed, right channel in this buffer (left in feedInBuffer) */
    uint32_t feedRightBuffer[AH_MAX_FEEDS];
    uint32_t sinkBuffer;
    uint32_t sinkChannel;
#endif
};

static void out_derive(AHOutput *o)
{
    OutParams *p = &o->shadow;

    build_slots(&p->eq, o->sampleRate, p->tgt, p->active);
    p->preLin = db_to_lin(clampf(p->eq.preampDB, -24.0f, 12.0f));

    const float vol = (p->mute || p->volumeDB <= -80.0f) ? 0.0f : db_to_lin(clampf(p->volumeDB, -80.0f, 12.0f));
    const float bal = clampf(p->balance, -1.0f, 1.0f);
    p->outL = vol * (bal > 0.0f ? 1.0f - bal : 1.0f);
    p->outR = vol * (bal < 0.0f ? 1.0f + bal : 1.0f);

    for (uint32_t f = 0; f < AH_MAX_FEEDS; f++) {
        p->feedLin[f] = p->feedOn[f] ? db_to_lin(clampf(p->feedGainDB[f], -80.0f, 24.0f)) : 0.0f;
    }

    const float ms = clampf(p->delayMs, 0.0f, (float)(AH_MAX_DELAY_SEC * 1000.0));
    uint32_t frames = (uint32_t)lrint((double)ms * 0.001 * o->sampleRate);
    if (frames >= o->delayCapacity) frames = o->delayCapacity - 1;
    p->delayFrames = frames;

    p->limitRelease = 1.0 - exp(-1.0 / (o->sampleRate * AH_LIMIT_RELEASE_SEC));
}

static void out_publish(AHOutput *o)
{
    out_derive(o);
    o->slots[o->writeIdx] = o->shadow;
    const uint32_t old = atomic_exchange_explicit(&o->middle, o->writeIdx | AH_DIRTY, memory_order_acq_rel);
    o->writeIdx = old & 3u;
}

static const OutParams *out_acquire(AHOutput *o)
{
    if (atomic_load_explicit(&o->middle, memory_order_relaxed) & AH_DIRTY) {
        const uint32_t old = atomic_exchange_explicit(&o->middle, o->readIdx, memory_order_acq_rel);
        o->readIdx = old & 3u;
    }
    return &o->slots[o->readIdx];
}

AHOutput *ah_out_create(double sampleRate, uint32_t feedCount)
{
    AHOutput *o = (AHOutput *)calloc(1, sizeof(AHOutput));
    if (!o) return NULL;

    o->sampleRate = sampleRate > 0 ? sampleRate : 48000.0;
    o->feedCount = feedCount > AH_MAX_FEEDS ? AH_MAX_FEEDS : feedCount;
    o->delayCapacity = (uint32_t)(o->sampleRate * AH_MAX_DELAY_SEC) + 2;

    o->scratch[0] = (float *)calloc(AH_MAX_FRAMES, sizeof(float));
    o->scratch[1] = (float *)calloc(AH_MAX_FRAMES, sizeof(float));
    o->delayBuf[0] = (float *)calloc(o->delayCapacity, sizeof(float));
    o->delayBuf[1] = (float *)calloc(o->delayCapacity, sizeof(float));
    if (!o->scratch[0] || !o->scratch[1] || !o->delayBuf[0] || !o->delayBuf[1]) {
        free(o->scratch[0]);
        free(o->scratch[1]);
        free(o->delayBuf[0]);
        free(o->delayBuf[1]);
        free(o);
        return NULL;
    }

    OutParams *p = &o->shadow;
    ah_eq_defaults(&p->eq);
    p->limiter = true;
    for (uint32_t f = 0; f < AH_MAX_FEEDS; f++) p->feedOn[f] = true;
    atomic_init(&o->outPeak[0], 0.0f);
    atomic_init(&o->outPeak[1], 0.0f);
    for (uint32_t f = 0; f < AH_MAX_FEEDS; f++) atomic_init(&o->feedPeak[f], 0.0f);
#ifdef __APPLE__
    for (uint32_t f = 0; f < AH_MAX_FEEDS; f++) o->feedRightBuffer[f] = UINT32_MAX;
#endif

    out_derive(o);
    o->slots[0] = o->slots[1] = o->slots[2] = o->shadow;

    /* slot 2 is read by RT, slot 0 is the next write target, slot 1 is parked */
    o->writeIdx = 0;
    o->readIdx = 2;
    atomic_init(&o->middle, 1u);

    o->limiterEnv = 1.0f;
    for (int s = 0; s < AH_SLOTS; s++) o->cur[s] = kIdentity;
    return o;
}

void ah_out_destroy(AHOutput *o)
{
    if (!o) return;
    free(o->scratch[0]);
    free(o->scratch[1]);
    free(o->delayBuf[0]);
    free(o->delayBuf[1]);
    free(o);
}

void ah_out_set_eq(AHOutput *o, const AHEqParams *eq)
{
    if (!o || !eq) return;
    OutParams *p = &o->shadow;
    p->eq = *eq;
    if (p->eq.bandCount > AH_EQ_MAX_BANDS) p->eq.bandCount = AH_EQ_MAX_BANDS;
    p->eq.preampDB = clampf(p->eq.preampDB, -24.0f, 12.0f);
    out_publish(o);
}

void ah_out_set_master(AHOutput *o, float volumeDB, bool mute, float balance, bool limiter, float delayMs)
{
    if (!o) return;
    OutParams *p = &o->shadow;
    p->volumeDB = volumeDB;
    p->mute = mute;
    p->balance = balance;
    p->limiter = limiter;
    p->delayMs = delayMs;
    out_publish(o);
}

void ah_out_set_feed(AHOutput *o, uint32_t feed, float gainDB, bool on)
{
    if (!o || feed >= AH_MAX_FEEDS) return;
    o->shadow.feedGainDB[feed] = gainDB;
    o->shadow.feedOn[feed] = on;
    out_publish(o);
}

/* Moves cur a fraction of the way to tgt. Returns true once they are equal. */
static bool glide(AHBiquad *cur, const AHBiquad *tgt)
{
    double *c = &cur->b0;
    const double *t = &tgt->b0;
    double worst = 0.0;
    for (int i = 0; i < 5; i++) {
        const double d = t[i] - c[i];
        c[i] += d * AH_GLIDE;
        const double ad = fabs(t[i] - c[i]);
        if (ad > worst) worst = ad;
    }
    if (worst < 1e-9) {
        *cur = *tgt;
        return true;
    }
    return false;
}

static void biquad_run(const AHBiquad *c, double *z1, double *z2, float *x, uint32_t n)
{
    const double b0 = c->b0, b1 = c->b1, b2 = c->b2, a1 = c->a1, a2 = c->a2;
    double s1 = *z1, s2 = *z2;
    for (uint32_t i = 0; i < n; i++) {
        const double in = x[i];
        const double out = b0 * in + s1;
        s1 = b1 * in - a1 * out + s2;
        s2 = b2 * in - a2 * out;
        x[i] = (float)out;
    }
    *z1 = fabs(s1) < 1e-25 ? 0.0 : s1;
    *z2 = fabs(s2) < 1e-25 ? 0.0 : s2;
}

static void eq_run(AHOutput *o, const OutParams *p, float *L, float *R, uint32_t n)
{
    if (!o->primed) {
        for (int s = 0; s < AH_SLOTS; s++) {
            o->live[s] = p->active[s];
            o->cur[s] = p->tgt[s];
        }
        memset(o->z1, 0, sizeof(o->z1));
        memset(o->z2, 0, sizeof(o->z2));
    }

    for (uint32_t off = 0; off < n; off += AH_SUB) {
        const uint32_t m = (n - off) < AH_SUB ? (n - off) : AH_SUB;
        for (int s = 0; s < AH_SLOTS; s++) {
            if (!p->active[s] && !o->live[s]) continue;

            if (p->active[s] && !o->live[s]) {
                o->live[s] = true;
                o->cur[s] = kIdentity;
                o->z1[0][s] = o->z1[1][s] = 0.0;
                o->z2[0][s] = o->z2[1][s] = 0.0;
            }

            const bool settled = glide(&o->cur[s], &p->tgt[s]);
            biquad_run(&o->cur[s], &o->z1[0][s], &o->z2[0][s], L + off, m);
            biquad_run(&o->cur[s], &o->z1[1][s], &o->z2[1][s], R + off, m);

            if (!p->active[s] && settled) {
                o->live[s] = false;
                o->z1[0][s] = o->z1[1][s] = 0.0;
                o->z2[0][s] = o->z2[1][s] = 0.0;
            }
        }
    }
}

static void out_chunk(AHOutput *o,
                      const OutParams *p,
                      const AHSource *src,
                      uint32_t nsrc,
                      const AHSink *sink,
                      uint32_t off,
                      uint32_t n)
{
    float *L = o->scratch[0];
    float *R = o->scratch[1];
    memset(L, 0, (size_t)n * sizeof(float));
    memset(R, 0, (size_t)n * sizeof(float));

    /* 1. feeds -> gain ramp -> sum */
    for (uint32_t s = 0; s < nsrc; s++) {
        const AHSource *sp = &src[s];
        const float target = p->feedLin[s];
        const float prev = o->primed ? o->prevFeedLin[s] : target;
        o->prevFeedLin[s] = target;

        if (!sp->ch[0] || sp->frames <= off || (target == 0.0f && prev == 0.0f)) continue;
        const uint32_t m = (sp->frames - off) < n ? (sp->frames - off) : n;
        const size_t st = sp->stride ? sp->stride : 1;
        const float *l = sp->ch[0] + (size_t)off * st;
        const float *r = (sp->ch[1] ? sp->ch[1] : sp->ch[0]) + (size_t)off * st;

        float g = prev;
        const float dg = (target - prev) / (float)n;
        float pk = 0.0f;
        for (uint32_t i = 0; i < m; i++) {
            g += dg;
            const float vl = l[i * st] * g, vr = r[i * st] * g;
            L[i] += vl;
            R[i] += vr;
            const float a = fabsf(vl) > fabsf(vr) ? fabsf(vl) : fabsf(vr);
            if (a > pk) pk = a;
        }
        atomic_peak_max(&o->feedPeak[s], pk);
    }

    /* 2. preamp (ramped) */
    {
        const float target = p->preLin;
        const float prev = o->primed ? o->prevPreLin : target;
        o->prevPreLin = target;
        float g = prev;
        const float dg = (target - prev) / (float)n;
        for (uint32_t i = 0; i < n; i++) {
            g += dg;
            L[i] *= g;
            R[i] *= g;
        }
    }

    /* 3. parametric EQ */
    eq_run(o, p, L, R, n);

    /* 4. output volume + balance (ramped) */
    {
        const float tl = p->outL, tr = p->outR;
        const float pl = o->primed ? o->prevOutL : tl;
        const float pr = o->primed ? o->prevOutR : tr;
        o->prevOutL = tl;
        o->prevOutR = tr;
        float gl = pl, gr = pr;
        const float dl = (tl - pl) / (float)n, dr = (tr - pr) / (float)n;
        for (uint32_t i = 0; i < n; i++) {
            gl += dl;
            gr += dr;
            L[i] *= gl;
            R[i] *= gr;
        }
    }

    /* 5. limiter: instant attack, smooth release */
    if (p->limiter) {
        float env = o->limiterEnv;
        const float rel = (float)p->limitRelease;
        for (uint32_t i = 0; i < n; i++) {
            const float pk = fmaxf(fabsf(L[i]), fabsf(R[i]));
            const float need = pk > AH_LIMIT_CEILING ? AH_LIMIT_CEILING / pk : 1.0f;
            if (need < env) {
                env = need;
            } else {
                env += (1.0f - env) * rel;
                if (env > need) env = need; /* never release past what this sample allows */
            }
            L[i] *= env;
            R[i] *= env;
        }
        o->limiterEnv = env;
    } else {
        o->limiterEnv = 1.0f;
    }

    /* 6. meters */
    float pkL = 0.0f, pkR = 0.0f;
    for (uint32_t i = 0; i < n; i++) {
        const float al = fabsf(L[i]), ar = fabsf(R[i]);
        if (al > pkL) pkL = al;
        if (ar > pkR) pkR = ar;
    }
    atomic_peak_max(&o->outPeak[0], pkL);
    atomic_peak_max(&o->outPeak[1], pkR);

    /* 7. delay (alignment / manual offset) */
    const uint32_t d = p->delayFrames;
    if (d != o->prevDelayFrames) {
        memset(o->delayBuf[0], 0, (size_t)o->delayCapacity * sizeof(float));
        memset(o->delayBuf[1], 0, (size_t)o->delayCapacity * sizeof(float));
        o->prevDelayFrames = d;
        o->delayWrite = 0;
    }
    if (d > 0) {
        const uint32_t cap = o->delayCapacity;
        uint32_t w = o->delayWrite;
        for (uint32_t i = 0; i < n; i++) {
            o->delayBuf[0][w] = L[i];
            o->delayBuf[1][w] = R[i];
            const uint32_t r = (w + cap - d) % cap;
            L[i] = o->delayBuf[0][r];
            R[i] = o->delayBuf[1][r];
            w = (w + 1) % cap;
        }
        o->delayWrite = w;
    }

    /* 8. write */
    const size_t os = sink->stride ? sink->stride : 1;
    if (sink->ch[0] && sink->ch[1]) {
        float *ol = sink->ch[0] + (size_t)off * os;
        float *orr = sink->ch[1] + (size_t)off * os;
        for (uint32_t i = 0; i < n; i++) {
            ol[i * os] = L[i];
            orr[i * os] = R[i];
        }
    } else if (sink->ch[0]) {
        float *ol = sink->ch[0] + (size_t)off * os;
        for (uint32_t i = 0; i < n; i++) ol[i * os] = 0.5f * (L[i] + R[i]);
    }
}

void ah_out_process(AHOutput *o, const AHSource *src, uint32_t nsrc, const AHSink *sink, uint32_t frames)
{
    if (!o || !sink || frames == 0) return;

    const OutParams *p = out_acquire(o);
    const uint32_t ns = nsrc < o->feedCount ? nsrc : o->feedCount;

    uint32_t off = 0;
    while (off < frames) {
        uint32_t n = frames - off;
        if (n > AH_MAX_FRAMES) n = AH_MAX_FRAMES;
        out_chunk(o, p, src, ns, sink, off, n);
        o->primed = true;
        off += n;
    }
}

float ah_out_peak(AHOutput *o, uint32_t channel)
{
    if (!o || channel > 1) return 0.0f;
    return atomic_exchange_explicit(&o->outPeak[channel], 0.0f, memory_order_relaxed);
}

float ah_out_feed_peak(AHOutput *o, uint32_t feed)
{
    if (!o || feed >= AH_MAX_FEEDS) return 0.0f;
    return atomic_exchange_explicit(&o->feedPeak[feed], 0.0f, memory_order_relaxed);
}

#ifdef __APPLE__
void ah_out_map_feed(AHOutput *o, uint32_t feed, uint32_t inBuffer, uint32_t channelOffset)
{
    if (!o || feed >= AH_MAX_FEEDS) return;
    o->feedInBuffer[feed] = inBuffer;
    o->feedChannel[feed] = channelOffset;
    o->feedRightBuffer[feed] = UINT32_MAX;
}

void ah_out_map_feed_planar(AHOutput *o, uint32_t feed, uint32_t leftBuffer, uint32_t rightBuffer)
{
    if (!o || feed >= AH_MAX_FEEDS) return;
    o->feedInBuffer[feed] = leftBuffer;
    o->feedChannel[feed] = 0;
    o->feedRightBuffer[feed] = rightBuffer;
}

void ah_out_map_sink(AHOutput *o, uint32_t outBuffer, uint32_t channelOffset)
{
    if (!o) return;
    o->sinkBuffer = outBuffer;
    o->sinkChannel = channelOffset;
}

static void out_abl(AHOutput *o, const AudioBufferList *in, AudioBufferList *out, bool clear)
{
    if (!o || !out) return;

    if (clear) {
        for (UInt32 i = 0; i < out->mNumberBuffers; i++) {
            if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
        }
    }
    if (o->sinkBuffer >= out->mNumberBuffers) return;

    const AudioBuffer *ob = &out->mBuffers[o->sinkBuffer];
    if (!ob->mData || ob->mNumberChannels == 0 || o->sinkChannel >= ob->mNumberChannels) return;

    AHSink sink;
    sink.ch[0] = (float *)ob->mData + o->sinkChannel;
    sink.ch[1] = (o->sinkChannel + 1 < ob->mNumberChannels) ? (float *)ob->mData + o->sinkChannel + 1 : NULL;
    sink.stride = ob->mNumberChannels;
    const uint32_t frames = ob->mDataByteSize / (uint32_t)(sizeof(float) * ob->mNumberChannels);

    AHSource src[AH_MAX_FEEDS];
    uint32_t count = o->feedCount;
    for (uint32_t f = 0; f < count; f++) {
        AHSource a = {{NULL, NULL}, 1, 0};
        const uint32_t rb = o->feedRightBuffer[f];
        if (in && rb != UINT32_MAX) {
            /* planar: first channel of two separate buffers */
            if (o->feedInBuffer[f] < in->mNumberBuffers && rb < in->mNumberBuffers) {
                const AudioBuffer *lb = &in->mBuffers[o->feedInBuffer[f]];
                const AudioBuffer *rbuf = &in->mBuffers[rb];
                if (lb->mData && rbuf->mData && lb->mNumberChannels > 0 && rbuf->mNumberChannels > 0) {
                    const uint32_t fl = lb->mDataByteSize / (uint32_t)(sizeof(float) * lb->mNumberChannels);
                    const uint32_t fr = rbuf->mDataByteSize / (uint32_t)(sizeof(float) * rbuf->mNumberChannels);
                    if (lb->mNumberChannels == rbuf->mNumberChannels) {
                        a.ch[0] = (const float *)lb->mData;
                        a.ch[1] = (const float *)rbuf->mData;
                        a.stride = lb->mNumberChannels;
                        a.frames = fl < fr ? fl : fr;
                    }
                }
            }
        } else if (in && o->feedInBuffer[f] < in->mNumberBuffers) {
            const AudioBuffer *ib = &in->mBuffers[o->feedInBuffer[f]];
            const uint32_t c = o->feedChannel[f];
            if (ib->mData && ib->mNumberChannels >= c + 2) {
                a.ch[0] = (const float *)ib->mData + c;
                a.ch[1] = (const float *)ib->mData + c + 1;
                a.stride = ib->mNumberChannels;
                a.frames = ib->mDataByteSize / (uint32_t)(sizeof(float) * ib->mNumberChannels);
            }
        }
        src[f] = a;
    }

    ah_out_process(o, src, count, &sink, frames);
}

void ah_out_process_abl(AHOutput *o, const AudioBufferList *in, AudioBufferList *out)
{
    out_abl(o, in, out, true);
}

void ah_out_process_abl_add(AHOutput *o, const AudioBufferList *in, AudioBufferList *out)
{
    out_abl(o, in, out, false);
}
#endif

/* ======================================================================== */
/* AHMixer                                                                   */
/* ======================================================================== */

typedef struct {
    float lin[AH_MAX_SOURCES];
    uint32_t pair[AH_MAX_SOURCES];
} MixParams;

struct AHMixer {
    double sampleRate;
    uint32_t sourceCount;
    uint32_t outChannels;

    MixParams shadow;
    float gainDB[AH_MAX_SOURCES];
    bool mute[AH_MAX_SOURCES];
    uint32_t writeIdx;

    MixParams slots[3];
    _Atomic uint32_t middle;

    uint32_t readIdx;
    bool primed;
    float prevLin[AH_MAX_SOURCES];

    _Atomic float peak[AH_MAX_SOURCES];

#ifdef __APPLE__
    uint32_t tapBuffers[AH_MAX_SOURCES];
#endif
};

static void mix_publish(AHMixer *m)
{
    for (uint32_t s = 0; s < AH_MAX_SOURCES; s++) {
        m->shadow.lin[s] = m->mute[s] ? 0.0f : db_to_lin(clampf(m->gainDB[s], -80.0f, 24.0f));
    }
    m->slots[m->writeIdx] = m->shadow;
    const uint32_t old = atomic_exchange_explicit(&m->middle, m->writeIdx | AH_DIRTY, memory_order_acq_rel);
    m->writeIdx = old & 3u;
}

AHMixer *ah_mix_create(double sampleRate, uint32_t sourceCount, uint32_t outChannels)
{
    AHMixer *m = (AHMixer *)calloc(1, sizeof(AHMixer));
    if (!m) return NULL;
    m->sampleRate = sampleRate > 0 ? sampleRate : 48000.0;
    m->sourceCount = sourceCount > AH_MAX_SOURCES ? AH_MAX_SOURCES : sourceCount;
    m->outChannels = outChannels < 2 ? 2 : outChannels;
    for (uint32_t s = 0; s < AH_MAX_SOURCES; s++) {
        atomic_init(&m->peak[s], 0.0f);
#ifdef __APPLE__
        m->tapBuffers[s] = 1;
#endif
    }
    for (uint32_t s = 0; s < AH_MAX_SOURCES; s++) m->shadow.lin[s] = 1.0f;
    m->slots[0] = m->slots[1] = m->slots[2] = m->shadow;
    m->writeIdx = 0;
    m->readIdx = 2;
    atomic_init(&m->middle, 1u);
    return m;
}

void ah_mix_destroy(AHMixer *m)
{
    free(m);
}

void ah_mix_set_source(AHMixer *m, uint32_t source, uint32_t destPair, float gainDB, bool mute)
{
    if (!m || source >= AH_MAX_SOURCES) return;
    m->shadow.pair[source] = destPair;
    m->gainDB[source] = gainDB;
    m->mute[source] = mute;
    mix_publish(m);
}

void ah_mix_process(AHMixer *m, const AHSource *src, uint32_t nsrc, float *out, uint32_t frames)
{
    if (!m || !out || frames == 0) return;

    if (atomic_load_explicit(&m->middle, memory_order_relaxed) & AH_DIRTY) {
        const uint32_t old = atomic_exchange_explicit(&m->middle, m->readIdx, memory_order_acq_rel);
        m->readIdx = old & 3u;
    }
    const MixParams *p = &m->slots[m->readIdx];
    const uint32_t oc = m->outChannels;

    memset(out, 0, (size_t)frames * oc * sizeof(float));
    const uint32_t ns = nsrc < m->sourceCount ? nsrc : m->sourceCount;

    for (uint32_t s = 0; s < ns; s++) {
        const AHSource *sp = &src[s];
        const float target = p->lin[s];
        const float prev = m->primed ? m->prevLin[s] : target;
        m->prevLin[s] = target;
        if (!sp->ch[0] || sp->frames == 0) continue;

        const uint32_t pair = p->pair[s];
        if (pair * 2 + 1 >= oc) continue;
        const uint32_t n = sp->frames < frames ? sp->frames : frames;
        const size_t st = sp->stride ? sp->stride : 1;
        const float *l = sp->ch[0];
        const float *r = sp->ch[1] ? sp->ch[1] : sp->ch[0];

        float g = prev;
        const float dg = (target - prev) / (float)n;
        float peak = 0.0f;
        float *dl = out + pair * 2;
        for (uint32_t i = 0; i < n; i++) {
            const float xl = l[i * st], xr = r[i * st];
            const float al = fabsf(xl), ar = fabsf(xr);
            if (al > peak) peak = al;
            if (ar > peak) peak = ar;
            g += dg;
            dl[(size_t)i * oc] += xl * g;
            dl[(size_t)i * oc + 1] += xr * g;
        }
        atomic_peak_max(&m->peak[s], peak);
    }
    m->primed = true;
}

float ah_mix_source_peak(AHMixer *m, uint32_t source)
{
    if (!m || source >= AH_MAX_SOURCES) return 0.0f;
    return atomic_exchange_explicit(&m->peak[source], 0.0f, memory_order_relaxed);
}

#ifdef __APPLE__
void ah_mix_set_tap_buffers(AHMixer *m, uint32_t source, uint32_t buffers)
{
    if (!m || source >= AH_MAX_SOURCES || buffers == 0) return;
    m->tapBuffers[source] = buffers;
}

void ah_mix_process_abl(AHMixer *m, const AudioBufferList *in, AudioBufferList *out)
{
    if (!m || !out || out->mNumberBuffers == 0) return;

    for (UInt32 i = 0; i < out->mNumberBuffers; i++) {
        if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
    }
    const AudioBuffer *ob = &out->mBuffers[0];
    if (!ob->mData || ob->mNumberChannels != m->outChannels) return;
    const uint32_t frames = ob->mDataByteSize / (uint32_t)(sizeof(float) * ob->mNumberChannels);

    AHSource src[AH_MAX_SOURCES];
    uint32_t count = 0;

    if (in && in->mNumberBuffers > 0) {
        uint32_t total = 0;
        for (uint32_t s = 0; s < m->sourceCount; s++) total += m->tapBuffers[s];

        uint32_t next = in->mNumberBuffers > total ? in->mNumberBuffers - total : 0;
        for (uint32_t s = 0; s < m->sourceCount; s++) {
            const uint32_t need = m->tapBuffers[s];
            AHSource a = {{NULL, NULL}, 1, 0};

            if (next + need <= in->mNumberBuffers) {
                const AudioBuffer *b0 = &in->mBuffers[next];
                if (need >= 2 && in->mBuffers[next + 1].mData && b0->mData) {
                    a.ch[0] = (const float *)b0->mData;
                    a.ch[1] = (const float *)in->mBuffers[next + 1].mData;
                    a.stride = 1;
                    a.frames = b0->mDataByteSize / (uint32_t)sizeof(float);
                } else if (b0->mData && b0->mNumberChannels >= 2) {
                    a.ch[0] = (const float *)b0->mData;
                    a.ch[1] = (const float *)b0->mData + 1;
                    a.stride = b0->mNumberChannels;
                    a.frames = b0->mDataByteSize / (uint32_t)(sizeof(float) * b0->mNumberChannels);
                } else if (b0->mData && b0->mNumberChannels == 1) {
                    a.ch[0] = a.ch[1] = (const float *)b0->mData;
                    a.stride = 1;
                    a.frames = b0->mDataByteSize / (uint32_t)sizeof(float);
                }
            }
            next += need;
            src[count++] = a;
        }
    }

    ah_mix_process(m, src, count, (float *)ob->mData, frames);
}
#endif

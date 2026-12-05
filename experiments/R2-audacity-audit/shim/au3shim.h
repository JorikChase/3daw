/* au3shim.h — C ABI over selected Audacity 3.7.9 DSP (GPL-2.0-or-later code).
 * R2 experiment for 3DAW. Opaque handles, plain floats, no C++ types, no exceptions.
 * SPDX-License-Identifier: AGPL-3.0-or-later */
#ifndef AU3SHIM_H
#define AU3SHIM_H
#ifdef __cplusplus
extern "C" {
#endif

/* ---- Compressor (lib-dynamic-range-processor, CompressorProcessor) ---- */
typedef struct au3_compressor au3_compressor;
typedef struct {
    double threshold_db, makeup_db, knee_db, ratio, lookahead_ms, attack_ms, release_ms;
} au3_compressor_params;

au3_compressor* au3_compressor_create(int sample_rate, int channels, int max_block,
                                      const au3_compressor_params* p);
/* in/out: arrays of `channels` pointers to `frames` floats. Returns 0 on success. */
int  au3_compressor_process(au3_compressor* c, const float* const* in, float* const* out, int frames);
void au3_compressor_destroy(au3_compressor* c);

/* ---- Time stretch / pitch shift (lib-time-and-pitch, staffpad::TimeAndPitch) ---- */
typedef struct au3_timepitch au3_timepitch;
au3_timepitch* au3_timepitch_create(int sample_rate, int channels, int max_block);
void au3_timepitch_set(au3_timepitch* t, double time_stretch, double pitch_factor);
int  au3_timepitch_samples_to_next_hop(const au3_timepitch* t);
int  au3_timepitch_available(const au3_timepitch* t);
int  au3_timepitch_feed(au3_timepitch* t, const float* const* in, int frames);
int  au3_timepitch_retrieve(au3_timepitch* t, float* const* out, int frames);
int  au3_timepitch_latency(const au3_timepitch* t);
void au3_timepitch_destroy(au3_timepitch* t);

#ifdef __cplusplus
}
#endif
#endif

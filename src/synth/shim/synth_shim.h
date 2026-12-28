// 3DAW (AGPL-3.0-or-later): C ABI around Surge XT's engine (GPL-3.0-or-later) for src/synth.
//
// Threading: `create`, `osc_type`, `fx_type`, `wavetable`, `route`, `seal`, `destroy` and the
// `*_info` / `*_text` calls allocate: control thread, before the instance is handed to the audio
// thread. Everything from `set` down is realtime safe (no allocation, lock or file access) and is
// called by one thread at a time.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct tdaw_synth tdaw_synth;
enum { TDAW_SYNTH_BLOCK = 32 };

typedef struct
{
    int id, scene, group, entry, valtype, ctrltype; // valtype 0 int, 1 bool, 2 float
    int modulatable, per_voice, can_sync, bipolar;
    float min, max, def;
    char name[64], storage[64];
} tdaw_param_info;

tdaw_synth *tdaw_synth_create(double sample_rate);
void tdaw_synth_destroy(tdaw_synth *);
int tdaw_synth_param_count(void);
void tdaw_synth_param(tdaw_synth *, int id, tdaw_param_info *out);
// The engine's own text for an engine value (documentation and table generation only).
void tdaw_synth_param_text(tdaw_synth *, int id, float value, char *out, int cap);
void tdaw_synth_osc_type(tdaw_synth *, int scene, int osc, int type);
void tdaw_synth_fx_type(tdaw_synth *, int slot, int type);
bool tdaw_synth_wavetable(tdaw_synth *, int scene, int osc, const float *data, int frames, int size);
// Modulation slot `slot` (0..63) from source `src` (engine `modsources` id, output `index`) of
// `src_scene` to parameter `dst`. false = the engine does not allow this pair, or a duplicate.
bool tdaw_synth_route(tdaw_synth *, int slot, int src, int index, int src_scene, int dst);
void tdaw_synth_seal(tdaw_synth *);
// LFO `lfo` (0..11) of `scene`, when its type is 8 (drawn), plays `eval(curve, phase 0..1)` (-1..1).
// Both must stay valid as long as the synth; `eval` is called on the audio thread.
void tdaw_synth_curve(tdaw_synth *, int scene, int lfo, float (*eval)(const void *, double), const void *curve);

// ---- realtime
// A parameter in engine units (floats) or its index (ints and switches).
void tdaw_synth_set(tdaw_synth *, int id, float value);
// 0..1 of the parameter's current range (oscillator and effect params change meaning with the type).
void tdaw_synth_set01(tdaw_synth *, int id, float value);
void tdaw_synth_sync(tdaw_synth *, int id, bool on);
void tdaw_synth_route_depth(tdaw_synth *, int slot, float depth); // -1..1 of the target's range
void tdaw_synth_macro(tdaw_synth *, int i, float v01);
void tdaw_synth_mpe(tdaw_synth *, bool on);
void tdaw_synth_seed(tdaw_synth *, uint32_t seed);
void tdaw_synth_note_on(tdaw_synth *, int channel, int key, float velocity, int note_id);
void tdaw_synth_note_off(tdaw_synth *, int channel, int key, float velocity, int note_id);
// kind: 0 volume, 1 pan 0..1, 2 tuning (semitones), 4 expression, 5 brightness, 6 pressure
void tdaw_synth_expr(tdaw_synth *, int kind, int channel, int key, int note_id, float value);
void tdaw_synth_midi(tdaw_synth *, uint8_t status, uint8_t a, uint8_t b);
// Silence: voices, sustain, filters and effects as after `seal`.
void tdaw_synth_reset(tdaw_synth *);
int tdaw_synth_voices(const tdaw_synth *);
// One block of TDAW_SYNTH_BLOCK frames.
void tdaw_synth_block(tdaw_synth *, double ppq, double bpm, bool playing, float *l, float *r);
// Current output (-1..1) of a modulation source, for the UI.
float tdaw_synth_source(const tdaw_synth *, int scene, int src);
#ifdef __cplusplus
}
#endif

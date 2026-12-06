/*  3DAW plugin-host shim — C ABI over JUCE's headless hosting classes.
    SPDX-License-Identifier: AGPL-3.0-or-later

    Rules of the ABI (R5, SPEC §8):
      * Plain C, no C++ types cross the boundary. All strings are UTF-8, NUL-terminated,
        written into caller-owned fixed buffers (no allocation handed to Zig).
      * Threads: tdaw_host_init / scan / load / destroy / state / editor calls run on the
        MAIN (message) thread. tdaw_plugin_process and the *_rt parameter calls are the only
        ones allowed on the audio thread; they never allocate, lock or call into the
        message thread (as far as the plugin itself allows).
      * Every handle is opaque. Destroy what you create.
      * Return codes: 0 = ok, negative = error (TDAW_E_*), positive = a count/size.
*/
#ifndef TDAW_PLUGINHOST_H
#define TDAW_PLUGINHOST_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
  #define TDAW_API __declspec(dllexport)
#else
  #define TDAW_API __attribute__((visibility("default")))
#endif

#define TDAW_ABI_VERSION 3   /* 2: format_uid, param id, tdaw_list; 3: timed param events, touches, text->value, editor size */

enum {
    TDAW_OK          = 0,
    TDAW_E_ARG       = -1,
    TDAW_E_FORMAT    = -2,   /* format not compiled in / unknown */
    TDAW_E_NOTFOUND  = -3,
    TDAW_E_LOAD      = -4,
    TDAW_E_STATE     = -5,
    TDAW_E_SPACE     = -6    /* caller buffer too small; return value of the size query tells how much */
};

typedef enum tdaw_format {
    TDAW_FORMAT_VST3 = 1,
    TDAW_FORMAT_AU   = 2
    /* CLAP is hosted natively in Zig (CLAP is itself a C ABI); see SPEC §8.2 */
} tdaw_format;

typedef struct tdaw_plugin_desc {
    char     name[128];
    char     vendor[128];
    char     version[64];
    char     category[128];
    char     format[16];          /* "VST3" | "AudioUnit" */
    char     file_or_id[1024];    /* bundle path (VST3) or AU identifier string */
    int32_t  uid;                 /* JUCE uniqueId */
    int32_t  is_instrument;
    int32_t  num_inputs;
    int32_t  num_outputs;
    char     format_uid[64];      /* VST3: 32 hex chars of the class id (TUID bytes in order); AU: "" (Zig derives it) */
} tdaw_plugin_desc;

typedef struct tdaw_param_info {
    char     name[128];
    char     label[32];
    float    default_normalized;
    int32_t  num_steps;           /* 0x7fffffff = continuous */
    int32_t  automatable;
    uint32_t id;                  /* stable format id: VST3 ParamID / AU parameter id (index if not numeric) */
    float    plain_min;           /* v3: AU min/max from kAudioUnitProperty_ParameterInfo; VST3: 0..1 */
    float    plain_max;
} tdaw_param_info;

typedef struct tdaw_midi_event {
    int32_t  frame;               /* sample offset inside the block */
    uint8_t  bytes[3];
    uint8_t  size;
} tdaw_midi_event;

/* A parameter change at a sample offset inside the block (ABI v3). Sorted by frame. */
typedef struct tdaw_param_event {
    int32_t  frame;
    int32_t  index;               /* parameter index (not id) */
    float    normalized;
} tdaw_param_event;

/* Edits made by the plugin itself (its editor): phase 0 = begin gesture, 1 = value change,
   2 = end gesture. Any thread (usually main, sometimes audio). Host-initiated sets are not reported. */
typedef void (*tdaw_touch_cb)(void* ctx, int32_t index, float normalized, int32_t phase);

typedef struct tdaw_host   tdaw_host;
typedef struct tdaw_plugin tdaw_plugin;

/* Called on the MAIN thread when the plugin changes latency / param info / program.
   kind: 1 = latency changed, 2 = parameter info changed, 3 = program changed, 4 = non-param state */
typedef void (*tdaw_change_cb)(void* ctx, tdaw_plugin* p, int32_t kind);

/* ---- host lifetime (main thread) ---- */
TDAW_API int32_t     tdaw_abi_version(void);
TDAW_API tdaw_host*  tdaw_host_create(void);
TDAW_API void        tdaw_host_destroy(tdaw_host*);
/* Run the JUCE message loop for up to `ms` milliseconds (needed by AU/VST3 for async work). */
TDAW_API void        tdaw_host_pump(tdaw_host*, int32_t ms);

/* ---- scanning (main thread; run in a sandboxed scanner process, see §8.4) ---- */
/* Fills up to max_out descriptions for one bundle path (VST3) or AU id ("" + scan_au_all). */
TDAW_API int32_t     tdaw_scan(tdaw_host*, tdaw_format, const char* file_or_id,
                               tdaw_plugin_desc* out, int32_t max_out);
/* Newline-separated plugin identifiers the format knows about (AU: every registered component;
   VST3: bundles in the default folders). Returns the byte count needed (incl. NUL); writes when it fits. */
TDAW_API int32_t     tdaw_list (tdaw_host*, tdaw_format, char* buf, int32_t cap);
/* Look up an AU by its four-char codes, e.g. ("aufx","dely","appl"). */
TDAW_API int32_t     tdaw_find_au(tdaw_host*, const char* type, const char* subtype,
                                  const char* manufacturer, tdaw_plugin_desc* out);

/* ---- instance lifetime (main thread) ---- */
TDAW_API tdaw_plugin* tdaw_plugin_create(tdaw_host*, const tdaw_plugin_desc*,
                                         double sample_rate, int32_t max_block,
                                         char* err, int32_t err_len);
TDAW_API void        tdaw_plugin_destroy(tdaw_plugin*);
TDAW_API void        tdaw_plugin_set_change_callback(tdaw_plugin*, tdaw_change_cb, void* ctx);

/* Configure buses (main ins/outs, 0 = keep plugin default), then prepare. */
TDAW_API int32_t     tdaw_plugin_prepare(tdaw_plugin*, double sample_rate, int32_t max_block,
                                         int32_t num_in, int32_t num_out, int32_t offline);
TDAW_API void        tdaw_plugin_release(tdaw_plugin*);
TDAW_API int32_t     tdaw_plugin_num_inputs(tdaw_plugin*);
TDAW_API int32_t     tdaw_plugin_num_outputs(tdaw_plugin*);

/* ---- PDC ---- */
TDAW_API int32_t     tdaw_plugin_latency_samples(tdaw_plugin*);
TDAW_API double      tdaw_plugin_tail_seconds(tdaw_plugin*);

/* ---- audio thread ---- */
/* In-place processing: channels[c][f], num_channels >= max(in,out). Never allocates. */
TDAW_API void        tdaw_plugin_process(tdaw_plugin*, float* const* channels, int32_t num_channels,
                                         int32_t num_frames, const tdaw_midi_event* events,
                                         int32_t num_events);
/* ABI v3: like tdaw_plugin_process, plus parameter changes applied at their sample offsets.
   The block is split at distinct event frames (JUCE hosts VST3/AU block-wise). Never allocates. */
TDAW_API void        tdaw_plugin_process_events(tdaw_plugin*, float* const* channels, int32_t num_channels,
                                         int32_t num_frames, const tdaw_midi_event* events, int32_t num_events,
                                         const tdaw_param_event* params, int32_t num_params);
TDAW_API void        tdaw_plugin_set_touch_callback(tdaw_plugin*, tdaw_touch_cb, void* ctx);
/* Test hook: begin gesture, set notifying listeners (the path an editor knob takes), end gesture. */
TDAW_API void        tdaw_plugin_param_gesture(tdaw_plugin*, int32_t index, float normalized);
TDAW_API float       tdaw_plugin_param_get_rt(tdaw_plugin*, int32_t index);
TDAW_API void        tdaw_plugin_param_set_rt(tdaw_plugin*, int32_t index, float normalized);

/* ---- parameters (main thread) ---- */
TDAW_API int32_t     tdaw_plugin_num_params(tdaw_plugin*);
TDAW_API int32_t     tdaw_plugin_param_info(tdaw_plugin*, int32_t index, tdaw_param_info* out);
TDAW_API int32_t     tdaw_plugin_param_text(tdaw_plugin*, int32_t index, float normalized,
                                            char* out, int32_t out_len);

/* text -> normalized value; returns TDAW_OK or an error */
TDAW_API int32_t     tdaw_plugin_param_from_text(tdaw_plugin*, int32_t index, const char* text, float* out);

/* ---- state (main thread). Call with buf=NULL to get the size. ---- */
TDAW_API int32_t     tdaw_plugin_get_state(tdaw_plugin*, void* buf, int32_t cap);
TDAW_API int32_t     tdaw_plugin_set_state(tdaw_plugin*, const void* buf, int32_t size);

/* ---- editor (main thread; only when built with TDAW_WITH_EDITOR=1) ----
   parent = NSView* (macOS) / HWND (Windows). The editor is attached as a native child of
   our Zig-owned window; returns its pixel size. */
TDAW_API int32_t     tdaw_plugin_has_editor(tdaw_plugin*);
TDAW_API int32_t     tdaw_editor_open(tdaw_plugin*, void* parent_native_view, int32_t* w, int32_t* h);
TDAW_API void        tdaw_editor_close(tdaw_plugin*);
/* Host-initiated resize; returns the size the editor accepted (fixed-size editors keep theirs). */
TDAW_API int32_t     tdaw_editor_set_size(tdaw_plugin*, int32_t w, int32_t h, int32_t* out_w, int32_t* out_h);
/* 1 if the editor resized itself since the last call (plugin-initiated), with its new size. */
TDAW_API int32_t     tdaw_editor_take_resize(tdaw_plugin*, int32_t* w, int32_t* h);

#ifdef __cplusplus
}
#endif
#endif

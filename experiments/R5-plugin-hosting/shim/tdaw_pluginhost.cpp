// 3DAW plugin-host shim — JUCE (headless) implementation of tdaw_pluginhost.h
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Only juce_core, juce_events, juce_audio_basics and juce_audio_processors_headless are linked
// (no JUCE GUI), unless TDAW_WITH_EDITOR=1, which adds juce_audio_processors for editors.

#include "tdaw_pluginhost.h"

#include <juce_audio_processors_headless/juce_audio_processors_headless.h>
#if TDAW_WITH_EDITOR
 #include <juce_audio_processors/juce_audio_processors.h>
#endif

#include <atomic>
#include <cstring>
#include <vector>

using namespace juce;

namespace
{
void copyStr (char* dst, size_t cap, const String& s)
{
    if (cap == 0) return;
    auto utf8 = s.toRawUTF8();
    auto n = std::min (cap - 1, std::strlen (utf8));
    std::memcpy (dst, utf8, n);
    dst[n] = 0;
}

void toC (const PluginDescription& d, tdaw_plugin_desc& o)
{
    std::memset (&o, 0, sizeof (o));
    copyStr (o.name, sizeof (o.name), d.name);
    copyStr (o.vendor, sizeof (o.vendor), d.manufacturerName);
    copyStr (o.version, sizeof (o.version), d.version);
    copyStr (o.category, sizeof (o.category), d.category);
    copyStr (o.format, sizeof (o.format), d.pluginFormatName);
    copyStr (o.file_or_id, sizeof (o.file_or_id), d.fileOrIdentifier);
    o.uid = d.uniqueId;
    o.is_instrument = d.isInstrument ? 1 : 0;
    o.num_inputs = d.numInputChannels;
    o.num_outputs = d.numOutputChannels;
}

PluginDescription fromC (const tdaw_plugin_desc& o)
{
    PluginDescription d;
    d.name = String::fromUTF8 (o.name);
    d.manufacturerName = String::fromUTF8 (o.vendor);
    d.version = String::fromUTF8 (o.version);
    d.category = String::fromUTF8 (o.category);
    d.pluginFormatName = String::fromUTF8 (o.format);
    d.fileOrIdentifier = String::fromUTF8 (o.file_or_id);
    d.uniqueId = d.deprecatedUid = o.uid;
    d.isInstrument = o.is_instrument != 0;
    d.numInputChannels = o.num_inputs;
    d.numOutputChannels = o.num_outputs;
    return d;
}
} // namespace

struct tdaw_host
{
    // Must outlive every plugin; sets up the message manager on this (main) thread.
    std::unique_ptr<ScopedJuceInitialiser_GUI> init = std::make_unique<ScopedJuceInitialiser_GUI>();
    AudioPluginFormatManager formats;
    Array<tdaw_plugin*> live;

    tdaw_host() { addHeadlessDefaultFormatsToManager (formats); }

    AudioPluginFormat* get (tdaw_format f)
    {
        const char* want = f == TDAW_FORMAT_VST3 ? "VST3" : f == TDAW_FORMAT_AU ? "AudioUnit" : "";
        for (auto* fmt : formats.getFormats())
            if (fmt->getName() == want) return fmt;
        return nullptr;
    }
};

struct tdaw_plugin : private AudioProcessorListener
{
    tdaw_host* host = nullptr;
    std::unique_ptr<AudioPluginInstance> inst;
    MidiBuffer midi;
    std::atomic<uint32_t> pending { 0 };   // bitmask of change kinds, set from any thread
    tdaw_change_cb cb = nullptr;
    void* cbCtx = nullptr;
   #if TDAW_WITH_EDITOR
    std::unique_ptr<AudioProcessorEditor> editor;
   #endif

    explicit tdaw_plugin (std::unique_ptr<AudioPluginInstance> i) : inst (std::move (i))
    {
        midi.ensureSize (4096);   // preallocate so process() never allocates for MIDI
        inst->addListener (this);
    }
    ~tdaw_plugin() override
    {
       #if TDAW_WITH_EDITOR
        editor.reset();
       #endif
        inst->removeListener (this);
        inst->releaseResources();
    }

    // AudioProcessorListener — may arrive on the audio thread: only set atomic bits.
    void audioProcessorParameterChanged (AudioProcessor*, int, float) override {}
    void audioProcessorChanged (AudioProcessor*, const ChangeDetails& d) override
    {
        uint32_t bits = 0;
        if (d.latencyChanged)           bits |= 1u << 1;
        if (d.parameterInfoChanged)     bits |= 1u << 2;
        if (d.programChanged)           bits |= 1u << 3;
        if (d.nonParameterStateChanged) bits |= 1u << 4;
        pending.fetch_or (bits);
    }

    void dispatch()
    {
        auto bits = pending.exchange (0);
        if (cb == nullptr) return;
        for (int k = 1; k <= 4; ++k)
            if (bits & (1u << k)) cb (cbCtx, this, k);
    }
};

extern "C" {

int32_t tdaw_abi_version (void) { return TDAW_ABI_VERSION; }

tdaw_host* tdaw_host_create (void) { return new tdaw_host(); }

void tdaw_host_destroy (tdaw_host* h) { delete h; }

void tdaw_host_pump (tdaw_host* h, int32_t ms)
{
    if (h == nullptr) return;
   #if JUCE_MODAL_LOOPS_PERMITTED || JUCE_MAC
    MessageManager::getInstance()->runDispatchLoopUntil (jmax (0, (int) ms));
   #endif
    for (auto* p : h->live) p->dispatch();
}

int32_t tdaw_scan (tdaw_host* h, tdaw_format f, const char* fileOrId, tdaw_plugin_desc* out, int32_t maxOut)
{
    if (h == nullptr || fileOrId == nullptr) return TDAW_E_ARG;
    auto* fmt = h->get (f);
    if (fmt == nullptr) return TDAW_E_FORMAT;

    OwnedArray<PluginDescription> found;
    try { fmt->findAllTypesForFile (found, String::fromUTF8 (fileOrId)); }
    catch (...) { return TDAW_E_LOAD; }   // never let a C++ exception cross the C ABI
    int n = 0;
    for (auto* d : found)
        if (n < maxOut && out != nullptr) toC (*d, out[n++]);
    return found.isEmpty() ? TDAW_E_NOTFOUND : n;
}

int32_t tdaw_find_au (tdaw_host* h, const char* type, const char* sub, const char* manu, tdaw_plugin_desc* out)
{
    if (h == nullptr || out == nullptr) return TDAW_E_ARG;
    auto* fmt = h->get (TDAW_FORMAT_AU);
    if (fmt == nullptr) return TDAW_E_FORMAT;
    auto needle = String (type) + "," + sub + "," + manu;
    for (auto& id : fmt->searchPathsForPlugins ({}, false, false))
        if (id.endsWithIgnoreCase (needle))
            return tdaw_scan (h, TDAW_FORMAT_AU, id.toRawUTF8(), out, 1);
    return TDAW_E_NOTFOUND;
}

tdaw_plugin* tdaw_plugin_create (tdaw_host* h, const tdaw_plugin_desc* cd, double sr, int32_t maxBlock,
                                 char* err, int32_t errLen)
{
    if (h == nullptr || cd == nullptr) return nullptr;
    auto desc = fromC (*cd);
    String error;

    // Synchronous when allowed; otherwise (AUv3 out-of-process extensions) create async and
    // pump the message loop until the callback lands.
    std::unique_ptr<AudioPluginInstance> inst;
    bool done = false;
    try
    {
        h->formats.createPluginInstanceAsync (desc, sr, maxBlock,
            [&] (std::unique_ptr<AudioPluginInstance> p, const String& e) { inst = std::move (p); error = e; done = true; });
        for (int i = 0; ! done && i < 3000; ++i)
            MessageManager::getInstance()->runDispatchLoopUntil (5);
    }
    catch (...) { error = "exception during instantiation"; done = true; inst.reset(); }

    if (inst == nullptr)
    {
        if (err != nullptr && errLen > 0) copyStr (err, (size_t) errLen, done ? error : String ("timeout"));
        return nullptr;
    }
    auto* p = new tdaw_plugin (std::move (inst));
    p->host = h;
    h->live.add (p);
    return p;
}

void tdaw_plugin_destroy (tdaw_plugin* p)
{
    if (p == nullptr) return;
    p->host->live.removeFirstMatchingValue (p);
    delete p;
}

void tdaw_plugin_set_change_callback (tdaw_plugin* p, tdaw_change_cb cb, void* ctx)
{
    if (p == nullptr) return;
    p->cb = cb; p->cbCtx = ctx;
}

int32_t tdaw_plugin_prepare (tdaw_plugin* p, double sr, int32_t maxBlock, int32_t numIn, int32_t numOut, int32_t offline)
{
    if (p == nullptr) return TDAW_E_ARG;
    auto& i = *p->inst;
    i.enableAllBuses();
    if (numIn > 0 || numOut > 0)
    {
        auto layout = i.getBusesLayout();
        if (numIn > 0 && layout.inputBuses.size() > 0)
            layout.inputBuses.getReference (0) = AudioChannelSet::canonicalChannelSet (numIn);
        if (numOut > 0 && layout.outputBuses.size() > 0)
            layout.outputBuses.getReference (0) = AudioChannelSet::canonicalChannelSet (numOut);
        i.setBusesLayout (layout);   // keep the plugin's own layout if it refuses
    }
    i.setNonRealtime (offline != 0);
    i.setRateAndBufferSizeDetails (sr, maxBlock);
    i.prepareToPlay (sr, maxBlock);
    return TDAW_OK;
}

void tdaw_plugin_release (tdaw_plugin* p) { if (p) p->inst->releaseResources(); }
int32_t tdaw_plugin_num_inputs (tdaw_plugin* p)  { return p ? p->inst->getTotalNumInputChannels()  : 0; }
int32_t tdaw_plugin_num_outputs (tdaw_plugin* p) { return p ? p->inst->getTotalNumOutputChannels() : 0; }
int32_t tdaw_plugin_latency_samples (tdaw_plugin* p) { return p ? p->inst->getLatencySamples() : 0; }
double  tdaw_plugin_tail_seconds (tdaw_plugin* p)    { return p ? p->inst->getTailLengthSeconds() : 0.0; }

void tdaw_plugin_process (tdaw_plugin* p, float* const* ch, int32_t numCh, int32_t numFrames,
                          const tdaw_midi_event* ev, int32_t numEv)
{
    if (p == nullptr || ch == nullptr) return;
    AudioBuffer<float> buf (ch, numCh, numFrames);   // refers to caller memory, no copy/alloc (<=32 ch)
    p->midi.clear();
    for (int32_t e = 0; e < numEv; ++e)
        p->midi.addEvent (ev[e].bytes, ev[e].size, ev[e].frame);
    p->inst->processBlock (buf, p->midi);
}

float tdaw_plugin_param_get_rt (tdaw_plugin* p, int32_t idx)
{
    if (p == nullptr) return 0.0f;
    auto* prm = p->inst->getHostedParameter (idx);
    return prm != nullptr ? prm->getValue() : 0.0f;
}

void tdaw_plugin_param_set_rt (tdaw_plugin* p, int32_t idx, float v)
{
    if (p == nullptr) return;
    if (auto* prm = p->inst->getHostedParameter (idx))
        prm->setValue (v);
}

int32_t tdaw_plugin_num_params (tdaw_plugin* p) { return p ? p->inst->getParameters().size() : 0; }

int32_t tdaw_plugin_param_info (tdaw_plugin* p, int32_t idx, tdaw_param_info* o)
{
    if (p == nullptr || o == nullptr) return TDAW_E_ARG;
    auto* prm = p->inst->getHostedParameter (idx);
    if (prm == nullptr) return TDAW_E_NOTFOUND;
    std::memset (o, 0, sizeof (*o));
    copyStr (o->name, sizeof (o->name), prm->getName (127));
    copyStr (o->label, sizeof (o->label), prm->getLabel());
    o->default_normalized = prm->getDefaultValue();
    o->num_steps = prm->getNumSteps();
    o->automatable = prm->isAutomatable() ? 1 : 0;
    return TDAW_OK;
}

int32_t tdaw_plugin_param_text (tdaw_plugin* p, int32_t idx, float v, char* out, int32_t len)
{
    if (p == nullptr || out == nullptr || len <= 0) return TDAW_E_ARG;
    auto* prm = p->inst->getHostedParameter (idx);
    if (prm == nullptr) return TDAW_E_NOTFOUND;
    copyStr (out, (size_t) len, prm->getText (v, len - 1));
    return TDAW_OK;
}

int32_t tdaw_plugin_get_state (tdaw_plugin* p, void* buf, int32_t cap)
{
    if (p == nullptr) return TDAW_E_ARG;
    MemoryBlock mb;
    p->inst->getStateInformation (mb);
    if (buf == nullptr) return (int32_t) mb.getSize();
    if ((int32_t) mb.getSize() > cap) return TDAW_E_SPACE;
    std::memcpy (buf, mb.getData(), mb.getSize());
    return (int32_t) mb.getSize();
}

int32_t tdaw_plugin_set_state (tdaw_plugin* p, const void* buf, int32_t size)
{
    if (p == nullptr || buf == nullptr || size < 0) return TDAW_E_ARG;
    p->inst->setStateInformation (buf, size);
    return TDAW_OK;
}

int32_t tdaw_plugin_has_editor (tdaw_plugin* p) { return p != nullptr && p->inst->hasEditor() ? 1 : 0; }

int32_t tdaw_editor_open (tdaw_plugin* p, void* parent, int32_t* w, int32_t* h)
{
   #if TDAW_WITH_EDITOR
    if (p == nullptr || parent == nullptr) return TDAW_E_ARG;
    if (p->editor == nullptr)
        p->editor.reset (p->inst->createEditorAndMakeActive());
    if (p->editor == nullptr) return TDAW_E_LOAD;
    p->editor->setOpaque (true);
    p->editor->addToDesktop (0, parent);          // native child of our Zig-owned NSView/HWND
    p->editor->setVisible (true);
    if (w) *w = p->editor->getWidth();
    if (h) *h = p->editor->getHeight();
    return TDAW_OK;
   #else
    (void) p; (void) parent; (void) w; (void) h;
    return TDAW_E_FORMAT;
   #endif
}

void tdaw_editor_close (tdaw_plugin* p)
{
   #if TDAW_WITH_EDITOR
    if (p) p->editor.reset();
   #else
    (void) p;
   #endif
}

} // extern "C"

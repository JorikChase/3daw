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

#if JUCE_MAC
 #include <CoreFoundation/CoreFoundation.h>
 #include <AudioToolbox/AudioToolbox.h>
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
#if JUCE_MAC
// Minimal VST3 COM vtables (non-COM-compatible layout on macOS), enough to read class ids.
// JUCE only keeps a 32-bit hash of the class id; the project stores the full id (core.PluginRef).
struct V3ClassInfo { char cid[16]; int32_t cardinality; char category[32]; char name[64]; };
struct V3Factory
{
    virtual int32_t queryInterface (const char*, void**) = 0;
    virtual uint32_t addRef() = 0;
    virtual uint32_t release() = 0;
    virtual int32_t getFactoryInfo (void*) = 0;
    virtual int32_t countClasses() = 0;
    virtual int32_t getClassInfo (int32_t, V3ClassInfo*) = 0;
};

int juceHashForCid (const char* cid)   // = JUCE getHashForRange (getNormalisedTUID (cid))
{
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i)
    {
        auto* b = reinterpret_cast<const uint8_t*> (cid) + 4 * i;
        uint32_t l = ((uint32_t) b[0] << 24) | ((uint32_t) b[1] << 16) | ((uint32_t) b[2] << 8) | (uint32_t) b[3];
        v = v * 31 + l;
    }
    return (int) v;
}

void fillVst3Uids (const char* bundlePath, tdaw_plugin_desc* out, int n)
{
    auto url = CFURLCreateFromFileSystemRepresentation (nullptr, (const UInt8*) bundlePath, (CFIndex) std::strlen (bundlePath), true);
    if (url == nullptr) return;
    auto bundle = CFBundleCreate (nullptr, url);
    CFRelease (url);
    if (bundle == nullptr) return;
    if (CFBundleLoadExecutable (bundle))
    {
        using Entry = bool (*) (CFBundleRef);
        using Exit = bool (*)();
        using GetFactory = V3Factory* (*)();
        auto entry = (Entry) CFBundleGetFunctionPointerForName (bundle, CFSTR ("bundleEntry"));
        auto exitFn = (Exit) CFBundleGetFunctionPointerForName (bundle, CFSTR ("bundleExit"));
        auto getFactory = (GetFactory) CFBundleGetFunctionPointerForName (bundle, CFSTR ("GetPluginFactory"));
        if (getFactory != nullptr && (entry == nullptr || entry (bundle)))
        {
            if (auto* f = getFactory())
            {
                for (int32_t i = 0, cnt = f->countClasses(); i < cnt; ++i)
                {
                    V3ClassInfo ci {};
                    if (f->getClassInfo (i, &ci) != 0) continue;
                    const int h = juceHashForCid (ci.cid);
                    for (int k = 0; k < n; ++k)
                        if (out[k].uid == h)
                            for (int j = 0; j < 16; ++j)
                                std::snprintf (out[k].format_uid + 2 * j, 3, "%02X", (unsigned) (uint8_t) ci.cid[j]);
                }
                f->release();
            }
            if (exitFn != nullptr && entry != nullptr) exitFn();
        }
    }
    CFRelease (bundle);
}
#endif
} // namespace

struct tdaw_host
{
    // Must outlive every plugin; sets up the message manager on this (main) thread.
    std::unique_ptr<ScopedJuceInitialiser_GUI> init = std::make_unique<ScopedJuceInitialiser_GUI>();
    AudioPluginFormatManager formats;
    Array<tdaw_plugin*> live;

    tdaw_host()
    {
       #if TDAW_WITH_EDITOR
        addDefaultFormatsToManager (formats);          // GUI-capable formats: instances can create editors
       #else
        addHeadlessDefaultFormatsToManager (formats);
       #endif
    }

    AudioPluginFormat* get (tdaw_format f)
    {
        const char* want = f == TDAW_FORMAT_VST3 ? "VST3" : f == TDAW_FORMAT_AU ? "AudioUnit" : "";
        for (auto* fmt : formats.getFormats())
            if (fmt->getName() == want) return fmt;
        return nullptr;
    }
};

namespace { thread_local bool tlHostSet = false; }   // our own setValue calls: not a touch

struct tdaw_plugin;
static bool auRange (tdaw_plugin* p, int idx, float& mn, float& mx);

struct tdaw_plugin : private AudioProcessorListener
#if TDAW_WITH_EDITOR
                   , public ComponentListener
#endif
{
    tdaw_touch_cb touchCb = nullptr;
    void* touchCtx = nullptr;
    std::atomic<int32_t> resized { 0 };
    std::atomic<int32_t> resizedW { 0 }, resizedH { 0 };
    bool hostSizing = false;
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
    void audioProcessorParameterChanged (AudioProcessor*, int idx, float v) override
    {
        if (! tlHostSet && touchCb != nullptr) touchCb (touchCtx, idx, v, 1);
    }
    void audioProcessorParameterChangeGestureBegin (AudioProcessor*, int idx) override { gesture (idx, 0); }
    void audioProcessorParameterChangeGestureEnd (AudioProcessor*, int idx) override { gesture (idx, 2); }
    void gesture (int idx, int32_t phase)
    {
        if (tlHostSet || touchCb == nullptr) return;
        auto* prm = inst->getHostedParameter (idx);
        touchCb (touchCtx, idx, prm != nullptr ? prm->getValue() : 0.0f, phase);
    }
   #if TDAW_WITH_EDITOR
    void componentMovedOrResized (Component& c, bool, bool wasResized) override
    {
        if (! wasResized || hostSizing) return;
        resizedW = c.getWidth(); resizedH = c.getHeight();
        resized = 1;
    }
   #endif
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
   #if JUCE_MAC
    if (f == TDAW_FORMAT_VST3 && n > 0) fillVst3Uids (fileOrId, out, n);
   #endif
    return found.isEmpty() ? TDAW_E_NOTFOUND : n;
}

int32_t tdaw_list (tdaw_host* h, tdaw_format f, char* buf, int32_t cap)
{
    if (h == nullptr) return TDAW_E_ARG;
    auto* fmt = h->get (f);
    if (fmt == nullptr) return TDAW_E_FORMAT;
    StringArray ids;
    try { ids = fmt->searchPathsForPlugins (fmt->getDefaultLocationsToSearch(), true, false); }
    catch (...) { return TDAW_E_LOAD; }
    auto joined = ids.joinIntoString ("\n");
    auto need = (int32_t) std::strlen (joined.toRawUTF8()) + 1;
    if (buf != nullptr && cap >= need) copyStr (buf, (size_t) cap, joined);
    return need;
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
    juce::AudioBuffer<float> buf (ch, numCh, numFrames);   // refers to caller memory, no copy/alloc (<=32 ch)
    p->midi.clear();
    for (int32_t e = 0; e < numEv; ++e)
        p->midi.addEvent (ev[e].bytes, ev[e].size, ev[e].frame);
    p->inst->processBlock (buf, p->midi);
}

void tdaw_plugin_process_events (tdaw_plugin* p, float* const* ch, int32_t numCh, int32_t numFrames,
                                 const tdaw_midi_event* ev, int32_t numEv,
                                 const tdaw_param_event* pe, int32_t numPe)
{
    if (p == nullptr || ch == nullptr) return;
    const auto& params = p->inst->getParameters();
    int32_t e = 0, m = 0, start = 0;
    while (start < numFrames)
    {
        // apply every event due at `start`, then run up to the next event frame
        tlHostSet = true;
        while (e < numPe && pe[e].frame <= start)
        {
            if (pe[e].index >= 0 && pe[e].index < params.size())
                params.getUnchecked (pe[e].index)->setValue (pe[e].normalized);
            ++e;
        }
        tlHostSet = false;
        int32_t end = numFrames;
        if (e < numPe && pe[e].frame < end) end = pe[e].frame;
        juce::AudioBuffer<float> buf (ch, numCh, start, end - start);   // view into caller memory
        p->midi.clear();
        while (m < numEv && ev[m].frame < end)
        {
            p->midi.addEvent (ev[m].bytes, ev[m].size, jmax (0, ev[m].frame - start));
            ++m;
        }
        p->inst->processBlock (buf, p->midi);
        start = end;
    }
}

void tdaw_plugin_set_touch_callback (tdaw_plugin* p, tdaw_touch_cb cb, void* ctx)
{
    if (p == nullptr) return;
    p->touchCb = cb; p->touchCtx = ctx;
}

void tdaw_plugin_param_gesture (tdaw_plugin* p, int32_t idx, float v)
{
    if (p == nullptr) return;
    if (auto* prm = p->inst->getHostedParameter (idx))
    {
        prm->beginChangeGesture();
        prm->setValueNotifyingHost (v);
        prm->endChangeGesture();
    }
}

int32_t tdaw_plugin_param_from_text (tdaw_plugin* p, int32_t idx, const char* text, float* out)
{
    if (p == nullptr || text == nullptr || out == nullptr) return TDAW_E_ARG;
    auto* prm = p->inst->getHostedParameter (idx);
    if (prm == nullptr) return TDAW_E_NOTFOUND;
    auto t = String::fromUTF8 (text);
    float v = prm->getValueForText (t);
    float mn, mx;
    if (auRange (p, idx, mn, mx))
    {
        // JUCE's AU parameter falls back to parsing a *plain* number when the AU has no
        // ValueFromString: accept its result only if it renders back to the same number.
        const bool consistent = v >= 0.0f && v <= 1.0f
                             && std::abs (prm->getText (v, 64).getFloatValue() - t.getFloatValue()) <= 1e-3f * jmax (1.0f, std::abs (t.getFloatValue()));
        if (! consistent) v = jlimit (0.0f, 1.0f, (t.getFloatValue() - mn) / (mx - mn));
    }
    *out = v;
    return TDAW_OK;
}

static bool auRange (tdaw_plugin* p, int idx, float& mn, float& mx)
{
   #if JUCE_MAC
    if (p == nullptr || p->inst->getPluginDescription().pluginFormatName != "AudioUnit") return false;
    auto* client = p->inst->getAudioUnitClient();
    if (client == nullptr) return false;
    auto au = (AudioUnit) client->getAudioUnitHandle();
    auto* prm = p->inst->getHostedParameter (idx);
    if (au == nullptr || prm == nullptr) return false;
    auto pid = prm->getParameterID();
    if (! pid.containsOnly ("0123456789")) return false;
    AudioUnitParameterInfo info {};
    UInt32 sz = sizeof (info);
    if (AudioUnitGetProperty (au, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global,
                              (AudioUnitElement) pid.getLargeIntValue(), &info, &sz) != noErr) return false;
    mn = info.minValue; mx = info.maxValue;
    return mx > mn;
   #else
    (void) p; (void) idx; (void) mn; (void) mx;
    return false;
   #endif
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
    {
        tlHostSet = true;
        prm->setValue (v);
        tlHostSet = false;
    }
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
    auto pid = prm->getParameterID();
    o->id = pid.isNotEmpty() && pid.containsOnly ("0123456789") ? (uint32_t) pid.getLargeIntValue() : (uint32_t) idx;
    o->plain_min = 0.0f; o->plain_max = 1.0f;
    float mn, mx;
    if (auRange (p, idx, mn, mx)) { o->plain_min = mn; o->plain_max = mx; }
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
    p->editor->setTopLeftPosition (0, 0);
    p->editor->addToDesktop (0, parent);          // native child of our Zig-owned NSView/HWND
    p->editor->addComponentListener (p);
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
    if (p && p->editor) { p->editor->removeComponentListener (p); p->editor.reset(); }
   #else
    (void) p;
   #endif
}

int32_t tdaw_editor_set_size (tdaw_plugin* p, int32_t w, int32_t h, int32_t* ow, int32_t* oh)
{
   #if TDAW_WITH_EDITOR
    if (p == nullptr || p->editor == nullptr) return TDAW_E_ARG;
    p->hostSizing = true;
    if (p->editor->isResizable()) p->editor->setSize (w, h);
    p->hostSizing = false;
    if (ow) *ow = p->editor->getWidth();
    if (oh) *oh = p->editor->getHeight();
    return TDAW_OK;
   #else
    (void) p; (void) w; (void) h; (void) ow; (void) oh;
    return TDAW_E_FORMAT;
   #endif
}

int32_t tdaw_editor_take_resize (tdaw_plugin* p, int32_t* w, int32_t* h)
{
    if (p == nullptr || p->resized.exchange (0) == 0) return 0;
    if (w) *w = p->resizedW;
    if (h) *h = p->resizedH;
    return 1;
}

} // extern "C"

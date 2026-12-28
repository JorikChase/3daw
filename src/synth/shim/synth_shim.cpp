// 3DAW (AGPL-3.0-or-later): C ABI around Surge XT's engine (GPL-3.0-or-later). See synth_shim.h.
#include "synth_shim.h"

#include "SurgeSynthesizer.h"
#include "SurgeMemoryPools.h"
#include "SurgeStorage.h"
#include "sst/plugininfra/cpufeatures.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>

static_assert(TDAW_SYNTH_BLOCK == BLOCK_SIZE, "engine block size");

namespace
{
struct Layer : SurgeSynthesizer::PluginLayer
{
    void surgeParameterUpdated(const SurgeSynthesizer::ID &, float) override {}
    void surgeMacroUpdated(long, float) override {}
};

constexpr int max_routes = 64;
struct Route
{
    ModulationRouting *r{nullptr};
    int dst{-1};
};
} // namespace

/// The engine's code draws random numbers from C's `rand` (renamed `tdaw_rand` by build_part.zig) and
/// from a static generator in the Eurorack code: both process-wide, the first seeded with the time. Here
/// they are per engine, so a sound depends on its notes only: same live, offline and beside others.
struct Rand
{
    uint32_t c{1}, word{0x21};
};
static thread_local Rand *rand_now = nullptr;
static thread_local Rand rand_none;

struct UseRand
{
    Rand *before;
    explicit UseRand(Rand &r) : before(rand_now) { rand_now = &r; }
    ~UseRand() { rand_now = before; }
};

extern "C" int tdaw_rand(void)
{
    Rand &r = rand_now ? *rand_now : rand_none;
    r.c = (uint32_t)((uint64_t)r.c * 48271u % 2147483647u);
    return (int)(r.c % ((uint32_t)RAND_MAX + 1u));
}
extern "C" void tdaw_srand(unsigned) {}
extern "C" uint32_t *tdaw_rand_word(void) { return rand_now ? &rand_now->word : &rand_none.word; }

struct tdaw_synth
{
    Rand rnd;
    Layer layer;
    std::unique_ptr<SurgeSynthesizer> s;
    Route routes[max_routes];
    bool mpe{false};

    Parameter *param(int id) const
    {
        auto &pp = s->storage.getPatch().param_ptr;
        return id >= 0 && id < (int)pp.size() ? pp[id] : nullptr;
    }
};

/// Effects and macros jump to the current parameters instead of gliding from the defaults.
static void snap(SurgeSynthesizer &s)
{
    auto &p = s.storage.getPatch();
    p.copy_globaldata(p.globaldata);
    for (int i = 0; i < n_scenes; ++i)
        p.copy_scenedata(p.scenedata[i], p.scenedataOrig[i], i);
    for (auto &f : s.fx)
        if (f)
            f->init();
    for (int i = 0; i < n_customcontrollers; ++i)
    {
        auto *m = static_cast<ControllerModulationSource *>(p.scene[0].modsources[ms_ctrl1 + i]);
        m->init(m->target[0]);
    }
}

extern "C" {

tdaw_synth *tdaw_synth_create(double fs)
{
    try
    {
        auto t = std::make_unique<tdaw_synth>();
        UseRand use(t->rnd);
        t->s = std::make_unique<SurgeSynthesizer>(&t->layer, SurgeStorage::skipPatchLoadDataPathSentinel);
        auto &s = *t->s;
        s.setSamplerate((float)fs);
        s.storage.getPatch().init_default_values();
        // the start patch queues a wavetable per oscillator: load them now, not in the first block (where
        // that would allocate, and replace the tables 3DAW hands over)
        s.storage.perform_queued_wtloads();
        // routing lists never grow on the audio thread
        auto &p = s.storage.getPatch();
        p.modulation_global.reserve(max_routes);
        for (auto &sc : p.scene)
        {
            sc.modulation_scene.reserve(max_routes);
            sc.modulation_voice.reserve(max_routes);
        }
        // 3DAW's mixer has the headroom; the engine's own output clipper stays at +18 dBFS
        s.storage.hardclipMode = SurgeStorage::HARDCLIP_TO_18DBFS;
        for (auto &m : s.storage.sceneHardclipMode)
            m = SurgeStorage::HARDCLIP_TO_18DBFS;
        tdaw_synth_seed(t.get(), 1);
        return t.release();
    }
    catch (...)
    {
        return nullptr;
    }
}

void tdaw_synth_destroy(tdaw_synth *t) { delete t; }

int tdaw_synth_param_count(void) { return n_total_params; }

void tdaw_synth_param(tdaw_synth *t, int id, tdaw_param_info *o)
{
    std::memset(o, 0, sizeof *o);
    auto *p = t->param(id);
    if (!p)
        return;
    o->id = id;
    o->scene = p->scene;
    o->group = p->ctrlgroup;
    o->entry = p->ctrlgroup_entry;
    o->valtype = p->valtype;
    o->ctrltype = p->ctrltype;
    o->modulatable = p->modulateable && p->valtype == vt_float;
    o->per_voice = p->per_voice_processing;
    o->can_sync = p->can_temposync();
    o->bipolar = p->is_bipolar();
    if (p->valtype == vt_float)
    {
        o->min = p->val_min.f;
        o->max = p->val_max.f;
        o->def = p->val.f; // the value now: a type's own start values, not the generic default
    }
    else if (p->valtype == vt_int)
    {
        o->min = (float)p->val_min.i;
        o->max = (float)p->val_max.i;
        o->def = (float)p->val.i;
    }
    else
    {
        o->max = 1;
        o->def = p->val.b ? 1.f : 0.f;
    }
    std::snprintf(o->name, sizeof o->name, "%s", p->get_name());
    std::snprintf(o->storage, sizeof o->storage, "%s", p->get_storage_name());
}

void tdaw_synth_param_text(tdaw_synth *t, int id, float v, char *out, int cap)
{
    auto *p = t->param(id);
    if (!p)
        return;
    const auto keep = p->val;
    tdaw_synth_set(t, id, v);
    std::snprintf(out, cap, "%s", p->get_display().c_str());
    p->val = keep;
}

void tdaw_synth_osc_type(tdaw_synth *t, int scene, int osc, int type)
{
    UseRand use(t->rnd);
    auto &o = t->s->storage.getPatch().scene[scene & 1].osc[std::clamp(osc, 0, n_oscs - 1)];
    o.queue_type = std::clamp(type, 0, n_osc_types - 1);
    t->s->loadOscalgos();
}

void tdaw_synth_fx_type(tdaw_synth *t, int slot, int type)
{
    UseRand use(t->rnd);
    if (slot < 0 || slot >= n_fx_slots)
        return;
    auto &s = *t->s;
    s.fxsync[slot].type.val.i = std::clamp(type, 0, n_fx_types - 1);
    s.fx_reload[slot] = true;
    s.loadFx(true, false); // this slot only: spawns it with its own parameter types and defaults
}

bool tdaw_synth_wavetable(tdaw_synth *t, int scene, int osc, const float *data, int frames, int size)
{
    UseRand use(t->rnd);
    if (frames < 1 || frames >= max_subtables || size < 2 || size > max_wtable_size)
        return false;
    auto &o = t->s->storage.getPatch().scene[scene & 1].osc[std::clamp(osc, 0, n_oscs - 1)];
    wt_header wh{};
    std::memcpy(wh.tag, "vawt", 4);
    wh.n_samples = (unsigned)size;
    wh.n_tables = (unsigned short)frames;
    wh.flags = 0;
    return o.wt.BuildWT(const_cast<float *>(data), wh, false);
}

bool tdaw_synth_route(tdaw_synth *t, int slot, int src, int index, int src_scene, int dst)
{
    UseRand use(t->rnd);
    if (slot < 0 || slot >= max_routes || src <= 0 || src >= n_modsources || !t->param(dst))
        return false;
    auto &s = *t->s;
    const auto ms = (modsources)src;
    if (!s.isValidModulation(dst, ms))
        return false;
    if (s.getModRouting(dst, ms, src_scene, index))
        return false; // one depth per (source, target)
    if (!s.setModDepth01(dst, ms, src_scene, index, 1.f))
        return false;
    // the lists were reserved in `create`, so these pointers stay valid
    t->routes[slot].r = s.getModRouting(dst, ms, src_scene, index);
    t->routes[slot].dst = dst;
    if (t->routes[slot].r)
        t->routes[slot].r->depth = 0;
    return t->routes[slot].r != nullptr;
}

void tdaw_synth_curve(tdaw_synth *t, int scene, int lfo, float (*eval)(const void *, double), const void *curve)
{
    if (scene < 0 || scene >= n_scenes || lfo < 0 || lfo >= n_lfos)
        return;
    auto &m = t->s->storage.getPatch().msegs[scene][lfo];
    m.editMode = MSEGStorage::LFO; // one cycle = phase 0..1
    m.tdawEval = eval;
    m.tdawCurve = curve;
}

void tdaw_synth_seal(tdaw_synth *t)
{
    UseRand use(t->rnd);
    auto &s = *t->s;
    snap(s);
    // enough string / twist voices for every voice up front: the pools never grow while playing
    auto &pools = *s.storage.memoryPools;
    int n_string = 0, n_twist = 0;
    for (auto &sc : s.storage.getPatch().scene)
        for (auto &o : sc.osc)
        {
            n_string += o.type.val.i == ot_string;
            n_twist += o.type.val.i == ot_twist;
        }
    if (n_string)
        pools.stringDelayLines.setupPoolToSize(n_string * 2 * (MAX_VOICES + 4), s.storage.sinctable);
    if (n_twist)
        pools.twistStates.setupPoolToSize(n_twist * (MAX_VOICES + 4));
    s.audio_processing_active = true;
}

// ---------------------------------------------------------------- realtime

// The engine has an on/off beside some parameters. 3DAW has none: a cut at the open end of its range
// is off (no filter, no CPU), so is an amount of 0; everything else is on.
static void activate(Parameter *p)
{
    if (!p->can_deactivate())
        return;
    switch (p->ctrltype)
    {
    case ct_freq_hpf:
    case ct_freq_audible_deactivatable_hp:
        p->deactivated = p->val.f <= p->val_min.f + 0.01f;
        break;
    case ct_percent_deactivatable: // low-pass gate response, tape degrade: 0 = off
    case ct_rotarydrive:
        p->deactivated = p->val.f <= 0.001f;
        break;
    case ct_freq_audible_deactivatable:
    case ct_freq_audible_deactivatable_lp:
        p->deactivated = p->val.f >= p->val_max.f - 0.01f;
        break;
    default:
        p->deactivated = false;
        break;
    }
}

void tdaw_synth_set(tdaw_synth *t, int id, float v)
{
    UseRand use(t->rnd);
    auto *p = t->param(id);
    if (!p || !std::isfinite(v))
        return;
    if (p->valtype == vt_float)
    {
        p->val.f = std::clamp(v, p->val_min.f, p->val_max.f);
        activate(p);
    }
    else if (p->valtype == vt_int)
    {
        const int i = std::clamp((int)std::lround(v), p->val_min.i, p->val_max.i);
        if (i == p->val.i)
            return;
        p->val.i = i;
        switch (p->ctrltype)
        {
        case ct_filtertype:
        case ct_filtersubtype:
        case ct_wstype:
        case ct_fbconfig:
            t->s->switch_toggled_queued = true;
            break;
        // these let sounding notes go at the next block, so only when there are any: a note that starts
        // in the same block as the change must live
        case ct_scenemode:
            if (t->s->voices[0].empty() && t->s->voices[1].empty())
                break;
            t->s->release_if_latched[0] = t->s->release_if_latched[1] = true;
            break;
        case ct_polymode:
        {
            const int sc = (p->scene - 1) & 1;
            if (t->s->voices[sc].empty())
                break;
            t->s->release_if_latched[sc] = t->s->release_anyway[sc] = true;
            break;
        }
        default:
            break;
        }
        // a subtype beyond what this filter has would index past the engine's tables
        if (p->ctrltype == ct_filtertype || p->ctrltype == ct_filtersubtype)
            for (auto &f : t->s->storage.getPatch().scene[(p->scene - 1) & 1].filterunit)
            {
                int n = sst::filters::fut_subcount[f.type.val.i];
                if (f.type.val.i == sst::filters::fut_cytomic_svf)
                    n = sst::filters::st_cytomic_allpass + 1;
                f.subtype.val.i = std::clamp(f.subtype.val.i, 0, std::max(0, n - 1));
            }
    }
    else
    {
        const bool on = v >= 0.5f;
        if (on == p->val.b)
            return;
        p->val.b = on;
        if (p->ctrltype == ct_bool_mute || p->ctrltype == ct_bool_solo)
            t->s->switch_toggled_queued = true;
        if (p->ctrltype == ct_bool_relative_switch)
            t->s->storage.getPatch().scene[(p->scene - 1) & 1].filterunit[1].cutoff.set_type(on ? ct_freq_mod : ct_freq_audible_with_tunability);
    }
}

void tdaw_synth_set01(tdaw_synth *t, int id, float v)
{
    auto *p = t->param(id);
    if (!p || !std::isfinite(v))
        return;
    v = std::clamp(v, 0.f, 1.f);
    if (p->valtype == vt_float)
        v = p->val_min.f + v * (p->val_max.f - p->val_min.f);
    else if (p->valtype == vt_int)
        v = (float)p->val_min.i + v * (float)(p->val_max.i - p->val_min.i);
    if (p->ctrltype != ct_none)
        tdaw_synth_set(t, id, v);
}

void tdaw_synth_sync(tdaw_synth *t, int id, bool on)
{
    UseRand use(t->rnd);
    if (auto *p = t->param(id))
        if (p->can_temposync())
            p->temposync = on;
}

void tdaw_synth_route_depth(tdaw_synth *t, int slot, float d)
{
    UseRand use(t->rnd);
    if (slot < 0 || slot >= max_routes || !t->routes[slot].r)
        return;
    t->routes[slot].r->depth = t->param(t->routes[slot].dst)->set_modulation_f01(std::clamp(d, -1.f, 1.f));
}

void tdaw_synth_macro(tdaw_synth *t, int i, float v)
{
    UseRand use(t->rnd);
    if (i >= 0 && i < n_customcontrollers)
        t->s->setMacroParameter01(i, std::clamp(v, 0.f, 1.f));
}

void tdaw_synth_mpe(tdaw_synth *t, bool on)
{
    UseRand use(t->rnd);
    t->mpe = on;
    t->s->mpeEnabled = on;
}

void tdaw_synth_seed(tdaw_synth *t, uint32_t seed)
{
    UseRand use(t->rnd);
    auto &st = t->s->storage;
    st.rngGen.g.seed(seed % 2147483646u + 1u);
    t->rnd.c = (seed ^ 0x5bd1e995u) % 2147483646u + 1u;
    t->rnd.word = seed * 2654435761u + 0x21u;
    for (int sc = 0; sc < n_scenes; ++sc)
        for (int m : {ms_random_bipolar, ms_random_unipolar})
            if (auto *r = static_cast<RandomModulationSource *>(st.getPatch().scene[sc].modsources[m]))
            {
                r->gen.seed((seed ^ (0x9E37u * (unsigned)(m + sc * 7))) % 2147483646u + 1u);
                r->norm.reset();
            }
}

void tdaw_synth_note_on(tdaw_synth *t, int ch, int key, float vel, int id)
{
    UseRand use(t->rnd);
    const int v = std::clamp((int)std::lround(vel * 127.f), 1, 127);
    t->s->playNote((char)(ch & 15), (char)std::clamp(key, 0, 127), (char)v, 0, id);
}

void tdaw_synth_note_off(tdaw_synth *t, int ch, int key, float vel, int id)
{
    UseRand use(t->rnd);
    t->s->releaseNote((char)(ch & 15), (char)std::clamp(key, 0, 127), (char)std::clamp((int)std::lround(vel * 127.f), 0, 127), id);
}

void tdaw_synth_expr(tdaw_synth *t, int kind, int ch, int key, int id, float v)
{
    UseRand use(t->rnd);
    if (!std::isfinite(v))
        return;
    SurgeVoice::NoteExpressionType k;
    switch (kind)
    {
    case 0:
        k = SurgeVoice::VOLUME;
        break;
    case 1:
        k = SurgeVoice::PAN;
        break;
    case 2:
        k = SurgeVoice::PITCH;
        break;
    case 5:
        k = SurgeVoice::TIMBRE;
        break;
    case 6:
        k = SurgeVoice::PRESSURE;
        break;
    default:
        return;
    }
    t->s->setNoteExpression(k, id, (int16_t)key, id >= 0 ? -1 : (int16_t)ch, v);
}

void tdaw_synth_midi(tdaw_synth *t, uint8_t status, uint8_t a, uint8_t b)
{
    UseRand use(t->rnd);
    const char ch = (char)(status & 15);
    a &= 127;
    b &= 127;
    switch (status & 0xF0)
    {
    case 0x80:
        t->s->releaseNote(ch, (char)a, (char)b);
        break;
    case 0x90:
        if (b)
            t->s->playNote(ch, (char)a, (char)b, 0);
        else
            t->s->releaseNote(ch, (char)a, 0);
        break;
    case 0xA0:
        t->s->polyAftertouch(ch, a, b);
        break;
    case 0xB0:
        if (a < 120) // channel mode messages: `reset` and note offs from the caller
            t->s->channelController(ch, a, b);
        break;
    case 0xD0:
        t->s->channelAftertouch(ch, a);
        break;
    case 0xE0:
        t->s->pitchBend(ch, ((int)b << 7 | a) - 8192);
        break;
    default:
        break;
    }
}

void tdaw_synth_reset(tdaw_synth *t)
{
    UseRand use(t->rnd);
    t->s->stopSound();
    t->s->masterfade = 1.f;
    tdaw_synth_seed(t, 1);
    snap(*t->s);
}

int tdaw_synth_voices(const tdaw_synth *t) { return t->s->storage.activeVoiceCount; }

void tdaw_synth_block(tdaw_synth *t, double ppq, double bpm, bool playing, float *l, float *r)
{
    UseRand use(t->rnd);
    // denormals off, whatever the calling thread's mode: the same bits live and offline
    sst::plugininfra::cpufeatures::FPUStateGuard fpu;
    auto &s = *t->s;
    s.time_data.ppqPos = ppq;
    s.time_data.tempo = bpm > 0 ? bpm : 120;
    s.time_data.isPlaying = playing;
    s.process();
    std::memcpy(l, s.output[0], sizeof(float) * BLOCK_SIZE);
    std::memcpy(r, s.output[1], sizeof(float) * BLOCK_SIZE);
}

float tdaw_synth_source(const tdaw_synth *t, int scene, int src)
{
    if (src <= 0 || src >= n_modsources)
        return 0;
    auto &s = *t->s;
    scene &= 1;
    if (!s.voices[scene].empty())
    {
        auto *v = s.voices[scene].back();
        if (src < (int)n_modsources && v->modsources[src])
            return v->modsources[src]->get_output(0);
    }
    auto *m = s.storage.getPatch().scene[scene].modsources[src];
    return m ? m->get_output(0) : 0.f;
}
}

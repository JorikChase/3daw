// SPDX-License-Identifier: AGPL-3.0-or-later
// Thin C ABI over Audacity classes. Every entry point catches C++ exceptions.
#include "au3shim.h"
#include "CompressorProcessor.h"
#include "StaffPad/TimeAndPitch.h"
#include <cmath>
#include <memory>

struct au3_compressor { std::unique_ptr<CompressorProcessor> proc; };
struct au3_timepitch  { std::unique_ptr<staffpad::TimeAndPitch> tp; };

extern "C" {

au3_compressor* au3_compressor_create(int sr, int ch, int max_block, const au3_compressor_params* p) try {
    CompressorSettings s;
    s.thresholdDb = p->threshold_db; s.makeupGainDb = p->makeup_db; s.kneeWidthDb = p->knee_db;
    s.compressionRatio = p->ratio; s.lookaheadMs = p->lookahead_ms;
    s.attackMs = p->attack_ms; s.releaseMs = p->release_ms;
    // Quirk (R2 finding): the constructor stores settings but does not push them into the
    // gain computer; Audacity's own CompressorInstance builds a default processor, then
    // calls ApplySettingsIfNeeded(), then Init(). Same order here.
    auto c = new au3_compressor{ std::make_unique<CompressorProcessor>() };
    c->proc->ApplySettingsIfNeeded(DynamicRangeProcessorSettings{ s });
    c->proc->Init(sr, ch, max_block);
    return c;
} catch (...) { return nullptr; }

int au3_compressor_process(au3_compressor* c, const float* const* in, float* const* out, int n) try {
    c->proc->Process(in, out, n); return 0;
} catch (...) { return -1; }

void au3_compressor_destroy(au3_compressor* c) { delete c; }

au3_timepitch* au3_timepitch_create(int sr, int ch, int max_block) try {
    // Same FFT-size rule Audacity uses (StaffPadTimeAndPitch.cpp, no formant preservation).
    const int fft = 1 << (12 + (int)std::round(std::log2(sr / 44100.)));
    auto t = new au3_timepitch{ std::make_unique<staffpad::TimeAndPitch>(fft, true) };
    t->tp->setup(ch, max_block);
    return t;
} catch (...) { return nullptr; }

void au3_timepitch_set(au3_timepitch* t, double ts, double pf) { t->tp->setTimeStretchAndPitchFactor(ts, pf); }
int  au3_timepitch_samples_to_next_hop(const au3_timepitch* t) { return t->tp->getSamplesToNextHop(); }
int  au3_timepitch_available(const au3_timepitch* t) { return t->tp->getNumAvailableOutputSamples(); }
int  au3_timepitch_feed(au3_timepitch* t, const float* const* in, int n) try { t->tp->feedAudio(in, n); return 0; } catch (...) { return -1; }
int  au3_timepitch_retrieve(au3_timepitch* t, float* const* out, int n) try { t->tp->retrieveAudio(out, n); return 0; } catch (...) { return -1; }
int  au3_timepitch_latency(const au3_timepitch* t) { return t->tp->getLatencySamples(); }
void au3_timepitch_destroy(au3_timepitch* t) { delete t; }

}

// A raw LV2 binary for the host tests: a gain (control, latency, worker, state) and a MIDI-atom instrument.
// The Turtle that describes it is written by the tests (lv2_host_test.cpp), so each test makes the bundle it needs.
//
// urn:caw:test:lv2#gain (and #needs, the same code under another URI): ports 0, 1 audio in; 2, 3 audio out; 4 "gain"
// (0..4); 5 "request" (an integer: a change schedules worker work whose response sets the trim to request / 100;
// request 99 instead maps a URI never mapped before and logs, from run(), for the real-time tests; a request of
// 1000 + n makes work() sleep n ms first, a slow disk load, then trim 0.25); 6 "latency" (an output reporting 16 frames).
// out = in * gain * trim. State: the trim, as one atom:Float; save() fails at trim 0.13 (request 13), restore() at
// 22050 Hz, and a save() given worker:schedule schedules request 75.
// urn:caw:test:lv2#synth: port 0 an atom:Sequence of MIDI; 1, 2 audio out. It plays a constant velocity / 127 while
// a note is held, from the event's frame: note off, velocity 0 or CC 123 stop it unless the sustain pedal (CC 64 at
// 64 or more) holds it, until the pedal is released; CC 120 (All Sound Off) stops it at once.
// The gain's code is also exported under a 300-byte URI (kLongUri): an id C.A.W refuses.
#include <lv2/atom/atom.h>
#include <lv2/atom/util.h>
#include <lv2/core/lv2.h>
#include <lv2/log/log.h>
#include <lv2/midi/midi.h>
#include <lv2/state/state.h>
#include <lv2/urid/urid.h>
#include <lv2/worker/worker.h>

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <string>
#include <thread>

#if defined(_WIN32)
#define CAW_FIXTURE_EXPORT extern "C" __declspec(dllexport)
#else
#define CAW_FIXTURE_EXPORT extern "C" __attribute__((visibility("default")))
#endif

namespace {

constexpr const char* kGainUri = "urn:caw:test:lv2#gain";
constexpr const char* kNeedsUri = "urn:caw:test:lv2#needs";
constexpr const char* kSynthUri = "urn:caw:test:lv2#synth";
constexpr const char* kTrimKey = "urn:caw:test:lv2#trim";

const void* feature(const LV2_Feature* const* features, const char* uri) {
    for (int i = 0; features && features[i]; ++i)
        if (std::strcmp(features[i]->URI, uri) == 0) return features[i]->data;
    return nullptr;
}

struct Gain {
    const float* in[2] = {nullptr, nullptr};
    float* out[2] = {nullptr, nullptr};
    const float* gain = nullptr;
    const float* request = nullptr;
    float* latency = nullptr;
    LV2_Worker_Schedule* schedule = nullptr;
    const LV2_URID_Map* map = nullptr;
    const LV2_Log_Log* log = nullptr;
    LV2_URID floatType = 0, trimKey = 0, note = 0;
    uint32_t mapped = 0;  // URIs mapped from run()
    double rate = 0.0;
    int32_t lastRequest = 0;
    float trim = 1.0f;
};

LV2_Handle gainInstantiate(const LV2_Descriptor*, double rate, const char*, const LV2_Feature* const* features) {
    auto* map = static_cast<const LV2_URID_Map*>(feature(features, LV2_URID__map));
    auto* schedule = static_cast<LV2_Worker_Schedule*>(const_cast<void*>(feature(features, LV2_WORKER__schedule)));
    if (!map || !schedule) return nullptr;
    auto* g = new (std::nothrow) Gain;
    if (!g) return nullptr;
    g->schedule = schedule;
    g->rate = rate;
    g->map = map;
    g->note = map->map(map->handle, LV2_LOG__Note);
    g->floatType = map->map(map->handle, LV2_ATOM__Float);
    g->trimKey = map->map(map->handle, kTrimKey);
    g->log = static_cast<const LV2_Log_Log*>(feature(features, LV2_LOG__log));
    if (auto* log = g->log) {
        const LV2_URID note = map->map(map->handle, LV2_LOG__Note);
        log->printf(log->handle, note, "gain fixture instantiated (%d)\n", 1);  // the host must swallow it
    }
    return g;
}

void gainConnect(LV2_Handle h, uint32_t port, void* data) {
    auto* g = static_cast<Gain*>(h);
    switch (port) {
        case 0: g->in[0] = static_cast<const float*>(data); break;
        case 1: g->in[1] = static_cast<const float*>(data); break;
        case 2: g->out[0] = static_cast<float*>(data); break;
        case 3: g->out[1] = static_cast<float*>(data); break;
        case 4: g->gain = static_cast<const float*>(data); break;
        case 5: g->request = static_cast<const float*>(data); break;
        case 6: g->latency = static_cast<float*>(data); break;
        default: break;
    }
}

void gainRun(LV2_Handle h, uint32_t frames) {
    auto* g = static_cast<Gain*>(h);
    const int32_t request = static_cast<int32_t>(*g->request);
    if (request != g->lastRequest) {
        g->lastRequest = request;
        if (request == 99) {
            // A new URI each time, mapped on the audio thread, and a log line (both must be real-time safe).
            char uri[64];
            std::snprintf(uri, sizeof uri, "urn:caw:test:lv2#from-run-%p-%u", static_cast<void*>(g), g->mapped++);
            if (g->map->map(g->map->handle, uri) != 0 && g->log) g->log->printf(g->log->handle, g->note, "mapped %s\n", uri);
        } else {
            g->schedule->schedule_work(g->schedule->handle, sizeof request, &request);
        }
    }
    const float k = *g->gain * g->trim;
    for (int c = 0; c < 2; ++c)
        for (uint32_t i = 0; i < frames; ++i) g->out[c][i] = g->in[c][i] * k;
    if (g->latency) *g->latency = 16.0f;
}

void gainCleanup(LV2_Handle h) { delete static_cast<Gain*>(h); }

LV2_Worker_Status gainWork(LV2_Handle, LV2_Worker_Respond_Function respond, LV2_Worker_Respond_Handle handle,
                           uint32_t size, const void* data) {
    if (size != sizeof(int32_t)) return LV2_WORKER_ERR_UNKNOWN;
    int32_t request;
    std::memcpy(&request, data, sizeof request);
    if (request > 1000) {  // a slow job: the time a disk load takes
        std::this_thread::sleep_for(std::chrono::milliseconds(request - 1000));
        request = 25;
    }
    const float trim = request == 0 ? 1.0f : static_cast<float>(request) / 100.0f;
    return respond(handle, sizeof trim, &trim);
}

LV2_Worker_Status gainResponse(LV2_Handle h, uint32_t size, const void* data) {
    if (size != sizeof(float)) return LV2_WORKER_ERR_UNKNOWN;
    std::memcpy(&static_cast<Gain*>(h)->trim, data, sizeof(float));
    return LV2_WORKER_SUCCESS;
}

LV2_State_Status gainSave(LV2_Handle h, LV2_State_Store_Function store, LV2_State_Handle handle, uint32_t,
                          const LV2_Feature* const* features) {
    auto* g = static_cast<Gain*>(h);
    // A worker scheduled from save() (which runs beside run()) would race run(): the host must not offer one here.
    if (auto* s = static_cast<const LV2_Worker_Schedule*>(feature(features, LV2_WORKER__schedule))) {
        const int32_t request = 75;
        s->schedule_work(s->handle, sizeof request, &request);
    }
    if (g->trim > 0.125f && g->trim < 0.135f) return LV2_STATE_ERR_UNKNOWN;  // trim 0.13 (request 13): save fails
    return store(handle, g->trimKey, &g->trim, sizeof g->trim, g->floatType,
                 LV2_STATE_IS_POD | LV2_STATE_IS_PORTABLE);
}

LV2_State_Status gainRestore(LV2_Handle h, LV2_State_Retrieve_Function retrieve, LV2_State_Handle handle, uint32_t,
                             const LV2_Feature* const*) {
    auto* g = static_cast<Gain*>(h);
    if (g->rate == 22050.0) return LV2_STATE_ERR_UNKNOWN;  // a rate it can't restore at (the host's carry tests)
    size_t size = 0;
    uint32_t type = 0, flags = 0;
    const void* value = retrieve(handle, g->trimKey, &size, &type, &flags);
    if (!value || size != sizeof(float) || type != g->floatType) return LV2_STATE_ERR_NO_PROPERTY;
    std::memcpy(&g->trim, value, sizeof(float));
    return LV2_STATE_SUCCESS;
}

const LV2_Worker_Interface kWorker{gainWork, gainResponse, nullptr};
const LV2_State_Interface kState{gainSave, gainRestore};

const void* gainExtension(const char* uri) {
    if (std::strcmp(uri, LV2_WORKER__interface) == 0) return &kWorker;
    if (std::strcmp(uri, LV2_STATE__interface) == 0) return &kState;
    return nullptr;
}

struct Synth {
    const LV2_Atom_Sequence* events = nullptr;
    float* out[2] = {nullptr, nullptr};
    LV2_URID midiEvent = 0;
    int key = -1;
    float level = 0.0f;
    bool sustain = false, released = false;  // the pedal down; the held key let go while it was
};

LV2_Handle synthInstantiate(const LV2_Descriptor*, double, const char*, const LV2_Feature* const* features) {
    auto* map = static_cast<const LV2_URID_Map*>(feature(features, LV2_URID__map));
    if (!map) return nullptr;
    auto* s = new (std::nothrow) Synth;
    if (!s) return nullptr;
    s->midiEvent = map->map(map->handle, LV2_MIDI__MidiEvent);
    return s;
}

void synthConnect(LV2_Handle h, uint32_t port, void* data) {
    auto* s = static_cast<Synth*>(h);
    if (port == 0) s->events = static_cast<const LV2_Atom_Sequence*>(data);
    else if (port == 1 || port == 2) s->out[port - 1] = static_cast<float*>(data);
}

void synthRun(LV2_Handle h, uint32_t frames) {
    auto* s = static_cast<Synth*>(h);
    uint32_t at = 0;
    auto fill = [&](uint32_t until) {
        for (; at < until && at < frames; ++at) s->out[0][at] = s->out[1][at] = s->level;
    };
    LV2_ATOM_SEQUENCE_FOREACH(s->events, ev) {
        if (ev->body.type != s->midiEvent || ev->body.size < 3) continue;
        fill(static_cast<uint32_t>(ev->time.frames));
        const auto* m = reinterpret_cast<const uint8_t*>(ev + 1);
        const uint8_t status = m[0] & 0xF0;
        auto release = [&] {
            if (s->sustain) {
                s->released = s->key >= 0;
                return;
            }
            s->key = -1;
            s->level = 0.0f;
        };
        if (status == LV2_MIDI_MSG_NOTE_ON && m[2] > 0) {
            s->key = m[1];
            s->level = static_cast<float>(m[2]) / 127.0f;
            s->released = false;
        } else if ((status == LV2_MIDI_MSG_NOTE_OFF || status == LV2_MIDI_MSG_NOTE_ON) && m[1] == s->key) {
            release();
        } else if (status == LV2_MIDI_MSG_CONTROLLER && m[1] == LV2_MIDI_CTL_ALL_NOTES_OFF) {
            release();
        } else if (status == LV2_MIDI_MSG_CONTROLLER && m[1] == LV2_MIDI_CTL_SUSTAIN) {
            s->sustain = m[2] >= 64;
            if (!s->sustain && s->released) {
                s->key = -1;
                s->level = 0.0f;
                s->released = false;
            }
        } else if (status == LV2_MIDI_MSG_CONTROLLER && m[1] == LV2_MIDI_CTL_ALL_SOUNDS_OFF) {
            s->key = -1;
            s->level = 0.0f;
            s->released = false;
        }
    }
    fill(frames);
}

void synthCleanup(LV2_Handle h) { delete static_cast<Synth*>(h); }

const void* noExtension(const char*) { return nullptr; }

const std::string kLongUri = "urn:caw:test:lv2#long-" + std::string(300 - 22, 'x');

const LV2_Descriptor kDescriptors[4] = {
    {kGainUri, gainInstantiate, gainConnect, nullptr, gainRun, nullptr, gainCleanup, gainExtension},
    {kSynthUri, synthInstantiate, synthConnect, nullptr, synthRun, nullptr, synthCleanup, noExtension},
    {kNeedsUri, gainInstantiate, gainConnect, nullptr, gainRun, nullptr, gainCleanup, gainExtension},
    {kLongUri.c_str(), gainInstantiate, gainConnect, nullptr, gainRun, nullptr, gainCleanup, gainExtension},
};

}  // namespace

CAW_FIXTURE_EXPORT const LV2_Descriptor* lv2_descriptor(uint32_t index) {
    return index < 4 ? &kDescriptors[index] : nullptr;
}

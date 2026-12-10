// A raw CLAP test bundle for the plug-in loader, with ids outside org.caw.: a gain with parameters, state and a settable latency, and an inverter (or, built with CAW_LOADER_FIXTURE_DELAY, a stateful delay).
#include <clap/clap.h>

#include <atomic>
#include <cstdlib>
#include <cstring>

namespace {

const char* const kEffect[] = {CLAP_PLUGIN_FEATURE_AUDIO_EFFECT, nullptr};
#if defined(CAW_LOADER_FIXTURE_RESERVED)
// The reserved variant: the gain's id is in C.A.W's namespace in another case, and making it aborts the process
// (the loader must refuse the file before it makes any instance).
#define CAW_LOADER_GAIN_ID "ORG.CAW.loader.gain"
#else
#define CAW_LOADER_GAIN_ID "org.example.caw-loader.gain"
#endif
const clap_plugin_descriptor_t kGain = {CLAP_VERSION_INIT, CAW_LOADER_GAIN_ID, "Loader gain",
                                        "C.A.W tests", "", "", "", "1", "", kEffect};
const clap_plugin_descriptor_t kInvert = {CLAP_VERSION_INIT, "org.example.caw-loader.invert", "Loader invert",
                                          "C.A.W tests", "", "", "", "1", "", kEffect};

constexpr clap_id kGainParam = 7;     // 0..4, default 1: the output is the input times this
constexpr clap_id kLatencyParam = 9;  // 0..4096 frames, stepped: the latency the plug-in reports (not applied)

struct Plugin {
    clap_plugin_t plugin;
    const clap_host_t* host;
    const clap_host_latency_t* hostLatency = nullptr;
    bool invert = false;
    std::atomic<double> gain{1.0};
    std::atomic<double> latencyParam{0.0};
    std::atomic<uint32_t> latency{0};  // what get() reports; changed on the main thread only
};

Plugin* self(const clap_plugin_t* p) { return static_cast<Plugin*>(p->plugin_data); }

void apply(Plugin* s, const clap_input_events_t* in) {
    if (!in) return;
    const uint32_t n = in->size(in);
    for (uint32_t i = 0; i < n; ++i) {
        const clap_event_header_t* h = in->get(in, i);
        if (!h || h->space_id != CLAP_CORE_EVENT_SPACE_ID || h->type != CLAP_EVENT_PARAM_VALUE) continue;
        const auto* e = reinterpret_cast<const clap_event_param_value_t*>(h);
        if (e->param_id == kGainParam) s->gain.store(e->value);
        if (e->param_id == kLatencyParam) s->latencyParam.store(e->value);
    }
    // A new latency is reported from the main thread (clap/ext/latency.h): ask for a callback there.
    if (static_cast<uint32_t>(s->latencyParam.load()) != s->latency.load()) s->host->request_callback(s->host);
}

bool CLAP_ABI init(const clap_plugin_t* p) {
    Plugin* s = self(p);
    s->hostLatency = static_cast<const clap_host_latency_t*>(s->host->get_extension(s->host, CLAP_EXT_LATENCY));
    return true;
}
void CLAP_ABI destroy(const clap_plugin_t* p) { delete self(p); }
bool CLAP_ABI activate(const clap_plugin_t*, double, uint32_t, uint32_t) { return true; }
void CLAP_ABI deactivate(const clap_plugin_t*) {}
bool CLAP_ABI start(const clap_plugin_t*) { return true; }
void CLAP_ABI stop(const clap_plugin_t*) {}
void CLAP_ABI reset(const clap_plugin_t*) {}
clap_process_status CLAP_ABI process(const clap_plugin_t* p, const clap_process_t* proc) {
    Plugin* s = self(p);
    apply(s, proc->in_events);
    if (proc->audio_outputs_count < 1 || proc->audio_outputs[0].channel_count < 2) return CLAP_PROCESS_ERROR;
    const float g = s->invert ? -1.0f : static_cast<float>(s->gain.load());
    for (uint32_t c = 0; c < 2; ++c) {
        const float* in = proc->audio_inputs_count > 0 && proc->audio_inputs[0].channel_count > c
                              ? proc->audio_inputs[0].data32[c]
                              : nullptr;
        float* out = proc->audio_outputs[0].data32[c];
        for (uint32_t i = 0; i < proc->frames_count; ++i) out[i] = in ? g * in[i] : 0.0f;
    }
    return CLAP_PROCESS_CONTINUE;
}
void CLAP_ABI onMainThread(const clap_plugin_t* p) {
    Plugin* s = self(p);
    const auto wanted = static_cast<uint32_t>(s->latencyParam.load());
    if (wanted != s->latency.load()) {
        s->latency.store(wanted);
        if (s->hostLatency) s->hostLatency->changed(s->host);
    }
}

uint32_t CLAP_ABI portsCount(const clap_plugin_t*, bool) { return 1; }
bool CLAP_ABI portsGet(const clap_plugin_t*, uint32_t index, bool input, clap_audio_port_info_t* info) {
    if (index != 0) return false;
    info->id = 0;
    std::strcpy(info->name, input ? "in" : "out");
    info->flags = CLAP_AUDIO_PORT_IS_MAIN;
    info->channel_count = 2;
    info->port_type = CLAP_PORT_STEREO;
    info->in_place_pair = CLAP_INVALID_ID;
    return true;
}
const clap_plugin_audio_ports_t kPorts = {portsCount, portsGet};

uint32_t CLAP_ABI paramsCount(const clap_plugin_t*) { return 2; }
bool CLAP_ABI paramsInfo(const clap_plugin_t*, uint32_t index, clap_param_info_t* info) {
    if (index > 1) return false;
    std::memset(info, 0, sizeof(*info));
    info->id = index == 0 ? kGainParam : kLatencyParam;
    info->flags = CLAP_PARAM_IS_AUTOMATABLE | (index == 1 ? CLAP_PARAM_IS_STEPPED : 0u);
    std::strcpy(info->name, index == 0 ? "Gain" : "Latency");
    info->min_value = 0.0;
    info->max_value = index == 0 ? 4.0 : 4096.0;
    info->default_value = index == 0 ? 1.0 : 0.0;
    return true;
}
bool CLAP_ABI paramsValue(const clap_plugin_t* p, clap_id id, double* value) {
    if (id == kGainParam) *value = self(p)->gain.load();
    else if (id == kLatencyParam) *value = self(p)->latencyParam.load();
    else return false;
    return true;
}
bool CLAP_ABI paramsToText(const clap_plugin_t*, clap_id, double, char* out, uint32_t size) {
    if (size) out[0] = '\0';
    return false;
}
bool CLAP_ABI paramsFromText(const clap_plugin_t*, clap_id, const char*, double*) { return false; }
void CLAP_ABI paramsFlush(const clap_plugin_t* p, const clap_input_events_t* in, const clap_output_events_t*) {
    apply(self(p), in);
}
const clap_plugin_params_t kParams = {paramsCount, paramsInfo, paramsValue, paramsToText, paramsFromText, paramsFlush};

// State: the two parameter values, 16 bytes.
bool CLAP_ABI stateSave(const clap_plugin_t* p, const clap_ostream_t* stream) {
    const double v[2] = {self(p)->gain.load(), self(p)->latencyParam.load()};
    return stream->write(stream, v, sizeof(v)) == static_cast<int64_t>(sizeof(v));
}
bool CLAP_ABI stateLoad(const clap_plugin_t* p, const clap_istream_t* stream) {
    double v[2] = {};
    if (stream->read(stream, v, sizeof(v)) != static_cast<int64_t>(sizeof(v))) return false;
    if (!(v[0] >= 0.0 && v[0] <= 4.0) || !(v[1] >= 0.0 && v[1] <= 4096.0)) return false;
    self(p)->gain.store(v[0]);
    self(p)->latencyParam.store(v[1]);
    return true;
}
const clap_plugin_state_t kState = {stateSave, stateLoad};

uint32_t CLAP_ABI latencyGet(const clap_plugin_t* p) { return self(p)->latency.load(); }
const clap_plugin_latency_t kLatency = {latencyGet};

const void* CLAP_ABI extension(const clap_plugin_t* p, const char* id) {
    if (std::strcmp(id, CLAP_EXT_AUDIO_PORTS) == 0) return &kPorts;
    if (self(p)->invert) return nullptr;
    if (std::strcmp(id, CLAP_EXT_PARAMS) == 0) return &kParams;
    if (std::strcmp(id, CLAP_EXT_STATE) == 0) return &kState;
    if (std::strcmp(id, CLAP_EXT_LATENCY) == 0) return &kLatency;
    return nullptr;
}

const clap_plugin_t* make(const clap_host_t* host, const clap_plugin_descriptor_t* desc, bool invert) {
    Plugin* s = new Plugin{};
    s->host = host;
    s->invert = invert;
    s->plugin = {desc, s, init, destroy, activate, deactivate, start, stop, reset, process, extension, onMainThread};
    return &s->plugin;
}

#if defined(CAW_LOADER_FIXTURE_DELAY)
// The delay variant's one plug-in: a delay of D frames (its state, not a parameter; it reports D as its latency, so
// a compensated render lines it up), a one-pole low-pass (state carried across blocks) and a gain (parameter 7,
// 0..4) applied from each value event's own frame, so a change mid-block lands where it was sent.
const clap_plugin_descriptor_t kDelay = {CLAP_VERSION_INIT, "org.example.caw-loader.delay", "Loader delay",
                                         "C.A.W tests", "", "", "", "1", "", kEffect};
constexpr uint32_t kMaxDelay = 4096;

struct Delay {
    clap_plugin_t plugin;
    const clap_host_t* host;
    const clap_host_latency_t* hostLatency = nullptr;
    std::atomic<uint32_t> delay{0};    // set by a state load (main thread), read by process
    std::atomic<uint32_t> latency{0};  // reported; follows delay on the main thread
    std::atomic<uint32_t> rounds{0};   // main-thread callbacks still to ask for before the latency follows (state)
    double gain = 1.0;                 // audio thread
    float buffer[2][kMaxDelay + 1] = {};
    uint32_t write = 0;
    float lp[2] = {};
};
Delay* delaySelf(const clap_plugin_t* p) { return static_cast<Delay*>(p->plugin_data); }

bool CLAP_ABI delayInit(const clap_plugin_t* p) {
    Delay* s = delaySelf(p);
    s->hostLatency = static_cast<const clap_host_latency_t*>(s->host->get_extension(s->host, CLAP_EXT_LATENCY));
    return true;
}
void CLAP_ABI delayDestroy(const clap_plugin_t* p) { delete delaySelf(p); }
void CLAP_ABI delayReset(const clap_plugin_t* p) {
    Delay* s = delaySelf(p);
    std::memset(s->buffer, 0, sizeof(s->buffer));
    s->lp[0] = s->lp[1] = 0.0f;
}
clap_process_status CLAP_ABI delayProcess(const clap_plugin_t* p, const clap_process_t* proc) {
    Delay* s = delaySelf(p);
    if (proc->audio_outputs_count < 1 || proc->audio_outputs[0].channel_count < 2) return CLAP_PROCESS_ERROR;
    const uint32_t d = s->delay.load();
    const clap_input_events_t* in = proc->in_events;
    const uint32_t eventCount = in ? in->size(in) : 0;
    uint32_t next = 0;
    for (uint32_t i = 0; i < proc->frames_count; ++i) {
        for (; next < eventCount; ++next) {
            const clap_event_header_t* h = in->get(in, next);
            if (!h || h->time > i) break;
            if (h->space_id != CLAP_CORE_EVENT_SPACE_ID || h->type != CLAP_EVENT_PARAM_VALUE) continue;
            const auto* e = reinterpret_cast<const clap_event_param_value_t*>(h);
            if (e->param_id == kGainParam) s->gain = e->value;
        }
        const uint32_t read = (s->write + kMaxDelay + 1 - d) % (kMaxDelay + 1);
        for (uint32_t c = 0; c < 2; ++c) {
            const float x = proc->audio_inputs_count > 0 && proc->audio_inputs[0].channel_count > c
                                ? proc->audio_inputs[0].data32[c][i]
                                : 0.0f;
            s->buffer[c][s->write] = x;
            const float delayed = s->buffer[c][read];
            s->lp[c] += 0.2f * (delayed - s->lp[c]);
            proc->audio_outputs[0].data32[c][i] = static_cast<float>(s->gain) * s->lp[c];
        }
        s->write = (s->write + 1) % (kMaxDelay + 1);
    }
    for (; next < eventCount; ++next) {
        const clap_event_header_t* h = in->get(in, next);
        if (h && h->space_id == CLAP_CORE_EVENT_SPACE_ID && h->type == CLAP_EVENT_PARAM_VALUE &&
            reinterpret_cast<const clap_event_param_value_t*>(h)->param_id == kGainParam)
            s->gain = reinterpret_cast<const clap_event_param_value_t*>(h)->value;
    }
    return CLAP_PROCESS_CONTINUE;
}
void CLAP_ABI delayOnMainThread(const clap_plugin_t* p) {
    Delay* s = delaySelf(p);
    if (const uint32_t r = s->rounds.load(); r > 0) {  // a deferred report: one more callback first
        s->rounds.store(r - 1);
        s->host->request_callback(s->host);
        return;
    }
    if (s->delay.load() != s->latency.load()) {
        s->latency.store(s->delay.load());
        if (s->hostLatency) s->hostLatency->changed(s->host);
    }
}
uint32_t CLAP_ABI delayParamsCount(const clap_plugin_t*) { return 1; }
bool CLAP_ABI delayParamsInfo(const clap_plugin_t*, uint32_t index, clap_param_info_t* info) {
    if (index != 0) return false;
    std::memset(info, 0, sizeof(*info));
    info->id = kGainParam;
    info->flags = CLAP_PARAM_IS_AUTOMATABLE;
    std::strcpy(info->name, "Gain");
    info->max_value = 4.0;
    info->default_value = 1.0;
    return true;
}
bool CLAP_ABI delayParamsValue(const clap_plugin_t* p, clap_id id, double* value) {
    if (id != kGainParam) return false;
    *value = delaySelf(p)->gain;
    return true;
}
void CLAP_ABI delayParamsFlush(const clap_plugin_t* p, const clap_input_events_t* in, const clap_output_events_t*) {
    if (!in) return;
    for (uint32_t i = 0; i < in->size(in); ++i) {
        const clap_event_header_t* h = in->get(in, i);
        if (h && h->space_id == CLAP_CORE_EVENT_SPACE_ID && h->type == CLAP_EVENT_PARAM_VALUE &&
            reinterpret_cast<const clap_event_param_value_t*>(h)->param_id == kGainParam)
            delaySelf(p)->gain = reinterpret_cast<const clap_event_param_value_t*>(h)->value;
    }
}
const clap_plugin_params_t kDelayParams = {delayParamsCount, delayParamsInfo, delayParamsValue, paramsToText,
                                           paramsFromText, delayParamsFlush};
// State: the delay in frames, a little-endian u32, and optionally a second one: how many main-thread callbacks the
// plug-in asks for, one after another, before it reports the new latency (a plug-in that settles over several idle
// rounds; never saved). A new delay is reported as the latency from the main thread.
bool CLAP_ABI delayStateSave(const clap_plugin_t* p, const clap_ostream_t* stream) {
    const uint32_t d = delaySelf(p)->delay.load();
    return stream->write(stream, &d, sizeof d) == static_cast<int64_t>(sizeof d);
}
bool CLAP_ABI delayStateLoad(const clap_plugin_t* p, const clap_istream_t* stream) {
    uint32_t d = 0;
    if (stream->read(stream, &d, sizeof d) != static_cast<int64_t>(sizeof d) || d > kMaxDelay) return false;
    uint32_t rounds = 0;
    if (stream->read(stream, &rounds, sizeof rounds) != static_cast<int64_t>(sizeof rounds)) rounds = 0;
    Delay* s = delaySelf(p);
    s->delay.store(d);
    s->rounds.store(rounds);
    if (d != s->latency.load()) s->host->request_callback(s->host);
    return true;
}
const clap_plugin_state_t kDelayState = {delayStateSave, delayStateLoad};
uint32_t CLAP_ABI delayLatencyGet(const clap_plugin_t* p) { return delaySelf(p)->latency.load(); }
const clap_plugin_latency_t kDelayLatency = {delayLatencyGet};
const void* CLAP_ABI delayExtension(const clap_plugin_t*, const char* id) {
    if (std::strcmp(id, CLAP_EXT_AUDIO_PORTS) == 0) return &kPorts;
    if (std::strcmp(id, CLAP_EXT_PARAMS) == 0) return &kDelayParams;
    if (std::strcmp(id, CLAP_EXT_STATE) == 0) return &kDelayState;
    if (std::strcmp(id, CLAP_EXT_LATENCY) == 0) return &kDelayLatency;
    return nullptr;
}

uint32_t CLAP_ABI factoryCount(const clap_plugin_factory_t*) { return 1; }
const clap_plugin_descriptor_t* CLAP_ABI factoryDescriptor(const clap_plugin_factory_t*, uint32_t index) {
    return index == 0 ? &kDelay : nullptr;
}
const clap_plugin_t* CLAP_ABI factoryCreate(const clap_plugin_factory_t*, const clap_host_t* host, const char* id) {
    if (std::strcmp(id, kDelay.id) != 0) return nullptr;
    Delay* s = new Delay{};
    s->host = host;
    s->plugin = {&kDelay, s, delayInit, delayDestroy, activate, deactivate, start, stop, delayReset, delayProcess,
                 delayExtension, delayOnMainThread};
    return &s->plugin;
}
#else
uint32_t CLAP_ABI factoryCount(const clap_plugin_factory_t*) { return 2; }
const clap_plugin_descriptor_t* CLAP_ABI factoryDescriptor(const clap_plugin_factory_t*, uint32_t index) {
    return index == 0 ? &kGain : index == 1 ? &kInvert : nullptr;
}
const clap_plugin_t* CLAP_ABI factoryCreate(const clap_plugin_factory_t*, const clap_host_t* host, const char* id) {
#if defined(CAW_LOADER_FIXTURE_RESERVED)
    if (id) std::abort();
#endif
    if (!std::strcmp(id, kGain.id)) return make(host, &kGain, false);
    if (!std::strcmp(id, kInvert.id)) return make(host, &kInvert, true);
    return nullptr;
}
#endif
const clap_plugin_factory_t kFactory = {factoryCount, factoryDescriptor, factoryCreate};

bool CLAP_ABI entryInit(const char*) { return true; }
void CLAP_ABI entryDeinit() {}
const void* CLAP_ABI entryFactory(const char* id) {
    return std::strcmp(id, CLAP_PLUGIN_FACTORY_ID) == 0 ? &kFactory : nullptr;
}

}  // namespace

extern "C" CLAP_EXPORT const clap_plugin_entry_t clap_entry = {CLAP_VERSION_INIT, entryInit, entryDeinit, entryFactory};

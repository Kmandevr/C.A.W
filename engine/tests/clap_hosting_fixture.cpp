// A raw CLAP test bundle for the hosting adapter: a plug-in that flips flush-to-zero and logs from process, one with a missing function, a descriptor without an id.
#include <clap/clap.h>

#include <cstring>

#include "fp_environment.h"

namespace {

const char* const kFeatures[] = {CLAP_PLUGIN_FEATURE_UTILITY, nullptr};
const clap_plugin_descriptor_t kFlip = {CLAP_VERSION_INIT, "org.caw.tests.hosting.fpflip", "FP flip", "C.A.W tests",
                                        "", "", "", "1", "", kFeatures};
const clap_plugin_descriptor_t kBroken = {CLAP_VERSION_INIT, "org.caw.tests.hosting.broken", "Broken", "C.A.W tests",
                                          "", "", "", "1", "", kFeatures};
const clap_plugin_descriptor_t kNoId = {CLAP_VERSION_INIT, nullptr, "No id", "", "", "", "", "1", "", kFeatures};

struct Flip {
    clap_plugin_t plugin;
    const clap_host_t* host;
    const clap_host_log_t* log = nullptr;
    const clap_host_thread_check_t* threads = nullptr;
};

Flip* self(const clap_plugin_t* p) { return static_cast<Flip*>(p->plugin_data); }

bool CLAP_ABI flipInit(const clap_plugin_t* p) {
    Flip* s = self(p);
    s->log = static_cast<const clap_host_log_t*>(s->host->get_extension(s->host, CLAP_EXT_LOG));
    s->threads = static_cast<const clap_host_thread_check_t*>(s->host->get_extension(s->host, CLAP_EXT_THREAD_CHECK));
    if (s->log) s->log->log(s->host, CLAP_LOG_INFO, "init on the main thread");
    return true;
}
void CLAP_ABI flipDestroy(const clap_plugin_t* p) { delete self(p); }
bool CLAP_ABI flipActivate(const clap_plugin_t* p, double, uint32_t, uint32_t) {
    Flip* s = self(p);
    if (s->log) s->log->log(s->host, CLAP_LOG_INFO, "activate");  // main thread: reaches the sink
    return true;
}
void CLAP_ABI flipDeactivate(const clap_plugin_t*) {}
bool CLAP_ABI flipStart(const clap_plugin_t*) { return true; }
void CLAP_ABI flipStop(const clap_plugin_t*) {}
void CLAP_ABI flipReset(const clap_plugin_t*) {}
// Turns flush-to-zero on and leaves it on (as a careless plug-in does); left: 1 when it is on now, right: whether
// the host says this is the audio thread. Logs from the audio thread, which the host must drop.
clap_process_status CLAP_ABI flipProcess(const clap_plugin_t* p, const clap_process_t* proc) {
    Flip* s = self(p);
    caw::hosting::writeFpControl(caw::hosting::readFpControl() | caw::hosting::kFpFlushToZeroBits);
    const bool flushing = (caw::hosting::readFpControl() & caw::hosting::kFpFlushToZeroBits) != 0;
    const bool audio = s->threads && s->threads->is_audio_thread(s->host);
    if (s->log) s->log->log(s->host, CLAP_LOG_WARNING, "from the audio thread");
    if (proc->audio_outputs_count < 1 || proc->audio_outputs[0].channel_count < 2) return CLAP_PROCESS_ERROR;
    for (uint32_t i = 0; i < proc->frames_count; ++i) {
        proc->audio_outputs[0].data32[0][i] = flushing ? 1.0f : 0.0f;
        proc->audio_outputs[0].data32[1][i] = audio ? 1.0f : 0.0f;
    }
    return CLAP_PROCESS_CONTINUE;
}
uint32_t CLAP_ABI portsCount(const clap_plugin_t*, bool input) { return input ? 0 : 1; }
bool CLAP_ABI portsGet(const clap_plugin_t*, uint32_t index, bool input, clap_audio_port_info_t* info) {
    if (input || index != 0) return false;
    info->id = 0;
    std::strcpy(info->name, "out");
    info->flags = CLAP_AUDIO_PORT_IS_MAIN;
    info->channel_count = 2;
    info->port_type = CLAP_PORT_STEREO;
    info->in_place_pair = CLAP_INVALID_ID;
    return true;
}
const clap_plugin_audio_ports_t kPorts = {portsCount, portsGet};
const void* CLAP_ABI flipExtension(const clap_plugin_t*, const char* id) {
    return std::strcmp(id, CLAP_EXT_AUDIO_PORTS) == 0 ? &kPorts : nullptr;
}
void CLAP_ABI flipMainThread(const clap_plugin_t*) {}

const clap_plugin_t* makeFlip(const clap_host_t* host, const clap_plugin_descriptor_t* desc, bool broken) {
    Flip* s = new Flip{};
    s->host = host;
    s->plugin = {desc,          s,           flipInit,      flipDestroy,   flipActivate, flipDeactivate,
                 flipStart,     flipStop,    flipReset,     broken ? nullptr : flipProcess,
                 flipExtension, flipMainThread};
    return &s->plugin;
}

uint32_t CLAP_ABI factoryCount(const clap_plugin_factory_t*) { return 3; }
const clap_plugin_descriptor_t* CLAP_ABI factoryDescriptor(const clap_plugin_factory_t*, uint32_t index) {
    return index == 0 ? &kFlip : index == 1 ? &kBroken : index == 2 ? &kNoId : nullptr;
}
const clap_plugin_t* CLAP_ABI factoryCreate(const clap_plugin_factory_t*, const clap_host_t* host, const char* id) {
    if (!std::strcmp(id, kFlip.id)) return makeFlip(host, &kFlip, false);
    if (!std::strcmp(id, kBroken.id)) return makeFlip(host, &kBroken, true);
    return nullptr;
}
const clap_plugin_factory_t kFactory = {factoryCount, factoryDescriptor, factoryCreate};

bool CLAP_ABI entryInit(const char*) { return true; }
void CLAP_ABI entryDeinit() {}
const void* CLAP_ABI entryFactory(const char* id) { return std::strcmp(id, CLAP_PLUGIN_FACTORY_ID) == 0 ? &kFactory : nullptr; }

}  // namespace

extern "C" CLAP_EXPORT const clap_plugin_entry_t clap_entry = {CLAP_VERSION_INIT, entryInit, entryDeinit, entryFactory};

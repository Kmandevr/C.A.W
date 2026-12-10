// What a CawEngine handle holds, shared by the core C API and the platform audio output.
#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "caw.h"  // CawRenderOptions (cawRenderLent), so the header stands alone (midi_out_android.cpp includes it first)
#include "engine.h"

// The Benchmark's live mode (capi_stress.cpp, API 27): what the device callback measured while a stress run listens.
// Preallocated by the run before it is installed; the callback only stores into it (no allocation, no lock).
struct CawStressStats {
    static constexpr int64_t kCoreEvery = 64;  // callbacks between reads of the callback's core
    explicit CawStressStats(size_t capacity) : loads(capacity), times(capacity), deviceIo(capacity), safety(capacity), frames(capacity) {}
    std::vector<float> loads;    // per callback: its share of its own budget
    std::vector<float> times;    // per callback: microseconds
    std::vector<float> deviceIo; // per callback: microseconds outside Engine::process (the FIFO, the input bridge)
    std::vector<float> safety;   // per callback: microseconds in the live output's safety stage (API 35)
    std::vector<int32_t> frames; // per callback: its size (devices may vary it)
    std::atomic<int64_t> written{0}, overBudget{0}, usedNs{0}, budgetNs{0}, framesSum{0}, deviceIoNs{0};
    std::atomic<int32_t> core{-1};  // the core the callback last ran on when read (-1: unknown)
    // Whether this callback should read its core: the first, then every kCoreEvery-th.
    bool coreDue() const noexcept { return written.load(std::memory_order_relaxed) % kCoreEvery == 0; }
    // `processNs`: of usedSeconds, the time in Engine::process; `safetyNs` the live output's mono check and
    // safety limiter (output_safety.h); the rest is the callback's device I/O.
    void record(double usedSeconds, double budgetSeconds, int32_t callbackFrames, int32_t cpu, int64_t processNs = -1,
                int64_t safetyNs = 0) noexcept {
        const int64_t at = written.load(std::memory_order_relaxed);
        const int64_t usedNs1 = static_cast<int64_t>(usedSeconds * 1e9);
        const int64_t outside = processNs < 0 ? 0 : usedNs1 > processNs ? usedNs1 - processNs : 0;
        const int64_t safe = safetyNs < 0 ? 0 : safetyNs < outside ? safetyNs : outside;
        const int64_t io = outside - safe;
        if (at < static_cast<int64_t>(loads.size())) {
            loads[static_cast<size_t>(at)] = static_cast<float>(budgetSeconds > 0 ? usedSeconds / budgetSeconds : 0.0);
            times[static_cast<size_t>(at)] = static_cast<float>(usedSeconds * 1e6);
            deviceIo[static_cast<size_t>(at)] = static_cast<float>(1e-3 * static_cast<double>(io));
            safety[static_cast<size_t>(at)] = static_cast<float>(1e-3 * static_cast<double>(safe));
            frames[static_cast<size_t>(at)] = callbackFrames;
        }
        deviceIoNs.fetch_add(io, std::memory_order_relaxed);
        if (usedSeconds > budgetSeconds) overBudget.fetch_add(1, std::memory_order_relaxed);
        usedNs.fetch_add(static_cast<int64_t>(usedSeconds * 1e9), std::memory_order_relaxed);
        budgetNs.fetch_add(static_cast<int64_t>(budgetSeconds * 1e9), std::memory_order_relaxed);
        framesSum.fetch_add(callbackFrames, std::memory_order_relaxed);
        if (cpu >= 0) core.store(cpu, std::memory_order_relaxed);
        written.store(at + 1, std::memory_order_release);
    }
};

namespace caw {
class PluginLoader;  // plugin_loader.h (CAW_PLUGIN_LOADER builds only)
}

struct CawEngine {
    std::unique_ptr<caw::Engine> engine;
    // API 57: third-party plug-ins, made with the engine where hosting is built (null elsewhere). After `engine`, so
    // it goes first; the plug-ins it registered stay with the engine's registry until it goes.
    std::shared_ptr<caw::PluginLoader> plugins;
    void* audio = nullptr;  // owned by engine/platform
    // The Benchmark's live mode: the device callback zeroes its output after process() (the run is silent), and
    // records into `stress` while it is set. Both are the stress run's own engine's, never the app's.
    std::atomic<bool> muteOutput{false};
    std::atomic<CawStressStats*> stress{nullptr};
    // The app is behind another (caw_audio_set_background), kept across device reopens: the device callback's
    // load stabilizer (load_stabilizer.h) does not run then.
    std::atomic<bool> behind{false};
    std::atomic<int32_t> thermal{0};  // caw_audio_set_thermal: CAW_PRESSURE_* (information only since 1.1.2)
    // The device buffer (caw_audio_set_buffer_mode): CAW_BUFFER_*, and whether the app is recording. Only the
    // control thread touches them, under engine/platform's device lock.
    int bufferMode = 0;
    bool recording = false;
    // The device's choice (caw_audio_configure): a playback device by the backend's id, else by name (both empty:
    // the default), a callback size (0: the buffer mode's) and CAW_AUDIO_* flags. Under the same lock.
    std::string deviceId;
    std::string deviceName;
    int periodFrames = 0;
    int audioFlags = 0;
    // The input (caw_audio_configure_input, API 18): duplex when enabled; a capture device by id, else by name
    // (both empty: the default), and how many channels. Under the same lock.
    bool inputEnabled = false;
    std::string inputId;
    std::string inputName;
    int inputChannels = 2;

    // API 58: what a render job borrows components from (worker_api.cpp *_with_engine): the engine while it lives,
    // null from the start of caw_engine_destroy. A job holds the gate, never the engine, so destroying the engine
    // never waits for a render (at most for one lend under the gate's lock).
    struct LendGate {
        std::mutex mutex;
        caw::Engine* engine = nullptr;
    };
    std::shared_ptr<LendGate> lendGate = std::make_shared<LendGate>();

    // Async control jobs retain the handle until their worker callback has finished.
    bool retainAsync() {
        std::lock_guard<std::mutex> lock(asyncMutex);
        if (destroying) return false;
        ++asyncJobs;
        return true;
    }
    void releaseAsync() {
        std::lock_guard<std::mutex> lock(asyncMutex);
        if (asyncJobs > 0 && --asyncJobs == 0) asyncDone.notify_all();
    }
    void waitAsync() {
        std::unique_lock<std::mutex> lock(asyncMutex);
        destroying = true;
        asyncDone.wait(lock, [this] { return asyncJobs == 0; });
    }

private:
    std::mutex asyncMutex;
    std::condition_variable asyncDone;
    uint32_t asyncJobs = 0;
    bool destroying = false;
};

// caw_render and caw_render_song with the live engine's loaded components lent to the render (API 58; worker_api.cpp's
// *_with_engine jobs). Null `lent`: exactly the plain calls.
int32_t cawRenderLent(const char* project_json, const CawRenderOptions* options, const char* out_path,
                      int32_t* progress, int32_t* cancel, char* error, int32_t error_len, const caw::LentComponents& lent);
char* cawRenderSongLent(const char* project_json, const char* request_json, int32_t* progress, int32_t* cancel,
                        const caw::LentComponents& lent);

// Underruns the running device has reported since it opened (AAudio's XRun count); -1 where the platform reports
// none or no device runs. engine/platform (audio_miniaudio.cpp, audio_none.cpp).
int32_t cawAudioXruns(CawEngine* e);

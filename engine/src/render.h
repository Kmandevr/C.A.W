// Offline renders for export: exact loops, free-length takes, trimmed one-shots and wavetables.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "module_registry.h"
#include "project.h"

namespace caw {

enum class ExportKind { Loop, Free, OneShot, Wavetable };

struct ExportOptions {
    ExportKind kind = ExportKind::Loop;
    int sampleRate = 48000;
    double seconds = 8.0;  // Free
    std::string target;    // OneShot: layer id. Wavetable: a layer with a C++ instrument, or a built-in instrument's id
    std::string param;     // Wavetable: the parameter swept across frames (empty = none)
    int frames = 64;       // Wavetable frame count
    // OneShot of a C++ instrument layer with no notes of its own (no pattern, clips or length): the note it plays.
    double note = 60, velocity = 1.0, noteSeconds = 0.5;  // MIDI pitch, 0..1, seconds held
    // The live engine's loaded components (Engine::lendLoadedComponents; API 58), borrowed by the render's Engine so a
    // project using them exports as it plays. Null: built-ins only.
    LentComponents components;
};

// Of what the live engine lent, only the components `project` names (a layer's components, instrument, note and MIDI
// components; the master's; the audition's; a modulator's): a render never gets one its project does not use. Null when
// none is left.
LentComponents lentNamedBy(const ProjectSpec& project, const LentComponents& lent);
// The error a render fails with when one of its loans was withdrawn mid-render (withdrawnLentId between chunks).
std::string withdrawnDuringRender(const std::string& id);

// Around an offline render's project build (setProjectOffline), on its thread: begin clears this thread's record of an
// Isolated host refused for the offline renders' cap (isolation::kMaxOfflineIsolatedHosts); explain appends to a failed
// build's error that the export hit that cap. No-ops without the isolated host.
void beginOfflineBuild() noexcept;
void explainOfflineBuildFailure(std::string& error);

// The most frames a WAV file holds at the widest format (stereo 32-bit float), whose sizes are 32-bit.
constexpr int64_t kMaxWavFrames = (0xFFFFFFFFll - 1024) / 8;

struct RenderResult {
    std::vector<float> samples;  // interleaved
    int channels = 2;
    int sampleRate = 48000;
    int64_t frames = 0;
    bool loop = false;
    std::string error;
};

constexpr int kWavetableFrame = 2048;

// The frame a step starts on, as the engine places it (Engine::play, loop exports and stem ranges; sample_time.h).
int64_t stepFrame(const ProjectSpec& p, int sr, int64_t steps);

// Every layer's pattern parses: false and a message naming the first that doesn't, so an export never silently drops
// a broken one.
bool checkExportModules(const ProjectSpec& p, std::string& error);

// progress gets 0..1000 and a non-zero cancel stops the render; both may be shared with another thread.
bool renderExport(const ProjectSpec& p, const ExportOptions& o, RenderResult& out, int32_t* progress = nullptr,
                  int32_t* cancel = nullptr);

// Renders straight to a WAV file (24-bit PCM, or 32-bit float when float32 or for a wavetable). Loop and free
// exports stream a chunk at a time, so memory doesn't grow with the song; the bytes equal encodeWav of
// renderExport. On failure or cancel no file is left behind.
bool renderExportToWav(const ProjectSpec& p, const ExportOptions& o, const std::string& path, bool float32,
                       std::string& error, int32_t* progress = nullptr, int32_t* cancel = nullptr);

}  // namespace caw

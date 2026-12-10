// An LV2 plug-in instance as an engine component: descriptor from the bundle's Turtle, host features, worker, state, blocks.
#pragma once

// The descriptor (from the Turtle model, no instance needed): id "lv2." + URI, the doap:name, role Instrument
// (lv2:InstrumentPlugin), Analyzer (lv2:AnalyserPlugin), Effect (an audio input) or Utility; a stereo audio input when
// the plug-in has an audio input, always a stereo output, and an event input "notes" when an atom:Sequence input
// supports midi:MidiEvent (then it runs through processPorts). Each control input becomes a parameter whose id is the
// port's lv2:symbol, in port order: its lv2:minimum, lv2:maximum and lv2:default (0, 1 and the minimum when absent;
// lv2:sampleRate bounds are fractions of the rate, the port gets the fraction times the rate), step 1 for lv2:integer,
// 0..1 in steps of 1 for lv2:toggled, and for lv2:enumeration with scale points a choice parameter over them (the
// port gets the chosen point's value). The parameter values are written into the control ports before every run()
// (block rate). latencyFrames is the lv2:reportsLatency (or lv2:designation lv2:latency) control output's value.
//
// Audio: every port is connected to a buffer of this processor's, so inputs never share memory with outputs
// (lv2:inPlaceBroken is always honoured). C.A.W's stereo input goes to the plug-in's first two audio inputs (one
// input: the mid, (L + R) / 2; more: silence); its first two audio outputs (one: copied to both) are C.A.W's output,
// NaN and Inf made 0. CV inputs read silence, CV and extra outputs go to scratch buffers; a port of another kind is
// connected to null when lv2:connectionOptional (create() refuses it otherwise). Atom inputs get an empty
// atom:Sequence each block, the MIDI one C.A.W's notes as MIDI 1.0 events at their frames (MIDI 2.0 values scaled
// down as the CLAP adapter does), and one supporting time:Position a time:Position object at frame 0 whenever the
// transport differs from what the last block's would have become. Atom outputs are reset to their capacity
// (rsz:minimumSize, at least 8 KiB, at most 1 MiB) before each run.
//
// Instances are made lazily: instantiate() needs the sample rate, so the first activate() makes the instance (with
// the options urid:map, urid:unmap, options:options (minBlockLength 1, maxBlockLength and nominalBlockLength the
// engine's block, sequenceSize, param:sampleRate), buf-size:boundedBlockLength, worker:schedule, log:log,
// state:mapPath and state:freePath), and an activate() at another rate or a larger block makes it again, its state
// carried over (saved, then restored into the new instance). State loaded before the first activate() is restored
// once the instance is made.
//
// Worker: during a live run() schedule_work copies the request into a lock-free ring (64 KiB) and posts the instance's
// worker thread (one per live instance with a worker:interface, started after activate and stopped and joined before
// deactivate, activate, restore and destruction; the post is a semaphore's, real-time safe, no lock). A work() still
// running 2 s after the stop (a plug-in stuck in it) fails closed, as the CLAP and VST3 gates do: the thread is
// detached, the instance abandoned (never called again: activate, restore and save refuse, its gate stays shut) and
// what the thread may touch (instance, library, rings, features) kept for the process's life. That thread
// calls work() for each request; its responses go through a second ring, delivered (work_response) before the next
// run(), then any made during it after it, then end_run: a live response arrives a block or more after its request,
// however slow work() is (a disk load runs on the instance's own thread, not the shared plug-in thread). Where no
// semaphore can be made (macOS) the plug-in thread's idle work (pluginIdle) does the requests instead. An offline
// render's instance (runOffline, before activate: no thread) does its work at once inside run() (the spec's
// free-wheeling), its responses delivered right after it in the same block, so an export does not depend on timing.
// A restore first finishes the work from before it (responses waiting, then requests waiting, straight to the
// plug-in), so none lands after the state just loaded.
// During instantiate (queued until it returns) and restore (the audio thread kept out) the work is done at once on the
// calling thread, its responses delivered at once; schedule_work from anywhere else (save(), which runs beside run(),
// is given no worker:schedule; a plug-in thread of its own) is refused. activate() of the same instance delivers the
// responses still waiting and does the requests still waiting, their responses straight to the plug-in (nothing is
// lost, nor memory a response hands over); an instance made again drops the old one's. Requests or responses past a
// ring's room fail (LV2_WORKER_ERR_NO_SPACE).
//
// State (state:interface): saved into C.A.W's own blob, version 1 ("CAWLV2S1", a count, then each property's key
// URI, type URI, flags and value bytes; POD values only, as the spec lets a host demand), restored from one with
// limits (at most kMaxLv2StateBytes and 4096-byte URIs), no Turtle. restore() runs with the audio thread kept out
// (ProcessGate: a block meanwhile is refused and played dry), since the spec puts it in the instantiation class;
// save() may run beside run(). A state the instance could not take (made again at another rate and the save, the
// instantiate or the restore failed) is kept (saveState returns it, and an instance made again carries it rather than
// the defaults it plays) until one restores. Every activate tries it again; while it fails, takeRestartProblem says so,
// and that changes made to the defaults instance are not saved. log:log messages are dropped and counted (never printed), on every thread.
// reset() (audio thread) sends Sustain off (CC 64 = 0), All Sound Off (CC 120) and All Notes Off (CC 123) on every
// channel before the next block's notes to a plug-in taking notes, else nothing: LV2 has no reset, and
// activate/deactivate may not run on the audio thread. The MIDI input's sequence holds kLv2EventCapacity notes and
// those 48 events; an event that would not fit whole is dropped (counted), never half-written.
//
// Threads: create, activate, deactivate, state, idle and destruction on the main thread; process(), processPorts()
// and reset() on the audio thread, real-time safe (every buffer made at activate; the URID map is lock-free).

#include <atomic>
#include <chrono>
#include <cstdint>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include <caw/module.hpp>

#include "hosted_instance.h"
#include "lv2_plugin.h"
#include "process_gate.h"

namespace caw::hosting {

inline constexpr std::size_t kMaxLv2StateBytes = 64u << 20;  // 64 MiB, as CLAP's
inline constexpr uint32_t kLv2EventCapacity = 4096;          // notes per block written into the MIDI sequence

class Lv2Processor final : public HostedInstance {
public:
    // An instance of the library's plug-in `uri` (no LV2 instance yet: see the top of this file). Null with `error`
    // naming why C.A.W can't run it (lv2Unsupported, an invalid descriptor).
    static std::unique_ptr<Lv2Processor> create(std::shared_ptr<Lv2Library> library, const std::string& uri,
                                                std::string& error);
    ~Lv2Processor() override;

    const ModuleDescriptor& descriptor() const noexcept override { return descriptor_; }
    bool usesProcessPorts() const noexcept override { return midiIn_ >= 0; }

    bool activate(double sampleRate, uint32_t maxFrames) noexcept override;
    void deactivate() noexcept override;
    void reset() noexcept override;

    using ModuleProcessor::process;
    bool process(const AudioProcessBlock& block) noexcept override;
    bool processPorts(const ProcessBlock& block) noexcept override;

    uint32_t stateVersion() const noexcept override { return 1; }
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override;
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override;

    // HostedInstance. LV2 has no restart: serviceRestart() does nothing. takeRestartProblem() names a state an
    // instance made again (another rate or block size) could not carry, or an instance that could not be made again.
    void pluginIdle() noexcept override;
    bool serviceRestart() noexcept override { return false; }
    std::string takeRestartProblem() override;
    uint32_t currentLatency() const noexcept override;
    bool refreshLatency() noexcept override;
    bool askedForMore() noexcept override;
    void runOffline() noexcept override { offline_.store(true, std::memory_order_release); }  // before activate

    // Tests: events that did not reach the plug-in, log messages dropped, worker requests or responses refused.
    uint64_t droppedNotes() const noexcept { return droppedNotes_.load(std::memory_order_relaxed); }
    uint64_t droppedLogs() const noexcept { return droppedLogs_.load(std::memory_order_relaxed); }
    uint64_t workerRefused() const noexcept;
    // Tests: how long stopWorker waits for a work() to return before abandoning the instance (2 s otherwise).
    void setWorkerStopLimitForTest(std::chrono::milliseconds limit) noexcept { workerStopLimit_ = limit; }
    bool abandoned() const noexcept { return abandoned_; }
    bool instantiated() const noexcept { return handle_ != nullptr; }

    struct Ring;   // lv2_processor.cpp
    struct WorkerThread;  // lv2_processor.cpp: the live worker's thread and its semaphore
    struct Param;  // lv2_processor.cpp
    struct Host;   // lv2_processor.cpp: the features' C callbacks

private:
    Lv2Processor() = default;
    bool instantiate(double sampleRate, uint32_t maxFrames) noexcept;
    void destroyInstance() noexcept;
    bool restoreBlob(const uint8_t* data, std::size_t size) noexcept;  // main thread, audio kept out by the caller
    bool saveBlob(std::vector<uint8_t>& out) const;
    void connectAll() noexcept;
    void deliverResponses() noexcept;
    void startWorker() noexcept;  // main thread: after activate, a live instance with a worker
    // Main thread: before deactivate, activate, restore and destruction; joined within workerStopLimit_, else the
    // instance abandoned (false).
    bool stopWorker() noexcept;
    void abandon() noexcept;
    void doRequests(std::vector<uint8_t>& message) noexcept;  // the worker's: work() for each request waiting
    void finishWork() noexcept;  // activate, same instance: responses and requests waiting delivered straight
    void dropWork() noexcept;    // the instance made again: its requests and responses dropped
    bool run(const float* const* in, float* const* out, uint32_t frames, const ParameterValue* parameters,
             uint32_t parameterCount, const EventInput* notes, const Transport* transport) noexcept;
    void writeSequence(int32_t port, const EventInput* notes, const Transport* transport, uint32_t frames) noexcept;

    std::shared_ptr<Lv2Library> library_;
    const lv2::Plugin* plugin_ = nullptr;
    const void* lv2_ = nullptr;  // const LV2_Descriptor*
    void* handle_ = nullptr;     // LV2_Handle
    std::unique_ptr<Host> host_;
    const void* worker_ = nullptr;  // const LV2_Worker_Interface*
    const void* state_ = nullptr;   // const LV2_State_Interface*

    ModuleDescriptor descriptor_;
    std::string id_;
    std::deque<std::string> strings_;
    std::deque<std::vector<std::string_view>> choices_;
    std::vector<PortDescriptor> ports_;
    std::vector<ParameterDescriptor> parameters_;
    std::vector<Param> params_;

    // Ports, by kind (port indices).
    std::vector<uint32_t> audioIns_, audioOuts_, cvIns_, cvOuts_, atomIns_, atomOuts_;
    int32_t midiIn_ = -1, positionIn_ = -1, latencyPort_ = -1;
    std::vector<float> controls_;                   // one per port (control ports' values)
    std::vector<std::vector<float>> audio_;         // one per port (audio and CV ports), maxFrames each
    std::vector<std::vector<uint64_t>> atoms_;      // one per port (atom ports), 8-byte aligned
    std::vector<float> silence_;

    double sampleRate_ = 0.0;           // the instance's
    uint32_t instanceFrames_ = 0;       // the block size the instance was made for
    uint32_t maxFrames_ = 0;            // activate's
    bool active_ = false;
    std::vector<uint8_t> pendingState_;  // loaded before the first instance; restored once it is made
    bool hasPendingState_ = false;

    std::unique_ptr<Ring> requests_, responses_;
    std::vector<uint8_t> audioScratch_;  // the audio thread's copy of one response
    std::vector<std::vector<uint8_t>> queued_;  // work scheduled during instantiate, done once it returns
    std::unique_ptr<WorkerThread> workerThread_;  // main thread's
    std::atomic<WorkerThread*> wake_{nullptr};    // the audio thread's view of it (null: none, or stopping)
    std::string restartProblem_;                  // main thread's (takeRestartProblem)
    std::chrono::milliseconds workerStopLimit_{2000};
    bool abandoned_ = false;  // its worker thread stuck in work(): never called again, never freed (stopWorker)
    std::atomic<bool> offline_{false};
    std::atomic<bool> worked_{false};
    std::atomic<uint32_t> latency_{0};
    std::atomic<bool> notesOff_{false};
    std::atomic<uint64_t> droppedNotes_{0}, droppedLogs_{0}, workerRefused_{0};
    // The last time:Position sent: the tempo, playing, bar length and the beat the next block would start at.
    double sentTempo_ = -1.0, nextBeat_ = 0.0;
    uint32_t sentBeatsPerBar_ = 0;
    bool sentPlaying_ = false, sentPosition_ = false;
    ProcessGate gate_;
};

}  // namespace caw::hosting

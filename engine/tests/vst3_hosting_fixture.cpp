// Test fixture for the VST3 hosting adapter: a raw VST3 module with a separate controller, IConnectionPoint messages, IMidiMapping and a process that flips flush-to-zero.
//
// Written on pluginterfaces alone (no public.sdk). Classes: "Fixture synth" (an instrument: one event input, a stereo
// output; its controller is a separate class), "Fixture controller" (a Component Controller Class, so not listed by
// the host), "Fixture refuser" (initialize fails) and "Fixture thrower" (the synth and a controller of its own, which
// throw C++ exceptions from the calls the test picks). The synth writes left = gain * the sum of the sounding notes'
// velocities, right = mod; it echoes each note on an octave up to the output events, reports pressure as the
// read-only "Meter" output parameter, and turns flush-to-zero on in process (the host must restore it).
// caw_vst3_fixture_control lets the test make the entry fail, the factory vanish, the controller perform an edit or
// ask for a restart, the buses grow, process send a message or release the host's lists once too often, and read the
// fixture's live objects.
#include <pluginterfaces/base/ibstream.h>
#include <pluginterfaces/base/ipluginbase.h>
#include <pluginterfaces/vst/ivstaudioprocessor.h>
#include <pluginterfaces/vst/ivstcomponent.h>
#include <pluginterfaces/vst/ivsteditcontroller.h>
#include <pluginterfaces/vst/ivstevents.h>
#include <pluginterfaces/vst/ivsthostapplication.h>
#include <pluginterfaces/vst/ivstmessage.h>
#include <pluginterfaces/vst/ivstmidicontrollers.h>
#include <pluginterfaces/vst/ivstparameterchanges.h>
#include <pluginterfaces/vst/vstspeaker.h>

#include <atomic>
#include <cstring>
#include <stdexcept>

#include "../src/hosting/fp_environment.h"

using namespace Steinberg;

namespace {

std::atomic<int> gLive{0};
bool gFailEntry = false;
bool gNoFactory = false;
int gEntered = 0;
// The thrower's calls that throw: 1 process, 2 setProcessing, 4 getParamNormalized, 8 setParamNormalized,
// 16 terminate, 32 setActive.
std::atomic<int> gThrow{0};
std::atomic<bool> gWide{false};         // 16 audio output buses of 64 channels
std::atomic<bool> gPing{false};         // process sends a "ping" message and tries to make one
std::atomic<int> gPings{0};             // pings the controller received
std::atomic<int> gProcessCreate{-1};    // createInstance's result from process
std::atomic<int> gProcessSetInt{-1};    // IAttributeList::setInt's result from process
std::atomic<uint32> gLatency{7};
std::atomic<bool> gOverRelease{false};  // process releases each host list once more (once)
std::atomic<int> gEchoShift{0};         // added to each echoed note's sample offset
std::atomic<bool> gRefuseOnce{false};   // the next process returns kResultFalse before reading anything

void maybeThrow(bool thrower, int bit) {
    if (thrower && (gThrow.load() & bit)) throw std::runtime_error("fixture thrower");
}

// Class ids (any 16 bytes).
const TUID kSynthCid = {'C', 'A', 'W', 'f', 'x', 's', 'y', 'n', 't', 'h', 0, 0, 0, 0, 0, 1};
const TUID kControllerCid = {'C', 'A', 'W', 'f', 'x', 'c', 't', 'r', 'l', 0, 0, 0, 0, 0, 0, 2};
const TUID kRefuserCid = {'C', 'A', 'W', 'f', 'x', 'r', 'e', 'f', 'u', 's', 'e', 0, 0, 0, 0, 3};
const TUID kThrowerCid = {'C', 'A', 'W', 'f', 'x', 't', 'h', 'r', 'o', 'w', 0, 0, 0, 0, 0, 4};
const TUID kThrowerControllerCid = {'C', 'A', 'W', 'f', 'x', 't', 'c', 't', 'r', 'l', 0, 0, 0, 0, 0, 5};

constexpr Vst::ParamID kGain = 100, kMod = 101, kBend = 102, kPressure = 103, kMeter = 104;
constexpr int kParams = 4;
constexpr Vst::ParamID kIds[kParams] = {kGain, kMod, kBend, kPressure};
constexpr double kDefaults[kParams] = {0.5, 0.0, 0.5, 0.0};

bool same(const TUID a, const TUID b) { return std::memcmp(a, b, sizeof(TUID)) == 0; }
int indexOf(Vst::ParamID id) {
    for (int k = 0; k < kParams; ++k)
        if (kIds[k] == id) return k;
    return -1;
}
void copy16(Vst::String128 out, const char* text) {
    int k = 0;
    for (; text[k] && k < 127; ++k) out[k] = static_cast<Vst::TChar>(text[k]);
    out[k] = 0;
}

#define FIXTURE_REFCOUNT                                                                  \
    std::atomic<uint32> refs_{1};                                                         \
    uint32 PLUGIN_API addRef() override { return ++refs_; }                               \
    uint32 PLUGIN_API release() override {                                                \
        const uint32 left = --refs_;                                                      \
        if (left == 0) delete this;                                                       \
        return left;                                                                      \
    }

struct Live {
    Live() { ++gLive; }
    ~Live() { --gLive; }
};

// Reads exactly n bytes.
bool readAll(IBStream* s, void* out, int32 n) {
    int32 got = 0;
    return s && s->read(out, n, &got) == kResultOk && got == n;
}

class Controller;
Controller* gLastController = nullptr;

class Synth final : public Vst::IComponent, public Vst::IAudioProcessor, public Vst::IConnectionPoint, Live {
public:
    explicit Synth(bool thrower) : thrower_(thrower) {}
    FIXTURE_REFCOUNT
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, IPluginBase::iid) ||
            FUnknownPrivate::iidEqual(iid, Vst::IComponent::iid))
            *obj = static_cast<Vst::IComponent*>(this);
        else if (FUnknownPrivate::iidEqual(iid, Vst::IAudioProcessor::iid))
            *obj = static_cast<Vst::IAudioProcessor*>(this);
        else if (FUnknownPrivate::iidEqual(iid, Vst::IConnectionPoint::iid))
            *obj = static_cast<Vst::IConnectionPoint*>(this);
        else {
            *obj = nullptr;
            return kNoInterface;
        }
        addRef();
        return kResultOk;
    }
    tresult PLUGIN_API initialize(FUnknown* context) override {
        void* h = nullptr;
        if (!context || context->queryInterface(Vst::IHostApplication::iid, &h) != kResultOk) return kResultFalse;
        host_ = static_cast<Vst::IHostApplication*>(h);
        for (int k = 0; k < kParams; ++k) values_[k] = kDefaults[k];
        return kResultOk;
    }
    tresult PLUGIN_API terminate() override {
        if (ping_) ping_->release();
        ping_ = nullptr;
        if (host_) host_->release();
        host_ = nullptr;
        maybeThrow(thrower_, 16);
        return kResultOk;
    }
    tresult PLUGIN_API getControllerClassId(TUID classId) override {
        std::memcpy(classId, thrower_ ? kThrowerControllerCid : kControllerCid, sizeof(TUID));
        return kResultOk;
    }
    tresult PLUGIN_API setIoMode(Vst::IoMode) override { return kNotImplemented; }
    int32 PLUGIN_API getBusCount(Vst::MediaType type, Vst::BusDirection dir) override {
        if (type == Vst::kEvent && dir == Vst::kInput) return 1;
        if (type == Vst::kAudio && dir == Vst::kOutput) return gWide.load() ? 16 : 1;
        return 0;
    }
    tresult PLUGIN_API getBusInfo(Vst::MediaType type, Vst::BusDirection dir, int32 index, Vst::BusInfo& bus) override {
        if (index < 0 || index >= getBusCount(type, dir)) return kInvalidArgument;
        bus.mediaType = type;
        bus.direction = dir;
        bus.channelCount = type == Vst::kAudio ? (gWide.load() ? 64 : 2) : 16;
        copy16(bus.name, type == Vst::kAudio ? "Out" : "Notes");
        bus.busType = Vst::kMain;
        bus.flags = Vst::BusInfo::kDefaultActive;
        return kResultOk;
    }
    tresult PLUGIN_API getRoutingInfo(Vst::RoutingInfo&, Vst::RoutingInfo&) override { return kNotImplemented; }
    tresult PLUGIN_API activateBus(Vst::MediaType, Vst::BusDirection, int32, TBool) override { return kResultOk; }
    tresult PLUGIN_API setActive(TBool) override {
        maybeThrow(thrower_, 32);
        return kResultOk;
    }
    tresult PLUGIN_API setState(IBStream* s) override {
        char magic[4];
        double v[kParams];
        if (!readAll(s, magic, 4) || std::memcmp(magic, "FXS1", 4) != 0 || !readAll(s, v, sizeof(v))) return kResultFalse;
        for (int k = 0; k < kParams; ++k) values_[k] = v[k];
        return kResultOk;
    }
    tresult PLUGIN_API getState(IBStream* s) override {
        int32 n = 0;
        if (!s || s->write(const_cast<char*>("FXS1"), 4, &n) != kResultOk || n != 4) return kResultFalse;
        if (s->write(values_, sizeof(values_), &n) != kResultOk || n != int32(sizeof(values_))) return kResultFalse;
        if (s->write(&messages_, sizeof(messages_), &n) != kResultOk) return kResultFalse;
        return kResultOk;
    }

    tresult PLUGIN_API setBusArrangements(Vst::SpeakerArrangement*, int32 numIns, Vst::SpeakerArrangement* outputs,
                                          int32 numOuts) override {
        return numIns == 0 && numOuts == 1 && outputs && outputs[0] == Vst::SpeakerArr::kStereo ? kResultOk : kResultFalse;
    }
    tresult PLUGIN_API getBusArrangement(Vst::BusDirection dir, int32 index, Vst::SpeakerArrangement& arr) override {
        if (dir != Vst::kOutput || index != 0) return kInvalidArgument;
        arr = Vst::SpeakerArr::kStereo;
        return kResultOk;
    }
    tresult PLUGIN_API canProcessSampleSize(int32 size) override { return size == Vst::kSample32 ? kResultOk : kResultFalse; }
    uint32 PLUGIN_API getLatencySamples() override { return gLatency.load(); }
    tresult PLUGIN_API setupProcessing(Vst::ProcessSetup& setup) override {
        return setup.symbolicSampleSize == Vst::kSample32 ? kResultOk : kResultFalse;
    }
    tresult PLUGIN_API setProcessing(TBool) override {
        maybeThrow(thrower_, 2);
        velocitySum_ = 0.0;
        return kResultOk;
    }
    uint32 PLUGIN_API getTailSamples() override { return 0; }

    tresult PLUGIN_API process(Vst::ProcessData& data) override {
        // Flush-to-zero on, never put back: the host must restore the caller's control register.
        caw::hosting::writeFpControl(caw::hosting::readFpControl() | caw::hosting::kFpFlushToZeroBits);
        maybeThrow(thrower_, 1);
        if (gRefuseOnce.exchange(false)) return kResultFalse;
        if (gPing.exchange(false)) {
            // A message from the audio thread: making one is refused there, and the pre-made one must not reach the
            // controller in this callback.
            TUID iid;
            std::memcpy(iid, Vst::IMessage::iid.toTUID(), sizeof(TUID));
            void* m = nullptr;
            gProcessCreate = host_ ? host_->createInstance(iid, iid, &m) : -1;
            if (m) static_cast<Vst::IMessage*>(m)->release();
            if (ping_ && ping_->getAttributes()) gProcessSetInt = ping_->getAttributes()->setInt("n", 2);
            if (peer_ && ping_) peer_->notify(ping_);
        }
        if (gOverRelease.exchange(false)) {
            // One release too many on each list the host gave: the host's own reference must keep them alive.
            if (data.inputEvents) data.inputEvents->release();
            if (data.outputEvents) data.outputEvents->release();
            if (data.inputParameterChanges) data.inputParameterChanges->release();
            if (data.outputParameterChanges) data.outputParameterChanges->release();
        }
        if (Vst::IParameterChanges* changes = data.inputParameterChanges) {
            for (int32 q = 0; q < changes->getParameterCount(); ++q) {
                Vst::IParamValueQueue* queue = changes->getParameterData(q);
                if (!queue) continue;
                const int k = indexOf(queue->getParameterId());
                int32 offset = 0;
                Vst::ParamValue v = 0.0;
                if (k >= 0 && queue->getPointCount() > 0 &&
                    queue->getPoint(queue->getPointCount() - 1, offset, v) == kResultOk)
                    values_[k] = v;
            }
        }
        if (Vst::IEventList* events = data.inputEvents) {
            for (int32 i = 0; i < events->getEventCount(); ++i) {
                Vst::Event e{};
                if (events->getEvent(i, e) != kResultOk) continue;
                if (e.type == Vst::Event::kNoteOnEvent) {
                    velocitySum_ += e.noteOn.velocity;
                    if (data.outputEvents) {
                        Vst::Event echo = e;
                        echo.noteOn.pitch = static_cast<int16>(e.noteOn.pitch + 12);
                        echo.sampleOffset += gEchoShift.load();
                        data.outputEvents->addEvent(echo);
                    }
                } else if (e.type == Vst::Event::kNoteOffEvent) {
                    velocitySum_ -= e.noteOff.velocity;
                } else if (e.type == Vst::Event::kPolyPressureEvent) {
                    values_[3] = e.polyPressure.pressure;
                }
            }
        }
        if (data.outputParameterChanges) {
            int32 index = 0;
            if (Vst::IParamValueQueue* q = data.outputParameterChanges->addParameterData(kMeter, index))
                q->addPoint(0, values_[3], index);
        }
        if (data.numOutputs < 1 || !data.outputs || data.outputs[0].numChannels != 2) return kResultFalse;
        float** out = data.outputs[0].channelBuffers32;
        for (int32 i = 0; i < data.numSamples; ++i) {
            out[0][i] = static_cast<float>(values_[0] * velocitySum_);
            out[1][i] = static_cast<float>(values_[1]);
        }
        return kResultOk;
    }

    tresult PLUGIN_API connect(Vst::IConnectionPoint* other) override {
        if (!other || peer_) return kResultFalse;
        peer_ = other;
        peer_->addRef();
        // A message made now (on the main thread) for process to send later.
        TUID iid;
        std::memcpy(iid, Vst::IMessage::iid.toTUID(), sizeof(TUID));
        void* m = nullptr;
        if (host_ && !ping_ && host_->createInstance(iid, iid, &m) == kResultOk && m) {
            ping_ = static_cast<Vst::IMessage*>(m);
            ping_->setMessageID("ping");
        }
        return kResultOk;
    }
    tresult PLUGIN_API disconnect(Vst::IConnectionPoint* other) override {
        if (!peer_ || other != peer_) return kResultFalse;
        peer_->release();
        peer_ = nullptr;
        return kResultOk;
    }
    tresult PLUGIN_API notify(Vst::IMessage* message) override {
        if (!message || !message->getMessageID() || std::strcmp(message->getMessageID(), "hello") != 0) return kResultFalse;
        Vst::IAttributeList* a = message->getAttributes();
        int64 n = 0;
        Vst::TChar who[32] = {};
        const void* bytes = nullptr;
        uint32 size = 0;
        if (!a || a->getInt("n", n) != kResultOk || a->getString("who", who, sizeof(who)) != kResultOk ||
            a->getBinary("b", bytes, size) != kResultOk || size != 4)
            return kResultFalse;
        messages_ += static_cast<int32>(n);
        return kResultOk;
    }

private:
    ~Synth() {
        if (ping_) ping_->release();
        if (peer_) peer_->release();
        if (host_) host_->release();
    }
    bool thrower_;
    Vst::IHostApplication* host_ = nullptr;
    Vst::IConnectionPoint* peer_ = nullptr;
    Vst::IMessage* ping_ = nullptr;
    double values_[kParams] = {0.5, 0.0, 0.5, 0.0};
    int32 messages_ = 0;
    double velocitySum_ = 0.0;
};

class Controller final : public Vst::IEditController, public Vst::IConnectionPoint, public Vst::IMidiMapping, Live {
public:
    explicit Controller(bool thrower) : thrower_(thrower) {}
    FIXTURE_REFCOUNT
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, IPluginBase::iid) ||
            FUnknownPrivate::iidEqual(iid, Vst::IEditController::iid))
            *obj = static_cast<Vst::IEditController*>(this);
        else if (FUnknownPrivate::iidEqual(iid, Vst::IConnectionPoint::iid))
            *obj = static_cast<Vst::IConnectionPoint*>(this);
        else if (FUnknownPrivate::iidEqual(iid, Vst::IMidiMapping::iid))
            *obj = static_cast<Vst::IMidiMapping*>(this);
        else {
            *obj = nullptr;
            return kNoInterface;
        }
        addRef();
        return kResultOk;
    }
    tresult PLUGIN_API initialize(FUnknown* context) override {
        void* h = nullptr;
        if (!context || context->queryInterface(Vst::IHostApplication::iid, &h) != kResultOk) return kResultFalse;
        host_ = static_cast<Vst::IHostApplication*>(h);
        for (int k = 0; k < kParams; ++k) values_[k] = kDefaults[k];
        gLastController = this;
        return kResultOk;
    }
    tresult PLUGIN_API terminate() override {
        if (gLastController == this) gLastController = nullptr;
        if (host_) host_->release();
        host_ = nullptr;
        maybeThrow(thrower_, 16);
        return kResultOk;
    }
    tresult PLUGIN_API setComponentState(IBStream* s) override {
        char magic[4];
        double v[kParams];
        if (!readAll(s, magic, 4) || std::memcmp(magic, "FXS1", 4) != 0 || !readAll(s, v, sizeof(v))) return kResultFalse;
        for (int k = 0; k < kParams; ++k) values_[k] = v[k];
        return kResultOk;
    }
    tresult PLUGIN_API setState(IBStream* s) override {
        char magic[4];
        double zoom = 0.0;
        if (!readAll(s, magic, 4) || std::memcmp(magic, "FXC1", 4) != 0 || !readAll(s, &zoom, sizeof(zoom)))
            return kResultFalse;
        zoom_ = zoom;
        return kResultOk;
    }
    tresult PLUGIN_API getState(IBStream* s) override {
        int32 n = 0;
        if (!s || s->write(const_cast<char*>("FXC1"), 4, &n) != kResultOk || n != 4) return kResultFalse;
        return s->write(&zoom_, sizeof(zoom_), &n) == kResultOk && n == int32(sizeof(zoom_)) ? kResultOk : kResultFalse;
    }
    int32 PLUGIN_API getParameterCount() override { return kParams + 1; }
    tresult PLUGIN_API getParameterInfo(int32 index, Vst::ParameterInfo& info) override {
        if (index < 0 || index > kParams) return kInvalidArgument;
        static const char* titles[kParams + 1] = {"Gain", "Mod", "Bend", "Pressure", "Meter"};
        std::memset(&info, 0, sizeof(info));
        info.id = index < kParams ? kIds[index] : kMeter;
        copy16(info.title, titles[index]);
        copy16(info.shortTitle, titles[index]);
        copy16(info.units, "%");
        info.defaultNormalizedValue = index < kParams ? kDefaults[index] : 0.0;
        info.flags = index < kParams ? Vst::ParameterInfo::kCanAutomate : Vst::ParameterInfo::kIsReadOnly;
        return kResultOk;
    }
    tresult PLUGIN_API getParamStringByValue(Vst::ParamID, Vst::ParamValue, Vst::String128) override { return kNotImplemented; }
    tresult PLUGIN_API getParamValueByString(Vst::ParamID, Vst::TChar*, Vst::ParamValue&) override { return kNotImplemented; }
    Vst::ParamValue PLUGIN_API normalizedParamToPlain(Vst::ParamID, Vst::ParamValue v) override { return v * 100.0; }
    Vst::ParamValue PLUGIN_API plainParamToNormalized(Vst::ParamID, Vst::ParamValue v) override { return v / 100.0; }
    Vst::ParamValue PLUGIN_API getParamNormalized(Vst::ParamID id) override {
        maybeThrow(thrower_, 4);
        if (id == kMeter) return meter_;
        const int k = indexOf(id);
        return k >= 0 ? values_[k] : 0.0;
    }
    tresult PLUGIN_API setParamNormalized(Vst::ParamID id, Vst::ParamValue v) override {
        maybeThrow(thrower_, 8);
        if (id == kMeter) {
            meter_ = v;
            return kResultOk;
        }
        const int k = indexOf(id);
        if (k < 0) return kInvalidArgument;
        values_[k] = v;
        return kResultOk;
    }
    tresult PLUGIN_API setComponentHandler(Vst::IComponentHandler* handler) override {
        if (handler) handler->addRef();
        if (handler_) handler_->release();
        handler_ = handler;
        return kResultOk;
    }
    IPlugView* PLUGIN_API createView(FIDString) override { return nullptr; }

    tresult PLUGIN_API connect(Vst::IConnectionPoint* other) override {
        if (!other || peer_) return kResultFalse;
        peer_ = other;
        peer_->addRef();
        // Say hello through a message the host makes (IHostApplication::createInstance).
        if (!host_) return kResultOk;
        TUID iid;
        std::memcpy(iid, Vst::IMessage::iid.toTUID(), sizeof(TUID));
        void* m = nullptr;
        if (host_->createInstance(iid, iid, &m) == kResultOk && m) {
            auto* message = static_cast<Vst::IMessage*>(m);
            message->setMessageID("hello");
            Vst::IAttributeList* a = message->getAttributes();
            const Vst::TChar who[] = {'c', 't', 'r', 'l', 0};
            const uint8 bytes[4] = {1, 2, 3, 4};
            if (a) {
                a->setInt("n", 1);
                a->setString("who", who);
                a->setBinary("b", bytes, 4);
            }
            peer_->notify(message);
            message->release();
        }
        return kResultOk;
    }
    tresult PLUGIN_API disconnect(Vst::IConnectionPoint* other) override {
        if (!peer_ || other != peer_) return kResultFalse;
        peer_->release();
        peer_ = nullptr;
        return kResultOk;
    }
    tresult PLUGIN_API notify(Vst::IMessage* message) override {
        if (message && message->getMessageID() && std::strcmp(message->getMessageID(), "ping") == 0) ++gPings;
        return kResultOk;
    }

    tresult PLUGIN_API getMidiControllerAssignment(int32 busIndex, int16, Vst::CtrlNumber number, Vst::ParamID& id) override {
        if (busIndex != 0) return kResultFalse;
        switch (number) {
            case Vst::kCtrlModWheel: id = kMod; return kResultOk;
            case Vst::kPitchBend: id = kBend; return kResultOk;
            case Vst::kAfterTouch: id = kPressure; return kResultOk;
            default: return kResultFalse;
        }
    }

    tresult edit(Vst::ParamID id, double value) {
        if (!handler_) return kResultFalse;
        handler_->beginEdit(id);
        const tresult r = handler_->performEdit(id, value);
        handler_->endEdit(id);
        return r;
    }
    void restart(int32 flags) {
        if (handler_) handler_->restartComponent(flags);
    }
    void overReleaseHandler() {
        if (handler_) handler_->release();  // one too many: the host's own reference must keep it alive
    }

private:
    ~Controller() {
        if (gLastController == this) gLastController = nullptr;
        if (handler_) handler_->release();
        if (peer_) peer_->release();
        if (host_) host_->release();
    }
    Vst::IHostApplication* host_ = nullptr;
    Vst::IConnectionPoint* peer_ = nullptr;
    Vst::IComponentHandler* handler_ = nullptr;
    bool thrower_;
    double values_[kParams] = {0.5, 0.0, 0.5, 0.0};
    double meter_ = 0.0;
    double zoom_ = 1.0;
};

// A component whose initialize fails.
class Refuser final : public Vst::IComponent, Live {
public:
    FIXTURE_REFCOUNT
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, IPluginBase::iid) ||
            FUnknownPrivate::iidEqual(iid, Vst::IComponent::iid)) {
            *obj = static_cast<Vst::IComponent*>(this);
            addRef();
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    tresult PLUGIN_API initialize(FUnknown*) override { return kResultFalse; }
    tresult PLUGIN_API terminate() override { return kResultOk; }
    tresult PLUGIN_API getControllerClassId(TUID) override { return kNotImplemented; }
    tresult PLUGIN_API setIoMode(Vst::IoMode) override { return kNotImplemented; }
    int32 PLUGIN_API getBusCount(Vst::MediaType, Vst::BusDirection) override { return 0; }
    tresult PLUGIN_API getBusInfo(Vst::MediaType, Vst::BusDirection, int32, Vst::BusInfo&) override { return kInvalidArgument; }
    tresult PLUGIN_API getRoutingInfo(Vst::RoutingInfo&, Vst::RoutingInfo&) override { return kNotImplemented; }
    tresult PLUGIN_API activateBus(Vst::MediaType, Vst::BusDirection, int32, TBool) override { return kResultFalse; }
    tresult PLUGIN_API setActive(TBool) override { return kResultFalse; }
    tresult PLUGIN_API setState(IBStream*) override { return kResultFalse; }
    tresult PLUGIN_API getState(IBStream*) override { return kResultFalse; }

private:
    ~Refuser() = default;
};

class Factory final : public IPluginFactory3, Live {
public:
    FIXTURE_REFCOUNT
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, IPluginFactory::iid) ||
            FUnknownPrivate::iidEqual(iid, IPluginFactory2::iid) || FUnknownPrivate::iidEqual(iid, IPluginFactory3::iid)) {
            *obj = static_cast<IPluginFactory3*>(this);
            addRef();
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    tresult PLUGIN_API getFactoryInfo(PFactoryInfo* info) override {
        if (!info) return kInvalidArgument;
        *info = PFactoryInfo("C.A.W tests", "https://example.invalid", "", PFactoryInfo::kUnicode);
        return kResultOk;
    }
    int32 PLUGIN_API countClasses() override { return 5; }
    tresult PLUGIN_API getClassInfo(int32 index, PClassInfo* info) override {
        PClassInfo2 two;
        if (!info || getClassInfo2(index, &two) != kResultOk) return kInvalidArgument;
        *info = PClassInfo(two.cid, two.cardinality, two.category, two.name);
        return kResultOk;
    }
    tresult PLUGIN_API getClassInfo2(int32 index, PClassInfo2* info) override {
        if (!info) return kInvalidArgument;
        switch (index) {
            case 0:
                *info = PClassInfo2(kSynthCid, PClassInfo::kManyInstances, kVstAudioEffectClass, "Fixture synth", 0,
                                    "Instrument|Synth", "C.A.W tests", "1.0.0", "VST 3.8.1");
                return kResultOk;
            case 1:
                *info = PClassInfo2(kControllerCid, PClassInfo::kManyInstances, kVstComponentControllerClass,
                                    "Fixture controller", 0, "", "C.A.W tests", "1.0.0", "VST 3.8.1");
                return kResultOk;
            case 2:
                *info = PClassInfo2(kRefuserCid, PClassInfo::kManyInstances, kVstAudioEffectClass, "Fixture refuser", 0,
                                    "Fx", "C.A.W tests", "1.0.0", "VST 3.8.1");
                return kResultOk;
            case 3:
                *info = PClassInfo2(kThrowerCid, PClassInfo::kManyInstances, kVstAudioEffectClass, "Fixture thrower", 0,
                                    "Instrument", "C.A.W tests", "1.0.0", "VST 3.8.1");
                return kResultOk;
            case 4:
                *info = PClassInfo2(kThrowerControllerCid, PClassInfo::kManyInstances, kVstComponentControllerClass,
                                    "Fixture thrower controller", 0, "", "C.A.W tests", "1.0.0", "VST 3.8.1");
                return kResultOk;
            default: return kInvalidArgument;
        }
    }
    tresult PLUGIN_API getClassInfoUnicode(int32 index, PClassInfoW* info) override {
        PClassInfo2 two;
        if (!info || getClassInfo2(index, &two) != kResultOk) return kInvalidArgument;
        info->fromAscii(two);
        return kResultOk;
    }
    tresult PLUGIN_API setHostContext(FUnknown* context) override {
        if (context) context->addRef();
        if (context_) context_->release();
        context_ = context;
        return kResultOk;
    }
    tresult PLUGIN_API createInstance(FIDString cid, FIDString iid, void** obj) override {
        if (!obj) return kInvalidArgument;
        *obj = nullptr;
        FUnknown* made = nullptr;
        if (same(cid, kSynthCid)) made = static_cast<Vst::IComponent*>(new Synth(false));
        else if (same(cid, kThrowerCid)) made = static_cast<Vst::IComponent*>(new Synth(true));
        else if (same(cid, kControllerCid)) made = static_cast<Vst::IEditController*>(new Controller(false));
        else if (same(cid, kThrowerControllerCid)) made = static_cast<Vst::IEditController*>(new Controller(true));
        else if (same(cid, kRefuserCid)) made = static_cast<Vst::IComponent*>(new Refuser());
        else return kNoInterface;
        TUID want;
        std::memcpy(want, iid, sizeof(TUID));
        const tresult r = made->queryInterface(want, obj);
        made->release();
        return r;
    }

private:
    ~Factory() {
        if (context_) context_->release();
    }
    FUnknown* context_ = nullptr;
};

Factory* gFactory = nullptr;

}  // namespace

extern "C" {

SMTG_EXPORT_SYMBOL IPluginFactory* PLUGIN_API GetPluginFactory() {
    if (gNoFactory) return nullptr;
    // A fresh factory per call when the last one was released (the host holds the only reference).
    gFactory = new Factory();
    return gFactory;
}

#if defined(_WIN32)
SMTG_EXPORT_SYMBOL bool InitDll() {
    ++gEntered;
    return !gFailEntry;
}
SMTG_EXPORT_SYMBOL bool ExitDll() {
    --gEntered;
    return true;
}
#else
#if defined(CAW_FIXTURE_SIBLING)
// The sibling variant needs a library of its own bundle (tests/plugin_loader_sibling.cpp) and checks it on entry.
extern "C" int caw_loader_sibling_value();
#endif
SMTG_EXPORT_SYMBOL bool ModuleEntry(void*) {
    if (gFailEntry) return false;
#if defined(CAW_FIXTURE_SIBLING)
    if (caw_loader_sibling_value() != 42) return false;
#endif
    ++gEntered;
    return true;
}
SMTG_EXPORT_SYMBOL bool ModuleExit() {
    --gEntered;
    return true;
}
#endif

// Test controls: 0 make the entry fail (value != 0), 1 make GetPluginFactory return null, 2 the fixture's live
// objects, 3 the live controller performs an edit of parameter 101 (mod) to value / 1000 (its tresult), 4 the times
// the module was entered and not exited, 5 the live controller asks for a restart with flags `value` (0: a latency
// change), 6 the thrower's throwing calls (a mask), 7 wide buses (value != 0) for instances made from then on,
// 8 the next process sends a ping, 9 the pings the controller received, 10 createInstance's and 11 setInt's results
// from that process, 12 the latency, 13 the next process over-releases the host's lists and the live controller its
// handler, 14 the echoes' offset shift, 15 the next process refuses (kResultFalse).
SMTG_EXPORT_SYMBOL int caw_vst3_fixture_control(int what, int value) {
    switch (what) {
        case 0: gFailEntry = value != 0; return 0;
        case 1: gNoFactory = value != 0; return 0;
        case 2: return gLive.load();
        case 3: return gLastController ? static_cast<int>(gLastController->edit(kMod, value / 1000.0)) : -1;
        case 4: return gEntered;
        case 5:
            if (gLastController) gLastController->restart(value ? value : int32(Vst::kLatencyChanged));
            return 0;
        case 6: gThrow = value; return 0;
        case 7: gWide = value != 0; return 0;
        case 8: gPing = true; return 0;
        case 9: return gPings.load();
        case 10: return gProcessCreate.load();
        case 11: return gProcessSetInt.load();
        case 12: gLatency = static_cast<uint32>(value); return 0;
        case 13:
            gOverRelease = true;
            if (gLastController) gLastController->overReleaseHandler();
            return 0;
        case 14: gEchoShift = value; return 0;
        case 15: gRefuseOnce = true; return 0;
        default: return -1;
    }
}

}  // extern "C"

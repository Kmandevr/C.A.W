// The VST3 host's own COM objects on pluginterfaces alone: stream, event list, parameter changes, handler, host application, message.
#pragma once

// Internal to the VST3 adapter (vst3_plugin.cpp); never part of its public header. Each object counts itself in
// vst3HostObjectsAlive() and is reference counted as FUnknown says: created with one reference (the creator's),
// addRef/release atomic, deleted at zero. queryInterface answers FUnknown and the object's own interfaces only, and
// adds a reference. The objects the audio thread touches (EventList, ParameterChanges and their queues) are sized
// when made and never allocate afterwards. They, the component handler and the connection proxies are host-owned
// (CAW_VST3_HOST_OWNED): their count is the plug-in's references alone, and while the host owns one no release
// deletes it, so a plug-in that releases once too often (on the audio thread or anywhere) cannot free it under the
// host; the host retires it on the main thread when the plug-in is destroyed, and it goes then or at the plug-in's
// last release after that. Messages and attribute lists allocate, so they are made and filled on the main thread only
// (HostApplication::createInstance and every setter refuse elsewhere). No method lets an exception escape into the
// plug-in.

#include <pluginterfaces/base/ibstream.h>
#include <pluginterfaces/vst/ivstattributes.h>
#include <pluginterfaces/vst/ivsteditcontroller.h>
#include <pluginterfaces/vst/ivstevents.h>
#include <pluginterfaces/vst/ivsthostapplication.h>
#include <pluginterfaces/vst/ivstmessage.h>
#include <pluginterfaces/vst/ivstparameterchanges.h>

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>
#include <thread>
#include <vector>

namespace caw::hosting::vst3 {

using namespace Steinberg;

// Counts the live host objects (vst3HostObjectsAlive).
class Counted {
public:
    Counted() noexcept;
    ~Counted();
    Counted(const Counted&) = delete;
    Counted& operator=(const Counted&) = delete;
};

// Releases a COM pointer once (null-safe) and clears it.
template <class T>
void releaseOnce(T*& p) noexcept {
    if (p) {
        T* q = p;
        p = nullptr;
        q->release();
    }
}

#define CAW_VST3_REFCOUNT                                                                         \
public:                                                                                           \
    uint32 PLUGIN_API addRef() override { return refs_.fetch_add(1, std::memory_order_relaxed) + 1; } \
    uint32 PLUGIN_API release() override {                                                        \
        const uint32 left = refs_.fetch_sub(1, std::memory_order_acq_rel) - 1;                    \
        if (left == 0) delete this;                                                               \
        return left;                                                                              \
    }                                                                                             \
                                                                                                  \
private:                                                                                          \
    std::atomic<uint32> refs_{1};

// Host-owned: refs_ counts the plug-in's references only (it may go below zero when a plug-in over-releases); while
// owned_ no release deletes the object; retire() (the host, main thread, once) ends the host's ownership and deletes it
// unless the plug-in still holds a reference, in which case its last release does.
#define CAW_VST3_HOST_OWNED                                                                       \
public:                                                                                           \
    uint32 PLUGIN_API addRef() override {                                                         \
        const int32_t n = refs_.fetch_add(1, std::memory_order_relaxed) + 1;                      \
        return n > 0 ? static_cast<uint32>(n) : 0u;                                               \
    }                                                                                             \
    uint32 PLUGIN_API release() override {                                                        \
        const int32_t left = refs_.fetch_sub(1, std::memory_order_acq_rel) - 1;                   \
        if (left == 0 && !owned_.load(std::memory_order_acquire)) delete this;                    \
        return left > 0 ? static_cast<uint32>(left) : 0u;                                         \
    }                                                                                             \
    void retire() noexcept {                                                                      \
        owned_.store(false, std::memory_order_release);                                           \
        if (refs_.load(std::memory_order_acquire) <= 0) delete this;                              \
    }                                                                                             \
                                                                                                  \
private:                                                                                          \
    std::atomic<int32_t> refs_{0};                                                                \
    std::atomic<bool> owned_{true};

// Retires a host-owned object once (null-safe) and clears the pointer.
template <class T>
void retireOnce(T*& p) noexcept {
    if (p) {
        T* q = p;
        p = nullptr;
        q->retire();
    }
}

// A bounded byte stream: writing appends to its own buffer up to a byte budget (a write past it fails and marks
// tooLarge, nothing is written); reading takes a view of the caller's bytes (which outlive the call). Main thread.
class MemoryStream final : public IBStream, private Counted {
    CAW_VST3_REFCOUNT
public:
    explicit MemoryStream(size_t limit) noexcept : limit_(limit) {}
    MemoryStream(const uint8_t* data, size_t size) noexcept : view_(data), viewSize_(data ? size : 0), limit_(0) {}
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    tresult PLUGIN_API read(void* buffer, int32 numBytes, int32* numBytesRead) override;
    tresult PLUGIN_API write(void* buffer, int32 numBytes, int32* numBytesWritten) override;
    tresult PLUGIN_API seek(int64 pos, int32 mode, int64* result) override;
    tresult PLUGIN_API tell(int64* pos) override;

    std::vector<uint8_t>& bytes() noexcept { return bytes_; }
    bool tooLarge() const noexcept { return tooLarge_; }
    void rewind() noexcept { at_ = 0; }

private:
    ~MemoryStream() = default;
    size_t size() const noexcept { return view_ ? viewSize_ : bytes_.size(); }
    const uint8_t* view_ = nullptr;
    size_t viewSize_ = 0;
    std::vector<uint8_t> bytes_;
    size_t at_ = 0;
    size_t limit_;
    bool tooLarge_ = false;
};

// A fixed-capacity event list. The host fills the input list (push); the plug-in may add to an output list only.
class EventList final : public Vst::IEventList, private Counted {
    CAW_VST3_HOST_OWNED
public:
    EventList(uint32_t capacity, bool pluginMayAdd) : events_(capacity), pluginMayAdd_(pluginMayAdd) {}
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    int32 PLUGIN_API getEventCount() override { return static_cast<int32>(count_); }
    tresult PLUGIN_API getEvent(int32 index, Vst::Event& e) override;
    tresult PLUGIN_API addEvent(Vst::Event& e) override;

    void clear() noexcept { count_ = 0; }
    bool push(const Vst::Event& e) noexcept;
    uint32_t count() const noexcept { return count_; }
    uint32_t capacity() const noexcept { return static_cast<uint32_t>(events_.size()); }
    const Vst::Event& at(uint32_t index) const noexcept { return events_[index]; }
    // Plug-in adds past the capacity since the last call (audio thread).
    uint64_t takeRefused() noexcept {
        const uint64_t r = refused_;
        refused_ = 0;
        return r;
    }

private:
    ~EventList() = default;
    std::vector<Vst::Event> events_;
    uint32_t count_ = 0;
    uint64_t refused_ = 0;
    bool pluginMayAdd_;
};

// One parameter's points in a block, at most `capacity`, ordered by offset (a point at the last point's offset
// replaces it).
class ParamValueQueue final : public Vst::IParamValueQueue, private Counted {
    CAW_VST3_HOST_OWNED
public:
    ParamValueQueue(uint32_t capacity, bool pluginMayAdd) : points_(capacity), pluginMayAdd_(pluginMayAdd) {}
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    Vst::ParamID PLUGIN_API getParameterId() override { return id_; }
    int32 PLUGIN_API getPointCount() override { return static_cast<int32>(count_); }
    tresult PLUGIN_API getPoint(int32 index, int32& sampleOffset, Vst::ParamValue& value) override;
    tresult PLUGIN_API addPoint(int32 sampleOffset, Vst::ParamValue value, int32& index) override;

    void reset(Vst::ParamID id, uint32_t slot) noexcept {
        id_ = id;
        slot_ = slot;
        count_ = 0;
    }
    bool append(int32 offset, double value) noexcept;  // host side: non-decreasing offsets
    uint32_t slot() const noexcept { return slot_; }
    uint32_t count() const noexcept { return count_; }

private:
    ~ParamValueQueue() = default;
    bool insert(int32 offset, double value, int32* index) noexcept;
    struct Point {
        int32 offset;
        double value;
    };
    std::vector<Point> points_;
    uint32_t count_ = 0;
    Vst::ParamID id_ = 0;
    uint32_t slot_ = 0;
    bool pluginMayAdd_;
};

// A block's parameter changes: up to `queues` parameters with `points` points each, every queue made up front.
// The host side addresses a parameter by its slot (its index in the plug-in's list, < `slots`); a plug-in may add
// parameters to an output list only.
class ParameterChanges final : public Vst::IParameterChanges, private Counted {
    CAW_VST3_HOST_OWNED
public:
    ParameterChanges(uint32_t queues, uint32_t points, uint32_t slots, bool pluginMayAdd);
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    int32 PLUGIN_API getParameterCount() override { return static_cast<int32>(used_); }
    Vst::IParamValueQueue* PLUGIN_API getParameterData(int32 index) override;
    Vst::IParamValueQueue* PLUGIN_API addParameterData(const Vst::ParamID& id, int32& index) override;

    void clear() noexcept;
    // Host side: a point for the parameter in `slot`. False when the parameter's queue or the list is full.
    bool add(uint32_t slot, Vst::ParamID id, int32 offset, double value) noexcept;
    uint32_t used() const noexcept { return used_; }

private:
    ~ParameterChanges();
    std::vector<ParamValueQueue*> queues_;
    std::vector<int32_t> slotQueue_;  // per slot, its queue this block, or -1
    uint32_t used_ = 0;
    bool pluginMayAdd_;
};

// What the component handler reports to (the plug-in instance), until detached.
class HandlerTarget {
public:
    virtual tresult edit(Vst::ParamID id, Vst::ParamValue value) noexcept = 0;
    virtual void restart(int32 flags) noexcept = 0;

protected:
    ~HandlerTarget() = default;
};

class ComponentHandler final : public Vst::IComponentHandler, private Counted {
    CAW_VST3_HOST_OWNED
public:
    explicit ComponentHandler(HandlerTarget* target) noexcept : target_(target) {}
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    tresult PLUGIN_API beginEdit(Vst::ParamID) override { return target_.load() ? kResultOk : kResultFalse; }
    tresult PLUGIN_API performEdit(Vst::ParamID id, Vst::ParamValue value) override;
    tresult PLUGIN_API endEdit(Vst::ParamID) override { return target_.load() ? kResultOk : kResultFalse; }
    tresult PLUGIN_API restartComponent(int32 flags) override;
    void detach() noexcept { target_.store(nullptr); }  // the instance is going: later calls are refused

private:
    ~ComponentHandler() = default;
    std::atomic<HandlerTarget*> target_;
};

// What a connection proxy asks of the plug-in instance, until detached.
class ProxyOwner {
public:
    virtual bool onMainThread() const noexcept = 0;
    virtual void droppedMessage() noexcept = 0;

protected:
    ~ProxyOwner() = default;
};

// The host's stand-in for one side of a component-controller connection: the other side is connected to the proxy,
// never to its peer, and the proxy passes each notify on to the peer on the main thread only (as Steinberg's
// hosting helper does); a notify from any other thread (the audio thread) is dropped and counted, so a plug-in's
// message never runs the peer's message handling (which allocates) in the audio callback.
class ConnectionProxy final : public Vst::IConnectionPoint, private Counted {
    CAW_VST3_HOST_OWNED
public:
    ConnectionProxy(Vst::IConnectionPoint* target, ProxyOwner* owner) noexcept;  // takes a reference on target
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    tresult PLUGIN_API connect(Vst::IConnectionPoint*) override { return kResultOk; }
    tresult PLUGIN_API disconnect(Vst::IConnectionPoint*) override { return kResultOk; }
    tresult PLUGIN_API notify(Vst::IMessage* message) override;
    void detach() noexcept;  // main thread: later notifies are refused and the peer is released

private:
    ~ConnectionProxy();
    std::atomic<Vst::IConnectionPoint*> target_;
    std::atomic<ProxyOwner*> owner_;
};

// The attribute list a message carries: at most 128 attributes, ids of at most 128 bytes, strings of at most 65536
// UTF-16 units, binary data of at most 16 MiB in all. Set on `mainThread` only (the setters allocate).
class AttributeList final : public Vst::IAttributeList, private Counted {
    CAW_VST3_REFCOUNT
public:
    explicit AttributeList(std::thread::id mainThread) noexcept : main_(mainThread) {}
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    tresult PLUGIN_API setInt(AttrID id, int64 value) override;
    tresult PLUGIN_API getInt(AttrID id, int64& value) override;
    tresult PLUGIN_API setFloat(AttrID id, double value) override;
    tresult PLUGIN_API getFloat(AttrID id, double& value) override;
    tresult PLUGIN_API setString(AttrID id, const Vst::TChar* string) override;
    tresult PLUGIN_API getString(AttrID id, Vst::TChar* string, uint32 sizeInBytes) override;
    tresult PLUGIN_API setBinary(AttrID id, const void* data, uint32 sizeInBytes) override;
    tresult PLUGIN_API getBinary(AttrID id, const void*& data, uint32& sizeInBytes) override;

private:
    ~AttributeList() = default;
    enum class Kind : uint8_t { Int, Float, String, Binary };
    struct Entry {
        std::string id;
        Kind kind = Kind::Int;
        int64 i = 0;
        double f = 0.0;
        std::u16string s;
        std::vector<uint8_t> b;
    };
    Entry* find(AttrID id) noexcept;
    Entry* slot(AttrID id);  // existing or new; null past the limits
    bool onMain() const noexcept { return std::this_thread::get_id() == main_; }
    std::thread::id main_;
    std::vector<Entry> entries_;
    size_t binaryBytes_ = 0;
};

class Message final : public Vst::IMessage, private Counted {
    CAW_VST3_REFCOUNT
public:
    explicit Message(std::thread::id mainThread);  // its id and attributes are set on that thread only
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    FIDString PLUGIN_API getMessageID() override { return id_.c_str(); }
    void PLUGIN_API setMessageID(FIDString id) override;
    Vst::IAttributeList* PLUGIN_API getAttributes() override { return attributes_; }  // not add-ref'd (as the SDK's)

private:
    ~Message();
    std::thread::id main_;
    std::string id_;
    AttributeList* attributes_;
};

// The context given to IPluginFactory3::setHostContext and every IPluginBase::initialize: its name, and IMessage
// and IAttributeList on request, on the module's main thread only (they allocate; elsewhere kResultFalse).
class HostApplication final : public Vst::IHostApplication, private Counted {
    CAW_VST3_REFCOUNT
public:
    explicit HostApplication(std::thread::id mainThread) noexcept : main_(mainThread) {}
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override;
    tresult PLUGIN_API getName(Vst::String128 name) override;
    tresult PLUGIN_API createInstance(TUID cid, TUID iid, void** obj) override;
    void bindMainThread(std::thread::id id) noexcept { main_.store(id, std::memory_order_release); }

private:
    ~HostApplication() = default;
    std::atomic<std::thread::id> main_;
};

// UTF-16 (a fixed array, read up to `units` or its terminator) to UTF-8, at most `limit` bytes; invalid
// surrogates become U+FFFD.
std::string utf8FromUtf16(const char16* text, size_t units, size_t limit);

}  // namespace caw::hosting::vst3

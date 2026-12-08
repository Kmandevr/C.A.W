// The VST3 host's own COM objects: bounded stream, fixed event and parameter lists, component handler, host application, message.
#include "vst3_host_objects.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>
#include <new>

#include "vst3_plugin.h"

namespace caw::hosting {

namespace {
std::atomic<int64_t> gLiveHostObjects{0};
}  // namespace

int64_t vst3HostObjectsAlive() noexcept { return gLiveHostObjects.load(std::memory_order_acquire); }

namespace vst3 {

Counted::Counted() noexcept { gLiveHostObjects.fetch_add(1, std::memory_order_acq_rel); }
Counted::~Counted() { gLiveHostObjects.fetch_sub(1, std::memory_order_acq_rel); }

namespace {

// queryInterface for an object with one interface I besides FUnknown.
template <class I>
tresult answer(I* self, const TUID iid, void** obj) noexcept {
    if (!obj) return kInvalidArgument;
    if (iid && (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, I::iid))) {
        self->addRef();
        *obj = self;
        return kResultOk;
    }
    *obj = nullptr;
    return kNoInterface;
}

}  // namespace

// ---- MemoryStream

tresult PLUGIN_API MemoryStream::queryInterface(const TUID iid, void** obj) { return answer<IBStream>(this, iid, obj); }

tresult PLUGIN_API MemoryStream::read(void* buffer, int32 numBytes, int32* numBytesRead) {
    if (numBytesRead) *numBytesRead = 0;
    if (numBytes < 0 || (numBytes > 0 && !buffer)) return kInvalidArgument;
    const size_t total = size();
    const size_t left = at_ < total ? total - at_ : 0;
    const size_t n = std::min(left, static_cast<size_t>(numBytes));
    if (n) std::memcpy(buffer, (view_ ? view_ : bytes_.data()) + at_, n);
    at_ += n;
    if (numBytesRead) *numBytesRead = static_cast<int32>(n);
    return kResultOk;  // a short read is not an error (the SDK's MemoryStream does the same)
}

tresult PLUGIN_API MemoryStream::write(void* buffer, int32 numBytes, int32* numBytesWritten) {
    if (numBytesWritten) *numBytesWritten = 0;
    if (view_) return kResultFalse;  // a read stream
    if (numBytes < 0 || (numBytes > 0 && !buffer)) return kInvalidArgument;
    const size_t n = static_cast<size_t>(numBytes);
    if (at_ > limit_ || n > limit_ - at_) {
        tooLarge_ = true;
        return kResultFalse;
    }
    try {  // never throw into the plug-in
        if (at_ + n > bytes_.size()) bytes_.resize(at_ + n);
    } catch (...) {
        return kOutOfMemory;
    }
    if (n) std::memcpy(bytes_.data() + at_, buffer, n);
    at_ += n;
    if (numBytesWritten) *numBytesWritten = static_cast<int32>(n);
    return kResultOk;
}

tresult PLUGIN_API MemoryStream::seek(int64 pos, int32 mode, int64* result) {
    int64 base = 0;
    switch (mode) {
        case kIBSeekSet: base = 0; break;
        case kIBSeekCur: base = static_cast<int64>(at_); break;
        case kIBSeekEnd: base = static_cast<int64>(size()); break;
        default: return kInvalidArgument;
    }
    if ((pos > 0 && base > std::numeric_limits<int64>::max() - pos)) return kInvalidArgument;
    const int64 target = base + pos;
    // Never past the budget (a write stream) or the end (a read stream), never before the start.
    const int64 end = view_ ? static_cast<int64>(viewSize_) : static_cast<int64>(limit_);
    if (target < 0 || target > end) return kResultFalse;
    at_ = static_cast<size_t>(target);
    if (result) *result = target;
    return kResultOk;
}

tresult PLUGIN_API MemoryStream::tell(int64* pos) {
    if (!pos) return kInvalidArgument;
    *pos = static_cast<int64>(at_);
    return kResultOk;
}

// ---- EventList

tresult PLUGIN_API EventList::queryInterface(const TUID iid, void** obj) { return answer<Vst::IEventList>(this, iid, obj); }

tresult PLUGIN_API EventList::getEvent(int32 index, Vst::Event& e) {
    if (index < 0 || static_cast<uint32_t>(index) >= count_) return kInvalidArgument;
    e = events_[static_cast<uint32_t>(index)];
    return kResultOk;
}

tresult PLUGIN_API EventList::addEvent(Vst::Event& e) {
    if (!pluginMayAdd_) return kResultFalse;
    if (!push(e)) {
        ++refused_;
        return kResultFalse;
    }
    return kResultOk;
}

bool EventList::push(const Vst::Event& e) noexcept {
    if (count_ >= events_.size()) return false;
    events_[count_++] = e;
    return true;
}

// ---- ParamValueQueue

tresult PLUGIN_API ParamValueQueue::queryInterface(const TUID iid, void** obj) {
    return answer<Vst::IParamValueQueue>(this, iid, obj);
}

tresult PLUGIN_API ParamValueQueue::getPoint(int32 index, int32& sampleOffset, Vst::ParamValue& value) {
    if (index < 0 || static_cast<uint32_t>(index) >= count_) return kInvalidArgument;
    sampleOffset = points_[static_cast<uint32_t>(index)].offset;
    value = points_[static_cast<uint32_t>(index)].value;
    return kResultOk;
}

tresult PLUGIN_API ParamValueQueue::addPoint(int32 sampleOffset, Vst::ParamValue value, int32& index) {
    if (!pluginMayAdd_) return kResultFalse;
    if (sampleOffset < 0 || !std::isfinite(value)) return kInvalidArgument;
    return insert(sampleOffset, std::clamp(value, 0.0, 1.0), &index) ? kResultOk : kResultFalse;
}

bool ParamValueQueue::append(int32 offset, double value) noexcept {
    if (count_ && points_[count_ - 1].offset >= offset) {  // the same frame (or earlier: moved up to it)
        points_[count_ - 1].value = value;
        return true;
    }
    if (count_ >= points_.size()) return false;
    points_[count_++] = {offset, value};
    return true;
}

bool ParamValueQueue::insert(int32 offset, double value, int32* index) noexcept {
    uint32_t at = 0;
    while (at < count_ && points_[at].offset < offset) ++at;
    if (at < count_ && points_[at].offset == offset) {
        points_[at].value = value;
    } else {
        if (count_ >= points_.size()) return false;
        for (uint32_t k = count_; k > at; --k) points_[k] = points_[k - 1];
        points_[at] = {offset, value};
        ++count_;
    }
    if (index) *index = static_cast<int32>(at);
    return true;
}

// ---- ParameterChanges

ParameterChanges::ParameterChanges(uint32_t queues, uint32_t points, uint32_t slots, bool pluginMayAdd)
    : slotQueue_(slots, -1), pluginMayAdd_(pluginMayAdd) {
    queues_.reserve(queues);
    try {
        for (uint32_t k = 0; k < queues; ++k) queues_.push_back(new ParamValueQueue(points, pluginMayAdd));
    } catch (...) {
        for (ParamValueQueue* q : queues_) q->retire();
        throw;
    }
}

ParameterChanges::~ParameterChanges() {
    for (ParamValueQueue*& q : queues_) retireOnce(q);
}

tresult PLUGIN_API ParameterChanges::queryInterface(const TUID iid, void** obj) {
    return answer<Vst::IParameterChanges>(this, iid, obj);
}

Vst::IParamValueQueue* PLUGIN_API ParameterChanges::getParameterData(int32 index) {
    if (index < 0 || static_cast<uint32_t>(index) >= used_) return nullptr;
    return queues_[static_cast<uint32_t>(index)];
}

Vst::IParamValueQueue* PLUGIN_API ParameterChanges::addParameterData(const Vst::ParamID& id, int32& index) {
    if (!pluginMayAdd_) return nullptr;
    for (uint32_t k = 0; k < used_; ++k)
        if (queues_[k]->getParameterId() == id) {
            index = static_cast<int32>(k);
            return queues_[k];
        }
    if (used_ >= queues_.size()) return nullptr;
    queues_[used_]->reset(id, std::numeric_limits<uint32_t>::max());
    index = static_cast<int32>(used_);
    return queues_[used_++];
}

void ParameterChanges::clear() noexcept {
    for (uint32_t k = 0; k < used_; ++k) {
        const uint32_t slot = queues_[k]->slot();
        if (slot < slotQueue_.size()) slotQueue_[slot] = -1;
    }
    used_ = 0;
}

bool ParameterChanges::add(uint32_t slot, Vst::ParamID id, int32 offset, double value) noexcept {
    if (slot >= slotQueue_.size()) return false;
    int32_t q = slotQueue_[slot];
    if (q < 0) {
        if (used_ >= queues_.size()) return false;
        q = static_cast<int32_t>(used_++);
        queues_[static_cast<uint32_t>(q)]->reset(id, slot);
        slotQueue_[slot] = q;
    }
    return queues_[static_cast<uint32_t>(q)]->append(offset, value);
}

// ---- ComponentHandler

tresult PLUGIN_API ComponentHandler::queryInterface(const TUID iid, void** obj) {
    return answer<Vst::IComponentHandler>(this, iid, obj);
}

tresult PLUGIN_API ComponentHandler::performEdit(Vst::ParamID id, Vst::ParamValue value) {
    HandlerTarget* t = target_.load();
    return t ? t->edit(id, value) : kResultFalse;
}

tresult PLUGIN_API ComponentHandler::restartComponent(int32 flags) {
    HandlerTarget* t = target_.load();
    if (!t) return kResultFalse;
    t->restart(flags);
    return kResultOk;
}

// ---- ConnectionProxy

ConnectionProxy::ConnectionProxy(Vst::IConnectionPoint* target, ProxyOwner* owner) noexcept
    : target_(target), owner_(owner) {
    if (target) target->addRef();
}

ConnectionProxy::~ConnectionProxy() { detach(); }

tresult PLUGIN_API ConnectionProxy::queryInterface(const TUID iid, void** obj) {
    return answer<Vst::IConnectionPoint>(this, iid, obj);
}

tresult PLUGIN_API ConnectionProxy::notify(Vst::IMessage* message) {
    ProxyOwner* owner = owner_.load(std::memory_order_acquire);
    if (!owner || !message) return kResultFalse;
    if (!owner->onMainThread()) {
        owner->droppedMessage();
        return kResultFalse;
    }
    // On the main thread, where detach() also runs: the target cannot go while it is used.
    Vst::IConnectionPoint* target = target_.load(std::memory_order_acquire);
    if (!target) return kResultFalse;
    try {
        return target->notify(message);
    } catch (...) {
        return kInternalError;
    }
}

void ConnectionProxy::detach() noexcept {
    owner_.store(nullptr, std::memory_order_release);
    if (Vst::IConnectionPoint* t = target_.exchange(nullptr, std::memory_order_acq_rel)) {
        try {
            t->release();
        } catch (...) {
        }
    }
}

// ---- AttributeList

namespace {
constexpr size_t kMaxAttributes = 128;
constexpr size_t kMaxAttributeId = 128;
constexpr size_t kMaxAttributeString = 65536;          // UTF-16 units
constexpr size_t kMaxAttributeBinary = 16u << 20;      // all binary values together
}  // namespace

tresult PLUGIN_API AttributeList::queryInterface(const TUID iid, void** obj) {
    return answer<Vst::IAttributeList>(this, iid, obj);
}

AttributeList::Entry* AttributeList::find(AttrID id) noexcept {
    if (!id) return nullptr;
    const size_t n = strnlen(id, kMaxAttributeId + 1);
    if (n > kMaxAttributeId) return nullptr;
    for (Entry& e : entries_)
        if (e.id.size() == n && std::memcmp(e.id.data(), id, n) == 0) return &e;
    return nullptr;
}

AttributeList::Entry* AttributeList::slot(AttrID id) {
    if (!id) return nullptr;
    const size_t n = strnlen(id, kMaxAttributeId + 1);
    if (n == 0 || n > kMaxAttributeId) return nullptr;
    if (Entry* e = find(id)) {
        binaryBytes_ -= e->b.size();
        e->b.clear();
        e->s.clear();
        return e;
    }
    if (entries_.size() >= kMaxAttributes) return nullptr;
    entries_.emplace_back();
    entries_.back().id.assign(id, n);
    return &entries_.back();
}

tresult PLUGIN_API AttributeList::setInt(AttrID id, int64 value) {
    if (!onMain()) return kResultFalse;
    try {
        Entry* e = slot(id);
        if (!e) return kResultFalse;
        e->kind = Kind::Int;
        e->i = value;
        return kResultOk;
    } catch (...) {
        return kOutOfMemory;
    }
}

tresult PLUGIN_API AttributeList::getInt(AttrID id, int64& value) {
    const Entry* e = find(id);
    if (!e || e->kind != Kind::Int) return kResultFalse;
    value = e->i;
    return kResultOk;
}

tresult PLUGIN_API AttributeList::setFloat(AttrID id, double value) {
    if (!onMain()) return kResultFalse;
    try {
        Entry* e = slot(id);
        if (!e) return kResultFalse;
        e->kind = Kind::Float;
        e->f = value;
        return kResultOk;
    } catch (...) {
        return kOutOfMemory;
    }
}

tresult PLUGIN_API AttributeList::getFloat(AttrID id, double& value) {
    const Entry* e = find(id);
    if (!e || e->kind != Kind::Float) return kResultFalse;
    value = e->f;
    return kResultOk;
}

tresult PLUGIN_API AttributeList::setString(AttrID id, const Vst::TChar* string) {
    if (!onMain()) return kResultFalse;
    if (!string) return kInvalidArgument;
    size_t n = 0;
    while (n <= kMaxAttributeString && string[n]) ++n;
    if (n > kMaxAttributeString) return kResultFalse;
    try {
        Entry* e = slot(id);
        if (!e) return kResultFalse;
        e->kind = Kind::String;
        e->s.assign(reinterpret_cast<const char16_t*>(string), n);
        return kResultOk;
    } catch (...) {
        return kOutOfMemory;
    }
}

tresult PLUGIN_API AttributeList::getString(AttrID id, Vst::TChar* string, uint32 sizeInBytes) {
    const Entry* e = find(id);
    if (!e || e->kind != Kind::String || !string) return kResultFalse;
    const size_t room = sizeInBytes / sizeof(Vst::TChar);
    if (room == 0) return kResultFalse;
    const size_t n = std::min(e->s.size(), room - 1);
    if (n) std::memcpy(string, e->s.data(), n * sizeof(Vst::TChar));
    string[n] = 0;
    return kResultOk;
}

tresult PLUGIN_API AttributeList::setBinary(AttrID id, const void* data, uint32 sizeInBytes) {
    if (!onMain()) return kResultFalse;
    if (sizeInBytes && !data) return kInvalidArgument;
    const Entry* old = find(id);
    const size_t freed = old ? old->b.size() : 0;
    if (binaryBytes_ - freed + sizeInBytes > kMaxAttributeBinary) return kResultFalse;
    try {
        Entry* e = slot(id);
        if (!e) return kResultFalse;
        e->kind = Kind::Binary;
        const auto* b = static_cast<const uint8_t*>(data);
        e->b.assign(b, b + sizeInBytes);
        binaryBytes_ += sizeInBytes;
        return kResultOk;
    } catch (...) {
        return kOutOfMemory;
    }
}

tresult PLUGIN_API AttributeList::getBinary(AttrID id, const void*& data, uint32& sizeInBytes) {
    const Entry* e = find(id);
    if (!e || e->kind != Kind::Binary) return kResultFalse;
    data = e->b.data();
    sizeInBytes = static_cast<uint32>(e->b.size());
    return kResultOk;
}

// ---- Message

Message::Message(std::thread::id mainThread) : main_(mainThread), attributes_(new AttributeList(mainThread)) {}
Message::~Message() { releaseOnce(attributes_); }

tresult PLUGIN_API Message::queryInterface(const TUID iid, void** obj) { return answer<Vst::IMessage>(this, iid, obj); }

void PLUGIN_API Message::setMessageID(FIDString id) {
    if (std::this_thread::get_id() != main_) return;  // it allocates: main thread only
    try {
        if (!id) {
            id_.clear();
            return;
        }
        const size_t n = strnlen(id, 257);
        if (n > 256) return;  // over-long: left as it was
        id_.assign(id, n);
    } catch (...) {
    }
}

// ---- HostApplication

tresult PLUGIN_API HostApplication::queryInterface(const TUID iid, void** obj) {
    return answer<Vst::IHostApplication>(this, iid, obj);
}

tresult PLUGIN_API HostApplication::getName(Vst::String128 name) {
    if (!name) return kInvalidArgument;
    const char* text = "C.A.W";
    size_t k = 0;
    for (; text[k] && k < 127; ++k) name[k] = static_cast<Vst::TChar>(text[k]);
    name[k] = 0;
    return kResultOk;
}

tresult PLUGIN_API HostApplication::createInstance(TUID cid, TUID iid, void** obj) {
    if (!obj) return kInvalidArgument;
    *obj = nullptr;
    if (!cid || !iid) return kInvalidArgument;
    const std::thread::id main = main_.load(std::memory_order_acquire);
    if (std::this_thread::get_id() != main) return kResultFalse;  // it allocates: never on the audio thread
    try {
        FUnknown* made = nullptr;
        if (FUnknownPrivate::iidEqual(cid, Vst::IMessage::iid)) made = static_cast<Vst::IMessage*>(new Message(main));
        else if (FUnknownPrivate::iidEqual(cid, Vst::IAttributeList::iid))
            made = static_cast<Vst::IAttributeList*>(new AttributeList(main));
        else return kResultFalse;
        const tresult r = made->queryInterface(iid, obj);
        made->release();  // the caller's reference is the one queryInterface added
        return r;
    } catch (...) {
        return kOutOfMemory;
    }
}

// ---- Text

std::string utf8FromUtf16(const char16* text, size_t units, size_t limit) {
    std::string out;
    if (!text) return out;
    for (size_t k = 0; k < units && text[k]; ++k) {
        uint32_t c = static_cast<uint16_t>(text[k]);
        if (c >= 0xD800 && c <= 0xDBFF && k + 1 < units && text[k + 1] >= 0xDC00 && text[k + 1] <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (static_cast<uint16_t>(text[k + 1]) - 0xDC00);
            ++k;
        } else if (c >= 0xD800 && c <= 0xDFFF) {
            c = 0xFFFD;
        }
        char b[4];
        size_t n;
        if (c < 0x80) {
            b[0] = static_cast<char>(c);
            n = 1;
        } else if (c < 0x800) {
            b[0] = static_cast<char>(0xC0 | (c >> 6));
            b[1] = static_cast<char>(0x80 | (c & 0x3F));
            n = 2;
        } else if (c < 0x10000) {
            b[0] = static_cast<char>(0xE0 | (c >> 12));
            b[1] = static_cast<char>(0x80 | ((c >> 6) & 0x3F));
            b[2] = static_cast<char>(0x80 | (c & 0x3F));
            n = 3;
        } else {
            b[0] = static_cast<char>(0xF0 | (c >> 18));
            b[1] = static_cast<char>(0x80 | ((c >> 12) & 0x3F));
            b[2] = static_cast<char>(0x80 | ((c >> 6) & 0x3F));
            b[3] = static_cast<char>(0x80 | (c & 0x3F));
            n = 4;
        }
        if (out.size() + n > limit) break;
        out.append(b, n);
    }
    return out;
}

}  // namespace vst3
}  // namespace caw::hosting

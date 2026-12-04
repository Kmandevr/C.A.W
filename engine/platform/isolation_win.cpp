// The isolated host's shared memory and wake on Windows: a paging-file section (CreateFileMapping) and an event.
#include "isolation/shm_region.h"
#include "isolation/wake.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <cstdint>
#include <cstdio>
#include <string>
#include <utility>

namespace caw::isolation {

namespace {

bool fail(std::string* error, const char* what) {
    if (error) {
        const DWORD code = GetLastError();
        char buf[32];
        std::snprintf(buf, sizeof buf, ": error %lu", static_cast<unsigned long>(code));
        *error = what;
        if (code) *error += buf;
    }
    return false;
}

std::size_t pageSize() {
    SYSTEM_INFO info;
    GetSystemInfo(&info);
    return info.dwPageSize ? info.dwPageSize : 4096;
}

void touchPages(void* data, std::size_t size, bool write) {
    const std::size_t page = pageSize();
    auto* p = static_cast<volatile unsigned char*>(data);
    unsigned char sink = 0;
    for (std::size_t i = 0; i < size; i += page) {
        if (write) p[i] = 0;
        else sink = static_cast<unsigned char>(sink ^ p[i]);
    }
    (void)sink;
}

std::wstring wide(const char* utf8) {
    const int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, nullptr, 0);
    if (n <= 0) return {};
    std::wstring w(static_cast<std::size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, w.data(), n);
    w.resize(static_cast<std::size_t>(n - 1));
    return w;
}

}  // namespace

ShmRegion::~ShmRegion() { reset(); }

ShmRegion::ShmRegion(ShmRegion&& o) noexcept { *this = std::move(o); }

ShmRegion& ShmRegion::operator=(ShmRegion&& o) noexcept {
    if (this != &o) {
        reset();
        std::swap(data_, o.data_);
        std::swap(size_, o.size_);
        std::swap(handle_, o.handle_);
        unlinkName_.swap(o.unlinkName_);
        lockError_.swap(o.lockError_);
        std::swap(sealed_, o.sealed_);
        std::swap(locked_, o.locked_);
    }
    return *this;
}

void ShmRegion::reset() noexcept {
    if (data_) UnmapViewOfFile(data_);
    if (handle_) CloseHandle(handle_);
    data_ = nullptr;
    size_ = 0;
    handle_ = invalidHandle();
    unlinkName_.clear();
    lockError_.clear();
    sealed_ = false;
    locked_ = false;
}

ShmRegion ShmRegion::create(std::size_t bytes, const char* name, std::string* error) {
    ShmRegion r;
    const std::size_t page = pageSize();
    if (bytes == 0 || bytes > kMaxRegionBytes) {
        SetLastError(0);
        fail(error, "shared region: size out of range");
        return r;
    }
    const std::size_t size = (bytes + page - 1) / page * page;
    std::wstring wname;
    if (name && *name) {
        wname = wide(name);
        if (wname.empty()) {
            fail(error, "shared region: bad name");
            return r;
        }
    }
    const auto size64 = static_cast<unsigned long long>(size);
    // Not inheritable until setInheritable(true); committed from the paging file at creation.
    r.handle_ = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE | SEC_COMMIT,
                                   static_cast<DWORD>(size64 >> 32), static_cast<DWORD>(size64 & 0xffffffffu),
                                   wname.empty() ? nullptr : wname.c_str());
    if (!r.handle_) {
        fail(error, "shared region: CreateFileMapping");
        return r;
    }
    if (!wname.empty() && GetLastError() == ERROR_ALREADY_EXISTS) {
        fail(error, "shared region: the name is taken");
        r.reset();
        return r;
    }
    void* p = MapViewOfFile(r.handle_, FILE_MAP_ALL_ACCESS, 0, 0, size);
    if (!p) {
        fail(error, "shared region: MapViewOfFile");
        r.reset();
        return r;
    }
    r.data_ = p;
    r.size_ = size;
    touchPages(p, size, true);
    return r;
}

ShmRegion ShmRegion::createIsolated(std::size_t bytes, std::string* error) {
    // A paging-file section cannot be resized by anyone holding it, so the host cannot pull pages from under the
    // engine's view.
    ShmRegion r = create(bytes, nullptr, error);
    if (!r.valid()) return r;
    r.sealed_ = true;
    // Locked so the callback never waits on a page brought back from the paging file; not fatal (VirtualLock is
    // limited by the process's minimum working set).
    r.locked_ = VirtualLock(r.data_, r.size_) != 0;
    if (!r.locked_) r.lockError_ = "VirtualLock: error " + std::to_string(GetLastError());
    return r;
}

ShmRegion ShmRegion::attach(NativeHandle handle, std::size_t maxBytes, std::string* error) {
    ShmRegion r;
    r.handle_ = handle;
    if (!handle || handle == INVALID_HANDLE_VALUE) {
        r.handle_ = invalidHandle();
        SetLastError(0);
        fail(error, "shared region: invalid handle");
        return r;
    }
    // The whole section; its size comes from the system, then is checked.
    void* p = MapViewOfFile(handle, FILE_MAP_ALL_ACCESS, 0, 0, 0);
    if (!p) {
        fail(error, "shared region: MapViewOfFile");
        r.reset();
        return r;
    }
    MEMORY_BASIC_INFORMATION info{};
    const std::size_t limit = maxBytes && maxBytes < kMaxRegionBytes ? maxBytes : kMaxRegionBytes;
    if (VirtualQuery(p, &info, sizeof info) != sizeof info || info.RegionSize == 0 || info.RegionSize > limit) {
        UnmapViewOfFile(p);
        SetLastError(0);
        fail(error, "shared region: size out of range");
        r.reset();
        return r;
    }
    r.data_ = p;
    r.size_ = info.RegionSize;
    touchPages(p, r.size_, false);
    return r;
}

ShmRegion ShmRegion::openNamed(const char* name, std::size_t maxBytes, std::string* error) {
    const std::wstring wname = name && *name ? wide(name) : std::wstring{};
    if (wname.empty()) {
        SetLastError(0);
        fail(error, "shared region: bad name");
        return ShmRegion{};
    }
    HANDLE h = OpenFileMappingW(FILE_MAP_ALL_ACCESS, FALSE, wname.c_str());
    if (!h) {
        fail(error, "shared region: OpenFileMapping");
        return ShmRegion{};
    }
    return attach(h, maxBytes, error);
}

bool ShmRegion::setInheritable(bool inheritable) noexcept {
    if (!handle_) return false;
    return SetHandleInformation(handle_, HANDLE_FLAG_INHERIT, inheritable ? HANDLE_FLAG_INHERIT : 0) != 0;
}

bool ShmRegion::duplicateInto(void* process, NativeHandle* out) const noexcept {
    if (!handle_ || !process || !out) return false;
    HANDLE dup = nullptr;
    // Read and write views only: no FILE_MAP_EXECUTE, and none of the section's other rights.
    if (!DuplicateHandle(GetCurrentProcess(), handle_, static_cast<HANDLE>(process), &dup,
                         FILE_MAP_READ | FILE_MAP_WRITE, FALSE, 0))
        return false;
    *out = dup;
    return true;
}

std::string handleToText(NativeHandle handle) {
    return std::to_string(static_cast<unsigned long long>(reinterpret_cast<std::uintptr_t>(handle)));
}

bool parseHandle(const char* text, NativeHandle* out) noexcept {
    if (!text || !*text) return false;
    unsigned long long v = 0;
    for (const char* p = text; *p; ++p) {
        if (*p < '0' || *p > '9') return false;
        if (v > (~0ull - 9) / 10) return false;
        v = v * 10 + static_cast<unsigned>(*p - '0');
    }
    if (v == 0 || static_cast<unsigned long long>(static_cast<std::uintptr_t>(v)) != v) return false;
    *out = reinterpret_cast<NativeHandle>(static_cast<std::uintptr_t>(v));
    return true;
}

// The wake: an auto-reset event the host inherits; SetEvent never blocks.

WakeEvent::~WakeEvent() { reset(); }
WakeEvent::WakeEvent(WakeEvent&& o) noexcept : handle_(o.handle_), valid_(o.valid_) {
    o.handle_ = invalidHandle();
    o.valid_ = false;
}
WakeEvent& WakeEvent::operator=(WakeEvent&& o) noexcept {
    if (this != &o) {
        reset();
        handle_ = o.handle_;
        valid_ = o.valid_;
        o.handle_ = invalidHandle();
        o.valid_ = false;
    }
    return *this;
}
void WakeEvent::reset() noexcept {
    if (handle_) CloseHandle(handle_);
    handle_ = invalidHandle();
    valid_ = false;
}

WakeEvent WakeEvent::create(std::string* error) {
    WakeEvent e;
    e.handle_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!e.handle_) {
        fail(error, "wake: CreateEvent");
        return e;
    }
    e.valid_ = true;
    return e;
}

WakeEvent WakeEvent::attach(NativeHandle handle, std::string* error) {
    WakeEvent e;
    if (!handle || handle == INVALID_HANDLE_VALUE) {
        SetLastError(0);
        fail(error, "wake: invalid handle");
        return e;
    }
    e.handle_ = handle;
    e.valid_ = true;
    return e;
}

bool WakeEvent::supported() noexcept { return true; }

bool WakeEvent::setInheritable(bool inheritable) noexcept {
    if (!handle_) return false;
    return SetHandleInformation(handle_, HANDLE_FLAG_INHERIT, inheritable ? HANDLE_FLAG_INHERIT : 0) != 0;
}

void WakeEvent::signal(std::atomic<uint32_t>*) noexcept {
    if (handle_) SetEvent(handle_);
}

void WakeEvent::wait(std::atomic<uint32_t>*, uint32_t, uint32_t timeoutUs) noexcept {
    if (!handle_) return;
    const DWORD ms = static_cast<DWORD>((timeoutUs + 999u) / 1000u);
    WaitForSingleObject(handle_, ms);
}

}  // namespace caw::isolation

// A shared-memory region for the isolated plug-in host: create, map, share with a child process and unmap.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

// The portable face of engine/platform/isolation_posix.cpp (memfd_create, or shm_open + ftruncate + mmap) and
// isolation_win.cpp (CreateFileMapping + MapViewOfFile). Every page is touched when a region is created or attached,
// so the audio callback never takes a page fault in it. Setup and teardown run off the audio thread: they allocate
// (the error text) and make system calls.
namespace caw::isolation {

#if defined(_WIN32)
using NativeHandle = void*;  // a HANDLE
constexpr NativeHandle invalidHandle() noexcept { return nullptr; }
#else
using NativeHandle = int;  // a file descriptor
constexpr NativeHandle invalidHandle() noexcept { return -1; }
#endif

// The largest region either side maps (the ring's layout stays far below it); a larger section is refused on attach.
inline constexpr std::size_t kMaxRegionBytes = std::size_t{64} << 20;

class ShmRegion {
public:
    ShmRegion() noexcept = default;
    ~ShmRegion();
    ShmRegion(ShmRegion&& other) noexcept;
    ShmRegion& operator=(ShmRegion&& other) noexcept;
    ShmRegion(const ShmRegion&) = delete;
    ShmRegion& operator=(const ShmRegion&) = delete;

    // A new zeroed region of `bytes` (rounded up to whole pages). Anonymous when `name` is null or empty: memfd_create
    // on Linux and Android, otherwise a shm_open name unlinked at once; an unnamed section on Windows. A name is a
    // POSIX shm name ("/caw-..."), or a Windows kernel object name ("Local\\caw-..."); Android has no named regions.
    // The handle is not inherited by children until setInheritable(true).
    static ShmRegion create(std::size_t bytes, const char* name, std::string* error);
    // The engine's region for an untrusted host (Isolated). Linux and Android: a memfd sealed against shrinking and
    // growing (F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL, read back with F_GET_SEALS), so the host cannot truncate it
    // under the engine's mapping, which would raise SIGBUS in the callback; Windows: a paging-file section, which no
    // holder can resize. Refused (an error) where sealing is not available: other POSIX systems, a kernel without
    // memfd sealing. The mapping is then locked in memory (mlock, VirtualLock); failing that is not fatal and is
    // reported by locked() and lockError(). create() above gives no such guarantee: never share it with a host.
    static ShmRegion createIsolated(std::size_t bytes, std::string* error);
    // Maps a region whose handle this process received (inherited from its parent, or duplicated into it). Its size
    // is read from the system, not trusted from the peer: one over `maxBytes` (or kMaxRegionBytes) is refused.
    // The region takes ownership of the handle, also on failure.
    static ShmRegion attach(NativeHandle handle, std::size_t maxBytes, std::string* error);
    // Opens a named region another process created.
    static ShmRegion openNamed(const char* name, std::size_t maxBytes, std::string* error);

    bool valid() const noexcept { return data_ != nullptr; }
    void* data() const noexcept { return data_; }
    std::size_t size() const noexcept { return size_; }
    NativeHandle handle() const noexcept { return handle_; }
    bool sealed() const noexcept { return sealed_; }  // the other process cannot resize it (createIsolated)
    bool locked() const noexcept { return locked_; }  // locked in memory (createIsolated)
    const std::string& lockError() const noexcept { return lockError_; }  // why not, when not

    // Whether a child process started from now on inherits the handle (POSIX: FD_CLOEXEC cleared; Windows:
    // HANDLE_FLAG_INHERIT). Turn it back off once the child has started.
    bool setInheritable(bool inheritable) noexcept;
#if defined(_WIN32)
    // Duplicates the handle into another process (a HANDLE with PROCESS_DUP_HANDLE), for a host started without
    // inheritance; the value is valid in that process only.
    bool duplicateInto(void* process, NativeHandle* out) const noexcept;
#endif

    // Unmaps and closes; a no-op on an invalid region.
    void reset() noexcept;

private:
    void* data_ = nullptr;
    std::size_t size_ = 0;
    NativeHandle handle_ = invalidHandle();
    std::string unlinkName_;  // POSIX: a named region this side created, unlinked on reset
    std::string lockError_;
    bool sealed_ = false;
    bool locked_ = false;
};

// A handle as text for a child's command line, and back (decimal). parseHandle refuses anything else.
std::string handleToText(NativeHandle handle);
bool parseHandle(const char* text, NativeHandle* out) noexcept;

}  // namespace caw::isolation

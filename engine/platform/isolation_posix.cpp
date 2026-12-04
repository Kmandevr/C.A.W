// The isolated host's shared memory and wake on Linux, Android and other POSIX systems: memfd or shm_open, futex.
#include "isolation/shm_region.h"
#include "isolation/wake.h"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdio>
#include <cstring>
#include <utility>
#include <thread>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__linux__) || defined(__ANDROID__)
#include <linux/futex.h>
#include <sys/syscall.h>
#include <time.h>
#define CAW_ISOLATION_FUTEX 1
#endif

namespace caw::isolation {

namespace {

// memfd seals (linux/fcntl.h), spelled out for C libraries whose headers predate them.
#if defined(F_ADD_SEALS)
constexpr int kAddSeals = F_ADD_SEALS;
constexpr int kGetSeals = F_GET_SEALS;
constexpr int kSealSeal = F_SEAL_SEAL;
constexpr int kSealShrink = F_SEAL_SHRINK;
constexpr int kSealGrow = F_SEAL_GROW;
#else
constexpr int kAddSeals = 1024 + 9;
constexpr int kGetSeals = 1024 + 10;
constexpr int kSealSeal = 0x1;
constexpr int kSealShrink = 0x2;
constexpr int kSealGrow = 0x4;
#endif

bool fail(std::string* error, const char* what) {
    if (error) {
        *error = what;
        if (errno) {
            *error += ": ";
            *error += std::strerror(errno);
        }
    }
    return false;
}

std::size_t pageSize() {
    const long p = sysconf(_SC_PAGESIZE);
    return p > 0 ? static_cast<std::size_t>(p) : 4096;
}

// Every page mapped now, so the audio callback never faults in the region. Writing dirties the creator's fresh
// pages; the attaching side reads (the pages already exist, and the peer may be writing them).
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

int mapFlags() {
#if defined(MAP_POPULATE)
    return MAP_SHARED | MAP_POPULATE;
#else
    return MAP_SHARED;
#endif
}

int anonymousFd() {
#if defined(SYS_memfd_create)
    // The raw call: older Android API levels have the system call but no libc wrapper. 1 is MFD_CLOEXEC.
    const long fd = syscall(SYS_memfd_create, "caw-isolation", 1u);
    if (fd >= 0) return static_cast<int>(fd);
#endif
#if !defined(__ANDROID__)
    // A unique shm_open name, unlinked at once: only the descriptor keeps the region.
    static std::atomic<unsigned> counter{0};
    for (int attempt = 0; attempt < 16; ++attempt) {
        char name[48];
        std::snprintf(name, sizeof name, "/caw-iso-%ld-%u", static_cast<long>(getpid()),
                      counter.fetch_add(1, std::memory_order_relaxed));
        const int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
        if (fd >= 0) {
            shm_unlink(name);
            return fd;
        }
        if (errno != EEXIST) break;
    }
#endif
    return -1;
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
    if (data_) munmap(data_, size_);
    if (handle_ >= 0) close(handle_);
#if !defined(__ANDROID__)
    if (!unlinkName_.empty()) shm_unlink(unlinkName_.c_str());
#endif
    data_ = nullptr;
    size_ = 0;
    handle_ = invalidHandle();
    unlinkName_.clear();
    lockError_.clear();
    sealed_ = false;
    locked_ = false;
}

ShmRegion ShmRegion::create(std::size_t bytes, const char* name, std::string* error) {
    errno = 0;
    ShmRegion r;
    const std::size_t page = pageSize();
    if (bytes == 0 || bytes > kMaxRegionBytes) {
        fail(error, "shared region: size out of range");
        return r;
    }
    const std::size_t size = (bytes + page - 1) / page * page;
    if (name && *name) {
#if defined(__ANDROID__)
        fail(error, "shared region: Android has no named regions");
        return r;
#else
        r.handle_ = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
        if (r.handle_ < 0) {
            fail(error, "shared region: shm_open");
            return r;
        }
        r.unlinkName_ = name;
#endif
    } else {
        r.handle_ = anonymousFd();
        if (r.handle_ < 0) {
            fail(error, "shared region: no anonymous shared memory (memfd_create, shm_open)");
            return r;
        }
    }
    if (ftruncate(r.handle_, static_cast<off_t>(size)) != 0) {
        fail(error, "shared region: ftruncate");
        r.reset();
        return r;
    }
    void* p = mmap(nullptr, size, PROT_READ | PROT_WRITE, mapFlags(), r.handle_, 0);
    if (p == MAP_FAILED) {
        fail(error, "shared region: mmap");
        r.reset();
        return r;
    }
    r.data_ = p;
    r.size_ = size;
    touchPages(p, size, true);
    return r;
}

ShmRegion ShmRegion::createIsolated(std::size_t bytes, std::string* error) {
    errno = 0;
    ShmRegion r;
#if defined(SYS_memfd_create)
    const std::size_t page = pageSize();
    if (bytes == 0 || bytes > kMaxRegionBytes) {
        fail(error, "shared region: size out of range");
        return r;
    }
    const std::size_t size = (bytes + page - 1) / page * page;
    // MFD_CLOEXEC | MFD_ALLOW_SEALING (the raw call: older Android API levels have no libc wrapper).
    const long fd = syscall(SYS_memfd_create, "caw-isolation", 0x1u | 0x2u);
    if (fd < 0) {
        fail(error, "shared region: memfd_create with sealing");
        return r;
    }
    r.handle_ = static_cast<int>(fd);
    if (ftruncate(r.handle_, static_cast<off_t>(size)) != 0) {
        fail(error, "shared region: ftruncate");
        r.reset();
        return r;
    }
    // Sealed before it is shared: nobody (the host included) can shrink or grow it, or remove the seals.
    constexpr int kSeals = kSealShrink | kSealGrow | kSealSeal;
    if (fcntl(r.handle_, kAddSeals, kSeals) != 0 || (fcntl(r.handle_, kGetSeals) & kSeals) != kSeals) {
        fail(error, "shared region: sealing the memfd");
        r.reset();
        return r;
    }
    void* p = mmap(nullptr, size, PROT_READ | PROT_WRITE, mapFlags(), r.handle_, 0);
    if (p == MAP_FAILED) {
        fail(error, "shared region: mmap");
        r.reset();
        return r;
    }
    r.data_ = p;
    r.size_ = size;
    r.sealed_ = true;
    touchPages(p, size, true);
    // Locked so the callback never waits on a page brought back from swap or compressed memory; not fatal.
    errno = 0;
    r.locked_ = mlock(p, size) == 0;
    if (!r.locked_) r.lockError_ = std::string("mlock: ") + std::strerror(errno);
    return r;
#else
    (void)bytes;
    fail(error, "shared region: no sealable shared memory on this system (memfd_create): Isolated is unavailable");
    return r;
#endif
}

ShmRegion ShmRegion::attach(NativeHandle handle, std::size_t maxBytes, std::string* error) {
    errno = 0;
    ShmRegion r;
    r.handle_ = handle;
    if (handle < 0) {
        fail(error, "shared region: invalid descriptor");
        return r;
    }
    struct stat st {};
    if (fstat(handle, &st) != 0) {
        fail(error, "shared region: fstat");
        r.reset();
        return r;
    }
    const std::size_t limit = maxBytes && maxBytes < kMaxRegionBytes ? maxBytes : kMaxRegionBytes;
    if (st.st_size <= 0 || static_cast<unsigned long long>(st.st_size) > limit) {
        fail(error, "shared region: size out of range");
        r.reset();
        return r;
    }
    const auto size = static_cast<std::size_t>(st.st_size);
    void* p = mmap(nullptr, size, PROT_READ | PROT_WRITE, mapFlags(), handle, 0);
    if (p == MAP_FAILED) {
        fail(error, "shared region: mmap");
        r.reset();
        return r;
    }
    r.data_ = p;
    r.size_ = size;
    touchPages(p, size, false);
    return r;
}

ShmRegion ShmRegion::openNamed(const char* name, std::size_t maxBytes, std::string* error) {
    errno = 0;
#if defined(__ANDROID__)
    (void)name;
    (void)maxBytes;
    fail(error, "shared region: Android has no named regions");
    return ShmRegion{};
#else
    const int fd = name && *name ? shm_open(name, O_RDWR, 0) : -1;
    if (fd < 0) {
        fail(error, "shared region: shm_open");
        return ShmRegion{};
    }
    return attach(fd, maxBytes, error);
#endif
}

bool ShmRegion::setInheritable(bool inheritable) noexcept {
    if (handle_ < 0) return false;
    const int flags = fcntl(handle_, F_GETFD);
    if (flags < 0) return false;
    return fcntl(handle_, F_SETFD, inheritable ? (flags & ~FD_CLOEXEC) : (flags | FD_CLOEXEC)) == 0;
}

std::string handleToText(NativeHandle handle) { return std::to_string(handle); }

bool parseHandle(const char* text, NativeHandle* out) noexcept {
    if (!text || !*text) return false;
    long long v = 0;
    for (const char* p = text; *p; ++p) {
        if (*p < '0' || *p > '9') return false;
        v = v * 10 + (*p - '0');
        if (v > INT_MAX) return false;
    }
    *out = static_cast<int>(v);
    return true;
}

// The wake: a futex on the shared wake word (not FUTEX_PRIVATE: the waiter is another process), no object to pass.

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
    if (handle_ >= 0) close(handle_);
    handle_ = invalidHandle();
    valid_ = false;
}

WakeEvent WakeEvent::create(std::string*) {
    WakeEvent e;
    e.valid_ = true;
    return e;
}

WakeEvent WakeEvent::attach(NativeHandle handle, std::string*) {
    if (handle >= 0) close(handle);  // no object on this platform
    WakeEvent e;
    e.valid_ = true;
    return e;
}

bool WakeEvent::supported() noexcept {
#if defined(CAW_ISOLATION_FUTEX)
    return true;
#else
    return false;
#endif
}

bool WakeEvent::setInheritable(bool) noexcept { return true; }

void WakeEvent::signal(std::atomic<uint32_t>* word) noexcept {
#if defined(CAW_ISOLATION_FUTEX)
    static_assert(sizeof(std::atomic<uint32_t>) == sizeof(uint32_t));
    syscall(SYS_futex, reinterpret_cast<uint32_t*>(word), FUTEX_WAKE, 1, nullptr, nullptr, 0);
#else
    (void)word;
#endif
}

void WakeEvent::wait(std::atomic<uint32_t>* word, uint32_t expected, uint32_t timeoutUs) noexcept {
#if defined(CAW_ISOLATION_FUTEX)
    timespec ts{};
    ts.tv_sec = static_cast<time_t>(timeoutUs / 1000000u);
    ts.tv_nsec = static_cast<long>(timeoutUs % 1000000u) * 1000L;
    syscall(SYS_futex, reinterpret_cast<uint32_t*>(word), FUTEX_WAIT, expected, &ts, nullptr, 0);
#else
    (void)word;
    (void)expected;
    std::this_thread::sleep_for(std::chrono::microseconds(timeoutUs));
#endif
}

}  // namespace caw::isolation

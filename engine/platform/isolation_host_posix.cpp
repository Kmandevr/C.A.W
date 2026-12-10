// The isolated plug-in host's process and control channel on Linux, Android and other POSIX systems.
#include "isolation/host_process.h"

#include <atomic>
#include <cerrno>
#include <cstddef>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <thread>

#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__linux__) || defined(__ANDROID__)
#include <sys/prctl.h>
#include <sys/syscall.h>
#if defined(__ANDROID__)
#include <android/api-level.h>
#endif
#endif

namespace caw::isolation {

namespace {

bool fail(std::string* error, const char* what, int code) {
    if (error) {
        *error = what;
        if (code) {
            *error += ": ";
            *error += std::strerror(code);
        }
    }
    return false;
}

int sendFlags() {
#if defined(MSG_NOSIGNAL)
    return MSG_NOSIGNAL;
#else
    return 0;
#endif
}

int statusToCode(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

}  // namespace

// --- ControlChannel ---

ControlChannel::~ControlChannel() { reset(); }

ControlChannel::ControlChannel(ControlChannel&& o) noexcept : in_(o.in_), out_(o.out_) {
    o.in_ = o.out_ = invalidHandle();
}

ControlChannel& ControlChannel::operator=(ControlChannel&& o) noexcept {
    if (this != &o) {
        reset();
        in_ = o.in_;
        out_ = o.out_;
        o.in_ = o.out_ = invalidHandle();
    }
    return *this;
}

void ControlChannel::closeHandle(NativeHandle h) noexcept {
    if (h >= 0) ::close(h);
}

void ControlChannel::reset() noexcept {
    closeHandle(in_);
    if (out_ != in_) closeHandle(out_);
    in_ = out_ = invalidHandle();
}

bool ControlChannel::valid() const noexcept { return in_ >= 0 && out_ >= 0; }

bool ControlChannel::createPair(ControlChannel* parent, NativeHandle* childIn, NativeHandle* childOut,
                                std::string* error) {
    int fds[2] = {-1, -1};
    int type = SOCK_STREAM;
#if defined(SOCK_CLOEXEC)
    type |= SOCK_CLOEXEC;
#endif
    if (::socketpair(AF_UNIX, type, 0, fds) != 0) return fail(error, "socketpair failed", errno);
    for (int fd : fds) {
        ::fcntl(fd, F_SETFD, FD_CLOEXEC);
#if defined(SO_NOSIGPIPE)
        const int one = 1;
        ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    }
    *parent = adopt(fds[0], fds[0]);
    *childIn = fds[1];
    *childOut = fds[1];
    return true;
}

ControlChannel ControlChannel::adopt(NativeHandle in, NativeHandle out) noexcept {
    ControlChannel c;
    c.in_ = in;
    c.out_ = out;
    return c;
}

ControlChannel::Io ControlChannel::readExact(void* data, std::size_t n, int timeoutMs,
                                             const std::atomic<bool>* cancel) noexcept {
    auto* p = static_cast<unsigned char*>(data);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs < 0 ? 0 : timeoutMs);
    while (n > 0) {
        if (cancel && cancel->load(std::memory_order_acquire)) return Io::Cancelled;
        int wait = -1;
        if (timeoutMs >= 0) {
            const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - std::chrono::steady_clock::now()).count();
            wait = left > 0 ? static_cast<int>(left) : 0;
        }
        const bool sliced = cancel && (wait < 0 || wait > kCancelSliceMs);
        if (sliced) wait = kCancelSliceMs;
        pollfd pfd{in_, POLLIN, 0};
        const int r = ::poll(&pfd, 1, wait);
        if (r < 0) {
            if (errno == EINTR) continue;
            return Io::Error;
        }
        if (r == 0) {
            if (sliced) continue;  // a slice, not the deadline
            return Io::Timeout;
        }
        const ssize_t got = ::recv(in_, p, n, 0);
        if (got == 0) return Io::Closed;
        if (got < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            return errno == ECONNRESET ? Io::Closed : Io::Error;
        }
        p += got;
        n -= static_cast<std::size_t>(got);
    }
    return Io::Ok;
}

ControlChannel::Io ControlChannel::writeAll(const void* data, std::size_t n) noexcept {
    const auto* p = static_cast<const unsigned char*>(data);
    while (n > 0) {
        const ssize_t put = ::send(out_, p, n, sendFlags());
        if (put < 0) {
            if (errno == EINTR) continue;
            return errno == EPIPE || errno == ECONNRESET ? Io::Closed : Io::Error;
        }
        p += put;
        n -= static_cast<std::size_t>(put);
    }
    return Io::Ok;
}

// --- HostProcess ---

namespace {

std::atomic<bool> gForceFdList{false};

#if defined(__linux__) || defined(__ANDROID__)
// pidfd system calls (Linux 5.3 and 5.1), spelled out for C libraries whose headers predate them.
#if defined(SYS_pidfd_open)
constexpr long kPidfdOpen = SYS_pidfd_open;
#else
constexpr long kPidfdOpen = 434;
#endif
#if defined(SYS_pidfd_send_signal)
constexpr long kPidfdSendSignal = SYS_pidfd_send_signal;
#else
constexpr long kPidfdSendSignal = 424;
#endif
#if defined(SYS_close_range)
constexpr long kCloseRange = SYS_close_range;
#else
constexpr long kCloseRange = 436;
#endif

// Which of those system calls this process may make. On Android the app's seccomp filter kills the process
// (SIGSYS) on a call it does not allow, and it allows these only from a release on: [Fact, AOSP bionic libc/
// SECCOMP_*_COMMON.TXT and SYSCALLS.TXT on the android11..14-release branches, read 2026-12-10] pidfd_open from
// Android 11 (API 30), pidfd_send_signal from 12 (31), close_range from 13 (33). Elsewhere a kernel without one
// answers ENOSYS and the fallbacks (the /proc/self/fd listing, kill) run. Read once, before any fork: the child
// calls only async-signal-safe functions.
struct SyscallsAllowed {
    bool pidfdOpen = true, pidfdSendSignal = true, closeRange = true;
};
const SyscallsAllowed& syscallsAllowed() {
    static const SyscallsAllowed allowed = [] {
        SyscallsAllowed a;
#if defined(__ANDROID__)
        const int level = android_get_device_api_level();  // -1 when unknown: none of them
        a.pidfdOpen = level >= 30;
        a.pidfdSendSignal = level >= 31;
        a.closeRange = level >= 33;
#endif
        return a;
    }();
    return allowed;
}

// One getdents64 record (linux_dirent64), read field by field from the buffer.
struct Dirent64Head {
    uint64_t ino;
    int64_t off;
    unsigned short reclen;
    unsigned char type;
};

// In the child: closes every descriptor at or above `from` that /proc/self/fd lists, except `dirFd`, then `dirFd`.
// Async-signal-safe: a buffer on the stack, raw system calls, no allocation.
bool closeListed(int dirFd, int from) {
    if (dirFd < 0) return false;
    alignas(8) char buf[4096];
    for (;;) {
        const long n = ::syscall(SYS_getdents64, dirFd, buf, sizeof buf);
        if (n < 0) return false;
        if (n == 0) break;
        for (long pos = 0; pos < n;) {
            Dirent64Head head;
            std::memcpy(&head, buf + pos, sizeof head);
            const char* name = buf + pos + offsetof(Dirent64Head, type) + 1;
            int fd = 0;
            bool number = *name != '\0';
            for (const char* c = name; *c; ++c) {
                if (*c < '0' || *c > '9') {
                    number = false;
                    break;
                }
                fd = fd * 10 + (*c - '0');
            }
            if (number && fd >= from && fd != dirFd) ::close(fd);
            if (head.reclen == 0) return false;
            pos += head.reclen;
        }
    }
    ::close(dirFd);
    return true;
}
#endif

}  // namespace

void forceFdListCloseForTest(bool on) noexcept { gForceFdList.store(on, std::memory_order_relaxed); }

HostProcess::~HostProcess() {
    if (started_ && !reaped_) {
        kill();
        wait(-1);
    }
    if (pidfd_ >= 0) ::close(pidfd_);
}

bool HostProcess::start(const std::string& path, const std::vector<std::string>& args,
                        const std::vector<HostHandle>& handles, std::string* error) {
    if (started_) return fail(error, "host already started", 0);
    // Everything the child needs is prepared before fork: after it, the child calls only async-signal-safe functions.
    std::vector<std::string> words{path};
    for (const std::string& a : args) {
        std::string w = a;
        for (std::size_t i = 0; i < handles.size(); ++i)
            if (a == handleArg(i)) w = std::to_string(3 + i);
        words.push_back(std::move(w));
    }
    std::vector<char*> argv;
    for (std::string& w : words) argv.push_back(w.data());
    argv.push_back(nullptr);
    const int count = static_cast<int>(handles.size());
    std::vector<int> source(handles.size());
    for (int i = 0; i < count; ++i) source[i] = handles[i].handle;
    const int firstFree = 3 + count;
    std::vector<int> moved(handles.size(), -1);
    rlimit lim{};
    int maxFd = 65536;
    if (::getrlimit(RLIMIT_NOFILE, &lim) == 0 && lim.rlim_cur != RLIM_INFINITY && lim.rlim_cur < 1048576)
        maxFd = static_cast<int>(lim.rlim_cur);
    const bool forceList = gForceFdList.load(std::memory_order_relaxed);
#if defined(__linux__) || defined(__ANDROID__)
    const bool closeRangeAllowed = syscallsAllowed().closeRange;
#endif
    int dirFd = -1;
#if defined(__linux__) || defined(__ANDROID__)
    dirFd = ::open("/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
#endif
    const pid_t parent = ::getpid();
    sigset_t all, old;
    sigfillset(&all);
    // No handler of this process may run in the child between fork and exec: every signal blocked across fork.
    ::pthread_sigmask(SIG_SETMASK, &all, &old);

    const pid_t pid = ::fork();
    if (pid == 0) {
        for (int sig = 1; sig < NSIG; ++sig) {
            struct sigaction dfl;
            std::memset(&dfl, 0, sizeof dfl);
            dfl.sa_handler = SIG_DFL;
            ::sigaction(sig, &dfl, nullptr);  // fails harmlessly for SIGKILL, SIGSTOP and reserved signals
        }
        // Each handle (and the listing's directory) first above the target range, so no dup2 below overwrites one
        // not yet moved; then each into place.
        if (dirFd >= 0 && dirFd < firstFree) dirFd = ::fcntl(dirFd, F_DUPFD_CLOEXEC, firstFree);
        for (int i = 0; i < count; ++i) {
            moved[i] = ::fcntl(source[i], F_DUPFD, firstFree);
            if (moved[i] < 0) ::_exit(126);
        }
        for (int i = 0; i < count; ++i)
            if (::dup2(moved[i], 3 + i) < 0) ::_exit(126);  // dup2 clears close-on-exec on the new descriptor
        bool closed = false;
#if defined(__linux__) || defined(__ANDROID__)
        if (!forceList && closeRangeAllowed)
            closed = ::syscall(kCloseRange, static_cast<unsigned>(firstFree), ~0u, 0u) == 0;
        if (!closed) closed = closeListed(dirFd, firstFree);
#else
        (void)forceList;
        (void)dirFd;
#endif
        if (!closed)
            for (int fd = firstFree; fd < maxFd; ++fd) ::close(fd);
#if defined(__linux__) || defined(__ANDROID__)
        ::prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (::getppid() != parent) ::_exit(125);  // the parent died before the line above
#else
        (void)parent;
#endif
        ::sigprocmask(SIG_SETMASK, &old, nullptr);
        ::execv(argv[0], argv.data());
        ::_exit(127);
    }
    const int forkError = errno;
    ::pthread_sigmask(SIG_SETMASK, &old, nullptr);
    if (dirFd >= 0) ::close(dirFd);
    if (pid < 0) return fail(error, "fork failed", forkError);
    pid_ = pid;
    started_ = true;
    reaped_ = false;
    exitCode_ = -1;
#if defined(__linux__) || defined(__ANDROID__)
    // Ours until reaped, so the id cannot be reused before this; the pidfd keeps naming this process after that too.
    pidfd_ = syscallsAllowed().pidfdOpen ? static_cast<int>(::syscall(kPidfdOpen, pid, 0)) : -1;
    if (pidfd_ >= 0) ::fcntl(pidfd_, F_SETFD, FD_CLOEXEC);
#endif
    return true;
}

bool HostProcess::running() noexcept {
    if (!started_ || reaped_) return false;
#if defined(__linux__) || defined(__ANDROID__)
    if (pidfd_ >= 0) {
        pollfd pfd{pidfd_, POLLIN, 0};
        if (::poll(&pfd, 1, 0) == 0) return true;  // readable once the process has exited
    }
#endif
    int status = 0;
    const pid_t r = ::waitpid(static_cast<pid_t>(pid_), &status, WNOHANG);
    if (r == static_cast<pid_t>(pid_)) {
        exitCode_ = statusToCode(status);
        reaped_ = true;
        return false;
    }
    if (r < 0 && errno == ECHILD) {
        reaped_ = true;
        return false;
    }
    return true;
}

void HostProcess::kill() noexcept {
    if (!started_ || reaped_) return;
#if defined(__linux__) || defined(__ANDROID__)
    if (pidfd_ >= 0 && syscallsAllowed().pidfdSendSignal &&
        ::syscall(kPidfdSendSignal, pidfd_, SIGKILL, nullptr, 0u) == 0)
        return;
#endif
    ::kill(static_cast<pid_t>(pid_), SIGKILL);
}

bool HostProcess::wait(int timeoutMs) noexcept {
    if (!started_ || reaped_) return true;
    if (timeoutMs < 0) {
        int status = 0;
        pid_t r;
        do r = ::waitpid(static_cast<pid_t>(pid_), &status, 0);
        while (r < 0 && errno == EINTR);
        if (r == static_cast<pid_t>(pid_)) exitCode_ = statusToCode(status);
        reaped_ = true;
        return true;
    }
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    while (running()) {
        if (std::chrono::steady_clock::now() >= deadline) return false;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return true;
}

int64_t currentProcessId() noexcept { return ::getpid(); }

bool processAlive(int64_t pid) noexcept {
    if (pid <= 0) return false;
    if (::kill(static_cast<pid_t>(pid), 0) != 0 && errno == ESRCH) return false;
#if defined(__linux__) || defined(__ANDROID__)
    // An exited process no one has reaped yet still answers kill(0): read its state from /proc.
    std::ifstream stat("/proc/" + std::to_string(pid) + "/stat");
    if (!stat) return false;
    std::string line;
    std::getline(stat, line);
    const auto close = line.rfind(')');
    if (close == std::string::npos || close + 2 >= line.size()) return false;
    const char state = line[close + 2];
    return state != 'Z' && state != 'X';
#else
    return true;
#endif
}

void prepareHostProcess() noexcept {}

void crashForTest() noexcept { std::abort(); }

std::string engineBinaryPath() {
    Dl_info info{};
    if (dladdr(reinterpret_cast<const void*>(&engineBinaryPath), &info) == 0 || !info.dli_fname) return {};
    return info.dli_fname;
}

}  // namespace caw::isolation

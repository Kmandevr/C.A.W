// The isolated plug-in host's process and control channel on Linux, Android and other POSIX systems.
#include "isolation/host_process.h"

#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <thread>

#include <fcntl.h>
#include <poll.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__linux__) || defined(__ANDROID__)
#include <sys/prctl.h>
#include <sys/syscall.h>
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

ControlChannel::Io ControlChannel::readExact(void* data, std::size_t n, int timeoutMs) noexcept {
    auto* p = static_cast<unsigned char*>(data);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs < 0 ? 0 : timeoutMs);
    while (n > 0) {
        int wait = -1;
        if (timeoutMs >= 0) {
            const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - std::chrono::steady_clock::now()).count();
            wait = left > 0 ? static_cast<int>(left) : 0;
        }
        pollfd pfd{in_, POLLIN, 0};
        const int r = ::poll(&pfd, 1, wait);
        if (r < 0) {
            if (errno == EINTR) continue;
            return Io::Error;
        }
        if (r == 0) return Io::Timeout;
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

HostProcess::~HostProcess() {
    if (started_ && !reaped_) {
        kill();
        wait(-1);
    }
}

std::string HostProcess::childHandleText(std::size_t index, NativeHandle) { return std::to_string(3 + index); }

bool HostProcess::start(const std::string& path, const std::vector<std::string>& args,
                        const std::vector<NativeHandle>& handles, std::string* error) {
    if (started_) return fail(error, "host already started", 0);
    // Everything the child needs is prepared before fork: after it, the child calls only async-signal-safe functions.
    std::vector<std::string> words{path};
    words.insert(words.end(), args.begin(), args.end());
    std::vector<char*> argv;
    for (std::string& w : words) argv.push_back(w.data());
    argv.push_back(nullptr);
    const int count = static_cast<int>(handles.size());
    const int firstFree = 3 + count;
    std::vector<int> moved(handles.size(), -1);
    rlimit lim{};
    int maxFd = 65536;
    if (::getrlimit(RLIMIT_NOFILE, &lim) == 0 && lim.rlim_cur != RLIM_INFINITY && lim.rlim_cur < 1048576)
        maxFd = static_cast<int>(lim.rlim_cur);
    const pid_t parent = ::getpid();
    sigset_t none;
    sigemptyset(&none);

    const pid_t pid = ::fork();
    if (pid < 0) return fail(error, "fork failed", errno);
    if (pid == 0) {
        // Each handle first above the target range (so no dup2 below overwrites one not yet moved), then into place.
        for (int i = 0; i < count; ++i) {
            moved[i] = ::fcntl(handles[i], F_DUPFD, firstFree);
            if (moved[i] < 0) ::_exit(126);
        }
        for (int i = 0; i < count; ++i)
            if (::dup2(moved[i], 3 + i) < 0) ::_exit(126);  // dup2 clears close-on-exec on the new descriptor
        bool closed = false;
#if defined(SYS_close_range)
        closed = ::syscall(SYS_close_range, static_cast<unsigned>(firstFree), ~0u, 0u) == 0;
#endif
        if (!closed)
            for (int fd = firstFree; fd < maxFd; ++fd) ::close(fd);
#if defined(__linux__) || defined(__ANDROID__)
        ::prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (::getppid() != parent) ::_exit(125);  // the parent died before the line above
#else
        (void)parent;
#endif
        ::sigprocmask(SIG_SETMASK, &none, nullptr);
        ::execv(path.c_str(), argv.data());
        ::_exit(127);
    }
    pid_ = pid;
    started_ = true;
    reaped_ = false;
    exitCode_ = -1;
    return true;
}

bool HostProcess::running() noexcept {
    if (!started_ || reaped_) return false;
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
    if (started_ && !reaped_) ::kill(static_cast<pid_t>(pid_), SIGKILL);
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

}  // namespace caw::isolation

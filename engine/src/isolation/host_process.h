// Starting and watching the isolated plug-in host process, and the control channel between it and the engine.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#include "isolation/control_protocol.h"
#include "isolation/shm_region.h"

// The portable face of engine/platform/isolation_host_posix.cpp and isolation_host_win.cpp (CAW_ISOLATED_HOST).
// Everything here runs off the audio thread: it allocates and makes system calls.
namespace caw::isolation {

// One end of the control channel: a socket (POSIX: socketpair, so a write to a dead host fails with an error instead
// of raising SIGPIPE) or a pair of anonymous pipes (Windows). Never inherited by any process but the one it is passed
// to: close-on-exec, or not inheritable outside the host's handle list.
class ControlChannel {
public:
    enum class Io : uint8_t { Ok, Timeout, Closed, Error, Cancelled };
    static constexpr int kCancelSliceMs = 10;  // how often a read waiting with a cancel flag looks at it

    ControlChannel() noexcept = default;
    ~ControlChannel();
    ControlChannel(ControlChannel&& other) noexcept;
    ControlChannel& operator=(ControlChannel&& other) noexcept;
    ControlChannel(const ControlChannel&) = delete;
    ControlChannel& operator=(const ControlChannel&) = delete;

    // A connected pair: `parent` stays in this process; `childIn` and `childOut` go to the host (the same descriptor
    // on POSIX) and are closed here once it has started (closeChildEnds).
    static bool createPair(ControlChannel* parent, NativeHandle* childIn, NativeHandle* childOut, std::string* error);
    // The host's end, from the handles on its command line; takes ownership of both (one, when they are equal).
    static ControlChannel adopt(NativeHandle in, NativeHandle out) noexcept;
    static void closeHandle(NativeHandle h) noexcept;

    bool valid() const noexcept;
    // Reads exactly `n` bytes; `timeoutMs` < 0 waits for ever. Closed: the other end is gone. With `cancel`, the wait
    // looks at it every kCancelSliceMs and gives up (Cancelled) once it is set; the channel is then out of step.
    Io readExact(void* data, std::size_t n, int timeoutMs, const std::atomic<bool>* cancel = nullptr) noexcept;
    Io writeAll(const void* data, std::size_t n) noexcept;
    void reset() noexcept;

    // A whole frame: the header checked (decodeHeader), the payload read into `payload`.
    Io readFrame(ControlHeader* header, std::vector<unsigned char>* payload, int timeoutMs, std::string* error,
                 const std::atomic<bool>* cancel = nullptr);
    // The host's wait for its next request: gives up (Timeout, nothing read) only while no byte of the frame has come
    // within `firstByteMs`; once one has, the rest of the frame is waited for as readFrame(-1) would.
    Io readFrameWithin(ControlHeader* header, std::vector<unsigned char>* payload, int firstByteMs, std::string* error);

private:
    NativeHandle in_ = invalidHandle();
    NativeHandle out_ = invalidHandle();
};

// A handle given to the host, and how.
struct HostHandle {
    enum class Kind : uint8_t { Plain, Section };  // Section: Windows passes it with map read and write rights only
    NativeHandle handle = invalidHandle();
    Kind kind = Kind::Plain;
};

// The host process, seen from the engine. POSIX: fork + exec. Every signal is blocked in this thread across fork; in
// the child the handlers are reset to the default and the mask restored just before exec. The child moves the handles
// to descriptors 3, 4, ... in order and closes every other descriptor above 2 (close_range; where that fails, each
// one listed in /proc/self/fd, read with getdents64 from a directory opened before fork; without /proc, every number
// up to the descriptor limit), all with async-signal-safe calls only. On Linux and Android PR_SET_PDEATHSIG (SIGKILL)
// ties it to the thread that started it (so start it from a thread that lives as long as the host should), and the
// parent holds a pidfd (pidfd_open) to signal and watch it, falling back to the process id where the kernel has none.
// Windows: CreateProcess with exactly these handles inherited (PROC_THREAD_ATTRIBUTE_HANDLE_LIST), each an
// inheritable duplicate made for the call and closed after it (the originals are never inheritable), no console
// window, started suspended and put in its own Job Object with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE before it runs, so
// it dies when this process does (the job's only handle is this object's).
class HostProcess {
public:
    HostProcess() noexcept = default;
    ~HostProcess();  // kills and reaps a host still running
    HostProcess(const HostProcess&) = delete;
    HostProcess& operator=(const HostProcess&) = delete;

    // An argument that start() replaces with how handle `index` reads in the host (POSIX: 3 + index; Windows: the
    // inheritable duplicate's value).
    static std::string handleArg(std::size_t index);

    bool start(const std::string& path, const std::vector<std::string>& args, const std::vector<HostHandle>& handles,
               std::string* error);
    // Whether it still runs (reaps it, without waiting, when it has exited).
    bool running() noexcept;
    // The exit status once it has exited: its exit code, or 128 + the signal on POSIX.
    int exitCode() const noexcept { return exitCode_; }
    void kill() noexcept;
    // Waits up to `timeoutMs` for it to exit; true when it has (and is reaped).
    bool wait(int timeoutMs) noexcept;
    int64_t pid() const noexcept { return pid_; }

private:
    int64_t pid_ = 0;
    int exitCode_ = -1;
    bool started_ = false;
    bool reaped_ = false;
#if defined(_WIN32)
    void* process_ = nullptr;
    void* job_ = nullptr;
#else
    int pidfd_ = -1;  // Linux and Android, when the kernel has pidfd_open
#endif
};

// Tests: the POSIX child closes descriptors from its /proc/self/fd listing as if close_range had failed.
void forceFdListCloseForTest(bool on) noexcept;

int64_t currentProcessId() noexcept;
// The file of the binary that holds the engine's code (libcaw, or the executable it is linked into), as UTF-8; empty
// when the system does not say (POSIX dladdr, Windows GetModuleHandleExW and GetModuleFileNameW).
std::string engineBinaryPath();
// Whether a process with this id is running (a zombie counts as gone). For tests and diagnostics.
bool processAlive(int64_t pid) noexcept;
// The host's first call: no crash or error dialogs on Windows (SetErrorMode), nothing elsewhere.
void prepareHostProcess() noexcept;
// Ends this process abnormally at once (abort on POSIX; TerminateProcess on Windows): the host's test fault.
[[noreturn]] void crashForTest() noexcept;

}  // namespace caw::isolation

// Starting and watching the isolated plug-in host process, and the control channel between it and the engine.
#pragma once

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
    enum class Io : uint8_t { Ok, Timeout, Closed, Error };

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
    // Reads exactly `n` bytes; `timeoutMs` < 0 waits for ever. Closed: the other end is gone.
    Io readExact(void* data, std::size_t n, int timeoutMs) noexcept;
    Io writeAll(const void* data, std::size_t n) noexcept;
    void reset() noexcept;

    // A whole frame: the header checked (decodeHeader), the payload read into `payload`.
    Io readFrame(ControlHeader* header, std::vector<unsigned char>* payload, int timeoutMs, std::string* error);

private:
    NativeHandle in_ = invalidHandle();
    NativeHandle out_ = invalidHandle();
};

// The host process, seen from the engine. POSIX: fork + exec; in the child the handles are moved to descriptors 3, 4,
// ... in order, every other descriptor above 2 is closed, and on Linux and Android PR_SET_PDEATHSIG (SIGKILL) ties
// it to the thread that started it (so start it from a thread that lives as long as the host should). Windows:
// CreateProcess with exactly these handles inherited (PROC_THREAD_ATTRIBUTE_HANDLE_LIST), no console window, started
// suspended and put in its own Job Object with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE before it runs, so it dies when
// this process does (the job's only handle is this object's).
class HostProcess {
public:
    HostProcess() noexcept = default;
    ~HostProcess();  // kills and reaps a host still running
    HostProcess(const HostProcess&) = delete;
    HostProcess& operator=(const HostProcess&) = delete;

    // How handle i of `handles` reads on the host's command line (POSIX: 3 + i; Windows: its value).
    static std::string childHandleText(std::size_t index, NativeHandle handle);

    bool start(const std::string& path, const std::vector<std::string>& args, const std::vector<NativeHandle>& handles,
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
#endif
};

int64_t currentProcessId() noexcept;
// Whether a process with this id is running (a zombie counts as gone). For tests and diagnostics.
bool processAlive(int64_t pid) noexcept;
// The host's first call: no crash or error dialogs on Windows (SetErrorMode), nothing elsewhere.
void prepareHostProcess() noexcept;
// Ends this process abnormally at once (abort on POSIX; TerminateProcess on Windows): the host's test fault.
[[noreturn]] void crashForTest() noexcept;

}  // namespace caw::isolation

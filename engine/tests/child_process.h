// Test helper: relaunch this test binary as a child process (`--child NAME ...`), passing it handles to inherit.
#pragma once

#include <string>
#include <vector>

#include "isolation/shm_region.h"

namespace cawtest {

// A child started from this same executable; it runs the CAW_TEST_CHILD entry named by args[0] (test.h).
class ChildProcess {
public:
    ChildProcess() = default;
    ~ChildProcess();  // kills a child still running
    ChildProcess(const ChildProcess&) = delete;
    ChildProcess& operator=(const ChildProcess&) = delete;

    // `inherit`: handles the child gets (each must already be inheritable, ShmRegion::setInheritable); on Windows
    // only these are inherited. Arguments are plain ASCII words.
    bool start(const std::vector<std::string>& args, const std::vector<caw::isolation::NativeHandle>& inherit,
               std::string* error);
    // The child's exit code, or -1 when it did not exit within `timeoutMs` (it is then killed).
    int wait(int timeoutMs);
    bool running() const noexcept { return running_; }

private:
    bool running_ = false;
#if defined(_WIN32)
    void* process_ = nullptr;
#else
    int pid_ = -1;
#endif
};

}  // namespace cawtest

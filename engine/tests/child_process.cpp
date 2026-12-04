// Test helper: starts this test binary again as a child process (posix_spawn, or CreateProcess with a handle list).
#include "child_process.h"

#include <chrono>
#include <thread>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <csignal>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
extern char** environ;
#endif

#include "test.h"

namespace cawtest {

#if defined(_WIN32)

ChildProcess::~ChildProcess() {
    if (running_) wait(0);
}

bool ChildProcess::start(const std::vector<std::string>& args,
                         const std::vector<caw::isolation::NativeHandle>& inherit, std::string* error) {
    wchar_t path[MAX_PATH * 4];
    const DWORD n = GetModuleFileNameW(nullptr, path, static_cast<DWORD>(sizeof path / sizeof path[0]));
    if (n == 0 || n >= sizeof path / sizeof path[0]) {
        *error = "GetModuleFileName failed";
        return false;
    }
    std::wstring cmd = L"\"" + std::wstring(path) + L"\" --child";
    for (const std::string& a : args) cmd += L" " + std::wstring(a.begin(), a.end());

    std::vector<HANDLE> handles;
    for (caw::isolation::NativeHandle h : inherit)
        if (h) handles.push_back(static_cast<HANDLE>(h));
    SIZE_T attrBytes = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &attrBytes);
    std::vector<unsigned char> attrStore(attrBytes);
    auto* attrs = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attrStore.data());
    if (!InitializeProcThreadAttributeList(attrs, 1, 0, &attrBytes)) {
        *error = "InitializeProcThreadAttributeList failed";
        return false;
    }
    if (!handles.empty() &&
        !UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles.data(),
                                   handles.size() * sizeof(HANDLE), nullptr, nullptr)) {
        DeleteProcThreadAttributeList(attrs);
        *error = "UpdateProcThreadAttribute failed";
        return false;
    }
    STARTUPINFOEXW si{};
    si.StartupInfo.cb = sizeof si;
    si.lpAttributeList = attrs;
    PROCESS_INFORMATION pi{};
    std::vector<wchar_t> cmdline(cmd.begin(), cmd.end());
    cmdline.push_back(L'\0');
    const BOOL ok = CreateProcessW(path, cmdline.data(), nullptr, nullptr, handles.empty() ? FALSE : TRUE,
                                   EXTENDED_STARTUPINFO_PRESENT, nullptr, nullptr, &si.StartupInfo, &pi);
    DeleteProcThreadAttributeList(attrs);
    if (!ok) {
        *error = "CreateProcess failed: " + std::to_string(GetLastError());
        return false;
    }
    CloseHandle(pi.hThread);
    process_ = pi.hProcess;
    running_ = true;
    return true;
}

int ChildProcess::wait(int timeoutMs) {
    if (!running_) return -1;
    HANDLE p = static_cast<HANDLE>(process_);
    int code = -1;
    if (WaitForSingleObject(p, static_cast<DWORD>(timeoutMs < 0 ? 0 : timeoutMs)) == WAIT_OBJECT_0) {
        DWORD exit = 0;
        if (GetExitCodeProcess(p, &exit)) code = static_cast<int>(exit);
    } else {
        TerminateProcess(p, 99);
        WaitForSingleObject(p, INFINITE);
    }
    CloseHandle(p);
    process_ = nullptr;
    running_ = false;
    return code;
}

#else

ChildProcess::~ChildProcess() {
    if (running_) wait(0);
}

bool ChildProcess::start(const std::vector<std::string>& args, const std::vector<caw::isolation::NativeHandle>&,
                         std::string* error) {
    // Descriptors are inherited when their close-on-exec flag is clear (ShmRegion::setInheritable): good enough for a
    // test, not for the plug-in host, since any descriptor another thread opens without close-on-exec meanwhile leaks
    // into the child too.
    // TODO(B3, the host launcher): pass exactly the region and wake descriptors with posix_spawn_file_actions_adddup2
    // onto fixed numbers and close the rest (posix_spawn_file_actions_addclosefrom_np or close_range in the child, or
    // POSIX_SPAWN_CLOEXEC_DEFAULT where the platform has it), never by clearing FD_CLOEXEC in the parent.
    // Linux: the running image itself, even if a rebuild has replaced the file on disk since it started.
    std::string path;
#if defined(__linux__)
    if (access("/proc/self/exe", X_OK) == 0) path = "/proc/self/exe";
#endif
    if (path.empty() && argv0) path = argv0;
    if (path.empty()) {
        *error = "no path to this executable";
        return false;
    }
    std::vector<std::string> words{path, "--child"};
    words.insert(words.end(), args.begin(), args.end());
    std::vector<char*> argv;
    for (std::string& w : words) argv.push_back(w.data());
    argv.push_back(nullptr);
    pid_t pid = -1;
    const int rc = posix_spawn(&pid, path.c_str(), nullptr, nullptr, argv.data(), environ);
    if (rc != 0) {
        *error = "posix_spawn failed: " + std::to_string(rc);
        return false;
    }
    pid_ = pid;
    running_ = true;
    return true;
}

int ChildProcess::wait(int timeoutMs) {
    if (!running_) return -1;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    int status = 0;
    int code = -1;
    for (;;) {
        const pid_t r = waitpid(pid_, &status, WNOHANG);
        if (r == pid_) {
            code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + (WIFSIGNALED(status) ? WTERMSIG(status) : 0);
            break;
        }
        if (r < 0 || std::chrono::steady_clock::now() >= deadline) {
            kill(pid_, SIGKILL);
            waitpid(pid_, &status, 0);
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    pid_ = -1;
    running_ = false;
    return code;
}

#endif

}  // namespace cawtest

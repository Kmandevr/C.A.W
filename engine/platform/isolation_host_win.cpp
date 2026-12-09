// The isolated plug-in host's process (a Job Object that kills it with C.A.W) and control pipes on Windows.
#include "isolation/host_process.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <string>
#include <thread>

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

std::wstring wide(const std::string& utf8) {
    if (utf8.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
    std::wstring w(static_cast<std::size_t>(n > 0 ? n : 0), L'\0');
    if (n > 0) MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), w.data(), n);
    return w;
}

// One command-line word, quoted as CommandLineToArgvW and the C runtime read it back.
void appendQuoted(std::wstring& cmd, const std::wstring& word) {
    if (!word.empty() && word.find_first_of(L" \t\n\v\"") == std::wstring::npos) {
        cmd += word;
        return;
    }
    cmd += L'"';
    std::size_t slashes = 0;
    for (wchar_t ch : word) {
        if (ch == L'\\') {
            ++slashes;
        } else if (ch == L'"') {
            cmd.append(slashes * 2 + 1, L'\\');
            cmd += L'"';
            slashes = 0;
        } else {
            cmd.append(slashes, L'\\');
            cmd += ch;
            slashes = 0;
        }
    }
    cmd.append(slashes * 2, L'\\');
    cmd += L'"';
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
    if (h && h != INVALID_HANDLE_VALUE) CloseHandle(static_cast<HANDLE>(h));
}

void ControlChannel::reset() noexcept {
    closeHandle(in_);
    if (out_ != in_) closeHandle(out_);
    in_ = out_ = invalidHandle();
}

bool ControlChannel::valid() const noexcept { return in_ != nullptr && out_ != nullptr; }

bool ControlChannel::createPair(ControlChannel* parent, NativeHandle* childIn, NativeHandle* childOut,
                                std::string* error) {
    // Two anonymous pipes, none of their handles inheritable (HostProcess::start lists the host's for the host only).
    HANDLE toChildRead = nullptr, toChildWrite = nullptr, fromChildRead = nullptr, fromChildWrite = nullptr;
    if (!CreatePipe(&toChildRead, &toChildWrite, nullptr, 0)) return fail(error, "CreatePipe failed");
    if (!CreatePipe(&fromChildRead, &fromChildWrite, nullptr, 0)) {
        const bool r = fail(error, "CreatePipe failed");
        CloseHandle(toChildRead);
        CloseHandle(toChildWrite);
        return r;
    }
    *parent = adopt(fromChildRead, toChildWrite);
    *childIn = toChildRead;
    *childOut = fromChildWrite;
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
        if (timeoutMs >= 0 || cancel) {
            // Anonymous pipes have no timed read: wait for bytes with PeekNamedPipe first.
            DWORD avail = 0;
            if (!PeekNamedPipe(static_cast<HANDLE>(in_), nullptr, 0, nullptr, &avail, nullptr))
                return GetLastError() == ERROR_BROKEN_PIPE ? Io::Closed : Io::Error;
            if (avail == 0) {
                if (timeoutMs >= 0 && std::chrono::steady_clock::now() >= deadline) return Io::Timeout;
                Sleep(1);
                continue;
            }
        }
        DWORD got = 0;
        const DWORD want = n > 0x10000 ? 0x10000 : static_cast<DWORD>(n);
        if (!ReadFile(static_cast<HANDLE>(in_), p, want, &got, nullptr))
            return GetLastError() == ERROR_BROKEN_PIPE ? Io::Closed : Io::Error;
        if (got == 0) return Io::Closed;
        p += got;
        n -= got;
    }
    return Io::Ok;
}

ControlChannel::Io ControlChannel::writeAll(const void* data, std::size_t n) noexcept {
    const auto* p = static_cast<const unsigned char*>(data);
    while (n > 0) {
        DWORD put = 0;
        const DWORD want = n > 0x10000 ? 0x10000 : static_cast<DWORD>(n);
        if (!WriteFile(static_cast<HANDLE>(out_), p, want, &put, nullptr)) {
            const DWORD code = GetLastError();
            return code == ERROR_BROKEN_PIPE || code == ERROR_NO_DATA ? Io::Closed : Io::Error;
        }
        p += put;
        n -= put;
    }
    return Io::Ok;
}

// --- HostProcess ---

HostProcess::~HostProcess() {
    if (started_ && !reaped_) {
        kill();
        wait(-1);
    }
    if (process_) CloseHandle(static_cast<HANDLE>(process_));
    if (job_) CloseHandle(static_cast<HANDLE>(job_));  // kills anything left in the job
}

bool HostProcess::start(const std::string& path, const std::vector<std::string>& args,
                        const std::vector<HostHandle>& handles, std::string* error) {
    if (started_) {
        if (error) *error = "host already started";
        return false;
    }
    // Inheritable duplicates for this call only, closed below: the originals are never inheritable, so no other
    // CreateProcess in this process (with or without a handle list) can pick them up.
    std::vector<HANDLE> list;
    auto closeList = [&list] {
        for (HANDLE h : list) CloseHandle(h);
        list.clear();
    };
    for (const HostHandle& h : handles) {
        HANDLE dup = nullptr;
        const bool section = h.kind == HostHandle::Kind::Section;
        if (!h.handle || !DuplicateHandle(GetCurrentProcess(), static_cast<HANDLE>(h.handle), GetCurrentProcess(),
                                          &dup, section ? (FILE_MAP_READ | FILE_MAP_WRITE) : 0, TRUE,
                                          section ? 0 : DUPLICATE_SAME_ACCESS)) {
            const bool r = fail(error, "DuplicateHandle failed");
            closeList();
            return r;
        }
        list.push_back(dup);
    }
    const std::wstring app = wide(path);
    std::wstring cmd;
    appendQuoted(cmd, app);
    for (const std::string& a : args) {
        std::string w = a;
        for (std::size_t i = 0; i < list.size(); ++i)
            if (a == handleArg(i)) w = handleToText(list[i]);
        cmd += L' ';
        appendQuoted(cmd, wide(w));
    }

    HANDLE job = CreateJobObjectW(nullptr, nullptr);
    if (!job) {
        const bool r = fail(error, "CreateJobObject failed");
        closeList();
        return r;
    }
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof limits)) {
        const bool r = fail(error, "SetInformationJobObject failed");
        CloseHandle(job);
        closeList();
        return r;
    }

    SIZE_T attrBytes = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &attrBytes);
    std::vector<unsigned char> attrStore(attrBytes);
    auto* attrs = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attrStore.data());
    if (!InitializeProcThreadAttributeList(attrs, 1, 0, &attrBytes)) {
        const bool r = fail(error, "InitializeProcThreadAttributeList failed");
        CloseHandle(job);
        closeList();
        return r;
    }
    if (!list.empty() && !UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, list.data(),
                                                    list.size() * sizeof(HANDLE), nullptr, nullptr)) {
        const bool r = fail(error, "UpdateProcThreadAttribute failed");
        DeleteProcThreadAttributeList(attrs);
        CloseHandle(job);
        closeList();
        return r;
    }
    STARTUPINFOEXW si{};
    si.StartupInfo.cb = sizeof si;
    si.lpAttributeList = attrs;
    PROCESS_INFORMATION pi{};
    std::vector<wchar_t> cmdline(cmd.begin(), cmd.end());
    cmdline.push_back(L'\0');
    const BOOL ok = CreateProcessW(app.c_str(), cmdline.data(), nullptr, nullptr, list.empty() ? FALSE : TRUE,
                                   EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | CREATE_NO_WINDOW, nullptr,
                                   nullptr, &si.StartupInfo, &pi);
    const DWORD createError = GetLastError();
    DeleteProcThreadAttributeList(attrs);
    closeList();  // the host has its own copies now
    if (!ok) {
        SetLastError(createError);
        const bool r = fail(error, "CreateProcess failed");
        CloseHandle(job);
        return r;
    }
    // In the job before its first instruction runs: it can never outlive this process.
    if (!AssignProcessToJobObject(job, pi.hProcess)) {
        const bool r = fail(error, "AssignProcessToJobObject failed");
        TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, INFINITE);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        CloseHandle(job);
        return r;
    }
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);
    process_ = pi.hProcess;
    job_ = job;
    pid_ = static_cast<int64_t>(pi.dwProcessId);
    started_ = true;
    reaped_ = false;
    exitCode_ = -1;
    return true;
}

bool HostProcess::running() noexcept {
    if (!started_ || reaped_) return false;
    if (WaitForSingleObject(static_cast<HANDLE>(process_), 0) != WAIT_OBJECT_0) return true;
    DWORD code = 0;
    exitCode_ = GetExitCodeProcess(static_cast<HANDLE>(process_), &code) ? static_cast<int>(code) : -1;
    reaped_ = true;
    return false;
}

void HostProcess::kill() noexcept {
    if (started_ && !reaped_) TerminateProcess(static_cast<HANDLE>(process_), 9);
}

bool HostProcess::wait(int timeoutMs) noexcept {
    if (!started_ || reaped_) return true;
    const DWORD ms = timeoutMs < 0 ? INFINITE : static_cast<DWORD>(timeoutMs);
    if (WaitForSingleObject(static_cast<HANDLE>(process_), ms) != WAIT_OBJECT_0) return false;
    return !running();
}

int64_t currentProcessId() noexcept { return static_cast<int64_t>(GetCurrentProcessId()); }

bool processAlive(int64_t pid) noexcept {
    if (pid <= 0) return false;
    HANDLE p = OpenProcess(SYNCHRONIZE, FALSE, static_cast<DWORD>(pid));
    if (!p) return false;
    const bool alive = WaitForSingleObject(p, 0) == WAIT_TIMEOUT;
    CloseHandle(p);
    return alive;
}

void prepareHostProcess() noexcept {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
}

void forceFdListCloseForTest(bool) noexcept {}

void crashForTest() noexcept {
    TerminateProcess(GetCurrentProcess(), 3);
    for (;;) Sleep(INFINITE);
}

std::string engineBinaryPath() {
    HMODULE module = nullptr;
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                            reinterpret_cast<LPCWSTR>(&engineBinaryPath), &module))
        return {};
    std::wstring path(32768, L'\0');
    const DWORD n = GetModuleFileNameW(module, path.data(), static_cast<DWORD>(path.size()));
    if (n == 0 || n >= path.size()) return {};
    const int bytes = WideCharToMultiByte(CP_UTF8, 0, path.data(), static_cast<int>(n), nullptr, 0, nullptr, nullptr);
    if (bytes <= 0) return {};
    std::string out(static_cast<std::size_t>(bytes), '\0');
    WideCharToMultiByte(CP_UTF8, 0, path.data(), static_cast<int>(n), out.data(), bytes, nullptr, nullptr);
    return out;
}

}  // namespace caw::isolation

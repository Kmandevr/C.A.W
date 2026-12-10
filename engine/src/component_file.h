// The component file handle the native loader scans and then loads from, so both read the same file (no swap between).
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <filesystem>
#else
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace caw {

// A component file opened once: the scan reads its bytes from this handle and the system loader loads the same
// file through it, so the file can't be swapped between the scan and the load. Regular files only.
struct ComponentFile {
#ifdef _WIN32
    HANDLE handle = INVALID_HANDLE_VALUE;
    ~ComponentFile() {
        if (handle != INVALID_HANDLE_VALUE) CloseHandle(handle);
    }
#else
    int fd = -1;
    ~ComponentFile() {
        if (fd >= 0) close(fd);
    }
#endif

    // Opens the file; on Windows no one else may write, rename or delete it while it is open.
    bool open(const std::string& path, std::string& error) {
#ifdef _WIN32
        const std::filesystem::path nativePath = std::filesystem::u8path(path);
        handle = CreateFileW(nativePath.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                             FILE_ATTRIBUTE_NORMAL, nullptr);
        if (handle == INVALID_HANDLE_VALUE) {
            error = "the file could not be opened (Windows error " + std::to_string(GetLastError()) + ")";
            return false;
        }
        if (GetFileType(handle) != FILE_TYPE_DISK) {
            error = "it is not a regular file";
            return false;
        }
#else
        fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            error = "the file could not be opened";
            return false;
        }
        struct stat st {};
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
            error = "it is not a regular file";
            return false;
        }
#endif
        return true;
    }

    // Opens `relative` ('/'-separated parts, none empty, "." or "..") inside the folder `root` without following a
    // symbolic link at any part, so a folder swapped for a link after a path check can't lead out of the bundle.
    // POSIX: each part opened relative to the folder before it (openat, O_NOFOLLOW). Windows: the file opened without
    // following a reparse point at its last part, then refused unless the held handle's final path lies inside the
    // root's.
    bool openInside(const std::string& root, const std::string& relative, std::string& error) {
        if (relative.empty()) {
            error = "no file named";
            return false;
        }
#ifdef _WIN32
        std::wstring rootFinal;
        {
            const HANDLE r = CreateFileW(std::filesystem::u8path(root).c_str(), 0,
                                         FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                                         OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
            if (r == INVALID_HANDLE_VALUE) {
                error = "the plug-in's folder could not be opened";
                return false;
            }
            rootFinal = finalPath(r);
            CloseHandle(r);
        }
        const std::filesystem::path nativePath = std::filesystem::u8path(root) / std::filesystem::u8path(relative);
        handle = CreateFileW(nativePath.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                             FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
        if (handle == INVALID_HANDLE_VALUE) {
            error = "the file could not be opened (Windows error " + std::to_string(GetLastError()) + ")";
            return false;
        }
        BY_HANDLE_FILE_INFORMATION info{};
        if (GetFileType(handle) != FILE_TYPE_DISK || !GetFileInformationByHandle(handle, &info) ||
            (info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY))) {
            error = "it is not a regular file";
            return false;
        }
        const std::wstring fileFinal = finalPath(handle);
        if (rootFinal.empty() || fileFinal.size() <= rootFinal.size() + 1 ||
            CompareStringOrdinal(fileFinal.c_str(), static_cast<int>(rootFinal.size()), rootFinal.c_str(),
                                 static_cast<int>(rootFinal.size()), TRUE) != CSTR_EQUAL ||
            fileFinal[rootFinal.size()] != L'\\') {
            error = "it lies outside the plug-in's folder";
            return false;
        }
#else
        int dir = ::open(root.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (dir < 0) {
            error = "the plug-in's folder could not be opened (or is a symbolic link)";
            return false;
        }
        std::size_t start = 0;
        for (;;) {
            const std::size_t end = relative.find('/', start);
            const std::string part = relative.substr(start, end == std::string::npos ? std::string::npos : end - start);
            if (part.empty() || part == "." || part == "..") {
                close(dir);
                error = "the file's path is not one inside the plug-in";
                return false;
            }
            if (end == std::string::npos) {
                // O_NONBLOCK: a FIFO in the bundle opens at once (and is refused below) rather than waiting.
                fd = ::openat(dir, part.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
                close(dir);
                break;
            }
            const int next = ::openat(dir, part.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            close(dir);
            if (next < 0) {
                error = "a folder on the file's path could not be opened (or is a symbolic link)";
                return false;
            }
            dir = next;
            start = end + 1;
        }
        if (fd < 0) {
            error = "the file could not be opened (or is a symbolic link)";
            return false;
        }
        struct stat st {};
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
            error = "it is not a regular file";
            return false;
        }
        const int flags = fcntl(fd, F_GETFL);
        if (flags < 0 || fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) != 0) {
            error = "the file could not be opened";
            return false;
        }
#endif
        return true;
    }

    // Its bytes up to cap + 1 (more: tooLarge).
    bool read(uint64_t cap, std::vector<uint8_t>& bytes, bool& tooLarge, std::string& error) {
        std::vector<uint8_t> chunk(1 << 16);
        tooLarge = false;
        for (;;) {
#ifdef _WIN32
            DWORD got = 0;
            if (!ReadFile(handle, chunk.data(), static_cast<DWORD>(chunk.size()), &got, nullptr)) {
                error = "the file could not be read";
                return false;
            }
#else
            const ssize_t got = ::read(fd, chunk.data(), chunk.size());
            if (got < 0) {
                error = "the file could not be read";
                return false;
            }
#endif
            if (got == 0) return true;
            bytes.insert(bytes.end(), chunk.begin(), chunk.begin() + static_cast<std::ptrdiff_t>(got));
            if (bytes.size() > cap) {
                tooLarge = true;
                return true;
            }
        }
    }

#ifdef _WIN32
  private:
    // The handle's final path (\\?\ form, links and reparse points resolved), or empty.
    static std::wstring finalPath(HANDLE h) {
        std::wstring out(512, L'\0');
        DWORD n = GetFinalPathNameByHandleW(h, out.data(), static_cast<DWORD>(out.size()), FILE_NAME_NORMALIZED);
        if (n >= out.size()) {
            out.resize(n + 1);
            n = GetFinalPathNameByHandleW(h, out.data(), static_cast<DWORD>(out.size()), FILE_NAME_NORMALIZED);
        }
        if (n == 0 || n >= out.size()) return {};
        out.resize(n);
        while (!out.empty() && out.back() == L'\\') out.pop_back();
        return out;
    }
#endif
};

// Whether Win32 path normalisation (what LoadLibraryExW does to a path without the \\?\ prefix) leaves `path` as
// it is: no part ends in a dot or a space, which it would drop ("C:\a.\b.dll" would open "C:\a\b.dll", another
// file). Plain string logic, compiled on every platform (tested there).
inline bool survivesWin32Normalisation(std::wstring_view path) noexcept {
    std::size_t start = 0;
    for (std::size_t i = 0; i <= path.size(); ++i) {
        if (i < path.size() && path[i] != L'\\' && path[i] != L'/') continue;
        if (i > start && (path[i - 1] == L'.' || path[i - 1] == L' ')) return false;
        start = i + 1;
    }
    return true;
}

}  // namespace caw

// The component file handle the native loader scans and then loads from, so both read the same file (no swap between).
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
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
};

}  // namespace caw

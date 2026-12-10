// dlopen of a file the plug-in loader holds open since its scan, by its descriptor where the system can.
#pragma once

#ifndef _WIN32
#include <dlfcn.h>
#ifdef __ANDROID__
#include <android/dlext.h>
#endif

namespace caw {

// On Android bionic maps the library from the descriptor `fd` (ANDROID_DLEXT_USE_LIBRARY_FD, android/dlext.h, API
// 21+), whatever `path` names now; `path` only names it. Elsewhere, or with no descriptor (-1), `path` is opened (on
// Linux the loader's /proc/self/fd/N, already the held file).
inline void* dlopenHeld(const char* path, int fd, int flags) noexcept {
#ifdef __ANDROID__
    if (fd >= 0) {
        android_dlextinfo info{};
        info.flags = ANDROID_DLEXT_USE_LIBRARY_FD;
        info.library_fd = fd;
        return android_dlopen_ext(path, flags, &info);
    }
#else
    (void)fd;
#endif
    return dlopen(path, flags);
}

}  // namespace caw
#endif

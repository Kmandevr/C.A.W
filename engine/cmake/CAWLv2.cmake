# Fetches what LV2 hosting needs: the LV2 specification headers and serd (the Turtle reader), both ISC, pinned by commit.
include_guard(GLOBAL)

# lv2/lv2 1.18.10 (2022-09-09) and drobilla/serd 0.32.10 (2026-06-08), each its tag's commit (checked 2026-12-10).
# Only the headers of LV2 are used, and serd's C sources are compiled here (no meson, no lilv, sord, sratom, zix or
# suil). Offline builds can point FETCHCONTENT_SOURCE_DIR_CAW_LV2 and FETCHCONTENT_SOURCE_DIR_CAW_SERD at checkouts.
set(CAW_LV2_GIT_REPOSITORY "https://github.com/lv2/lv2.git" CACHE STRING "LV2 specification repository")
set(CAW_LV2_GIT_TAG "0bcde338db1c63bbc503b4d1f6d7b55ed43154af" CACHE STRING "LV2 commit (tag v1.18.10)")
set(CAW_SERD_GIT_REPOSITORY "https://github.com/drobilla/serd.git" CACHE STRING "serd repository")
set(CAW_SERD_GIT_TAG "849b9ecd8d6c87da79f14e2630daa084002d7555" CACHE STRING "serd commit (tag v0.32.10)")

function(_caw_lv2_require_isc _dir _what)
  file(READ "${_dir}/COPYING" _license LIMIT 2000)
  if(NOT _license MATCHES "Permission to use, copy, modify, and/or distribute this software for any"
     OR _license MATCHES "GNU")
    message(FATAL_ERROR "The fetched ${_what} is not under the ISC licence (${_dir}/COPYING); refusing to build")
  endif()
endfunction()

# caw_lv2_headers (interface: the LV2 headers) and caw_serd (static: serd's reader, its symbols hidden).
function(caw_fetch_lv2)
  if(TARGET caw_serd)
    return()
  endif()
  include(FetchContent)
  # SOURCE_SUBDIR names a folder without a CMakeLists.txt: nothing of either repository is configured.
  FetchContent_Declare(caw_lv2
    GIT_REPOSITORY "${CAW_LV2_GIT_REPOSITORY}"
    GIT_TAG "${CAW_LV2_GIT_TAG}"
    SOURCE_SUBDIR caw-headers-only)
  FetchContent_Declare(caw_serd
    GIT_REPOSITORY "${CAW_SERD_GIT_REPOSITORY}"
    GIT_TAG "${CAW_SERD_GIT_TAG}"
    SOURCE_SUBDIR caw-sources-only)
  FetchContent_MakeAvailable(caw_lv2 caw_serd)
  _caw_lv2_require_isc("${caw_lv2_SOURCE_DIR}" "LV2 specification")
  _caw_lv2_require_isc("${caw_serd_SOURCE_DIR}" "serd")

  add_library(caw_lv2_headers INTERFACE)
  target_include_directories(caw_lv2_headers SYSTEM INTERFACE "${caw_lv2_SOURCE_DIR}/include")

  set(_src "${caw_serd_SOURCE_DIR}/src")
  add_library(caw_serd STATIC
    "${_src}/base64.c" "${_src}/byte_source.c" "${_src}/env.c" "${_src}/n3.c" "${_src}/node.c"
    "${_src}/read_utf8.c" "${_src}/reader.c" "${_src}/string.c" "${_src}/system.c" "${_src}/uri.c"
    "${_src}/writer.c")
  target_include_directories(caw_serd SYSTEM PUBLIC "${caw_serd_SOURCE_DIR}/include")
  target_include_directories(caw_serd PRIVATE "${_src}")
  # SERD_API empty: serd's functions stay inside libcaw (no export, no dllimport on Windows).
  target_compile_definitions(caw_serd PUBLIC SERD_STATIC "SERD_API=")
  set_target_properties(caw_serd PROPERTIES C_STANDARD 99 C_STANDARD_REQUIRED ON C_VISIBILITY_PRESET hidden
    POSITION_INDEPENDENT_CODE ON)
  if(MSVC)
    target_compile_definitions(caw_serd PRIVATE _CRT_SECURE_NO_WARNINGS)
    target_compile_options(caw_serd PRIVATE /w)
  else()
    target_compile_options(caw_serd PRIVATE -w)
  endif()
endfunction()

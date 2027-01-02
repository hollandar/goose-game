# engine_native — the native layer of the Goose engine package.
#
# Built two ways (DESIGN.md §7):
#   * standalone:  cmake --preset dev && cmake --build --preset dev
#   * by Goose:    the engine.build sidecar names cmake_target
#                  "engine_native"; the package wrapper configures this
#                  project and links the target's full link line into
#                  every program importing the engine.
#
# One object library per shim; engine_native bundles them. Function/data
# sections + --gc-sections keep unreferenced shims (e.g. editor/ImGui,
# M6) out of shipping games (DESIGN.md §15.5).
cmake_minimum_required(VERSION 3.27)
project(engine_native LANGUAGES C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

option(ENGINE_BUILD_GLFW   "Fetch & build GLFW (needs X11 or Wayland dev headers on Linux)" ON)
option(ENGINE_BUILD_VULKAN "Fetch Vulkan headers (the loader link lands with M0-T6)" ON)
option(ENGINE_WERROR       "Compile shims with -Wall -Wextra -Werror (R-NF-3)" ON)

# --- Pinned dependency versions (DESIGN.md §6.4) ----------------------------
set(ENGINE_GLFW_TAG       "3.5.1"               CACHE STRING "GLFW git tag")
set(ENGINE_VULKAN_SDK_TAG "vulkan-sdk-1.4.363.0" CACHE STRING "Vulkan-Headers git tag")
set(ENGINE_JOLT_TAG       "v5.7.0"              CACHE STRING "Jolt Physics git tag")

include(FetchContent)

# --- Vulkan headers ----------------------------------------------------------
if(ENGINE_BUILD_VULKAN)
  FetchContent_Declare(vulkan-headers
    GIT_REPOSITORY https://github.com/KhronosGroup/Vulkan-Headers.git
    GIT_TAG        ${ENGINE_VULKAN_SDK_TAG}
    GIT_SHALLOW    TRUE)
  FetchContent_MakeAvailable(vulkan-headers) # provides Vulkan::Headers (headers only)
endif()

# The Vulkan *loader* (libvulkan) is an optional link (M0-T6): found -> the
# real eng_vk implementation compiles in; missing -> eng_vk.c's graceful
# no-loader paths (ENG_ERR_NO_VULKAN + message), so programs and tests link
# and run on machines without a Vulkan runtime — the same
# machine-independence pattern as the headless window stub.
# Runtime-only systems (libvulkan1 without -dev) ship the soname but no
# libvulkan.so symlink; find_library misses those, so fall back to the
# versioned file (linking a full-path shared lib is fine). On Windows the
# Vulkan SDK's import library is vulkan-1.lib, so that name is a candidate
# too (harmless elsewhere — no vulkan-1 import lib exists on Linux/macOS).
# The Windows SDK installs to C:\VulkanSDK\<version> (or sets $VULKAN_SDK)
# — neither is on CMake's default prefix path, so hint both explicitly.
# Glob matches are reversed so the newest SDK version is preferred.
if(WIN32)
  set(ENGINE_VULKAN_SDK_HINTS)
  if(DEFINED ENV{VULKAN_SDK})
    list(APPEND ENGINE_VULKAN_SDK_HINTS "$ENV{VULKAN_SDK}/Lib")
  endif()
  file(GLOB ENGINE_VULKAN_SDK_DIRS LIST_DIRECTORIES TRUE "C:/VulkanSDK/*")
  list(REVERSE ENGINE_VULKAN_SDK_DIRS)
  foreach(_sdk_dir IN LISTS ENGINE_VULKAN_SDK_DIRS)
    list(APPEND ENGINE_VULKAN_SDK_HINTS "${_sdk_dir}/Lib")
  endforeach()
endif()
find_library(ENGINE_VULKAN_LIB NAMES vulkan vulkan-1
  HINTS ${ENGINE_VULKAN_SDK_HINTS})
if(NOT ENGINE_VULKAN_LIB)
  find_file(ENGINE_VULKAN_LIB NAMES libvulkan.so.1)
endif()
if(ENGINE_VULKAN_LIB)
  # Which loader got linked (sign-off evidence: SDK vs driver vs system).
  message(STATUS "Vulkan loader: ${ENGINE_VULKAN_LIB}")
endif()

# --- GLFW ---------------------------------------------------------------------
# GLFW's windowing backends need X11 or Wayland dev headers on Linux. When
# they are absent we skip GLFW entirely — the window shim (which links it)
# and the window ctest are then not built either. Those run on machines/CI
# images that have the headers. (We deliberately do *not* try to
# headers-only compile-check the shim here: FetchContent's fetch-only path
# is deprecated under CMP0169, and CI compile-checks + runs the shim more
# thoroughly than a local syntax pass would.)
set(ENGINE_GLFW_FULL OFF) # build the GLFW library + window shim?
if(ENGINE_BUILD_GLFW AND CMAKE_SYSTEM_NAME STREQUAL "Linux")
  find_path(ENGINE_X11_INCLUDE NAMES X11/Xlib.h)
  find_path(ENGINE_WAYLAND_INCLUDE NAMES wayland-client.h)
  if(NOT ENGINE_X11_INCLUDE AND NOT ENGINE_WAYLAND_INCLUDE)
    message(WARNING
      "ENGINE_BUILD_GLFW=ON but neither X11 nor Wayland headers were found; "
      "skipping GLFW and the window test — the headless window stub "
      "(src/window/eng_window_stub.c) stands in. Install libx11-dev (or "
      "wayland/xkbcommon dev packages), or configure with "
      "-DENGINE_BUILD_GLFW=OFF.")
  else()
    set(ENGINE_GLFW_FULL ON)
  endif()
elseif(ENGINE_BUILD_GLFW)
  # Non-Linux: GLFW needs no extra system headers.
  set(ENGINE_GLFW_FULL ON)
endif()

if(ENGINE_GLFW_FULL)
  set(GLFW_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
  set(GLFW_BUILD_TESTS    OFF CACHE BOOL "" FORCE)
  set(GLFW_BUILD_DOCS     OFF CACHE BOOL "" FORCE)
  set(GLFW_INSTALL        OFF CACHE BOOL "" FORCE)
  # GLFW 3.5 defaults the Wayland backend ON on Linux, and its configure
  # hard-fails without wayland-scanner + the wayland/xkbcommon dev libs
  # ("Failed to find wayland-scanner", glfw src/CMakeLists.txt:77). CI
  # images ship X11 headers but no Wayland tooling, and every windowed
  # test here runs under Xvfb (X11), so when X11 headers are present pin
  # the backend set to X11/Win32/Cocoa. Wayland-only machines keep GLFW's
  # default; override with -DGLFW_BUILD_WAYLAND=ON.
  if(ENGINE_X11_INCLUDE AND NOT DEFINED GLFW_BUILD_WAYLAND)
    set(GLFW_BUILD_WAYLAND OFF CACHE BOOL "" FORCE)
  endif()
  FetchContent_Declare(glfw
    GIT_REPOSITORY https://github.com/glfw/glfw.git
    GIT_TAG        ${ENGINE_GLFW_TAG}
    GIT_SHALLOW    TRUE)
  FetchContent_MakeAvailable(glfw) # provides the glfw target
endif()

# --- Jolt Physics -------------------------------------------------------------
# R-PHY-1: the physics engine. Built from the pinned tag via Jolt's own
# CMake (Build/CMakeLists.txt — the same path JoltC's FetchContent uses
# internally; no hand-rolled source globbing). Static by default
# (BUILD_SHARED_LIBS=OFF), and the options below are pinned OFF so Jolt's
# optional extras never leak into our build graph or toolchain:
#   * INTERPROCEDURAL_OPTIMIZATION: Jolt's Build sets it PARENT_SCOPE, so
#     an ON default here would silently LTO the whole engine.
#   * ENABLE_INSTALL: no install-tree side effects from a dependency.
#   * ENABLE_ALL_WARNINGS: Jolt's -Werror treatment must not couple to ours.
#   * JPH_USE_*_COMPUTE: Vulkan/DX12/Metal/CPU compute paths are for
#     Jolt's hair simulation — nothing here needs them (and they would drag
#     find_package(Vulkan)/dxc into every configure).
set(JPH_BUILD_SHARED_LIBS        OFF CACHE BOOL "" FORCE)
set(INTERPROCEDURAL_OPTIMIZATION OFF CACHE BOOL "" FORCE)
set(ENABLE_INSTALL               OFF CACHE BOOL "" FORCE)
set(ENABLE_ALL_WARNINGS          OFF CACHE BOOL "" FORCE)
# M7-T6: Jolt defaults USE_STATIC_MSVC_RUNTIME_LIBRARY to ON, which forces
# /MT (static CRT) into Jolt's objects while the rest of the project builds
# /MD — every MSVC link of a Jolt-consuming target then dies with LNK2038
# (RuntimeLibrary mismatch) plus a wall of LNK2005 (libcpmt vs msvcprt
# duplicate CRT symbols): the whole windows CI job's test_jolt* targets.
# OFF makes Jolt inherit the project's runtime library (CMake default /MD),
# matching engine_native and the goose-built programs' link. MSVC-only
# effect; no-op on the gcc/clang paths.
set(USE_STATIC_MSVC_RUNTIME_LIBRARY OFF CACHE BOOL "" FORCE)
set(JPH_USE_DX12                 OFF CACHE BOOL "" FORCE)
set(JPH_USE_VK                   OFF CACHE BOOL "" FORCE)
set(JPH_USE_MTL                  OFF CACHE BOOL "" FORCE)
set(JPH_USE_CPU_COMPUTE          OFF CACHE BOOL "" FORCE)
FetchContent_Declare(jolt
  GIT_REPOSITORY https://github.com/jrouwe/JoltPhysics.git
  GIT_TAG        ${ENGINE_JOLT_TAG}
  GIT_SHALLOW    TRUE
  SOURCE_SUBDIR  Build)
FetchContent_MakeAvailable(jolt) # provides the Jolt target (alias Jolt::Jolt)

# --- Shim object libraries ----------------------------------------------------
# M0-T1: core (version) + window (lifecycle stubs). Further shims join per
# PLAN.md: eng_vk (M0-T6), eng_render, eng_assets (M1), eng_jolt (M4),
# eng_imgui + eng_slang (M6, editor-only).

add_library(eng_core OBJECT src/core/eng_core.c)
target_include_directories(eng_core PUBLIC src/include)

# Deterministic sim math (M8-T1, ADR-13): pinned sin/cos/atan2 for the
# golden-hash path. Pure CPU — builds and tests everywhere. Its FP
# contract flags are the detmath-specific block after the
# ENGINE_SHIM_OBJECTS loop below; this TU must never see fast-math.
add_library(eng_detmath OBJECT src/core/eng_detmath.c)
target_include_directories(eng_detmath PUBLIC src/include)

add_library(eng_window OBJECT src/window/eng_window.c)
target_link_libraries(eng_window PUBLIC eng_core)
# The GLFW backend (eng_window_glfw.c) is compiled + linked only when the
# GLFW library target exists (i.e. full mode: X11/Wayland headers present).
# Linking `glfw` also propagates its include dirs. GLFW_INCLUDE_NONE keeps
# glfw3.h from pulling in OpenGL headers — this engine is Vulkan-only.
if(TARGET glfw)
  target_sources(eng_window PRIVATE src/window/eng_window_glfw.c)
  target_compile_definitions(eng_window PRIVATE ENGINE_HAS_GLFW=1 GLFW_INCLUDE_NONE=1)
  target_link_libraries(eng_window PUBLIC glfw)
else()
  # Headless backend (M0-T5): same window API + event ring as the GLFW
  # shim, in-memory instead of on-screen. Keeps every program that links
  # engine_native linkable (and the Goose event tests runnable) on
  # machines without X11/Wayland; CI exercises the real backend under
  # Xvfb. The two backends are mutually exclusive — never compiled
  # together.
  target_sources(eng_window PRIVATE src/window/eng_window_stub.c)
endif()

# Vulkan device shim (M0-T6): headers come from the Vulkan-Headers fetch
# (target Vulkan::Headers; a system Vulkan SDK's Vulkan::Vulkan also works);
# the loader links only when present (see above).
if(NOT TARGET Vulkan::Headers AND NOT TARGET Vulkan::Vulkan)
  message(FATAL_ERROR
    "eng_vk needs the Vulkan headers: configure with ENGINE_BUILD_VULKAN=ON "
    "(the default, fetches them) or provide a Vulkan SDK/target yourself.")
endif()
add_library(eng_vk OBJECT src/vk/eng_vk.c)
target_include_directories(eng_vk PUBLIC src/include)
if(TARGET Vulkan::Headers)
  target_link_libraries(eng_vk PUBLIC Vulkan::Headers)
else()
  target_link_libraries(eng_vk PUBLIC Vulkan::Vulkan)
endif()
if(ENGINE_VULKAN_LIB)
  target_compile_definitions(eng_vk PRIVATE ENGINE_HAS_VULKAN=1)
  target_link_libraries(eng_vk PUBLIC ${ENGINE_VULKAN_LIB})
else()
  message(WARNING
    "Vulkan headers present but no loader library (libvulkan) found; "
    "eng_vk builds its no-loader paths (instance/device creation returns "
    "ENG_ERR_NO_VULKAN). Install libvulkan1 + libvulkan-dev for real "
    "Vulkan, or develop headless.")
endif()
# Window surfaces (M0-T7) need the loader AND GLFW: eng_vk.c then includes
# glfw3.h with GLFW_INCLUDE_VULKAN and calls glfwCreateWindowSurface.
# Linking glfw here only pulls in its include dirs (the library itself is
# propagated below, via engine_native).
if(ENGINE_VULKAN_LIB AND TARGET glfw)
  if(APPLE)
    target_compile_definitions(eng_window PRIVATE ENGINE_GLFW_LOADER=1 GLFW_INCLUDE_VULKAN=1)
    target_link_libraries(eng_window PUBLIC ${ENGINE_VULKAN_LIB})
    if(TARGET Vulkan::Headers)
      target_link_libraries(eng_window PRIVATE Vulkan::Headers)
    else()
      target_link_libraries(eng_window PRIVATE Vulkan::Vulkan)
    endif()
  endif()
  target_compile_definitions(eng_vk PRIVATE ENGINE_GLFW_VK=1)
  target_link_libraries(eng_vk PRIVATE glfw)
endif()

# --- Shim-wide compile flags ---------------------------------------------------
# Render shim (M0-T9): pipeline creation + frame pass recording on top of
# eng_vk (raw accessors in eng_vk_raw.h). Same headers-always / loader-
# optional pattern as eng_vk; without the loader every entry point takes
# the graceful no-loader path.
add_library(eng_render OBJECT src/render/eng_render.c)
target_include_directories(eng_render PUBLIC src/include)
if(TARGET Vulkan::Headers)
  target_link_libraries(eng_render PUBLIC Vulkan::Headers)
else()
  target_link_libraries(eng_render PUBLIC Vulkan::Vulkan)
endif()
if(ENGINE_VULKAN_LIB)
  target_compile_definitions(eng_render PRIVATE ENGINE_HAS_VULKAN=1)
  target_link_libraries(eng_render PUBLIC ${ENGINE_VULKAN_LIB})
endif()

# Assets shim (M1-T2): CPU image decode (vendored stb_image,
# third_party/stb v2.34) + mip generation. Pure CPU — no Vulkan, builds
# everywhere. The stb implementation lives in its own TU (stb_impl.c)
# compiled with warnings off so the vendored code never trips the
# ENGINE_WERROR gate; eng_assets.c only sees the declarations.
add_library(eng_assets OBJECT src/assets/eng_assets.c)
target_include_directories(eng_assets PRIVATE src/include third_party/stb)
add_library(stb_impl OBJECT src/assets/stb_impl.c)
target_include_directories(stb_impl PRIVATE third_party/stb)
if(MSVC)
  target_compile_options(stb_impl PRIVATE /w)
else()
  target_compile_options(stb_impl PRIVATE -w)
endif()

# glTF shim (M1-T3): vendored cgltf (third_party/cgltf, pinned commit —
# ADR-03) parsed into flat descriptors behind a handle table. Pure CPU —
# builds everywhere. Same warnings-off TU pattern as stb_impl for the
# vendored parser; eng_gltf.c only sees the declarations.
add_library(eng_gltf OBJECT src/assets/eng_gltf.c)
target_include_directories(eng_gltf PRIVATE src/include third_party/cgltf)
add_library(cgltf_impl OBJECT src/assets/cgltf_impl.c)
target_include_directories(cgltf_impl PRIVATE third_party/cgltf)
if(MSVC)
  target_compile_options(cgltf_impl PRIVATE /w)
else()
  target_compile_options(cgltf_impl PRIVATE -w)
endif()

# Jolt physics shim (M4-T1): version probe over the pinned Jolt build —
# static_assert on JPH_VERSION_MAJOR (R-PHY-1) + eng_jolt_version(). The
# full shim surface (system/world/body/shape/step, character controller,
# casts, constraints) grows here in M4-T2/T3. Pure CPU — builds and
# tests everywhere. Jolt's headers come through Jolt's own PUBLIC include
# dir (plain -I); v5.7.0 is warning-clean under -Wall -Wextra -Werror, so
# the ENGINE_WERROR gate below passes. If a pin bump makes them noisy,
# follow the stb_impl pattern: a warnings-off TU for the Jolt-facing code.
add_library(eng_jolt OBJECT src/physics/eng_jolt.cpp)
target_include_directories(eng_jolt PUBLIC src/include)
target_link_libraries(eng_jolt PUBLIC Jolt)
# Match Jolt's own build config (CPP_RTTI_ENABLED=OFF / CPP_EXCEPTIONS_ENABLED
# =OFF -> -fno-rtti -fno-exceptions on GCC/Clang, /GR- on MSVC): this TU
# instantiates Jolt's inline header code. Compiled with RTTI it emits
# references to typeinfo for Jolt's polymorphic classes — which libJolt.a
# (built -fno-rtti) never emits — so linking fails (UBSan's vptr data under
# the asan preset makes the references explicit). The engine shim style is
# clean error returns anyway; nothing here wants exceptions. Any future
# Jolt-facing TU needs the same flags.
if(MSVC)
  target_compile_options(eng_jolt PRIVATE /GR-)
else()
  target_compile_options(eng_jolt PRIVATE -fno-rtti -fno-exceptions)
endif()

# Steam Audio (phonon) spatial-audio backend (M9-T1, ADR-14): an OPTIONAL,
# fetched dependency — tools/fetch_audio.py extracts the pinned 4.8.1
# prebuilt (sha256-verified, never built from source, never vendored) into
# tools/steamaudio/ (gitignored). When the tree is present, the audio shim
# compiles + links the real backend (ENGINE_HAS_PHONON); when it is absent
# the shim compiles its explicit fallback (ENG_AUDIO_STATUS_NO_BACKEND —
# the degradation R-AUDIO-13 requires), so programs linking engine_native
# still build and run everywhere (fresh-clone job; machines without the
# fetch). The Windows DLL placement (phonon.dll beside each test binary —
# MSVC has no rpath) is the POST_BUILD block at the end of this file
# (M9-T8's portability pass); the Goose-sidecar story is documented in
# docs/arch/audio.md's "Portability & deployment".
set(ENGINE_PHONON_ROOT ${CMAKE_CURRENT_SOURCE_DIR}/tools/steamaudio)
set(ENGINE_PHONON_FOUND OFF)
set(ENGINE_PHONON_LIB "")
if(EXISTS ${ENGINE_PHONON_ROOT}/include/phonon.h)
  if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    set(_phonon_candidate ${ENGINE_PHONON_ROOT}/lib/linux-x64/libphonon.so)
  elseif(APPLE)
    set(_phonon_candidate ${ENGINE_PHONON_ROOT}/lib/osx/libphonon.dylib)
  elseif(WIN32)
    set(_phonon_candidate ${ENGINE_PHONON_ROOT}/lib/windows-x64/phonon.lib)
  endif()
  if(EXISTS ${_phonon_candidate})
    set(ENGINE_PHONON_FOUND ON)
    set(ENGINE_PHONON_LIB ${_phonon_candidate})
    message(STATUS "Steam Audio (phonon): ${ENGINE_PHONON_LIB}")
  else()
    message(WARNING
      "tools/steamaudio/include present but no libphonon for this "
      "platform — the audio shim builds its explicit fallback "
      "(run tools/fetch_audio.py for the real backend).")
  endif()
endif()

# Audio backend shim (M9-T1): flat C ABI over phonon — see
# src/include/eng_audio.h for the API + the ADR-15 architecture notes.
# Headers-always / backend-optional, the eng_vk pattern: the shim TU
# compiles either way; ENGINE_HAS_PHONON picks the backend at compile
# time. Pure C (phonon.h is C-compatible); no C++ runtime dependency.
add_library(eng_audio OBJECT src/audio/eng_audio.c)
target_include_directories(eng_audio PUBLIC src/include)
if(ENGINE_PHONON_FOUND)
  target_include_directories(eng_audio PRIVATE ${ENGINE_PHONON_ROOT}/include)
  target_compile_definitions(eng_audio PRIVATE ENGINE_HAS_PHONON=1)
  target_link_libraries(eng_audio PUBLIC ${ENGINE_PHONON_LIB})
endif()

# Fixed-size real-time mixer (M9-T2): the pure, synchronous, allocation-free
# mixing core (master/bus/source gain, mute/solo/pause, loop points, effect
# sends, underrun reporting) behind R-AUDIO-1/10 — see eng_mix.h. Engine
# code, so it rides the ENGINE_SHIM_OBJECTS gate below (-Wall -Wextra
# -Werror / MSVC /W4 /WX). Pure C + libm (fmodf for the loop/pitch wrap),
# no device/thread/phonon dependency — headless-testable to the exact
# sample (R-AUDIO-16). The native device shim (M9-T2 c4) drives this from
# the audio worker.
add_library(eng_mix OBJECT src/audio/eng_mix.c)
target_include_directories(eng_mix PUBLIC src/include)

# Sources, listener & 3D spatialization (M9-T3): the engine-owned spatial
# state + deterministic spatialization math behind R-AUDIO-2/3/4 and ADR-15
# — listener pool + active-listener selection, 32-source pool (R-AUDIO-16's
# budget), seqlock snapshots at the thread boundary, OpenAL-style distance +
# cone attenuation, Doppler, equal-power pan (the engine-pan fallback R-AUDIO-4
# names), and the block-based render hook eng_mix routes spatial voices
# through. Engine code, so it rides the ENGINE_SHIM_OBJECTS gate below
# (-Wall -Wextra -Werror / MSVC /W4 /WX). Pure C + libm (sqrtf/atan2f/cosf/
# sinf/acosf/fmodf) + C11 atomics (the VS2022-proven integer-atomic shape the
# device rings use) — no device/thread/phonon dependency, headless-testable to
# the exact sample (R-AUDIO-16). The c2 device shim drives it from the audio
# worker; the phonon HRTF path layers on eng_audio (c3).
add_library(eng_spatial OBJECT src/audio/eng_spatial.c)
target_include_directories(eng_spatial PUBLIC src/include)

# Phonon HRTF spatializer hook (M9-T3 c3): the binaural render path over the
# eng_audio shim — shared HRTF + per-voice binaural effects, registered by
# the device's ATTACH_SPATIAL seam when eng_audio_backend() is real (the
# engine-pan hook otherwise — R-AUDIO-4). Engine code, so it rides the
# ENGINE_SHIM_OBJECTS gate below (-Wall -Wextra -Werror / MSVC /W4 /WX).
# NOTE: no ENGINE_HAS_PHONON here and no phonon include/link — every phonon
# call goes through the eng_audio C ABI (whose fallback stubs exist), and
# attach() checks eng_audio_backend() at runtime, so this TU compiles
# identically in both builds. Pure C, worker-local state, no device/thread
# ownership (the device seam drives it — ADR-15 §5).
add_library(eng_spatial_phonon OBJECT src/audio/eng_spatial_phonon.c)
target_include_directories(eng_spatial_phonon PUBLIC src/include)

# Clip decode + asset streaming (M9-T2): the engine-owned decode layer
# behind R-AUDIO-1/9 and ADR-15 §9 — preload clips (decode-to-memory for
# short one-shots) + bounded on-demand streams (long-form, loop points,
# progress/errors as data) — see eng_stream.h. Engine code, so it rides the
# ENGINE_SHIM_OBJECTS gate below (-Wall -Wextra -Werror / MSVC /W4 /WX).
# Includes only miniaudio.h's DECLARATIONS (the implementation is
# miniaudio_impl, warnings-off); plus libc malloc for the clip buffers. No
# device/thread/phonon dependency — headless-testable to the exact sample
# (R-AUDIO-16). The c4 device shim drives this from the audio worker.
add_library(eng_stream OBJECT src/audio/eng_stream.c)
target_include_directories(eng_stream PUBLIC src/include)
target_include_directories(eng_stream PRIVATE third_party/miniaudio)

# Native audio device (M9-T2 c4): the engine-owned miniaudio playback device
# + the single audio-worker boundary (R-AUDIO-13, ADR-15 §5) — the data
# callback is the single caller of the internal eng_mix mixer; bounded
# lock-free SPSC command/event rings carry flat PODs across the thread
# boundary (no Goose callbacks on the audio thread); no-hardware degrades to
# miniaudio's silent null backend with an explicit logged error, and
# eng_audio_device_init_null() forces that backend for headless tests
# (R-AUDIO-16) — see eng_audio_device.h. Engine code, so it rides the
# ENGINE_SHIM_OBJECTS gate below (-Wall -Wextra -Werror / MSVC /W4 /WX).
# Includes only miniaudio.h's DECLARATIONS (the implementation is
# miniaudio_impl) + C11 atomics (VS2022/gcc/clang all support them; the
# engine already rides C11 via _Thread_local in eng_audio.c). The device
# creates its own threads via miniaudio — no direct link deps beyond what
# miniaudio_impl already carries (libc + libm; backends dlopen at runtime).
add_library(eng_audio_device OBJECT src/audio/eng_audio_device.c)
target_include_directories(eng_audio_device PUBLIC src/include)
target_include_directories(eng_audio_device PRIVATE third_party/miniaudio)

if(CMAKE_C_COMPILER_ID STREQUAL "MSVC")
  # MSVC requires an explicit opt-in for C11 <stdatomic.h>.
  target_compile_options(eng_spatial PRIVATE /experimental:c11atomics)
  target_compile_options(eng_spatial_phonon PRIVATE /experimental:c11atomics)
  target_compile_options(eng_audio_device PRIVATE /experimental:c11atomics)
endif()

# miniaudio — the engine-owned device/decode layer (M9-T2, ADR-14/ADR-15
# §9). Vendored VERBATIM as a single header (third_party/miniaudio/
# miniaudio.h, v0.11.26, sha256 6b376c7fbb1352ba1e0e432ab66069b335ea9405e
# 45cb6c30b97ef0f3c9c3e0e, public domain / MIT-0 — the license statements
# live at the end of the header). Unlike phonon (a fetched prebuilt binary
# with an explicit fallback), the device/mixer is core — every game needs
# output — so it is committed, not fetched: always present, fresh-clone and
# Windows included. v0.11.x embeds dr_wav/dr_flac/dr_mp3 (MA_HAS_* on by
# default), so this ONE header is the whole ADR-15 §9 decode matrix (WAV
# clips + FLAC/MP3 long-form); Vorbis stays opt-in via stb_vorbis and is
# skipped (ADR-15: "only if a fixture demands it").
#
# miniaudio dlopen()s every platform audio backend at runtime (WASAPI via
# mmdevapi.dll, ALSA via libasound, CoreAudio via its framework path, ...),
# so miniaudio_impl carries NO link-time dependency on any platform audio
# library — the undefined-symbol set is libc + libm only (dlopen/dlsym/
# pthread_* are in libc on glibc >= 2.34, the CI/dev targets; exp/log/pow
# come from the -lm engine_native already links PUBLIC). It is static
# (bundled into engine_native.a), so unlike libphonon.so there is no rpath
# to propagate and --gc-sections drops it from games that never call an
# ma_* symbol. The implementation lives in its own TU (miniaudio_impl.c,
# the stb_impl pattern) compiled with warnings off; the device shim and the
# decode test include only the declarations (warning-clean under -Werror —
# verified). Update procedure: drop in the new miniaudio.h, re-pin the
# sha256 above + the decode goldens in test_audio_decode.c.
add_library(miniaudio_impl OBJECT src/audio/miniaudio_impl.c)
target_include_directories(miniaudio_impl PRIVATE third_party/miniaudio)
if(MSVC)
  target_compile_options(miniaudio_impl PRIVATE /w)
else()
  target_compile_options(miniaudio_impl PRIVATE -w)
endif()

# Dear ImGui editor shim (M6-T1, R-EDIT-14, ADR-09): the hand-rolled
# eng_imgui_* surface over the vendored Dear ImGui (vendor/imgui/,
# v1.93.1-docking — verbatim upstream copy, README.md pins the rules).
# The shim TU + ImGui's four core TUs; neither upstream backend is
# compiled (input rides the engine's event ring, rendering rides the
# engine's frame graph — ADR-09). ImGui is C++ but uses no RTTI /
# exceptions and compiles warning-clean; the same flags as eng_jolt
# keep the archive's ABI posture consistent. Pure CPU — builds and
# tests everywhere (the editor's exclusion from shipping builds is
# --gc-sections dropping these objects when no eng_imgui_* symbol is
# referenced, verified at M6-T16 / R-EDIT-14).
add_library(eng_imgui OBJECT
  src/editor/eng_imgui.cpp
  vendor/imgui/imgui.cpp
  vendor/imgui/imgui_draw.cpp
  vendor/imgui/imgui_tables.cpp
  vendor/imgui/imgui_widgets.cpp)
target_include_directories(eng_imgui PUBLIC src/include)
target_include_directories(eng_imgui PRIVATE vendor/imgui)
if(MSVC)
  target_compile_options(eng_imgui PRIVATE /GR-)
else()
  target_compile_options(eng_imgui PRIVATE -fno-rtti -fno-exceptions)
endif()

# --- Shim-wide compile flags ------------------------------------------------------
set(ENGINE_SHIM_OBJECTS eng_core eng_detmath eng_window eng_vk eng_render
    eng_assets eng_gltf eng_jolt eng_audio eng_mix eng_spatial
    eng_spatial_phonon eng_stream eng_audio_device eng_imgui)
foreach(tgt IN LISTS ENGINE_SHIM_OBJECTS)
  if(MSVC)
    # /Gy: function-level linking — MSVC's equivalent of
    # -ffunction-sections/-fdata-sections; the linker's /OPT:REF (on by
    # default in Release) then drops unreferenced shim code, the same
    # dead-code stripping --gc-sections does on ELF. -ffunction-sections
    # is a GCC/Clang-only flag and must not reach cl.exe.
    target_compile_options(${tgt} PRIVATE /Gy /W4)
    if(ENGINE_WERROR)
      target_compile_options(${tgt} PRIVATE /WX)
    endif()
  else()
    target_compile_options(${tgt} PRIVATE
      -ffunction-sections -fdata-sections -Wall -Wextra)
    if(ENGINE_WERROR)
      target_compile_options(${tgt} PRIVATE -Werror)
    endif()
  endif()
endforeach()

# eng_detmath (ADR-13): the FP semantics ARE the contract. GCC/Clang
# default to -ffp-contract=fast, which would fuse the kernels' mul+add
# into FMAs and diverge from the validated op order (the ULP envelope
# is a property of that exact sequence); MSVC's default /fp:precise
# does not contract — stated explicitly for auditability. No fast-math
# flag exists here and none may ever be added to this target.
if(MSVC)
  target_compile_options(eng_detmath PRIVATE /fp:precise)
else()
  target_compile_options(eng_detmath PRIVATE -ffp-contract=off)
endif()

# --- engine_native: the static library Goose links -----------------------------
add_library(engine_native STATIC
  $<TARGET_OBJECTS:eng_core>
  $<TARGET_OBJECTS:eng_detmath>
  $<TARGET_OBJECTS:eng_window>
  $<TARGET_OBJECTS:eng_vk>
  $<TARGET_OBJECTS:eng_render>
  $<TARGET_OBJECTS:eng_assets>
  $<TARGET_OBJECTS:stb_impl>
  $<TARGET_OBJECTS:eng_gltf>
  $<TARGET_OBJECTS:cgltf_impl>
  $<TARGET_OBJECTS:eng_jolt>
  $<TARGET_OBJECTS:eng_audio>
  $<TARGET_OBJECTS:eng_mix>
  $<TARGET_OBJECTS:eng_spatial>
  $<TARGET_OBJECTS:eng_spatial_phonon>
  $<TARGET_OBJECTS:eng_stream>
  $<TARGET_OBJECTS:eng_audio_device>
  $<TARGET_OBJECTS:miniaudio_impl>
  $<TARGET_OBJECTS:eng_imgui>)
# stb_image's HDR path calls pow() (M1-T2): libm on ELF platforms; MSVC's
# CRT has it built in. PUBLIC so every consumer (tests, the Goose
# sidecar) inherits it.
if(NOT MSVC)
  target_link_libraries(engine_native PUBLIC m)
endif()
target_include_directories(engine_native PUBLIC src/include)
# Propagate the dead-code-stripping link flag to whatever links this archive.
# -Wl,--gc-sections is a GCC/ld flag; MSVC's equivalents are /OPT:REF (drop
# unreferenced functions/data — pairs with the /Gy above) + /OPT:ICF (fold
# identical COMDATs). On by default in MSVC Release, set explicitly for parity.
# NOTE (M6-T16, ADR-11): the Goose wrapper takes the target's link LIBRARIES
# into its response file, not its link options — verified: the flag reaches
# the CMake-built tests below but not goose-built programs. The editor's
# exclusion from goose-built shipping games therefore rests on archive-member
# granularity (unreferenced eng_imgui_* objects are never pulled from the
# archive); gc-sections only trims unreferenced functions INSIDE pulled
# objects (the handful of eng_render's imgui bridge stubs — harmless, they
# carry no ImGui dependency).
if(MSVC)
  target_link_options(engine_native INTERFACE /OPT:REF /OPT:ICF)
elseif(APPLE)
  target_link_options(engine_native INTERFACE "LINKER:-dead_strip")
else()
  target_link_options(engine_native INTERFACE "-Wl,--gc-sections")
endif()
# Object libraries do not carry their link deps through $<TARGET_OBJECTS>,
# so the archive must propagate them itself: the Vulkan loader (eng_vk.o
# references vk* symbols when ENGINE_HAS_VULKAN) and GLFW (eng_window_glfw.o
# + eng_vk.o's window-surface path). Without this, binaries linking
# engine_native fail to resolve those symbols wherever the real backends
# are built (CI).
if(ENGINE_VULKAN_LIB)
  target_link_libraries(engine_native PUBLIC ${ENGINE_VULKAN_LIB})
endif()
if(TARGET glfw)
  target_link_libraries(engine_native PUBLIC glfw)
endif()
# eng_jolt.o references Jolt's symbols the moment the shim grows past the
# version probe — propagate the static lib through the archive now, so
# consumers never have to know Jolt exists (DESIGN.md §6.4).
if(TARGET Jolt)
  target_link_libraries(engine_native PUBLIC Jolt)
endif()
# eng_audio.o references libphonon's symbols when the fetch is present —
# same $<TARGET_OBJECTS> propagation as above. Two extra moves beyond
# the Vulkan/GLFW/Jolt patterns, because libphonon.so is the first
# NON-system shared lib in the link graph:
#   1. CMake adds the full-path lib's directory to the build RPATH of the
#      CMake-built tests automatically.
#   2. The Goose sidecar does NOT: its response file is built from this
#      target's link LIBRARIES only (M6-T16 — link options never travel),
#      so a goose-built program that calls into the audio shim gets
#      DT_NEEDED=libphonon.so with no way to find it. An explicit
#      -Wl,-rpath entry rides the LIBRARY list (the "-lm"-style flag
#      entries in the response file prove flags-as-libraries travel),
#      which is the only mechanism that reaches both link shapes.
# MSVC: no -Wl — the loader finds phonon.dll beside the executable
# instead (the POST_BUILD copy block at the end of this file, M9-T8's
# portability pass; Goose-built programs need the same dir on PATH).
# The windows CI job deliberately builds the fallback (no fetch).
if(ENGINE_PHONON_FOUND)
  target_link_libraries(engine_native PUBLIC ${ENGINE_PHONON_LIB})
  if(NOT MSVC)
    get_filename_component(ENGINE_PHONON_DIR ${ENGINE_PHONON_LIB} DIRECTORY)
    target_link_libraries(engine_native PUBLIC "-Wl,-rpath,${ENGINE_PHONON_DIR}")
  endif()
endif()
# Jolt's C++ objects need the C++ runtime: a physics game's goose-built
# link pulls __cxa_guard_*, operator new/delete and the std::thread /
# iostream / locale / chrono symbols out of libJolt.a (M6-T16's audit
# enumerated all 39). CMake's own executables link through the C++ driver
# (the project enables CXX), which adds the runtime automatically — but
# the Goose sidecar links programs with the C driver from a response file
# built out of this target's link LIBRARIES (the link options above do not
# travel with it), so the runtime has to ride the library closure instead.
# PUBLIC and declared after Jolt so the closure orders -lstdc++ after the
# archive that references it (single-pass ld). MSVC's CRT has it built in.
if(NOT MSVC)
  target_link_libraries(engine_native PUBLIC stdc++)
endif()
# Same $<TARGET_OBJECTS> trap for includes: the shims' Vulkan-header
# includes do not propagate through the archive, so anything that links
# engine_native and includes eng_vk_raw.h (test_render) needs them
# re-propagated here. On CI the system libvulkan-dev headers mask this;
# on Windows the fetched headers are the only copy.
if(TARGET Vulkan::Headers)
  target_link_libraries(engine_native PUBLIC Vulkan::Headers)
elseif(TARGET Vulkan::Vulkan)
  target_link_libraries(engine_native PUBLIC Vulkan::Vulkan)
endif()

# --- Tests (M0-T3, DESIGN.md §17) ---------------------------------------------
# Native shim units run under ctest in every preset; the Goose-side suite
# (test/unit/, test/integration/) is driven by tools/run_tests.py, which
# CI runs after this build.
option(ENGINE_BUILD_TESTS "Build native unit tests for ctest" ON)
if(ENGINE_BUILD_TESTS)
  enable_testing()
  add_executable(test_core test/native/test_core.c)
  target_link_libraries(test_core PRIVATE engine_native)
  add_test(NAME core COMMAND test_core)

  # Vulkan device test (M0-T6): builds everywhere (the shim always does).
  # Normal mode hard-asserts when a physical device is present (lavapipe on
  # CI) and skips gracefully without one; the vk_no_icd variant forces the
  # simulated no-ICD path and asserts the graceful failure + message.
  add_executable(test_vk test/native/test_vk.c)
  target_link_libraries(test_vk PRIVATE engine_native)
  add_test(NAME vk COMMAND test_vk)
  add_test(NAME vk_no_icd COMMAND test_vk)
  set_tests_properties(vk_no_icd PROPERTIES
    ENVIRONMENT "VK_TEST_MODE=no_icd;VK_ICD_FILENAMES=/nonexistent-engine-icd;VK_DRIVER_FILES=/nonexistent-engine-icd")

  # Window test (M0-T4): needs the GLFW *library*, so only when it could
  # be built; needs a display, so it runs under xvfb-run when present.
  if(TARGET glfw)
    add_executable(test_window test/native/test_window.c)
    target_link_libraries(test_window PRIVATE eng_window glfw)
    find_program(XVFB_RUN xvfb-run)
    if(XVFB_RUN)
      add_test(NAME window COMMAND ${XVFB_RUN} -a $<TARGET_FILE:test_window>)
    elseif(DEFINED ENV{DISPLAY})
      add_test(NAME window COMMAND test_window)
    else()
      message(STATUS "no xvfb-run and no DISPLAY: window test not registered")
    endif()
  endif()

  # Swapchain test (M0-T7): the window path runs only with the GLFW+Vulkan
  # build and a display (xvfb-run wrapper, same as the window test), the
  # headless offscreen variant (VK_EXT_headless_surface) wherever the
  # loader+ICD expose it. Everything else skips gracefully — the test
  # never fails just for lacking a runtime. M7-T6: it links vk* and the
  # eng_vk_raw_* accessors directly, so it needs the LOADER at link time
  # (the no-loader eng_vk stubs don't cover the raw surface) — built only
  # when the loader was found, the same conditional-build pattern as the
  # GLFW/window test above. The windows CI runner has no Vulkan SDK, so
  # this and test_render are simply absent there; the loader-present paths
  # stay covered by the linux job + the real-GPU sign-offs.
  if(ENGINE_VULKAN_LIB)
    add_executable(test_swapchain test/native/test_swapchain.c)
    target_link_libraries(test_swapchain PRIVATE engine_native)
    find_program(XVFB_RUN_SC xvfb-run)
    if(XVFB_RUN_SC)
      add_test(NAME swapchain COMMAND ${XVFB_RUN_SC} -a $<TARGET_FILE:test_swapchain>)
    else()
      add_test(NAME swapchain COMMAND test_swapchain)
    endif()
  endif()

  # Render test (M0-T9): headless offscreen render -> readback -> pixel
  # asserts + committed golden image. Needs the loader + an ICD exposing
  # VK_EXT_headless_surface; skips gracefully otherwise (never fails just
  # for lacking a runtime). SPIR-V comes from shaders/spv/ (build_shaders.
  # py must have run first — tools/run_tests.py and CI do), the golden
  # image from test/native/golden/. M7-T6: like test_swapchain, it calls
  # vk* + the eng_vk_raw_* accessors directly from main(), so it is built
  # only when the loader was found (same conditional-build pattern).
  if(ENGINE_VULKAN_LIB)
    add_executable(test_render test/native/test_render.c)
    target_link_libraries(test_render PRIVATE engine_native)
    target_compile_definitions(test_render PRIVATE
      ENG_SHADER_DIR="${CMAKE_CURRENT_SOURCE_DIR}/shaders/spv"
      ENG_GOLDEN_DIR="${CMAKE_CURRENT_SOURCE_DIR}/test/native/golden")
    add_test(NAME render COMMAND test_render)
  endif()

  # Assets test (M1-T2): fixture decode -> dimensions + pixel-hash
  # goldens + hand-computed mip texels + error paths. Pure CPU (stb),
  # runs everywhere — no loader, no display needed.
  add_executable(test_assets test/native/test_assets.c)
  target_link_libraries(test_assets PRIVATE engine_native)
  target_compile_definitions(test_assets PRIVATE
    ENG_FIXTURE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/test/fixtures")
  add_test(NAME assets COMMAND test_assets)

  # glTF test (M1-T3): ground truth for boxy.glb + boxy.gltf/.bin
  # (identical scene through both container paths) + 10 mutated corrupt
  # fixtures that must return clean errors (ASan is the regression
  # gate — ADR-03). Pure CPU, runs everywhere.
  add_executable(test_gltf test/native/test_gltf.c)
  target_link_libraries(test_gltf PRIVATE engine_native)
  target_compile_definitions(test_gltf PRIVATE
    ENG_GLTF_FIXTURE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/test/fixtures/gltf")
  add_test(NAME gltf COMMAND test_gltf)

  # Mesh GPU import test (M1-T5): staging-ring upload round-trip
  # (create -> wait -> readback == source bytes), live-count diagnostic,
  # error paths. Needs a device (lavapipe/llvmpipe); skips gracefully
  # without one — never fails just for lacking a runtime.
  add_executable(test_mesh test/native/test_mesh.c)
  target_link_libraries(test_mesh PRIVATE engine_native)
  add_test(NAME mesh COMMAND test_mesh)

  # Mesh pipeline test (M1-T7): the indexed-draw path — mesh upload,
  # pipeline_mesh (fallbacks + push constants + vertex input), per-draw
  # descriptor sets (two materials, one mesh), readback pixel asserts.
  # Needs a device (lavapipe/llvmpipe) + the mesh_pbr SPIR-V; skips
  # gracefully without a runtime.
  add_executable(test_pbr_mesh test/native/test_pbr_mesh.c)
  target_link_libraries(test_pbr_mesh PRIVATE engine_native)
  target_compile_definitions(test_pbr_mesh PRIVATE
    ENG_SHADER_DIR="${CMAKE_CURRENT_SOURCE_DIR}/shaders/spv")
  add_test(NAME pbr_mesh COMMAND test_pbr_mesh)

  # M2-T1 debug repro: the 'pbr_lights' pipeline (binding-14 storage
  # buffer) drawn natively — isolates the Goose 120_lights segfault.
  add_executable(test_pbr_lights test/native/test_pbr_lights.c)
  target_link_libraries(test_pbr_lights PRIVATE engine_native)
  target_compile_definitions(test_pbr_lights PRIVATE
    ENG_SHADER_DIR="${CMAKE_CURRENT_SOURCE_DIR}/shaders/spv")
  add_test(NAME pbr_lights COMMAND test_pbr_lights)

  # Sky pipeline test (M1-T9 + issue #2): pipeline_sky create + draw_sky
  # recording, and the handle-list validation contract — sized lists
  # with null data pointers must fail ENG_ERR_BAD_ARG up front, not
  # crash in the resolve loops (draw_mesh's null checks are covered in
  # test_pbr_mesh). Needs a device (lavapipe/llvmpipe) + the skybox
  # SPIR-V; skips gracefully without a runtime.
  add_executable(test_sky test/native/test_sky.c)
  target_link_libraries(test_sky PRIVATE engine_native)
  target_compile_definitions(test_sky PRIVATE
    ENG_SHADER_DIR="${CMAKE_CURRENT_SOURCE_DIR}/shaders/spv")
  add_test(NAME sky COMMAND test_sky)

  # Cubemap test (M1-T10): equirect -> cubemap CPU conversion (constant-
  # color golden, byte-exact) + cubemap texture upload/readback + the
  # cube/2D binding-kind validation on draw_sky/draw_mesh + the unbound-
  # pbr_ibl identity golden (black cube fallback = zero IBL radiance).
  # The CPU half runs everywhere; the GPU half skips gracefully without
  # a runtime. Needs a device (lavapipe/llvmpipe) + mesh_pbr/skybox
  # SPIR-V.
  add_executable(test_cube test/native/test_cube.c)
  target_link_libraries(test_cube PRIVATE engine_native)
  target_compile_definitions(test_cube PRIVATE
    ENG_SHADER_DIR="${CMAKE_CURRENT_SOURCE_DIR}/shaders/spv"
    ENG_FIXTURE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/test/fixtures")
  add_test(NAME cube COMMAND test_cube)

  # Readback pixel-decode test (real-GPU sign-off): the swapchain readback
  # decodes the format-preference set (RGBA8 / BGRA8 / A2B10G10R10 packed
  # 10-bit) to RGBA8 — the AMD driver's preferred surface format made
  # save_ppm read packed bytes as 8-bit channels (golden.ppm went green).
  # Pure CPU, runs everywhere.
  add_executable(test_readback test/native/test_readback.c)
  target_link_libraries(test_readback PRIVATE engine_native)
  add_test(NAME readback COMMAND test_readback)

  # Jolt build integration (M4-T1): eng_jolt_version() reports the pinned
  # Jolt Physics major/minor/patch of the library engine_native built, and
  # the major must be 5 (R-PHY-1). Pure CPU — runs under every preset
  # (dev/ci/asan), which is also where the ASan compile check lives.
  add_executable(test_jolt test/native/test_jolt.c)
  target_link_libraries(test_jolt PRIVATE engine_native)
  add_test(NAME jolt COMMAND test_jolt)

  # Jolt HelloWorld spike (M4-T2): the shim's first end-to-end scenario —
  # floor + dropped sphere stepped until sleep, twice for bit-identical
  # determinism, invalid handles as no-ops. Pure CPU, runs everywhere
  # (asan preset exercises the shim + Jolt under ASan/UBSan).
  add_executable(test_jolt_spike test/native/test_jolt_spike.c)
  target_link_libraries(test_jolt_spike PRIVATE engine_native)
  add_test(NAME jolt_spike COMMAND test_jolt_spike)

  # Audio spike test (M9-T1): builds everywhere (the shim always does,
  # GLFW/eng_vk pattern); branches internally on eng_audio_backend() —
  # the phonon suite runs the full M9-T1 scenario (backend
  # create/destroy, fixture scene, HRTF + stereo impulse renders,
  # occlusion/reflection/reverb readouts, versioned bake round-trip)
  # when tools/fetch_audio.py has run, and the fallback suite asserts
  # the explicit degradation (R-AUDIO-13: every create fails with
  # ENG_AUDIO_STATUS_NO_BACKEND) when it has not. Pure CPU — the phonon
  # path is headless (no device), so it runs under every preset incl.
  # ASan (ADR-14's promise: ASan covers the shim around phonon).
  add_executable(test_audio_spike test/native/test_audio_spike.c)
  target_link_libraries(test_audio_spike PRIVATE engine_native)
  add_test(NAME audio_spike COMMAND test_audio_spike)

  # Audio decode-matrix gate (M9-T2, ADR-15 §9): the vendored miniaudio
  # header decodes the committed fixtures headless with stable hashes, and
  # its null backend opens with no real device (R-AUDIO-16). Pure CPU + the
  # null backend — runs under every preset (dev/ci/asan), no phonon fetch,
  # no audio hardware, no display. Links engine_native (which bundles
  # miniaudio_impl); the test includes miniaudio.h's declarations directly.
  add_executable(test_audio_decode test/native/test_audio_decode.c)
  target_link_libraries(test_audio_decode PRIVATE engine_native)
  target_include_directories(test_audio_decode PRIVATE third_party/miniaudio)
  target_compile_definitions(test_audio_decode PRIVATE
    ENG_AUDIO_FIXTURE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/test/fixtures/audio")
  add_test(NAME audio_decode COMMAND test_audio_decode)

  # Mixer gate (M9-T2): the fixed-size real-time mixer (eng_mix) verified
  # headless to the exact sample — exact sample counts, loop boundaries, bus
  # gain/mute/solo, pause/resume, underrun reporting, bounded allocation,
  # plus the gain chain, pitch, effect sends, channel mapping, and the
  # config-persistence get/set surface (R-AUDIO-1/10, R-AUDIO-16). Pure CPU
  # + the pure mixer core — no device, no thread, no phonon, no display, so
  # it runs under every preset (dev/ci/asan).
  add_executable(test_audio_mix test/native/test_audio_mix.c)
  target_link_libraries(test_audio_mix PRIVATE engine_native)
  add_test(NAME audio_mix COMMAND test_audio_mix)

  # Stream/clip gate (M9-T2): the decode + streaming layer (eng_stream) —
  # fixture clips preload AND stream to the same stable hashes as the c1
  # decode goldens, loop boundaries wrap exactly (intro-once + region),
  # reads stay bounded (exact counts, sentinel, partial EOF, AT_END), and
  # preload/unload + the fixed pools fail clean. Pure CPU + the vendored
  # miniaudio decoders — no device, no thread, no phonon, no display, so it
  # runs under every preset (dev/ci/asan).
  add_executable(test_audio_stream test/native/test_audio_stream.c)
  target_link_libraries(test_audio_stream PRIVATE engine_native)
  target_compile_definitions(test_audio_stream PRIVATE
    ENG_AUDIO_FIXTURE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/test/fixtures/audio")
  add_test(NAME audio_stream COMMAND test_audio_stream)

  # Device gate (M9-T2 c4 + M9-T3 c2): the device shim + the flat-queue
  # thread boundary — the M9-T2 "invalid device falls back to a silent/null
  # backend with an explicit logged error" criterion (forced-null devices
  # make it deterministic on hardware machines too), the command/event rings'
  # bounded drop-never-block policy, PLAY/underrun/stop events as data, and
  # the M9-T3 c2 spatial attach: the eng_spatial hook registers through the
  # command ring, the worker's spatial pass runs (PLAY's spatial_id binds,
  # the control surface syncs the voice gain, the voice-end releases), and a
  # dead spatial_id degrades to a dry voice — all on the forced null backend.
  # Runs the miniaudio device on its own timer thread (the null backend
  # headless, real hardware where present) — pure CPU otherwise, so it runs
  # under every preset (dev/ci/asan).
  add_executable(test_audio_device test/native/test_audio_device.c)
  target_link_libraries(test_audio_device PRIVATE engine_native)
  target_compile_definitions(test_audio_device PRIVATE
    ENG_AUDIO_FIXTURE_DIR="${CMAKE_CURRENT_SOURCE_DIR}/test/fixtures/audio")
  add_test(NAME audio_device COMMAND test_audio_device)

  # Spatial gate (M9-T3 c1): the engine-owned spatial state + the
  # deterministic spatialization math (eng_spatial) and the eng_mix block
  # hook, verified headless to the exact sample on the engine-pan fallback —
  # listener/source pools + lifecycles, seqlock snapshot state, distance +
  # cone attenuation, Doppler (pitch on the voice), equal-power pan L/R,
  # 2D mode, bind/voice-end release, the two-phase render (spatial + non-
  # spatial voices together), and the no-hook dry degradation (R-AUDIO-2/3/4,
  # R-AUDIO-16). Pure CPU + the pure mixer/spatial cores — no device, no
  # thread, no phonon, no display, so it runs under every preset (dev/ci/asan).
  add_executable(test_audio_spatial test/native/test_audio_spatial.c)
  target_link_libraries(test_audio_spatial PRIVATE engine_native)
  add_test(NAME audio_spatial COMMAND test_audio_spatial)

  # Shim core gate (M4-T3): gravity vs analytic, trimesh rest stability,
  # determinism state hash, params round-trips, layers/filters (R-PHY-8),
  # input validation. Pure CPU, runs everywhere.
  add_executable(test_jolt_core test/native/test_jolt_core.c)
  target_link_libraries(test_jolt_core PRIVATE engine_native)
  add_test(NAME jolt_core COMMAND test_jolt_core)

  # Shim world-management gate (M4-T4): set_transform teleports, is_valid
  # detects handle invalidation (R-PHY-7), body_count + world_reset clear
  # every body (R-PHY-9), the Goose slice boundary refuses short inputs,
  # and the padding-free params layout the Goose mirror depends on is
  # pinned with static_asserts. Pure CPU, runs everywhere.
  add_executable(test_jolt_world test/native/test_jolt_world.c)
  target_link_libraries(test_jolt_world PRIVATE engine_native)
  add_test(NAME jolt_world COMMAND test_jolt_world)

  # Shim character gate (M4-T6): CharacterVirtual creation + params, the
  # velocity/position/ground-state round trips, the behaviors the Goose
  # layer builds on (slope limit, auto-step, no wall penetration), the
  # reset lifecycle (R-PHY-9 clears characters too) and the slice-boundary
  # refusals; the padding-free params layout is pinned with
  # static_asserts. Pure CPU, runs everywhere.
  add_executable(test_jolt_character test/native/test_jolt_character.c)
  target_link_libraries(test_jolt_character PRIVATE engine_native)
  add_test(NAME jolt_character COMMAND test_jolt_character)

  # Shim cast gate (M4-T7): ray + shape casts against fixture bodies — hit
  # fraction/distance, surface normal, the user-data entity bridge, the
  # inside/miss/max-distance cases, unnormalized-direction handling, the
  # sphere/box/capsule casts and the point-overlap query, plus the reset
  # lifecycle and slice-boundary refusals; the padding-free result layout
  # the Goose mirror depends on is pinned with static_asserts. Pure CPU,
  # runs everywhere.
  add_executable(test_jolt_casts test/native/test_jolt_casts.c)
  target_link_libraries(test_jolt_casts PRIVATE engine_native)
  add_test(NAME jolt_casts COMMAND test_jolt_casts)

  # Shim constraint gate (M4-T8; R-PHY-4): point-to-point + hinge over the
  # fixture pair — the constrained body stays attached under gravity +
  # impulse (the PLAN distance probe), the hinge rotates about its axis
  # (angle readout + orbit plane + angular-velocity component), the break
  # force snaps loaded constraints (point AND hinge lambda paths), and the
  # lifecycle (destroy/reset/body_destroy cascade, refusals, static-static
  # inert). Pure CPU, runs everywhere.
  add_executable(test_jolt_constraints test/native/test_jolt_constraints.c)
  target_link_libraries(test_jolt_constraints PRIVATE engine_native)
  add_test(NAME jolt_constraints COMMAND test_jolt_constraints)

  # Shim debug-draw readout gate (M4-T9; R-EDIT-9): the contact capture
  # (per-step manifold readout — points, handles, user-data bridge,
  # normal, penetration; clears on step/reset; no-contact world reads 0)
  # and the constraint readouts (live-handle enumeration, the world anchor
  # riding the bodies, the hinge axis) the physics debug overlay draws
  # from — plus the mirror struct layouts pinned with _Static_asserts.
  # Pure CPU, runs everywhere.
  add_executable(test_jolt_debug test/native/test_jolt_debug.c)
  target_link_libraries(test_jolt_debug PRIVATE engine_native)
  add_test(NAME jolt_debug COMMAND test_jolt_debug)
endif()

# Windows DLL placement (M9-T8 portability pass, R-AUDIO-14's platform
# half): in the phonon shape every executable linking engine_native
# bundles eng_audio.o, which references phonon's ipl* symbols — each
# binary carries a runtime dependency on phonon.dll. Linux/macOS resolve
# it via the -Wl,-rpath above; MSVC has no rpath and the loader looks in
# the executable's directory and PATH only, so phonon.dll (+ the
# GPUUtilities/TrueAudioNext companions when the release ships them) is
# copied beside each test executable POST_BUILD — covering ctest and
# direct runs under every generator (single- and multi-config: the
# $<TARGET_FILE_DIR> genex resolves per-config). Goose-built programs are
# out of reach from here (the sidecar builds in Goose's package dir):
# tools/steamaudio/lib/windows-x64 on PATH, or the DLLs beside the
# sidecar — docs/arch/audio.md "Portability & deployment". The windows
# CI job deliberately builds the fallback (no fetch), so this fires only
# for a developer who opted into tools/fetch_audio.py on Windows.
if(ENGINE_PHONON_FOUND AND WIN32)
  get_filename_component(ENGINE_PHONON_DLL_DIR ${ENGINE_PHONON_LIB} DIRECTORY)
  set(ENGINE_PHONON_DLLS
    ${ENGINE_PHONON_DLL_DIR}/phonon.dll
    ${ENGINE_PHONON_DLL_DIR}/GPUUtilities.dll
    ${ENGINE_PHONON_DLL_DIR}/TrueAudioNext.dll)
  # Every test target that links engine_native. The if(TARGET ${_eng_test})
  # guard keeps a renamed/removed test a no-op and makes the
  # ENGINE_BUILD_TESTS=OFF package shape silent. Note the ${...} deref:
  # if(TARGET) does NOT expand a bare variable name (it would look for a
  # target literally named "_eng_test"). The $<TARGET_FILE_DIR:_eng_test>
  # genex likewise carries the concrete name — _eng_test expands at
  # configure time, the genex resolves per-config at generate time.
  foreach(_eng_test IN ITEMS
        test_core test_vk test_window test_swapchain test_render
        test_assets test_gltf test_mesh test_pbr_mesh test_pbr_lights
        test_sky test_cube test_readback test_jolt test_jolt_spike
        test_audio_spike test_audio_decode test_audio_mix test_audio_stream
        test_audio_device test_audio_spatial test_jolt_core test_jolt_world
        test_jolt_character test_jolt_casts test_jolt_constraints
        test_jolt_debug)
    if(TARGET ${_eng_test})
      foreach(_eng_dll IN LISTS ENGINE_PHONON_DLLS)
        if(EXISTS ${_eng_dll})
          add_custom_command(TARGET ${_eng_test} POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                    ${_eng_dll} "$<TARGET_FILE_DIR:${_eng_test}>/")
        endif()
      endforeach()
    endif()
  endforeach()
endif()

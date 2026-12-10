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

include(FetchContent)

# --- Vulkan headers ----------------------------------------------------------
if(ENGINE_BUILD_VULKAN)
  FetchContent_Declare(vulkan-headers
    GIT_REPOSITORY https://github.com/KhronosGroup/Vulkan-Headers.git
    GIT_TAG        ${ENGINE_VULKAN_SDK_TAG}
    GIT_SHALLOW    TRUE)
  FetchContent_MakeAvailable(vulkan-headers) # provides Vulkan::Vulkan (headers)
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
  FetchContent_Declare(glfw
    GIT_REPOSITORY https://github.com/glfw/glfw.git
    GIT_TAG        ${ENGINE_GLFW_TAG}
    GIT_SHALLOW    TRUE)
  FetchContent_MakeAvailable(glfw) # provides the glfw target
endif()

# --- Shim object libraries ----------------------------------------------------
# M0-T1: core (version) + window (lifecycle stubs). Further shims join per
# PLAN.md: eng_vk (M0-T6), eng_render, eng_assets (M1), eng_jolt (M4),
# eng_imgui + eng_slang (M6, editor-only).

add_library(eng_core OBJECT src/core/eng_core.c)
target_include_directories(eng_core PUBLIC src/include)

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

# --- Shim-wide compile flags ---------------------------------------------------
set(ENGINE_SHIM_OBJECTS eng_core eng_window)
foreach(tgt IN LISTS ENGINE_SHIM_OBJECTS)
  target_compile_options(${tgt} PRIVATE -ffunction-sections -fdata-sections)
  if(MSVC)
    target_compile_options(${tgt} PRIVATE /W4)
    if(ENGINE_WERROR)
      target_compile_options(${tgt} PRIVATE /WX)
    endif()
  else()
    target_compile_options(${tgt} PRIVATE -Wall -Wextra)
    if(ENGINE_WERROR)
      target_compile_options(${tgt} PRIVATE -Werror)
    endif()
  endif()
endforeach()

# --- engine_native: the static library Goose links -----------------------------
add_library(engine_native STATIC
  $<TARGET_OBJECTS:eng_core>
  $<TARGET_OBJECTS:eng_window>)
target_include_directories(engine_native PUBLIC src/include)
# Propagate the section-splitting link flag to whatever links this archive
# (the Goose wrapper takes the target's full link line).
target_link_options(engine_native INTERFACE "-Wl,--gc-sections")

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
endif()

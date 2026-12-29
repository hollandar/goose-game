// miniaudio implementation TU (M9-T2).
//
// Vendored third-party code (third_party/miniaudio, v0.11.26, public
// domain / MIT-0 — the license statements live at the end of the header)
// in its own translation unit so the engine's -Wall -Wextra -Werror /
// MSVC /W4 /WX never applies to it (CMake compiles this file with warnings
// off). Exactly one TU in the build defines MINIAUDIO_IMPLEMENTATION.
//
// miniaudio dlopen()s every platform audio backend at runtime (WASAPI via
// mmdevapi.dll, ALSA via libasound, CoreAudio via its framework path, ...),
// so this TU carries NO link-time dependency on any platform audio library —
// only libc + libm (see the undefined-symbol set: dlopen/dlsym/pthread_*/
// exp/log/pow). The null backend + the built-in dr_wav/dr_flac/dr_mp3
// decoders are pure CPU, which is what makes the mixer testable headless
// (R-AUDIO-16) and the decode matrix (ADR-15 §9) satisfiable from this one
// vendored header. Do not add code here; do not include anything else.
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

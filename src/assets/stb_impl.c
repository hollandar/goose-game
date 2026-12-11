// stb_image implementation TU (M1-T2).
//
// Vendored third-party code (third_party/stb, v2.34, public domain) in
// its own translation unit so the engine's -Wall -Wextra -Werror / MSVC
// /W4 /WX never applies to it (CMake compiles this file with warnings
// off). Exactly one TU in the build defines STB_IMAGE_IMPLEMENTATION.
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

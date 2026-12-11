// cgltf_impl.c — the single implementation TU for vendored cgltf
// (third_party/cgltf/cgltf.h, pinned commit — ADR-03). Same pattern as
// stb_impl.c: compiled with warnings off so vendored code never trips
// ENGINE_WERROR. Do not add code here; do not include anything else.
#define CGLTF_IMPLEMENTATION
#include "cgltf.h"

// Engine core shim: version + engine-wide constants.
// M0-T1 skeleton (PLAN.md); real subsystem lifecycle grows per milestone.
// Conventions: DESIGN.md §6.2 — eng_ prefix, flat C types only.
#ifndef ENG_CORE_H
#define ENG_CORE_H

#include <stdint.h>

#define ENGINE_VERSION_MAJOR 0
#define ENGINE_VERSION_MINOR 1
#define ENGINE_VERSION_PATCH 0

// Packed engine version: major<<32 | minor<<16 | patch.
uint64_t eng_version(void);

#endif // ENG_CORE_H

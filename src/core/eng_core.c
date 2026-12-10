// Engine core shim — M0-T1 stub. See eng_core.h.
#include "eng_core.h"

uint64_t eng_version(void) {
    return ((uint64_t)ENGINE_VERSION_MAJOR << 32) |
           ((uint64_t)ENGINE_VERSION_MINOR << 16) |
           ((uint64_t)ENGINE_VERSION_PATCH);
}

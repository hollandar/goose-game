// Shared cross-boundary types for the eng_ shims (M0-T6).
//
// These mirror how Goose slices arrive at C (docs/packages.md,
// DESIGN.md §6.2-6.3): a Goose `const u8[:]` / `u8[:]` reaches C as
// { data, len }, not NUL-terminated; shims copy into bounded buffers
// when a C string is needed. The physics package's generated sl_* types
// use exactly these layouts.
#ifndef ENG_TYPES_H
#define ENG_TYPES_H

#include <stdint.h>

// A Goose `const u8[:]` (read-only string slice).
typedef struct { const char* data; int64_t len; } EngStr;

// A Goose `u8[:]` (writable byte slice): `data` points at `len` bytes the
// caller may fill. Shims copy at most `len` bytes and return the full
// length (the Goose wrapper resizes to what fit — physics error_into
// pattern).
typedef struct { uint8_t* data; int64_t len; } EngU8Slice;

// A Goose `const u8[:]` over bytes (read-only byte slice — M9-T1's bake
// container loading; same { data, len } marshaling as EngStr but over
// u8, the shim never writes through `data`).
typedef struct { const uint8_t* data; int64_t len; } EngU8ConstSlice;

// A Goose `const f32[:]` (read-only float slice — same { data, len }
// marshaling; eng_render_bind_uniform's uniform data).
typedef struct { const float* data; int64_t len; } EngF32Slice;

// Writable element slices (M1-T3): Goose `u32[:]` / `f32[:]` marshal
// like EngU8Slice — a { data, len } pair whose data the shim fills.
// Shims copy at most `len` elements and return the full count; the
// Goose wrapper resizes to what fit.
typedef struct { uint32_t* data; int64_t len; } EngU32Slice;
typedef struct { float* data; int64_t len; } EngF32SliceMut;

// A Goose `const u32[:]` (read-only uint32 slice — M4-T4's trimesh index
// lists; same { data, len } marshaling, the shim never writes through
// `data`).
typedef struct { const uint32_t* data; int64_t len; } EngU32ConstSlice;

// A Goose `const i32[:]` (read-only int32 slice — M9-T1's mesh triangle
// lists + per-triangle material indices; same { data, len } marshaling,
// the shim never writes through `data`).
typedef struct { const int32_t* data; int64_t len; } EngI32Slice;

// A Goose `const u64[:]` (read-only handle slice — M1-T7's per-draw
// texture/sampler handle lists; same { data, len } marshaling).
typedef struct { const uint64_t* data; int64_t len; } EngU64Slice;

// A Goose `const i64[:]` (read-only int slice — M1-T7's mesh-pipeline
// binding spec triples; same { data, len } marshaling).
typedef struct { const int64_t* data; int64_t len; } EngI64Slice;

#endif // ENG_TYPES_H

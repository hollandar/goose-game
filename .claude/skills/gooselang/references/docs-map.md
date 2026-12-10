# Goose docs map

All paths relative to `~/.local/goose/docs/`. Read the listed section
instead of guessing syntax; each entry says what it's for.

## Contents

- [tutorial.md](#tutorialmd) — learn by example, 20 sections
- [reference.md](#referencemd) — the language reference, 24 chapters
- [goose_spec.md](#goose_specmd) — normative specification
- [stdlib.md](#stdlibmd) — standard library, module by module
- [packages.md](#packagesmd) — packages & native sidecars
- [testing.md](#testingmd) — test suite conventions
- [command_line.md](#command_linemd) — CLI in depth
- [C++/Rust translation guide](#cpprust-translation-guide) — pattern porting
- [implementation.md](#implementationmd) — compiler internals
- [Other docs](#other-docs) — editors, debugger, design
- [Samples](#samples) — 35 runnable programs

## tutorial.md

The fastest on-ramp; 1,766 lines, example-driven.

| § | Topic |
|---|-------|
| 1 | The core idea (no heap) |
| 2 | Running something |
| 3 | Familiar syntax |
| 4 | Where values live |
| 5 | The array family |
| 6 | Strings are byte arrays |
| 7 | Slices that cannot dangle |
| 8 | Nested data stays inline |
| 9 | Enums, in two sizes |
| 10 | Linking things without pointers |
| 11 | Lifetimes that do not nest |
| 12 | Errors, and `return … from` |
| 13 | Generics, and blocks that disappear |
| 14 | Threads that share nothing |
| 15 | Saving and loading data as bytes |
| 16 | Calling C |
| 17 | About the speed |
| 18 | Limitations |
| 19 | Calling Goose from C |
| 20 | Where to go next |

## reference.md

The language reference — chapter per topic, with normative detail.

| Ch | Topic | Ch | Topic |
|----|-------|----|-------|
| 1 | Lexical structure | 13 | Growing, shrinking, assigning whole arrays |
| 2 | Declarations, variables, scope | 14 | Reusable pools |
| 3 | Scalars and arithmetic | 15 | Index types and checkfree functions |
| 4 | Where values live | 16 | Expressions and control flow |
| 5 | The array family | 17 | Functions |
| 6 | Strings and text | 18 | Generics and function values |
| 7 | Slices | 19 | Recursion |
| 8 | Structs | 20 | Long-distance return and errors |
| 9 | Enums (algebraic data types) | 21 | Program structure |
| 10 | References and optionals | 22 | Threads |
| 11 | Relative references | 23 | Serialization |
| 12 | Lifetimes: roots, stores, writability | 24 | Calling C and being called from C |
| — | Builtins: ch. 25 | — | Appendices: A keywords/operators, B glossary |

Frequent engine questions → chapters: FFI = 24 (tutorial §16/§19 too);
block-as-callback = 18; error handling = 20; program layout/imports = 21;
array/slice semantics = 5, 7, 13; structs vs enums = 8, 9.

## goose_spec.md

The normative spec (5,646 lines) — when behavior is in question, this is
the tiebreaker. §1 core concepts, §3 types, §4 values/copying/assignment,
§5 resizable/shrink rules, §7 functions, §9 references/lifetimes/safety,
§10 compilation model, §11 program structure, §12 builtins/stdlib/v1
gaps. Appendix C is normative for the C backend (representation & calling
convention — matters for FFI struct layout); Appendix D is a grammar
sketch.

## stdlib.md

Module by module (3,250 lines). Sections: `std` (the big one — print,
format, file/socket/process, assertions), `exception`, `dictionary`,
migrating-from-reusable, `slot_pool`, `slice_pool`, `vec`, `mat`, `quat`,
`math`, `os`, `ffi`, `binary`, `base64`, `csv`, `json`, `regex`, and the
batteries-included `gfx`, `audio`, `physics`, `ui`. The engine uses
`std`, `vec`, `mat`, `quat`, `math` (ADR-01); `json`/`binary` matter for
M1 asset import and config; `os` for the M0-T10 log/config file sinks.

## packages.md

How packages, root files and native sidecars work. §1 running and
building, §2 using a package (the `import x from "../..";` form the
examples/tests use), §3 a program with C of its own, §4 making a package
(`.build` files, `cmake_target`, `embed_file`, `main_thread_only` —
exactly the engine's `engine.build` mechanism), §5 the cache
(`~/.goose/build`).

## testing.md

The Goose project's own test-suite conventions (fixtures, configurations
and backends, expected output and diagnostics, additional compiler
checks, fixture audit). Useful when writing harness-level tests; this
repo's simpler `expected.txt` convention is documented in
`references/project.md` instead.

## command_line.md

CLI in depth: §1 commands, §2 running, §3 building an executable, §4
checking, §5 options for run/build/check, §6 what goose prints, §7
packages, §8 writing the C yourself (`goose -o out.c`), §9 formatting,
§10 language server, §11 toolchain/version/help/completion, §12
environment and files, §13 exit status, §14 compiler-dev options.

## C++/Rust translation guide

`Goose for C++ and Rust Programmers Translating Common Patterns.md`
(890 lines) — the right entry point for porting: how each common pattern
maps (containers, ownership, errors, interfaces) and what disappears
(no heap → no `unique_ptr`/`Vec`/allocators).

## implementation.md

Compiler internals (7,985 lines) — only for compiler work or deep
debugging (`goose help internals` covers the CLI side).

## Other docs

- `index.md` — docs home; `design/` — design rationale.
- `editors.md` — editor/LSP setup. `debugger.md` — gdb/lldb workflows
  (build with `-g`).

## Samples

`~/.local/goose/samples/` — runnable, numbered, increasingly ambitious:
01_tour, 02_memory, 03_strings, 04_errors, 05_shapes, 06_functions,
07_sieve, 08_bignum, 09_sorting, 10_sudoku, 11_maze, 12_huffman,
13_linked_list, 14_bst, 15_word_freq, 16_records, 17_calc, 18_json,
19_vm, 20_life, 21_raytrace, 22_image_filters, 23_mandelbrot_threads,
24_call_c, 25_serialize, 26_file_tree, 27_gfx_cube, 28_physics_boxes,
29_ui_todo, 30_mini_minecraft, 31_mini_doom, 32_pool_worker_snapshots,
33_linear_handles, 34_coro_patrol, 35_coro_server (+ `call_c.h`, `data/`).

Grep samples for idioms: `grep -rn "extern fn" ~/.local/goose/samples/`,
`grep -rn "return .* from" ...`, etc. 24_call_c is the FFI starting
point; 02_memory the memory-model one; 13/14 the data-structure ones.

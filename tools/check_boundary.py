#!/usr/bin/env python3
"""M8-T4 check-boundary: the package-boundary & narrow-module audit
(R-ARCH-2, R-EXT-5/C-3, PLAN M8-T4's test criterion — "compile-time/API
checks reject an internal-module import and a reference crossing a
boundary").

Goose has no compiler-level module visibility (packages.md defines no
internal/export modifier), so the boundary is enforced here, statically,
on top of doc_lint's public/private convention — the same layering the
doc_lint gate uses, extended from "every public fn is documented" to
"nothing reaches past the public surface".

Rules (all static text analysis; no compiler, no execution):

  B1 internal imports — game-side code (examples/) must not import an
     internal module. Internal set: render_bindings (generated
     reflection tables — engine-internal plumbing with its own drift
     gate; a game has no use for std140 offsets). Root engine modules
     may import it (render/scene/sky/assets do), and so may test/ —
     the repo-only verification harness legitimately checks the
     reflection layer against the engine's own constants
     (120_lights/130_light_types/150_skinning).

  B2 cross-module privacy — every `mod::sym` reference to an engine
     module must resolve to a PUBLIC symbol of that module: a non-extern
     fn without a private marker (doc_lint's rule, imported from
     doc_lint.py so the convention has one definition), or a top-level
     const/let/struct without a private marker (same marker rules: a
     `// private:` comment above, or under a `// === ... (private) ...`
     section header). `extern fn` is the raw binding layer — private by
     convention (doc_lint's rule); a cross-module reference to another
     module's extern fn is a boundary violation (the typed wrapper above
     it is the API). Top-level `var` (the g_* arena/state convention) is
     never public — module internals, referenced only in-module.

  B3 flat native signatures (R-EXT-5, DESIGN constraint C-3) — every
     `extern fn` signature carries only flat data: scalars, bool,
     slices (`T[:]`), fixed arrays (`T[k]`), mirror-struct types, and
     `&` on those flat types (the compiler-managed FFI in/out-param
     pattern — `i32&`, `const JoltBodyParamsRaw&`; the struct is fixed
    -size flat data, the reference cannot escape its scope). Rejected:
     growable tails (`T[>..]`) and static-capacity arrays (`T[..k]` —
     the FFI layout pitfall), which are the dynamic values C-3 keeps
     out of native code, and `thread_fn` anywhere in an engine module
     (engine.build is main_thread_only; C-3 forbids references crossing
     thread queues).

Audit note (recorded in docs/arch/boundaries.md): qualified access to a
sibling module resolves through the package import without a local
dotted import (test/integration/86_keybinds calls input:: with only the
package + render/assets/editor/imgui imports and compiles) — so import
presence is NOT enforceable as a rejection rule; the --stats summary is
the coupling record instead.

Stdlib modules (std, vec, mat, quat, math, json, os, binary, dictionary,
slot_pool, slice_pool, ffi, exception, csv, base64, regex) are out of
scope — they are not the engine package. Comment lines (// and ///) are
skipped: doc-comment examples are compiled by doc_lint --compile, not
live code.

Usage:
    python3 tools/check_boundary.py          # the CI gate (exit 1 = violations)
    python3 tools/check_boundary.py --stats  # also print the audit summary

The audit summary (module -> imports, symbol counts) is the recorded
R-ARCH-2 audit; docs/arch/boundaries.md carries the prose record.
"""

import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import doc_lint  # noqa: E402  (FN_RE/SECTION_RE/parse_module — one definition of public/private)

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

INTERNAL_MODULES = {"render_bindings"}  # generated; engine-internal reflection tables

STDLIB = {
    "std", "vec", "mat", "quat", "math", "json", "os", "binary",
    "dictionary", "slot_pool", "slice_pool", "ffi", "exception",
    "csv", "base64", "regex",
}

CONST_RE = re.compile(r"^(const|let|struct|enum)\s+(\w+)")
IMPORT_RE = re.compile(r"^import\s+([\w.]+)(?:\s+from\s+\"[^\"]*\")?\s*;")
NAMESPACE_RE = re.compile(r"^namespace\s+(\w+)\s*;")
EXTERN_START_RE = re.compile(r"^extern\s+fn\s+(\w+)\s*\(")
THREAD_RE = re.compile(r"\bthread_fn\b")

# B3: dynamic value shapes rejected in extern signatures (C-3 keeps
# them out of native code; `&` on flat types is the sanctioned FFI
# in/out-param pattern and is allowed).
FLAT_BAD_RE = re.compile(r"\[\s*>|\[\s*\.\.")


def root_modules():
    """module name -> path, from the root *.goose namespace declarations."""
    mods = {}
    for fn in sorted(os.listdir(REPO)):
        if not fn.endswith(".goose"):
            continue
        path = os.path.join(REPO, fn)
        with open(path, encoding="utf-8") as f:
            for ln in f:
                m = NAMESPACE_RE.match(ln)
                if m:
                    mods[m.group(1)] = path
                    break
    return mods


def consumer_files(mods):
    """Every Goose file the boundary applies to: the root modules plus
    everything under examples/ and test/ (game-side code)."""
    out = list(mods.values())
    for sub in ("examples", "test"):
        base = os.path.join(REPO, sub)
        for dirpath, _dirnames, filenames in os.walk(base):
            for fn in sorted(filenames):
                if fn.endswith(".goose"):
                    out.append(os.path.join(dirpath, fn))
    return sorted(out)


def is_private_above(lines, i):
    """doc_lint's private-marker rules for a declaration at lines[i]:
    a `// private:` comment in the comment run directly above, or a
    `// === ... (private) ... ===` section header above (handled by the
    caller's section tracking is fn-only in doc_lint; consts/structs get
    the explicit-marker half plus the section scan below)."""
    k = i - 1
    while k >= 0 and lines[k].startswith("//") and not lines[k].startswith("///"):
        if lines[k].strip().startswith("// private:"):
            return True
        k -= 1
    return False


def scan_module(path):
    """(namespace, public_syms, extern_syms) for one engine module file.

    public_syms: fns per doc_lint (non-extern, non-private) + top-level
    const/let/struct/enum without a private marker. extern_syms: the raw
    binding layer (private by convention — B2 rejects cross-module use).
    Top-level `var` is never public (the g_* state convention).
    """
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
    ns = None
    for ln in lines:
        m = NAMESPACE_RE.match(ln)
        if m:
            ns = m.group(1)
            break
    fns = doc_lint.parse_module(path)
    public, externs = set(), set()
    private_section = False
    for fn in fns:
        # doc_lint.parse_module bakes section privacy into fn.private,
        # but it does not expose the section state per line; recompute
        # the section walk for const/struct below and reuse fn.private.
        if fn.is_extern:
            externs.add(fn.name)
        elif not fn.private:
            public.add(fn.name)
    for i, ln in enumerate(lines):
        sec = doc_lint.SECTION_RE.match(ln)
        if sec:
            private_section = "(private)" in sec.group(1)
            continue
        m = CONST_RE.match(ln)
        if m and not private_section and not is_private_above(lines, i):
            public.add(m.group(2))
    return ns, public, externs


def parse_file(path):
    """(namespace|None, imported modules, code lines without comments)."""
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
    ns = None
    imports = set()
    for ln in lines:
        m = NAMESPACE_RE.match(ln)
        if m:
            ns = m.group(1)
        m = IMPORT_RE.match(ln)
        if m:
            dotted = m.group(1)
            imports.add(dotted.rsplit(".", 1)[-1])
    return ns, imports, lines


def extern_decls(lines):
    """(line_no, joined_signature) for every extern fn, joining the
    wrapped multi-line signatures physics.goose uses."""
    out = []
    i = 0
    while i < len(lines):
        m = EXTERN_START_RE.match(lines[i])
        if m:
            buf, j = lines[i], i
            while "= \"" not in buf and j + 1 < len(lines):
                j += 1
                buf += " " + lines[j].strip()
            out.append((i + 1, buf))
        i += 1
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--stats", action="store_true",
                    help="print the audit summary (module -> imports, symbol counts)")
    args = ap.parse_args()

    mods = root_modules()
    mod_names = set(mods)
    ref_re = re.compile(r"\b(" + "|".join(sorted(mod_names, key=len, reverse=True)) + r")::(\w+)")

    info = {}
    for name, path in mods.items():
        info[name] = scan_module(path)

    violations = []  # (rule, path, line, text)
    stats = []
    for path in consumer_files(mods):
        rel = os.path.relpath(path, REPO)
        ns, imports, lines = parse_file(path)
        in_examples = rel.startswith("examples" + os.sep)  # game-side code
        if args.stats:
            imported = sorted(i for i in imports if i in mod_names)
            stats.append(f"{rel}: imports {', '.join(imported) if imported else '(none)'}")
        # B1: game-side code must not import an internal module.
        if in_examples:
            for i, ln in enumerate(lines):
                m = IMPORT_RE.match(ln.strip())
                if m and m.group(1).rsplit(".", 1)[-1] in INTERNAL_MODULES:
                    violations.append(("B1", rel, i + 1,
                                       f"imports internal module '{m.group(1)}' (game-side code)"))
        is_engine_module = path in mods.values()
        for i, ln in enumerate(lines):
            stripped = ln.strip()
            if not stripped or stripped.startswith("//") or stripped.startswith("///"):
                continue
            # B3: no thread_fn in an engine module (main_thread_only sidecar).
            if is_engine_module and THREAD_RE.search(ln):
                violations.append(("B3", rel, i + 1,
                                   "thread_fn in an engine module (engine.build is main_thread_only; C-3)"))
            for m in ref_re.finditer(ln):
                mod, sym = m.group(1), m.group(2)
                if ns is not None and mod == ns:
                    continue  # same-module reference
                if mod not in mod_names:
                    continue  # stdlib or unknown (goose check owns those)
                _ns, public, externs = info[mod]
                # B2: only public symbols cross the module boundary.
                if sym in externs:
                    violations.append(("B2", rel, i + 1,
                                       f"'{mod}::{sym}' is an extern fn — the raw binding layer is private by convention"))
                elif sym not in public:
                    violations.append(("B2", rel, i + 1,
                                       f"'{mod}::{sym}' is not public in '{mod}' (private marker, g_* state, or unknown symbol)"))
        # B3 signature scan (multi-line aware).
        if is_engine_module:
            for line_no, sig in extern_decls(lines):
                m = FLAT_BAD_RE.search(sig)
                if m:
                    violations.append(("B3", rel, line_no,
                                       f"extern fn signature carries a dynamic value near '{m.group(0)}' (C-3)"))

    # dedupe (a line may repeat the same reference)
    violations = sorted(set(violations))

    if args.stats:
        print("--- audit summary (R-ARCH-2) ---")
        for s in stats:
            print(s)
        print("--- symbols ---")
        for name in sorted(info):
            _ns, public, externs = info[name]
            kind = " INTERNAL" if name in INTERNAL_MODULES else ""
            print(f"{name}{kind}: {len(public)} public, {len(externs)} extern (private)")
        print()

    if violations:
        by_rule = {}
        for rule, rel, line, text in violations:
            by_rule.setdefault(rule, []).append((rel, line, text))
        for rule in sorted(by_rule):
            print(f"[{rule}] {len(by_rule[rule])} violation(s):")
            for rel, line, text in by_rule[rule]:
                print(f"  {rel}:{line}: {text}")
        print(f"check-boundary: {len(violations)} violation(s)")
        return 1
    print("check-boundary: clean (B1 internal imports, B2 cross-module privacy, "
          "B3 flat extern signatures)")
    return 0


if __name__ == "__main__":
    sys.exit(main())

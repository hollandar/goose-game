#!/usr/bin/env python3
"""M7-T1 doc-lint: the engine API's documentation contract (R-EXT-6,
R-NF-7, PLAN M7-T1's test criterion).

Every public function of every engine module carries a `///` doc
comment with at least one `/// Example:` block, and every example
compiles (`goose check` over extracted snippets — the harness wraps
each example in its own function, so examples must be self-contained:
they declare everything they reference).

Public = a non-`extern` top-level `fn` that is not marked private.
A function is private when either:
  * it sits under a `// === ... (private) ... ===` section header
    (physics.goose's raw shim layer — the precedent), up to the next
    `// ===` header; or
  * the line directly above its doc block (or the fn, when it has no
    doc block) is a `// private:` comment.
`extern fn` is the raw binding layer — private by convention (the
typed wrapper above it is the API). render_bindings.goose is
generated (its own drift gate) and skipped.

Overloads group by function name: a name is documented when ANY of
its declarations carries a doc block, and exemplified when ANY of
those blocks carries an Example.

Usage:
    python3 tools/doc_lint.py            # structure check (fast)
    python3 tools/doc_lint.py --compile  # + goose check per module
    python3 tools/doc_lint.py --list     # machine-readable gap list
Exit: 0 clean, 1 gaps (or compile failures with --compile).
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP = {"render_bindings.goose"}  # generated; its own drift gate

FN_RE = re.compile(r"^(extern\s+)?fn\s+(\w+)")
SECTION_RE = re.compile(r"^// ===(.*)$")
CODE_INDENT = "     "  # the canonical "///     " doc-code indent


def is_example_marker(rest):
    """A doc line opening an example block: ends with ":" and the text
    before it starts or ends with "Example" — covers "Example:",
    "Example (tests drive ...):", "Example — ...:" and the physics
    house variant that closes a prose line with "Example:"."""
    s = rest.strip()
    if not s.endswith(":"):
        return False
    head = s[:-1].strip()
    return head.startswith("Example") or head.endswith("Example")


def doc_parts(raw):
    """A /// line -> (rest, is_code). rest = everything past '///';
    is_code marks the canonical 5-space doc-code indent."""
    if not raw.startswith("///"):
        return None, False
    rest = raw[3:]
    return rest, rest.startswith(CODE_INDENT)


class Fn:
    def __init__(self, line, name, is_extern):
        self.line = line          # 1-based
        self.name = name
        self.is_extern = bool(is_extern)
        self.docs = []            # the /// lines directly above (raw)
        self.private = False

    @property
    def doc_text(self):
        return "\n".join(self.docs)

    def has_example(self):
        # An Example marker inside the doc block, followed by at
        # least one indented code line.
        in_ex = False
        for raw in self.docs:
            rest, is_code = doc_parts(raw)
            if rest is None:
                continue
            if is_example_marker(rest):
                in_ex = True
                continue
            if in_ex:
                if is_code and rest.strip():
                    return True
                if rest.strip() == "":
                    continue          # blank doc line inside the block
                in_ex = False          # prose ended it without code
        return False

    def examples(self):
        # Every Example block's code lines, dedented (strip "///" +
        # the canonical 5-space doc indent; nested indentation beyond
        # it is preserved).
        out, cur = [], None
        for raw in self.docs:
            rest, is_code = doc_parts(raw)
            if rest is None:
                continue
            if is_example_marker(rest):
                if cur:
                    out.append(cur)
                cur = []
                continue
            if cur is not None:
                if is_code:
                    cur.append(rest[len(CODE_INDENT):])
                elif rest.strip() == "":
                    cur.append("")
                else:
                    out.append(cur)
                    cur = None
        if cur:
            out.append(cur)
        return [e for e in out if any(l.strip() for l in e)]


def parse_module(path):
    lines = open(path, encoding="utf-8").read().splitlines()
    fns = []
    private_section = False
    for i, ln in enumerate(lines):
        sec = SECTION_RE.match(ln)
        if sec:
            private_section = "(private)" in sec.group(1)
        m = FN_RE.match(ln)
        if not m:
            continue
        fn = Fn(i + 1, m.group(2), m.group(1))
        # the /// block directly above (no blank lines between)
        j = i - 1
        while j >= 0 and lines[j].startswith("///"):
            fn.docs.insert(0, lines[j])
            j -= 1
        # a `// private:` marker in the `//`-comment run directly above
        # the doc block (or fn) — markers may span lines
        k = j
        while k >= 0 and lines[k].startswith("//") \
                and not lines[k].startswith("///"):
            if lines[k].strip().startswith("// private:"):
                fn.private = True
                break
            k -= 1
        fn.private = fn.private or private_section or bool(m.group(1))
        fns.append(fn)
    return fns


def module_names(fns):
    """name -> [fns] for the public (non-extern, non-private) fns."""
    groups = {}
    for fn in fns:
        if fn.is_extern or fn.private:
            continue
        groups.setdefault(fn.name, []).append(fn)
    return groups


def structure_gaps(mod):
    fns = parse_module(os.path.join(REPO, mod))
    groups = module_names(fns)
    no_doc, no_ex = [], []
    for name, fns_ in sorted(groups.items()):
        documented = [f for f in fns_ if f.docs]
        if not documented:
            no_doc.append((name, fns_[0].line))
        elif not any(f.has_example() for f in documented):
            no_ex.append((name, documented[0].line))
    return no_doc, no_ex, groups


def collect_examples(mod):
    """(name, line, code_lines) for every example of every public fn."""
    fns = parse_module(os.path.join(REPO, mod))
    groups = module_names(fns)
    out = []
    for name, fns_ in sorted(groups.items()):
        for fn in fns_:
            if not fn.docs:
                continue
            for ex in fn.examples():
                out.append((name, fn.line, ex))
    return out


def compile_check(mod, goose="goose"):
    """goose check over the module's examples; returns (ok, errors).

    The harness imports the package + every module (examples use the
    qualified `mod::fn` style and may reference any module's API) and
    wraps each example in its own function — self-contained by
    contract. Line offsets map compiler errors back to examples.
    """
    examples = collect_examples(mod)
    if not examples:
        return True, []
    base = mod[:-len(".goose")] if mod.endswith(".goose") else mod
    mods = sorted(f[:-len(".goose")] for f in os.listdir(REPO)
                  if f.endswith(".goose") and f not in SKIP)
    head = ['import engine from "%s";' % REPO]
    head += ["import engine.%s;" % m for m in mods if m != "engine"]
    # stdlib modules the examples may reference (mat::perspective,
    # vec3<f64>, quat<f64>, clamp, ...) — the engine modules import
    # these themselves, so they resolve in any file.
    head += ["import std;", "import math;", "import vec;", "import mat;",
             "import quat;", "import os;"]
    src = list(head)
    spans = []  # (first_line, last_line, name, src_line) — 1-based
    for idx, (name, line, code) in enumerate(examples):
        src.append("")
        src.append("// example of %s::%s (source line %d)" % (mod, name, line))
        src.append("fn ex_%s_%03d() {" % (base, idx))
        first = len(src) + 1
        src.extend(code)
        src.append("}")
        spans.append((first, len(src), name, line))
    with tempfile.NamedTemporaryFile(
            "w", suffix=".goose", delete=False,
            prefix="doclint_%s_" % base) as tf:
        tf.write("\n".join(src) + "\n")
        path = tf.name
    try:
        proc = subprocess.run([goose, "check", path],
                              capture_output=True, text=True,
                              cwd=REPO)
    finally:
        os.unlink(path)
    if proc.returncode == 0:
        return True, []
    # Map each error's harness line back to its example's source spot.
    errs = (proc.stdout + proc.stderr).splitlines()
    failing, seen = [], set()
    for err in errs:
        m = re.search(r"doclint_[\w.]+\.goose:(\d+)", err)
        if not m:
            continue
        hline = int(m.group(1))
        for first, last, name, line in spans:
            if first <= hline <= last and (name, line) not in seen:
                seen.add((name, line))
                failing.append((name, line, err.strip()))
                break
    if not failing:
        failing = [(None, None, e) for e in errs[:5]]
    return False, failing


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--compile", action="store_true",
                    help="also goose check every extracted example")
    ap.add_argument("--list", action="store_true",
                    help="machine-readable gap list (TAB-separated)")
    ap.add_argument("modules", nargs="*",
                    help="limit to these modules (basenames, .goose "
                    "optional; default: all)")
    args = ap.parse_args()

    mods = sorted(f for f in os.listdir(REPO)
                  if f.endswith(".goose") and f not in SKIP)
    if args.modules:
        want = {m if m.endswith(".goose") else m + ".goose"
                for m in args.modules}
        mods = [m for m in mods if m in want]
    total_doc = total_ex = total_gap = 0
    fail = False
    for mod in mods:
        no_doc, no_ex, groups = structure_gaps(mod)
        n_names = len(groups)
        n_ex = sum(1 for _, fns_ in groups.items()
                   if any(f.has_example() for f in fns_ if f.docs))
        total_doc += n_names
        total_ex += n_ex
        total_gap += len(no_doc) + len(no_ex)
        if args.list:
            for name, line in no_doc:
                print("%s\t%s\t%d\tNODOC" % (mod, name, line))
            for name, line in no_ex:
                print("%s\t%s\t%d\tNOEXAMPLE" % (mod, name, line))
        elif no_doc or no_ex:
            fail = True
            print("%s: %d/%d documented, %d/%d exemplified"
                  % (mod, n_names - len(no_doc), n_names,
                     n_ex, n_names))
            for name, line in no_doc:
                print("   NODOC     %s (line %d)" % (name, line))
            for name, line in no_ex:
                print("   NOEXAMPLE %s (line %d)" % (name, line))
        elif not args.list:
            print("%s: %d/%d documented + exemplified" % (mod, n_ex, n_names))

    if args.compile and not args.list:
        print("--- compile pass (goose check over extracted examples) ---")
        for mod in mods:
            ok, errs = compile_check(mod)
            if ok:
                print("%s: examples compile" % mod)
            else:
                fail = True
                print("%s: EXAMPLE COMPILE FAILURES" % mod)
                for name, line, err in errs[:10]:
                    where = "%s::%s" % (mod, name) if name else "?"
                    if line:
                        where += " (line %d)" % line
                    print("   %s: %s" % (where, err))

    if not args.list:
        print("TOTAL: %d/%d public fns documented + exemplified"
              % (total_ex, total_doc))
    sys.exit(1 if (fail or (args.list and total_gap)) else 0)


if __name__ == "__main__":
    main()

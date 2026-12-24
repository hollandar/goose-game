// demo.goose — the bare-`return`-in-a-block quirk (Goose v2026.6).
//
// THE PROBLEM
// -----------
// A block parameter — a compile-time function value, the same form the
// engine's frame loop uses (`engine::run() { dt => { ... } };`) — does
// NOT treat a bare `return` as "return from the block" or "skip this
// iteration". A bare `return`, or a `guard cond else { return; }`,
// inside a block returns from THE FUNCTION THE BLOCK IS WRITTEN IN —
// unwinding any calls in between. It does not return from the block.
//
//   * Block written in a helper  -> the helper returns early (the rest
//     of the helper is skipped); its caller carries on.
//   * Block written in main       -> main returns; the PROGRAM ENDS.
//     Exit code 0, no error, no stack trace, nothing — even under
//     `--debug`. It looks like a clean, successful run.
//
// WHY IT'S DANGEROUS
// ------------------
// Frame loops are blocks written in main: `engine::run() { dt => { ... } }`.
// An early `return` in such a block silently ends the whole game — the
// code after engine::run() (summary, teardown, shutdown) never runs and
// the process still reports success. Found during M7-T2: a benchmark
// frame block used `return` to bail out early, and the run's summary +
// teardown were skipped while the process exited 0.
//
// THIS DEMO
// ---------
//   goose run docs/known-issues/demo.goose
//
// Known-issues note (symptom, root cause, workaround, history):
//   docs/known-issues/bare-return-in-block.md
//
//   1. Normal-function `return` — works (the baseline / contrast).
//   2. The rule: a block's `return` exits the function it's written in.
//      (Block in a helper -> helper ends early, main continues.)
//   3. The fix: never `return` from a block; fall through / use a flag.
//   4. THE DANGER: a block written in main — `return` ends the program.
//      Section 4 runs LAST: watch the program stop mid-block and exit 0.
//      Lines marked "<-- never printed" are the ones you will NOT see.
//
// NOTES
// -----
// * `guard cond else { return; }` inside a block has the same effect.
// * Blocks that `return <value>` behave differently (they trip type-
//   inference errors rather than the silent unwind); this demo sticks to
//   the bare-return case, which is the one that bites.
// * examples/02_lit's frame block used to contain `if !rendered { return; }`
//   (same latent pattern); fixed by guarding the render instead of
//   early-returning — see the note's "Fixed in the tree" section.

// `each` stands in for engine::run(): a function that takes a block and
// calls it once per iteration. The block is a compile-time function
// value (generic param F).
fn each<F: fn(i64)>(n: i64) {
    var i: i64 = 0;
    while i < n {
        F(i);
        i += 1;
    }
    print("  [each] loop finished all", n, "iterations");
}

fn main() {
    print("");
    print("========================================================");
    print(" 1. Normal-function `return` — WORKS (the baseline)");
    print("========================================================");
    normal_demo();

    print("");
    print("========================================================");
    print(" 2. The rule: a block's `return` exits the function it is");
    print("    WRITTEN IN (here: a helper) — not the block/iteration");
    print("========================================================");
    rule_demo();
    // rule_demo's block returned early, ending rule_demo — but THIS line
    // is in main, and main is still running. That is the whole point:
    // the block's `return` ended only the function it was written in.
    print("  [main] note: rule_demo ended early, yet main is still running");

    print("");
    print("========================================================");
    print(" 3. The fix: NEVER `return` from a block — fall through");
    print("========================================================");
    workaround_demo();

    print("");
    print("========================================================");
    print(" 4. THE DANGER: a block written in MAIN");
    print("========================================================");
    print("  This is how engine::run() { dt => { ... } } is written.");
    print("  The block will print i=0, i=1, then at i=2 hit `return`.");
    print("  EXPECT the program to STOP right there (exit 0) — the");
    print("  line after the block will NOT print. That silent, mid-run");
    print("  stop is the bug. (Section 4 is last on purpose.)");
    print("  --------------------------------------------------------");
    // The block is written LITERALLY in main — the engine::run() shape.
    // Its `return` at i==2 exits main; the program ends here (exit 0).
    each(5) { i => {
        print("  [main-frame] i =", i);
        if i == 2 {
            return; // <-- exits main: the program ends here, exit 0.
        }
        print("  [main-frame] i =", i, "continued  <-- never printed for i=2");
    } };
    // Dead: the block's `return` exited main before we get here.
    print("  [main] after the block  <-- never printed");
    print("  [main] demo complete");
}

// Section 1: `return` in an ordinary function returns from THAT function
// and control continues normally. This is what `return` means — and what
// it does NOT mean inside a block.
fn normal_demo() {
    var i: i64 = 0;
    while i < 5 {
        if should_skip(i) {
            print("  [main] i =", i, "skipped (normal return from a helper)");
            i += 1;
            continue;
        }
        print("  [main] i =", i, "processed");
        i += 1;
    }
    print("  [main] normal-function demo completed normally");
}

fn should_skip(i: i64) -> bool {
    if i == 2 {
        return true; // ordinary return: returns from should_skip, fine.
    }
    return false;
}

// Section 2: the rule. The block is written in rule_demo (a helper). Its
// `return` at i==2 exits rule_demo — the post-each line inside rule_demo
// is skipped — but main continues past the rule_demo() call.
fn rule_demo() {
    each(5) { i => {
        print("  [rule-block] i =", i);
        if i == 2 {
            return; // exits rule_demo (the function this block is in).
        }
        print("  [rule-block] i =", i, "continued");
    } };
    // Skipped: the block's `return` already unwound rule_demo.
    print("  [rule_demo] post-each code  <-- skipped (return exited rule_demo)");
}

// Section 3: the fix. Express the "skip" WITHOUT `return` — let control
// fall through to the end of the block and the loop continues. This is
// the pattern tools/bench/bench.goose uses after hitting the bug.
fn workaround_demo() {
    each(5) { i => {
        if i == 2 {
            // No `return`. Just don't do the work; fall through.
            print("  [block] i =", i, "-> skip (fall through, no return)");
        } else {
            print("  [block] i =", i, "-> process");
        }
    } };
    print("  [main] workaround demo completed normally");
}

// M5-T6 unit: input contexts — the PLAN criteria plus R-INP-4:
//   A. the stack: seeded with the base `game` (reset / first query),
//      push/pop ordering (LIFO, duplicates allowed), the base is
//      never popped, typed errors (empty/overlong name, stack full);
//   B. mapping sets: the SAME physical key bound to two actions with
//      DISJOINT contexts is not a conflict — press E in `game` fires
//      `interact`, in `editor` fires `export`, exactly one per frame;
//   C. the always-active rule: an action with NO contexts fires in
//      every context (pause menus); overlapping context sets on one
//      raw input ARE the conflict case (ambiguity), context-free
//      actions monopolize their input;
//   D. atomicity (R-INP-7): a context switch between updates takes
//      effect with the NEXT snapshot — mid-frame the frame in flight
//      is undisturbed; an inactive action contributes nothing (no
//      edges, no held, no value) but the physical state survives the
//      switch (pop -> held reads true again);
//   E. the block helpers gate too (when_pressed fires the active
//      action only).
//
// Pure Goose, no window, no Vulkan. Deterministic stdout vs.
// expected.txt.
import engine from "../../..";
import engine.input;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn key_ev(key: i32, action: i32, mods: i32 = 0) -> engine::Event {
    return engine::Event.Key { key: key, action: action, mods: mods };
}
fn press(key: i32) { input::feed(key_ev(key, input::ACT_PRESS)); }
fn release(key: i32) { input::feed(key_ev(key, input::ACT_RELEASE)); }

// Byte-compare a fixed name against a literal.
fn same(s: u8[..32], lit: const u8[:]) -> bool {
    if s.len != lit.len { return false; }
    var k: i64 = 0;
    while k < lit.len {
        if s[k] != lit[k] { return false; }
        k += 1;
    }
    return true;
}

// A 33-byte name (over NAME_MAX) for the capacity/error checks.
fn long_name() -> u8[>..] {
    var nm: u8[>..] = [];
    var z: i64 = 0;
    while z < 33 { nm.push(120); z += 1; }
    return nm;
}

// --- suite A: the stack -----------------------------------------------------------

fn suite_a() {
    input::reset();

    // Seeded with the base `game`; depth 1.
    let t0, ok0 = input::context_top();
    check("A base seeded", ok0 && same(t0, "game") && input::context_depth() == 1);

    // Push/pop ordering (LIFO); duplicates allowed (a real stack).
    check("A push editor", input::context_push("editor") == 0);
    let t1, _ = input::context_top();
    check("A top editor", same(t1, "editor") && input::context_depth() == 2);
    check("A push vehicle", input::context_push("vehicle") == 0);
    check("A push dup", input::context_push("vehicle") == 0);
    let t2, _ = input::context_top();
    check("A top vehicle (dup)", same(t2, "vehicle") && input::context_depth() == 4);
    check("A pop", input::context_pop() == 0);
    let t3, _ = input::context_top();
    check("A pop order", same(t3, "vehicle") && input::context_depth() == 3);
    check("A pop again", input::context_pop() == 0);
    check("A pop again", input::context_pop() == 0);
    let t4, _ = input::context_top();
    check("A back at base", same(t4, "game") && input::context_depth() == 1);

    // The base is NEVER popped.
    check("A base not popped", input::context_pop() == input::ERR_BAD_ARG);
    let t5, ok5 = input::context_top();
    check("A base survives", ok5 && same(t5, "game"));

    // Typed errors: empty / overlong name; stack full.
    check("A empty name", input::context_push("") == input::ERR_BAD_ARG);
    check("A overlong name", input::context_push(long_name()) == input::ERR_BAD_ARG);
    var pushed: i64 = 0;
    var z: i64 = 0;
    while z < 7 { // base + 7 = CTX_STACK_MAX
        if input::context_push("deep") == 0 { pushed += 1; }
        z += 1;
    }
    check("A stack fills", pushed == 7 && input::context_depth() == 8);
    check("A stack full", input::context_push("one_too_many") == input::ERR_CAPACITY);
    while input::context_depth() > 1 { input::context_pop(); }

    // reset re-seeds the base.
    input::context_push("editor");
    input::reset();
    let t6, ok6 = input::context_top();
    check("A reset re-seeds", ok6 && same(t6, "game") && input::context_depth() == 1);
}

// --- suite B: mapping sets (same key, per-context meaning) -------------------------

fn suite_b() {
    input::reset();
    let interact = input::action_define("interact", false);
    let exp    = input::action_define("export", false);
    check("B ctx attach",
          input::action_add_context(interact, "game") == 0
          && input::action_add_context(exp, "editor") == 0);

    // DISJOINT contexts: one raw input, two actions — NOT a conflict.
    check("B shared key binds",
          input::bind(interact, input::SRC_KEY, input::KEY_E, 0) == 0
          && input::bind(exp, input::SRC_KEY, input::KEY_E, 0) == 0);

    // In `game`: E fires interact, export reads empty.
    press(input::KEY_E);
    input::update();
    let g1, ok1 = input::action_state("interact");
    let e1, ok2 = input::action_state("export");
    check("B game: interact fires", ok1 && g1.pressed && !e1.pressed && ok2);
    release(input::KEY_E);
    input::update();

    // In `editor`: E fires export, interact goes dark.
    check("B push editor", input::context_push("editor") == 0);
    press(input::KEY_E);
    input::update();
    let g2, _ = input::action_state("interact");
    let e2, _ = input::action_state("export");
    check("B editor: export fires", e2.pressed && !g2.pressed);
    release(input::KEY_E);
    input::update();

    // Back to `game`: the meanings swap back.
    check("B pop", input::context_pop() == 0);
    press(input::KEY_E);
    input::update();
    let g3, _ = input::action_state("interact");
    let e3, _ = input::action_state("export");
    check("B game again", g3.pressed && !e3.pressed);
    release(input::KEY_E);
    input::update();

    // An action in BOTH contexts stays active in both (the vehicle
    // case: jump works on foot AND in the vehicle).
    let horn = input::action_define("horn", false);
    check("B both contexts",
          input::action_add_context(horn, "game") == 0
          && input::action_add_context(horn, "editor") == 0);
    check("B horn binds (disjoint from nothing)",
          input::bind(horn, input::SRC_KEY, input::KEY_H, 0) == 0);
    press(input::KEY_H);
    input::update();
    let h1, _ = input::action_state("horn");
    check("B horn in game", h1.pressed);
    release(input::KEY_H);
    input::update();
    input::context_push("editor");
    press(input::KEY_H);
    input::update();
    let h2, _ = input::action_state("horn");
    check("B horn in editor", h2.pressed);
    release(input::KEY_H);
    input::update();
    input::context_pop();

    input::reset();
}

// --- suite C: always-active + the refined conflict rule ----------------------------

fn suite_c() {
    input::reset();
    let pause = input::action_define("pause", false); // NO contexts
    let save  = input::action_define("save", false);  // [editor]
    check("B ctx", input::action_add_context(save, "editor") == 0);

    // Context-free actions monopolize their raw input (ambiguity).
    check("C pause binds", input::bind(pause, input::SRC_KEY, input::KEY_P, 0) == 0);
    check("C overlap rejected",
          input::bind(save, input::SRC_KEY, input::KEY_P, 0) == input::ERR_CONFLICT);

    // ...and fire in EVERY context (the base and a pushed one).
    press(input::KEY_P);
    input::update();
    let p1, _ = input::action_state("pause");
    check("C pause fires in game", p1.pressed);
    release(input::KEY_P);
    input::update();
    input::context_push("editor");
    press(input::KEY_P);
    input::update();
    let p2, _ = input::action_state("pause");
    check("C pause fires in editor", p2.pressed);
    release(input::KEY_P);
    input::update();
    input::context_pop();

    // Overlapping context sets on one input: the conflict case.
    let a1 = input::action_define("a1", false);
    let a2 = input::action_define("a2", false);
    check("C ctx sets",
          input::action_add_context(a1, "game") == 0
          && input::action_add_context(a2, "game") == 0
          && input::action_add_context(a2, "editor") == 0);
    check("C a1 binds", input::bind(a1, input::SRC_KEY, input::KEY_J, 0) == 0);
    // a2 shares "game" with a1 -> ambiguous.
    check("C overlap rejected 2",
          input::bind(a2, input::SRC_KEY, input::KEY_J, 0) == input::ERR_CONFLICT);
    // Drop the shared context -> disjoint -> the bind lands.
    // (Contexts are attach-only in v1; the rebind flow is the escape:
    // unbind a1, bind a2 — which the editor panel drives.)
    check("C rebind flow", input::unbind(a1, input::SRC_KEY, input::KEY_J, 0) == 0
                       && input::bind(a2, input::SRC_KEY, input::KEY_J, 0) == 0);

    input::reset();
}

// --- suite D: atomicity (mid-frame switches) ---------------------------------------

fn suite_d() {
    input::reset();
    let interact = input::action_define("interact", false);
    let fwd      = input::action_define("fwd", false);
    check("D ctx",
          input::action_add_context(interact, "game") == 0
          && input::action_add_context(fwd, "game") == 0);
    check("D binds",
          input::bind(interact, input::SRC_KEY, input::KEY_E, 0) == 0
          && input::bind(fwd, input::SRC_KEY, input::KEY_W, 0) == 0);

    // The snapshot is the frame's: a switch AFTER update does not
    // disturb it (R-INP-7) — the next update picks the new context up.
    press(input::KEY_E);
    input::update();
    let s1, _ = input::action_state("interact");
    check("D fires in game", s1.pressed);
    input::context_push("editor"); // mid-frame: the frame in flight
    let s2, _ = input::action_state("interact");
    check("D frame undisturbed", s2.pressed); // same snapshot, same read
    input::update(); // the switch takes effect HERE
    let s3, _ = input::action_state("interact");
    check("D next frame gated", !s3.pressed && !s3.held && !s3.released);
    input::context_pop(); // back to the base for the held trace

    // An inactive action contributes NOTHING — but the physical state
    // survives: hold W in `game` (held reads true, persists across
    // updates), push editor (the binding goes inactive -> held reads
    // false although the key is still physically down), pop (held is
    // physical and the binding is active again).
    press(input::KEY_W); // still physically down from here on
    input::update();
    let w1, _ = input::action_state("fwd");
    check("D held in game", w1.held);
    input::update();
    let w2, _ = input::action_state("fwd");
    check("D held persists (no events)", w2.held);
    input::context_push("editor");
    input::update();
    let w4, _ = input::action_state("fwd");
    check("D inactive: no held", !w4.held);
    input::context_pop();
    input::update();
    let w3, _ = input::action_state("fwd");
    check("D held after switch back", w3.held);
    release(input::KEY_W);
    input::update();

    input::reset();
}

// --- suite E: the block helpers gate -----------------------------------------------

fn suite_e() {
    input::reset();
    let interact = input::action_define("interact", false);
    let exp    = input::action_define("export", false);
    check("E ctx",
          input::action_add_context(interact, "game") == 0
          && input::action_add_context(exp, "editor") == 0);
    check("E binds",
          input::bind(interact, input::SRC_KEY, input::KEY_E, 0) == 0
          && input::bind(exp, input::SRC_KEY, input::KEY_E, 0) == 0);

    var n_i: i64 = 0;
    var n_e: i64 = 0;
    // In `game`: only interact's block runs.
    press(input::KEY_E);
    input::update();
    input::when_pressed("interact") { n_i += 1; };
    input::when_pressed("export") { n_e += 1; };
    check("E game: interact block", n_i == 1 && n_e == 0);
    release(input::KEY_E);
    input::update();

    // In `editor`: only export's block runs.
    input::context_push("editor");
    press(input::KEY_E);
    input::update();
    input::when_pressed("interact") { n_i += 1; };
    input::when_pressed("export") { n_e += 1; };
    check("E editor: export block", n_i == 1 && n_e == 1);
    release(input::KEY_E);
    input::update();
    input::context_pop();

    input::reset();
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    print("context ok");
}

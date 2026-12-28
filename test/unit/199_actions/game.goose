// M5-T4 unit: the action system core — the PLAN criteria plus R-INP-1/2/7:
//   A. definitions + bindings: name/axis defines (dup/empty/overlong ->
//      0), the ACTION_MAX cap, name round-trip, contexts stored
//      (dedup, per-action cap, typed errors), bind validation
//      (typed codes), idempotent re-binds, unbind;
//   B. state traces (synthetic input sequences -> EXACT states): tap,
//      hold across frames, double-tap-in-one-frame, repeat-is-not-a-
//      press, stray release, out-of-range codes ignored; the axis
//      ramp (cursor deltas computed from the shim's absolute
//      positions, scroll accumulation, the axis flag gates continuous
//      sources, digital value = 1 while held); modifier-gated edges
//      vs physical held; multi-binding OR;
//   C. snapshot consistency (R-INP-7): two systems reading the same
//      frame agree; queries never mutate; a second update consumes
//      the edges (held persists — it is physical);
//   D. the when_pressed/when_held block helpers: fire exactly on the
//      edge, unknown name is a no-op (no crash), blocks nest (they
//      read/write the enclosing function's locals);
//   E. the runtime path: pump through a zero-handle window is safe;
//   F. reset wipes everything (fresh tables, no stale latches).
//
// Pure Goose, no window, no Vulkan — environment-independent like
// 110_scene / 198_serialization. Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.input;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Synthetic events (the feed surface is the test's whole input).
fn key_ev(key: i32, action: i32, mods: i32 = 0) -> engine::Event {
    return engine::Event.Key { key: key, action: action, mods: mods };
}
fn mouse_ev(button: i32, action: i32, mods: i32 = 0) -> engine::Event {
    return engine::Event.MouseButton { button: button, action: action, mods: mods };
}
fn cursor_ev(x: f32, y: f32) -> engine::Event {
    return engine::Event.Cursor { x: x, y: y };
}
fn scroll_ev(x: f32, y: f32) -> engine::Event {
    return engine::Event.Scroll { x: x, y: y };
}

// Byte-compare an inline name against a literal (the test's own
// name_eq — input's is private).
fn same(s: u8[..32], lit: const u8[:]) -> bool {
    if s.len != lit.len { return false; }
    var k: i64 = 0;
    while k < lit.len {
        if s[k] != lit[k] { return false; }
        k += 1;
    }
    return true;
}

// A unique name for the capacity loop ("c0".."c129").
fn cap_name(i: i64) -> u8[>..] {
    var nm: u8[>..] = [];
    nm.push(99); // 'c'
    let d1 = i / 10;
    let d2 = i - d1 * 10;
    if d1 >= 10 {
        nm.push((48 + d1 / 10) as u8);
        nm.push((48 + d1 % 10) as u8);
    } else {
        if d1 > 0 || i >= 10 { nm.push((48 + d1) as u8); }
    }
    nm.push((48 + d2) as u8);
    return nm;
}

fn press(key: i32) { input::feed(key_ev(key, input::ACT_PRESS)); }
fn release(key: i32) { input::feed(key_ev(key, input::ACT_RELEASE)); }

// --- suite A: definitions + bindings --------------------------------------------

fn suite_a() {
    input::reset();

    // Defines: handles are 1-based; dup/empty/overlong -> 0.
    let fire = input::action_define("fire", false);
    let look = input::action_define("look", true);
    let fwd  = input::action_define("fwd", false);
    check("A defines ok", fire == 1 && look == 2 && fwd == 3);
    check("A dup name -> 0", input::action_define("fire", false) == 0);
    check("A empty name -> 0", input::action_define("", false) == 0);
    var long_nm: u8[>..] = [];
    var z: i64 = 0;
    while z < 33 { long_nm.push(120); z += 1; } // 33 > NAME_MAX
    check("A overlong name -> 0", input::action_define(long_nm, false) == 0);
    check("A count", input::action_count() == 3);
    check("A by_name", input::action_by_name("look") == look
          && input::action_by_name("nope") == 0);
    let n1, ok1 = input::action_name(fire);
    let n2, ok2 = input::action_name(999);
    check("A name round-trip", ok1 && same(n1, "fire") && !ok2);

    // Contexts: stored (gating is M5-T6), dedup, per-action cap.
    check("A ctx add", input::action_add_context(fire, "game") == 0);
    check("A ctx dup idempotent", input::action_add_context(fire, "game") == 0);
    check("A ctx second", input::action_add_context(fire, "editor") == 0);
    check("A ctx count", input::context_count(fire) == 2);
    let c0, k0 = input::context_at(fire, 0);
    let c1, k1 = input::context_at(fire, 1);
    let _, k2 = input::context_at(fire, 2);
    check("A ctx list", k0 && same(c0, "game") && k1 && same(c1, "editor") && !k2);
    var extra = 0;
    var e: i64 = 0;
    while e < 6 { // fire has 2; six more fill CTXS_PER_ACTION = 8
        var nm: u8[>..] = [];
        nm.push(120); // 'x'
        nm.push((48 + e) as u8);
        if input::action_add_context(fire, nm) == 0 { extra += 1; }
        e += 1;
    }
    check("A ctx per-action cap", extra == 6
          && input::context_count(fire) == 8
          && input::action_add_context(fire, "one_too_many") == input::ERR_CAPACITY);
    check("A ctx bad action", input::action_add_context(0, "game") == input::ERR_BAD_ARG
          && input::action_add_context(fire, "") == input::ERR_BAD_ARG);

    // Bind validation: typed codes for every malformed shape.
    check("A bind ok", input::bind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0) == 0);
    check("A bind bad action", input::bind(0, input::SRC_KEY, input::KEY_W, 0)
          == input::ERR_BAD_ARG);
    check("A bind bad src", input::bind(fire, 99, 0, 0) == input::ERR_BAD_ARG);
    check("A bind key oob", input::bind(fire, input::SRC_KEY, 9999, 0)
          == input::ERR_BAD_ARG);
    check("A bind cursor comp oob", input::bind(fire, input::SRC_CURSOR, 2, 0)
          == input::ERR_BAD_ARG);
    check("A bind idempotent", input::bind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0)
          == 0);
    check("A unbind", input::unbind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0) == 0);
    check("A unbind idempotent", input::unbind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0)
          == 0);
    check("A unbind bad src", input::unbind(fire, 99, 0, 0) == input::ERR_BAD_ARG);
    // The binding is really gone: the press latches nothing.
    input::feed(mouse_ev(input::MOUSE_LEFT, input::ACT_PRESS));
    input::update();
    let st, ok = input::action_state("fire");
    check("A unbind removes the mapping", ok && !st.held && !st.pressed);
    input::feed(mouse_ev(input::MOUSE_LEFT, input::ACT_RELEASE));
    input::update();

    // The table caps at ACTION_MAX (fresh table).
    input::reset();
    var made = 0;
    var i = 0;
    while i < 130 {
        if input::action_define(cap_name(i), false) != 0 { made += 1; }
        i += 1;
    }
    check("A table caps at ACTION_MAX", made == 128);
    input::reset();
}

// --- suite B: state traces (the core) --------------------------------------------

fn suite_b() {
    input::reset();
    let fire = input::action_define("fire", false);
    let fwd  = input::action_define("fwd", false);
    let look = input::action_define("look", true);
    check("B bind", input::bind(fire, input::SRC_KEY, input::KEY_SPACE, 0) == 0
          && input::bind(fwd, input::SRC_KEY, input::KEY_W, 0) == 0
          && input::bind(fwd, input::SRC_KEY, input::KEY_UP, 0) == 0);

    // TAP: press + release in one frame -> pressed && released && !held,
    // value 0; the next frame is clean (edges are frame-scoped).
    press(input::KEY_SPACE);
    release(input::KEY_SPACE);
    input::update();
    let st, ok = input::action_state("fire");
    check("B tap: pressed+released+!held", ok && st.pressed && st.released
          && !st.held && st.value == 0.0);
    input::update();
    let st2, _ = input::action_state("fire");
    check("B tap: edges consumed next frame", !st2.pressed && !st2.released
          && !st2.held && st2.value == 0.0);

    // HOLD: press -> pressed+held (value 1); a no-event frame keeps
    // held (physical) but clears pressed; release -> released+!held.
    press(input::KEY_SPACE);
    input::update();
    let h1, _ = input::action_state("fire");
    check("B hold: pressed+held+value 1", h1.pressed && h1.held && h1.value == 1.0);
    input::update(); // no events between frames
    let h2, _ = input::action_state("fire");
    check("B hold: persists without events", !h2.pressed && h2.held
          && h2.value == 1.0);
    release(input::KEY_SPACE);
    input::update();
    let h3, _ = input::action_state("fire");
    check("B hold: release frame", h3.released && !h3.held && !h3.pressed
          && h3.value == 0.0);

    // DOUBLE-TAP IN ONE FRAME: two press+release pairs -> the same
    // booleans as one tap (edges are flags, not counts).
    press(input::KEY_SPACE); release(input::KEY_SPACE);
    press(input::KEY_SPACE); release(input::KEY_SPACE);
    input::update();
    let d1, _ = input::action_state("fire");
    check("B double-tap: one frame, tap-shaped", d1.pressed && d1.released
          && !d1.held);

    // Tap-then-hold: press, release, press -> pressed && held (the
    // final physical state wins; the intermediate release fired too).
    press(input::KEY_SPACE); release(input::KEY_SPACE); press(input::KEY_SPACE);
    input::update();
    let t1, _ = input::action_state("fire");
    check("B tap+hold: pressed+released+held", t1.pressed && t1.released
          && t1.held);
    release(input::KEY_SPACE);
    input::update();

    // REPEAT is not a press: the edge latches once.
    press(input::KEY_SPACE);
    input::update();
    input::feed(key_ev(input::KEY_SPACE, input::ACT_REPEAT));
    input::update();
    let r1, _ = input::action_state("fire");
    check("B repeat: no new edge, still held", !r1.pressed && r1.held);
    release(input::KEY_SPACE);
    input::update();

    // STRAY RELEASE (no press first): typed state, no crash.
    release(input::KEY_SPACE);
    input::update();
    let s1, _ = input::action_state("fire");
    check("B stray release: released, !held", s1.released && !s1.held);
    input::update();

    // OUT-OF-RANGE codes are ignored (raw input can carry anything).
    input::feed(key_ev(9999, input::ACT_PRESS));
    input::feed(key_ev(-1, input::ACT_PRESS));
    input::feed(mouse_ev(99, input::ACT_PRESS));
    input::update();
    let o1, ok_o = input::action_state("fire");
    check("B oob codes ignored", ok_o && !o1.held && !o1.pressed);

    // MULTI-BINDING OR: fwd on W and UP — either source holds it,
    // either edge presses it.
    press(input::KEY_UP);
    input::update();
    let f1, _ = input::action_state("fwd");
    check("B or-binding: UP presses+holds", f1.pressed && f1.held);
    press(input::KEY_W);
    input::update();
    let f2, _ = input::action_state("fwd");
    check("B or-binding: W edge fires", f2.pressed && f2.held);
    release(input::KEY_UP);
    input::update();
    let f3, _ = input::action_state("fwd");
    check("B or-binding: held while W down", f3.released && f3.held);
    release(input::KEY_W);
    input::update();

    // MOUSE: the same trace through the button namespace.
    check("B mouse bind", input::bind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0) == 0);
    input::feed(mouse_ev(input::MOUSE_LEFT, input::ACT_PRESS));
    input::update();
    let m1, _ = input::action_state("fire");
    check("B mouse press", m1.pressed && m1.held && m1.value == 1.0);
    input::feed(mouse_ev(input::MOUSE_LEFT, input::ACT_RELEASE));
    input::update();
    let m2, _ = input::action_state("fire");
    check("B mouse release", m2.released && !m2.held);

    // AXIS RAMP: the shim reports absolute positions; the delta is
    // the module's job. The first event ever only baselines.
    check("B look bind", input::bind(look, input::SRC_CURSOR, input::COMP_X, 0) == 0
          && input::bind(look, input::SRC_CURSOR, input::COMP_Y, 0) == 0);
    input::feed(cursor_ev(0.0, 0.0)); // baseline only
    input::update();
    let a0, _ = input::action_state("look");
    check("B axis: first event baselines", a0.value == 0.0);
    input::feed(cursor_ev(10.0, 5.0)); // dx=10, dy=5
    input::update();
    let a1, _ = input::action_state("look");
    check("B axis ramp: dx+dy accumulate", a1.value == 15.0);
    input::feed(cursor_ev(25.0, 7.0)); // dx=15, dy=2
    input::update();
    let a2, _ = input::action_state("look");
    check("B axis ramp: second frame", a2.value == 17.0);

    // The axis flag gates continuous sources: a non-axis action bound
    // to a continuous source keeps its value at the digital
    // contribution only. (Scroll, not the cursor: R-INP-3's conflict
    // detection gives one raw input to ONE action — look holds the
    // cursor bindings here.)
    let click = input::action_define("click2", false);
    check("B gate bind", input::bind(click, input::SRC_SCROLL, input::COMP_X, 0) == 0);
    input::feed(scroll_ev(500.0, 0.0)); // a big scroll amount
    input::update();
    let g1, _ = input::action_state("click2");
    check("B axis gate: non-axis ignores scroll", g1.value == 0.0);

    // Axis + digital on one action: value = 1 (held) + accumulation.
    // (G, not W: fwd holds W — one raw input, one action.)
    check("B mix bind", input::bind(look, input::SRC_KEY, input::KEY_G, 0) == 0);
    press(input::KEY_G);
    input::feed(cursor_ev(35.0, 7.0)); // dx = 10, dy = 0 (last: 25, 7)
    input::update();
    let x1, _ = input::action_state("look");
    check("B axis+digital: 1 + dx", x1.held && x1.value == 11.0);
    release(input::KEY_G);
    input::feed(cursor_ev(45.0, 7.0)); // dx = 10, dy = 0
    input::update();
    let x2, _ = input::action_state("look");
    check("B axis+digital: dx only", !x2.held && x2.value == 10.0);

    // SCROLL: notches accumulate per frame (axis-gated).
    let zoom = input::action_define("zoom", true);
    check("B scroll bind", input::bind(zoom, input::SRC_SCROLL, input::COMP_Y, 0) == 0);
    input::feed(scroll_ev(0.0, 1.0));
    input::feed(scroll_ev(0.0, 2.0));
    input::update();
    let sc1, _ = input::action_state("zoom");
    check("B scroll ramp", sc1.value == 3.0);
    input::update();
    let sc2, _ = input::action_state("zoom");
    check("B scroll consumed", sc2.value == 0.0);

    // cursor_reset: re-baseline across a capture switch — the next
    // event reports delta 0 instead of the jump (the position tracker
    // carries over sections, so this proves the re-baseline, not a
    // first-event baseline). look's cursor bindings are done here;
    // unbind frees the raw inputs (the rebind flow R-INP-3 pins).
    check("B free cursor for rx",
          input::unbind(look, input::SRC_CURSOR, input::COMP_X, 0) == 0
          && input::unbind(look, input::SRC_CURSOR, input::COMP_Y, 0) == 0);
    let rx = input::action_define("rx", true);
    check("B rx bind", input::bind(rx, input::SRC_CURSOR, input::COMP_X, 0) == 0);
    input::feed(cursor_ev(55.0, 0.0)); // dx from the last tracked position
    input::update();
    let cr0, _ = input::action_state("rx");
    check("B cursor tracks across frames", cr0.value == 10.0);
    input::cursor_reset();
    input::feed(cursor_ev(5000.0, 0.0)); // would be dx=4470 — re-baselines
    input::update();
    let cr1, _ = input::action_state("rx");
    check("B cursor_reset re-baselines", cr1.value == 0.0);

    // MODIFIERS gate the EDGES (matched against the source's last
    // press mods) but NOT held (physical).
    let sprint = input::action_define("sprint", false);
    check("B mods bind", input::bind(sprint, input::SRC_KEY, input::KEY_LEFT_SHIFT,
                                     input::MOD_SHIFT) == 0);
    input::feed(key_ev(input::KEY_LEFT_SHIFT, input::ACT_PRESS, input::MOD_SHIFT));
    input::update();
    let md1, _ = input::action_state("sprint");
    check("B mods: shift press fires", md1.pressed && md1.held);
    input::update();
    let md2, _ = input::action_state("sprint");
    check("B mods: held persists", md2.held && !md2.pressed);
    input::feed(key_ev(input::KEY_LEFT_SHIFT, input::ACT_RELEASE, input::MOD_SHIFT));
    input::update();
    let md3, _ = input::action_state("sprint");
    check("B mods: release fires", md3.released && !md3.held);

    // A binding requiring CONTROL: a plain press latches NO edge (the
    // mask is required) but the physical held still reads true.
    let combo = input::action_define("combo", false);
    check("B combo bind", input::bind(combo, input::SRC_KEY, input::KEY_W,
                                      input::MOD_CONTROL) == 0);
    press(input::KEY_W); // mods = 0 — no CONTROL
    input::update();
    let cb1, _ = input::action_state("combo");
    check("B mods: missing modifier -> no edge", !cb1.pressed && !cb1.released);
    check("B mods: held is physical", cb1.held);
    release(input::KEY_W);
    input::update();
    input::feed(key_ev(input::KEY_W, input::ACT_PRESS, input::MOD_CONTROL));
    input::update();
    let cb2, _ = input::action_state("combo");
    check("B mods: ctrl+W fires", cb2.pressed && cb2.held);
    input::feed(key_ev(input::KEY_W, input::ACT_RELEASE, input::MOD_CONTROL));
    input::update();

    input::reset();
}

// --- suite C: snapshot consistency (R-INP-7) --------------------------------------

fn suite_c() {
    input::reset();
    let fire = input::action_define("fire", false);
    check("C bind", input::bind(fire, input::SRC_KEY, input::KEY_SPACE, 0) == 0);

    press(input::KEY_SPACE);
    input::update(); // THE one snapshot of this frame

    // Two systems read the same frame: identical answers, and reading
    // never mutates.
    let s1, ok1 = input::action_state("fire");
    let s2, ok2 = input::action_state("fire");
    let s3, ok3 = input::action_state("fire");
    check("C same-frame reads agree", ok1 && ok2 && ok3
          && s1.pressed == s2.pressed && s2.pressed == s3.pressed
          && s1.held == s3.held && s1.released == s2.released
          && s1.value == s3.value);

    // Two when_pressed blocks (two "systems") fire together.
    var hits_a = 0;
    var hits_b = 0;
    input::when_pressed("fire") { hits_a += 1; };
    input::when_pressed("fire") { hits_b += 1; };
    check("C two systems, one snapshot", hits_a == 1 && hits_b == 1);

    // A second update with no new events: the edges are consumed
    // (pressed/released clear), held persists (it is physical), the
    // digital value persists.
    input::update();
    let d1, _ = input::action_state("fire");
    check("C double update: edges gone, held stays", !d1.pressed
          && !d1.released && d1.held && d1.value == 1.0);
    release(input::KEY_SPACE);
    input::update();

    // The whole table is one snapshot: with a second action live, every
    // defined action's state reads identically on repeat reads in the
    // same frame (R-INP-7 across the full table), and the reads are
    // per-action (fire released, fwd held — not aliased).
    let fwd = input::action_define("fwd", false);
    check("C fwd bind", input::bind(fwd, input::SRC_KEY, input::KEY_W, 0) == 0);
    press(input::KEY_W);
    input::update();
    let f1, okf1 = input::action_state("fire");
    let f2, okf2 = input::action_state("fire");
    let w1, okw1 = input::action_state("fwd");
    let w2, okw2 = input::action_state("fwd");
    check("C table reads agree", okf1 && okf2 && okw1 && okw2
          && f1.pressed == f2.pressed && f1.held == f2.held
          && f1.released == f2.released && f1.value == f2.value
          && w1.pressed == w2.pressed && w1.held == w2.held
          && w1.released == w2.released && w1.value == w2.value);
    check("C table states distinct", f1.held != w1.held);
    release(input::KEY_W);
    input::reset();
}

// --- suite D: the block helpers ----------------------------------------------------

fn suite_d() {
    input::reset();
    let fire = input::action_define("fire", false);
    let fwd  = input::action_define("fwd", false);
    check("D bind", input::bind(fire, input::SRC_KEY, input::KEY_SPACE, 0) == 0
          && input::bind(fwd, input::SRC_KEY, input::KEY_W, 0) == 0);

    // The block fires exactly on the edge frame — and blocks nest:
    // they read/write the enclosing function's locals.
    var fired = 0;
    var held_frames = 0;
    press(input::KEY_SPACE);
    press(input::KEY_W);
    input::update();
    input::when_pressed("fire") { fired += 1; };
    input::when_held("fwd") { held_frames += 1; };
    check("D when_pressed fires on the edge", fired == 1);
    check("D when_held fires while held", held_frames == 1);
    // Next frame: no new events — update consumes the edge (pressed
    // clears), the hold persists (it is physical).
    input::update();
    input::when_pressed("fire") { fired += 1; };
    input::when_held("fwd") { held_frames += 1; };
    check("D edge does not repeat", fired == 1 && held_frames == 2);
    release(input::KEY_SPACE);
    release(input::KEY_W);
    input::update();
    input::when_pressed("fire") { fired += 1; };
    input::when_held("fwd") { held_frames += 1; };
    check("D release frame: no press, no hold", fired == 1 && held_frames == 2);

    // An unknown name: the block never runs, no crash.
    input::when_pressed("ghost") { fired += 100; };
    input::when_held("ghost") { held_frames += 100; };
    check("D unknown name is a no-op", fired == 1 && held_frames == 2);
    input::reset();
}

// --- suite E: the runtime path ------------------------------------------------------

fn suite_e() {
    input::reset();
    // A zero-handle window: engine::pump tolerates it (no display in
    // CI) — pump must fold nothing and stay safe.
    var w = engine::Window { handle: 0, width: 0, height: 0, closed: false,
                             events: [] };
    let fire = input::action_define("fire", false);
    check("E bind", input::bind(fire, input::SRC_KEY, input::KEY_SPACE, 0) == 0);
    input::pump(w);
    input::update();
    let st, ok = input::action_state("fire");
    check("E pump with no window is a no-op", ok && !st.held && !st.pressed);
    // The feed path underneath still works after a pump.
    press(input::KEY_SPACE);
    input::update();
    let st2, _ = input::action_state("fire");
    check("E feed after pump", st2.pressed && st2.held);
    release(input::KEY_SPACE);
    input::update();
    input::reset();
}

// --- suite F: reset ------------------------------------------------------------------

fn suite_f() {
    let fire = input::action_define("fire", false);
    check("F bind", input::bind(fire, input::SRC_KEY, input::KEY_SPACE, 0) == 0);
    press(input::KEY_SPACE);
    input::update();
    let held_before, _ = input::action_state("fire");
    check("F pre-reset held", held_before.held);

    input::reset();
    check("F tables wiped", input::action_count() == 0
          && input::action_by_name("fire") == 0);
    let st, ok = input::action_state("fire");
    check("F state query after wipe", !ok && !st.held);
    // No stale latches: the physical down state died with the tables.
    input::update();
    let st2, ok2 = input::action_state("fire");
    check("F no stale state", !ok2 && !st2.held);
    // A fresh definition works (the tables re-size on demand).
    let fire2 = input::action_define("fire", false);
    check("F redefine", fire2 == 1
          && input::bind(fire2, input::SRC_KEY, input::KEY_SPACE, 0) == 0);
    input::feed(key_ev(input::KEY_SPACE, input::ACT_PRESS));
    input::update();
    let st3, _ = input::action_state("fire");
    check("F fresh after reset", st3.pressed && st3.held);
    input::reset();
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    suite_f();
    print("actions ok");
}

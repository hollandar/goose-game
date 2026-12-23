// 213_keybinds — M6-T13 (R-EDIT-12): the keybinding panel's API side.
//
// Coverage (PLAN M6-T13's test criteria — "rebind via panel API →
// persisted file updated; conflict case flagged"):
//   A. the enumeration: input::binding_count/binding_at (the panel's
//      read surface) — counts, table order, bad handles/indexes safe.
//   B. kb_rebind: the unbind-then-bind flow — a successful rebind
//      moves the action (the old input frees for another action); a
//      conflicting rebind returns ERR_CONFLICT, RESTORES the old
//      binding (the action never ends up unbound) and flags the
//      action (s.kb_conflict — the row's red tint); a successful
//      rebind clears the flag.
//   C. persistence: kb_save_to writes the active set to the file (the
//      rebind shows up in the JSON — the criterion's "persisted file
//      updated"); kb_save with an empty profile reports
//      KB_ST_NO_PROFILE (no write); the status lines land in
//      s.kb_status_buf.
//   D. the capture flow: kb_arm + a fed press + kb_poll_capture apply
//      the rebind (the press is swallowed — its action does not
//      fire); a conflicting capture restores + flags; kb_cancel_capture
//      disarms (a later press is not collected).
//   E. the context list + filter: kb_context_count/at (distinct,
//      first-appearance order) and kb_action_shows (All shows all; a
//      context view shows its members + the always-active actions).
//
// Pure Goose + file I/O under build/ (the 200 convention) — no
// window, no Vulkan. Deterministic stdout vs. expected.txt (check()
// is silent on success; only the final OK line prints).
import engine from "../../..";
import engine.editor;
import std;
import os; // read_file/delete_file (the bindings fixture)

const BIND_PATH: const u8[:] = "build/bindings-test-213.json";

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Synthetic events (the 200 convention).
fn key_ev(key: i32, action: i32, mods: i32 = 0) -> engine::Event {
    return engine::Event.Key { key: key, action: action, mods: mods };
}

// Case-sensitive substring (the 85 pattern).
fn has(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len == 0 { return true; }
    if needle.len > hay.len { return false; }
    var i: i64 = 0;
    while i + needle.len <= hay.len {
        var j: i64 = 0;
        var ok = true;
        while j < needle.len {
            if hay[i + j] != needle[j] { ok = false; break; }
            j = j + 1;
        }
        if ok { return true; }
        i = i + 1;
    }
    return false;
}

// NUL-terminated string equality (the fixed buffers' comparison).
fn z_eq(a: u8[:], b: const u8[:]) -> bool {
    var n: i64 = 0;
    while n < a.len && a[n] != 0 { n = n + 1; }
    if n != b.len { return false; }
    var k: i64 = 0;
    while k < n {
        if a[k] != b[k] { return false; }
        k = k + 1;
    }
    return true;
}

// The fixture: two actions in `game` + one always-active, each with
// a default binding (the panel's rows' source).
fn fixture() {
    input::reset();
    let fwd = input::action_define("move_forward", false);
    let fire = input::action_define("fire", false);
    let pause = input::action_define("pause", false);
    if fwd == 0 || fire == 0 || pause == 0 { exit(1); }
    if input::bind_default(fwd, input::SRC_KEY, input::KEY_W, 0) != 0
            || input::bind_default(fire, input::SRC_KEY, input::KEY_F, 0)
                != 0
            || input::bind_default(pause, input::SRC_KEY, input::KEY_P, 0)
                != 0 {
        exit(1);
    }
    if input::action_add_context(fwd, "game") != 0
            || input::action_add_context(fire, "game") != 0 {
        exit(1);
    }
    // pause stays context-free (the always-active action).
}

// --- A: the enumeration ---------------------------------------------------------

fn part_a() {
    fixture();
    let fwd = input::action_by_name("move_forward");
    check("A count fwd", input::binding_count(fwd) == 1);
    check("A count bad handle", input::binding_count(0) == 0);
    check("A count unknown", input::binding_count(99) == 0);
    let b, ok = input::binding_at(fwd, 0);
    check("A at ok", ok);
    check("A at fields", b.src == input::SRC_KEY && b.code == input::KEY_W
          && b.mods == 0 && b.action == fwd);
    let _, oor = input::binding_at(fwd, 1);
    check("A oor index", !oor);
    let _, neg = input::binding_at(fwd, -1);
    check("A neg index", !neg);
    let _, badh = input::binding_at(0, 0);
    check("A bad handle at", !badh);
}

// --- B: kb_rebind ----------------------------------------------------------------

fn part_b() {
    fixture();
    var s = editor::shell_new();
    let fwd = input::action_by_name("move_forward");
    let fire = input::action_by_name("fire");

    // A successful rebind: the action moves to the new input, the old
    // one frees (another action takes it — the conflict surface).
    var rc = editor::kb_rebind(s, fwd, input::SRC_KEY, input::KEY_W, 0,
                               input::SRC_KEY, input::KEY_J, 0);
    check("B rebind ok", rc == 0);
    check("B new bound", input::binding_count(fwd) == 1);
    let b, ok = input::binding_at(fwd, 0);
    check("B new fields", ok && b.code == input::KEY_J);
    check("B old freed", input::bind(fire, input::SRC_KEY, input::KEY_W, 0)
          == 0);
    check("B flag clear", s.kb_conflict == 0);

    // The conflict case: fire already holds KEY_F... rebind fwd's J
    // onto F (fire's input) — ERR_CONFLICT, the old (J) RESTORED,
    // the flag set (the row's red tint).
    rc = editor::kb_rebind(s, fwd, input::SRC_KEY, input::KEY_J, 0,
                           input::SRC_KEY, input::KEY_F, 0);
    check("B conflict rc", rc == input::ERR_CONFLICT);
    check("B conflict flagged", s.kb_conflict == fwd);
    let b2, ok2 = input::binding_at(fwd, 0);
    check("B old restored", ok2 && b2.code == input::KEY_J
          && input::binding_count(fwd) == 1);
    // F is still fire's (the rejected bind left no trace).
    let bf, okf = input::binding_at(fire, 0);
    check("B holder intact", okf && bf.code == input::KEY_F);

    // A successful rebind clears the flag.
    rc = editor::kb_rebind(s, fwd, input::SRC_KEY, input::KEY_J, 0,
                           input::SRC_KEY, input::KEY_K, 0);
    check("B rebind clears", rc == 0 && s.kb_conflict == 0);

    // The modifier is part of the identity: W vs W+Shift are
    // different inputs (M5-T5's rule) — rebind onto the shifted W
    // while plain W is free... (fire took plain W in the old-freed
    // check above; Shift+W is unbound) — binds cleanly.
    rc = editor::kb_rebind(s, fwd, input::SRC_KEY, input::KEY_K, 0,
                           input::SRC_KEY, input::KEY_W, input::MOD_SHIFT);
    check("B mods rebind", rc == 0);
    let b3, ok3 = input::binding_at(fwd, 0);
    check("B mods fields", ok3 && b3.code == input::KEY_W
          && b3.mods == input::MOD_SHIFT);
}

// --- C: persistence ---------------------------------------------------------------

fn part_c() {
    fixture();
    var s = editor::shell_new();
    let fwd = input::action_by_name("move_forward");
    editor::kb_rebind(s, fwd, input::SRC_KEY, input::KEY_W, 0,
                      input::SRC_KEY, input::KEY_J, 0);

    // The criterion: the rebind shows up in the persisted file.
    let rc = editor::kb_save_to(s, BIND_PATH);
    check("C save rc", rc == 0);
    check("C status", s.kb_status == editor::KB_ST_SAVED);
    check("C status path", z_eq(s.kb_status_buf, BIND_PATH));
    var text: u8[>..] = [];
    check("C file read", read_file(BIND_PATH, text));
    check("C file has rebind", has(text, "\"code\": 74"));
    check("C file version", has(text, "\"version\": 1"));
    check("C file action", has(text, "\"action\": \"move_forward\""));

    // The empty-profile guard: kb_save reports, never writes.
    var s2 = editor::shell_new();
    let rc2 = editor::kb_save(s2);
    check("C no profile", rc2 == editor::KB_ST_NO_PROFILE);
    check("C no profile status", s2.kb_status == editor::KB_ST_NO_PROFILE);
    check("C no profile msg", z_eq(s2.kb_status_buf, "no profile set"));

    // Reset: the active set returns to the defaults (the rebind dies).
    editor::kb_reset(s);
    check("C reset status", s.kb_status == editor::KB_ST_RESET);
    let b, ok = input::binding_at(fwd, 0);
    check("C reset restores", ok && b.code == input::KEY_W);
    delete_file(BIND_PATH);
}

// --- D: the capture flow ----------------------------------------------------------

fn part_d() {
    fixture();
    var s = editor::shell_new();
    let fwd = input::action_by_name("move_forward");
    let fire = input::action_by_name("fire");
    let b, ok = input::binding_at(fwd, 0);
    check("D fixture binding", ok);

    // Arm + a fed press + the poll: the rebind applies, and the
    // press is SWALLOWED (its action does not fire — the armed
    // capture's contract; J is unbound anyway, but the swallow is
    // proven by the binding change alone).
    editor::kb_arm(s, fwd, b);
    check("D armed", s.kb_cap_active == 1 && input::capture_armed());
    input::feed(key_ev(input::KEY_J, input::ACT_PRESS));
    editor::kb_poll_capture(s);
    check("D disarmed", s.kb_cap_active == 0 && !input::capture_armed());
    let b2, ok2 = input::binding_at(fwd, 0);
    check("D applied", ok2 && b2.code == input::KEY_J);
    check("D flag clear", s.kb_conflict == 0);

    // The conflicting capture: rebind onto F (fire's input) — the
    // old restores, the flag raises.
    editor::kb_arm(s, fwd, b2);
    input::feed(key_ev(input::KEY_F, input::ACT_PRESS));
    editor::kb_poll_capture(s);
    check("D conflict flagged", s.kb_conflict == fwd);
    let b3, ok3 = input::binding_at(fwd, 0);
    check("D conflict restored", ok3 && b3.code == input::KEY_J);

    // Cancel: disarms — a later press is not collected (the poll is
    // inert; the binding stays).
    editor::kb_arm(s, fwd, b3);
    editor::kb_cancel_capture(s);
    check("D cancel", s.kb_cap_active == 0 && !input::capture_armed());
    input::feed(key_ev(input::KEY_Z, input::ACT_PRESS));
    editor::kb_poll_capture(s);
    let b4, ok4 = input::binding_at(fwd, 0);
    check("D cancel inert", ok4 && b4.code == input::KEY_J);
    input::update(); // settle the latches (the fixture ends clean)
}

// --- E: the context list + filter ---------------------------------------------------

fn part_e() {
    fixture();
    check("E context count", editor::kb_context_count() == 1);
    var cbuf: u8[32] = [0; 32];
    check("E context at", editor::kb_context_at(0, cbuf)
          && z_eq(cbuf, "game"));
    check("E context oor", !editor::kb_context_at(1, cbuf));
    check("E context neg", !editor::kb_context_at(-1, cbuf));

    let fwd = input::action_by_name("move_forward");
    let fire = input::action_by_name("fire");
    let pause = input::action_by_name("pause");
    // All (filter 0) shows everything.
    check("E all fwd", editor::kb_action_shows(fwd, 0));
    check("E all pause", editor::kb_action_shows(pause, 0));
    // The `game` view shows its members + the always-active actions.
    check("E game fwd", editor::kb_action_shows(fwd, 1));
    check("E game fire", editor::kb_action_shows(fire, 1));
    check("E game pause", editor::kb_action_shows(pause, 1));
    // An unknown filter index shows everything (the defensive rule).
    check("E unknown filter", editor::kb_action_shows(fwd, 9));
}

fn main() {
    part_a();
    part_b();
    part_c();
    part_d();
    part_e();
    print("OK 213_keybinds");
}

// M5-T5 unit: rebinding & persistence — the PLAN criteria plus R-INP-3:
//   A. defaults: bind_default registers active AND remembered
//      (idempotent, typed errors); reset_to_defaults restores the
//      pristine set (user bindings die, unbound defaults return);
//      a default conflicting with an active binding is rejected and
//      leaves no trace in the defaults table;
//   B. conflict detection: the same raw input bound to a DIFFERENT
//      action is ERR_CONFLICT (the exact same row stays idempotent;
//      W vs W+Shift are different inputs and both bind; the rebind
//      flow is unbind-then-bind); the rejection logs a message naming
//      the holder and the wanted action (captured via the log file
//      sink — stderr itself is not compared);
//   C. persistence round-trip: save writes versioned, human-readable
//      JSON (shape asserted on the file text); load REPLACES the
//      active set (behavior-proven); the defaults table is untouched
//      by save/load; a missing file is a no-op; a wrong version is
//      ERR_VERSION; malformed JSON / a missing bindings array are
//      ERR_FORMAT; unknown-action and malformed rows are skipped
//      without aborting; conflicting rows inside one file reject the
//      loser;
//   D. capture-next-input: the armed press is swallowed (the action
//      does NOT fire), capture_take is one-shot, the release of a
//      captured press still passes through (the documented one-frame
//      artifact), capture_cancel disarms, arming discards a pending
//      result, mouse presses capture with their mods;
//   E. bindings_path resolves the per-profile location.
//
// Pure Goose + file I/O under build/ (the 145 convention) — no
// window, no Vulkan. Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.input;
import std;
import os; // write_file/read_file/delete_file (the bindings fixtures)

const BIND_PATH: const u8[:] = "build/bindings-test-200.json";
const MSG_PATH:  const u8[:] = "build/rebind-test-200.log";

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Synthetic events (same surface as 199).
fn key_ev(key: i32, action: i32, mods: i32 = 0) -> engine::Event {
    return engine::Event.Key { key: key, action: action, mods: mods };
}
fn mouse_ev(button: i32, action: i32, mods: i32 = 0) -> engine::Event {
    return engine::Event.MouseButton { button: button, action: action, mods: mods };
}

fn press(key: i32) { input::feed(key_ev(key, input::ACT_PRESS)); }
fn release(key: i32) { input::feed(key_ev(key, input::ACT_RELEASE)); }

// Tap `key`, update, report whether `name` fired, then clean up the
// latch state for the next check.
fn tap_fires(name: const u8[:], key: i32) -> bool {
    press(key);
    input::update();
    let st, ok = input::action_state(name);
    let fired = ok && st.pressed;
    release(key);
    input::update();
    return fired;
}

// --- suite A: defaults + reset-to-defaults --------------------------------------

fn suite_a() {
    input::reset();

    let fire = input::action_define("fire", false);
    let jump = input::action_define("jump", false);
    check("A define ok", fire != 0 && jump != 0);

    // bind_default: active AND remembered; idempotent; typed errors.
    check("A default ok", input::bind_default(fire, input::SRC_KEY, input::KEY_F) == 0);
    check("A default idempotent",
          input::bind_default(fire, input::SRC_KEY, input::KEY_F) == 0);
    check("A second default", input::bind_default(jump, input::SRC_KEY, input::KEY_J) == 0);
    check("A default bad action", input::bind_default(0, input::SRC_KEY, input::KEY_F)
                                  == input::ERR_BAD_ARG);
    check("A default bad src", input::bind_default(fire, 99, 0)
                               == input::ERR_BAD_ARG);

    // The defaults are live immediately.
    check("A default fires", tap_fires("fire", input::KEY_F));
    check("A second default fires", tap_fires("jump", input::KEY_J));

    // The user rebinds: unbind the old, bind the new.
    check("A unbind ok", input::unbind(fire, input::SRC_KEY, input::KEY_F) == 0);
    check("A rebind ok", input::bind(fire, input::SRC_KEY, input::KEY_H) == 0);
    check("A old key dead", !tap_fires("fire", input::KEY_F));
    check("A new key fires", tap_fires("fire", input::KEY_H));

    // Reset: the pristine set returns, the user binding dies.
    input::reset_to_defaults();
    check("A reset restores default", tap_fires("fire", input::KEY_F));
    check("A reset kills user bind", !tap_fires("fire", input::KEY_H));
    check("A reset keeps other default", tap_fires("jump", input::KEY_J));

    // A default conflicting with an ACTIVE binding is rejected — and
    // leaves no trace (reset does not resurrect it).
    input::reset();
    let f2 = input::action_define("fire", false);
    let j2 = input::action_define("jump", false);
    check("A user bind first", input::bind(j2, input::SRC_KEY, input::KEY_F) == 0);
    check("A conflicting default rejected",
          input::bind_default(f2, input::SRC_KEY, input::KEY_F) == input::ERR_CONFLICT);
    input::reset_to_defaults(); // the defaults table is empty
    check("A rejected default no trace", !tap_fires("fire", input::KEY_F));
    check("A reset wipes active user bind", !tap_fires("jump", input::KEY_F));

    input::reset();
}

// --- suite B: conflict detection + the message -----------------------------------

fn suite_b() {
    input::reset();
    let fire = input::action_define("fire", false);
    let jump = input::action_define("jump", false);

    check("B first bind", input::bind(fire, input::SRC_KEY, input::KEY_F) == 0);
    // Same raw input, different action -> rejected.
    check("B conflict rejected",
          input::bind(jump, input::SRC_KEY, input::KEY_F) == input::ERR_CONFLICT);
    // The exact same row stays idempotent (no double-count).
    check("B idempotent re-bind", input::bind(fire, input::SRC_KEY, input::KEY_F) == 0);
    // A different modifier mask on one key is a DIFFERENT raw input.
    check("B shift variant allowed",
          input::bind(jump, input::SRC_KEY, input::KEY_F, input::MOD_SHIFT) == 0);
    // The rebind flow: unbind first, then bind.
    check("B unbind holder", input::unbind(fire, input::SRC_KEY, input::KEY_F) == 0);
    check("B rebind after unbind", input::bind(jump, input::SRC_KEY, input::KEY_F) == 0);

    // The rejection is LOGGED with a message naming both actions
    // (captured through the file sink; stderr is not compared).
    delete_file(MSG_PATH);
    check("B log sink", engine::log_add_file_sink(MSG_PATH));
    engine::log_set_level(engine::LOG_INFO);
    engine::log_set_category_mask(engine::LOG_CAT_ALL);
    input::reset();
    let f3 = input::action_define("fire", false);
    let j3 = input::action_define("jump", false);
    check("B holder bound", input::bind(f3, input::SRC_KEY, input::KEY_W) == 0);
    // (same mods = the same raw input; W vs W+Shift would NOT
    // conflict — that is the "different inputs" case above)
    check("B conflict again",
          input::bind(j3, input::SRC_KEY, input::KEY_W) == input::ERR_CONFLICT);
    engine::log_remove_all();

    var text: u8[>..] = [];
    check("B message logged", read_file(MSG_PATH, text));
    let s = text[..];
    check("B message names conflict", find(s, "bind conflict") >= 0);
    check("B message names holder", find(s, "bound to 'fire'") >= 0);
    check("B message names wanted", find(s, "wanted: jump") >= 0);
    check("B message advises unbind", find(s, "unbind it first") >= 0);

    input::reset();
}

// --- suite C: persistence round-trip ---------------------------------------------

fn suite_c() {
    input::reset();
    let fire = input::action_define("fire", false);
    let jump = input::action_define("jump", false);
    check("C defaults", input::bind_default(fire, input::SRC_KEY, input::KEY_F) == 0
                    && input::bind_default(jump, input::SRC_KEY, input::KEY_G) == 0);

    // The user rebinds fire F -> H, then saves.
    check("C rebind", input::unbind(fire, input::SRC_KEY, input::KEY_F) == 0
                  && input::bind(fire, input::SRC_KEY, input::KEY_H) == 0);
    check("C save ok", input::save_bindings(BIND_PATH) == 0);

    // The file is versioned, human-readable JSON with the active rows.
    var text: u8[>..] = [];
    check("C file readable", read_file(BIND_PATH, text));
    let s = text[..];
    check("C file version", find(s, "\"version\": 1") >= 0);
    check("C file fire row", find(s, "\"action\": \"fire\"") >= 0);
    check("C file jump row", find(s, "\"action\": \"jump\"") >= 0);
    check("C file src name", find(s, "\"src\": \"key\"") >= 0);
    check("C file code", find(s, "\"code\": 72") >= 0); // KEY_H == 72 (GLFW)
    check("C file mods", find(s, "\"mods\": 0") >= 0);

    // Load REPLACES the active set: drop the user binding, load, the
    // saved set (fire<-H, jump<-G) is back.
    check("C drop user bind", input::unbind(fire, input::SRC_KEY, input::KEY_H) == 0);
    check("C gone before load", !tap_fires("fire", input::KEY_H));
    check("C load ok", input::load_bindings(BIND_PATH) == 0);
    check("C saved set restored", tap_fires("fire", input::KEY_H));
    check("C saved jump restored", tap_fires("jump", input::KEY_G));

    // The defaults table survived save/load: reset still knows the
    // pristine set (fire<-F, jump<-G).
    input::reset_to_defaults();
    check("C defaults intact after load", tap_fires("fire", input::KEY_F));
    check("C user bind not resurrected", !tap_fires("fire", input::KEY_H));
    check("C default jump intact", tap_fires("jump", input::KEY_G));

    // A missing file is a no-op success (first run).
    delete_file(BIND_PATH);
    check("C missing file no-op", input::load_bindings(BIND_PATH) == 0);

    // A version this build does not speak rejects the whole file.
    check("C write v2", write_file(BIND_PATH,
        "{\"version\": 2, \"bindings\": []}"));
    check("C wrong version rejected",
          input::load_bindings(BIND_PATH) == input::ERR_VERSION);

    // Malformed JSON and a missing/wrong-shaped bindings member.
    check("C write garbage", write_file(BIND_PATH, "not json at all"));
    check("C malformed rejected",
          input::load_bindings(BIND_PATH) == input::ERR_FORMAT);
    check("C write no array", write_file(BIND_PATH, "{\"version\": 1}"));
    check("C no-array rejected",
          input::load_bindings(BIND_PATH) == input::ERR_FORMAT);
    check("C write object not array",
          write_file(BIND_PATH, "{\"version\": 1, \"bindings\": {}}"));
    check("C wrong-shape rejected",
          input::load_bindings(BIND_PATH) == input::ERR_FORMAT);

    // Unknown-action and malformed rows are SKIPPED (a file from
    // another build stays loadable for the rest); the valid row lands.
    var mixed: u8[>..] = [];
    format(mixed, "{\"version\": 1, \"bindings\": [",
        " {\"action\": \"fire\", \"src\": \"key\", \"code\": 70, \"mods\": 0},",
        " {\"action\": \"nope\", \"src\": \"key\", \"code\": 71, \"mods\": 0},",
        " {\"action\": \"fire\", \"src\": \"teleport\", \"code\": 71},",
        " {\"action\": \"fire\", \"src\": \"key\", \"code\": -1}",
        "]}");
    check("C write mixed rows", write_file(BIND_PATH, mixed));
    check("C mixed rows load", input::load_bindings(BIND_PATH) == 0);
    check("C valid row applied", tap_fires("fire", input::KEY_F));

    // Conflicting rows inside one file: the first wins, the loser is
    // rejected (logged), the load still succeeds.
    var conf: u8[>..] = [];
    format(conf, "{\"version\": 1, \"bindings\": [",
        " {\"action\": \"fire\", \"src\": \"key\", \"code\": 70, \"mods\": 0},",
        " {\"action\": \"jump\", \"src\": \"key\", \"code\": 70, \"mods\": 0}",
        "]}");
    check("C write conflicting rows", write_file(BIND_PATH, conf));
    check("C conflicting rows load", input::load_bindings(BIND_PATH) == 0);
    check("C first row wins", tap_fires("fire", input::KEY_F));
    check("C losing row rejected", !tap_fires("jump", input::KEY_F));

    delete_file(BIND_PATH);
    input::reset();
}

// --- suite D: capture-next-input ---------------------------------------------------

fn suite_d() {
    input::reset();
    let fire = input::action_define("fire", false);
    let jump = input::action_define("jump", false);
    check("D binds", input::bind(fire, input::SRC_KEY, input::KEY_F) == 0
                  && input::bind(jump, input::SRC_MOUSE, input::MOUSE_LEFT) == 0);

    check("D not armed initially", !input::capture_armed());
    input::capture_arm();
    check("D armed", input::capture_armed());

    // The armed press is SWALLOWED: fire does not fire.
    press(input::KEY_F);
    input::update();
    let st, _ = input::action_state("fire");
    check("D captured press does not fire", !st.pressed && !st.held);

    // take: one-shot, carries src/code/mods.
    let cap, ok = input::capture_take();
    check("D take ok", ok);
    check("D capture contents", cap.src == input::SRC_KEY
          && cap.code == input::KEY_F && cap.mods == 0);
    let _, ok2 = input::capture_take();
    check("D take one-shot", !ok2);

    // Not armed anymore: the next press fires normally.
    press(input::KEY_F);
    input::update();
    let st2, _ = input::action_state("fire");
    check("D press fires after capture", st2.pressed);
    release(input::KEY_F);
    input::update();

    // The documented artifact: the RELEASE of a captured press still
    // passes through (the press itself was swallowed, so this is a
    // bare released edge — no pressed, no held).
    input::capture_arm();
    press(input::KEY_F);   // swallowed
    release(input::KEY_F); // passes through
    input::update();
    let st3, _ = input::action_state("fire");
    check("D release artifact", !st3.pressed && st3.released && !st3.held);

    // capture_cancel disarms without capturing.
    input::capture_arm();
    check("D re-armed", input::capture_armed());
    input::capture_cancel();
    check("D cancel disarms", !input::capture_armed());
    press(input::KEY_F);
    input::update();
    let st4, _ = input::action_state("fire");
    check("D press fires after cancel", st4.pressed);
    release(input::KEY_F);
    input::update();

    // Mouse presses capture too — with their modifier mask.
    input::capture_arm();
    input::feed(mouse_ev(input::MOUSE_LEFT, input::ACT_PRESS, input::MOD_CONTROL));
    input::update();
    let cap2, ok3 = input::capture_take();
    check("D mouse capture", ok3 && cap2.src == input::SRC_MOUSE
          && cap2.code == input::MOUSE_LEFT && cap2.mods == input::MOD_CONTROL);

    // Arming discards a pending result.
    input::capture_arm();
    press(input::KEY_F);      // captured, pending
    input::capture_arm();     // discards the pending result
    let _, ok4 = input::capture_take();
    check("D arm discards pending", !ok4);
    input::capture_cancel();
    release(input::KEY_F);
    input::update();

    input::reset();
}

// --- suite E: bindings_path -------------------------------------------------------

fn suite_e() {
    let p = input::bindings_path("goose200");
    check("E path non-empty", p.len > 0);
    // ...ends with /bindings.json and carries the game's profile dir
    // (the base is $XDG_CONFIG_HOME or $HOME/.config — either way the
    // tail and the profile component are what this test pins).
    let suf: const u8[:] = "/bindings.json";
    check("E path tail", p.len >= suf.len);
    var tail_ok = true;
    var k: i64 = 0;
    while k < suf.len {
        if p[p.len - suf.len + k] != suf[k] { tail_ok = false; }
        k += 1;
    }
    check("E path suffix", tail_ok);
    let ps = p[..];
    check("E path profile dir", find(ps, "/goose200/") >= 0);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    print("rebind ok");
}

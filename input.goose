// input — the action system: raw events in, semantic action state out
// (REQUIREMENTS R-INP-1/2/7; DESIGN.md §14).
//
// The shape of a frame:
//
//     engine::pump(w);            // (or input::pump(w) — same thing + feed)
//     input::update();            // ONE snapshot per frame (R-INP-7)
//     input::when_pressed("fire") { shoot(); };
//     if ... input::action_state("move").held ... { move(); }
//
// `pump` folds this frame's decoded engine events into the edge latches
// and accumulators; `update` computes the per-frame action states from
// those latches and CONSUMES them (the latches and accumulators are
// frame-scoped); every query then reads the one computed snapshot —
// two systems asking in the same frame always see the same answer.
// Tests drive `feed`/`update` directly with synthetic events (no
// window needed — test/unit/199_actions).
//
// Semantics (the parts worth pinning down):
//
//   - Edges are latched PER SOURCE between updates: a press edge sets
//     `pressed`, a release edge sets `released`, regardless of order.
//     A tap (press+release in one frame) therefore reports
//     pressed && released && !held; a double-tap in one frame reports
//     the same booleans (edges are flags, not counts).
//   - `held` is the PHYSICAL state at update time (any bound source
//     down), independent of modifiers: a held key stays held even if
//     an unrelated modifier is tapped mid-hold. Continuous systems
//     (movement) must not stutter.
//   - Modifiers gate the EDGES only: a binding's `mods` is a required
//     mask — the edge fires when (event mods & binding mods) ==
//     binding mods, matched against the source's last press mods.
//     `mods = 0` matches any event.
//   - `value` (R-INP-2's per-frame value): digital sources contribute
//     1.0 while held (0 otherwise — one, not per binding); cursor and
//     scroll sources contribute their per-frame ACCUMULATION, but only
//     for actions defined `axis = true` (the flag is the contract that
//     the action's value is continuous — the editor and rebinding UI
//     read it too). Mouse-look deltas come from SRC_CURSOR: the shim
//     reports absolute positions, so this module tracks the last one
//     and feeds the delta (call `cursor_reset` across capture-mode
//     switches — the next event re-baselines with delta 0).
//   - Key repeat (GLFW action 2) changes nothing: it is not a new
//     press and not a release.
//   - Out-of-range codes are ignored silently (raw input can carry
//     anything; a stray code must never crash a system).
//
// M5-T6 (R-INP-4) — contexts:
//
//   - The stack: it starts at the base `game` (seeded by reset/ensure)
//     and games push/pop on top (`editor`, `vehicle`). `context_pop`
//     never pops the base. Gating (shipped): `update` scatters ONLY
//     the bindings whose action is active in the TOP context — an
//     action with NO contexts is always active (the "global" rule:
//     pause menus etc.), otherwise the top must be one of the
//     action's contexts. Inactive contributes nothing: no edges, no
//     held, no value.
//   - The same physical key CAN mean different things per context
//     (mapping sets): two actions may bind one raw input when their
//     context sets are DISJOINT — they can never both be active.
//     Overlapping (or always-active) sets on one input are the
//     ERR_CONFLICT case (ambiguity — R-INP-3's rule, refined here).
//   - Atomicity: the gate is read in `update`, so a push/pop between
//     updates takes effect with the NEXT snapshot — mid-frame context
//     switches never disturb the frame in flight (R-INP-7).
//   - Raw input stays visible to editor UI: events/Char pass through
//     untouched, capture is not gated, and context-free actions are
//     active in every context — the "always" bindings need no
//     special channel.
//
// Deferred by design: gamepad normalization (R-INP-6) folds into the
// same feed/update path when it lands, and mouse capture (R-INP-5) is
// the window shim's business (M5-T9 wires the action that drives it).
//
// M5-T5 (R-INP-3) — rebinding & persistence:
//
//   - `bind_default` registers a game default (active AND remembered);
//     `reset_to_defaults()` restores the active set to exactly the
//     defaults. Rebinding a key that is in use is a `ERR_CONFLICT`
//     (with a logged message naming the holder) — the rebinding flow
//     is unbind-then-bind, which is what the editor panel drives.
//   - `save_bindings` / `load_bindings` persist the ACTIVE set as
//     versioned, human-readable JSON (one binding per line):
//     {"version": 1, "bindings": [{"action": "fire", "src": "mouse",
//     "code": 0, "mods": 0}, ...]}. Actions are named (handles are
//     per-run); unknown action names and malformed rows are skipped
//     with a warning; a wrong version rejects the whole file
//     (ERR_VERSION — the scene-v4 policy); a missing file is a no-op
//     (first run). Load REPLACES the active set — the defaults table
//     is untouched, so reset-to-defaults still knows the pristine set.
//   - `bindings_path(game)` resolves the per-profile location
//     ($XDG_CONFIG_HOME or $HOME/.config, + /<game>/bindings.json).
//   - Capture-next-input (the editor's rebind UX): `capture_arm()`
//     takes the NEXT key/mouse press (swallowed — it does not fire its
//     action), `capture_take()` collects it. The release of a captured
//     press still passes through (a documented one-frame artifact).
namespace input;

import std;
import os;   // bindings.json file I/O + the config-dir env (M5-T5)
import json; // bindings.json parse (M5-T5)
import math; // gamepad_stick's radial deadzone (M8-T5 R-INP-6)
import engine; // pump/Window/Event + log facade — sibling-module pattern
// (scene.goose does the same); engine does not import
// input, so there is no cycle.

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = input::name();   // "input"
fn name() -> u8[:] { "input" }

// --- Error codes (scene's values — modules stay independent, values
// --- agree so game code reads one convention) ---------------------------------

const ERR_BAD_ARG:  i32 = -3; // bad action handle / source / code
const ERR_CAPACITY: i32 = -6; // definition, binding or context table full
const ERR_CONFLICT: i32 = -7; // the raw input is already bound elsewhere
const ERR_IO:       i32 = -8; // bindings file unreadable/unwritable
const ERR_FORMAT:   i32 = -9; // bindings file malformed (not JSON / bad shape)
const ERR_VERSION:  i32 = -10; // bindings file version this build rejects

/// The bindings.json format version (the file rejects any other —
/// the scene-v4 policy; bump on a format change).
const BINDINGS_VERSION: i64 = 1;

// --- Binding source kinds -----------------------------------------------------

const SRC_KEY:    i32 = 0; // code = key code (GLFW)
const SRC_MOUSE:  i32 = 1; // code = mouse button (GLFW, 0-based)
const SRC_CURSOR: i32 = 2; // code = COMP_X/COMP_Y delta (per frame)
const SRC_SCROLL: i32 = 3; // code = COMP_X/COMP_Y wheel notch (per frame)

// The cursor/scroll component selector.
const COMP_X: i32 = 0;
const COMP_Y: i32 = 1;

// --- Key/mouse edge codes (GLFW's action values) -------------------------------

const ACT_RELEASE: i32 = 0;
const ACT_PRESS:   i32 = 1;
const ACT_REPEAT:  i32 = 2;

// --- Modifier masks (GLFW's) ---------------------------------------------------

const MOD_SHIFT:     i32 = 0x0001;
const MOD_CONTROL:   i32 = 0x0002;
const MOD_ALT:       i32 = 0x0004;
const MOD_SUPER:     i32 = 0x0008;
const MOD_CAPS_LOCK: i32 = 0x0040;
const MOD_NUM_LOCK:  i32 = 0x0080;

// --- Key codes (GLFW's; the subset games bind against) -------------------------

const KEY_SPACE:         i32 = 32;
const KEY_APOSTROPHE:    i32 = 39;
const KEY_COMMA:         i32 = 44;
const KEY_MINUS:         i32 = 45;
const KEY_PERIOD:        i32 = 46;
const KEY_SLASH:         i32 = 47;
const KEY_0:             i32 = 48;
const KEY_1:             i32 = 49;
const KEY_2:             i32 = 50;
const KEY_3:             i32 = 51;
const KEY_4:             i32 = 52;
const KEY_5:             i32 = 53;
const KEY_6:             i32 = 54;
const KEY_7:             i32 = 55;
const KEY_8:             i32 = 56;
const KEY_9:             i32 = 57;
const KEY_SEMICOLON:     i32 = 59;
const KEY_EQUAL:         i32 = 61;
const KEY_A:             i32 = 65;
const KEY_B:             i32 = 66;
const KEY_C:             i32 = 67;
const KEY_D:             i32 = 68;
const KEY_E:             i32 = 69;
const KEY_F:             i32 = 70;
const KEY_G:             i32 = 71;
const KEY_H:             i32 = 72;
const KEY_I:             i32 = 73;
const KEY_J:             i32 = 74;
const KEY_K:             i32 = 75;
const KEY_L:             i32 = 76;
const KEY_M:             i32 = 77;
const KEY_N:             i32 = 78;
const KEY_O:             i32 = 79;
const KEY_P:             i32 = 80;
const KEY_Q:             i32 = 81;
const KEY_R:             i32 = 82;
const KEY_S:             i32 = 83;
const KEY_T:             i32 = 84;
const KEY_U:             i32 = 85;
const KEY_V:             i32 = 86;
const KEY_W:             i32 = 87;
const KEY_X:             i32 = 88;
const KEY_Y:             i32 = 89;
const KEY_Z:             i32 = 90;
const KEY_LEFT_BRACKET:  i32 = 91;
const KEY_BACKSLASH:     i32 = 92;
const KEY_RIGHT_BRACKET: i32 = 93;
const KEY_GRAVE_ACCENT:  i32 = 96;
const KEY_ESCAPE:        i32 = 256;
const KEY_ENTER:         i32 = 257;
const KEY_TAB:           i32 = 258;
const KEY_BACKSPACE:     i32 = 259;
const KEY_INSERT:        i32 = 260;
const KEY_DELETE:        i32 = 261;
const KEY_RIGHT:         i32 = 262;
const KEY_LEFT:          i32 = 263;
const KEY_DOWN:          i32 = 264;
const KEY_UP:            i32 = 265;
const KEY_PAGE_UP:       i32 = 266;
const KEY_PAGE_DOWN:     i32 = 267;
const KEY_HOME:          i32 = 268;
const KEY_END:           i32 = 269;
const KEY_F1:            i32 = 290;
const KEY_F2:            i32 = 291;
const KEY_F3:            i32 = 292;
const KEY_F4:            i32 = 293;
const KEY_F5:            i32 = 294;
const KEY_F6:            i32 = 295;
const KEY_F7:            i32 = 296;
const KEY_F8:            i32 = 297;
const KEY_F9:            i32 = 298;
const KEY_F10:           i32 = 299;
const KEY_F11:           i32 = 300;
const KEY_F12:           i32 = 301;
const KEY_LEFT_SHIFT:    i32 = 340;
const KEY_LEFT_CONTROL:  i32 = 341;
const KEY_LEFT_ALT:      i32 = 342;
const KEY_LEFT_SUPER:    i32 = 343;
const KEY_RIGHT_SHIFT:   i32 = 344;
const KEY_RIGHT_CONTROL: i32 = 345;
const KEY_RIGHT_ALT:     i32 = 346;
const KEY_RIGHT_SUPER:   i32 = 347;
const KEY_MENU:          i32 = 348;

// Mouse buttons (GLFW's 0-based codes; the first three get the common
// names).
const MOUSE_BUTTON_1: i32 = 0;
const MOUSE_BUTTON_2: i32 = 1;
const MOUSE_BUTTON_3: i32 = 2;
const MOUSE_BUTTON_4: i32 = 3;
const MOUSE_BUTTON_5: i32 = 4;
const MOUSE_BUTTON_6: i32 = 5;
const MOUSE_BUTTON_7: i32 = 6;
const MOUSE_BUTTON_8: i32 = 7;
const MOUSE_LEFT:     i32 = MOUSE_BUTTON_1;
const MOUSE_RIGHT:    i32 = MOUSE_BUTTON_2;
const MOUSE_MIDDLE:   i32 = MOUSE_BUTTON_3;

// --- Limits --------------------------------------------------------------------

const NAME_MAX:        i64 = 32;   // action / context name capacity (inline)
const ACTION_MAX:      i64 = 128;  // action table
const BIND_MAX:        i64 = 512;  // binding table
const CTX_MAX:         i64 = 1024; // action-context rows (ACTION_MAX * CTXS_PER_ACTION)
const CTXS_PER_ACTION: i64 = 8;
const CTX_STACK_MAX:   i64 = 8; // context stack depth (base `game` + 7)
const KEY_CODE_MAX:    i64 = 512; // key codes [0, 512) are tracked
const MOUSE_CODE_MAX:  i64 = 16;  // mouse buttons [0, 16) are tracked

// --- Records -------------------------------------------------------------------

/// One action's per-frame state (R-INP-2): the three edge/held flags
/// plus the frame's value. Computed by `update`, stable for the whole
/// frame (R-INP-7) — queries never recompute or mutate it.
struct ActionState {
    held:     bool = false, // any bound digital source physically down
    pressed:  bool = false, // a press edge occurred since the last update
    released: bool = false, // a release edge occurred since the last update
    value:    f64  = 0.0,   // digital: 1.0 while held; axis: + accumulation
}

/// An action definition: the semantic name games bind against, whether
/// its value is continuous (axis — gates cursor/scroll accumulation),
/// and the used flag (the table recycles slots).
struct ActionDef {
    name: u8[..32] = "",
    axis: bool     = false,
    used: bool     = false,
}

/// One raw→action mapping: action handle (1-based) + source + code +
/// the required modifier mask (subset rule — see the header). `used`
/// marks a live row; unbind clears it (the slot recycles).
struct Binding {
    action: u32  = 0,
    src:    i32  = 0,
    code:   i32  = 0,
    mods:   i32  = 0,
    used:   bool = false,
}

/// One context attached to an action: the action is active in that
/// context (gating — R-INP-4, DESIGN §14; an action with NO contexts
/// is active in ALL of them).
struct ActionCtx {
    action: u32      = 0,
    name:   u8[..32] = "",
    used:   bool     = false,
}

/// One entry of the context stack (M5-T6): index 0 is the base
/// `game`, pushed contexts sit above it.
struct CtxEntry {
    name: u8[..32] = "",
}

/// One captured raw input (the capture-next-input flow, M5-T5): what
/// `capture_take` hands back after the armed press.
struct Capture {
    src:  i32 = 0,
    code: i32 = 0,
    mods: i32 = 0,
}

// --- State (module globals — one input system per process; the frame
// --- contract in the header is the whole protocol) ------------------------------

var g_defs:     ActionDef[>..]   = [];
var g_states:   ActionState[>..] = []; // parallel to g_defs (handle-1)
var g_bindings: Binding[>..]     = [];
var g_actx:     ActionCtx[>..]   = [];

// The context stack (M5-T6): seeded with the base `game` (reset /
// ensure), push/pop on top; g_ctx_top is the top index (-1 = empty,
// which ensure_stack repairs before any query).
var g_ctx:     CtxEntry[>..] = [];
var g_ctx_top: i64           = -1;

// The pristine default bindings (M5-T5): bind_default registers here
// AND in the active set; reset_to_defaults restores the active set
// from this table. Never touched by bind/unbind/save/load.
var g_defaults: Binding[>..] = [];

// Capture-next-input state (M5-T5): armed -> the next key/mouse press
// is swallowed and recorded; take collects it (once).
var g_cap_armed: bool    = false;
var g_cap_have:  bool    = false;
var g_cap:       Capture = Capture { .. };

// Per-source physical state + frame-scoped edge latches. Key codes and
// mouse buttons are separate namespaces (their own tables).
var g_key_down:       bool[>..] = [];
var g_key_pressed:    bool[>..] = [];
var g_key_released:   bool[>..] = [];
var g_key_mods:       i32[>..]  = []; // last press's mods (edge gating)
var g_mouse_down:     bool[>..] = [];
var g_mouse_pressed:  bool[>..] = [];
var g_mouse_released: bool[>..] = [];
var g_mouse_mods:     i32[>..]  = [];

// Cursor deltas (computed from the shim's absolute positions) and
// scroll accumulation — both consumed by the next update().
var g_cursor_dx:     f64  = 0.0;
var g_cursor_dy:     f64  = 0.0;
var g_cursor_last_x: f64  = 0.0;
var g_cursor_last_y: f64  = 0.0;
var g_cursor_valid:  bool = false;
var g_scroll_x:      f64  = 0.0;
var g_scroll_y:      f64  = 0.0;

// --- helpers --------------------------------------------------------------------

// private: table-lookup plumbing — callers use the action/context APIs.
/// Byte-compare a stored inline name against a query slice.
fn name_eq(s: u8[..32], name: const u8[:]) -> bool {
    let n = name.len;
    if n != s.len { return false; }
    if n > NAME_MAX { return false; }
    var k: i64 = 0;
    while k < n {
        if s[k] != name[k] { return false; }
        k += 1;
    }
    return true;
}

// private: update()'s edge gate — callers pass the mods mask to bind.
/// The binding's modifier mask is REQUIRED: the edge fires when every
/// required modifier bit is present in the event's mods (mods = 0
/// matches anything).
fn mods_ok(have: i32, need: i32) -> bool {
    return (have & need) == need;
}

// private: lazy init — feed/update/reset call it.
/// The source tables are fixed-capacity (the codes are dense); size
/// them once — idempotent, called by feed/update/reset.
fn ensure_tables() {
    if g_key_down.len < KEY_CODE_MAX {
        g_key_down.resize(KEY_CODE_MAX, false);
        g_key_pressed.resize(KEY_CODE_MAX, false);
        g_key_released.resize(KEY_CODE_MAX, false);
        g_key_mods.resize(KEY_CODE_MAX, 0);
    }
    if g_mouse_down.len < MOUSE_CODE_MAX {
        g_mouse_down.resize(MOUSE_CODE_MAX, false);
        g_mouse_pressed.resize(MOUSE_CODE_MAX, false);
        g_mouse_released.resize(MOUSE_CODE_MAX, false);
        g_mouse_mods.resize(MOUSE_CODE_MAX, 0);
    }
    ensure_stack(); // the base `game` is always there (M5-T6)
}

// private: bind()/bind_default() validation — callers pass src/code to bind.
/// Is (src, code) a valid binding source?
fn src_valid(src: i32, code: i32) -> bool {
    if src == SRC_KEY { return code >= 0 && code < KEY_CODE_MAX as i32; }
    if src == SRC_MOUSE { return code >= 0 && code < MOUSE_CODE_MAX as i32; }
    if src == SRC_CURSOR || src == SRC_SCROLL {
        return code == COMP_X || code == COMP_Y;
    }
    return false;
}

// private: storage plumbing — the table writers copy names through it.
/// Copy `name` into a fresh resizable buffer (the storage pattern
/// scene's name_set uses — fixed fields take the buffer).
fn name_buf(name: const u8[:]) -> u8[>..] {
    var buf: u8[>..] = [];
    buf.resize(name.len, 0);
    var k: i64 = 0;
    while k < name.len { buf[k] = name[k]; k += 1; }
    return buf;
}

// private: bindings-file plumbing — load/save translate names through it.
/// Byte-equal slices (the file/JSON comparisons have no shorter form).
fn s_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var k: i64 = 0;
    while k < a.len {
        if a[k] != b[k] { return false; }
        k += 1;
    }
    return true;
}

// private: bindings-file plumbing — load/save translate names through it.
/// The source kind's file name (bindings.json writes/reads these).
fn src_name(src: i32) -> u8[:] {
    if src == SRC_KEY { return "key"; }
    if src == SRC_MOUSE { return "mouse"; }
    if src == SRC_CURSOR { return "cursor"; }
    if src == SRC_SCROLL { return "scroll"; }
    return "?";
}

// private: bindings-file plumbing — load/save translate names through it.
/// The source kind from its file name; -1 when unknown.
fn src_from_name(s: const u8[:]) -> i32 {
    if s_eq(s, "key") { return SRC_KEY; }
    if s_eq(s, "mouse") { return SRC_MOUSE; }
    if s_eq(s, "cursor") { return SRC_CURSOR; }
    if s_eq(s, "scroll") { return SRC_SCROLL; }
    return -1;
}

// --- action definitions ---------------------------------------------------------

/// Define an action: the semantic name games bind against (unique,
/// 1..NAME_MAX bytes) and whether its value is continuous (axis —
/// gates cursor/scroll accumulation into `value`). Returns the 1-based
/// handle, or 0 on a bad/duplicate name or a full table.
/// Example:
///     let fire = input::action_define("fire", false);
///     let look = input::action_define("look", true);
fn action_define(name: const u8[:], axis: bool) -> u32 {
    if name.len == 0 || name.len > NAME_MAX { return 0; }
    var i: i64 = 0;
    while i < g_defs.len {
        if g_defs[i].used && name_eq(g_defs[i].name, name) { return 0; }
        i += 1;
    }
    // First free slot, else grow (the tables stay parallel).
    var slot: i64 = -1;
    i = 0;
    while i < g_defs.len {
        if !g_defs[i].used { slot = i; break; }
        i += 1;
    }
    if slot < 0 {
        if g_defs.len >= ACTION_MAX { return 0; }
        slot = g_defs.len;
        g_defs.push(ActionDef { .. });
        g_states.push(ActionState { .. });
    }
    g_defs[slot].name = name_buf(name);
    g_defs[slot].axis = axis;
    g_defs[slot].used = true;
    return (slot + 1) as u32;
}

/// The handle of the action named `name`, or 0.
/// Example:
///     let fire = input::action_define("fire", false);
///     let handle = input::action_by_name("fire");   // == fire
fn action_by_name(name: const u8[:]) -> u32 {
    var i: i64 = 0;
    while i < g_defs.len {
        if g_defs[i].used && name_eq(g_defs[i].name, name) {
            return (i + 1) as u32;
        }
        i += 1;
    }
    return 0;
}

/// How many actions are defined.
/// Example:
///     input::action_define("fire", false);
///     input::action_define("jump", false);
///     input::action_count();   // 2
fn action_count() -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    while i < g_defs.len {
        if g_defs[i].used { n += 1; }
        i += 1;
    }
    return n;
}

/// The action's name (a copy — the table may grow under the caller);
/// false for a bad handle.
/// Example:
///     let fire = input::action_define("fire", false);
///     let n, ok = input::action_name(fire);
fn action_name(a: u32) -> u8[..32], bool {
    let idx = a as i64 - 1;
    if idx < 0 || idx >= g_defs.len { return "", false; }
    if !g_defs[idx].used { return "", false; }
    return g_defs[idx].name, true;
}

/// Attach a context name to an action (unique per action, up to
/// CTXS_PER_ACTION). STORED here; the gating rule ships with M5-T6
/// (R-INP-4). 0 = ok, ERR_BAD_ARG / ERR_CAPACITY on failure.
/// Example:
///     let fire = input::action_define("fire", false);
///     input::action_add_context(fire, "game");
fn action_add_context(a: u32, ctx: const u8[:]) -> i32 {
    let idx = a as i64 - 1;
    if idx < 0 || idx >= g_defs.len || !g_defs[idx].used { return ERR_BAD_ARG; }
    if ctx.len == 0 || ctx.len > NAME_MAX { return ERR_BAD_ARG; }
    // Dedup + per-action cap.
    var mine: i64 = 0;
    var i:    i64 = 0;
    while i < g_actx.len {
        if g_actx[i].used && g_actx[i].action == a {
            if name_eq(g_actx[i].name, ctx) { return 0; } // already there
            mine += 1;
        }
        i += 1;
    }
    if mine >= CTXS_PER_ACTION { return ERR_CAPACITY; }
    // A free row, else grow.
    var slot: i64 = -1;
    i = 0;
    while i < g_actx.len {
        if !g_actx[i].used { slot = i; break; }
        i += 1;
    }
    if slot < 0 {
        if g_actx.len >= CTX_MAX { return ERR_CAPACITY; }
        slot = g_actx.len;
        g_actx.push(ActionCtx { .. });
    }
    g_actx[slot].action = a;
    g_actx[slot].name = name_buf(ctx);
    g_actx[slot].used = true;
    return 0;
}

/// How many contexts an action carries.
/// Example:
///     let fire = input::action_define("fire", false);
///     input::action_add_context(fire, "game");
///     input::context_count(fire);   // 1
fn context_count(a: u32) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    while i < g_actx.len {
        if g_actx[i].used && g_actx[i].action == a { n += 1; }
        i += 1;
    }
    return n;
}

/// The i'th context name of an action (0-based, in attach order);
/// false past the end or for a bad handle.
/// Example:
///     let fire = input::action_define("fire", false);
///     input::action_add_context(fire, "game");
///     let nm, ok = input::context_at(fire, 0);   // "game", true
fn context_at(a: u32, i: i64) -> u8[..32], bool {
    if i < 0 { return "", false; }
    var seen: i64 = 0;
    var k:    i64 = 0;
    while k < g_actx.len {
        if g_actx[k].used && g_actx[k].action == a {
            if seen == i { return g_actx[k].name, true; }
            seen += 1;
        }
        k += 1;
    }
    return "", false;
}

// --- the context stack (M5-T6 — R-INP-4) ------------------------------------------

// private: lazy init — the public context APIs call it.
/// Seed the base `game` if the stack is empty (reset and the first
/// query both go through here — the base is ALWAYS there, so games
/// never push it themselves).
fn ensure_stack() {
    if g_ctx.len == 0 {
        g_ctx.push(CtxEntry { .. });
        g_ctx[0].name = name_buf("game");
        g_ctx_top = 0;
    }
}

/// Push a context ON TOP of the stack (the editor pushes `editor`,
/// entering a vehicle pushes `vehicle`). Duplicates are allowed (a
/// real stack — the top wins). 0 = ok; ERR_BAD_ARG (empty / overlong
/// name), ERR_CAPACITY (stack full — CTX_STACK_MAX).
/// Example:
///     input::context_push("editor");   // ... UI mode ...
///     input::context_pop();
fn context_push(ctx: const u8[:]) -> i32 {
    ensure_stack();
    if ctx.len == 0 || ctx.len > NAME_MAX { return ERR_BAD_ARG; }
    if g_ctx_top + 1 >= CTX_STACK_MAX { return ERR_CAPACITY; }
    g_ctx_top += 1;
    if g_ctx_top < g_ctx.len {
        g_ctx[g_ctx_top].name = name_buf(ctx);
    } else {
        g_ctx.push(CtxEntry { .. });
        g_ctx[g_ctx_top].name = name_buf(ctx);
    }
    return 0;
}

/// Pop the top context. The base `game` is NEVER popped (ERR_BAD_ARG
/// when it would be) — the stack always has a bottom. 0 = ok.
/// Example:
///     input::context_push("editor");
///     input::context_pop();   // back to the base `game`
fn context_pop() -> i32 {
    ensure_stack();
    if g_ctx_top <= 0 { return ERR_BAD_ARG; }
    g_ctx_top -= 1;
    return 0;
}

/// The top context's name (the gating context); false only if the
/// stack could not be seeded (never in practice).
/// Example:
///     let top, ok = input::context_top();
fn context_top() -> u8[..32], bool {
    ensure_stack();
    if g_ctx_top < 0 || g_ctx_top >= g_ctx.len { return "", false; }
    return g_ctx[g_ctx_top].name, true;
}

/// How many contexts are on the stack (base `game` counts as one).
/// Example:
///     input::context_depth();   // 1 at rest — the base `game`
fn context_depth() -> i64 {
    ensure_stack();
    return g_ctx_top + 1;
}

// private: update()'s gate and add_active()'s conflict rule read it —
// games ask via context_top/action APIs.
/// Whether action `a` is active in the CURRENT (top) context: an
/// action with no contexts is active everywhere (the "global" rule —
/// pause menus etc.); otherwise the top must be one of its contexts.
/// Read by `update` (the gate) and by the conflict rule (disjointness).
fn ctx_active(a: u32) -> bool {
    if context_count(a) == 0 { return true; }
    let top, ok = context_top();
    if !ok { return false; }
    var i: i64 = 0;
    while i < g_actx.len {
        if g_actx[i].used && g_actx[i].action == a
                && name_eq(g_actx[i].name, top) {
            return true;
        }
        i += 1;
    }
    return false;
}

// private: add_active()'s conflict rule — mapping-set semantics ship
// through bind/bind_default.
/// Whether two actions' context sets can NEVER both be active: both
/// non-empty and sharing no name. Disjoint sets mean one raw input may
/// serve both (mapping sets — R-INP-4's "the same physical key means
/// different things per context"); an empty set is "always active" and
/// conflicts with everything (no ambiguity escape).
fn ctx_disjoint(x: u32, y: u32) -> bool {
    if context_count(x) == 0 || context_count(y) == 0 { return false; }
    var i: i64 = 0;
    while i < g_actx.len {
        if g_actx[i].used && g_actx[i].action == x {
            var k: i64 = 0;
            while k < g_actx.len {
                if g_actx[k].used && g_actx[k].action == y
                        && name_eq(g_actx[k].name, g_actx[i].name) {
                    return false; // a shared context: both could be active
                }
                k += 1;
            }
        }
        i += 1;
    }
    return true;
}

// --- bindings -------------------------------------------------------------------

// private: add_active()/bind_default() call it on a rejected bind.
/// Log the conflict that rejected a bind: which raw input, which
/// action holds it and which wanted it — the message names all three
/// (R-INP-3's "rejected with a message").
fn log_conflict(holder: Binding, a: u32, src: i32, code: i32, mods: i32) {
    var m: u8[>..] = [];
    format(m, "bind conflict: ", src_name(src), " ", code);
    if mods != 0 { format(m, " (mods ", mods, ")"); }
    format(m, " is bound to '");
    var hi = holder.action as i64 - 1;
    if hi >= 0 && hi < g_defs.len {
        var s = g_defs[hi].name;
        var k: i64 = 0;
        while k < s.len { m.push(s[k]); k += 1; }
    }
    format(m, "' — unbind it first (wanted: ");
    var wi = a as i64 - 1;
    if wi >= 0 && wi < g_defs.len {
        var w = g_defs[wi].name;
        var k: i64 = 0;
        while k < w.len { m.push(w[k]); k += 1; }
    }
    format(m, ")");
    engine::log(m, engine::LOG_WARN, "input");
}

// private: bind/bind_default store through it — games call those.
/// Add a binding to the ACTIVE set: idempotent for the exact same row;
/// ERR_CONFLICT (with a logged message) when the same (src, code, mods)
/// is bound to a DIFFERENT action whose contexts OVERLAP (or when
/// either action is context-free — "always active" leaves no room for
/// ambiguity) — rebinding an in-use key is unbind-then-bind, which is
/// the flow the editor panel drives. Mapping sets (R-INP-4): actions
/// with DISJOINT contexts may share one raw input (they can never both
/// be active). Overlapping-but-different masks on one key (W and
/// W+Shift) are allowed: they are different raw inputs.
fn add_active(a: u32, src: i32, code: i32, mods: i32) -> i32 {
    var i: i64 = 0;
    while i < g_bindings.len {
        let b = g_bindings[i];
        if b.used && b.src == src && b.code == code && b.mods == mods {
            if b.action == a { return 0; } // idempotent
            if ctx_disjoint(b.action, a) { break; } // mapping sets: ok
            log_conflict(b, a, src, code, mods);
            return ERR_CONFLICT;
        }
        i += 1;
    }
    var slot: i64 = -1;
    i = 0;
    while i < g_bindings.len {
        if !g_bindings[i].used { slot = i; break; }
        i += 1;
    }
    if slot < 0 {
        if g_bindings.len >= BIND_MAX { return ERR_CAPACITY; }
        slot = g_bindings.len;
        g_bindings.push(Binding { .. });
    }
    g_bindings[slot].action = a;
    g_bindings[slot].src = src;
    g_bindings[slot].code = code;
    g_bindings[slot].mods = mods;
    g_bindings[slot].used = true;
    return 0;
}

/// Bind raw input to an action: `src` (SRC_KEY/SRC_MOUSE/SRC_CURSOR/
/// SRC_SCROLL), `code` (key/button code, or COMP_X/COMP_Y) and the
/// required modifier mask (0 = any). Identical re-binds are a no-op
/// (they would double-count continuous values); a raw input already
/// bound to ANOTHER action with OVERLAPPING contexts is rejected with
/// ERR_CONFLICT + a logged message naming the holder (rebind = unbind
/// first); actions with DISJOINT contexts may share one input (mapping
/// sets, R-INP-4). 0 = ok; ERR_BAD_ARG (unknown action / bad source) /
/// ERR_CAPACITY (table full).
/// Example:
///     let fire = input::action_define("fire", false);
///     let sprint = input::action_define("sprint", false);
///     input::bind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0);
///     input::bind(sprint, input::SRC_KEY, input::KEY_LEFT_SHIFT, 0);
fn bind(a: u32, src: i32, code: i32, mods: i32 = 0) -> i32 {
    let idx = a as i64 - 1;
    if idx < 0 || idx >= g_defs.len || !g_defs[idx].used { return ERR_BAD_ARG; }
    if !src_valid(src, code) { return ERR_BAD_ARG; }
    return add_active(a, src, code, mods);
}

/// Remove a binding (idempotent — removing what is not there is ok).
/// ERR_BAD_ARG only for a malformed source; the action handle is not
/// validated (an action whose binding this removes may itself be gone
/// on a future reset-to-defaults path).
/// Example:
///     let fire = input::action_define("fire", false);
///     input::bind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0);
///     input::unbind(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0);
fn unbind(a: u32, src: i32, code: i32, mods: i32 = 0) -> i32 {
    if src == SRC_KEY && !(code >= 0 && code < KEY_CODE_MAX as i32) {
        return ERR_BAD_ARG;
    }
    if src == SRC_MOUSE && !(code >= 0 && code < MOUSE_CODE_MAX as i32) {
        return ERR_BAD_ARG;
    }
    if (src == SRC_CURSOR || src == SRC_SCROLL)
            && !(code == COMP_X || code == COMP_Y) {
        return ERR_BAD_ARG;
    }
    if src < SRC_KEY || src > SRC_SCROLL { return ERR_BAD_ARG; }
    var i: i64 = 0;
    while i < g_bindings.len {
        if g_bindings[i].used
                && g_bindings[i].action == a
                && g_bindings[i].src == src
                && g_bindings[i].code == code
                && g_bindings[i].mods == mods {
            g_bindings[i].used = false;
        }
        i += 1;
    }
    return 0;
}

/// How many ACTIVE bindings the action `a` carries (0 for a bad
/// handle — the table's enumeration is the editor's keybinding
/// panel's read surface, M6-T13/R-EDIT-12; handles are per-run like
/// action_define's).
/// Example:
///     let fire = input::action_define("fire", false);
///     input::bind(fire, input::SRC_KEY, input::KEY_F, 0);
///     input::binding_count(fire);   // 1
fn binding_count(a: u32) -> i64 {
    let idx = a as i64 - 1;
    if idx < 0 || idx >= g_defs.len || !g_defs[idx].used { return 0; }
    var n: i64 = 0;
    var i: i64 = 0;
    while i < g_bindings.len {
        if g_bindings[i].used && g_bindings[i].action == a { n += 1; }
        i += 1;
    }
    return n;
}

/// The action's `i`-th active binding (table order — the slot's
/// insertion sequence); false for a bad handle or an out-of-range
/// index. The editor's keybinding panel lists them per action
/// (M6-T13, R-EDIT-12).
/// Example:
///     let fire = input::action_define("fire", false);
///     let b, ok = input::binding_at(fire, 0);
fn binding_at(a: u32, i: i64) -> Binding, bool {
    let idx = a as i64 - 1;
    if idx < 0 || idx >= g_defs.len || !g_defs[idx].used {
        return Binding { .. }, false;
    }
    if i < 0 { return Binding { .. }, false; }
    var n: i64 = 0;
    var k: i64 = 0;
    while k < g_bindings.len {
        if g_bindings[k].used && g_bindings[k].action == a {
            if n == i { return g_bindings[k], true; }
            n += 1;
        }
        k += 1;
    }
    return Binding { .. }, false;
}

// --- rebinding & persistence (M5-T5 — R-INP-3) ------------------------------------

/// Register a game DEFAULT binding: active immediately AND remembered
/// for `reset_to_defaults`. Conflict-checked against the active set
/// (a default must not stomp a user binding — ERR_CONFLICT + logged
/// message), idempotent for the exact same row. Games call this at
/// startup, right after `action_define`.
/// Example:
///     let fire = input::action_define("fire", false);
///     input::bind_default(fire, input::SRC_MOUSE, input::MOUSE_LEFT, 0);
fn bind_default(a: u32, src: i32, code: i32, mods: i32 = 0) -> i32 {
    let idx = a as i64 - 1;
    if idx < 0 || idx >= g_defs.len || !g_defs[idx].used { return ERR_BAD_ARG; }
    if !src_valid(src, code) { return ERR_BAD_ARG; }
    // Idempotent: this default is already registered.
    var i: i64 = 0;
    while i < g_defaults.len {
        let d = g_defaults[i];
        if d.used && d.action == a && d.src == src
                && d.code == code && d.mods == mods {
            return 0;
        }
        i += 1;
    }
    // Capacity BEFORE touching the active set (a failed default must
    // leave no trace).
    var slot: i64 = -1;
    i = 0;
    while i < g_defaults.len {
        if !g_defaults[i].used { slot = i; break; }
        i += 1;
    }
    if slot < 0 {
        if g_defaults.len >= BIND_MAX { return ERR_CAPACITY; }
        slot = g_defaults.len;
    }
    let c = add_active(a, src, code, mods);
    if c != 0 { return c; }
    g_defaults.push(Binding { .. });
    g_defaults[slot].action = a;
    g_defaults[slot].src = src;
    g_defaults[slot].code = code;
    g_defaults[slot].mods = mods;
    g_defaults[slot].used = true;
    return 0;
}

/// Restore the active binding set to exactly the registered defaults
/// ("reset to defaults", R-INP-3): user bindings die, defaults the
/// user unbound come back. The defaults table itself is never touched
/// by bind/unbind/save/load, so this is always available.
/// Example:
///     let fire = input::action_define("fire", false);
///     input::bind_default(fire, input::SRC_KEY, input::KEY_F, 0);
///     input::unbind(fire, input::SRC_KEY, input::KEY_F, 0);
///     input::reset_to_defaults();   // F is fire again
fn reset_to_defaults() {
    g_bindings = [];
    var i: i64 = 0;
    while i < g_defaults.len {
        if g_defaults[i].used { g_bindings.push(g_defaults[i]); }
        i += 1;
    }
}

/// Write the ACTIVE binding set to `path` as versioned, human-readable
/// JSON (one binding per line, actions by NAME — handles are per-run).
/// Atomic (temp + rename), so a crash mid-write cannot corrupt the
/// user's bindings. Create the parent directory first (os::make_dir);
/// `bindings_path` builds the conventional location. 0 = ok,
/// ERR_IO on a write failure (logged).
/// Example:
///     let code = input::save_bindings(input::bindings_path("mygame"));
fn save_bindings(path: const u8[:]) -> i32 {
    var out: u8[>..] = [];
    format(out, "{\n  \"version\": ", BINDINGS_VERSION, ",\n  \"bindings\": [");
    var rows: i64 = 0;
    var i:    i64 = 0;
    while i < g_bindings.len {
        let b = g_bindings[i];
        if b.used {
            let hi = b.action as i64 - 1;
            if hi >= 0 && hi < g_defs.len && g_defs[hi].used {
                if rows > 0 { format(out, ","); }
                rows += 1;
                format(out, "\n    { \"action\": \"");
                engine::json_escape(out, g_defs[hi].name);
                format(out, "\", \"src\": \"", src_name(b.src),
                        "\", \"code\": ", b.code, ", \"mods\": ", b.mods, " }");
            }
        }
        i += 1;
    }
    if rows > 0 { format(out, "\n  "); }
    format(out, "]\n}\n");
    if !write_file_atomic(path, out) {
        engine::log(str("bindings: cannot write ", path), engine::LOG_ERROR, "input");
        return ERR_IO;
    }
    return 0;
}

// private: bindings_load resolves each row through it — games call
// bindings_load.
/// One row of a bindings file: resolve + validate. 0 = applied,
/// 1 = skipped (unknown action or malformed row — the caller counts;
/// a file from another build stays loadable for the rest).
fn load_row(row: json::Node&) -> i32 {
    let an, aok = json::as_string(json::member(row, "action"));
    if !aok { return 1; }
    let a = action_by_name(an);
    if a == 0 { return 1; } // unknown action: not this build's name
    let sn, sok = json::as_string(json::member(row, "src"));
    if !sok { return 1; }
    let src = src_from_name(sn);
    if src < 0 { return 1; }
    let cv, cok = json::as_i64(json::member(row, "code"));
    if !cok || cv < 0 || cv > 65535 { return 1; }
    let code = cv as i32;
    if !src_valid(src, code) { return 1; }
    var mods: i32 = 0;
    let mv, mok = json::as_i64(json::member(row, "mods"));
    if mok {
        if mv < 0 || mv > 65535 { return 1; }
        mods = mv as i32;
    }
    // mods missing or non-integer reads as 0 (documented leniency).
    return add_active(a, src, code, mods);
}

/// Load bindings from `path`, REPLACING the active set (the defaults
/// table is untouched — `reset_to_defaults` still knows the pristine
/// set). A missing file is a no-op success (first run — the user has
/// not saved yet). Typed failures, nothing applied: ERR_IO (exists but
/// unreadable), ERR_FORMAT (malformed JSON / no bindings array),
/// ERR_VERSION (a version this build does not know — the scene-v4
/// policy). Rows naming unknown actions or malformed are skipped with
/// a warning; rows conflicting inside the file are rejected by
/// add_active (logged). 0 = ok.
/// Example:
///     input::load_bindings(input::bindings_path("mygame"));
fn load_bindings(path: const u8[:]) -> i32 {
    if !file_exists(path) { return 0; } // first run: nothing saved
    var text: u8[>..] = [];
    if !read_file(path, text) {
        engine::log(str("bindings: cannot read ", path), engine::LOG_ERROR, "input");
        return ERR_IO;
    }
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    guard root else {
        engine::log(str("bindings: malformed (", path, "): ", err),
                    engine::LOG_WARN, "input");
        return ERR_FORMAT;
    }
    let ver, vok = json::as_i64(json::member(root, "version"));
    if !vok || ver != BINDINGS_VERSION {
        engine::log(str("bindings: version ", ver, " not understood (this build speaks v",
                        BINDINGS_VERSION, ")"), engine::LOG_WARN, "input");
        return ERR_VERSION;
    }
    let bn = json::member(root, "bindings");
    guard bn else {
        engine::log(str("bindings: no \"bindings\" array (", path, ")"),
                    engine::LOG_WARN, "input");
        return ERR_FORMAT;
    }
    match bn.val {
        Arr => {},
        _ => {
            engine::log(str("bindings: \"bindings\" is not an array (", path, ")"),
                        engine::LOG_WARN, "input");
            return ERR_FORMAT;
        },
    }
    // Replace the active set; per-row failures skip, never abort.
    g_bindings = [];
    var skipped: i64 = 0;
    json::each(bn) { row => {
        if load_row(row) != 0 { skipped += 1; }
    }; }
    if skipped > 0 {
        engine::log(str("bindings: ", skipped, " row(s) skipped (unknown action / malformed)"),
                    engine::LOG_WARN, "input");
    }
    return 0;
}

/// The conventional per-profile location: $XDG_CONFIG_HOME or
/// $HOME/.config, then /<game>/bindings.json. Empty when the home
/// cannot be resolved (no env) — the caller falls back or skips
/// persistence. The parent directory may not exist yet (os::make_dir
/// before saving).
/// Example:
///     let p = input::bindings_path("mygame");
fn bindings_path(game: const u8[:]) -> u8[>..] {
    var base: u8[>..] = [];
    var ok = env("XDG_CONFIG_HOME", base);
    if !ok || base.len == 0 {
        base = [];
        ok = env("HOME", base);
        if !ok || base.len == 0 { return []; }
        format(base, "/.config");
    }
    format(base, "/", game, "/bindings.json");
    return base;
}

// --- capture-next-input (M5-T5 — the editor's rebind UX) --------------------------

/// Arm the capture: the NEXT key/mouse press is swallowed (it does not
/// fire its action) and recorded for `capture_take`. Arming discards
/// any pending result. The editor panel drives: arm -> wait for the
/// take -> unbind the old holder -> bind the new.
/// Example:
///     input::capture_arm();
///     // ... the next press lands in capture_take ...
///     input::capture_cancel();   // or never mind
fn capture_arm() {
    g_cap_armed = true;
    g_cap_have = false;
}

/// Disarm without capturing (a pending result is discarded too).
/// Example:
///     input::capture_arm();
///     input::capture_cancel();   // nothing captured, not armed
fn capture_cancel() {
    g_cap_armed = false;
    g_cap_have = false;
}

/// Whether a capture is armed.
/// Example:
///     input::capture_arm();
///     let armed = input::capture_armed();   // true
///     input::capture_cancel();
fn capture_armed() -> bool {
    return g_cap_armed;
}

/// Collect the captured input — once; false while nothing was captured.
/// The release of a captured press still passes through the normal
/// path (a documented one-frame artifact: a stray `released` edge on
/// whatever the key was bound to).
/// Example:
///     let a = input::action_define("fire", false);
///     let cap, ok = input::capture_take();
///     if ok { input::bind(a, cap.src, cap.code, cap.mods); }
fn capture_take() -> Capture, bool {
    if g_cap_have {
        g_cap_have = false;
        return g_cap, true;
    }
    return Capture { .. }, false;
}

// --- the frame ------------------------------------------------------------------

/// Fold one decoded engine event into the edge latches and
/// accumulators (R-INP-1: the engine's events ARE the normalized raw
/// input). Out-of-range codes are ignored. Char/Resized/Closed/Unknown
/// events are not action input and pass through untouched.
/// Example (tests drive synthetic sequences):
///     input::feed(engine::Event.Key { key: input::KEY_W,
///                                     action: input::ACT_PRESS, mods: 0 });
fn feed(ev: engine::Event) {
    ensure_tables();
    match ev {
        Key k => {
            // Capture-next-input (M5-T5): the armed press is recorded
            // and SWALLOWED — it does not latch, so it cannot fire its
            // action. Its release still passes through (the documented
            // one-frame artifact).
            if k.action == ACT_PRESS && g_cap_armed {
                g_cap_armed = false;
                g_cap_have = true;
                g_cap.src = SRC_KEY;
                g_cap.code = k.key;
                g_cap.mods = k.mods;
            } else {
                let i = k.key as i64;
                if i >= 0 && i < KEY_CODE_MAX {
                    if k.action == ACT_PRESS {
                        g_key_down[i] = true;
                        g_key_pressed[i] = true; // repeat never re-latches
                        g_key_mods[i] = k.mods;
                    } else {
                        if k.action == ACT_RELEASE {
                            g_key_down[i] = false;
                            g_key_released[i] = true;
                        }
                        // ACT_REPEAT: physical state unchanged, no new edge.
                    }
                }
            }
        },
        MouseButton b => {
            if b.action == ACT_PRESS && g_cap_armed {
                g_cap_armed = false;
                g_cap_have = true;
                g_cap.src = SRC_MOUSE;
                g_cap.code = b.button;
                g_cap.mods = b.mods;
            } else {
                let i = b.button as i64;
                if i >= 0 && i < MOUSE_CODE_MAX {
                    if b.action == ACT_PRESS {
                        g_mouse_down[i] = true;
                        g_mouse_pressed[i] = true;
                        g_mouse_mods[i] = b.mods;
                    } else {
                        if b.action == ACT_RELEASE {
                            g_mouse_down[i] = false;
                            g_mouse_released[i] = true;
                        }
                    }
                }
            }
        },
        Cursor c => {
            // The shim reports absolute positions; the delta is this
            // module's job (the first event ever only baselines).
            if g_cursor_valid {
                g_cursor_dx = g_cursor_dx + (c.x - g_cursor_last_x);
                g_cursor_dy = g_cursor_dy + (c.y - g_cursor_last_y);
            }
            g_cursor_last_x = c.x;
            g_cursor_last_y = c.y;
            g_cursor_valid = true;
        },
        Scroll s => {
            g_scroll_x = g_scroll_x + s.x;
            g_scroll_y = g_scroll_y + s.y;
        },
        _ => {},
    }
}

/// Fold a whole event snapshot (what pump leaves on the window).
/// Example:
///     var w = engine::window();
///     engine::pump(w);
///     input::feed_all(w.events);
fn feed_all(evs: engine::Event[:]) {
    var i: i64 = 0;
    while i < evs.len {
        feed(evs[i]);
        i += 1;
    }
}

/// The runtime frame path: drain the shim through engine::pump (decode
/// into w.events) and fold the snapshot in. `update` still computes
/// the states — one pump, one update, then query (R-INP-7).
/// Example:
///     var w = engine::window();
///     engine::pump(w);              // (or this)
///     input::pump(w);
///     input::update();
fn pump(w: engine::Window&) {
    engine::pump(w);
    feed_all(w.events);
}

/// Compute the per-frame action snapshot from the latches and
/// accumulators, then CONSUME both (they are frame-scoped — a second
/// update with no new events clears the edges; physical `held` and the
/// digital value persist because the down state does). Call once per
/// frame, after pump/feed, before any query. The context gate (M5-T6)
/// is read here: only the bindings active in the TOP context scatter.
/// Example:
///     var w = engine::window();
///     input::pump(w);
///     input::update();
///     let st, ok = input::action_state("fire");
fn update() {
    ensure_tables();
    // Zero the snapshot (all defined actions; the states are parallel
    // to g_defs).
    var i: i64 = 0;
    while i < g_states.len {
        g_states[i] = ActionState { .. };
        i += 1;
    }
    // Scatter the bindings into the snapshot. The context gate (M5-T6)
    // is read HERE: a push/pop between updates takes effect with this
    // snapshot, mid-frame switches never disturb the frame in flight
    // (R-INP-7). Inactive actions contribute nothing — no edges, no
    // held, no value (the digital pass below reads `held`).
    var b: i64 = 0;
    while b < g_bindings.len {
        let bd = g_bindings[b]; // a copy — the table is only read here
        if bd.used && ctx_active(bd.action) {
            let idx = bd.action as i64 - 1;
            if idx >= 0 && idx < g_defs.len && g_defs[idx].used {
                if bd.src == SRC_KEY {
                    let ci = bd.code as i64;
                    if g_key_down[ci] { g_states[idx].held = true; }
                    if g_key_pressed[ci]
                            && mods_ok(g_key_mods[ci], bd.mods) {
                        g_states[idx].pressed = true;
                    }
                    if g_key_released[ci]
                            && mods_ok(g_key_mods[ci], bd.mods) {
                        g_states[idx].released = true;
                    }
                } else {
                    if bd.src == SRC_MOUSE {
                        let ci = bd.code as i64;
                        if g_mouse_down[ci] { g_states[idx].held = true; }
                        if g_mouse_pressed[ci]
                                && mods_ok(g_mouse_mods[ci], bd.mods) {
                            g_states[idx].pressed = true;
                        }
                        if g_mouse_released[ci]
                                && mods_ok(g_mouse_mods[ci], bd.mods) {
                            g_states[idx].released = true;
                        }
                    } else {
                        // Continuous sources feed `value` — but only for
                        // axis actions (the flag is the contract).
                        if g_defs[idx].axis {
                            if bd.src == SRC_CURSOR {
                                if bd.code == COMP_X {
                                    g_states[idx].value =
                                        g_states[idx].value + g_cursor_dx;
                                } else {
                                    g_states[idx].value =
                                        g_states[idx].value + g_cursor_dy;
                                }
                            } else {
                                if bd.code == COMP_X {
                                    g_states[idx].value =
                                        g_states[idx].value + g_scroll_x;
                                } else {
                                    g_states[idx].value =
                                        g_states[idx].value + g_scroll_y;
                                }
                            }
                        }
                    }
                }
            }
        }
        b += 1;
    }
    // The digital contribution: 1.0 while held (one, whatever the
    // binding count).
    i = 0;
    while i < g_states.len {
        if g_states[i].held {
            g_states[i].value = g_states[i].value + 1.0;
        }
        i += 1;
    }
    consume_edges();
}

// private: update() drains the latches at frame end — games call
// update.
/// Clear the frame-scoped latches and accumulators (the down states,
/// the mods memory and the cursor baseline persist — they are
/// physical, not edges).
fn consume_edges() {
    var i: i64 = 0;
    while i < g_key_pressed.len {
        g_key_pressed[i] = false;
        g_key_released[i] = false;
        i += 1;
    }
    i = 0;
    while i < g_mouse_pressed.len {
        g_mouse_pressed[i] = false;
        g_mouse_released[i] = false;
        i += 1;
    }
    g_cursor_dx = 0.0;
    g_cursor_dy = 0.0;
    g_scroll_x = 0.0;
    g_scroll_y = 0.0;
}

/// Re-baseline the cursor delta tracking (call across capture-mode
/// switches: the next cursor event reports delta 0 instead of a jump).
/// Accumulated deltas of the current frame are kept.
/// Example:
///     input::cursor_reset();   // after grabbing/exiting mouse capture
fn cursor_reset() {
    g_cursor_valid = false;
}

/// Wipe everything — definitions, bindings, contexts, states, latches,
/// accumulators, the defaults table and any armed capture (the context
/// stack is re-seeded with the base `game` — it is never empty). Tests
/// start from this; the engine calls it on shutdown (M5-T9 wires the
/// lifecycle).
/// Example:
///     input::reset();   // the test-suite start state
fn reset() {
    g_defs = [];
    g_states = [];
    g_bindings = [];
    g_actx = [];
    g_defaults = [];
    g_ctx = [];
    g_ctx_top = -1;
    ensure_stack(); // re-seed the base `game` (M5-T6)
    g_cap_armed = false;
    g_cap_have = false;
    g_cap = Capture { .. };
    g_key_down = [];
    g_key_pressed = [];
    g_key_released = [];
    g_key_mods = [];
    g_mouse_down = [];
    g_mouse_pressed = [];
    g_mouse_released = [];
    g_mouse_mods = [];
    g_cursor_dx = 0.0;
    g_cursor_dy = 0.0;
    g_cursor_last_x = 0.0;
    g_cursor_last_y = 0.0;
    g_cursor_valid = false;
    g_scroll_x = 0.0;
    g_scroll_y = 0.0;
}

// --- queries (read the one snapshot — R-INP-7) ------------------------------------

/// The action's per-frame state; false for an unknown name. Stable
/// for the whole frame after `update` — any number of systems may read
/// it, and reading never changes it.
/// Example:
///     var fired = false;
///     let st, ok = input::action_state("move_forward");
///     if ok && st.pressed { fired = true; }
fn action_state(name: const u8[:]) -> ActionState, bool {
    let a = action_by_name(name);
    if a == 0 { return ActionState { .. }, false; }
    return g_states[a as i64 - 1], true;
}

/// Run the block when `name`'s action pressed this frame (the action
/// is unknown -> the block never runs; no crash). The DESIGN §5.1
/// sketch made real:
/// Example:
///     var shots = 0;
///     input::when_pressed("fire") { shots += 1; };
fn when_pressed<F>(name: const u8[:]) {
    let a = action_by_name(name);
    if a != 0 && g_states[a as i64 - 1].pressed { F(); }
}

/// Run the block while `name`'s action is held (any bound digital
/// source down).
/// Example:
///     var steps = 0;
///     input::when_held("move_forward") { steps += 1; };
fn when_held<F>(name: const u8[:]) {
    let a = action_by_name(name);
    if a != 0 && g_states[a as i64 - 1].held { F(); }
}

// --- Gamepads (M8-T5, R-INP-6) ---------------------------------------------------
//
// Standard-mapping gamepads (GLFW's glfwGetGamepadState layout — the
// Xbox-style convention: 6 axes LX LY LT RX RY RT, 15 buttons A..dpad-
// right), polled from the shim's backend-agnostic device table through
// engine.goose's platform primitives. Hot-plug events arrive as
// Event.GamepadConnected / GamepadDisconnected through the window's event
// snapshot (engine::pump folds the global gamepad ring in) — match them
// like any other event; feed() passes them through (they are lifecycle,
// not action input).
//
// Granularity: raw polled state + mapping/deadzone helpers. Action
// bindings for gamepad sources (a SRC_GAMEPAD) are a follow-up: the
// binding system's edge latches are event-driven, and analog buttons need
// the polled state folded into update() instead (v1.1 — R-INP-6's text
// asks for mapping, deadzones, the vibration hook and hot-plug events,
// all of which are here).

// Standard-mapping axes (GLFW_GAMEPAD_AXIS_* — the Xbox-style layout).
const GP_AXIS_LX: i32 = 0;  // left stick x
const GP_AXIS_LY: i32 = 1;  // left stick y
const GP_AXIS_LT: i32 = 2;  // left trigger
const GP_AXIS_RX: i32 = 3;  // right stick x
const GP_AXIS_RY: i32 = 4;  // right stick y
const GP_AXIS_RT: i32 = 5;  // right trigger

// Standard-mapping buttons (GLFW_GAMEPAD_BUTTON_* — Xbox-style names).
const GP_BTN_A: i32 = 0;
const GP_BTN_B: i32 = 1;
const GP_BTN_X: i32 = 2;
const GP_BTN_Y: i32 = 3;
const GP_BTN_LB: i32 = 4;
const GP_BTN_RB: i32 = 5;
const GP_BTN_BACK: i32 = 6;
const GP_BTN_START: i32 = 7;
const GP_BTN_GUIDE: i32 = 8;
const GP_BTN_L3: i32 = 9;    // left stick click
const GP_BTN_R3: i32 = 10;   // right stick click
const GP_BTN_DPAD_UP: i32 = 11;
const GP_BTN_DPAD_DOWN: i32 = 12;
const GP_BTN_DPAD_LEFT: i32 = 13;
const GP_BTN_DPAD_RIGHT: i32 = 14;

// Device slots (the shim's ENG_GAMEPAD_MAX).
const GP_MAX: i32 = 4;

/// One gamepad's polled state (gamepad_state): presence + the raw
/// standard-mapping axes/buttons. buttons are 0/1 (pressed).
struct GamepadState {
    present: bool = false,
    axes:    f32[6]  = [0.0; 6],
    buttons: i32[15] = [0; 15],
}

/// A stick's deadzone-corrected output (gamepad_stick).
struct GamepadStick {
    x: f32 = 0.0,
    y: f32 = 0.0,
}

/// Poll `slot`'s gamepad state. An absent or bad slot reads as not
/// present with zeroed state — absence is a state, not an error, so the
/// query never fails.
/// Example:
///     let st = input::gamepad_state(0);
///     let jump_pressed = st.present && st.buttons[input::GP_BTN_A] != 0;
fn gamepad_state(slot: i32) -> GamepadState {
    let r = engine::gamepad_raw(slot);
    var st = GamepadState {
        present: r.present != 0,
        axes: r.axes,
        buttons: r.buttons,
    };
    return st;
}

/// Radial stick deadzone (the standard gamepad shape): magnitude <= dz
/// -> (0, 0) (stick drift and the resting notch); above -> direction
/// preserved, magnitude rescaled from [dz, 1] to [0, 1] so the stick's
/// full throw still reaches full output. dz is clamped to [0, 0.99];
/// typical 0.25.
/// Example:
///     let st = input::gamepad_state(0);
///     let s = input::gamepad_stick(
///         st.axes[input::GP_AXIS_LX], st.axes[input::GP_AXIS_LY], 0.25);
fn gamepad_stick(lx: f32, ly: f32, dz: f32) -> GamepadStick {
    var d = dz;
    if d < 0.0 { d = 0.0; }
    if d > 0.99 { d = 0.99; }
    let len = sqrt(lx * lx + ly * ly);
    if len <= d {
        return GamepadStick { x: 0.0, y: 0.0 };
    }
    let scale = (len - d) / (1.0 - d) / len;
    return GamepadStick { x: lx * scale, y: ly * scale };
}

/// Per-axis deadzone (triggers, or a single axis): |v| <= dz -> 0;
/// above -> sign preserved, magnitude rescaled from [dz, 1] to [0, 1].
/// Same clamping as gamepad_stick.
/// Example:
///     let st = input::gamepad_state(0);
///     let lt = input::gamepad_axis(st.axes[input::GP_AXIS_LT], 0.25);
fn gamepad_axis(v: f32, dz: f32) -> f32 {
    var d = dz;
    if d < 0.0 { d = 0.0; }
    if d > 0.99 { d = 0.99; }
    let a = if v < 0.0 { -v } else { v };
    if a <= d { return 0.0; }
    let s = (a - d) / (1.0 - d);
    return if v < 0.0 { -s } else { s };
}

/// Vibration hook (R-INP-6): the pass-through point to platform haptics.
/// GLFW has no haptics API — a request for a present slot is accepted and
/// dropped there (the seam a haptics-capable backend plugs into). False
/// for a bad or absent slot. weak/strong: 0..1, passed through unclamped.
/// Example:
///     input::gamepad_vibrate(0, 0.0, 0.5);   // strong rumble only
fn gamepad_vibrate(slot: i32, weak: f32, strong: f32) -> bool {
    return engine::gamepad_vibrate(slot, weak, strong);
}

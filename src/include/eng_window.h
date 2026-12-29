// Engine window shim — M0-T1 lifecycle stubs + M0-T4 GLFW window API.
//
// Conventions (DESIGN.md §6.2): eng_ prefix, opaque u64 handles (0 =
// invalid), i32 returns (ENG_OK = 0, negative = error class), errors via
// eng_last_error(). GLFW events never call back into Goose: callbacks
// push into a shim-owned ring per window; Goose drains once per frame
// (M0-T5's input::pump). Main-thread only (engine.build:
// main_thread_only = true) — no locks anywhere here.
#ifndef ENG_WINDOW_H
#define ENG_WINDOW_H

#include "eng_types.h"

#include <stdbool.h>
#include <stdint.h>

// C ABI on both sides: C++ TUs (the ImGui editor shim, src/editor/)
// include this header and must see C linkage — the eng_jolt.h pattern.
// Without the guard a C++ caller's references come out mangled and the
// Goose link fails (M6-T1).
#ifdef __cplusplus
extern "C" {
#endif

// --- Error codes (i32 returns: 0 = ok, negative = error class) ---------------
#define ENG_OK           0
#define ENG_ERR_BAD_ARG  (-2)  // invalid handle or null pointer
#define ENG_ERR_CREATE   (-3)  // window creation failed (see eng_last_error)

// Engine-wide init/shutdown (no-op stubs until subsystems land).
// eng_init returns true on success; false + eng_last_error-style logging
// arrives with the real init (M0-T6).
bool eng_init(void);
void eng_shutdown(void);

// Internal: shims record failure messages here; exposed for cross-file
// use within the native layer only (double underscore = internal).
void eng__set_last_error(const char* msg);

// --- Events -------------------------------------------------------------------

// Event kinds for the shim-owned queue. Field meanings per kind:
//   CLOSE         — window close requested (no other fields)
//   RESIZE        — framebuffer size changed: x = width, y = height
//   KEY           — code = GLFW key, action, mods
//   CHAR          — code = UTF-32 codepoint (text input)
//   MOUSE_BUTTON  — code = GLFW button, action, mods
//   CURSOR        — x, y = cursor position in window coordinates
//   SCROLL        — x, y = scroll deltas
//   GAMEPAD_CONNECT / GAMEPAD_DISCONNECT — gamepad hot-plug (R-INP-6):
//     code = device slot. These ride a GLOBAL ring (devices are global,
//     not per-window) drained by eng_gamepad_poll_events; engine::pump
//     folds them into the window's event snapshot.
// Action: 0 = release, 1 = press, 2 = repeat. Mods: GLFW's bitmask passed
// through (SHIFT/CTRL/ALT/SUPER...). Scancodes are not queued (v1).
typedef enum EngEventKind {
    ENG_EVENT_NONE = 0,
    ENG_EVENT_CLOSE,
    ENG_EVENT_RESIZE,
    ENG_EVENT_KEY,
    ENG_EVENT_CHAR,
    ENG_EVENT_MOUSE_BUTTON,
    ENG_EVENT_CURSOR,
    ENG_EVENT_SCROLL,
    ENG_EVENT_GAMEPAD_CONNECT,
    ENG_EVENT_GAMEPAD_DISCONNECT,
} EngEventKind;

// Flat, fixed-size (24 bytes): no pointers, no padding surprises. The
// Goose-side mirror (M0-T5, platform section of engine.goose: EngEventRaw)
// declares matching fields.
typedef struct EngEvent {
    uint32_t kind;    // EngEventKind
    uint32_t code;    // key / button / codepoint, per kind
    uint32_t action;  // 0 release, 1 press, 2 repeat
    uint32_t mods;    // modifier bitmask
    float x;          // see per-kind table above
    float y;
} EngEvent;

// A Goose `EngEvent[:]` slice arrives at C as { data, len } (packages.md):
// `data` points at `len` writable EngEvent slots. Mirrors the physics
// package's generated *_slice structs — the blessed C->Goose array pattern.
typedef struct { EngEvent* data; int64_t len; } EngEventSlice;

// (EngStr / EngU8Slice — the Goose slice-arrival types — are in
// eng_types.h, included at the top and shared with the other shims.)

// --- Window API ----------------------------------------------------------------

// Create a window. Width/height <= 0 fall back to the R-PLAT-5 default
// (1280x720); an empty title falls back to "engine" (longer titles are
// truncated to 255 bytes). Returns an opaque handle (0 on failure, message
// via eng_last_error). Up to 8 windows (R-PLAT-3).
uint64_t eng_window_create(int32_t width, int32_t height, EngStr title);

// Destroy a window; frees its event queue. Destroying an invalid handle
// (or double-destroying) is a safe no-op.
void eng_window_destroy(uint64_t handle);

// Terminate GLFW once no windows remain (tests call this at exit so ASan
// sees a clean teardown). Safe to call with no windows.
void eng_window_term(void);

// Pump GLFW's event queue and drain queued events into `out` (up to
// out.len), returning how many were drained — or ENG_ERR_BAD_ARG. This is
// the once-per-frame pump (DESIGN.md §6.2: no C->Goose callbacks). Goose
// calls it as `eng_window_poll_events(handle, out: EngEventRaw[:])`, which
// arrives as this { data, len } slice; the caller pre-sizes `out` with the
// capacity it can hold (physics-package pattern).
int32_t eng_window_poll_events(uint64_t handle, EngEventSlice out);

// 1 if the window was asked to close, 0 if not, ENG_ERR_BAD_ARG.
int32_t eng_window_should_close(uint64_t handle);

// Framebuffer size in pixels (0,0-sized windows are legal minimized).
// ENG_OK / ENG_ERR_BAD_ARG; results via out params.
int32_t eng_window_framebuffer_size(uint64_t handle, int32_t* w, int32_t* h);

// Window size in screen coordinates (same error convention).
int32_t eng_window_size(uint64_t handle, int32_t* w, int32_t* h);

// Resize the window (M0-T7: the swapchain test drives scripted resizes).
// ENG_OK / ENG_ERR_BAD_ARG. The GLFW backend calls glfwSetWindowSize (the
// size change surfaces through the framebuffer-size callback -> RESIZE
// event); the stub updates its stored size and queues RESIZE, same as
// eng_window_inject_resize.
int32_t eng_window_resize(uint64_t handle, int32_t width, int32_t height);

// The backend's native window object as void* (M0-T7): the GLFW backend
// returns the GLFWwindow* (eng_vk casts it back for glfwCreateWindowSurface);
// the headless stub returns NULL (no native window exists). Never call
// through the result unless you know which backend is linked.
void* eng_window_native(uint64_t handle);

void eng_window_set_title(uint64_t handle, const char* title);

// Min/max size limits; -1 means "no limit" (GLFW_DONT_CARE).
void eng_window_set_size_limits(uint64_t handle,
                                int32_t min_w, int32_t min_h,
                                int32_t max_w, int32_t max_h);

// Desired swap interval (0 = vsync off, 1 = on). Stored on the window and
// applied immediately when its GL context is current (none exists until
// M0-T7's swapchain, so in practice it takes effect from the first swap).
int32_t eng_window_set_vsync(uint64_t handle, int32_t on);
int32_t eng_window_get_vsync(uint64_t handle);

// Cursor capture modes: 0 = normal, 1 = hidden, 2 = hidden + locked to
// the window (first-person look). Set returns ENG_OK/ENG_ERR_BAD_ARG;
// get returns the mode.
int32_t eng_window_set_cursor_mode(uint64_t handle, int32_t mode);
int32_t eng_window_get_cursor_mode(uint64_t handle);

// Test/debug hook (M0-T4): queue a RESIZE event through the same path the
// GLFW framebuffer-size callback uses, so the queue->drain round trip can
// be tested without an X11 window manager resizing the window.
void eng_window_inject_resize(uint64_t handle, int32_t width, int32_t height);

// --- Gamepads (M8-T5, R-INP-6) ---------------------------------------------------
//
// Standard-mapping gamepads (GLFW's glfwGetGamepadState layout — the
// Xbox-style convention: 6 axes LX LY LT RX RY RT, 15 buttons A..dpad-
// right). The device table is backend-agnostic (shared eng_window.c): the
// GLFW backend fills it from glfwGetGamepadState each pump plus the
// joystick connect/disconnect callbacks; the headless stub backend has no
// hardware and changes only through the inject hooks below. Hot-plug
// events ride a global ring (devices are global, not per-window) drained
// by eng_gamepad_poll_events. Main-thread only, like everything here.

#define ENG_GAMEPAD_MAX     4   // device slots (GLFW jids 0..3; extras ignored)
#define ENG_GAMEPAD_AXES    6   // GLFW_GAMEPAD_AXIS_LAST + 1
#define ENG_GAMEPAD_BUTTONS 15  // GLFW_GAMEPAD_BUTTON_LAST + 1

// Full state copy for polling. Fixed size, no pointers (the Goose mirror
// EngGamepadRaw in engine.goose declares matching fields). present:
// 1 = connected, 0 = absent. axes: standard-mapping axis values (-1..1
// sticks, 0..1 triggers); buttons: 0/1 per button.
typedef struct EngGamepadState {
    int32_t present;
    float   axes[ENG_GAMEPAD_AXES];
    int32_t buttons[ENG_GAMEPAD_BUTTONS];
} EngGamepadState;

// Presence of `slot` (0..ENG_GAMEPAD_MAX-1): 1 present, 0 absent,
// ENG_ERR_BAD_ARG for a bad slot.
int32_t eng_gamepad_present(int32_t slot);

// Poll `slot`'s full state into out: ENG_OK, or ENG_ERR_BAD_ARG for a bad
// slot or NULL out (an ABSENT slot is ENG_OK with present = 0 and zeroed
// state — absence is a state, not an error).
int32_t eng_gamepad_state(int32_t slot, EngGamepadState* out);

// Drain queued gamepad hot-plug events (GAMEPAD_CONNECT / GAMEPAD_DISCONNECT
// kinds, code = slot) into out — up to out.len, returning how many were
// drained, or ENG_ERR_BAD_ARG. The global twin of eng_window_poll_events
// (same drop-newest ring rule); engine::pump folds the drain into the
// window's event snapshot.
int32_t eng_gamepad_poll_events(EngEventSlice out);

// Vibration hook (R-INP-6): the pass-through point a haptics-capable
// backend plugs into. GLFW has no haptics API — a request for a present
// slot is accepted (ENG_OK) and dropped there; the hook exists so games
// bind vibration once and a future backend lights it up. ENG_ERR_BAD_ARG
// for a bad or absent slot (weak/strong: 0..1 pass-through, not clamped).
int32_t eng_gamepad_vibrate(int32_t slot, float weak, float strong);

// Test/debug injection (M8-T5 R-INP-6; the eng_window_inject_resize
// precedent): script the device table and hot-plug events without
// hardware. connect/disconnect are TRANSITIONS (idempotent — re-connecting
// a present slot queues nothing); disconnect clears the slot's state.
// axis/button set the polled values directly (bad slots/indices: no-ops).
void eng_gamepad_inject_connect(int32_t slot);
void eng_gamepad_inject_disconnect(int32_t slot);
void eng_gamepad_inject_axis(int32_t slot, int32_t axis, float value);
void eng_gamepad_inject_button(int32_t slot, int32_t button, int32_t pressed);

// Internal (backend -> shared table; double underscore = native-internal):
// the GLFW backend's joystick callback + per-pump poll drive these.
// hotplug is the transition path (sets present + queues the event +
// clears state on disconnect); set_axis/set_button write polled values.
void eng__gamepad_hotplug(int32_t slot, int32_t present);
void eng__gamepad_set_axis(int32_t slot, int32_t axis, float value);
void eng__gamepad_set_button(int32_t slot, int32_t button, int32_t pressed);

// Last error message from any eng_ call (empty string = none). Never NULL.
const char* eng_last_error(void);

// Goose-facing copy of eng_last_error (physics error_into pattern):
// copies up to out.len bytes of the message into out.data and returns the
// full message length (which may exceed out.len — the Goose wrapper
// resizes to what fit). NUL is not written; the message itself is never
// NUL-containing.
int64_t eng_last_error_into(EngU8Slice out);

#ifdef __cplusplus
}
#endif

#endif // ENG_WINDOW_H
// eng_imgui.cpp — the Dear ImGui editor shim (M6-T1, ADR-09).
//
// Hand-rolled extern "C" over the vendored Dear ImGui
// (vendor/imgui/, v1.93.1-docking). See eng_imgui.h for the API
// contract and the frame/input/export lifecycle; the design rationale
// (why neither upstream backend is compiled) is ADR-09.
//
// The GLFW key -> ImGuiKey table below mirrors imgui_impl_glfw.cpp's
// ProcessKey switch (generated + verified against glfw3.h's stable
// enum values; bump rule in vendor/imgui/README.md).

#include "eng_imgui.h"

#include "imgui.h"

#include <cstdio>
#include <cstring>
#include <math.h>
#include <vector>

// --- Context table ------------------------------------------------------------------

#define ENG_IMGUI_MAX_CONTEXTS 4

namespace {

struct EngImguiSlot {
    int32_t used;
    ImGuiContext* ctx;
};

EngImguiSlot g_imgui_ctx[ENG_IMGUI_MAX_CONTEXTS];

// Resolve a 1-based handle to its context, making it current. NULL +
// eng_last_error on a bad handle (the engine's handle convention).
ImGuiContext* eng_imgui_find(uint64_t ctx) {
    if (ctx == 0 || ctx > ENG_IMGUI_MAX_CONTEXTS) {
        eng__set_last_error("invalid imgui context handle");
        return NULL;
    }
    EngImguiSlot* s = &g_imgui_ctx[ctx - 1];
    if (!s->used || s->ctx == NULL) {
        eng__set_last_error("invalid imgui context handle");
        return NULL;
    }
    ImGui::SetCurrentContext(s->ctx);
    return s->ctx;
}

// Copy an EngStr into a bounded NUL-terminated buffer (ImGui's C API
// wants const char* names; the slice is not NUL-terminated). Returns
// false (+ eng_last_error) when empty or over the cap.
bool eng_imgui_cstr(EngStr s, char* out, int64_t cap, const char* what) {
    if (s.data == NULL || s.len <= 0) {
        char msg[96];
        snprintf(msg, sizeof(msg), "imgui: empty %s", what);
        eng__set_last_error(msg);
        return false;
    }
    if (s.len >= cap) {
        char msg[96];
        snprintf(msg, sizeof(msg), "imgui: %s too long (%lld > %lld)",
                 what, (long long)s.len, (long long)cap - 1);
        eng__set_last_error(msg);
        return false;
    }
    memcpy(out, s.data, (size_t)s.len);
    out[s.len] = '\0';
    return true;
}

} // namespace

// GLFW key code -> ImGuiKey — generated from imgui_impl_glfw.cpp's
// ProcessKey switch (v1.93.1-docking) x glfw3.h's GLFW_KEY_* values;
// sorted by code. Bump rule (vendor/imgui/README.md): re-diff the
// backend's switch when ImGui is bumped. Codes are GLFW's stable
// public enum values (the event ring's KEY events carry them).
struct EngImguiKeyMap { int32_t glfw; ImGuiKey key; };
static const EngImguiKeyMap g_imgui_key_map[] = {
    {   32, ImGuiKey_Space           }, // GLFW_KEY_SPACE
    {   39, ImGuiKey_Apostrophe      }, // GLFW_KEY_APOSTROPHE
    {   44, ImGuiKey_Comma           }, // GLFW_KEY_COMMA
    {   45, ImGuiKey_Minus           }, // GLFW_KEY_MINUS
    {   46, ImGuiKey_Period          }, // GLFW_KEY_PERIOD
    {   47, ImGuiKey_Slash           }, // GLFW_KEY_SLASH
    {   48, ImGuiKey_0               }, // GLFW_KEY_0
    {   49, ImGuiKey_1               }, // GLFW_KEY_1
    {   50, ImGuiKey_2               }, // GLFW_KEY_2
    {   51, ImGuiKey_3               }, // GLFW_KEY_3
    {   52, ImGuiKey_4               }, // GLFW_KEY_4
    {   53, ImGuiKey_5               }, // GLFW_KEY_5
    {   54, ImGuiKey_6               }, // GLFW_KEY_6
    {   55, ImGuiKey_7               }, // GLFW_KEY_7
    {   56, ImGuiKey_8               }, // GLFW_KEY_8
    {   57, ImGuiKey_9               }, // GLFW_KEY_9
    {   59, ImGuiKey_Semicolon       }, // GLFW_KEY_SEMICOLON
    {   61, ImGuiKey_Equal           }, // GLFW_KEY_EQUAL
    {   65, ImGuiKey_A               }, // GLFW_KEY_A
    {   66, ImGuiKey_B               }, // GLFW_KEY_B
    {   67, ImGuiKey_C               }, // GLFW_KEY_C
    {   68, ImGuiKey_D               }, // GLFW_KEY_D
    {   69, ImGuiKey_E               }, // GLFW_KEY_E
    {   70, ImGuiKey_F               }, // GLFW_KEY_F
    {   71, ImGuiKey_G               }, // GLFW_KEY_G
    {   72, ImGuiKey_H               }, // GLFW_KEY_H
    {   73, ImGuiKey_I               }, // GLFW_KEY_I
    {   74, ImGuiKey_J               }, // GLFW_KEY_J
    {   75, ImGuiKey_K               }, // GLFW_KEY_K
    {   76, ImGuiKey_L               }, // GLFW_KEY_L
    {   77, ImGuiKey_M               }, // GLFW_KEY_M
    {   78, ImGuiKey_N               }, // GLFW_KEY_N
    {   79, ImGuiKey_O               }, // GLFW_KEY_O
    {   80, ImGuiKey_P               }, // GLFW_KEY_P
    {   81, ImGuiKey_Q               }, // GLFW_KEY_Q
    {   82, ImGuiKey_R               }, // GLFW_KEY_R
    {   83, ImGuiKey_S               }, // GLFW_KEY_S
    {   84, ImGuiKey_T               }, // GLFW_KEY_T
    {   85, ImGuiKey_U               }, // GLFW_KEY_U
    {   86, ImGuiKey_V               }, // GLFW_KEY_V
    {   87, ImGuiKey_W               }, // GLFW_KEY_W
    {   88, ImGuiKey_X               }, // GLFW_KEY_X
    {   89, ImGuiKey_Y               }, // GLFW_KEY_Y
    {   90, ImGuiKey_Z               }, // GLFW_KEY_Z
    {   91, ImGuiKey_LeftBracket     }, // GLFW_KEY_LEFT_BRACKET
    {   92, ImGuiKey_Backslash       }, // GLFW_KEY_BACKSLASH
    {   93, ImGuiKey_RightBracket    }, // GLFW_KEY_RIGHT_BRACKET
    {   96, ImGuiKey_GraveAccent     }, // GLFW_KEY_GRAVE_ACCENT
    {  161, ImGuiKey_Oem102          }, // GLFW_KEY_WORLD_1
    {  162, ImGuiKey_Oem102          }, // GLFW_KEY_WORLD_2
    {  256, ImGuiKey_Escape          }, // GLFW_KEY_ESCAPE
    {  257, ImGuiKey_Enter           }, // GLFW_KEY_ENTER
    {  258, ImGuiKey_Tab             }, // GLFW_KEY_TAB
    {  259, ImGuiKey_Backspace       }, // GLFW_KEY_BACKSPACE
    {  260, ImGuiKey_Insert          }, // GLFW_KEY_INSERT
    {  261, ImGuiKey_Delete          }, // GLFW_KEY_DELETE
    {  262, ImGuiKey_RightArrow      }, // GLFW_KEY_RIGHT
    {  263, ImGuiKey_LeftArrow       }, // GLFW_KEY_LEFT
    {  264, ImGuiKey_DownArrow       }, // GLFW_KEY_DOWN
    {  265, ImGuiKey_UpArrow         }, // GLFW_KEY_UP
    {  266, ImGuiKey_PageUp          }, // GLFW_KEY_PAGE_UP
    {  267, ImGuiKey_PageDown        }, // GLFW_KEY_PAGE_DOWN
    {  268, ImGuiKey_Home            }, // GLFW_KEY_HOME
    {  269, ImGuiKey_End             }, // GLFW_KEY_END
    {  280, ImGuiKey_CapsLock        }, // GLFW_KEY_CAPS_LOCK
    {  281, ImGuiKey_ScrollLock      }, // GLFW_KEY_SCROLL_LOCK
    {  282, ImGuiKey_NumLock         }, // GLFW_KEY_NUM_LOCK
    {  283, ImGuiKey_PrintScreen     }, // GLFW_KEY_PRINT_SCREEN
    {  284, ImGuiKey_Pause           }, // GLFW_KEY_PAUSE
    {  290, ImGuiKey_F1              }, // GLFW_KEY_F1
    {  291, ImGuiKey_F2              }, // GLFW_KEY_F2
    {  292, ImGuiKey_F3              }, // GLFW_KEY_F3
    {  293, ImGuiKey_F4              }, // GLFW_KEY_F4
    {  294, ImGuiKey_F5              }, // GLFW_KEY_F5
    {  295, ImGuiKey_F6              }, // GLFW_KEY_F6
    {  296, ImGuiKey_F7              }, // GLFW_KEY_F7
    {  297, ImGuiKey_F8              }, // GLFW_KEY_F8
    {  298, ImGuiKey_F9              }, // GLFW_KEY_F9
    {  299, ImGuiKey_F10             }, // GLFW_KEY_F10
    {  300, ImGuiKey_F11             }, // GLFW_KEY_F11
    {  301, ImGuiKey_F12             }, // GLFW_KEY_F12
    {  302, ImGuiKey_F13             }, // GLFW_KEY_F13
    {  303, ImGuiKey_F14             }, // GLFW_KEY_F14
    {  304, ImGuiKey_F15             }, // GLFW_KEY_F15
    {  305, ImGuiKey_F16             }, // GLFW_KEY_F16
    {  306, ImGuiKey_F17             }, // GLFW_KEY_F17
    {  307, ImGuiKey_F18             }, // GLFW_KEY_F18
    {  308, ImGuiKey_F19             }, // GLFW_KEY_F19
    {  309, ImGuiKey_F20             }, // GLFW_KEY_F20
    {  310, ImGuiKey_F21             }, // GLFW_KEY_F21
    {  311, ImGuiKey_F22             }, // GLFW_KEY_F22
    {  312, ImGuiKey_F23             }, // GLFW_KEY_F23
    {  313, ImGuiKey_F24             }, // GLFW_KEY_F24
    {  320, ImGuiKey_Keypad0         }, // GLFW_KEY_KP_0
    {  321, ImGuiKey_Keypad1         }, // GLFW_KEY_KP_1
    {  322, ImGuiKey_Keypad2         }, // GLFW_KEY_KP_2
    {  323, ImGuiKey_Keypad3         }, // GLFW_KEY_KP_3
    {  324, ImGuiKey_Keypad4         }, // GLFW_KEY_KP_4
    {  325, ImGuiKey_Keypad5         }, // GLFW_KEY_KP_5
    {  326, ImGuiKey_Keypad6         }, // GLFW_KEY_KP_6
    {  327, ImGuiKey_Keypad7         }, // GLFW_KEY_KP_7
    {  328, ImGuiKey_Keypad8         }, // GLFW_KEY_KP_8
    {  329, ImGuiKey_Keypad9         }, // GLFW_KEY_KP_9
    {  330, ImGuiKey_KeypadDecimal   }, // GLFW_KEY_KP_DECIMAL
    {  331, ImGuiKey_KeypadDivide    }, // GLFW_KEY_KP_DIVIDE
    {  332, ImGuiKey_KeypadMultiply  }, // GLFW_KEY_KP_MULTIPLY
    {  333, ImGuiKey_KeypadSubtract  }, // GLFW_KEY_KP_SUBTRACT
    {  334, ImGuiKey_KeypadAdd       }, // GLFW_KEY_KP_ADD
    {  335, ImGuiKey_KeypadEnter     }, // GLFW_KEY_KP_ENTER
    {  336, ImGuiKey_KeypadEqual     }, // GLFW_KEY_KP_EQUAL
    {  340, ImGuiKey_LeftShift       }, // GLFW_KEY_LEFT_SHIFT
    {  341, ImGuiKey_LeftCtrl        }, // GLFW_KEY_LEFT_CONTROL
    {  342, ImGuiKey_LeftAlt         }, // GLFW_KEY_LEFT_ALT
    {  343, ImGuiKey_LeftSuper       }, // GLFW_KEY_LEFT_SUPER
    {  344, ImGuiKey_RightShift      }, // GLFW_KEY_RIGHT_SHIFT
    {  345, ImGuiKey_RightCtrl       }, // GLFW_KEY_RIGHT_CONTROL
    {  346, ImGuiKey_RightAlt        }, // GLFW_KEY_RIGHT_ALT
    {  347, ImGuiKey_RightSuper      }, // GLFW_KEY_RIGHT_SUPER
    {  348, ImGuiKey_Menu            }, // GLFW_KEY_MENU
};
#define ENG_IMGUI_KEY_MAP_COUNT 119

// The engine's draw path pins these layouts (eng_render.c's
// ENG_IMGUI_VERT_STRIDE + VK_INDEX_TYPE_UINT16; shaders/passes/
// imgui.slang's vertex input). ImGui's defaults; a config that changed
// them (IMGUI_OVERRIDE_DRAWVERT_STRUCT_LAYOUT / ImDrawIdx typedef)
// would desync the GPU-side layout — fail the build instead.
static_assert(sizeof(ImDrawVert) == 20, "ImDrawVert must stay 20 bytes");
static_assert(sizeof(ImDrawIdx) == 2, "ImDrawIdx must stay u16");

// --- Context ------------------------------------------------------------------------

uint64_t eng_imgui_create(void) {
    for (int32_t i = 0; i < ENG_IMGUI_MAX_CONTEXTS; i++) {
        if (g_imgui_ctx[i].used) continue;
        ImGuiContext* ctx = ImGui::CreateContext();
        if (ctx == NULL) {
            eng__set_last_error("imgui: CreateContext failed");
            return 0;
        }
        ImGui::SetCurrentContext(ctx);
        // No imgui.ini: the editor shell owns layout persistence
        // (R-EDIT-13, M6-T2); tests and the stub window must not write
        // files. ImGui's default font (ProggyClean) bakes lazily.
        ImGui::GetIO().IniFilename = NULL;
        g_imgui_ctx[i].used = 1;
        g_imgui_ctx[i].ctx = ctx;
        return (uint64_t)(i + 1);
    }
    eng__set_last_error("imgui context table full (ENG_IMGUI_MAX_CONTEXTS)");
    return 0;
}

void eng_imgui_destroy(uint64_t ctx) {
    if (ctx == 0 || ctx > ENG_IMGUI_MAX_CONTEXTS) return;
    EngImguiSlot* s = &g_imgui_ctx[ctx - 1];
    if (!s->used || s->ctx == NULL) return; // invalid/double-destroy: no-op
    ImGui::SetCurrentContext(s->ctx);
    ImGui::DestroyContext();
    s->used = 0;
    s->ctx = NULL;
}

// --- Frame lifecycle ------------------------------------------------------------------

int32_t eng_imgui_frame_start(uint64_t ctx, int32_t width, int32_t height,
                              float dt) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (width <= 0 || height <= 0) {
        eng__set_last_error("imgui: frame_start needs a positive display size");
        return ENG_ERR_BAD_ARG;
    }
    ImGuiIO& io = ImGui::GetIO();
    io.DisplaySize = ImVec2((float)width, (float)height);
    io.DeltaTime = dt > 0.0f ? dt : 0.0f;
    ImGui::NewFrame();
    return ENG_OK;
}

int32_t eng_imgui_frame_render(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::Render();
    return ENG_OK;
}

int32_t eng_imgui_set_docking(uint64_t ctx, int32_t on) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGuiIO& io = ImGui::GetIO();
    if (on) {
        io.ConfigFlags |= ImGuiConfigFlags_DockingEnable;
    } else {
        io.ConfigFlags &= ~ImGuiConfigFlags_DockingEnable;
    }
    return ENG_OK;
}

int32_t eng_imgui_set_next_window_pos(uint64_t ctx, float x, float y) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::SetNextWindowPos(ImVec2(x, y), ImGuiCond_FirstUseEver);
    return ENG_OK;
}

int32_t eng_imgui_set_next_window_size(uint64_t ctx, float w, float h) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::SetNextWindowSize(ImVec2(w, h), ImGuiCond_FirstUseEver);
    return ENG_OK;
}

// --- Input feed ------------------------------------------------------------------------

int32_t eng_imgui_mouse_pos(uint64_t ctx, float x, float y) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::GetIO().AddMousePosEvent(x, y);
    return ENG_OK;
}

int32_t eng_imgui_mouse_button(uint64_t ctx, int32_t button, int32_t down) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    // GLFW's button indices line up with ImGuiMouseButton's (0 left,
    // 1 right, 2 middle); anything past ImGui's set is ignored (the
    // ring can carry GLFW's full button range).
    if (button < 0 || button >= ImGuiMouseButton_COUNT) return ENG_OK;
    ImGui::GetIO().AddMouseButtonEvent(button, down != 0);
    return ENG_OK;
}

int32_t eng_imgui_key(uint64_t ctx, int32_t glfw_key, int32_t down) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    for (int32_t i = 0; i < ENG_IMGUI_KEY_MAP_COUNT; i++) {
        if (g_imgui_key_map[i].glfw == glfw_key) {
            ImGui::GetIO().AddKeyEvent(g_imgui_key_map[i].key, down != 0);
            return ENG_OK;
        }
    }
    // Unmapped GLFW key: ignored, not an error (the ring carries every
    // GLFW key; ImGui knows the mapped subset — eng_imgui.h).
    return ENG_OK;
}

int32_t eng_imgui_char(uint64_t ctx, int32_t codepoint) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    // AddInputCharacter takes the full codepoint; out-of-Unicode
    // values are ignored like unknown keys (input robustness: a
    // garbage event must not fail the frame).
    if (codepoint < 0 || codepoint > 0x10FFFF) return ENG_OK;
    ImGui::GetIO().AddInputCharacter((unsigned int)codepoint);
    return ENG_OK;
}

int32_t eng_imgui_scroll(uint64_t ctx, float x, float y) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::GetIO().AddMouseWheelEvent(x, y);
    return ENG_OK;
}

// --- Widgets ----------------------------------------------------------------------------

int32_t eng_imgui_begin(uint64_t ctx, EngStr name) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(name, buf, sizeof(buf), "window name")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::Begin(buf) ? 1 : 0;
}

void eng_imgui_end(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return;
    ImGui::End();
}

int32_t eng_imgui_text(uint64_t ctx, EngStr text) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[1024];
    if (!eng_imgui_cstr(text, buf, sizeof(buf), "text")) {
        return ENG_ERR_BAD_ARG;
    }
    // "%s" not the raw string: user text must never be a format string.
    // (ImGui::Text is void since 1.87 — no visibility result to return.)
    ImGui::Text("%s", buf);
    return ENG_OK;
}

int32_t eng_imgui_button(uint64_t ctx, EngStr label) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "button label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::Button(buf) ? 1 : 0;
}

int32_t eng_imgui_checkbox(uint64_t ctx, EngStr label, int32_t* v) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (v == NULL) {
        eng__set_last_error("imgui: checkbox needs a value pointer");
        return ENG_ERR_BAD_ARG;
    }
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "checkbox label")) {
        return ENG_ERR_BAD_ARG;
    }
    // ImGui's Checkbox wants a bool*; the shim's surface is i32 (the
    // Goose side's natural bool storage) — bridge through a local.
    bool b = *v != 0;
    bool changed = ImGui::Checkbox(buf, &b);
    *v = b ? 1 : 0;
    return changed ? 1 : 0;
}

int32_t eng_imgui_separator(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::Separator();
    return ENG_OK;
}

// --- Draw-data export ---------------------------------------------------------------------
//
// ImGui 1.93's model: each ImDrawCmd is one GPU draw call (one per
// clipped region — a window's pieces, the menu bar, a tooltip). The
// export enumerates the frame's drawable commands list-major; every
// command's payload is self-contained for the engine's copy-based draw
// path (eng_render_imgui_draw):
//   * vertices: the OWNING LIST's full vertex buffer. ImGui's indices
//     are list-relative (they index the list's VtxBuffer), so the full
//     buffer makes every command's indices valid regardless of the
//     VtxOffset/channel-merge bookkeeping — no invariant to trust. UI
//     draw lists are small (a window's widgets are a few KB of
//     vertices), so the redundancy across a list's commands is
//     cheap; per-list payloads + per-command offsets (the reference
//     backend's model: bind the list buffer once, draw with
//     VtxOffset/IdxOffset) are the M6-T2+ optimization if a frame ever
//     needs it.
//   * indices: the command's exact slice (IdxOffset .. +ElemCount),
//     u16, used verbatim (base vertex/index 0).
// Commands with a UserCallback (ImDrawList::AddCallback — ImGui's
// custom-render-target path) are skipped: the spike draws vertex
// geometry only.

namespace {

// One drawable draw command + its owning list (the vertex/index
// buffers live on the list; the command carries the clip rect and the
// index slice).
struct EngImguiCmdRef {
    const ImDrawList* list;
    const ImDrawCmd* cmd;
};

// Scratch for the frame's flattened command list (main-thread only —
// the shim's single-threaded contract, eng_imgui.h). Filled by
// eng_imgui_fill_cmds from the current context's draw data.
std::vector<EngImguiCmdRef> g_imgui_cmd_scratch;

// Flatten the current context's draw data into drawable commands
// (list-major; UserCallback commands skipped). Returns the command
// count, or -1 when the context hasn't rendered yet (error set —
// GetDrawData's "valid after Render()" contract).
int32_t eng_imgui_fill_cmds(void) {
    const ImDrawData* dd = ImGui::GetDrawData();
    if (!dd) {
        eng__set_last_error("imgui: no draw data (call frame_render first)");
        return -1;
    }
    g_imgui_cmd_scratch.clear();
    for (int n = 0; n < dd->CmdListsCount; n++) {
        const ImDrawList* dl = dd->CmdLists[n];
        for (int k = 0; k < dl->CmdBuffer.Size; k++) {
            const ImDrawCmd* pc = &dl->CmdBuffer[k];
            if (pc->UserCallback != NULL) continue;
            EngImguiCmdRef ref;
            ref.list = dl;
            ref.cmd = pc;
            g_imgui_cmd_scratch.push_back(ref);
        }
    }
    return (int32_t)g_imgui_cmd_scratch.size();
}

} // namespace

int32_t eng_imgui_draw_cmd_count(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    // A valid context that hasn't rendered yet is a clean 0 (the
    // export is only meaningful after frame_render — nothing to draw).
    if (ImGui::GetDrawData() == NULL) return 0;
    return eng_imgui_fill_cmds();
}

int32_t eng_imgui_draw_cmd_info(uint64_t ctx, int32_t i,
                                int64_t* out_vbytes, int64_t* out_ibytes,
                                int32_t* clip_x, int32_t* clip_y,
                                int32_t* clip_w, int32_t* clip_h) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    int32_t n = eng_imgui_fill_cmds();
    if (n < 0) return ENG_ERR_BAD_ARG;
    if (i < 0 || i >= n) {
        eng__set_last_error("imgui: draw command index out of range");
        return ENG_ERR_BAD_ARG;
    }
    const EngImguiCmdRef& r = g_imgui_cmd_scratch[(size_t)i];
    if (out_vbytes) {
        *out_vbytes =
            (int64_t)r.list->VtxBuffer.Size * (int64_t)sizeof(ImDrawVert);
    }
    if (out_ibytes) {
        *out_ibytes = (int64_t)r.cmd->ElemCount * (int64_t)sizeof(ImDrawIdx);
    }
    if (clip_x && clip_y && clip_w && clip_h) {
        // Floor/ceil outward: the scissor must never cut a visible
        // pixel (ImGui's own clip rects are window-aligned in
        // practice; the rounding keeps that true under subpixel rects).
        // Single-viewport (the spike has no multi-viewport), so the
        // rect is already in framebuffer pixels (DisplayPos = 0,0).
        const ImVec4& rc = r.cmd->ClipRect;
        int32_t x0 = (int32_t)floorf(rc.x);
        int32_t y0 = (int32_t)floorf(rc.y);
        int32_t x1 = (int32_t)ceilf(rc.z);
        int32_t y1 = (int32_t)ceilf(rc.w);
        *clip_x = x0;
        *clip_y = y0;
        *clip_w = x1 - x0;
        *clip_h = y1 - y0;
    }
    return ENG_OK;
}

int32_t eng_imgui_draw_cmd_copy(uint64_t ctx, int32_t i,
                                EngU8Slice verts, EngU8Slice indices) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    int32_t n = eng_imgui_fill_cmds();
    if (n < 0) return ENG_ERR_BAD_ARG;
    if (i < 0 || i >= n) {
        eng__set_last_error("imgui: draw command index out of range");
        return ENG_ERR_BAD_ARG;
    }
    const EngImguiCmdRef& r = g_imgui_cmd_scratch[(size_t)i];
    int64_t vbytes =
        (int64_t)r.list->VtxBuffer.Size * (int64_t)sizeof(ImDrawVert);
    int64_t ibytes = (int64_t)r.cmd->ElemCount * (int64_t)sizeof(ImDrawIdx);
    // All-or-nothing (a partial vertex stream would corrupt the draw):
    // report the needed sizes, write nothing.
    if (verts.len < vbytes || indices.len < ibytes ||
        (vbytes > 0 && verts.data == NULL) ||
        (ibytes > 0 && indices.data == NULL)) {
        char msg[128];
        snprintf(msg, sizeof(msg),
                 "imgui: draw command %d needs %lld vert / %lld idx bytes",
                 i, (long long)vbytes, (long long)ibytes);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    if (vbytes > 0) {
        memcpy(verts.data, r.list->VtxBuffer.Data, (size_t)vbytes);
    }
    if (ibytes > 0) {
        // The command's exact index slice — list-relative, drawn
        // verbatim (base index 0 against the copied vertex buffer).
        memcpy(indices.data,
               r.list->IdxBuffer.Data + (size_t)r.cmd->IdxOffset,
               (size_t)ibytes);
    }
    return ENG_OK;
}

// --- Font atlas ----------------------------------------------------------------------------

int32_t eng_imgui_font_atlas_size(uint64_t ctx, int32_t* out_w,
                                  int32_t* out_h) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (out_w == NULL || out_h == NULL) {
        eng__set_last_error("imgui: font_atlas_size needs out pointers");
        return ENG_ERR_BAD_ARG;
    }
    unsigned char* pixels = NULL;
    int w = 0, h = 0;
    // Bakes the atlas on first call (idempotent after).
    ImGui::GetIO().Fonts->GetTexDataAsRGBA32(&pixels, &w, &h, NULL);
    *out_w = w;
    *out_h = h;
    return ENG_OK;
}

int32_t eng_imgui_font_atlas_copy(uint64_t ctx, EngU8Slice pixels) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    unsigned char* src = NULL;
    int w = 0, h = 0;
    ImGui::GetIO().Fonts->GetTexDataAsRGBA32(&src, &w, &h, NULL);
    int64_t need = (int64_t)w * (int64_t)h * 4;
    if (pixels.len < need || pixels.data == NULL) {
        char msg[96];
        snprintf(msg, sizeof(msg), "imgui: font atlas needs %lld bytes",
                 (long long)need);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    memcpy(pixels.data, src, (size_t)need);
    return ENG_OK;
}
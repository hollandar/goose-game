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
// imgui_internal.h: FindWindowByName (window_info) + the DockBuilder
// API (the editor shell's programmatic docking — imgui.cpp's contract:
// builder calls before the frame's dockspace submission). Internal
// API, pinned with the vendored ImGui (vendor/imgui/README.md).
#include "imgui_internal.h"

#include <cstdio>
#include <cstring>
#include <cfloat> // FLT_MAX (PlotEx's autoscale bound — M6-T11)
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
    return eng_imgui_create_scaled(1.0f);
}

uint64_t eng_imgui_create_scaled(float scale) {
    if (!(scale >= 1.0f && scale <= 8.0f)) {
        eng__set_last_error("imgui: invalid display scale");
        return 0;
    }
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
        // Choose before atlas upload so Retina scaling cannot change the heuristic.
        if (scale > 1.0f) {
            ImGui::GetStyle().ScaleAllSizes(scale);
            ImFontConfig font;
            font.SizePixels = 14.0f * scale;
            ImGui::GetStyle().FontSizeBase = font.SizePixels;
            ImGui::GetIO().Fonts->AddFontDefaultVector(&font);
        } else {
            ImGui::GetIO().Fonts->AddFontDefaultBitmap();
        }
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

// --- Viewport image (M6-T3) -------------------------------------------------------

int32_t eng_imgui_transform_overlay(uint64_t ctx, EngF32Slice points, int32_t mode, float scale) {
    if (!eng_imgui_find(ctx) || !points.data || points.len != (mode == 1 ? 288 : 14) || scale <= 0)
        return ENG_ERR_BAD_ARG;
    const ImVec2 lo = ImGui::GetItemRectMin(), hi = ImGui::GetItemRectMax();
    ImVec2 p[7];
    for (int i = 0; i < 7; ++i) {
        p[i] = ImVec2(lo.x + points.data[2*i] * (hi.x - lo.x),
                      lo.y + points.data[2*i+1] * (hi.y - lo.y));
    }
    // Draw over the image without adding an input item or changing its bounds.
    ImDrawList* draw = ImGui::GetWindowDrawList();
    draw->PushClipRect(lo, hi, true);
    const ImU32 edge = IM_COL32(16, 22, 30, 230);
    const ImU32 axis[] = { IM_COL32(255, 79, 78, 255), IM_COL32(76, 240, 119, 255),
                           IM_COL32(78, 161, 255, 255) };
    if (mode == 1) {
        for (int i = 0; i < 3; ++i) {
            ImVec2 ring[48];
            for (int j = 0; j < 48; ++j) {
                const float* xy = points.data + 2 * (48*i + j);
                ring[j] = ImVec2(lo.x + xy[0] * (hi.x-lo.x), lo.y + xy[1] * (hi.y-lo.y));
            }
            draw->AddPolyline(ring, 48, edge, 5 * scale, ImDrawFlags_Closed);
            draw->AddPolyline(ring, 48, axis[i], 3 * scale, ImDrawFlags_Closed);
        }
        draw->PopClipRect();
        return ENG_OK;
    }
    for (int i = 0; i < 3; ++i) {
        draw->AddLine(p[6], p[i], edge, 5 * scale);
        draw->AddLine(p[6], p[i], axis[i], 3 * scale);
    }
    for (int i = 0; i < 7; ++i) {
        // Translate has plane handles, scale has a uniform center handle.
        if (i >= 3 && i < 6 && mode != 0) continue;
        if (i == 6 && mode != 2) continue;
        const float radius = (i < 3 ? 7.0f : 5.0f) * scale;
        const ImU32 fill = i < 3 ? axis[i] : IM_COL32(255, 236, 166, 255);
        if (i >= 3 || mode == 2) {
            const ImVec2 a(p[i].x - radius, p[i].y - radius);
            const ImVec2 b(p[i].x + radius, p[i].y + radius);
            draw->AddRectFilled(a, b, fill);
            draw->AddRect(a, b, edge, 0, 1.5f * scale);
            continue;
        }
        draw->AddCircleFilled(p[i], radius + 1.5f * scale, edge);
        draw->AddCircleFilled(p[i], radius, fill);
    }
    draw->PopClipRect();
    return ENG_OK;
}

int32_t eng_imgui_image(uint64_t ctx, int64_t tex_id, float w, float h) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    // ImTextureID is ImU64 (imgui.h's default since 1.91.4); the
    // engine's texture handle rides it verbatim and comes back out
    // through eng_imgui_draw_cmd_tex_id. ImTextureRef's implicit
    // ImTextureID constructor carries it (no _TexData: the app owns
    // the texture — ImGui never uploads/destroys it).
    ImGui::Image((ImTextureID)(uint64_t)tex_id, ImVec2(w, h));
    return ENG_OK;
}

int32_t eng_imgui_bg_image(uint64_t ctx, int64_t tex_id,
                           float x0, float y0, float x1, float y1) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    // A degenerate rect draws nothing — a clean no-op, not an error
    // (the caller may not know the display size yet).
    if (x1 <= x0 || y1 <= y0) return ENG_OK;
    // The background draw list renders before everything (no window:
    // no title bar/padding/clip — the rect is exact screen pixels).
    // NULL outside a frame (the shim's frame contract — the caller
    // feeds widgets between frame_start and frame_render).
    ImDrawList* dl = ImGui::GetBackgroundDrawList();
    if (dl == NULL) {
        eng__set_last_error("imgui: bg_image outside a frame");
        return ENG_ERR_BAD_ARG;
    }
    dl->AddImage((ImTextureID)(uint64_t)tex_id, ImVec2(x0, y0),
                 ImVec2(x1, y1));
    return ENG_OK;
}

int32_t eng_imgui_content_avail(uint64_t ctx, float* out_w, float* out_h) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (out_w == NULL || out_h == NULL) {
        eng__set_last_error("imgui: content_avail needs out pointers");
        return ENG_ERR_BAD_ARG;
    }
    const ImVec2 a = ImGui::GetContentRegionAvail();
    *out_w = a.x;
    *out_h = a.y;
    return ENG_OK;
}

int32_t eng_imgui_cursor_screen_pos(uint64_t ctx, float* out_x,
                                    float* out_y) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (out_x == NULL || out_y == NULL) {
        eng__set_last_error("imgui: cursor_screen_pos needs out pointers");
        return ENG_ERR_BAD_ARG;
    }
    const ImVec2 p = ImGui::GetCursorScreenPos();
    *out_x = p.x;
    *out_y = p.y;
    return ENG_OK;
}

// --- Hierarchy-panel widgets (M6-T5, R-EDIT-3) -----------------------------------------

int32_t eng_imgui_tree_node_ex(uint64_t ctx, EngStr label, int32_t flags) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "tree label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::TreeNodeEx(buf, (ImGuiTreeNodeFlags)flags) ? 1 : 0;
}

int32_t eng_imgui_tree_pop(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::TreePop();
    return ENG_OK;
}

int32_t eng_imgui_is_item_clicked(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    return ImGui::IsItemClicked() ? 1 : 0;
}

int32_t eng_imgui_push_style_color(uint64_t ctx, int32_t idx,
                                   float r, float g, float b, float a) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (idx < 0 || idx >= (int32_t)ImGuiCol_COUNT) {
        eng__set_last_error("imgui: push_style_color bad col index");
        return ENG_ERR_BAD_ARG;
    }
    ImGui::PushStyleColor((ImGuiCol)idx, ImVec4(r, g, b, a));
    return ENG_OK;
}

int32_t eng_imgui_pop_style_color(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::PopStyleColor();
    return ENG_OK;
}

int32_t eng_imgui_input_text(uint64_t ctx, EngStr label, EngU8Slice buf) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (buf.data == NULL || buf.len <= 1) {
        eng__set_last_error("imgui: input_text needs a buffer");
        return ENG_ERR_BAD_ARG;
    }
    char buf2[256];
    if (!eng_imgui_cstr(label, buf2, sizeof(buf2), "field label")) {
        return ENG_ERR_BAD_ARG;
    }
    // The caller's slice IS the buffer: ImGui edits it in place,
    // NUL-terminating within buf.len (the capacity the Goose side
    // guarantees). The string reads back from the slice up to its NUL.
    return ImGui::InputText(buf2, (char*)buf.data, (size_t)buf.len) ? 1 : 0;
}

int32_t eng_imgui_begin_drag_drop_source(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    return ImGui::BeginDragDropSource() ? 1 : 0;
}

int32_t eng_imgui_set_drag_payload(uint64_t ctx, EngStr type,
                                   int64_t data) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[64];
    if (!eng_imgui_cstr(type, buf, sizeof(buf), "payload type")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::SetDragDropPayload(buf, &data, sizeof(data)) ? 1 : 0;
}

int32_t eng_imgui_end_drag_drop_source(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::EndDragDropSource();
    return ENG_OK;
}

int32_t eng_imgui_begin_drag_drop_target(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    return ImGui::BeginDragDropTarget() ? 1 : 0;
}

int64_t eng_imgui_accept_drag_payload(uint64_t ctx, EngStr type) {
    if (!eng_imgui_find(ctx)) return -1;
    char buf[64];
    if (!eng_imgui_cstr(type, buf, sizeof(buf), "payload type")) {
        return -1;
    }
    const ImGuiPayload* p = ImGui::AcceptDragDropPayload(buf);
    if (p == NULL || p->Data == NULL || p->DataSize < (int)sizeof(int64_t)) {
        return -1;
    }
    int64_t out = 0;
    memcpy(&out, p->Data, sizeof(out));
    return out;
}

int32_t eng_imgui_end_drag_drop_target(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::EndDragDropTarget();
    return ENG_OK;
}

// --- Inspector-panel widgets (M6-T6, R-EDIT-4) ------------------------------------------

int32_t eng_imgui_drag_double(uint64_t ctx, EngStr label, double* v,
                              float speed, double min, double max,
                              EngStr format) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL || v == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "drag label")) {
        return ENG_ERR_BAD_ARG;
    }
    // format: empty/NULL slice -> ImGui's default (NULL).
    const char* fmt = NULL;
    char fmt_buf[32];
    if (format.data != NULL && format.len > 0) {
        if (!eng_imgui_cstr(format, fmt_buf, sizeof(fmt_buf),
                            "drag format")) {
            return ENG_ERR_BAD_ARG;
        }
        fmt = fmt_buf;
    }
    return ImGui::DragScalar(buf, ImGuiDataType_Double, (void*)v, speed,
                             (const void*)&min, (const void*)&max, fmt)
               ? 1 : 0;
}

int32_t eng_imgui_drag_i32(uint64_t ctx, EngStr label, int32_t* v,
                           float speed, int32_t min, int32_t max) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL || v == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "drag label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::DragScalar(buf, ImGuiDataType_S32, (void*)v, speed,
                             (const void*)&min, (const void*)&max,
                             NULL)
               ? 1 : 0;
}

int32_t eng_imgui_color_edit3(uint64_t ctx, EngStr label, float col[3]) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL || col == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "color label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::ColorEdit3(buf, col) ? 1 : 0;
}

int32_t eng_imgui_plot_lines(uint64_t ctx, EngStr label, EngF32Slice values,
                             float vmin, float vmax) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    if (values.len > 0 && values.data == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "plot label")) {
        return ENG_ERR_BAD_ARG;
    }
    // The overlay's row: full width x 60 px (the frame_size's height).
    // values_offset 0 = the ring is passed oldest-first (the profiler
    // owns the order); no overlay text (the readout sits beside it).
    // vmin >= vmax = autoscale (PlotEx's contract: FLT_MAX bounds make
    // it fit the data; equal finite bounds would flat-line it).
    float lo = vmin;
    float hi = vmax;
    if (!(vmin < vmax)) { lo = FLT_MAX; hi = FLT_MAX; }
    ImGui::PlotLines(buf, values.data, (int)values.len, 0, NULL,
                     lo, hi, ImVec2(0.0f, 60.0f));
    return 1;
}

// M6-T12 (R-EDIT-11): a child window — the console's scrollable entry
// list. `id` names it (##-prefixed IDs stay hidden from the label
// system); w/h are the frame_size (0 = fill the remainder, the
// console's shape). Returns 1 when open (always — the child never
// collapses); ENG_ERR_BAD_ARG on a bad context/empty id.
int32_t eng_imgui_begin_child(uint64_t ctx, EngStr id, float w, float h) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(id, buf, sizeof(buf), "child id")) {
        return ENG_ERR_BAD_ARG;
    }
    ImGui::BeginChild(buf, ImVec2(w, h), 0);
    return 1;
}

int32_t eng_imgui_end_child(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::EndChild();
    return ENG_OK;
}

// M6-T12: scroll so the next submitted item stays visible (the
// console's follow-the-tail: called after the last row). Void in
// ImGui; 1 = submitted.
int32_t eng_imgui_set_scroll_here_y(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::SetScrollHereY();
    return 1;
}

// M6-T12: put the next item on the same line as the previous one
// (the console toolbar's horizontal layout). `offset` 0 = the default
// style gap. 1 = submitted; ENG_ERR_BAD_ARG on a bad context.
int32_t eng_imgui_same_line(uint64_t ctx, float offset) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    ImGui::SameLine(offset);
    return 1;
}

// M6-T12: the system clipboard's text (the console's Copy button).
// Set replaces the clipboard (the payload may be any length — the
// shim NUL-terminates an ImGui-allocator copy for the duration of the
// call; SetClipboardText copies internally); the getter copies up to
// out.len and returns the full length (the eng_last_error_into
// pattern — the caller resizes to min(n, cap)). An empty clipboard
// reads as len 0.
int32_t eng_imgui_set_clipboard(uint64_t ctx, EngStr text) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    if (text.len < 0 || (text.len > 0 && text.data == NULL)) {
        eng__set_last_error("imgui: clipboard bad payload");
        return ENG_ERR_BAD_ARG;
    }
    char* buf = (char*)IM_ALLOC((size_t)text.len + 1);
    if (buf == NULL) {
        eng__set_last_error("imgui: clipboard out of memory");
        return ENG_ERR_BAD_ARG;
    }
    if (text.len > 0) memcpy(buf, text.data, (size_t)text.len);
    buf[text.len] = '\0';
    ImGui::SetClipboardText(buf); // void in 1.93 (platform IO; no status)
    IM_FREE(buf);
    return 1;
}

int64_t eng_imgui_clipboard_into(uint64_t ctx, EngU8Slice out) {
    if (!eng_imgui_find(ctx)) return -1;
    if (out.data == NULL || out.len < 0) return -1;
    const char* text = ImGui::GetClipboardText();
    if (text == NULL) return 0;
    int64_t full = (int64_t)strlen(text);
    int64_t n = full < out.len ? full : out.len;
    if (n > 0) memcpy(out.data, text, (size_t)n);
    return full;
}

int32_t eng_imgui_collapsing_header(uint64_t ctx, EngStr label,
                                    int32_t flags) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "header label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::CollapsingHeader(buf, (ImGuiTreeNodeFlags)flags) ? 1 : 0;
}

int32_t eng_imgui_combo_begin(uint64_t ctx, EngStr label,
                              EngStr preview) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    char lbuf[256];
    if (!eng_imgui_cstr(label, lbuf, sizeof(lbuf), "combo label")) {
        return ENG_ERR_BAD_ARG;
    }
    // The preview arrives as a fixed buffer's full-length slice (the
    // Goose side hands the whole array): the string is the bytes up
    // to the first NUL — the same read-back input_text's buffer uses.
    int64_t plen = preview.len;
    for (int64_t i = 0; i < preview.len; ++i) {
        if (preview.data[i] == '\0') { plen = i; break; }
    }
    EngStr pv = { preview.data, plen };
    char pbuf[256];
    if (!eng_imgui_cstr(pv, pbuf, sizeof(pbuf), "combo preview")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::BeginCombo(lbuf, pbuf) ? 1 : 0;
}

int32_t eng_imgui_selectable(uint64_t ctx, EngStr label,
                             int32_t selected) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "selectable label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::Selectable(buf, selected != 0) ? 1 : 0;
}

void eng_imgui_combo_end(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return;
    ImGui::EndCombo();
}

int32_t eng_imgui_key_ctrl(uint64_t ctx) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    return ictx->IO.KeyCtrl ? 1 : 0;
}

int32_t eng_imgui_set_mods(uint64_t ctx, int32_t mods) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return ENG_ERR_BAD_ARG;
    // The engine's MOD_* values match GLFW_MOD_* (input.goose).
    ictx->IO.KeyShift = (mods & 0x0001) != 0;
    ictx->IO.KeyCtrl  = (mods & 0x0002) != 0;
    ictx->IO.KeyAlt   = (mods & 0x0004) != 0;
    ictx->IO.KeySuper = (mods & 0x0008) != 0;
    return ENG_OK;
}

// --- Editor shell (M6-T2, R-EDIT-1) ------------------------------------------------------

int64_t eng_imgui_get_id(uint64_t ctx, EngStr id) {
    ImGuiContext* ictx = eng_imgui_find(ctx);
    if (ictx == NULL) return -1;
    char buf[256];
    if (!eng_imgui_cstr(id, buf, sizeof(buf), "id")) {
        return -1;
    }
    // ImGui::GetID hashes against the current window's ID stack —
    // outside a frame there is no current window (the shell hashes
    // right after frame_start, when the fallback window is current).
    if (ictx->CurrentWindow == NULL) {
        eng__set_last_error("imgui: get_id outside a frame (no current window)");
        return -1;
    }
    return (int64_t)ImGui::GetID(buf);
}

int64_t eng_imgui_dockspace_over_viewport(uint64_t ctx, int64_t id,
                                          int32_t flags) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    // id == 0: ImGui picks per-viewport (imgui.h's default); otherwise
    // the caller's stable ID (the shell's DockBuilder root).
    ImGuiID ds = ImGui::DockSpaceOverViewport((ImGuiID)id, NULL,
                                              (ImGuiDockNodeFlags)flags);
    return (int64_t)ds;
}

int32_t eng_imgui_begin_main_bar(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    return ImGui::BeginMainMenuBar() ? 1 : 0;
}

void eng_imgui_end_main_bar(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return;
    ImGui::EndMainMenuBar();
}

int32_t eng_imgui_begin_menu(uint64_t ctx, EngStr label) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "menu label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::BeginMenu(buf) ? 1 : 0;
}

void eng_imgui_end_menu(uint64_t ctx) {
    if (!eng_imgui_find(ctx)) return;
    ImGui::EndMenu();
}

int32_t eng_imgui_menu_item(uint64_t ctx, EngStr label) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[256];
    if (!eng_imgui_cstr(label, buf, sizeof(buf), "menu item label")) {
        return ENG_ERR_BAD_ARG;
    }
    return ImGui::MenuItem(buf) ? 1 : 0;
}

// DockBuilder — imgui.cpp's contract: called BEFORE the frame's
// dockspace submission (the shell runs the builder on the first frame
// only; a saved layout restores from the ini's [Docking][Data]).

int32_t eng_imgui_dock_builder_add(uint64_t ctx, int64_t node_id) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (node_id <= 0) {
        eng__set_last_error("imgui: dock_builder_add needs a positive node id");
        return ENG_ERR_BAD_ARG;
    }
    // The DockSpace flag is internal (ImGuiDockNodeFlagsPrivate_) —
    // fixed here, it doesn't cross the ABI. AddNode removes any
    // existing node with the same ID first (re-running = reset).
    ImGui::DockBuilderAddNode((ImGuiID)node_id,
                              ImGuiDockNodeFlags_DockSpace);
    return ENG_OK;
}

int32_t eng_imgui_dock_builder_set_size(uint64_t ctx, int64_t node_id,
                                        float w, float h) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (node_id <= 0 || w <= 0.0f || h <= 0.0f) {
        eng__set_last_error("imgui: dock_builder_set_size needs a positive node id and size");
        return ENG_ERR_BAD_ARG;
    }
    ImGui::DockBuilderSetNodeSize((ImGuiID)node_id, ImVec2(w, h));
    return ENG_OK;
}

int32_t eng_imgui_dock_builder_split(uint64_t ctx, int64_t node_id,
                                     int32_t dir, float ratio,
                                     int64_t* out_id_at_dir,
                                     int64_t* out_id_other_dir) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (node_id <= 0 || out_id_at_dir == NULL || out_id_other_dir == NULL) {
        eng__set_last_error("imgui: dock_builder_split needs a node id and both outputs");
        return ENG_ERR_BAD_ARG;
    }
    if (dir < ImGuiDir_Left || dir > ImGuiDir_Down) {
        eng__set_last_error("imgui: dock_builder_split got a bad direction");
        return ENG_ERR_BAD_ARG;
    }
    // ImGuiID (u32) locals: the ABI's int64 outputs can't alias them.
    ImGuiID id_at = 0;
    ImGuiID id_other = 0;
    ImGuiID id = ImGui::DockBuilderSplitNode((ImGuiID)node_id,
                                             (ImGuiDir)dir, ratio,
                                             &id_at, &id_other);
    if (id == 0) { // a missing node (DockBuilderSplitNode's failure path)
        eng__set_last_error("imgui: dock_builder_split: node not found");
        return ENG_ERR_BAD_ARG;
    }
    *out_id_at_dir = (int64_t)id_at;
    *out_id_other_dir = (int64_t)id_other;
    return ENG_OK;
}

int32_t eng_imgui_dock_builder_dock_window(uint64_t ctx, int64_t node_id,
                                           EngStr window_name) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (node_id <= 0) {
        eng__set_last_error("imgui: dock_builder_dock_window needs a positive node id");
        return ENG_ERR_BAD_ARG;
    }
    char buf[256];
    if (!eng_imgui_cstr(window_name, buf, sizeof(buf), "window name")) {
        return ENG_ERR_BAD_ARG;
    }
    ImGui::DockBuilderDockWindow(buf, (ImGuiID)node_id);
    return ENG_OK;
}

int32_t eng_imgui_dock_builder_finish(uint64_t ctx, int64_t node_id) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (node_id <= 0) {
        eng__set_last_error("imgui: dock_builder_finish needs a positive node id");
        return ENG_ERR_BAD_ARG;
    }
    ImGui::DockBuilderFinish((ImGuiID)node_id);
    return ENG_OK;
}

// --- Layout persistence (R-EDIT-13) ------------------------------------------------------

int32_t eng_imgui_save_ini(uint64_t ctx, EngStr path) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[1024];
    if (!eng_imgui_cstr(path, buf, sizeof(buf), "ini path")) {
        return ENG_ERR_BAD_ARG;
    }
    ImGui::SaveIniSettingsToDisk(buf); // void: a write failure surfaces via ImGui's log
    return ENG_OK;
}

int32_t eng_imgui_load_ini(uint64_t ctx, EngStr path) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    char buf[1024];
    if (!eng_imgui_cstr(path, buf, sizeof(buf), "ini path")) {
        return ENG_ERR_BAD_ARG;
    }
    // LoadIniSettingsFromDisk is void and tolerant (a missing/malformed
    // file leaves the context at defaults); the caller gates on
    // os::file_exists so "loaded" vs "not" stays distinguishable.
    ImGui::LoadIniSettingsFromDisk(buf);
    return ENG_OK;
}

// --- Window query ------------------------------------------------------------------------

int32_t eng_imgui_window_info(uint64_t ctx, EngStr name, float* out_x,
                              float* out_y, float* out_w, float* out_h) {
    if (!eng_imgui_find(ctx)) return ENG_ERR_BAD_ARG;
    if (out_x == NULL || out_y == NULL || out_w == NULL || out_h == NULL) {
        eng__set_last_error("imgui: window_info needs all four outputs");
        return ENG_ERR_BAD_ARG;
    }
    char buf[256];
    if (!eng_imgui_cstr(name, buf, sizeof(buf), "window name")) {
        return ENG_ERR_BAD_ARG;
    }
    ImGuiWindow* w = ImGui::FindWindowByName(buf);
    if (w == NULL) {
        return 0; // query miss — not an error (the handle convention's third state)
    }
    *out_x = w->Pos.x;
    *out_y = w->Pos.y;
    *out_w = w->Size.x;
    *out_h = w->Size.y;
    return 1;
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

int64_t eng_imgui_draw_cmd_tex_id(uint64_t ctx, int32_t i) {
    if (!eng_imgui_find(ctx)) return -1;
    int32_t n = eng_imgui_fill_cmds();
    if (n < 0) return -1;
    if (i < 0 || i >= n) {
        eng__set_last_error("imgui: draw command index out of range");
        return -1;
    }
    const EngImguiCmdRef& r = g_imgui_cmd_scratch[(size_t)i];
    // GetTexID: the app's ID for Image/AddImage commands; the font
    // atlas's ImTextureData TexID (0 — ImTextureID_Invalid; this shim
    // never SetTexID's it) for text/shape commands. The Goose side's
    // rule: 0 -> bind the font atlas, nonzero -> bind that handle.
    return (int64_t)r.cmd->GetTexID();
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
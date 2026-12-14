// 143_spot_budget — M2-T4 (R-REN-6, ADR-12): the spot-shadow casting
// budget, CPU-only (no Vulkan device, no render calls — the budget lives
// entirely in scene.goose's packers).
//
// Coverage (PLAN M2-T4's test criteria — "budget exceeded -> lowest-
// priority lights lose shadows + warning log"):
//   * five shadow-casting spots + a shadow-flagged directional + a
//     shadow-flagged POINT light, light-list budget 8 (all kept);
//   * light_list_build packs the spots' compact slot indices into
//     spot_dir.w in light-list order — spots 0..3 get 0..3, the FIFTH
//     (lowest priority) gets -1 (past the shader's hard cap) and renders
//     lit; the directional keeps its cascade shadow flag but never
//     claims a spot slot; the point light keeps its flag (pos_dir.w)
//     but never claims a slot either (ADR-12 defers omni maps);
//   * spot_shadow_pack fits exactly SPOT_SHADOW_SLOTS tiles, drops the
//     overrun with a WARN via engine::log (captured through the file
//     sink — 50_logging's pattern), and the tile grid layout (slot k at
//     column k % tiles, row k / tiles) + params land where the shader's
//     frame block expects them;
//   * the pack's budget parameter clamps to SPOT_SHADOW_SLOTS (an
//     oversized request behaves like 4) and a negative budget drops
//     every candidate (all tiles inactive -> every light lit);
//   * the fitted cone vp is sane: an on-axis point projects to the
//     tile's center (ndc xy ~ 0, depth inside (0, 1)), a point past the
//     light's range lands beyond the far plane, a point behind the
//     light clips (w <= 0 — the shader's near-plane guard).
//
// Headless-free: no render::init at all — runs anywhere.

import engine from "../../..";
import engine.scene;
import mat;
import vec; // normalize/length
import quat; // rotation (bare, as 140/141/142 import it)
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

const LOG_PATH: const u8[:] = "build/spot-budget.log";

const BUDGET:      i64 = 8; // the light list's budget (all 7 lights kept)
const MAP_SIZE:    i64 = 512;
const TILES:       i64 = 2;
const CONST_BIAS:  f64 = 0.01;
const SLOPE_SCALE: f64 = 0.02;

// The light record layout (render_bindings' reflected block, pinned by
// 120_lights): header float 0 = count, records at float 8 + 16*k;
// pos_dir.w (the shadow flag) at rec + 3, spot_dir.w (the slot index)
// at rec + 15.
const REC_STRIDE: i64 = 16;
const REC_BASE:   i64 = 8;

fn rec_pos(k: i64) -> i64 { return REC_BASE + k * REC_STRIDE; }

// mat4 <-> float16 (column-major — the layout spot_shadow_pack's vp
// words carry): 142's helper.
fn f32x16_to_mat4(a: const f32[:]) -> vec4<f64>[4] {
    return [vec4<f64> { a[0], a[1], a[2], a[3] },
            vec4<f64> { a[4], a[5], a[6], a[7] },
            vec4<f64> { a[8], a[9], a[10], a[11] },
            vec4<f64> { a[12], a[13], a[14], a[15] }];
}

fn main() {
    // --- the log capture (50_logging's pattern) --------------------------------
    engine::log_remove_all();
    engine::log_set_level(engine::LOG_INFO);
    engine::log_set_category_mask(engine::LOG_CAT_ALL);
    delete_file(LOG_PATH);
    check("file sink added", engine::log_add_file_sink(LOG_PATH));

    // --- the scene: sun + point + five shadow spots ----------------------------
    scene::clear();

    let sun_e = scene::entity_new();
    var t_sun = scene::Transform { .. };
    // Tilted: world +Z (the sun's "toward") points down-forward, so the
    // sun shines up-back. The direction never matters here — directional
    // lights are never culled and never claim a spot slot; the cascade
    // flag is what's pinned.
    t_sun.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 },
                         vec3<f64> { 0.0, -0.7071067811865476,
                                     -0.7071067811865476 });
    scene::transform_set(sun_e, t_sun);
    var lsun = scene::Light { .. };
    lsun.kind = scene::LIGHT_DIRECTIONAL;
    lsun.shadows = true; // the cascade flag — never a spot slot
    lsun.intensity = 3.0;
    scene::light_set(sun_e, lsun);

    let pt_e = scene::entity_new();
    var t_pt = scene::Transform { .. };
    t_pt.pos = vec3<f64> { 0.0, 2.0, 2.0 };
    scene::transform_set(pt_e, t_pt);
    var lpt = scene::Light { .. };
    lpt.kind = scene::LIGHT_POINT;
    lpt.shadows = true; // stored + packed, but never cast in v1 (ADR-12)
    lpt.intensity = 50.0;
    lpt.range = 8.0;
    scene::light_set(pt_e, lpt);

    // Five spots at (-4..4, 2, 0), all pointing straight down: the
    // entity's world -Z (the shine direction) is (0, -1, 0), so the
    // rotation turns world +Z onto (0, 1, 0).
    var sx: f64[5] = [-4.0, -2.0, 0.0, 2.0, 4.0];
    var e:  i64    = 0;
    while e < 5 {
        let ent = scene::entity_new();
        var t = scene::Transform { .. };
        t.pos = vec3<f64> { sx[e], 2.0, 0.0 };
        t.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 },
                         vec3<f64> { 0.0, 1.0, 0.0 });
        scene::transform_set(ent, t);
        var lt = scene::Light { .. };
        lt.kind = scene::LIGHT_SPOT;
        lt.color = vec3<f64> { 1.0, 1.0, 1.0 };
        lt.intensity = 50.0;
        lt.range = 10.0;
        lt.inner_deg = 20.0;
        lt.outer_deg = 40.0;
        lt.shadows = true;
        scene::light_set(ent, lt);
        e += 1;
    }

    // The view: (0, 4, 12) -> (0, 1, 0), 60-deg FOV, aspect 1 — every
    // light's range sphere overlaps the frustum (nothing culled; the
    // budget, not the frustum, does the dropping here).
    let view = look_at(vec3<f64> { 0.0, 4.0, 12.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(1.0471975511965976, 1.0, 0.1, 50.0);
    let vp = mul(proj, view);

    // --- light_list_build: the slot indices in spot_dir.w ----------------------
    let lights = scene::light_list_build(vp, BUDGET);
    check("block size", lights.len == 8 + 16 * BUDGET);
    check("all 7 lights kept", lights[0] == 7.0);
    // Record order: directional, then punctual in slot order — the point
    // light (created second), then the spots.
    let r_dir = rec_pos(0);
    let r_pt = rec_pos(1);
    let r_s0 = rec_pos(2);
    check("sun: cascade shadow flag, no spot slot",
          lights[r_dir + 3] == 1.0 && lights[r_dir + 15] == 0.0);
    check("point: flag kept, no spot slot (ADR-12)",
          lights[r_pt + 3] == 1.0 && lights[r_pt + 15] == 0.0);
    check("spot 0 -> slot 0", lights[r_s0 + 15] == 0.0);
    check("spot 1 -> slot 1", lights[r_s0 + REC_STRIDE + 15] == 1.0);
    check("spot 2 -> slot 2", lights[r_s0 + 2 * REC_STRIDE + 15] == 2.0);
    check("spot 3 -> slot 3", lights[r_s0 + 3 * REC_STRIDE + 15] == 3.0);
    check("spot 4 (over cap) -> slot -1 (renders lit)",
          lights[r_s0 + 4 * REC_STRIDE + 15] == -1.0);

    // --- spot_shadow_pack: the tiles, the drop, the warning --------------------
    let slots, dropped = scene::spot_shadow_pack(vp, BUDGET, 4,
                                                 MAP_SIZE, TILES,
                                                 CONST_BIAS, SLOPE_SCALE);
    check("pack size (96 floats)", slots.len == 96);
    check("one candidate dropped (budget 4, five spots)", dropped == 1);
    // params of slot 0: 1/tile_edge (256), the bias terms, 1/(range -
    // near) = 1/9.95.
    check("slot 0 params", abs(slots[64] - 1.0 / 256.0) < 1e-7
          && abs(slots[66] - CONST_BIAS as f32) < 1e-7
          && abs(slots[67] - 1.0 / 9.95) < 1e-6);
    // Tile grid: slot k at column k % 2, row k / 2; frac = 0.5.
    check("slot 0 tile at atlas origin",
          slots[80] == 0.0 && slots[81] == 0.0 && slots[82] == 0.5);
    check("slot 1 tile column 1",
          abs(slots[84] - 0.5) < 1e-7 && slots[85] == 0.0);
    check("slot 2 tile row 1",
          slots[88] == 0.0 && abs(slots[89] - 0.5) < 1e-7);
    check("slot 3 tile (1, 1)",
          abs(slots[92] - 0.5) < 1e-7 && abs(slots[93] - 0.5) < 1e-7);

    // The fitted cone vp (slot 0 — the spot at (-4, 2, 0) pointing
    // straight down): an on-axis point 2 m below lands at the tile's
    // center; a point 11 m below (past the 10 m range) is beyond the
    // far plane; a point above the light clips behind it (w <= 0 — the
    // shader's near-plane guard).
    let svp = f32x16_to_mat4(slots);
    let on_axis = transform_point(svp, vec3<f64> { -4.0, 0.0, 0.0 });
    check("on-axis point: centered", abs(on_axis.x) < 1e-3
          && abs(on_axis.y) < 1e-3);
    check("on-axis point: depth inside (0, 1)",
          on_axis.z > 0.0 && on_axis.z < 1.0);
    let far_pt = transform_point(svp, vec3<f64> { -4.0, -9.0, 0.0 });
    check("past-range point: beyond the far plane", far_pt.z > 1.0);
    let behind = mul(svp, vec4<f64> { -4.0, 3.0, 0.0, 1.0 });
    check("behind-light point: clips (w <= 0)", behind.w <= 0.0);

    // --- the budget parameter clamps + the negative case ------------------------
    let slots2, dropped2 = scene::spot_shadow_pack(vp, BUDGET, 99,
                                                   MAP_SIZE, TILES,
                                                   CONST_BIAS, SLOPE_SCALE);
    check("oversized budget clamps to the hard cap",
          dropped2 == 1 && slots2[80] == 0.0 && slots2[81] == 0.0);
    let slots3, dropped3 = scene::spot_shadow_pack(vp, BUDGET, -1,
                                                   MAP_SIZE, TILES,
                                                   CONST_BIAS, SLOPE_SCALE);
    check("negative budget drops every candidate", dropped3 == 5);
    var all_inactive = true;
    var i: i64 = 0;
    while i < 4 {
        if slots3[80 + i * 4 + 2] != 0.0 { all_inactive = false; }
        i += 1;
    }
    check("negative budget: every tile inactive (lit)", all_inactive);

    // --- the warning lines in the log file --------------------------------------
    var log_text: u8[>..] = [];
    check("log file readable", read_file(LOG_PATH, log_text));
    let s = log_text[..];
    check("file: WARN drop line (budget 4)",
          find(s, "WARN   scene: spot shadow budget (4): dropped 1 spot light(s)\n") >= 0);
    check("file: WARN drop line (clamped 99 -> 4)",
          find(s, "spot shadow budget (4): dropped 1 spot light(s)") >= 0);
    check("file: WARN drop line (budget 0)",
          find(s, "spot shadow budget (0): dropped 5 spot light(s)") >= 0);

    // No light-list over-budget warning: the budget (8) covers all 7.
    check("file: no light-list warning",
          find(s, "light list over budget") < 0);

    engine::log_remove_file_sink();
    delete_file(LOG_PATH);

    print("OK spot shadow budget v1");
}

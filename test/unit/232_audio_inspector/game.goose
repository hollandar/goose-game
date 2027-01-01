// M9-T6 c2 unit: the inspector's audio sections (R-AUDIO-2/3/5/12) —
// the plan's automated criteria ("editor fixture changes update live
// source/material/bus state") on the inspector side: the write-backs
// (widget value change -> source/listener/material state equals; the
// native sanitize at bounds — gain < 0 -> 0, outer >= inner), the pure
// material clamp, and the frame-driven section (the bound/unbound
// source, the active/no-active listener, the no-selection path — the
// open->widget walk runs every frame, so a broken widget call is a CI
// failure; idle widgets never write).
//
// Pure Goose + CPU-only ImGui (no window, no Vulkan — 208's pattern).
// Deterministic stdout vs expected.txt.
import engine from "../../..";
import engine.editor;
import engine.scene;
import engine.imgui;
import engine.audio;
import vec;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn near3(a: vec3<f32>, b: vec3<f32>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

fn main() {
    // --- A. The pure material clamp --------------------------------------
    // Out-of-band values clamp to [0, 1]; in-range pass through; the
    // defaults are untouched (the drywall-ish seed stays a seed).
    var m = audio::Material { .. };
    let mc = editor::insp_audio_mat_clamp(m);
    check("clamp: defaults untouched",
          mc.absorption.x == 0.05 && mc.scattering == 0.5
              && mc.transmission.z == 0.1);
    m.absorption.x = 5.0;
    m.absorption.y = -2.0;
    m.scattering = 1.5;
    m.transmission.z = -0.5;
    let mc2 = editor::insp_audio_mat_clamp(m);
    check("clamp: bands at the bounds",
          mc2.absorption.x == 1.0 && mc2.absorption.y == 0.0
              && mc2.scattering == 1.0 && mc2.transmission.z == 0.0);

    // --- B. The write-backs (the widget change path) ----------------------
    // The material: apply -> the Shell field equals (the plan's
    // criterion), clamped on the way in.
    scene::clear();
    var s = editor::shell_new();
    check("shell: material seeded", s.insp_audio_mat.absorption.x == 0.05);
    var m2 = audio::Material { .. };
    m2.absorption.x = 0.25;
    m2.transmission.y = -1.0;
    check("mat: write rc", editor::insp_apply_audio_mat(s, m2) == 0);
    check("mat: field equals (the plan's criterion)",
          s.insp_audio_mat.absorption.x == 0.25
              && s.insp_audio_mat.transmission.y == 0.0);

    // The source: bind an entity, apply a state, read it back — the
    // round-trip IS "widget value change -> field equals" with the
    // widget's value in hand.
    let e = scene::entity_new();
    check("entity created", e != scene::ENTITY_NONE);
    let h = audio::source_bind(e, 0);
    check("source bound", h != 0);
    var st = audio::source_get(h);
    st.pos = vec3<f32> { 1.0, 2.0, -3.0 };
    st.vel = vec3<f32> { 0.5, 0.0, 0.0 };
    st.gain = 0.75;
    st.pitch = 1.25;
    st.inner_angle = 0.5;
    st.outer_angle = 1.0;
    st.outer_gain = 0.25;
    st.min_distance = 2.0;
    st.max_distance = 20.0;
    st.mode = audio::MODE_2D;
    st.enabled = false;
    check("source: write rc", editor::insp_apply_audio(h, st) == 0);
    let gb = audio::source_get(h);
    check("source: round-trip (the plan's criterion)",
          near3(gb.pos, vec3<f32> { 1.0, 2.0, -3.0 })
              && near3(gb.vel, vec3<f32> { 0.5, 0.0, 0.0 })
              && near(gb.gain, 0.75) && near(gb.pitch, 1.25)
              && near(gb.inner_angle, 0.5) && near(gb.outer_angle, 1.0)
              && near(gb.outer_gain, 0.25)
              && near(gb.min_distance, 2.0) && near(gb.max_distance, 20.0)
              && gb.mode == audio::MODE_2D && !gb.enabled);

    // The clamp at bounds — the native sanitize is the tested path
    // (the editor adds no clamps the native side doesn't apply):
    // gain < 0 -> 0, pitch <= 0 -> 1.0, outer never below inner.
    st.gain = -5.0;
    st.pitch = -1.0;
    st.outer_angle = 0.1; // below the 0.5 inner above
    editor::insp_apply_audio(h, st);
    let gs = audio::source_get(h);
    check("source: gain floored at 0", gs.gain == 0.0);
    check("source: pitch floored at 1", gs.pitch == 1.0);
    check("source: outer >= inner (native ordering)",
          gs.outer_angle >= gs.inner_angle);

    // Dead handles fail clean.
    check("source: dead handle -1", editor::insp_apply_audio(0, st) == -1);

    // The listener: create + activate, apply, round-trip.
    let l = audio::listener_create();
    check("listener created", l != 0);
    audio::listener_set_active(l);
    var lp = vec3<f32> { 4.0, 1.5, -6.0 };
    var lf = vec3<f32> { 0.0, 0.0, -1.0 };
    var lu = vec3<f32> { 0.0, 1.0, 0.0 };
    var lv = vec3<f32> { 1.0, 0.0, 0.0 };
    check("listener: write rc",
          editor::insp_apply_listener(l, lp, lf, lu, lv) == 0);
    let t = audio::listener_get_transform(l); // [pos, fwd, up, vel]
    check("listener: round-trip (the plan's criterion)",
          near3(t[0], lp) && near3(t[1], lf) && near3(t[2], lu)
              && near3(t[3], lv));
    check("listener: dead handle -1",
          editor::insp_apply_listener(0, lp, lf, lu, lv) == -1);

    // --- C. Frame-driven: the panel submits over real selections -----------
    // Frame 1: the bound entity — the Audio section renders its source
    // fields (idle widgets never write: the state is untouched).
    let c = imgui::context_create();
    check("imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check("font atlas bake",
          imgui::font_atlas_fetch(c, aw, ah) == imgui::ERR_OK);
    var s2 = editor::shell_new();
    check("shell init", editor::shell_init(s2, c, "") == imgui::ERR_OK);
    var sel = editor::selection_new();
    editor::sel_select(sel, e);
    var noevs: engine::Event[>..] = [];
    check("frame 1 (bound source)",
          editor::shell_frame(s2, sel, c, 1280, 720,
                1.0 / 60.0, noevs) == imgui::ERR_OK);
    let gf = audio::source_get(h);
    check("frame 1: source untouched",
          near3(gf.pos, vec3<f32> { 1.0, 2.0, -3.0 })
              && near(gf.gain, 0.0));

    // Frame 2: an unbound entity — the "no audio source bound" path.
    let e2 = scene::entity_new();
    scene::transform_set(e2, scene::Transform { .. });
    editor::sel_clear(sel);
    editor::sel_select(sel, e2);
    check("frame 2 (unbound entity)",
          editor::shell_frame(s2, sel, c, 1280, 720,
                1.0 / 60.0, noevs) == imgui::ERR_OK);

    // Frame 3: no selection — the no-selection path (Environment +
    // Listener + Audio Material; the active listener renders).
    editor::sel_clear(sel);
    check("frame 3 (no selection)",
          editor::shell_frame(s2, sel, c, 1280, 720,
                1.0 / 60.0, noevs) == imgui::ERR_OK);

    // Frame 4: the material section over a multi-selection (the shared
    // mask narrows; the scene-global sections still render).
    editor::sel_select(sel, e);
    editor::sel_toggle(sel, e2);
    check("frame 4 (multi-select)",
          editor::shell_frame(s2, sel, c, 1280, 720,
                1.0 / 60.0, noevs) == imgui::ERR_OK);
    imgui::context_destroy(c);

    // Teardown: the source with its entity, the listener after the
    // frames that render it (destroying the ACTIVE listener clears the
    // active selection — the #17 lesson; nothing reads it after).
    audio::source_release(e);
    audio::listener_destroy(l);

    scene::clear();
    print("audio inspector ok");
}
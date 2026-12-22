// M6-T9 integration: play modes (R-EDIT-6, the PLAN's test criteria) —
// mutate transforms during play → Stop restores the pre-play state
// byte-exactly (scene::save's image round-trips the f64 transforms
// losslessly, and the slots+generations ride as-is, so the restore is
// the exact pre-play scene); the discard/commit policy gates the
// restore behind the prompt when the session was edited; and pause
// freezes GAME time (every block dt exactly 0) while frames keep being
// delivered (frame_count advances — the render loop's observable half;
// the GPU half is 30_swapchain's loop + 20_run's frame accounting).
//
// CPU-side: the stub window backend, no device. The stop's physics
// reset+reload is the root's world_reset+re-attach (05_game's R-reset
// template — the world is game-side state); the editor-side contract
// tested here is the scene snapshot + the state machine + the prompt.
import engine from "../../..";
import engine.editor;
import engine.scene;
import engine.imgui;
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn bytes_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var i: i64 = 0;
    while i < a.len {
        if a[i] != b[i] { return false; }
        i += 1;
    }
    return true;
}

fn main() {
    guard engine::init(engine::default_config()) else {
        print("FAIL: engine::init");
        exit(1);
    }

    // --- A: the state machine's guards ----------------------------------
    check("A initial state stopped",
          editor::play_state() == editor::PLAY_STOPPED);
    check("A pause guard outside a session",
          editor::play_pause() == editor::PLAY_ERR_STATE);
    check("A resume guard outside a session",
          editor::play_resume() == editor::PLAY_ERR_STATE);
    check("A stop guard outside a session",
          editor::play_stop_request() == editor::PLAY_ERR_STATE);
    check("A confirm guard without a prompt",
          editor::play_confirm(true) == editor::PLAY_ERR_STATE);
    check("A cancel guard without a prompt",
          editor::play_cancel_prompt() == editor::PLAY_ERR_STATE);
    editor::play_mark_edit();
    check("A mark outside a session is a no-op", !editor::play_edited());

    // The scene: three named entities at distinct positions.
    let e0 = scene::entity_new();
    let e1 = scene::entity_new();
    let e2 = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos.x = 1.0; t.pos.y = 2.0; t.pos.z = 3.0;
    scene::transform_set(e0, t);
    scene::name_set(e0, "alpha");
    t.pos.x = 4.0; t.pos.y = 5.0; t.pos.z = 6.0;
    scene::transform_set(e1, t);
    scene::name_set(e1, "beta");
    t.pos.x = 7.0; t.pos.y = 8.0; t.pos.z = 9.0;
    scene::transform_set(e2, t);
    scene::name_set(e2, "gamma");
    let snap0 = scene::save();

    // --- B: begin + edited session + the prompt's discard --------------
    check("B begin", editor::play_begin() == 0);
    check("B state playing", editor::play_state() == editor::PLAY_PLAYING);
    check("B begin guard during a session",
          editor::play_begin() == editor::PLAY_ERR_STATE);
    // The edit: a transform write + the mark (the gizmo-drag path —
    // the root's write calls play_mark_edit after transform_set).
    var t2, tok = scene::transform_get(e0);
    check("B transform readable", tok);
    t2.pos.x = 42.0;
    scene::transform_set(e0, t2);
    editor::play_mark_edit();
    check("B edited flagged", editor::play_edited());
    // The delete: the hier path marks itself (the panel's write path).
    check("B hier delete", editor::hier_delete(e2));
    check("B stop request opens the prompt",
          editor::play_stop_request() == 0 && editor::play_prompt_open());
    check("B session holds behind the prompt",
          editor::play_state() == editor::PLAY_PLAYING);
    // Cancel keeps the session (the edits stand).
    check("B cancel prompt", editor::play_cancel_prompt() == 0
            && !editor::play_prompt_open());
    check("B still playing after cancel",
          editor::play_state() == editor::PLAY_PLAYING);
    check("B edits survive the cancel", editor::play_edited());
    // Re-request + discard: the pre-play scene comes back byte-exact.
    check("B re-request", editor::play_stop_request() == 0);
    check("B confirm discard", editor::play_confirm(true) == 0);
    check("B state stopped", editor::play_state() == editor::PLAY_STOPPED);
    check("B session cleared", !editor::play_edited());
    let snap1 = scene::save();
    check("B restore is byte-exact", bytes_eq(snap0, snap1));
    check("B entity count restored", scene::entity_count() == 3);
    let t3, ok3 = scene::transform_get(e0);
    check("B transform restored", ok3 && t3.pos.x == 1.0);

    // --- C: commit keeps the played edits ------------------------------
    check("C begin", editor::play_begin() == 0);
    var t4, ok4 = scene::transform_get(e0);
    check("C transform readable", ok4);
    t4.pos.x = 7.5;
    scene::transform_set(e0, t4);
    editor::play_mark_edit();
    check("C stop request", editor::play_stop_request() == 0);
    check("C confirm commit", editor::play_confirm(false) == 0);
    check("C state stopped", editor::play_state() == editor::PLAY_STOPPED);
    let t5, ok5 = scene::transform_get(e0);
    check("C edit kept", ok5 && t5.pos.x == 7.5);
    let snap2 = scene::save();
    check("C commit differs from the pre-play scene",
          !bytes_eq(snap0, snap2));

    // --- D: an unedited stop restores straight away --------------------
    check("D begin", editor::play_begin() == 0);
    check("D stop without a prompt",
          editor::play_stop_request() == 0 && !editor::play_prompt_open());
    check("D state stopped", editor::play_state() == editor::PLAY_STOPPED);
    check("D scene intact", bytes_eq(snap2, scene::save()));

    // --- E: the pause contract — game time frozen, frames delivered ----
    check("E begin", editor::play_begin() == 0);
    var dt_ok = true;
    var paused_checked: i64 = 0;
    engine::run() { dt => {
        // The pause lands on frame 3 (the block sees the 1-based
        // count), so frames 4..10 run paused: every dt exactly 0.
        if editor::play_state() == editor::PLAY_PAUSED {
            if dt != 0.0 { dt_ok = false; }
            paused_checked = paused_checked + 1;
        }
        if engine::frame_count() == 3 { editor::play_pause(); }
        if engine::frame_count() >= 10 { engine::request_close(); }
    } };
    check("E every paused dt exactly 0", dt_ok);
    check("E paused frames seen (4..10)", paused_checked == 7);
    check("E frame counter advanced to 10",
          engine::frame_count() == 10);
    check("E engine paused", engine::is_paused());
    check("E state paused", editor::play_state() == editor::PLAY_PAUSED);
    check("E resume", editor::play_resume() == 0
            && editor::play_state() == editor::PLAY_PLAYING
            && !engine::is_paused());
    // The session ends unedited (the pause path never edits): the
    // stop restores without the prompt.
    check("E stop unedited", editor::play_stop_request() == 0
            && editor::play_state() == editor::PLAY_STOPPED);

    engine::shutdown();
    print("play modes ok");
}

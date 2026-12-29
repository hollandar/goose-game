// M8-T5 unit: R-REN-2 — the declarative frame graph + its validation gate.
// The M8-T5 criterion: "render-graph validation catches undeclared resource
// hazards."
//
// render.goose's Graph is the frame's passes in execution order with
// declared read/write resource ids and explicit barriers (R-REN-2's
// "declared inputs/outputs" + "explicit barriers" clauses; v1's recorder
// places those barriers by hand — barrier_depth_read / barrier_color_read).
// graph_validate is the gate: undeclared-resource hazards and
// read-after-write hazards (no barrier between the last write and the
// read) are rejected before they can reach the GPU as corruption.
//
// This test pins every validation code on a hand-built hazard graph, the
// builder's capacity/uniqueness contract, and — the regression anchor —
// that the ENGINE's own declared graph (engine_graph: shadow -> opaque ->
// skybox -> transparent -> post -> UI, with the two real barriers)
// validates clean. A future pass reorder that breaks a barrier placement
// fails here, not on the GPU.
//
// Pure Goose — no device, no window; runs identically everywhere.
import engine from "../../..";
import engine.render;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    // --- the engine's own graph is hazard-free -----------------------------
    let eg = render::engine_graph();
    check("engine graph shape", eg.pass_count == 6 && eg.barrier_count == 2);
    check("engine graph valid",
          render::graph_validate(eg) == render::GRAPH_OK);

    // --- GRAPH_UNDECLARED: a pass touches an id not in the resource table --
    var g1 = render::graph_new();
    render::graph_add_res(g1, 0, render::GR_COLOR);
    var w9: i32[1] = [9];
    render::graph_add_pass(g1, [], w9);   // writes resource 9 — never declared
    check("undeclared write caught",
          render::graph_validate(g1) == render::GRAPH_UNDECLARED);
    // An out-of-range id is the same hazard (no OOB read in the validator).
    var g1b = render::graph_new();
    var w99: i32[1] = [99];
    render::graph_add_pass(g1b, [], w99);
    check("out-of-range id caught",
          render::graph_validate(g1b) == render::GRAPH_UNDECLARED);
    // Reads are held to the same rule.
    var g1c = render::graph_new();
    render::graph_add_pass(g1c, w9, []);
    check("undeclared read caught",
          render::graph_validate(g1c) == render::GRAPH_UNDECLARED);

    // --- GRAPH_NO_BARRIER: read-after-write with no barrier in between -----
    var g2 = render::graph_new();
    render::graph_add_res(g2, 0, render::GR_COLOR);
    var w0: i32[1] = [0];
    render::graph_add_pass(g2, [], w0);    // writes color
    render::graph_add_pass(g2, [0], []);   // reads color — stale without a barrier
    check("read-after-write caught",
          render::graph_validate(g2) == render::GRAPH_NO_BARRIER);
    // The declared barrier is exactly what fixes it.
    render::graph_add_barrier(g2, 0, 0);
    check("barrier fixes it",
          render::graph_validate(g2) == render::GRAPH_OK);

    // --- the barrier must follow the LAST write -----------------------------
    // p0 and p1 both write; p2 reads. A barrier after p0 does not cover
    // p1's write — the read would sample p1's stale data.
    var g3 = render::graph_new();
    render::graph_add_res(g3, 0, render::GR_COLOR);
    render::graph_add_pass(g3, [], w0);
    render::graph_add_pass(g3, [], w0);    // second (later) write wins
    render::graph_add_pass(g3, [0], []);   // the read
    render::graph_add_barrier(g3, 0, 0);   // barrier after p0 only — too early
    check("stale barrier caught",
          render::graph_validate(g3) == render::GRAPH_NO_BARRIER);
    render::graph_add_barrier(g3, 1, 0);   // barrier after the last write
    check("last-write barrier fixes it",
          render::graph_validate(g3) == render::GRAPH_OK);

    // --- GRAPH_BAD_BARRIER: a barrier names an unknown resource or pass ----
    var g4 = render::graph_new();
    render::graph_add_res(g4, 0, render::GR_COLOR);
    render::graph_add_pass(g4, [], w0);
    render::graph_add_barrier(g4, 0, 7);   // resource 7 never declared
    check("barrier unknown resource caught",
          render::graph_validate(g4) == render::GRAPH_BAD_BARRIER);
    var g4b = render::graph_new();
    render::graph_add_res(g4b, 0, render::GR_COLOR);
    render::graph_add_pass(g4b, [], w0);
    render::graph_add_barrier(g4b, 42, 0); // pass 42 does not exist
    check("barrier unknown pass caught",
          render::graph_validate(g4b) == render::GRAPH_BAD_BARRIER);

    // --- builder contract: capacity, uniqueness, kind range -----------------
    var g5 = render::graph_new();
    var i: i32 = 0;
    while i < 16 {
        check("res slot", render::graph_add_res(g5, i, render::GR_COLOR) == 0);
        i += 1;
    }
    check("res table full", render::graph_add_res(g5, 16, render::GR_COLOR) == -1);
    check("duplicate id rejected",
          render::graph_add_res(g5, 0, render::GR_COLOR) == -1);
    check("bad id rejected", render::graph_add_res(g5, -1, render::GR_COLOR) == -1);
    var g5b = render::graph_new();
    check("bad kind rejected", render::graph_add_res(g5b, 0, 99) == -1);

    var g6 = render::graph_new();
    i = 0;
    while i < 16 {
        check("pass slot", render::graph_add_pass(g6, [], []) == i);
        i += 1;
    }
    check("pass table full", render::graph_add_pass(g6, [], []) == -1);
    var big: i32[9] = [0; 9];   // one over the 8-ids-per-direction cap
    var g6b = render::graph_new();
    check("io list too long", render::graph_add_pass(g6b, big, []) == -1);

    var g7 = render::graph_new();
    i = 0;
    while i < 16 {
        check("barrier slot", render::graph_add_barrier(g7, 0, 0) == 0);
        i += 1;
    }
    check("barrier table full", render::graph_add_barrier(g7, 0, 0) == -1);

    // An empty graph is trivially clean (no passes, no hazards).
    var g8 = render::graph_new();
    check("empty graph valid",
          render::graph_validate(g8) == render::GRAPH_OK);

    print("render graph ok");
}
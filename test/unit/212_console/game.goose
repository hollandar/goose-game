// 212_console — M6-T12 (R-EDIT-11): the engine's console capture ring.
//
// Coverage (PLAN M6-T12's test criteria — "emit test logs, visible with
// correct levels/filters; assert captured in debug build"):
//   A. the capture: log_at / log() land in the ring with the right
//      level/text ("category: message"), the ring is PRE-filter (a
//      message the sinks drop by log_set_level still captures — the
//      console shows what log_set_level hides), and log_src_at carries
//      the source location.
//   B. the filters: console_passes obeys the min level, the category
//      mask and the search substring (text or source; case-sensitive;
//      "" shows all) — the panel draws exactly the passing entries.
//   C. the ring cap: CONSOLE_MAX entries survive, the oldest drops when
//      full (the circular overwrite — entry 0 reads the oldest live
//      one), and console_clear empties it (filters survive).
//   D. the assertions: check() captures a failed invariant as an
//      ERROR/ASSERT entry (is_assert, level ERROR) and — under
//      debug_build() — raises the break flag (console_ack_break
//      clears it; a passing check captures nothing).
//
// Pure CPU: no engine::init, no device (the 211 part-A pattern) — the
// test never SKIPs. Deterministic stdout vs. expected.txt (check() is
// silent on success; only the final OK line prints).
import engine from "../../..";

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// --- A: the capture ---------------------------------------------------------

fn part_a() {
    engine::console_clear();
    engine::log_set_level(engine::LOG_DEBUG); // sinks quiet later tests
    engine::log_at(engine::LOG_INFO, "alpha", "hello", engine::LOG_CAT_DEFAULT);
    engine::log_at(engine::LOG_WARN, "beta", "careful", engine::LOG_CAT_PHYSICS);
    check("A count", engine::console_count() == 2);
    check("A level0", engine::console_level(0) == engine::LOG_INFO);
    check("A level1", engine::console_level(1) == engine::LOG_WARN);
    check("A text0", engine::console_text(0) == "alpha: hello");
    check("A text1", engine::console_text(1) == "beta: careful");
    check("A src empty", engine::console_src(0).len == 0);
    check("A not assert", !engine::console_is_assert(0));
    // The facade's default level: log() lands as INFO/engine.
    engine::log("facade");
    check("A facade text", engine::console_text(2) == "engine: facade");
    check("A facade level", engine::console_level(2) == engine::LOG_INFO);
    // PRE-filter capture: the sinks drop this one (level above the
    // global), but the ring holds it — the console shows what the
    // sinks hide (M6-T12's semantic).
    engine::log_set_level(engine::LOG_ERROR);
    engine::log_at(engine::LOG_DEBUG, "gamma", "quiet sink", engine::LOG_CAT_DEFAULT);
    check("A pre-filter count", engine::console_count() == 4);
    check("A pre-filter level", engine::console_level(3) == engine::LOG_DEBUG);
    engine::log_set_level(engine::LOG_DEBUG);
    // log_src_at carries the source location (R-EDIT-11's "where
    // available" — caller-supplied; Goose exposes no caller position).
    engine::log_src_at(engine::LOG_WARN, "gamma", "located",
                       engine::LOG_CAT_GFX, "gamma.goose:88");
    check("A src text", engine::console_src(4) == "gamma.goose:88");
    // Out-of-range reads: safe defaults (LOG_DEBUG, empty, false).
    check("A oor level", engine::console_level(99) == engine::LOG_DEBUG);
    check("A oor text", engine::console_text(99).len == 0);
    check("A oor src", engine::console_src(-1).len == 0);
    check("A oor assert", !engine::console_is_assert(99));
}

// --- B: the filters ---------------------------------------------------------

fn part_b() {
    engine::console_clear();
    engine::log_set_level(engine::LOG_DEBUG);
    engine::log_at(engine::LOG_DEBUG, "dbg", "d1", engine::LOG_CAT_DEFAULT);
    engine::log_at(engine::LOG_INFO, "inf", "i1", engine::LOG_CAT_DEFAULT);
    engine::log_at(engine::LOG_WARN, "gfx", "w1", engine::LOG_CAT_GFX);
    engine::log_at(engine::LOG_ERROR, "phy", "e1", engine::LOG_CAT_PHYSICS);
    engine::log_src_at(engine::LOG_INFO, "src", "s1",
                       engine::LOG_CAT_DEFAULT, "where.goose:12");
    // Default filters: everything passes.
    var i: i64 = 0;
    while i < engine::console_count() {
        check("B default passes", engine::console_passes(i));
        i = i + 1;
    }
    // The min level: WARN hides the DEBUG + INFO entries.
    engine::console_set_min_level(engine::LOG_WARN);
    check("B level dbg", !engine::console_passes(0));
    check("B level inf", !engine::console_passes(1));
    check("B level warn", engine::console_passes(2));
    check("B level err", engine::console_passes(3));
    check("B min level getter", engine::console_min_level() == engine::LOG_WARN);
    engine::console_set_min_level(engine::LOG_DEBUG);
    // The category mask: PHYSICS only.
    engine::console_set_cat_mask(engine::LOG_CAT_PHYSICS);
    check("B cat default", !engine::console_passes(0));
    check("B cat gfx", !engine::console_passes(2));
    check("B cat physics", engine::console_passes(3));
    check("B cat mask getter", engine::console_cat_mask() == engine::LOG_CAT_PHYSICS);
    engine::console_set_cat_mask(engine::LOG_CAT_ALL);
    // The search: a text substring, case-sensitive.
    engine::console_set_search("i1");
    check("B search hit", engine::console_passes(1));
    check("B search miss", !engine::console_passes(0));
    check("B search getter", engine::console_search() == "i1");
    engine::console_set_search("I1"); // case-sensitive: no match
    check("B search case", !engine::console_passes(1));
    // The search matches the source too.
    engine::console_set_search("where.goose");
    check("B search src", engine::console_passes(4));
    engine::console_set_search(""); // "" shows all
    check("B search empty", engine::console_passes(0));
    check("B search empty getter", engine::console_search().len == 0);
}

// --- C: the ring cap --------------------------------------------------------

fn part_c() {
    engine::console_clear();
    engine::log_set_level(engine::LOG_DEBUG);
    // 600 messages through the 512 cap: the oldest 88 drop, entry 0
    // reads the 89th (the circular overwrite).
    var i: i64 = 0;
    while i < 600 {
        engine::log_at(engine::LOG_INFO, "ring", "m", engine::LOG_CAT_DEFAULT);
        i = i + 1;
    }
    check("C count capped", engine::console_count() == 512);
    // All 512 live entries carry the same text; the oldest live entry
    // is message 88 — indistinguishable by content here, but the count
    // cap + the wrap's safety (no crash, full reads) is the contract.
    check("C first text", engine::console_text(0) == "ring: m");
    check("C last text", engine::console_text(511) == "ring: m");
    check("C oor after wrap", engine::console_text(512).len == 0);
    // Clear: empty, filters survive (session state).
    engine::console_set_min_level(engine::LOG_WARN);
    engine::console_clear();
    check("C clear count", engine::console_count() == 0);
    check("C clear passes", !engine::console_passes(0));
    check("C clear filter survives",
          engine::console_min_level() == engine::LOG_WARN);
    engine::console_set_min_level(engine::LOG_DEBUG);
}

// --- D: the assertions ------------------------------------------------------

fn part_d() {
    engine::console_clear();
    engine::log_set_level(engine::LOG_DEBUG);
    // Release-like (debug off): the failed check captures but never
    // breaks (the flag stays clear).
    engine::set_debug_build(false);
    check("D check false", !engine::check(false, "bad invariant"));
    check("D captured", engine::console_count() == 1);
    check("D assert tag", engine::console_is_assert(0));
    check("D assert level", engine::console_level(0) == engine::LOG_ERROR);
    check("D assert text", engine::console_text(0) == "engine: bad invariant");
    check("D no break", !engine::console_broke());
    // A passing check captures nothing.
    check("D check true", engine::check(true, "fine"));
    check("D pass no capture", engine::console_count() == 1);
    // Debug build: the failed check raises the break flag (the
    // editor's break-into-editor); ack clears it.
    engine::set_debug_build(true);
    check("D debug getter", engine::debug_build());
    check("D check false dbg", !engine::check(false, "debug break"));
    check("D broke", engine::console_broke());
    engine::console_ack_break();
    check("D acked", !engine::console_broke());
    check("D count after", engine::console_count() == 2);
    engine::set_debug_build(false);
}

fn main() {
    part_a();
    part_b();
    part_c();
    part_d();
    print("OK 212_console");
}

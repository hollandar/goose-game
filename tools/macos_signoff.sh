#!/usr/bin/env bash
# M7-T6 macOS sign-off — the manual half of the task's test criterion
# ("run on macOS, MoltenVK acceptable"; R-NF-5: best effort).
#
# Run from the repo root, from a logged-in GUI session (NOT over SSH —
# the windowed tests need a window server):
#   ./tools/macos_signoff.sh
#
# Everything is tee'd to build/m7t6-macos-signoff.log — attach that log
# (and the golden .ppm files it names) to the M7-T6 record commit
# (docs/checklists/m7-t6-windows-macos.md), then fill in the checklist's
# macOS sign-off table by hand.
#
# The script never stops at the first failure: a sign-off run enumerates
# every finding. Each step prints [PASS]/[FAIL]/[SKIP]/[INFO]; the final
# table summarizes. Exit code is 0 iff every non-skipped step passed.
#
# Prerequisites (the script checks and reports, degrading gracefully):
#   * Xcode Command Line Tools   (xcode-select --install)
#   * CMake >= 3.27, Python >= 3.10, git
#   * Goose v2026.6+ (macos-arm64 or macos-x64 tarball from the releases
#     page, on PATH)
#   * Vulkan via Homebrew:     brew install molten-vk vulkan-loader
#     (MoltenVK = the Metal-backed ICD; R-NF-5 accepts it. Without the
#     loader the engine takes its no-loader path and the GPU steps
#     degrade — the compile-portability half still runs.)
#
# Note: the ADR-11 shipping-vs-editor audit is NOT re-run here — it is
# MSVC-specific (/Gy + /OPT:REF); the Linux numbers live in ADR-11's
# consequences section. The Windows sign-off covers the MSVC half.

set -u

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root" || exit 1

build_dir="$repo_root/build"
mkdir -p "$build_dir"
log="$build_dir/m7t6-macos-signoff.log"
exec > >(tee "$log") 2>&1

declare -a RESULTS=()
record() { # record <step> <status> <note>
    RESULTS+=("$1|$2|$3")
    echo "[$2] $1 — $3"
}

last_lines() { tail -n "${2:-5}" "$1" 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g'; }

wait_for_line() { # wait_for_line <file> <pattern> <timeout-sec>
    local f="$1" pat="$2" pid="$3" t="${4:-1800}" i=0
    while [ "$i" -lt $((t * 2)) ]; do
        if [ -f "$f" ] && grep -q "$pat" "$f" 2>/dev/null; then
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            grep -q "$pat" "$f"
            return $?
        fi
        sleep 0.5
        i=$((i + 1))
    done
    return 1
}

kill_run() { # kill_run <pid> — the windowed demos are uncapped by design;
              # stopping them after the hash frame is the expected pattern.
    local pid="$1"
    pkill -P "$pid" 2>/dev/null
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    # If a game process outlived its goose parent (spawn, not exec), its
    # window may still be open — closing it by hand is fine; the hash and
    # golden are already on disk.
}

echo "=== M7-T6 macOS sign-off — $(date '+%Y-%m-%d %H:%M:%S') ==="
echo "repo: $repo_root"
echo "commit: $(git log -1 --oneline 2>/dev/null)"
echo ""

# --- 1. environment -----------------------------------------------------------
echo "--- 1. environment ---"
echo "OS: $(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "arch: $(uname -m)"
if xcode-select -p >/dev/null 2>&1; then
    echo "xcode: $(xcode-select -p) — $(clang --version 2>/dev/null | head -1)"
else
    record "environment" "FAIL" "Xcode Command Line Tools missing (xcode-select --install)"
fi
echo "cmake: $(cmake --version 2>/dev/null | head -1)"
echo "python3: $(python3 --version 2>&1)"
if command -v goose >/dev/null 2>&1; then
    echo "goose: $(goose version 2>&1 | head -1)"
    have_goose=1
else
    echo "goose: NOT on PATH — steps 4-7 cannot run"
    have_goose=0
    record "environment" "FAIL" "goose not on PATH"
fi
brew_prefix="$(brew --prefix 2>/dev/null)"
echo "brew prefix: ${brew_prefix:-<none>}"

# --- 2. Vulkan loader + MoltenVK ----------------------------------------------
echo ""
echo "--- 2. Vulkan loader + MoltenVK (R-NF-5: Metal via MoltenVK acceptable) ---"
export CMAKE_PREFIX_PATH="${brew_prefix:-/opt/homebrew}${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}"
loader=""
for d in "$brew_prefix/lib" /usr/local/lib /usr/lib; do
    if [ -n "$d" ] && ls "$d"/libvulkan*.dylib >/dev/null 2>&1; then
        loader="$(ls "$d"/libvulkan*.dylib | head -1)"
        break
    fi
done
icd=""
for d in "$brew_prefix/etc/vulkan/icd.d" "$brew_prefix/share/vulkan/icd.d" /usr/local/share/vulkan/icd.d \
         "$HOME/.config/vulkan/icd.d" "$brew_prefix/etc/Vulkan/ICD"; do
    if [ -n "$d" ] && ls "$d"/MoltenVK_icd.json >/dev/null 2>&1; then
        icd="$(ls "$d"/MoltenVK_icd.json | head -1)"
        break
    fi
done
if [ -n "$loader" ]; then
    echo "loader: $loader"
    have_loader=1
else
    echo "loader: NOT FOUND"
    have_loader=0
fi
if [ -n "$icd" ]; then
    echo "MoltenVK ICD: $icd"
    # Deterministic ICD discovery (the loader's default search paths miss
    # some keg layouts; VK_ICD_FILENAMES is the documented override and
    # VK_DRIVER_FILES its modern name — set both, harmless if unused).
    export VK_ICD_FILENAMES="$icd"
    export VK_DRIVER_FILES="$icd"
else
    echo "MoltenVK ICD: NOT FOUND"
    icd=""
fi
if [ "$have_loader" -eq 0 ] || [ -z "$icd" ]; then
    echo "Missing pieces — install with:  brew install molten-vk vulkan-loader"
    echo "The GPU steps below degrade (no-loader / window-only paths); the"
    echo "compile-portability half (shaders, cmake build, goose check) still runs."
fi
echo ""

# --- 3. shaders -----------------------------------------------------------------
echo "--- 3. shaders (pinned slangc fetch + SPIR-V + drift gate) ---"
if python3 tools/build_shaders.py > "$build_dir/shaders.out" 2>&1; then
    if python3 tools/build_shaders.py --check > "$build_dir/shaders-check.out" 2>&1; then
        record "shaders" "PASS" "built + --check clean (byte-identical regeneration)"
    else
        record "shaders" "FAIL" "built, but --check reports drift: $(last_lines "$build_dir/shaders-check.out")"
    fi
else
    record "shaders" "FAIL" "build_shaders.py: $(last_lines "$build_dir/shaders.out")"
fi
echo ""

# --- 4. native build + ctest (clang, -Wall -Wextra -Werror) ----------------------
echo "--- 4. native build (clang) + full ctest ---"
# CMAKE_PREFIX_PATH (exported above) lets find_library locate the
# Homebrew loader on Apple Silicon, where /opt/homebrew is not a default
# search prefix. The goose sidecar's cmake inherits the same env, so the
# Goose-built engine finds the loader too.
if cmake -S . -B build/m7t6 -DCMAKE_PREFIX_PATH="$CMAKE_PREFIX_PATH" \
        > "$build_dir/cmake-configure.out" 2>&1; then
    record "cmake configure" "PASS" "build/m7t6"
    if cmake --build build/m7t6 --parallel > "$build_dir/cmake-build.out" 2>&1; then
        record "cmake build" "PASS" "clang, -Wall -Wextra -Werror — a clang-only warning here is a portability finding (record it)"
        ctest_out="$build_dir/ctest.out"
        ctest --test-dir build/m7t6 --output-on-failure > "$ctest_out" 2>&1
        ctest_rc=$?
        summary="$(grep -E 'tests passed|tests failed' "$ctest_out" | tr '\n' ' ')"
        if [ "$ctest_rc" -eq 0 ]; then
            record "ctest" "PASS" "$summary — headless-surface tests skip gracefully under MoltenVK (record which)"
        else
            record "ctest" "FAIL" "$summary — $(tail -15 "$ctest_out" | tr '\n' ' ')"
        fi
    else
        record "cmake build" "FAIL" "$(last_lines "$build_dir/cmake-build.out" 15)"
    fi
else
    record "cmake configure" "FAIL" "$(last_lines "$build_dir/cmake-configure.out" 10)"
fi
echo ""

# --- 5. goose check ----------------------------------------------------------------
echo "--- 5. goose check (all examples, macOS Goose build) ---"
if [ "$have_goose" -eq 1 ]; then
    fails=""
    for d in examples/*/; do
        name="$(basename "$d")"
        if ! goose check "examples/$name/game.goose" > "$build_dir/goose-check-$name.out" 2>&1; then
            fails="$fails $name"
        fi
    done
    if [ -z "$fails" ]; then
        record "goose check" "PASS" "all examples type-check against the macOS Goose build"
    else
        record "goose check" "FAIL" "failing:$fails (see $build_dir/goose-check-*.out)"
    fi
fi
echo ""

# --- 6. Goose suite -----------------------------------------------------------------
echo "--- 6. Goose suite (windowed tests open REAL windows; skips expected) ---"
if [ "$have_goose" -eq 1 ]; then
    python3 tools/run_tests.py > "$build_dir/suite.out" 2>&1
    suite_rc=$?
    summary="$(grep -E 'passed.*failed' "$build_dir/suite.out" | tail -1)"
    if [ "$suite_rc" -eq 0 ]; then
        record "goose suite" "PASS" "$summary (record the skip list — no VK_EXT_headless_surface under MoltenVK)"
    else
        record "goose suite" "FAIL" "$summary — $(tail -20 "$build_dir/suite.out" | tr '\n' ' ')"
    fi
fi
echo ""

# --- 7. demos -------------------------------------------------------------------------
echo "--- 7. demos (windowed via MoltenVK on this host) ---"
if [ "$have_goose" -eq 1 ]; then
    # 7a. 00_triangle — self-terminating (120 frames, clean exit).
    if goose run examples/00_triangle/game.goose > "$build_dir/triangle_run.out" 2>&1; then
        record "00_triangle run" "PASS" "$(tail -4 "$build_dir/triangle_run.out" | tr '\n' ' ')"
        if python3 tools/verify_golden.py golden.ppm > "$build_dir/triangle-golden.out" 2>&1; then
            record "00_triangle golden" "PASS" "verify_golden.py all ok (no --strict: real-GPU color pipelines may encode the clear differently)"
        else
            record "00_triangle golden" "FAIL" "$(last_lines "$build_dir/triangle-golden.out")"
        fi
    else
        record "00_triangle run" "FAIL" "$(last_lines "$build_dir/triangle_run.out")"
    fi

    # 7b/7c. The physics demos: windowed runs are UNCAPPED, so poll the
    # redirected stdout for the hash line, then stop the run (expected).
    # golden.ppm / sample_golden.ppm are saved one frame before the hash.
    for demo in "04_physics:PHYS_HASH:phys_run.log:golden.ppm:examples/04_physics/golden_hash.txt:verify_physics_golden.py" \
                "05_game:SAMPLE_HASH:sample_run.log:sample_golden.ppm:examples/05_game/golden_hash.txt:verify_sample_golden.py"; do
        IFS=: read -r name pat runlog ppm golden verify_tool <<< "$demo"
        echo "$name: watching for $pat (the first goose run may take minutes to build) ..."
        : > "$runlog"
        goose run "examples/$name/game.goose" > "$runlog" 2>&1 &
        run_pid=$!
        if wait_for_line "$runlog" "$pat" "$run_pid" 1800; then
            hash_line="$(grep "$pat" "$runlog" | head -1)"
            echo "  $hash_line"
            kill_run "$run_pid"
            win_ok=1
            if [ "$name" = "05_game" ]; then
                if ! grep -q "win: all 3 pickups collected" "$runlog"; then
                    win_ok=0
                else
                    echo "  $(grep 'win: all 3 pickups collected' "$runlog" | head -1)"
                fi
            fi
            # Retina framebuffers use twice the logical window dimensions.
            width=1280
            height=720
            if grep -q '^swapchain: 2560x1440 ' "$runlog"; then
                width=2560
                height=1440
            fi
            if python3 "tools/$verify_tool" "$ppm" "$runlog" "$golden" \
                    --width "$width" --height "$height" > "$build_dir/$name-verify.out" 2>&1 \
                    && [ "$win_ok" -eq 1 ]; then
                record "$name" "PASS" "$hash_line + golden verified (windowed run stopped after the hash — expected)"
            else
                record "$name" "FAIL" "$hash_line — verify: $(last_lines "$build_dir/$name-verify.out" 8)"
            fi
        else
            kill_run "$run_pid"
            record "$name" "FAIL" "process exited or timed out before $pat — see $runlog"
        fi
    done
fi

# --- summary ----------------------------------------------------------------------------
echo ""
echo "================ SUMMARY ================"
# (macOS ships bash 3.2: expanding an empty array under `set -u` is an
# error there, hence the guard.)
hard_fails=0
if [ ${#RESULTS[@]} -gt 0 ]; then
    for r in "${RESULTS[@]}"; do
        IFS='|' read -r step status note <<< "$r"
        printf '[%s] %s — %s\n' "$status" "$step" "$note"
        case "$r" in *"|FAIL|"*) hard_fails=$((hard_fails + 1));; esac
    done
fi
echo ""
echo "log: $log"
echo "Next: attach the log + golden .ppm files to the M7-T6 record commit and"
echo "fill in the macOS sign-off table in docs/checklists/m7-t6-windows-macos.md."
if [ "$hard_fails" -eq 0 ]; then
    echo "ALL GREEN (skips/INFO noted above are expected on a MoltenVK host)"
    exit 0
else
    echo "$hard_fails FAILING STEP(S) — record them in the checklist"
    exit 1
fi

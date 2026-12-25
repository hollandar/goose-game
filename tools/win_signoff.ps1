# M7-T6 Windows sign-off — the manual half of the task's test criterion
# ("build + run on Windows, VS 2022 / Vulkan SDK"; R-NF-5: best effort).
#
# Run from anywhere in Windows PowerShell 5.1 or pwsh 7:
#   powershell -ExecutionPolicy Bypass -File tools\win_signoff.ps1
#
# Everything is transcripted to build\m7t6-windows-signoff.log — attach
# that log (and the golden .ppm files it names) to the M7-T6 record
# commit (docs/checklists/m7-t6-windows-macos.md), then fill in the
# checklist's sign-off table by hand.
#
# The script never stops at the first failure: a sign-off run enumerates
# every finding. Each step prints [PASS]/[FAIL]/[SKIP]/[INFO]; the final
# table summarizes. Exit code is 0 iff every non-skipped step passed.
#
# What CI cannot prove, this covers (the m0-t11 pattern):
#   * the MSVC link of the Jolt consumers (the /MT-vs-/MD fix in
#     CMakeLists.txt has never been through a real link),
#   * goose build + run of the physics games on a real GPU + MSVC,
#   * the ADR-11 deferred MSVC-half audit (/Gy + /OPT:REF symbol counts,
#     shipping vs editor builds),
#   * the windowed render path on a real driver (no headless surface
#     there — the graceful skips are expected, not failures).

$ErrorActionPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot

$logDir = Join-Path $repoRoot "build"
if (!(Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
$logPath = Join-Path $logDir "m7t6-windows-signoff.log"

$script:results = @()
function Record($step, $status, $note) {
    $script:results += New-Object psobject -Property @{
        Step = $step; Result = $status; Note = ([string]$note).Trim()
    }
    Write-Host ("[{0}] {1} — {2}" -f $status, $step, ([string]$note).Trim())
}

function Quote-Arg([string]$a) {
    if ($a -match '[\s"]') { return '"' + ($a -replace '"', '\"') + '"' }
    return $a
}

function New-ProcStart([string]$Exe, [string[]]$Arguments, [string]$WorkDir) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (@($Arguments) | ForEach-Object { Quote-Arg $_ }) -join " "
    $psi.WorkingDirectory = $WorkDir
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    return $psi
}

function Run-Captured {
    # Run a command to completion, capture stdout+stderr. Never throws
    # (a sign-off run enumerates failures). Async reads: no pipe-buffer
    # deadlock between the two streams.
    param([string]$Exe, [string[]]$Arguments = @(), [string]$WorkDir = $repoRoot)
    try {
        $p = [System.Diagnostics.Process]::Start((New-ProcStart $Exe $Arguments $WorkDir))
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $p.WaitForExit()
        [void]$outTask.Result; [void]$errTask.Result  # surface stream errors
        return @{ Exit = $p.ExitCode; Out = $outTask.Result; Err = $errTask.Result }
    } catch {
        return @{ Exit = -1; Out = ""; Err = $_.Exception.Message }
    }
}

function Start-GameRun {
    # Start a demo run with stdout redirected to a file. PS/.NET opens
    # the file with shared read access, so the poll below can read it
    # WHILE the game runs (verified: lines appear during the run — the
    # demos flush stdout as they go). The windowed demos are UNCAPPED by
    # design ("the playground runs until the player leaves"), so the
    # caller polls for the hash frame's output, then Stop-GameRun kills
    # the tree — the kill is part of the pattern, not a failure.
    # (No shell, no .NET event handlers: both are quoting/runspace
    # mines — a first draft's add_OutputDataReceived handler died with
    # "no Runspace available" on its thread.)
    param([string]$Exe, [string[]]$Arguments, [string]$LogFile,
          [string]$WorkDir = $repoRoot)
    if (Test-Path "$LogFile.err") { Remove-Item "$LogFile.err" }
    return Start-Process -FilePath $Exe -ArgumentList $Arguments `
        -RedirectStandardOutput $LogFile -RedirectStandardError "$LogFile.err" `
        -NoNewWindow -PassThru -WorkingDirectory $WorkDir
}

function Wait-ForPattern {
    # Poll a redirected-output file for a regex until it matches or the
    # timeout (seconds) passes. Transient read locks while the game
    # writes are retried on the next tick.
    param([string]$LogFile, [string]$Pattern, [int]$TimeoutSec = 1800)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            if ((Test-Path $LogFile) -and
                (Select-String -Path $LogFile -Pattern $Pattern -Quiet -ErrorAction Stop)) {
                return $true
            }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Find-Line {
    # The first matching line of a redirected-output file (for the
    # record: the hash / win lines).
    param([string]$LogFile, [string]$Pattern)
    $m = Select-String -Path $LogFile -Pattern $Pattern -ErrorAction SilentlyContinue |
         Select-Object -First 1
    if ($m) { return $m.Line } else { return "" }
}

function Stop-GameRun {
    param([System.Diagnostics.Process]$P)
    # Kill the whole tree (goose run may host the game as a child).
    if (!$P.HasExited) {
        & taskkill /T /F /PID $P.Id 2>$null | Out-Null
        try { [void]$P.WaitForExit(10000) } catch {}
    }
}

Start-Transcript -Path $logPath -Force | Out-Null
try {
    Write-Host "=== M7-T6 Windows sign-off — $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ==="
    Write-Host "repo: $repoRoot"
    Write-Host "commit: $(& git log -1 --oneline 2>$null)"
    Write-Host ""

    # --- 1. Environment ------------------------------------------------------
    Write-Host "--- 1. environment ---"
    $os = Get-CimInstance Win32_OperatingSystem
    Write-Host ("OS: {0} (build {1})" -f $os.Caption, $os.BuildNumber)
    Get-CimInstance Win32_VideoController | ForEach-Object {
        Write-Host ("GPU: {0} — driver {1}" -f $_.Name, $_.DriverVersion)
    }
    $gooseCmd = Get-Command goose -ErrorAction SilentlyContinue
    if ($gooseCmd) {
        $gv = Run-Captured "goose" @("version")
        Write-Host "goose: $($gv.Out.Trim()) ($($gooseCmd.Source))"
    } else {
        Record "environment" "FAIL" "goose not on PATH — steps 4-7 cannot run"
    }
    Write-Host "cmake: $((Run-Captured 'cmake' @('--version')).Out.Split([char]10)[0])"
    Write-Host "python: $((Run-Captured 'python' @('--version')).Out.Trim())"

    # MSVC: enter an amd64 dev shell if we're not already in one (the
    # m0-t11 gotcha: the default Enter-VsDevShell is x86, which fails
    # against the x64 vulkan-1.lib — LNK4272 + 85 unresolveds).
    if ($env:PSCMD_Arch -ne "x64") {
        $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
        if (Test-Path $vswhere) {
            $vsPath = & $vswhere -latest -property installationPath
            if ($vsPath) {
                Import-Module (Join-Path $vsPath "Common7\Tools\Microsoft.VisualStudio.DevShell.dll")
                Enter-VsDevShell -VsInstallPath $vsPath -SkipAutomaticLocation `
                    -DevCmdArguments "-arch=x64 -host_arch=x64"
                Write-Host "dev shell: entered amd64 ($vsPath)"
            }
        }
    } else {
        Write-Host "dev shell: already amd64"
    }
    $clv = Run-Captured "cl" @()
    Write-Host "cl: $(($clv.Out -split [char]10 | Where-Object { $_ -match 'Version' } | Select-Object -First 1))"

    # Vulkan SDK: report what CMake will find (loader + vulkan-1.lib).
    $sdkLib = $null
    if ($env:VULKAN_SDK) { $sdkLib = Join-Path $env:VULKAN_SDK "Lib\vulkan-1.lib" }
    if (!$sdkLib -or !(Test-Path $sdkLib)) {
        $cands = Get-ChildItem "C:\VulkanSDK\*\Lib\vulkan-1.lib" -ErrorAction SilentlyContinue |
                 Sort-Object Name -Descending
        if ($cands) { $sdkLib = $cands[0].FullName }
    }
    if ($sdkLib) {
        Write-Host "Vulkan SDK: $sdkLib"
    } else {
        Write-Host "Vulkan SDK: NOT FOUND — the engine takes its no-loader path;"
        Write-Host "  the render tests skip and the demos run window-only."
        Write-Host "  (Install the SDK for the full sign-off; the MSVC build half still runs.)"
    }
    Write-Host ""

    # --- 2. Shaders ----------------------------------------------------------
    Write-Host "--- 2. shaders (pinned slangc fetch + SPIR-V + drift gate) ---"
    $r = Run-Captured "python" @("tools/build_shaders.py")
    Write-Host (($r.Out -split [char]10 | Select-Object -Last 3) -join "`n")
    if ($r.Exit -eq 0) {
        $r2 = Run-Captured "python" @("tools/build_shaders.py", "--check")
        if ($r2.Exit -eq 0) {
            Record "shaders" "PASS" "built + --check clean (byte-identical regeneration)"
        } else {
            Record "shaders" "FAIL" "built, but --check reports drift: $($r2.Out)"
        }
    } else {
        Record "shaders" "FAIL" "build_shaders.py exit $($r.Exit)"
    }
    Write-Host ""

    # --- 3. Native build + ctest (MSVC, /W4 /WX) ------------------------------
    Write-Host "--- 3. native build (MSVC x64) + full ctest ---"
    $r = Run-Captured "cmake" @("-S", ".", "-B", "build\m7t6", "-A", "x64")
    if ($r.Exit -ne 0) {
        Record "cmake configure" "FAIL" (($r.Err -split [char]10 | Select-Object -Last 3) -join "`n")
    } else {
        Record "cmake configure" "PASS" "build\m7t6 (-A x64)"
        $r = Run-Captured "cmake" @("--build", "build\m7t6", "--config", "Release", "--parallel")
        $tail = (($r.Out -split [char]10 | Select-Object -Last 5) -join "`n")
        if ($r.Exit -eq 0) {
            Record "cmake build" "PASS" "Release /W4 /WX — the six test_jolt* links prove the /MT-vs-/MD fix"
        } else {
            Record "cmake build" "FAIL" $tail
        }
        if ($r.Exit -eq 0) {
            $r = Run-Captured "ctest" @("--test-dir", "build\m7t6", "-C", "Release", "--output-on-failure")
            $summary = (($r.Out -split [char]10 | Where-Object { $_ -match "tests passed|tests failed" }) -join "`n")
            if ($r.Exit -eq 0) {
                Record "ctest" "PASS" "$($summary.Trim()) — headless-surface tests skip gracefully on a real driver (record which)"
            } else {
                Record "ctest" "FAIL" "$($summary.Trim())`n$(($r.Out -split [char]10 | Select-Object -Last 15) -join "`n")"
            }
        }
    }
    Write-Host ""

    # --- 4. goose check (every example) ---------------------------------------
    Write-Host "--- 4. goose check (all examples, Windows Goose build) ---"
    $fails = @()
    foreach ($d in (Get-ChildItem examples -Directory)) {
        $r = Run-Captured "goose" @("check", "examples/$($d.Name)/game.goose")
        if ($r.Exit -ne 0) { $fails += $d.Name }
    }
    if ($fails.Count -eq 0) {
        Record "goose check" "PASS" "all examples type-check against the Windows Goose build"
    } else {
        Record "goose check" "FAIL" "failing: $($fails -join ', ')"
    }
    Write-Host ""

    # --- 5. Goose suite --------------------------------------------------------
    Write-Host "--- 5. Goose suite (skips expected: a real driver has no VK_EXT_headless_surface) ---"
    $r = Run-Captured "python" @("tools/run_tests.py")
    $summary = (($r.Out -split [char]10 | Where-Object { $_ -match "passed.*failed" }) | Select-Object -Last 1)
    if ($r.Exit -eq 0) {
        Record "goose suite" "PASS" "$($summary.Trim()) (record the skip list — m0-t11 precedent: skips are driver-dependent, not failures)"
    } else {
        Record "goose suite" "FAIL" "$($summary.Trim())`n$(($r.Out -split [char]10 | Select-Object -Last 20) -join "`n")"
    }
    Write-Host ""

    # --- 6. ADR-11 audit (the deferred MSVC half) ------------------------------
    Write-Host "--- 6. ADR-11 audit: shipping vs editor builds under /Gy + /OPT:REF ---"
    $audit = Join-Path $repoRoot "build\m7t6-audit"
    if (!(Test-Path $audit)) { New-Item -ItemType Directory -Path $audit | Out-Null }
    $auditBuilds = @(
        @{ Name = "ship_00";   Src = "examples/00_triangle/game.goose" },
        @{ Name = "ship_03";   Src = "examples/03_anim/game.goose" },
        @{ Name = "ship_04";   Src = "examples/04_physics/game.goose" },
        @{ Name = "editor_05"; Src = "examples/05_game/game.goose" }
    )
    $auditBuilt = $true
    foreach ($b in $auditBuilds) {
        $r = Run-Captured "goose" @("build", $b.Src, "-o", "$audit\$($b.Name).exe")
        if ($r.Exit -ne 0) {
            Record "audit build $($b.Name)" "FAIL" (($r.Err -split [char]10 | Select-Object -Last 3) -join "`n")
            $auditBuilt = $false
        }
    }
    if ($auditBuilt) {
        foreach ($b in $auditBuilds) {
            $path = "$audit\$($b.Name).exe"
            # dumpbin /symbols reads the COFF symbol table. /OPT:REF + the
            # archive-granularity exclusion remove the unreferenced editor
            # objects from the shipping binaries, so their symbols must be
            # absent there (ADR-11's F2 table, re-run under MSVC).
            $imgui = (& dumpbin /symbols $path 2>$null | Select-String -SimpleMatch "eng_imgui_").Count
            $slang = (& dumpbin /symbols $path 2>$null | Select-String -SimpleMatch "eng_slang_").Count
            $size = (Get-Item $path).Length
            Write-Host ("{0}: eng_imgui_={1} eng_slang_={2} size={3:N0}" -f $b.Name, $imgui, $slang, $size)
        }
        # Positive control: the editor build MUST carry imgui symbols. If
        # it doesn't, the symbol table is blind (nothing to count) and the
        # rows above prove nothing — fall back to the size delta.
        $edImgui = (& dumpbin /symbols "$audit\editor_05.exe" 2>$null |
                    Select-String -SimpleMatch "eng_imgui_").Count
        $shipAvg = [int](($auditBuilds | Where-Object { $_.Name -ne "editor_05" } |
            ForEach-Object { (Get-Item "$audit\$($_.Name).exe").Length } |
            Measure-Object -Average).Average)
        $edSize = (Get-Item "$audit\editor_05.exe").Length
        if ($edImgui -gt 0) {
            Record "ADR-11 audit" "PASS" "editor_05 carries $edImgui eng_imgui_ symbols; the shipping rows must read 0 (slang bridge stubs excepted — record the table above in the checklist)"
        } elseif ($edSize -gt $shipAvg) {
            Record "ADR-11 audit" "INFO" "symbol table blind (0 imgui symbols even in the editor build) — size delta only: editor $edSize vs ship avg $shipAvg"
        } else {
            Record "ADR-11 audit" "FAIL" "editor build shows no editor cost (0 imgui symbols, no size delta) — investigate"
        }
        # The golden pin: the editor binary must reproduce SAMPLE_HASH
        # 738661818bf5e46f (ADR-11's F4 check). ADR-11 ran it from a
        # neutral cwd; replicate that. Windowed on this host the run is
        # uncapped, so: poll for the hash, then stop the run (expected).
        Write-Host "editor_05: watching for SAMPLE_HASH (ADR-11 F4 pin) ..."
        $edLog = Join-Path $repoRoot "editor05_run.log"
        $p = Start-GameRun "$audit\editor_05.exe" @() $edLog -WorkDir $env:TEMP
        if (Wait-ForPattern $edLog "SAMPLE_HASH" 1800) {
            $hashLine = Find-Line $edLog "SAMPLE_HASH"
            Stop-GameRun $p
            if ($hashLine -match "738661818bf5e46f") {
                Record "editor_05 golden" "PASS" "$($hashLine.Trim()) — pin matches (ADR-11 F4 re-verified under MSVC)"
            } else {
                Record "editor_05 golden" "FAIL" "$($hashLine.Trim()) — expected pin 738661818bf5e46f"
            }
        } else {
            Stop-GameRun $p
            Record "editor_05 golden" "FAIL" "SAMPLE_HASH never appeared within 1800s — see editor05_run.log"
        }
    }
    Write-Host ""

    # --- 7. Demo runs -----------------------------------------------------------
    Write-Host "--- 7. demos (windowed on this host: real GPU + real driver) ---"

    # 7a. 00_triangle — self-terminating (120 frames, clean exit).
    if ($gooseCmd) {
        $r = Run-Captured "goose" @("run", "examples/00_triangle/game.goose")
        $tail = (($r.Out -split [char]10 | Where-Object { $_.Trim() } |
                  Select-Object -Last 4) -join "`n")
        if ($r.Exit -eq 0) {
            Record "00_triangle run" "PASS" $tail
            $r2 = Run-Captured "python" @("tools/verify_golden.py", "golden.ppm")
            if ($r2.Exit -eq 0) {
                Record "00_triangle golden" "PASS" "verify_golden.py all ok (no --strict: real-GPU color pipelines may encode the clear differently — m0-t11 precedent)"
            } else {
                Record "00_triangle golden" "FAIL" (($r2.Out -split [char]10 | Select-Object -Last 5) -join "`n")
            }
        } else {
            Record "00_triangle run" "FAIL" $tail
        }
    }

    # 7b. 04_physics — the windowed run is UNCAPPED; the hash prints at
    # frame 600, so poll the redirected stdout for it, then stop the run
    # (part of the pattern, not a failure). golden.ppm is saved one
    # frame before.
    if ($gooseCmd) {
        Write-Host "04_physics: watching for PHYS_HASH (frame 600; the build may take minutes) ..."
        $physLog = Join-Path $repoRoot "phys_run.log"
        $p = Start-GameRun "goose" @("run", "examples/04_physics/game.goose") $physLog
        if (Wait-ForPattern $physLog "PHYS_HASH" 1800) {
            $hashLine = Find-Line $physLog "PHYS_HASH"
            Write-Host "  $($hashLine.Trim())"
            Stop-GameRun $p
            $r = Run-Captured "python" @("tools/verify_physics_golden.py", "golden.ppm",
                "phys_run.log", "examples/04_physics/golden_hash.txt",
                "--width", "1280", "--height", "720")
            if ($r.Exit -eq 0) {
                Record "04_physics" "PASS" "$($hashLine.Trim()) + golden verified (windowed run stopped after the hash — expected)"
            } else {
                Record "04_physics" "FAIL" "$($hashLine.Trim())`nverify: $(($r.Out -split [char]10 | Select-Object -Last 6) -join "`n")"
            }
        } else {
            Stop-GameRun $p
            Record "04_physics" "FAIL" "PHYS_HASH never appeared within 1800s — see phys_run.log"
        }
    }

    # 7c. 05_game — same pattern; the scripted scenario must also WIN
    # (the win line prints before the hash frame).
    if ($gooseCmd) {
        Write-Host "05_game: watching for SAMPLE_HASH ..."
        $sampleLog = Join-Path $repoRoot "sample_run.log"
        $p = Start-GameRun "goose" @("run", "examples/05_game/game.goose") $sampleLog
        if (Wait-ForPattern $sampleLog "SAMPLE_HASH" 1800) {
            $hashLine = Find-Line $sampleLog "SAMPLE_HASH"
            $winLine = Find-Line $sampleLog "win: all 3 pickups collected"
            Write-Host "  $($hashLine.Trim())"
            Write-Host "  $($winLine.Trim())"
            Stop-GameRun $p
            $ok = [bool]$winLine
            $r = Run-Captured "python" @("tools/verify_sample_golden.py", "sample_golden.ppm",
                "sample_run.log", "examples/05_game/golden_hash.txt",
                "--width", "1280", "--height", "720")
            if ($r.Exit -ne 0) { $ok = $false }
            if ($ok) {
                Record "05_game" "PASS" "$($hashLine.Trim()) + win line + golden verified"
            } else {
                Record "05_game" "FAIL" "$($hashLine.Trim())`nverify: $(($r.Out -split [char]10 | Select-Object -Last 6) -join "`n")"
            }
        } else {
            Stop-GameRun $p
            Record "05_game" "FAIL" "SAMPLE_HASH never appeared within 1800s — see sample_run.log"
        }
    }

    # 7d. Optional: validation-layer re-runs (CI does these; with the
    # SDK's Khronos layer installed here they carry real weight — the
    # m0-t11 sign-off found three engine bugs this way).
    Write-Host ""
    Write-Host "--- 7d. optional: --validation re-runs (not run by default) ---"
    Write-Host "For the full m0-t11 treatment, run each demo again with:"
    Write-Host "  goose run examples/04_physics/game.goose -- --validation"
    Write-Host "  goose run examples/05_game/game.goose -- --validation"
    Write-Host "(same poll+kill pattern; record any VUID lines in the checklist)"
    Write-Host ""
} finally {
    Stop-Transcript | Out-Null
}

# --- Summary -------------------------------------------------------------------
Write-Host ""
Write-Host "================ SUMMARY ================"
$script:results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$hardFails = @($script:results | Where-Object { $_.Result -eq "FAIL" })
Write-Host "log: $logPath"
Write-Host "Next: attach the log + golden .ppm files to the M7-T6 record commit and"
Write-Host "fill in the Windows sign-off table in docs/checklists/m7-t6-windows-macos.md."
if ($hardFails.Count -eq 0) {
    Write-Host "ALL GREEN (skips/INFO noted above are expected on a real-GPU host)"
    exit 0
} else {
    Write-Host "$($hardFails.Count) FAILING STEP(S) — record them in the checklist"
    exit 1
}

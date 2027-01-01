# Apollo-Quick-Resume: suspend_game.ps1 (state-cmd Undo / on disconnect or client sleep)
# Portable: loads QuickSuspendCommon.ps1 from the same folder.

$ErrorActionPreference = "Continue"
. (Join-Path $PSScriptRoot "QuickSuspendCommon.ps1")

Initialize-QuickSuspendNative

$mutex = New-Object System.Threading.Mutex($false, $Script:MutexName)
$hasLock = $false
try {
    $hasLock = $mutex.WaitOne(8000)
    if (-not $hasLock) {
        Write-QSLog "SUSPEND skipped: could not acquire mutex within 8s" "WARN"
        exit 0
    }

    # 1. Preserve any still-alive entries (prevents double-trigger from overwriting with [])
    $existing = @(Read-QSState)
    $merged = @()
    $knownPids = @{}
    foreach ($e in $existing) {
        $ep = Get-Process -Id $e.Pid -ErrorAction SilentlyContinue
        if ($ep -and (Test-SameProcess -Process $ep -Entry $e)) {
            $merged += $e
            $knownPids[[int]$e.Pid] = $true
        }
    }

    # 2. Discover running games
    $games = @(Get-TargetGames)
    Write-QSLog "SUSPEND triggered (existing=$($merged.Count), found=$($games.Count))"

    foreach ($p in $games) {
        if ($knownPids.ContainsKey([int]$p.Id)) {
            Write-QSLog "Skipping already tracked: $($p.ProcessName) (PID $($p.Id))"
            continue
        }

        try {
            $hwnd = $p.MainWindowHandle
            $startTime = ""
            try { $startTime = $p.StartTime.ToString("o") } catch {}
            $origPriority = "Normal"
            try { $origPriority = $p.PriorityClass.ToString() } catch {}

            # Decide Suspend vs safe Pause
            $modInfo = Get-ModuleInspection -Process $p
            $reason = ""
            if ($p.ProcessName -match $Script:ForceSuspendPattern) {
                $action = "Suspend"; $reason = "ForceSuspendPattern"
            } elseif ($p.ProcessName -match $Script:ForcePausePattern) {
                $action = "Pause"; $reason = "ForcePausePattern"
            } elseif ($modInfo.HasAntiCheat) {
                $action = "Pause"; $reason = "AntiCheat detected"
            } elseif (-not $modInfo.Inspected) {
                $action = "Pause"; $reason = "Protected/elevated (cannot inspect modules)"
            } elseif ($modInfo.IsDX12) {
                $action = "Pause"; $reason = "DirectX 12 auto-detected"
            } else {
                $action = "Suspend"; $reason = "Non-DX12 single-player"
            }

            $minimized = [QuickSuspendNative]::MinimizeWindowSafe($hwnd, 1500)
            Write-QSLog "$($p.ProcessName) (PID $($p.Id), HWND $hwnd): minimized=$minimized, decision=$action ($reason)"

            $wasMuted = $false
            $mutedByScript = $false
            $priorityChanged = $false

            if ($action -eq "Suspend") {
                # Close Big Picture FIRST so it does not poke focus/overlay after the game is frozen
                if (Get-Process -Name "steam" -ErrorAction SilentlyContinue) {
                    Start-Process "steam://close/bigpicture"
                }

                # Give Apollo time to finish tearing down the virtual display and switching to main monitor
                $settleMs = if ($modInfo.IsDX12 -or ($p.ProcessName -match $Script:ForceSuspendPattern)) {
                    $Script:DX12SuspendSettleMs
                } else {
                    350
                }
                Write-QSLog "$($p.ProcessName) (PID $($p.Id)): waiting ${settleMs}ms for display/swapchain settle before NtSuspendProcess"
                Start-Sleep -Milliseconds $settleMs

                $p.Refresh()
                if ($p.HasExited) {
                    Write-QSLog "$($p.ProcessName) (PID $($p.Id)) exited during settle wait; skipping"
                    continue
                }

                $status = [QuickSuspendNative]::SuspendProcessById($p.Id)
                if ($status -ne 0) {
                    Write-QSLog "NtSuspendProcess failed (status=$status) for $($p.ProcessName) (PID $($p.Id)); falling back to Pause" "WARN"
                    $action = "Pause"
                }
            }

            if ($action -eq "Pause") {
                [bool]$sessionFound = $false
                if ([QuickSuspendNative]::SetProcessAudioMute($p.Id, $true, [ref]$wasMuted, [ref]$sessionFound)) {
                    if ($sessionFound -and -not $wasMuted) { $mutedByScript = $true }
                }
                try {
                    if ($p.PriorityClass -ne [System.Diagnostics.ProcessPriorityClass]::Idle) {
                        $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Idle
                        $priorityChanged = $true
                    }
                } catch {}
                Write-QSLog "$($p.ProcessName) (PID $($p.Id)): Pause applied (muted=$mutedByScript, wasMuted=$wasMuted, priorityIdle=$priorityChanged)"
            } else {
                Write-QSLog "$($p.ProcessName) (PID $($p.Id)): Suspended OK"
            }

            $merged += [PSCustomObject]@{
                Pid              = [int]$p.Id
                Name             = $p.ProcessName
                StartTime        = $startTime
                Hwnd             = $hwnd.ToInt64()
                Action           = $action
                Reason           = $reason
                WasMuted         = $wasMuted
                MutedByScript    = $mutedByScript
                OriginalPriority = $origPriority
                PriorityChanged  = $priorityChanged
            }
            $knownPids[[int]$p.Id] = $true
        } catch {
            Write-QSLog "Error handling $($p.ProcessName) (PID $($p.Id)): $_" "ERROR"
        }
    }

    Write-QSState -Entries $merged

    # Close Big Picture UI only if Steam is actually running (so we never launch Steam by accident)
    if (Get-Process -Name "steam" -ErrorAction SilentlyContinue) {
        Start-Process "steam://close/bigpicture"
    }
} finally {
    if ($hasLock) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

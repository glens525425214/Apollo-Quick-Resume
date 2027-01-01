# Apollo-Quick-Resume: resume_game.ps1 (state-cmd Do / on client reconnect)
# Portable: loads QuickSuspendCommon.ps1 from the same folder.
# Tip: pass -NoDelay when running manually from the desktop for instant restore.

param(
    [switch]$NoDelay
)

$ErrorActionPreference = "Continue"
. (Join-Path $PSScriptRoot "QuickSuspendCommon.ps1")

Initialize-QuickSuspendNative

$mutex = New-Object System.Threading.Mutex($false, $Script:MutexName)
$hasLock = $false
try {
    $hasLock = $mutex.WaitOne(8000)
    if (-not $hasLock) {
        Write-QSLog "RESUME skipped: could not acquire mutex within 8s" "WARN"
        exit 0
    }

    $items = @(Read-QSState)
    if (-not $items -or $items.Count -eq 0) {
        Write-QSLog "RESUME triggered: no saved games -> opening Big Picture"
        Start-Process "steam://open/bigpicture"
        exit 0
    }

    Write-QSLog "RESUME triggered: $($items.Count) saved entr(ies)"

    # Wait for Apollo's virtual display to finish initializing before waking/restoring DX12 games
    if (-not $NoDelay) {
        $hasForceSuspend = @($items | Where-Object { $_.Name -match $Script:ForceSuspendPattern }).Count -gt 0
        $waitMs = if ($hasForceSuspend) { $Script:DX12ResumeSettleMs } else { 800 }
        Start-Sleep -Milliseconds $waitMs
    }

    $restoredAny = $false
    $stillFrozen = @()

    foreach ($item in $items) {
        try {
            $p = Get-Process -Id $item.Pid -ErrorAction SilentlyContinue
            if (-not $p -or -not (Test-SameProcess -Process $p -Entry $item)) {
                Write-QSLog "Pruning stale entry: $($item.Name) (PID $($item.Pid))"
                continue
            }

            $action = if ($item.PSObject.Properties['Action'] -and $item.Action) { $item.Action } else { "Suspend" }

            if ($action -eq "Suspend") {
                $status = [QuickSuspendNative]::ResumeProcessById($p.Id)
                if ($status -ne 0) {
                    Write-QSLog "NtResumeProcess failed (status=$status) for $($p.ProcessName) (PID $($p.Id))" "ERROR"
                    $stillFrozen += $item
                    continue
                }
                Write-QSLog "Resumed suspended process: $($p.ProcessName) (PID $($p.Id))"
                Start-Sleep -Milliseconds 300
            } else {
                if ($item.PSObject.Properties['PriorityChanged'] -and $item.PriorityChanged -and $item.OriginalPriority) {
                    try {
                        $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::$($item.OriginalPriority)
                    } catch {}
                }
                $shouldUnmute = ($item.PSObject.Properties['MutedByScript'] -and $item.MutedByScript) -or ($item.PSObject.Properties['WasMuted'] -and $item.WasMuted)
                if ($shouldUnmute) {
                    [bool]$wm = $false
                    [bool]$sf = $false
                    $unmuted = [QuickSuspendNative]::SetProcessAudioMute($p.Id, $false, [ref]$wm, [ref]$sf)
                    if (-not $unmuted) {
                        Start-Sleep -Milliseconds 400
                        $unmuted = [QuickSuspendNative]::SetProcessAudioMute($p.Id, $false, [ref]$wm, [ref]$sf)
                    }
                    Write-QSLog "Audio unmute for $($p.ProcessName) (PID $($p.Id)): ok=$unmuted, sessionFound=$sf"
                }
                Write-QSLog "Restored paused process: $($p.ProcessName) (PID $($p.Id))"
                Start-Sleep -Milliseconds 150
            }

            $restoredAny = $true

            # Close Steam Big Picture if it is lingering and give it time to release gamepad hooks
            if (Get-Process -Name "steam" -ErrorAction SilentlyContinue) {
                Start-Process "steam://close/bigpicture"
                Start-Sleep -Milliseconds 500
            }

            # Resolve window handle: prefer saved HWND if still valid & owned by this PID
            $hwnd = [IntPtr]::Zero
            if ($item.PSObject.Properties['Hwnd'] -and $item.Hwnd) {
                $savedHwnd = [IntPtr]([long]$item.Hwnd)
                if ([QuickSuspendNative]::WindowBelongsToPid($savedHwnd, $p.Id)) {
                    $hwnd = $savedHwnd
                }
            }
            if ($hwnd -eq [IntPtr]::Zero) {
                $p.Refresh()
                $hwnd = $p.MainWindowHandle
            }

            if ($hwnd -ne [IntPtr]::Zero) {
                $ok = [QuickSuspendNative]::ForceForeground($hwnd)
                Start-Sleep -Milliseconds 150
                $clickOk = [QuickSuspendNative]::ClickWindowCornerSafe($hwnd)
                if (-not $ok -or -not $clickOk) {
                    Start-Sleep -Milliseconds 400
                    $ok = [QuickSuspendNative]::ForceForeground($hwnd)
                    Start-Sleep -Milliseconds 100
                    $clickOk = [QuickSuspendNative]::ClickWindowCornerSafe($hwnd)
                }
                Write-QSLog "Focus restored for $($p.ProcessName) (HWND $hwnd): fgOk=$ok, clickOk=$clickOk"
            } else {
                Write-QSLog "No window handle found to restore for $($p.ProcessName) (PID $($p.Id))" "WARN"
            }
        } catch {
            Write-QSLog "Error restoring $($item.Name) (PID $($item.Pid)): $_" "ERROR"
            $stillFrozen += $item
        }
    }

    Write-QSState -Entries $stillFrozen

    if (-not $restoredAny) {
        Write-QSLog "No live games restored -> opening Big Picture"
        Start-Process "steam://open/bigpicture"
    }
} finally {
    if ($hasLock) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

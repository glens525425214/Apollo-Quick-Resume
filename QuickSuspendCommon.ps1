# Shared helpers for Apollo-Quick-Resume (suspend_game.ps1 & resume_game.ps1).
# Portable: stores state and logs next to this script ($PSScriptRoot).
#
# Features:
#   - Mutex locking (prevents races & double-trigger corruption)
#   - Rotating diagnostic log (quick_suspend.log)
#   - Safe Win32 process suspend/resume (OpenProcess/CloseHandle, exact NTSTATUS)
#   - Reliable window minimize (SW_SHOWMINNOACTIVE -> SW_MINIMIZE, polls IsIconic)
#   - Reliable window restore/focus (AttachThreadInput + GetCurrentThreadId + ClientToScreen click)
#   - Auto-detection of DirectX 12 (d3d12.dll / D3D12Core.dll) & anti-cheat -> safe Pause fallback
#   - Symmetric display-switch settle delays for DX12 ForceSuspend titles (e.g. God of War Ragnarok)
#   - Per-process Core Audio mute/unmute (COM GUIDs & vtable verified against Windows SDK 10.0.26100.0)
#   - CPU priority throttling to Idle during Pause, restoring OriginalPriority on Resume
#   - PID + ProcessName + StartTime + HWND verification to prevent PID reuse & orphaned frozen games

$Script:ScriptDir       = $PSScriptRoot
$Script:StateFile       = Join-Path $Script:ScriptDir "suspended_pids.json"
$Script:LogFile         = Join-Path $Script:ScriptDir "quick_suspend.log"
$Script:MaxLogBytes     = 200KB
$Script:MutexName       = "Local\ApolloQuickSuspendLock"

# Always Pause (minimize + mute + Idle priority, NO NtSuspendProcess) for these process names (regex)
$Script:ForcePausePattern   = "^$"
# Force Suspend even if d3d12.dll is detected (waits $DX12SuspendSettleMs after display switch!)
# Verified working with God of War Ragnarok (GoWR): GPU 97.8% -> 0%, CPU 31.3% -> 1.8%
$Script:ForceSuspendPattern = "^(GoWR)$"
# Extra delay (ms) before freezing ForceSuspend DX12 games so Apollo finishes switching monitors first
$Script:DX12SuspendSettleMs = 3500
# Delay (ms) before waking ForceSuspend DX12 games so Apollo finishes initializing virtual display
$Script:DX12ResumeSettleMs  = 1200

# Standard library paths to recognize games
$Script:GamePathPattern = "(?i)\\(steamapps\\common|Epic Games|GOG Galaxy\\Games|GOG Games|Games|Repack|Ubisoft\\Ubisoft Game Launcher\\games|EA Games|Riot Games|Battle\.net|XboxGames|WindowsApps)\\"

# Non-game helpers, launchers, overlays, crash handlers, anti-cheat, browsers, tools
$Script:ExcludeNamePattern = "(?i)^(steam|steamwebhelper|steamservice|GameOverlayUI|EpicGamesLauncher|EpicWebHelper|GalaxyClient|GalaxyClientService|upc|UplayWebCore|EADesktop|EABackgroundService|Battle\.net|Playnite(\..+)?|explorer|Taskmgr|SearchHost|TextInputHost|StartMenuExperienceHost|ShellExperienceHost|sunshine|sunshinesvc|apollo|obs64|RadeonSoftware|AMDRSServ|RTSS|MSIAfterburner|LosslessScaling|wallpaper(32|64)|ui32|Discord|Telegram|firefox|chrome|thorium|msedge|msedgewebview2|Antigravity|Code|Cursor|powershell|pwsh|cmd|WindowsTerminal|EasyAntiCheat(_EOS)?|BEService|vgc|vgk|CrashReport.*|CrashHandler.*|UnityCrashHandler.*|REDprelauncher|.*Launcher.*|Setup.*|unins\d+|vc_redist.*)$"

# Anti-cheat indicators (modules) -> never call NtSuspendProcess
$Script:AntiCheatModulePattern = "(?i)(EasyAntiCheat|BattlEye|BEClient|vgk|vgc|ACE-Base|mhyprot|GameGuard|nProtect|xigncode)"

function Write-QSLog {
    param([string]$Message, [string]$Level = "INFO")
    try {
        if ((Test-Path $Script:LogFile) -and (Get-Item $Script:LogFile).Length -gt $Script:MaxLogBytes) {
            $lines = Get-Content -Path $Script:LogFile -Tail 400 -ErrorAction SilentlyContinue
            Set-Content -Path $Script:LogFile -Value $lines -Encoding UTF8 -ErrorAction SilentlyContinue
        }
        $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff")
        Add-Content -Path $Script:LogFile -Value "[$ts] [$Level] $Message" -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

function Initialize-QuickSuspendNative {
    if ("QuickSuspendNative" -as [type]) { return }

    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Threading;

public static class QuickSuspendNative {
    // --- Process Suspend / Resume ---
    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const uint PROCESS_SUSPEND_RESUME = 0x0800;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("ntdll.dll", SetLastError = false)]
    private static extern int NtSuspendProcess(IntPtr processHandle);

    [DllImport("ntdll.dll", SetLastError = false)]
    private static extern int NtResumeProcess(IntPtr processHandle);

    public static int SuspendProcessById(int pid) {
        IntPtr h = OpenProcess(PROCESS_SUSPEND_RESUME | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return -Marshal.GetLastWin32Error();
        try {
            return NtSuspendProcess(h);
        } finally {
            CloseHandle(h);
        }
    }

    public static int ResumeProcessById(int pid) {
        IntPtr h = OpenProcess(PROCESS_SUSPEND_RESUME | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return -Marshal.GetLastWin32Error();
        try {
            return NtResumeProcess(h);
        } finally {
            CloseHandle(h);
        }
    }

    // --- Window Management ---
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT {
        public int X;
        public int Y;
    }

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern bool GetClientRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern bool ClientToScreen(IntPtr hWnd, ref POINT lpPoint);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    private static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out POINT lpPoint);

    [DllImport("user32.dll")]
    private static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, UIntPtr dwExtraInfo);

    private const uint MOUSEEVENTF_MOVE     = 0x0001;
    private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    private const uint MOUSEEVENTF_LEFTUP   = 0x0004;

    private const int SW_SHOW = 5;
    private const int SW_MINIMIZE = 6;
    private const int SW_SHOWMINNOACTIVE = 7;
    private const int SW_RESTORE = 9;

    public static bool WindowBelongsToPid(IntPtr hWnd, int pid) {
        if (hWnd == IntPtr.Zero || !IsWindow(hWnd)) return false;
        uint outPid;
        GetWindowThreadProcessId(hWnd, out outPid);
        return (int)outPid == pid;
    }

    public static bool IsGameSizedWindow(IntPtr hWnd) {
        if (hWnd == IntPtr.Zero || !IsWindowVisible(hWnd)) return false;
        if (IsIconic(hWnd)) return true;
        RECT r;
        if (!GetWindowRect(hWnd, out r)) return false;
        return (r.Right - r.Left) >= 320 && (r.Bottom - r.Top) >= 200;
    }

    public static bool MinimizeWindowSafe(IntPtr hWnd, int timeoutMs) {
        if (hWnd == IntPtr.Zero || !IsWindow(hWnd)) return false;
        if (IsIconic(hWnd)) return true;

        int half = Math.Max(250, timeoutMs / 2);
        ShowWindow(hWnd, SW_SHOWMINNOACTIVE);
        int elapsed = 0;
        while (elapsed < half) {
            if (IsIconic(hWnd)) return true;
            Thread.Sleep(50);
            elapsed += 50;
        }

        // Fallback for exclusive-fullscreen windows that ignore SW_SHOWMINNOACTIVE
        ShowWindow(hWnd, SW_MINIMIZE);
        elapsed = 0;
        while (elapsed < half) {
            if (IsIconic(hWnd)) return true;
            Thread.Sleep(50);
            elapsed += 50;
        }
        return IsIconic(hWnd);
    }

    public static bool ForceForeground(IntPtr targetHwnd) {
        if (targetHwnd == IntPtr.Zero || !IsWindow(targetHwnd)) return false;

        IntPtr fgHwnd = GetForegroundWindow();
        uint curTid = GetCurrentThreadId();
        uint fgPid, targetPid;
        uint fgTid = (fgHwnd != IntPtr.Zero) ? GetWindowThreadProcessId(fgHwnd, out fgPid) : 0;
        uint targetTid = GetWindowThreadProcessId(targetHwnd, out targetPid);

        bool attachedFg = false;
        bool attachedTarget = false;
        try {
            if (fgTid != 0 && fgTid != curTid) {
                attachedFg = AttachThreadInput(curTid, fgTid, true);
            }
            if (targetTid != 0 && targetTid != curTid && targetTid != fgTid) {
                attachedTarget = AttachThreadInput(curTid, targetTid, true);
            }

            if (IsIconic(targetHwnd)) {
                ShowWindow(targetHwnd, SW_RESTORE);
            } else {
                ShowWindow(targetHwnd, SW_SHOW);
            }
            BringWindowToTop(targetHwnd);
            SetForegroundWindow(targetHwnd);
        } finally {
            if (attachedTarget) AttachThreadInput(curTid, targetTid, false);
            if (attachedFg) AttachThreadInput(curTid, fgTid, false);
        }
        return !IsIconic(targetHwnd) && GetForegroundWindow() == targetHwnd;
    }

    // Sends a harmless mouse move + click inside the REAL game client area (via ClientToScreen)
    // so Windows, RawInput, and Steam Input definitively switch input focus to the game.
    public static bool ClickWindowCornerSafe(IntPtr targetHwnd) {
        if (targetHwnd == IntPtr.Zero || !IsWindow(targetHwnd) || IsIconic(targetHwnd)) return false;
        RECT cr;
        if (!GetClientRect(targetHwnd, out cr)) return false;
        int w = cr.Right - cr.Left;
        int h = cr.Bottom - cr.Top;
        if (w < 100 || h < 100) return false;

        POINT origin = new POINT { X = 0, Y = 0 };
        if (!ClientToScreen(targetHwnd, ref origin)) return false;

        int clickX = origin.X + Math.Min(40, w / 4);
        int clickY = origin.Y + Math.Min(40, h / 4);

        POINT oldPos;
        bool haveOld = GetCursorPos(out oldPos);
        try {
            SetCursorPos(clickX, clickY);
            Thread.Sleep(25);
            mouse_event(MOUSEEVENTF_MOVE, 2, 0, 0, UIntPtr.Zero);
            Thread.Sleep(25);
            mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, UIntPtr.Zero);
            Thread.Sleep(35);
            mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, UIntPtr.Zero);
            Thread.Sleep(25);
        } finally {
            if (haveOld) SetCursorPos(oldPos.X, oldPos.Y);
        }
        return GetForegroundWindow() == targetHwnd;
    }

    // --- Windows Core Audio Per-Process Mute (GUIDs & vtable verified from Windows SDK 10.0.26100.0) ---
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumerator {}

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, uint dwStateMask, out IntPtr ppDevices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppEndpoint);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
        [PreserveSig] int RegisterEndpointNotificationCallback(IntPtr pClient);
        [PreserveSig] int UnregisterEndpointNotificationCallback(IntPtr pClient);
    }

    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice {
        [PreserveSig] int Activate(ref Guid iid, uint dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        [PreserveSig] int OpenPropertyStore(uint stgmAccess, out IntPtr ppProperties);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
        [PreserveSig] int GetState(out uint pdwState);
    }

    [Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionManager2 {
        [PreserveSig] int GetAudioSessionControl(ref Guid AudioSessionGuid, uint StreamFlags, out IntPtr SessionControl);
        [PreserveSig] int GetSimpleAudioVolume(ref Guid AudioSessionGuid, uint StreamFlags, out IntPtr AudioVolume);
        [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator SessionEnum);
        [PreserveSig] int RegisterSessionNotification(IntPtr ClientNotification);
        [PreserveSig] int UnregisterSessionNotification(IntPtr ClientNotification);
        [PreserveSig] int RegisterDuckNotification([MarshalAs(UnmanagedType.LPWStr)] string sessionID, IntPtr duckNotification);
        [PreserveSig] int UnregisterDuckNotification(IntPtr duckNotification);
    }

    [Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionEnumerator {
        [PreserveSig] int GetCount(out int SessionCount);
        [PreserveSig] int GetSession(int SessionIndex, [MarshalAs(UnmanagedType.IUnknown)] out object SessionControl);
    }

    [Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionControl2 {
        // Inherited IAudioSessionControl vtable slots (9 methods)
        [PreserveSig] int GetState(out int pRetVal);
        [PreserveSig] int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        [PreserveSig] int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string value, ref Guid EventContext);
        [PreserveSig] int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        [PreserveSig] int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string value, ref Guid EventContext);
        [PreserveSig] int GetGroupingParam(out Guid pRetVal);
        [PreserveSig] int SetGroupingParam(ref Guid Override, ref Guid EventContext);
        [PreserveSig] int RegisterAudioSessionNotification(IntPtr NewNotification);
        [PreserveSig] int UnregisterAudioSessionNotification(IntPtr NewNotification);
        // IAudioSessionControl2 methods (exact SDK vtable order)
        [PreserveSig] int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        [PreserveSig] int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        [PreserveSig] int GetProcessId(out uint pRetVal);
        [PreserveSig] int IsSystemSoundsSession();
        [PreserveSig] int SetDuckingPreference(bool optOut);
    }

    [Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ISimpleAudioVolume {
        [PreserveSig] int SetMasterVolume(float fLevel, ref Guid EventContext);
        [PreserveSig] int GetMasterVolume(out float pfLevel);
        [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, ref Guid EventContext);
        [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
    }

    public static bool SetProcessAudioMute(int targetPid, bool mute, out bool wasMuted, out bool sessionFound) {
        wasMuted = false;
        sessionFound = false;
        IMMDeviceEnumerator enumerator = null;
        IMMDevice device = null;
        object mgrObj = null;
        IAudioSessionEnumerator sessions = null;
        try {
            enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumerator());
            if (enumerator.GetDefaultAudioEndpoint(0, 1, out device) != 0 || device == null) return false;
            Guid iidMgr = typeof(IAudioSessionManager2).GUID;
            if (device.Activate(ref iidMgr, 23, IntPtr.Zero, out mgrObj) != 0 || mgrObj == null) return false;
            IAudioSessionManager2 mgr = (IAudioSessionManager2)mgrObj;
            if (mgr.GetSessionEnumerator(out sessions) != 0 || sessions == null) return false;

            int count;
            if (sessions.GetCount(out count) != 0) return false;

            bool anyOk = false;
            bool firstRead = false;
            for (int i = 0; i < count; i++) {
                object ctlObj = null;
                try {
                    if (sessions.GetSession(i, out ctlObj) != 0 || ctlObj == null) continue;
                    IAudioSessionControl2 ctl2 = ctlObj as IAudioSessionControl2;
                    if (ctl2 == null) continue;
                    uint pid;
                    if (ctl2.GetProcessId(out pid) != 0) continue;
                    if ((int)pid != targetPid) continue;

                    ISimpleAudioVolume vol = ctlObj as ISimpleAudioVolume;
                    if (vol == null) continue;

                    sessionFound = true;
                    bool currentMute;
                    if (vol.GetMute(out currentMute) == 0 && !firstRead) {
                        wasMuted = currentMute;
                        firstRead = true;
                    }
                    Guid ctx = Guid.Empty;
                    if (vol.SetMute(mute, ref ctx) == 0) {
                        anyOk = true;
                    }
                } finally {
                    if (ctlObj != null) Marshal.ReleaseComObject(ctlObj);
                }
            }
            return anyOk;
        } catch {
            return false;
        } finally {
            if (sessions != null) Marshal.ReleaseComObject(sessions);
            if (mgrObj != null) Marshal.ReleaseComObject(mgrObj);
            if (device != null) Marshal.ReleaseComObject(device);
            if (enumerator != null) Marshal.ReleaseComObject(enumerator);
        }
    }
}
"@ -ErrorAction Stop
}

function Read-QSState {
    if (-not (Test-Path $Script:StateFile)) { return @() }
    try {
        $raw = Get-Content -Path $Script:StateFile -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) { return @() }
        if ($parsed -is [System.Array]) { return $parsed }
        return @($parsed)
    } catch {
        Write-QSLog "Failed to read state file: $_" "WARN"
        return @()
    }
}

function Write-QSState {
    param([array]$Entries)
    $tmp = "$Script:StateFile.tmp"
    if (-not $Entries -or $Entries.Count -eq 0) {
        if (Test-Path $Script:StateFile) { Remove-Item $Script:StateFile -Force -ErrorAction SilentlyContinue }
        return
    }
    $json = ConvertTo-Json -InputObject @($Entries) -Depth 4
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    Move-Item -Path $tmp -Destination $Script:StateFile -Force
}

function Test-SameProcess {
    param($Process, $Entry)
    if ($null -eq $Process -or $null -eq $Entry) { return $false }
    if ($Process.ProcessName -ne $Entry.Name) { return $false }
    if ($Entry.PSObject.Properties['StartTime'] -and $Entry.StartTime) {
        try {
            $savedTime = [DateTime]::Parse($Entry.StartTime).ToUniversalTime()
            $actualTime = $Process.StartTime.ToUniversalTime()
            if ([Math]::Abs(($actualTime - $savedTime).TotalSeconds) -gt 2) {
                return $false
            }
        } catch {}
    }
    return $true
}

function Get-ModuleInspection {
    param($Process)
    $result = @{ Inspected = $false; IsDX12 = $false; HasAntiCheat = $false }
    try {
        $mods = $Process.Modules
        $result.Inspected = $true
        foreach ($m in $mods) {
            $mn = $m.ModuleName
            if ($mn -match "(?i)^(d3d12|D3D12Core)\.dll$") { $result.IsDX12 = $true }
            if ($mn -match $Script:AntiCheatModulePattern) { $result.HasAntiCheat = $true }
        }
    } catch {
        $result.Inspected = $false
    }
    return $result
}

function Get-TargetGames {
    $fgHwnd = [QuickSuspendNative]::GetForegroundWindow()
    $fgPid = 0
    if ($fgHwnd -ne [IntPtr]::Zero) {
        [uint32]$tmpPid = 0
        [void][QuickSuspendNative]::GetWindowThreadProcessId($fgHwnd, [ref]$tmpPid)
        $fgPid = [int]$tmpPid
    }

    $candidates = @()
    $procs = Get-Process | Where-Object {
        $_.MainWindowHandle -ne [IntPtr]::Zero -and
        $_.ProcessName -notmatch $Script:ExcludeNamePattern
    }

    foreach ($p in $procs) {
        $path = $null
        try { $path = $p.Path } catch {}
        if (-not $path) { continue }

        $hwnd = $p.MainWindowHandle
        if (-not [QuickSuspendNative]::IsGameSizedWindow($hwnd)) { continue }

        $inLibrary = $path -match $Script:GamePathPattern
        $isDesktopForeground = ($p.Id -eq $fgPid) -and ($path -match "(?i)\\Desktop\\") -and ($path -notmatch "(?i)\\(chrome-win|fork)\\")

        if ($inLibrary -or $isDesktopForeground) {
            $candidates += $p
        }
    }
    return $candidates
}

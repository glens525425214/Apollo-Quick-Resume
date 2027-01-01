# Apollo-Quick-Resume

Console-like **Quick Resume** for **Apollo / Sunshine** game streaming on Windows — written in pure PowerShell + Win32/COM interop with **0 MB background RAM usage**.

When you put your handheld/client (Switch, Steam Deck, phone, TV) to sleep or disconnect, your game minimizes and freezes cleanly (**0% GPU / ~1% CPU**) while your main PC monitor turns back on to a clean desktop. When you reconnect, the game unfreezes and returns straight to focus.

## Real-World Result (*God of War Ragnarök*, DX12)

| State | GPU | CPU | RAM |
| :--- | ---: | ---: | ---: |
| Game paused in background (`Esc` / minimized) | **97.8%** | **31.3%** | 2,247 MB |
| **With Apollo-Quick-Resume** (`NtSuspendProcess` + settle delay) | **0%** | **1.8%** | 1,698 MB |

Tested with zero `D3D Device Crash` errors across display switches between Apollo's virtual display and a physical monitor.

## Features

- **Zero background footprint:** No tray app, no Electron, no AutoHotkey dependency.
- **Smart game detection:** Recognizes games across Steam, Epic, GOG, Ubisoft, EA, Xbox/WindowsApps, Battle.net, Riot, and custom `Games`/`Repack` folders.
- **DX12 & anti-cheat safety:** Auto-detects `d3d12.dll` / `D3D12Core.dll` and anti-cheat modules (`EasyAntiCheat`, `BattlEye`, `vgk`, etc.) — falls back to safe **Pause** (minimize + per-process audio mute + `Idle` CPU priority) instead of blindly freezing them.
- **Delayed DX12 Suspend (`ForceSuspendPattern`):** Freezes verified DX12 single-player titles (like `GoWR`) **only after** Apollo finishes switching displays (`3.5 s` settle on disconnect, `1.2 s` on reconnect), avoiding `D3D Device Crash: Device Not Currently Available`.
- **Reliable window & input focus restore:** Tracks saved `HWND` + `AttachThreadInput` + harmless client-area click (`ClientToScreen`) so games reclaim keyboard/mouse/gamepad focus.
- **Per-process Core Audio mute/unmute:** Clean `ISimpleAudioVolume` COM interop (GUIDs & vtable order verified against Windows SDK `10.0.26100.0`).
- **Bulletproof state tracking:** Named mutex, atomic JSON writes, `PID + ProcessName + StartTime + HWND` verification (prevents PID reuse & double-trigger corruption).
- **Rotating log:** Writes diagnostics to `quick_suspend.log` (auto-trimmed above 200 KB).

## Quick Install

1. Clone or extract this folder anywhere permanent (for example, `C:\Scripts\Apollo-Quick-Resume\`).
2. Run **PowerShell as Administrator**:

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Scripts\Apollo-Quick-Resume\install.ps1"
```

The installer will:
- Auto-detect `Apollo` or `Sunshine` `apps.json` (or pass `-AppsPath "C:\path\to\apps.json"`).
- Save a backup to `apps.json.bak`.
- Set `terminate-on-pause` to `false` on `Steam Big Picture` (or pass `-AppName "Your App"`).
- Wire `state-cmd` → `do` (`resume_game.ps1`) and `undo` (`suspend_game.ps1`).
- Restart the Apollo/Sunshine service.

> **Manual desktop restore:** If you ever want to unfreeze a game directly from your PC without waiting for the virtual display delay:
> ```powershell
> powershell -ExecutionPolicy Bypass -File ".\resume_game.ps1" -NoDelay
> ```

## Configuration (`QuickSuspendCommon.ps1`)

- `$Script:ForceSuspendPattern` — Regex of DX12 games verified to survive delayed `NtSuspendProcess` (default: `"^(GoWR)$"`). Test near a save/checkpoint before adding new titles!
- `$Script:ForcePausePattern` — Regex of games that should always use safe `Pause` instead of `NtSuspendProcess`.
- `$Script:DX12SuspendSettleMs` — Delay before freezing `ForceSuspendPattern` titles (default: `3500` ms).
- `$Script:DX12ResumeSettleMs` — Delay before resuming `ForceSuspendPattern` titles (default: `1200` ms).

## Notes & Troubleshooting

- **Do not freeze online/anti-cheat games** — leave them on automatic `Pause` (anti-cheat or server timeouts may kick you).
- **Gamepad buttons stuck on pause menu after reconnect?** On Windows + Apollo/Steam, disable **Steam Input** for that game (and check `SteamController_XBoxSupport` in Steam controller settings) so the game reads the virtual Xbox 360 (`XInput`) controller directly.
- **Diagnostics:** Check `quick_suspend.log` next to the scripts.

---

## Кратко на русском

**Apollo-Quick-Resume** — консольный **Quick Resume** для стриминга через **Apollo / Sunshine** на Switch, Steam Deck, телефон или ТВ (`0 MB` в фоне, чистый PowerShell).

* При отключении/сне клиента сворачивает и замораживает игру (**`GoWR`: GPU `97.8% → 0%`, CPU `31.3% → 1.8%`**), закрывает Steam Big Picture и возвращает основной монитор к чистому рабочему столу.
* При возврате размораживает игру и возвращает фокус ввода.
* Сам определяет **DX12** и **античиты** (безопасный режим `Pause` с глушением звука и `Idle`-приоритетом CPU), а для проверенных DX12-синглов вроде `GoWR` ждёт `3.5 сек` на переключение дисплея перед `NtSuspendProcess`.
* Установка в 1 команду (PowerShell от администратора): `powershell -ExecutionPolicy Bypass -File ".\install.ps1"`.

## License

[MIT](LICENSE)

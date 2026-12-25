# Windows 10 Slow-Boot Case Study & Diagnostic Script (`HKLM\SYSTEM\WPA` Bloat)

> **TL;DR:** A Dell Precision 7520 workstation on a SATA SSD degraded from 15–20s restarts to **4.5–11 minute** restarts over several months. Standard Windows tools (`Event Viewer Diagnostics-Performance`, `WPR boottrace`, `Safe Mode`, and `/sos`) could not see the bottleneck because it happened inside `ntoskrnl.exe` **before ETW/EventLog initialized**.  
> **Root Cause:** `137,161` orphaned sequential subkeys (`8DEC0AF1-0341-4b93-85CD-72606C2DF94C-7P-1` … `-7P-137161`) inside `HKLM\SYSTEM\WPA`.  
> **Result after offline WinRE cleanup:** Pre-EventLog kernel boot gap dropped from **`250.5s` (up to `630s`)** down to **`0.7s`**, and total restart time dropped to **`27 seconds`**.

---

## Case Study: Step-by-Step Troubleshooting Journey

**System Profile:** Dell Precision 7520 · Intel Xeon E3-1545M v5 · 32 GB RAM · HP SSD S700 500GB (SATA, SM2259XT DRAM-less) · NVIDIA Quadro M2200 (MXM) · Windows 10 Pro for Workstations 22H2 (Build 19045).

### Phase 1 — Initial Triage: Disk Space, SMART & SSD Speed
- **Hypothesis:** `C:` was nearly full (~10% free), throttling a DRAM-less `SM2259XT` SSD.
- **Checks:** `CrystalDiskInfo` & `CrystalDiskMark`.
- **Findings:**
  - `Health Status: Good (99%)`, zero bad/pending/reallocated sectors.
  - Sequential read (`561.5 MB/s`) and 4K random read (`20.25 MB/s`) recovered after freeing space on `C:`/`D:` and running TRIM.
  - `C7 Ultra DMA CRC Error Count` ticked from `0` to `1` once under stress, then stayed at `1` with zero `storahci`/`disk` reset errors (`129`/`153`/`51`/`11`) in `System` log.
- **Verdict:** SSD hardware was healthy.

### Phase 2 — Fixing Background Service Loops (`BITS` & Stale Emulator)
- **Checks:** Filtered `System` log (`Level = 1, 2`) via PowerShell.
- **Findings:**
  - `Service Control Manager 7024` / `Bits-Client 16392` (`0x8E5E0226`) + `DCOM 10010` firing in a 2-minute loop due to a corrupted `qmgr.db`.
  - `Service Control Manager 7000` failing on leftover `QMEmulatorService`.
- **Fix:** Reset `BITS` database (`%ProgramData%\Microsoft\Network\Downloader\*`) and deleted `QMEmulatorService`.
- **Verdict:** Errors cleared, but restart still took 4.5–11 minutes.

### Phase 3 — Isolating the Real Bottleneck (`Kernel-General 12` vs `Diagnostics-Performance 100`)
- **Findings:**
  - Comparing `Kernel-General` Event `12` embedded `StartTime` (`KeBootTime`) against `TimeCreated` (when ETW/EventLog flushed) revealed that **the entire 245s–630s delay occurred *before* EventLog, `WPR -boottrace`, `HAL 16` (IOMMU), `FilterManager`, and `Ntfs` even started**.
  - Once `EventLog` started, `volsnap` took `77 ms`, `Ntfs` took `220 ms`, and `Winlogon` opened the desktop in **`10–21 seconds`**.
  - **Safe Mode** took the exact same time (`~10 minutes`), ruling out user-mode apps, profiles, and non-essential services.
  - Temporarily switching `iaStorAC` → `storahci`, disabling `pwdrvio` & `Telemetry` boot-start, and setting `hypervisorlaunchtype off` did not remove the ~245s stall.

### Phase 4 — Independent Hardware Defect Caught via Dell `ePSA`
- **Checks:** Ran Dell Pre-Boot Diagnostics (`ePSA`).
- **Finding:** `PCIe - Training error VendorID-10DE DeviceID-1436 Link Degraded, maxWidth x16, negWidth x1` on the MXM `NVIDIA Quadro M2200` + `WHEA-Logger 17` on PCIe Root Port.
- **Fix:** Disassembled, cleaned dust/contacts on the MXM GPU, and reseated it.
- **Verification:** `DEVPKEY_PciDevice_CurrentLinkWidth` returned to **`16`** (`PCIe 3.0 x16`), and `WHEA` errors stopped completely — yet the `245.6s` early-kernel delay persisted.

### Phase 5 — The Crucial Clues: Hibernate Resume vs Cold Boot + 39-Boot History
- **Clue 1 (Hibernate Resume):** Checking `Kernel-Boot` `BootType = 0x2` (Resume from Hibernate) showed the exact same hardware resumed in **~26 seconds total**, proving neither the SSD nor SATA cable was stalling hardware initialization.
- **Clue 2 (39-Boot Historical Trend):** Parsing the last 39 `Kernel-General 12` records exposed steady multi-month growth:
  - `2026-09-13`: **`181.8s`**
  - `2026-09-22`: **`190.6s`**
  - `2026-10-12`: **`200.6s`**
  - `2026-10-29`: **`227.0s`**
  - `2026-11-12` → `2026-12-25`: **`245s – 256s`** (with occasional **`600s – 630s`** spikes)
- **Clue 3 (Thermal/Fan Noise):** `powercfg` revealed the active plan was `High performance` with `PROCTHROTTLEMIN = 100%` on AC, pinning the Xeon at max base clock (`2.90 GHz`) even at idle. Switching to `Balanced` dropped idle load and calmed the fan.

### Phase 6 — Smoking Gun Found in `HKLM\SYSTEM\WPA`
- Enumerating subkey counts across `HKLM\SYSTEM` stalled for **27 seconds** on a single branch: **`HKLM\SYSTEM\WPA`**.
- **Finding:** `HKLM\SYSTEM\WPA` contained **`137,161` sequential subkeys** named:
  `8DEC0AF1-0341-4b93-85CD-72606C2DF94C-7P-1` … `8DEC0AF1-0341-4b93-85CD-72606C2DF94C-7P-137161`
- Querying `SoftwareLicensingProduct` hung indefinitely while scanning them. Because `ntoskrnl.exe` parses `HKLM\SYSTEM\WPA` in early kernel initialization (before ETW/EventLog, `HAL 16`, or `/sos` display), the kernel spent 4+ minutes processing those `137,161` subkeys on every cold boot.

### Phase 7 — Safe Offline Remediation (WinRE) & Results
1. Verified BitLocker was off (`BitLockerProtection = 2`) before entering WinRE.
2. Booted into **WinRE Command Prompt**, backed up `SYSTEM` hive, loaded it offline, deleted `WPA`, and unloaded cleanly:
   ```cmd
   copy X:\Windows\System32\Config\SYSTEM X:\Windows\System32\Config\SYSTEM.bak_wpa
   reg load HKLM\OFFLINE X:\Windows\System32\Config\SYSTEM
   reg delete HKLM\OFFLINE\WPA /f
   reg unload HKLM\OFFLINE
   ```
3. Booted back into Windows, recreated `HKLM\SYSTEM\WPA` with `NT SERVICE\sppsvc` `FullControl`, and started `sppsvc`.
4. Verified Windows activation automatically restored (`Licensed`, `OEM_DM` channel).

---

## Before vs. After Benchmark

| Metric | Before Fix | After Fix |
|---|---|---|
| `HKLM\SYSTEM\WPA` subkeys | **`137,161`** | **`1 – 15`** (Normal) |
| Pre-EventLog Kernel Gap (`GapSec`) | **`245.6s – 256.9s`** (spikes to **`630.2s`**) | **`0.7s`** (verified across 3 consecutive boots) |
| Total Restart Time (Shutdown → Desktop) | **4.5 – 11 minutes** | **`27 seconds`** (`14.3s` firmware + `0.7s` gap + `10s` logon) |
| GPU PCIe Link Width | `x1` (Degraded) | **`x16` (PCIe 3.0)** |
| Idle Power Plan / CPU Min State | `High performance` (`100%`) | **`Balanced` (`5%`)** |

---

## Diagnostic Script (`Diagnose-SlowBoot.ps1`)

Run in PowerShell (works without Administrator privileges for read-only inspection):

```powershell
.\Diagnose-SlowBoot.ps1
```

Options:
- `-MaxBoots 20` — Inspect the last 20 boots instead of 10.
- `-AsObject` — Return structured PowerShell objects.
- `-AsJson` — Export the report as JSON.

### Run Unit Tests (Pester)

```powershell
Invoke-Pester .\tests\Diagnose-SlowBoot.Tests.ps1
```

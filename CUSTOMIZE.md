# SafeOff v0.8 - Portgame portability contract

Target: TrimUI Brick Pro TG4040, StockOS 1.1.1, Linux ARM64/glibc 2.17, stock SDL2/mali. Existing extrimui SFTPGo is optional for file-transfer control. Safe Shutdown supports native FAT32/exFAT with existing safety gates.

## Customize
- ZIP filename: arbitrary. Extract on PC, copy prepared files to SD. Update existing app rather than install a second copy. Keep protection-settings.txt, reboot-logs/ and other user data.
- Display label: edit label in config.json. Spaces are allowed in the display label.
- Launcher icon: replace icon.png (240x240 RGBA PNG recommended), or rename PNG and update icon in config.json. Icon is independent of SDL UI and core integrity.
- Launcher file: rename launch.sh to another safe ASCII .sh name and update launch in config.json. It resolves its own location and working directory.
- Outer folder: close SafeOff, then rename Apps/BrickPro-IRQ-Split to Apps/SafeOff or another safe ASCII name. Move the full tree including hidden files/settings/history. No hook edit required. StockOS MainUI has known unquoted path limitation: physical folder and launcher names must use ASCII letters, digits, underscores and hyphens (plus launcher .sh). Keep only one marked installation. Refresh Apps and open to confirm.
- Internal fixed roles: safeoff.id, irq-panel, backend scripts, BMP textures, CORE-SHA256SUMS, config.json, settings/history names and System/starts/BrickProIRQReport.sh. Do not rename these individually. Internal title and generic shield do not depend on launcher icon.

## Integrity
PACKAGE-SHA256SUMS is the delivery snapshot, including customizable presentation. Runtime CORE-SHA256SUMS excludes icon, config and launcher name. Corrupt/missing core refuses launch with per-file output and best-effort bounded last-integrity-error.txt. Restore known-good files, do not regenerate hashes for corrupt files. Boot hook verifies the marker and four scripts and refuses ambiguous discovery. This detects accidental corruption, not hostile replacement of code and manifest.

## Acceptance
Rename, alternate cwd, duplicate/missing identity, tampered core and UI independence are tested in isolated RAM. Direct shell paths with spaces do not certify MainUI. Physical opening through StockOS Apps and real reboot activation remain separate acceptance gates. No automatic reboot/poweroff.

## v0.8 profiles and rollback
Legacy two-line settings are Custom; Maximum appends mode=maximum; master OFF appends mode=off. Both preserve custom choices. Rollback to v0.7 or CP04 must explicitly restore a compatible backed-up settings file, respecting the user's intended OFF setting. Tabs are view-only; inactive Custom edits are presets. Do not blindly overwrite a user settings file on upgrade. Wi-Fi Delay 5s is paused and absent. Automatic Wake recovery and SD Sleep Protection are not certified or enabled.

IRQ wake recovery is a one-shot app-open reconciliation using RAM ownership and kernel evidence. It cannot guarantee protection while SafeOff is closed after resume. The retained boot hook is unchanged. No Wi-Fi delay or SD sleep remount is enabled.

CP06 shutdown guard is mandatory and part of the fixed core manifest. It is independent of both protection modes and requires no resident process. Do not rename or customize safe-shutdown.sh. USB data/unknown states, including ambiguous chargers, may block shutdown. A failed SD flag check is not permission to repair or clear flags automatically.

CP06 RC2 handles the verified stale gadget-state combination on TG4040 only. All protection remains mandatory for Safe Shutdown; no user-selectable bypass.

CP06 RC3 introduces no configurable bypass of shutdown guards. The UI refresh interval is 2000 ms and result freshness 5000 ms; real shutdown still depends on the unchanged RC2 backend. Cancel is the default on both confirmation pages.

RC4 changes only shutdown-page presentation and adds high-resolution status icons. RC3 refresh and confirmation behavior remain identical.

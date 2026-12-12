<div align="center">

<img src="BrickPro-IRQ-Split/icon.png" width="88" alt="SafeOff shield">

# SafeOff for TrimUI Brick Pro

**Check protection, investigate unexpected reboots and shut down safely.**

TrimUI Brick Pro TG4040 · StockOS 1.1.1 · ARM64 · Release candidate 0.8 RC8

**[lastest Releases (.zip)][(https://github.com/Bigfjsh/SafeOff/releases/download/v0.8-cp06-rc8/SafeOff-StockOS-0.8-CP06-RC8.zip)](https://github.com/Bigfjsh/SafeOff/releases)**

[Tiếng Việt](docs/README.vi.md) · [Install](#install) · [Release notes](https://github.com/Bigfjsh/SafeOff/releases/tag/v0.8-cp06-rc8) · [Build your own](BUILD.md)

<img src="docs/protected.png" width="720" alt="SafeOff dashboard showing verified Maximum Protection, IRQ Split and Console Guard">

</div>

## What SafeOff does

SafeOff shows which protections are actually running. It also keeps evidence from unexpected restarts so you can review what happened. These measures can reduce exposure to specific failure modes. A reduction in reboot frequency has yet to be measured.

| Feature | How to use it |
| --- | --- |
| **Maximum Protection** | Switch it on to request both IRQ Split and Console Guard. Look for **2 of 2 safeguards active**. |
| **Custom Protection** | Save your own combination. Editing presets while Maximum is active takes effect when you switch to Custom. |
| **SD Card Health** | Opening the app starts a quick read-only check. Press **A** for details, then **A** again to inspect FAT32 allocation tables. |
| **Reboot History** | Read incident reports, confidence levels and recent boot transitions. Evidence is collected when you open SafeOff. |
| **Safe Shutdown** | Review the connection and storage checks before confirming power-off. If blocked, finish transfers and resolve the displayed reason first. |
| **SFTPGo** | Control an existing compatible SFTPGo installation independently of your protection profile. |

<p align="center">
  <img src="docs/sd-quick.png" width="48%" alt="FAT32 quick check with an optional read-only scan">
  <img src="docs/console-drift.png" width="48%" alt="Protection incomplete because the console has returned to its original level">
</p>

*The previews use sample states rendered by the app at 1024 × 768.*

## Install

1. Download **SafeOff-StockOS-0.8-CP06-RC8.zip** from the link above. GitHub's **Code → Download ZIP** contains the developer project.
2. Extract the release on your PC. Back up your card, then connect the microSD to your PC after a safe shutdown.
3. Copy the app folder and startup script to the paths below. Merge with the existing folders on the card. Keep other apps and startup scripts in place.
4. Eject the card safely, insert it into the powered-off Brick Pro and start the device. Open **Apps → SafeOff**. Use the **D-pad** to navigate, **A** to select and **B** to go back.
5. Select **Maximum Protection** and turn it on to enable both safeguards. Switching tabs alone only changes the view.

```text
microSD/
├── Apps/
│   └── BrickPro-IRQ-Split/
│       ├── config.json
│       ├── launch.sh
│       └── … all other files from this folder
└── System/
    └── starts/
        └── BrickProIRQReport.sh
```

### Update or roll back

Close SafeOff first. Back up the entire installed app folder and `System/starts/BrickProIRQReport.sh` on your PC. Update the contents of the **existing** app folder, even if you renamed it to `SafeOff`. Keep just one installation. Preserve `protection-settings.txt`, `reboot-logs/`, your icon and any customized launcher name or settings. Copy the new launcher contents under your configured name. Update the matching startup script.

To roll back to RC7, restore the backed-up program files and matching startup script together. Keep your current settings and reports. See [customization and file integrity](CUSTOMIZE.md).

## Reading the results

- **Drift** means SafeOff found a changed value. **External** means the setting appears to be controlled elsewhere. **Unknown** means the app could not verify it.
- **No warnings** covers the FAT32 flags and available kernel evidence. The optional table scan can find mismatched FAT copies and invalid entries. For a full filesystem check or repair, back up your files and use a PC.
- **Confirmed**, **Suspected** and **Unknown** describe the available reboot evidence. A dirty card alone cannot identify the reboot cause. Reports are kept under `reboot-logs/` in the app folder. Remove device identifiers before sharing excerpts.

The startup hook applies the saved settings once and exits. SafeOff stops its workers on exit. Recovery after sleep depends on evidence available when the app opens or is already running. Multiple restarts between visits can leave gaps in the history.

## Develop and share

Fork SafeOff, change it and distribute your own builds under the [MIT license](LICENSE). Keep the copyright and permission notice with copies. The [DejaVu font terms](BrickPro-IRQ-Split/DejaVu-LICENSE.txt) apply separately.

[Build guide and tests](BUILD.md) · [Report a bug](https://github.com/Bigfjsh/SafeOff/issues) · [All releases](https://github.com/Bigfjsh/SafeOff/releases)

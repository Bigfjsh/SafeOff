# Build SafeOff for StockOS

Fork the repository, clone your fork and run the commands from its root. Building runs entirely on your PC. The app targets TrimUI Brick Pro TG4040, StockOS 1.1.1 and the system SDL2 renderer.

## Inputs

- Python 3.10 or later and Pillow. RC8 used Pillow 12.1.1.
- Zig with the AArch64 Linux GNU 2.17 target. The release was cross-compiled with a Zig 0.17.0 toolchain.
- SDL2 headers compatible with your device. Pass the directory containing `SDL.h`.
- The ARM64 `libSDL2-2.0.so.0` from your own StockOS installation or SDK. Use the actual library file. Its SHA-256 for the RC8 build was `401a283521800a2b6fcde3b90638b90dbf5f7601450db870934adf15d7512ade`.
- A directory with `DejaVuSans.ttf`, `DejaVuSans-Bold.ttf` and `DejaVuSansMono.ttf`.

## Build

Replace the sample paths with your local SDK and font paths. Use `--zig /path/to/zig` if needed.

```sh
python -m pip install Pillow==12.1.1
python build.py --include /path/to/SDL2/include --sdl /path/to/libSDL2-2.0.so.0 --fonts /path/to/dejavu
```

The build regenerates the texture atlas and font metrics, compiles the SDL2 panel, checks ELF architecture, dependencies and GLIBC versions, generates both SHA-256 manifests, and verifies the ZIP contents. The output is `build/SafeOff-StockOS.zip`. Different tools or fonts can change the archive digest.

## Code map

| Location | Responsibility |
| --- | --- |
| `irq-panel.c`, `reboot-ui.c` | SDL2 input, views and foreground workers |
| `render-panel.py`, `sd-health.inc` | Graphics generation and bounded read-only storage checks |
| `BrickPro-IRQ-Split/` | Launcher, boot policy, IRQ ownership, console state, shutdown and report collection |
| `System/starts/` | One-shot StockOS startup hook |

## Run shell fixtures

Use a disposable Linux environment with a POSIX shell and BusyBox-compatible utilities. Run from the project root. Each test works on an isolated copy under `/tmp`. The scripts simulate device files. The C tests in `verification/` target the isolated ARM64 test environment and require its synthetic system tree.

```sh
set -eu
for suite in rc8 profile irq-wake
do
    base=$(mktemp -d /tmp/brickpro-v07-fixture.XXXXXX)
    cp -R BrickPro-IRQ-Split "$base/"
    sh "verification/$suite-fixture.sh" "$base"
done
```

For contributions, include the device model, firmware, steps to reproduce, and the checks you ran. Remove serial numbers, network addresses and private paths from shared logs. Please keep ownership checks and test recovery against fixtures before trying a modified build on hardware.

# ra8-dap-ereader

[![ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-dap-ereader/ci.yml?branch=main&label=ci)](https://github.com/bsikar/ra8-dap-ereader/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![RA8P1 (CM85+CM33)](https://img.shields.io/badge/RA8P1-CM85%2BCM33-informational)
[![EIL: ra8-emulator](https://img.shields.io/badge/EIL-ra8--emulator-blueviolet)](https://github.com/bsikar/ra8-emulator)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Pure-Zig dual-core **Renesas RA8P1** product firmware, board BSP, first-party `fw_os` apps, and Rev 1.1 virtual handheld for the 6" E-Ink e-reader and portable/desktop audiophile DAP. Built on platform libraries from [`bsikar/ra8-firmware`](https://github.com/bsikar/ra8-firmware) with Rev 1.1 schematics and CAD in [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware).

## Architecture

<img src="docs/architecture.svg" alt="Dual-core RA8P1 architecture: Cortex-M85 running fw_os apps and hardware drivers, Cortex-M33 running the always-on fw_os_audio DSP daemon over lock-free IPC, and the emu/ virtual board plugin wired into ra8-emulator and ra8-dap-ereader-mcp" width="100%">

| Path | Role |
| :--- | :--- |
| `src/main.zig`, `src/cpu1_main.zig` | Cortex-M85 (`cpu0`) app entry point and Cortex-M33 (`cpu1`) zero-heap `fw_os_audio` DSP daemon |
| [`src/board/`](src/board/README.md) | RA8P1 BGA289 BSP (clocks, pinmux, linker scripts, MMIO, power/DMA) plus FAT32 state, `.RBOOK`, and `.fwapp` v3 services |
| `src/apps/` | First-party `fw_os` apps (`launcher`, [`reader`](src/apps/reader/README.md), `dap`, `camera`, `settings`, `files`) and `ui_gfx` TrueType renderer |
| [`parts/`](parts/README.md), [`emu/`](emu/README.md) | 25-IC Rev 1.1 virtual board (`parts/manifest.toml`), dual-core E2E/fault-soak suites, [Web UI (`--web`)](emu/WEB_HANDHELD.md), and `ra8-dap-ereader-mcp` |
| [`examples/hello_fwapp/`](examples/hello_fwapp/README.md), `tools/`, `verify.zon` | Third-party `.fwapp` v3 starter app, hygiene/parity/asset tools (`tools/`), test EPUBs (`content/library/`), and EIL contract |

On-device storage uses standard formats on microSD: JSON (`/STATE/DEVICE.JSN`, reader settings/notes), Extended M3U (`/STATE/FAVS.M3U`), drop-in TrueType (`/FONTS/*.TTF`), streaming EPUB/CBZ and pre-baked `.RBOOK` (`/BOOKS/`), StarDict / `.RDIC` dictionaries (`/DICTS/`), signed `.fwapp` v3 apps (`/APPS/`), and Ethos-U55 offline translation models ([`bsikar/fw-translate`](https://github.com/bsikar/fw-translate)).

## Power & Audio

<img src="docs/power_tree.svg" alt="Power distribution tree: dual USB-C PD controllers, private I2C_PD_LOCAL 2S charger, fuel gauge, LTC2954 supervisor, isolated EPD and camera rails, and gated portable/desktop headphone amplifier rails" width="100%">

<img src="docs/audio_signal_path.svg" alt="Audio signal path: digital I2S source mux, CPU1 zero-heap DSP pipeline, ES9039Q2M DAC, dual portable/desktop analog stages, Omron break-before-make output relays, and TLV320ADC5120 capture path" width="100%">

Hardware and firmware interlocks (relay break-before-make, 3.5 mm SE HV lockout, USB-PD >= 20 W desktop gate, thermal/LiPo clamps, wet-port inhibits, EPD/camera sequencing, and `LTC2954` `KILL#` latch) are specified in [`docs/safety_invariants.md`](docs/safety_invariants.md); cold-boot sequencing, I2C isolation, and live emulator fault knobs live in [`docs/bringup_and_debug.md`](docs/bringup_and_debug.md).

## Building & Testing

Requires **Zig 0.17.0** and Python 3 (pass `--fork=../ra8-emulator` to test against a local [`bsikar/ra8-emulator`](https://github.com/bsikar/ra8-emulator) checkout):

```sh
# Standalone & full host tests, formatting, and freestanding MRAM ELFs (-Demu-bridges=true for virtual handheld / web UI)
zig build test && zig build fmt-check
zig build test -Dfw-root=../ra8-firmware
zig build freestanding -Dfw-root=../ra8-firmware
zig build freestanding -Demu-bridges=true -Dfw-root=../ra8-firmware

# Live dual-core virtual twin, interactive Web UI & persistent SD MCP server (see emu/README.md & emu/WEB_HANDHELD.md)
zig build test-emu -Dwith-emu=true
zig build -Dwith-emu=true
zig build -Dwith-emu=true web
./zig-out/bin/ra8-dap-ereader-mcp --parts-dir parts --sd-image card.img --sd-writable
./zig-out/bin/ra8-dap-ereader-mcp --mcp-http --parts-dir parts --sd-image card.img --sd-writable

# Parity, hygiene, SBOM, and EPUB fixture checks
python3 tools/check_driver_parity.py --root . --fw-root ../ra8-firmware
python3 tools/check_ereader_hygiene.py --root .
python3 tools/gen_release_sbom.py --root . --selftest
python3 tools/verify_library_manifest.py --root . --expected-count 4
```

## License

MIT. See [`LICENSE`](LICENSE).

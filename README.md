# ra8-dap-ereader

[![ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-dap-ereader/ci.yml?branch=main&label=ci)](https://github.com/bsikar/ra8-dap-ereader/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![RA8P1 (CM85+CM33)](https://img.shields.io/badge/RA8P1-CM85%2BCM33-informational)
[![EIL: ra8-emulator](https://img.shields.io/badge/EIL-ra8--emulator-blueviolet)](https://github.com/bsikar/ra8-emulator)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Pure-Zig dual-core product firmware, RA8P1 board BSP, first-party `fw_os` apps, and Rev 1.1 virtual hardware models (`parts/`) for the RA8P1 E-Reader and portable/desktop audiophile DAP ([bsikar/ra8-dap-ereader](https://github.com/bsikar/ra8-dap-ereader)). Derived from [bsikar/ra8-hardware](https://github.com/bsikar/ra8-hardware) Rev 1.1 specs, built on reusable platform libraries from [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware) and shared contracts from [bsikar/ra8-target-model](https://github.com/bsikar/ra8-target-model), [bsikar/fw-rpc](https://github.com/bsikar/fw-rpc), and [bsikar/fw-translate](https://github.com/bsikar/fw-translate), emulated end-to-end via [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator) and [bsikar/zig-mcp](https://github.com/bsikar/zig-mcp), and verified with [bsikar/ra8-ci](https://github.com/bsikar/ra8-ci).

## Architecture

<img src="docs/architecture.svg" alt="Dual-core RA8P1 architecture: Cortex-M85 running fw_os apps and hardware drivers, Cortex-M33 running the always-on fw_os_audio DSP daemon over lock-free IPC, and the emu/ virtual board plugin wired into ra8-emulator and ra8-dap-ereader-mcp" width="100%">

| Path | Role |
| :--- | :--- |
| `src/main.zig` | Cortex-M85 (`cpu0`, MRAM `0x0201_0000`) entry point wiring `board_init.initCpu0Board()`, reusable `fw_*` libs, and 6 first-party apps |
| `src/cpu1_main.zig` | Cortex-M33 (`cpu1`, MRAM `0x020F_0000`) always-running `fw_os_audio` zero-heap DSP daemon wired via `board_init.initCpu1Board()` |
| [`src/board/`](src/board/README.md) | RA8P1 BGA289 BSP (`pinmux`, `clocks`, `linker_scripts`, `hal_mmio`, `startup`, `power_modes`, `dma_channels`, `bsp_bindings`, `board_init`) plus FAT32 state, `.RBOOK`, and `.fwapp` v3 services |
| `src/apps/` | First-party `fw_os` apps (`launcher`, [`reader`](src/apps/reader/README.md), `dap`, `camera`, `settings`, `files`) and `ui_gfx` (`fw_ttf` TrueType renderer) |
| [`parts/`](parts/README.md) | Declarative Rev 1.1 virtual hardware (`parts/manifest.toml`, `parts/board.zig`): 25 IC/panel models wired onto `RIIC0/1/2`, `SDHI1`, `SCI0`, `SCI5`, `SPI1`, `GPT10`, `CEU`, `SSIE1`, `ADC_B`, and `GPIO` |
| [`emu/`](emu/README.md) | Dual-core E2E boot, rewind (`history_frames=240`), fault-soak suites, `ra8-dap-ereader-mcp` server (stdio & `--mcp-http`), and [Virtual Handheld Web UI (`--web`)](emu/WEB_HANDHELD.md) |
| [`examples/hello_fwapp/`](examples/hello_fwapp/README.md) | Third-party `.fwapp` v3 (`"FWAP"` 224-byte `HeaderV3`) starter app and Python dev packer |
| `verify.zon` | Dual-core RA8P1 EIL verification contract for `ra8_verify` / `ra8_eil` |
| `tools/` | Verification gates (`check_driver_parity.py`, `check_ereader_hygiene.py`, `gen_release_sbom.py`, `verify_library_manifest.py`) and asset/upload tools (`optimize_rbook.py`, `build_dict_pack.py`, `push_elf_web.py`) |
| `content/library/` | 4 test EPUB fixtures (3 public-domain LFS books + 96-chapter synthetic stress fixture) |

### Reusable Platform Libraries (`-Dfw-root=<ra8-firmware>`)

Resolved from [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware) domain folders (`libs/{core,os,drivers,boards,hal,codecs,net,security}/`):

- **OS & Services (`libs/os/`):** `fw_os`, `fw_os_audio`, `fw_os_security`, `fw_os_sync`, `fw_os_diagnostics`, `fw_app`, `fw_fonts` (`literata_latin1.ttf`)
- **Codecs & Audio DSP (`libs/codecs/`, `libs/drivers/`):** `fw_ttf`, `fw_audio` (`dsp`, `lossless`, `lossy`)
- **Hardware Drivers (`libs/drivers/`):** `fw_drv_audio`, `fw_drv_display`, `fw_drv_power`, `fw_drv_camera`, `fw_drv_sensors`, `fw_drv_comms`, `fw_drv_rtc`

## On-Device Formats & Storage Layout

Custom binary formats are consolidated onto standard formats and shared ecosystem contracts:

| Asset / State | Path / Container | Details |
| :--- | :--- | :--- |
| Device state | `/STATE/DEVICE.JSN` | Unified RFC 8259 JSON consolidating Reader, DAP, Recent Activity, and Power Governor state (`src/board/device_state.zig`) |
| DAP favorites | `/STATE/FAVS.M3U` | Standard Extended M3U playlist (`src/board/dap_extras.zig`) |
| Reader prefs / notes / stats | RFC 8259 JSON | Zero-heap JSON persistence for reader settings, annotations, and reading stats (`src/apps/reader/`) |
| Typography | `fw_ttf` + `/FONTS/*.TTF` | Live 4-bit antialiased TrueType rasterization over embedded `literata_latin1.ttf` plus drop-in `.TTF`/`.OTF`/`.TTC` fallback from microSD or `NOR_FONTS_UI` XIP (`src/apps/ui_gfx/`) |
| Books & Manga | `/BOOKS/*.EPUB`, `.CBZ`, `.RBOOK` | Streaming EPUB/CBZ plus pre-baked `.RBOOK` (`"RBOK"` v1, `deflate_gray4` default, stored-payload CRC-32, longstrip/webtoon slicing via `tools/optimize_rbook.py`) |
| Dictionaries | `/DICTS/EN.RDIC` & StarDict | `"RDIC"` v1 binary pack with English and Japanese UTF-8 conjugation stemming (`tools/build_dict_pack.py`), plus uncompressed StarDict `.idx`/`.dict` |
| Third-party apps | `/APPS/*.FWAPP`, `/STATE/APPS.BIN` | Unified `"FWAP"` v3 224-byte `HeaderV3` contract shared with `ra8-firmware` `fw_app` and Ed25519 verification ([`examples/hello_fwapp/`](examples/hello_fwapp/README.md)) |
| Offline NPU translation | `NPU1` (`.npub`), `TMNT`, `TRN1` | Ethos-U55 model and translation sidecar probes aligned with `ra8-firmware` and [bsikar/fw-translate](https://github.com/bsikar/fw-translate) (`src/apps/reader/npu_model_probe.zig`) |

## Power & Audio

<img src="docs/power_tree.svg" alt="Power distribution tree: dual USB-C PD controllers, private I2C_PD_LOCAL 2S charger, fuel gauge, LTC2954 supervisor, isolated EPD and camera rails, and gated portable/desktop headphone amplifier rails" width="100%">

<img src="docs/audio_signal_path.svg" alt="Audio signal path: digital I2S source mux, CPU1 zero-heap DSP pipeline, ES9039Q2M DAC, dual portable/desktop analog stages, Omron break-before-make output relays, and TLV320ADC5120 capture path" width="100%">

Hardware and firmware interlocks (relay break-before-make, 3.5 mm SE HV lockout, USB-PD >= 20 W desktop gate, thermal tiers, 2S LiPo clamps, wet-port/wet-jack inhibits, camera reverse-order shutdown, EPD HV sequencing, and `LTC2954` `KILL#` latch) are specified in [`docs/safety_invariants.md`](docs/safety_invariants.md); cold-boot sequencing, I2C isolation, and live emulator fault knobs are detailed in [`docs/bringup_and_debug.md`](docs/bringup_and_debug.md).

## Building & Verification

Requires **Zig 0.17.0**:

```sh
# Standalone host tests & formatting
zig build test
zig build fmt-check

# Full 12-library host tests & dual-core freestanding MRAM ELFs
zig build test -Dfw-root=../ra8-firmware
zig build freestanding -Dfw-root=../ra8-firmware

# Live dual-core virtual twin, parts/ catalog & persistent SD MCP server
zig build test-emu -Dwith-emu=true
zig build -Dwith-emu=true
./zig-out/bin/ra8-dap-ereader-mcp --parts-dir parts --sd-image card.img --sd-writable
./zig-out/bin/ra8-dap-ereader-mcp --mcp-http --parts-dir parts --sd-image card.img --sd-writable

# Or run the standalone ra8_emulator CLI with declarative parts/ + writable SD
ra8_emulator run --parts-dir parts --sd-image card.img --sd-writable \
  zig-out/bin/ra8_dap_ereader_cpu0_m85.elf

# Hardware parity, hygiene, deterministic SBOM, and EPUB library gates
python3 tools/check_driver_parity.py --root . --fw-root ../ra8-firmware
python3 tools/check_ereader_hygiene.py --root .
python3 tools/gen_release_sbom.py --root . --selftest
python3 tools/verify_library_manifest.py --root . --expected-count 4
```

Pass `--fork=../ra8-emulator` to `zig build` when testing against a local [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator) checkout. At runtime, `ra8-dap-ereader-mcp` exposes `ereader_sd_attach`, `ereader_sd_eject`, and `ereader_control` (alongside firmware boot, stepping, EPD PNG capture, and touch tools; see [`emu/README.md`](emu/README.md) and [`emu/WEB_HANDHELD.md`](emu/WEB_HANDHELD.md)).

## License

MIT. See [`LICENSE`](LICENSE).

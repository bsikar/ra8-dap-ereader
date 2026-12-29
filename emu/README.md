# [bsikar/ra8-dap-ereader](https://github.com/bsikar/ra8-dap-ereader) Emulator Harness & MCP Server (`emu/`)

Host test harnesses, dual-core E2E suites, and the `ra8-dap-ereader-mcp`
entrypoint consuming the top-level Rev 1.1 virtual hardware catalog in
[`parts/`](../parts/README.md) (`ereader`, aliases `ereader-rev1`,
`ra8-dap-ereader`).

## Architecture

- [`parts/`](../parts/README.md): Declarative Rev 1.1 virtual hardware
  (`parts/manifest.toml`, `parts/board.zig`, `parts/board_controls.zig`) with
  25 IC/panel models wired onto real RA8P1 buses (`RIIC0/1/2`, `SDHI1`,
  `SCI0`, `SCI5`, `SPI1`, `GPT10`, `CEU`, `SSIE1`, `ADC_B`, `GPIO/IRQ`).
- `emu/driver_parity.zig`: Live `ra8p1` RIIC/GPIO parity suite proving
  `OPT4001`, `LIS2DTW12`, `DRV5032` Hall cover, and `XU316` match the
  mounted virtual hardware register contracts.
- `emu/scenarios.zig`: End-to-end Rev 1.1 safety-invariant, real-bus, and
  recovery suites running through `ra8.session.openWithRegistry`.
- `emu/e2e_boot.zig`: Live dual-core boot test loading compiled
  `zig-out/bin/ra8_dap_ereader_cpu0_m85.elf` (Cortex-M85) and
  `zig-out/bin/ra8_dap_ereader_cpu1_m33.elf` (Cortex-M33), verifying
  `1072x1448` EPD framebuffer output, telemetry, `faultReport`, and
  `mcp_main.zig` registry runners (`runWithRegistry` / `serveWithRegistry`).
- `emu/sd_persistence_e2e.zig`: Live `SDHI1` + FAT32 cold-reboot persistence,
  detached-SD honesty, safe-eject vs unsafe hot-eject fault detection,
  `IMX708`/`CEU` PGM camera save, `ESP32-C6` (`SCI0`) & `FSC-BT1058` (`SCI5`)
  AT radio telemetry, and `GPT10` frontlight PWM E2E suite.
- `emu/rewind_e2e.zig`: Live `history_frames = 240` capture, rewind, and
  restore E2E test plus `verify.zon` contract alignment checks.
- `emu/mcp_http_e2e.zig`: Live `--mcp-http` E2E test verifying RFC 9728
  well-known metadata, Bearer 401, JSON-RPC `"initialize"` / `"tools/list"`, SSE
  `: keepalive`, and `DELETE /mcp`.
- `emu/fault_soak.zig`: Automated dual-core fault-injection and soak suite
  covering `TPS651851` NACK recovery, `TMP1075` stuck-low thermal foldback,
  `OPT4001` CRC fault + dark-pocket Hall wake veto, `LIS2DTW12` freefall ->
  impact, `BQ25798` `I2C_PD_LOCAL` brownout, `XU316` mute/rate switches, and
  `history_frames = 240` rewind determinism.
- `emu/mcp_main.zig`, `emu/mcp_server.zig`, & `emu/mcp_protocol.zig`:
  `ra8-dap-ereader-mcp` CLI and JSON-RPC 2.0 server registering `ereader` in
  `ra8.board.BoardRegistry` with `--parts-dir`, persistent host FAT32 microSD
  images, and virtual camera PGM input.
- `emu/files_and_apps_e2e.zig` & `emu/full_device_e2e.zig`: End-to-end FAT32
  file manager, `.fwapp` v3 installer, reader/DAP cold-reboot persistence
  (`/STATE/DEVICE.JSN`), and full-device interactive suites.
- `emu/web_server.zig`, `emu/web_http.zig`, `emu/web_http_e2e.zig`,
  `emu/web_session.zig`, `emu/web_session_json.zig`, `emu/web_audio.zig`,
  `emu/web_png.zig`, `emu/web_sd.zig`, `emu/web_sd_fat.zig`, &
  `emu/web_ui.html`: Virtual Handheld HTTP/SSE server, dual-core session
  engine, audio tap ring, and streaming FAT32 microSD storage (see
  [`WEB_HANDHELD.md`](WEB_HANDHELD.md)).

## Running Live Dual-Core Boot, Persistent SD & MCP

```sh
# Build dual-core ELFs, run parts/ + emu/ integration tests, and install MCP binary
zig build freestanding -Dfw-root=../ra8-firmware
zig build test-emu -Dwith-emu=true
zig build -Dwith-emu=true

# Probe registered board + parts/manifest.toml (25 parts)
./zig-out/bin/ra8-dap-ereader-mcp --probe --parts-dir parts

# Run stdio MCP server with parts/ and a persistent writable FAT32 microSD image
./zig-out/bin/ra8-dap-ereader-mcp --parts-dir parts --sd-image card.img --sd-writable

# Create and persist a fresh 64 MiB FAT32 microSD image (+ optional virtual camera PGM)
./zig-out/bin/ra8-dap-ereader-mcp --parts-dir parts \
  --sd-image card.img --sd-new fat32:EREADER --sd-writable --cam-image scene.pgm

# Run over Streamable HTTP (--mcp-http) or standalone ra8_emulator CLI
./zig-out/bin/ra8-dap-ereader-mcp --mcp-http --parts-dir parts --sd-image card.img --sd-writable
ra8_emulator run --parts-dir parts --sd-image card.img --sd-writable \
  zig-out/bin/ra8_dap_ereader_cpu0_m85.elf
```

Pass `--fork=../ra8-emulator` to `zig build` when testing against a local
[bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator) checkout. When
`--sd-writable` is set alongside `--sd-image`, dirty FAT32 sectors flush
atomically back to the host `.img` on `ereader_sd_eject`, `ereader_reset`, or
session shutdown.

## MCP Tools (`ra8-dap-ereader-mcp`)

| Tool | Key Arguments | Purpose |
| :--- | :--- | :--- |
| `ereader_load_firmware` | `cpu0_elf`, optional `cpu1_elf` | Boot dual-core ELFs on `ereader` (`ra8p1`) and mount startup `--sd-image`/`--cam-image` assets |
| `ereader_run` | `rounds`, `cpu0_steps`, `cpu1_steps`, `until_epd_refresh`, `until_audio_playing` | Step CPU0/CPU1 in lockstep rounds |
| `ereader_sd_attach` | `image_path`, `size_mb`, `format_fat32`, `label`, `writable` | Mount a host FAT32 `.img` or format a fresh card on `SDHI1` |
| `ereader_sd_eject` | `sync_to_disk` (default `true`) | Eject microSD from `SDHI1` and atomically flush writable changes to disk |
| `ereader_control` | `cmd`, optional `arg` | Invoke any `parts/` `Mounted.control` knob (e.g. `pd.contract`, `thermal.temp_mc`, `sd.present`, `wifi.telemetry`, `bt.link`, `button.press`) |
| `ereader_peripheral_state` | *(none)* | Read live EPD, touch, PMIC, SDHI, audio/IPC, and board fault telemetry |
| `ereader_capture_epd` | `output_path`, `include_base64` | Capture `1072x1448` grayscale PNG of the `ED060KHE` framebuffer |
| `ereader_touch_tap` | `x`, `y`, `pressure`, `run_rounds` | Inject a `TT21100` touch tap and step through EPD refresh |
| `ereader_read_regs` / `ereader_read_mem` | `core` (`cpu0`\|`cpu1`), `address`, `length` | Inspect Cortex-M registers and memory |
| `ereader_reset` | *(none)* | Flush writable SD state and tear down the active session |

For the complete `Mounted.control` command catalog (`pd.contract`, `sd.present`,
`amp.jack`, `button.press`, `wifi.telemetry`, `bt.link`, `bt.connect`,
`faults.clear`, and more), see
[`parts/README.md`](../parts/README.md#runtime-control-knobs-mountedcontrol).

# `bsikar/ra8-dap-ereader` Emulator Harness & MCP Server (`emu/`)

Host test harnesses, dual-core E2E suites, and the MCP server entrypoint
(`ra8-dap-ereader-mcp`) that consume the top-level hardware virtual parts
in [`parts/`](../parts/README.md) (`ereader`, aliases `ereader-rev1`,
`ra8-dap-ereader`).

## Architecture

- [`parts/`](../parts/README.md): Top-level virtual PCB and hardware IC models
  (`parts/board.zig`, `parts/board_controls.zig`, `parts/manifest.toml`,
  `parts/root.zig`, `parts/epd_ed060khe.zig`, `parts/epd_spi_bridge.zig`,
  `parts/sdcard.zig`, `parts/esp32_c6.zig`, `parts/fsc_bt1058.zig`,
  `parts/es9039q2m.zig`, `parts/tlv320adc5120.zig`, `parts/amp_relay.zig`,
  `parts/xu316.zig`, `parts/camera.zig`, `parts/pca9306.zig`,
  `parts/tps651851.zig`, `parts/tps61165.zig`, `parts/tt21100.zig`,
  `parts/max17261.zig`, `parts/tps25751s.zig`, `parts/bq25798.zig`,
  `parts/tmp1075.zig`, `parts/opt4001.zig`, `parts/lis2dtw12.zig`,
  `parts/ltc2954.zig`, `parts/i2c_bus.zig`) wired onto real MCU buses
  (`RIIC0/1/2`, `SDHI1`, `SCI0`, `SCI5`, `SPI1`, `GPT10`, `CEU`, `SSIE1`,
  `ADC_B`, `GPIO/IRQ`).
- `emu/driver_parity.zig` & `emu/fw_cross_driver.zig`: Live `ra8p1`
  RIIC/GPIO parity suites proving `OPT4001`, `LIS2DTW12`, `DRV5032` Hall cover,
  and `XU316` work byte-identically with `fw_drv_sensors` and `fw_drv_audio`.
- `emu/scenarios.zig`: End-to-end Rev 1.1 safety-invariant & recovery test
  suite running through `ra8.session.openWithRegistry`.
- `emu/e2e_boot.zig`: Live dual-core boot test loading real compiled
  `zig-out/bin/ra8_dap_ereader_cpu0_m85.elf` (Cortex-M85) and
  `zig-out/bin/ra8_dap_ereader_cpu1_m33.elf` (Cortex-M33), executing real
  instructions on both cores, verifying `1072x1448` EPD framebuffer, telemetry,
  `faultReport`, and `mcp_main.zig` compatibility with `RA8EMU-1508`
  (`runWithRegistry`) and `RA8EMU-1509` (`serveWithRegistry`).
- `emu/rewind_e2e.zig`: Live `history_frames = 240` capture, rewind, and
  restore E2E test against `ra8-emulator` PR `#2359` (`CustomPart` SDK v2),
  plus `verify.zon` contract alignment checks.
- `emu/mcp_http_e2e.zig`: Live Mode-3 `--mcp-http` E2E test against
  `ra8-emulator` PR `#2358` verifying RFC 9728 well-known metadata, Bearer 401,
  `initialize`, `tools/list`, Cloudflare SSE `: keepalive`, and `DELETE /mcp`.
- `emu/fault_soak.zig`: Automated dual-core virtual-twin fault-injection &
  soak suite exercising `TPS651851` NACK recovery, `TMP1075` stuck-low thermal
  foldback/recovery, `OPT4001` CRC fault + dark-pocket Hall wake veto,
  `LIS2DTW12` freefall -> impact, `BQ25798` `I2C_PD_LOCAL` brownout warning,
  `XU316` host-mute + live rate switch, and `history_frames = 240` rewind
  determinism.
- `emu/mcp_main.zig`: Entrypoint (`zig build mcp` / `zig build mcp-http`)
  registering `ereader` in `ra8.board.BoardRegistry`.

## Running Live Dual-Core Boot & Integration Tests

```sh
zig build freestanding -Dfw-root=/path/to/ra8-firmware
zig build test-emu -Dwith-emu=true --fork /path/to/ra8-emulator
zig build mcp -Dwith-emu=true --fork /path/to/ra8-emulator -- --probe
```

## Live Control Knobs (`Mounted.control`)

| Command | Argument | Example |
|---|---|---|
| `pd.contract` | `<mv>,<ma>` (`0,0` disconnects) | `15000,3000` |
| `pd.wet` | `0` or `1` | `1` |
| `thermal.temp_mc` | milli-Celsius (`i32`) | `82000` |
| `thermal.stuck_low` | `0` or `1` | `1` |
| `pmic.nack` | `0` or `1` | `1` |
| `als.crc_fault` | `0` or `1` | `1` |
| `battery.set` | `<soc_pct>,<pack_mv>,<current_ma>` | `80,7850,-400` |
| `frontlight.set` | `<cool>,<warm>[,<freq_hz>]` | `600,400,25000` |
| `epd.fill` | `<gray 0..15>` | `6` |
| `epd.refresh` | `a2\|du\|gc4\|gc16\|glr16\|eclipse` | `gc16` |
| `amp.moisture` | `<jack35_mv>,<jack44_mv>` | `3300,1500` |
| `cam.af_target` | `<vcm_code 0..1023>` | `640` |
| `power.button_ms` | `<duration_ms>` | `2000` |
| `power.cycle` | *(empty)* | `""` |
| `sd.present` | `0` or `1` | `0` |
| `wifi.fault` | `timeout\|drop\|clear` | `drop` |
| `als.lux` | ambient illuminance (`u32` lux) | `140` |
| `accel.orientation` | `portrait\|landscape_cw\|portrait_inv\|landscape_ccw\|flat` | `landscape_cw` |
| `accel.drop` | `freefall\|impact\|clear` | `freefall` |
| `cover.set` | `open\|closed\|0\|1` | `closed` |
| `xu316.stream` | `<format>,<rate>` | `dsd_native,dsd512` |
| `xu316.volume` | `<half_db>,<muted 0\|1>` | `24,0` |
| `faults.clear` | *(empty)* | `""` |

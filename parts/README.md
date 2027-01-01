# Rev 1.1 Virtual Hardware Parts (`parts/`)

Self-contained virtual hardware models and declarative board manifest for
`bsikar/ra8-dap-ereader` (Rev 1.1 PCB on Renesas RA8P1 BGA-289).

Individual IC models in `parts/*.zig` have zero dependency on `ra8-emulator` so
each device compiles and runs standalone (`zig test parts/<ic>.zig`).
`parts/board.zig` wires the complete Rev 1.1 bus topology into
`ra8.board.CustomPart` (`ereader`, aliases `ereader-rev1`, `ra8-dap-ereader`)
using the `ra8-emulator` `MountHost`/`TickHost` peripheral hooks (`RIIC0/1/2`,
`SPI1`, `SCI0`, `SCI5`, `SDHI1`, `CEU`, `SSIE1`, `GPT10`, `ADC_B`, and `GPIO`
pin-edge IRQs), while `emu/` hosts E2E boot, soak, and MCP test harnesses.

## Rev 1.1 Bus & Pin Map

### Display, Frontlight & Touch

| Part | Source | Bus / Addr | Key Pins & Isolator | Role |
| :--- | :--- | :--- | :--- | :--- |
| `ED060KHE` | `epd_ed060khe.zig`, `epd_spi_bridge.zig` | `SPI1` (emu bridge; silicon GLCDC/Port-9) | `EPD_D0..D7`, `EPD_CKH` (`P515`), `EPD_SPH` (`P904`), `EPD_SPV` (`P513`) | `1072x1448` 16-gray Carta 1300 EPD panel (`0xF1..0xF4` full RLE + `0xF5` partial rect) |
| `TPS651851` | `tps651851.zig` | `I2C_PWR` (`RIIC2` @ `0x68`) | `PERIPH_5V_EN` (`P501`), `EPD_WAKEUP` (`P905`), `EPD_PWRUP` (`P906`), `EPD_VCOM_CTRL` (`P907`), `EPD_PWRGOOD` (`P500`), `EPD_INT_N` (`P001`); `U301 PCA9306` | EPD HV PMIC (`+22V/-20V/+15V/-15V/VCOM`) |
| `2x TPS61165` | `tps61165.zig` | `GPT10` PWM | `FL_COOL_PWM` (`P810`/GTIOC10A), `FL_WARM_PWM` (`P811`/GTIOC10B) | Dual cool/warm frontlight boost driver synced live from `GPT10` (`650 mW` cap, `6.5..100 kHz`) |
| `TT21100` | `tt21100.zig` | `I2C_SENS` (`RIIC0` @ `0x24`) | `TP_PWR_EN` (`P502`), `TP_XRES_N` (`P703`), `TP_INT_N` (`P000`/IRQ6-DS); `U304 PCA9306` | 1.8V capacitive multi-touch controller with HID commands |

### Storage & Radios

| Part | Source | Bus / Addr | Key Pins | Role |
| :--- | :--- | :--- | :--- | :--- |
| `microSD` | `sdcard.zig` | `SDHI1` | `SD_CLK..DAT3` (`P400..P405`), `SD_PWR_EN` (`P106`), `SD_IO_REQ` (`P414`), `SD_CD_N` (`P406`/IRQ31), `SD_READY` (`P407`) | Host-backed FAT32 image (`MountHost.sdhi` / `host_card`) + `SD_UNSAFE_HOT_EJECT` safety latch |
| `ESP32-C6` | `esp32_c6.zig` | `SCI0` UART + `SDHI0` | `TXD0_B` (`P603`), `RXD0_B` (`P602`), `WIFI_PWR_EN` (`P707`), `RADIO_RESET_REQ_N` (`P706`), `RADIO_BOOT` (`P601`), `RADIO_DATA_READY` (`P704`/IRQ26), `RADIO_HANDSHAKE` (`P705`) | Wi-Fi 6 AT/control engine with live RSSI, noise floor, SNR, channel, and link rate |
| `FSC-BT1058` | `fsc_bt1058.zig` | `SCI5` UART | `TXD5_C` (`PB03`), `RXD5_C` (`PB02`), `BT_PWR_EN` (`PB07`), `BT_RESET_N` (`PB04`), `BT_SYS_CTRL` (`PB01`) | Bluetooth 5.4 QCC5181 AT engine with `100 ms` `SYS_CTRL` sequence check and link telemetry |

### Audio, Relays & Camera

| Part | Source | Bus / Addr | Key Pins & Isolator | Role |
| :--- | :--- | :--- | :--- | :--- |
| `ES9039Q2M` | `es9039q2m.zig` | `I2C_SENS` (`RIIC0` @ `0x48`) + `SSIE1` TX | `AUDIO_DIG_EN` (`P712`), `AUDIO_AUX_EN` (`P107`), `AUDIO_FAULT_N` (`P008`); `U404 TCA9617B + U424 PCA9306` | Stereo reference DAC + real `SSIE1` PCM tap (RMS/peak/SNR/clock-lock/DC-fault) |
| `TLV320ADC5120` | `tlv320adc5120.zig` | `I2C_SENS` (`RIIC0` @ `0x4E`) + `SSIE1` RX (emu bridge) | `AUDIO_DIG_EN` (`P712`), `AUDIO_ADC_INT_N` (`PC13`/IRQ1); `U404 TCA9617B` | 2-ch audio ADC + `SSIE1` RX PCM capture bridge (silicon routes PCM to `XU316`) |
| `Amp / Relays` | `amp_relay.zig` | `GPIO` + `ADC_B` (`AN003`, `AN007`) | `AUDIO_OUT_SEL` (`PC15`), `AUDIO_MUTE_RELAY_N` (`P600`), `AUDIO_AUX_PG` (`PC14`), `AUDIO_DESK_EN` (`P809`), `AUDIO_HP_RAIL_SEL` (`P812`), `AUDIO_GAIN_SEL` (`P606`), `AUDIO_SRC_SEL0/1` (`P304/P305`), `HP_JACK_DET_35_N` (`P009`), `HP_JACK_DET_44_N` (`P010`), `JACK35_MOIST_ADC` (`P003`), `JACK44_MOIST_ADC` (`P007`) | Omron `K404`/`K405` break-before-make safety, 3.5 mm HV lockout, and jack moisture ADC |
| `XU316` | `xu316.zig` | `I2C_SENS` (`RIIC0` @ `0x42`) | `XU_CORE_EN` (`PB00`), `XU_RESET_N` (`P710`), `XU_CLK_SEL` (`P711`), `XU_INT_N` (`P012`/IRQ15), `USB_HUB_RESET_N` (`PD07`); `U404 TCA9617B` | USB Audio Class 2.0 (UAC2) bridge control target |
| `IMX708` + `DW9807` + `TPS61052` | `camera.zig`, `pca9306.zig` | `IIC1_CAM` (`RIIC1` @ `0x1A`/`0x0C`) + `CEU`; `I2C_PWR` (`RIIC2` @ `0x33`) | `CAM_PWR_EN` (`P415`), `FLASH_STROBE` (`P206`), `CAM_SHUTTER_N` (`P909`/IRQ21-DS); `U328 PCA9306` | Rear 12MP PDAF sensor (`CEU` virtual frame provider / host PGM loader), VCM AF, and flash/torch |

### Power, Thermal & Sensors

| Part | Source | Bus / Addr | Key Pins | Role |
| :--- | :--- | :--- | :--- | :--- |
| `MAX17261` | `max17261.zig` | `I2C_PWR` (`RIIC2` @ `0x36`) | `GAUGE_ALERT_N` (`P005`/IRQ10) | 2S fuel gauge (SoC, pack mV, cell delta, cycles, health, Coulomb tick) |
| `2x TPS25751S` | `tps25751s.zig` | `I2C_PWR` (`RIIC2` @ `0x20`, `0x21`) | `PD_PWR_GOOD` (`P411`), `PD_B_PWR_GOOD` (`PC05`), `PD_INT_N` (`P002`), `PD_B_INT_N` (`P312`), `WET_PORT_FAULT_N` (`P006`), `WET_PORT_B_FAULT_N` (`PC12`), `VBUS_DET` (`P408`), `USB_OTG_A/B_EN` (`PC09/PC08`) | Dual USB-C PD + wet-port controllers; Port A proxies `BQ25798` via `I2Cr`/`I2Cw` 4CC |
| `BQ25798` | `bq25798.zig` | `I2C_PD_LOCAL` (`0x6B` via `RIIC2@0x20`) | `CHG_CE_N` (`P308`), `CHG_INT_N` (`P004`/IRQ9), `CHG_STAT` (`P413`) | 2S NVDC buck-boost charger isolated from MCU multi-controller traffic |
| `TMP1075` | `tmp1075.zig` | `I2C_PWR` (`RIIC2` @ `0x49`) | `AUDIO_THERM_ALERT_N` (`P805`/IRQ30) | Audio hot-zone thermal sensor with hardware alert |
| `OPT4001` | `opt4001.zig` | `I2C_SENS` (`RIIC0` @ `0x44`) | `ALS_INT_N` (`P011`/IRQ16) | Ambient light sensor with 4-bit measurement CRC |
| `LIS2DTW12` | `lis2dtw12.zig` | `I2C_SENS` (`RIIC0` @ `0x18`) | `SENS_INT1` (`P306`/IRQ28) | 3-axis accelerometer (orientation, freefall, impact) |
| `LTC2954` | `ltc2954.zig` | `GPIO` | `POWER_BUTTON_N` (`P303`/IRQ29-DS), `POWER_KILL_N` (`P207`) | Always-on pushbutton supervisor and emergency `KILL#` latch |
| `DRV5032` | `board.zig` | `GPIO` | `COVER_INT_N` (`P412`/IRQ20-DS) | Hall-effect magnetic cover open/close wake sensor |

## Running with `ra8-emulator` & `ra8-dap-ereader-mcp`

### Standalone IC Unit Tests (No Emulator Dependency)

```sh
zig test parts/sdcard.zig
```

### Passing `parts/` and a Persistent microSD Image

`parts/manifest.toml` declares `[board]` (`name = "ra8-dap-ereader"`,
`base_mcu = "ra8p1"`, `sd_writable = true`) and all 25 custom Rev 1.1 `[[part]]`
entries in the exact schema parsed by
[bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator)
(`ra8.board.parts_manifest`).

```sh
# Run standalone ra8_emulator CLI with declarative parts directory + writable FAT32 SD image:
ra8_emulator zig-out/bin/ra8_dap_ereader_cpu0_m85.elf \
  --parts-dir parts --sd-image ./sdcard.img --sd-writable

# Run ereader MCP server over stdio with parts/ + writable SD image:
zig build mcp -Dwith-emu=true -- \
  --parts-dir parts --sd-image ./sdcard.img --sd-writable

# Run ereader MCP server over Streamable HTTP (--mcp-http):
zig build mcp-http -Dwith-emu=true -- \
  --parts-dir parts --sd-image ./sdcard.img --sd-writable
```

When `--sd-writable` (or `sd_writable = true` in `parts/manifest.toml`) is active
alongside `--sd-image <file>`, `ra8-emulator` loads the host `.img` via
`ra8.host.disk_file.read` at session open and atomically flushes dirty writes via
`ra8.host.disk_file.replace` on reset or session shutdown. CLI flags override
optional `sd_image` / `camera_image` / `sd_writable` defaults in `parts/manifest.toml`.

## Runtime Control Knobs (`Mounted.control`)

| Command | Argument | Description / Example |
| :--- | :--- | :--- |
| `pd.contract` | `<mv>,<ma>` | Negotiate Port A USB-PD contract (`15000,3000`; `0,0` disconnects) |
| `pd.wet` | `0\|1` | Inject/clear `TPS25751S` SBU liquid detection wet-port lockout (`1`) |
| `thermal.temp_mc` | `<milli_c>` | Set `TMP1075` audio hot-zone temperature in milli-Celsius (`82000`) |
| `thermal.stuck_low` | `0\|1` | Inject/clear `TMP1075` bus stuck-low fault (`1`) |
| `pmic.nack` | `0\|1` | Inject/clear `TPS651851` I2C NACK fault (`1`) |
| `als.lux` | `<lux>` | Set `OPT4001` ambient illuminance in lux (`140`) |
| `als.crc_fault` | `0\|1` | Inject/clear `OPT4001` 4-bit measurement CRC fault (`1`) |
| `battery.set` | `<soc>,<mv>,<ma>` | Set `MAX17261` / `BQ25798` pack SoC %, voltage mV, current mA (`80,7850,-400`) |
| `frontlight.set` | `<cool>,<warm>[,<hz>]` | Set `TPS61165` cool/warm permille (`0..1000`) and optional PWM Hz (`600,400,25000`) |
| `epd.fill` | `<gray 0..15>` | Stage uniform 4-bit grayscale fill into `ED060KHE` (`6`) |
| `epd.refresh` | `a2\|du\|gc4\|gc16\|glr16\|glr16_alt` | Commit EPD waveform refresh (`gc16`; enforces HV-ready guard) |
| `amp.moisture` | `<j35_mv>,<j44_mv>` | Set `AN003`/`AN007` headphone jack moisture ADC millivolts (`3300,1500`) |
| `amp.jack` | `<se35 0\|1>,<bal44 0\|1>` | Insert/remove 3.5 mm SE and 4.4 mm balanced headphone plugs (`0,1`) |
| `cam.af_target` | `<vcm 0..1023>` | Set `IMX708`/`DW9807` optical focus peak position (`640`) |
| `cam.shutter` | `0\|1` | Press/release `CAM_SHUTTER_N` (`P909` / IRQ21-DS) shutter button (`1`) |
| `cam.ov5640_populated` | `0\|1` | Toggle virtual `OV5640` legacy-sensor population test hook (`0`) |
| `button.press` | `<kind>[,<ms>]` | Timed press (`page_prev`, `page_next`, `vol_down`, `vol_up`, `cam_shutter`; default `80` ms) |
| `button.set` | `<kind>,<0\|1>` | Hold or release a hardware button (`vol_up,1`) |
| `power.button_ms` | `<duration_ms>` | Inject `LTC2954` pushbutton press duration in ms (`2000`) |
| `power.cycle` | *(empty)* | Cold-cycle `LTC2954` to clear latched `KILL#` shutdown |
| `sd.present` | `0\|1` | Insert (`1`) or hot-eject (`0`) microSD; flags `SD_UNSAFE_HOT_EJECT` if active |
| `wifi.fault` | `timeout\|drop\|clear` | Inject or clear `ESP32-C6` Wi-Fi link/transport faults (`drop`) |
| `wifi.telemetry` | `<rssi>,<noise>,<ch>,<mbps>` | Override live 2.4 GHz `ESP32-C6` RSSI/noise-floor/channel (1..14)/rate (<=143 Mbps) telemetry (`-54,-92,6,143`) |
| `bt.link` | `<rssi>,<txp>,<snr>,<lq>,<codec>,<kbps>[,<batt>]` | Override live `FSC-BT1058` BLE/A2DP link telemetry (`-62,4,28,94,LDAC,990,88`) |
| `bt.connect` | `<addr>,<name>[,<codec>[,<batt>]]` | Connect a simulated `FSC-BT1058` Bluetooth audio peer (`112233445566,FocalUtopia,LDAC,88`) |
| `accel.orientation` | `portrait\|landscape_cw\|portrait_inv\|landscape_ccw\|flat` | Set `LIS2DTW12` gravity orientation preset (`landscape_cw`) |
| `accel.drop` | `freefall\|impact\|clear` | Inject/clear `LIS2DTW12` freefall or impact event (`freefall`) |
| `cover.set` | `open\|closed\|0\|1` | Open or close `DRV5032` magnetic cover (`closed`) |
| `xu316.stream` | `<format>,<rate>` | Set `XU316` UAC2 host stream format and sample rate (`dsd_native,dsd512`) |
| `xu316.volume` | `<half_db>[,<muted 0\|1>]` | Set `XU316` UAC2 host volume and mute flag (`24,0`) |
| `faults.clear` | *(empty)* | Clear all latched hardware fault flags across all virtual ICs |

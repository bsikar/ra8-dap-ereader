# Hello `.fwapp` Starter Example

This directory shows how to build, pack, inspect, and install a third-party
`.fwapp` v3 application on `ra8-dap-ereader` using the unified 224-byte
`"FWAP"` `HeaderV3` contract shared with [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware) (`libs/os/fw_app`).

## Files

- `main.zig` -- Minimal zero-heap Zig application exporting `fwapp_main` against
  the v3 host ABI.
- `pack_fwapp.py` -- Zero-dependency Python 3 dev packer and inspector emitting
  the exact 224-byte `"FWAP"` `HeaderV3` container (SHA-256 payload digest,
  RAM/flash/stack caps, 64-bit capability bitmask, optional 16x16 2bpp icon)
  validated by `ra8-firmware` `fw_app` and `src/board/app_installer.zig`.
- For Ed25519-signed release images, use `ra8-firmware`'s `fwapp_pack` CLI
  (`libs/os/fw_app/tools/fwapp_pack.zig`).

## Quick Start

### 1. Test the starter app on your host

```sh
zig test examples/hello_fwapp/main.zig
```

### 2. Build a raw Cortex-M85 Thumb binary (optional)

```sh
zig build-obj examples/hello_fwapp/main.zig \
  -target thumb-freestanding-eabihf \
  -mcpu=cortex_m85-mve-mve_fp \
  -O ReleaseSmall \
  -femit-bin=hello.o
```

Extract the flat `.text` section with `llvm-objcopy -O binary -j .text hello.o hello.bin`,
or omit `--code` below to pack the built-in minimal Thumb-2 stub for quick
installer testing.

### 3. Pack `HELLO.FWAPP`

Unsigned dev package (for local testing with **Allow Dev Packages** enabled):

```sh
python3 examples/hello_fwapp/pack_fwapp.py \
  --app-id hello.fwapp \
  --name "Hello E-Reader" \
  --version 0.1.0 \
  --capabilities display,storage \
  --out HELLO.FWAPP
```

Ed25519-signed release package (using `ra8-firmware` `fwapp_pack`):

```sh
fwapp_pack [--icon icon_64b.bin] signing_seed.bin hello.fwapp "Hello E-Reader" 0x0003 hello.bin HELLO.FWAPP
```

Inspect any `.fwapp` v3 package before copying it to your SD card:

```sh
python3 examples/hello_fwapp/pack_fwapp.py --inspect HELLO.FWAPP
```

### 4. Copy to microSD and install on device

1. Copy `HELLO.FWAPP` into `/APPS/HELLO.FWAPP` on your FAT32 microSD card.
2. Insert the microSD card into your `ra8-dap-ereader`.
3. Open **Settings -> Apps -> Install from /APPS/**.
4. Production installs fail closed unless verified against a pinned non-null
   Ed25519 public key (`VERIFIED`). Locally packed unsigned images (`DEV UNSIGNED`)
   require explicitly enabling **Allow Dev Packages**.
5. Tap **HELLO.FWAPP** to open the **Install Review Sheet**.
6. Review the Name, App ID, Version, Size, Signature badge, and 64-bit
   Capabilities list (`Display`, `Storage`, ...).
7. Tap **INSTALL**. The app is persisted to `/STATE/APPS.BIN` and appears in
   the **Installed** tab with **LAUNCH** and **UNINSTALL** actions.

## Supported 64-Bit Capabilities (`fw_app` `CapMask`)

Pass any comma-separated combination to `--capabilities`:

| Flag | Bit | Label shown before install |
|---|---:|---|
| `display` | `1 << 0` | Display |
| `storage` (`fs`) | `1 << 1` | Storage |
| `network` (`net`) | `1 << 2` | Network |
| `led` | `1 << 3` | Frontlight / LED |
| `audio` | `1 << 4` | Audio |
| `camera` | `1 << 5` | Camera |
| `ipc` | `1 << 6` | IPC |
| `crypto` | `1 << 7` | Crypto |
| `sensors` | `1 << 8` | Sensors |
| `bluetooth` | `1 << 9` | Bluetooth |
| `usb` | `1 << 10` | USB |
| `timer_hr` | `1 << 11` | High-Res Timer |
| `rtc` | `1 << 12` | RTC |
| `power` | `1 << 13` | Power |
| `clipboard` | `1 << 14` | Clipboard |
| `notifications` | `1 << 15` | Notifications |

## Unified Binary Header Reference (224 bytes, Little-Endian `HeaderV3`)

| Offset | Size | Field | Notes |
|---:|---:|---|---|
| `0x00` | 4 | `magic` | `"FWAP"` (exact ASCII bytes `46 57 41 50`) |
| `0x04` | 4 | `format_version` | `3` |
| `0x08` | 2 | `abi_major` | `3` |
| `0x0A` | 2 | `abi_minor` | `0` |
| `0x0C` | 6 | `app_version_{major,minor,patch}` | 3 x `u16` semantic version |
| `0x12` | 2 | `flags` | `pic_code=0x01`, `xip_capable=0x02`, `debug_build=0x04` |
| `0x14` | 4 | `entry_offset` | `< code_size` |
| `0x18` | 4 | `code_size` | `> 0`, `code_size + data_size <= flash_cap_bytes` |
| `0x1C` | 4 | `data_size` | Initialized data bytes |
| `0x20` | 4 | `bss_size` | Zero-initialized BSS bytes |
| `0x24` | 4 | `stack_size` | `>= 1024`, `<= max_stack_bytes` |
| `0x28` | 4 | `ram_cap_bytes` | `data + bss + stack <= ram_cap_bytes <= max_ram_bytes` |
| `0x2C` | 4 | `flash_cap_bytes` | `payload <= flash_cap_bytes <= max_flash_bytes` |
| `0x30` | 8 | `capability_mask` | 64-bit capability bitmask (`known = 0xFFFF`) |
| `0x38` | 32 | `app_id` | NUL-terminated ASCII identifier |
| `0x58` | 32 | `display_name` | NUL-terminated printable ASCII display name |
| `0x78` | 4 | `icon_offset` | Payload-relative offset of optional icon (`0` if none) |
| `0x7C` | 4 | `icon_length` | `0` or `64` (16x16 2bpp grayscale icon) |
| `0x80` | 32 | `payload_sha256` | SHA-256 over `code \|\| data \|\| icon` |
| `0xA0` | 64 | `signature` | Ed25519 over `header[0..160] \|\| payload` (all zeros = `DEV UNSIGNED`) |

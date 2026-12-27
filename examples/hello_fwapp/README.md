# Hello `.fwapp` Starter Example

This directory shows how to build, pack, inspect, and install a third-party
`.fwapp` v3 application on `ra8-dap-ereader`.

## Files

- `main.zig` -- Minimal zero-heap Zig application exporting `fwapp_main` against
  the v3 host ABI.
- `pack_fwapp.py` -- Zero-dependency Python 3 packer and inspector emitting the
  exact 196-byte `"FWAP"` v3 binary container validated by
  `src/board/app_installer.zig`.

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

```sh
python examples/hello_fwapp/pack_fwapp.py \
  --app-id hello.fwapp \
  --name "Hello E-Reader" \
  --version 0.1.0 \
  --author "RA8 Developer" \
  --permissions storage_read,frontlight \
  --out HELLO.FWAPP
```

Inspect the resulting package before copying it to your SD card:

```sh
python examples/hello_fwapp/pack_fwapp.py --inspect HELLO.FWAPP
```

### 4. Copy to microSD and install on device

1. Copy `HELLO.FWAPP` into `/APPS/HELLO.FWAPP` on your FAT32 microSD card.
2. Insert the microSD card into your `ra8-dap-ereader`.
3. Open **Settings -> Apps -> Install from /APPS/**.
4. Because locally packed images are unsigned (`DEV UNSIGNED`), enable
   **Allow Dev Packages** (signed release packages show `VERIFIED` and install
   without dev mode).
5. Tap **HELLO.FWAPP** to open the **Install Review Sheet**.
6. Review the Name, App ID, Version, Size, Author, Signature badge, and exact
   Permissions list (`Storage Read`, `Frontlight`).
7. Tap **INSTALL**. The app is persisted to `/STATE/APPS.BIN` and appears in
   the **Installed** tab with **LAUNCH** and **UNINSTALL** actions.

## Supported Permissions

Pass any comma-separated combination to `--permissions`:

| Flag | Bit | Label shown before install |
|---|---:|---|
| `storage_read` | `0x01` | Storage Read |
| `storage_write` | `0x02` | Storage Write |
| `audio_out` | `0x04` | Audio Output |
| `wifi` | `0x08` | Wi-Fi |
| `bluetooth` | `0x10` | Bluetooth |
| `camera` | `0x20` | Camera |
| `frontlight` | `0x40` | Frontlight |

## Binary Header Reference (196 bytes, Little-Endian)

| Offset | Size | Field | Notes |
|---:|---:|---|---|
| `0x00` | 4 | `magic` | `"FWAP"` |
| `0x04` | 4 | `format_version` | `3` |
| `0x08` | 4 | `abi_version` | `3` |
| `0x0C` | 24 | `app_id` | NUL-padded ASCII (`[A-Za-z0-9._-]`) |
| `0x24` | 32 | `name` | NUL-padded printable ASCII |
| `0x44` | 16 | `version` | NUL-padded printable ASCII |
| `0x54` | 24 | `author` | NUL-padded printable ASCII |
| `0x6C` | 4 | `permissions_mask` | Bitmask of known permissions |
| `0x70` | 4 | `code_size` | `1 ..= 262144` bytes |
| `0x74` | 4 | `data_size` | `0 ..= 131072` bytes |
| `0x78` | 4 | `entry_offset` | `< code_size` |
| `0x7C` | 4 | `payload_crc32` | IEEE CRC-32 of `code \|\| data` |
| `0x80` | 64 | `sig_ed25519` | Ed25519 over `header[0..0x80] \|\| payload` (all zeros = `DEV UNSIGNED`) |
| `0xC0` | 4 | `header_crc32` | IEEE CRC-32 of `header[0..0xC0]` |

# Hello `.fwapp` Starter Example

This directory shows how to build, pack, Ed25519-sign, inspect, and install a
third-party `.fwapp` v3 application on `ra8-dap-ereader` using the unified
224-byte `"FWAP"` `HeaderV3` contract (`src/board/app_installer.zig`,
`src/board/fwapp_sdk.zig`, and `src/board/fwapp_runner.zig`).

## Files

- `fwapp_sdk.zig` -- Canonical zero-heap `.fwapp` v3 SDK (`CapMask` u64 bits,
  `HostAbiV3`, `HostResult`).
- `main.zig` -- Minimal zero-heap Zig application exporting `fwapp_main` against
  `HostAbiV3` with `CapMask.display | CapMask.led`.
- `fwapp.ld` -- Position-independent Cortex-M85 linker script keeping `.text`
  and `.rodata` contiguous so string literals are NEVER stripped during flat
  binary extraction.
- `build.zig` -- Standalone Zig 0.17 build script emitting `hello_fwapp.elf`
  and flat `hello_fwapp.bin` (with `.rodata` intact).
- `pack_fwapp.py` (also invocable via `tools/pack_fwapp.py`) -- Zero-dependency
  Python 3 packer, Ed25519 signer, and verifier matching `app_installer.zig`
  limits (`<= 256 KiB` RAM, `<= 512 KiB` flash, `<= 64 KiB` stack).

## Quick Start

### 1. Test the starter app on your host

```sh
zig test examples/hello_fwapp/main.zig
```

### 2. Build the Cortex-M85 flat binary (preserving `.rodata`)

```sh
cd examples/hello_fwapp
zig build
```

This links with `fwapp.ld` and writes `zig-out/bin/hello_fwapp.bin` containing
both `.text` and `.rodata` (never use `llvm-objcopy -j .text`, which drops
`.rodata`).

### 3. Pack and optionally Ed25519-sign into a `.fwapp` v3 package

Unsigned dev package (installable with `Allow Dev Packages` enabled):

```sh
python3 examples/hello_fwapp/pack_fwapp.py \
  --app-id hello.fwapp \
  --name "Hello E-Reader" \
  --version 0.1.0 \
  --capabilities display,led \
  --code examples/hello_fwapp/zig-out/bin/hello_fwapp.bin \
  --ram-cap 65536 \
  --flash-cap 131072 \
  --flags pic \
  --out HELLO.FWAPP
```

Ed25519-signed package (installable with Dev Mode OFF after placing the derived
public key in `/STATE/TRUSTED.PUB` on microSD):

```sh
python3 examples/hello_fwapp/pack_fwapp.py \
  --app-id hello.fwapp \
  --name "Hello E-Reader" \
  --version 0.1.0 \
  --capabilities display,led \
  --code examples/hello_fwapp/zig-out/bin/hello_fwapp.bin \
  --sign-key my_ed25519_seed.hex \
  --pubkey-out TRUSTED.PUB \
  --out HELLO.FWAPP

python3 examples/hello_fwapp/pack_fwapp.py --inspect HELLO.FWAPP --verify-key TRUSTED.PUB
```

### 4. Install and Run on `ra8-dap-ereader`

1. Copy `HELLO.FWAPP` to `/APPS/HELLO.FWAPP` on the FAT32 microSD card.
2. For signed builds, copy `TRUSTED.PUB` to `/STATE/TRUSTED.PUB` on microSD.
3. Open `Settings -> Apps -> Install from /APPS/`, review permissions and
   signature badge (`VERIFIED` or `DEV UNSIGNED`), and tap `INSTALL`.
4. Launch directly from `Settings -> Apps` or from the Home Launcher tile.

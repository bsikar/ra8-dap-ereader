# Virtual Handheld Web UI (`--web`)

The `ra8-dap-ereader-mcp` host binary can run a self-contained mobile-first
virtual handheld web server (`--web`) that streams the live `1072x1448`
`ED060KHE` E-Ink panel, accepts multi-touch and hardware-button input, plays
live DAC/audio PCM over WebAudio, and accepts hot-swapped `cpu0`/`cpu1` ELFs
and virtual microSD file uploads directly from a phone or laptop browser.

> **Status:** `--web` mode is live and integrated in `ra8-dap-ereader-mcp`
> (`emu/mcp_main.zig`, `emu/web_session.zig`, `emu/web_server.zig`, embedded
> `emu/web_ui.html`, and `zig build web -Dwith-emu=true`).

## Quick Start

### 1. Build the Host Binary and Firmware ELFs

```sh
# Build freestanding dual-core firmware ELFs (Cortex-M85 cpu0 + Cortex-M33 cpu1)
zig build freestanding -Doptimize=ReleaseSmall

# Build the ra8-dap-ereader-mcp host server with ra8-emulator integration
zig build -Dwith-emu=true -Doptimize=ReleaseFast
```

### 2. Start the Virtual Handheld Server

```sh
./zig-out/bin/ra8-dap-ereader-mcp \
  --web \
  --bind 127.0.0.1 \
  --port 8080 \
  --parts-dir parts \
  --token "$(openssl rand -hex 32)" \
  --sd-image ./sdcard.img \
  --sd-writable \
  --cpu0 zig-out/bin/ra8_dap_ereader_cpu0_m85.elf \
  --cpu1 zig-out/bin/ra8_dap_ereader_cpu1_m33.elf
```

Key flags:

| Flag | Default | Description |
| :--- | :--- | :--- |
| `--web` | *(off)* | Start the Virtual Handheld HTTP/1.1 + SSE server |
| `--bind <addr>` | `127.0.0.1` | Bind address (loopback by default; use a reverse proxy for remote TLS) |
| `--port <port>` | `8080` | TCP listening port |
| `--parts-dir <dir>` | `parts` | Path to Rev 1.1 `parts/` manifest and board model assets |
| `--token <secret>` | *(none)* | Enable Bearer + `HttpOnly` cookie auth (strongly recommended off-loopback) |
| `--sd-image <path>` | *(none)* | Mount a host FAT32 microSD `.img` file on `SDHI1` directly via disk-backed `pread`/`pwrite` (supports 4 GiB+ sparse images with zero RAM spike) |
| `--sd-writable` | *(off)* | Allow direct disk-backed writes and streaming FAT32 uploads up to 4 GB (`4_000_000_000` bytes, capped by image capacity) on `--sd-image` |
| `--sd-new <spec>` | *(none)* | Create/format a fresh FAT32 virtual microSD volume (e.g. `fat32:EREADER`) |
| `--cam-image <path>` | *(none)* | Preload a host PGM grayscale frame into the virtual `IMX708` CEU camera sensor |
| `--cpu0 <elf>` | *(none)* | Initial Cortex-M85 (`cpu0`) ELF image to boot |
| `--cpu1 <elf>` | *(none)* | Optional Cortex-M33 (`cpu1`) companion ELF image |

### 2a. Create a Sparse Multi-GB FAT32 microSD Image (Optional)

When `--sd-image <path> --sd-writable` is supplied, `WebSession` mounts a
disk-backed `DiskCard` on `SDHI1` using positional `pread`/`pwrite` and streams
`POST /api/sd/upload` payloads directly into FAT32 clusters in 64 KiB chunks
with zero multi-GB RAM allocation. An all-zero sparse file is automatically
formatted as FAT32 on first open:

```sh
# Create a 4 GiB sparse image (only ~64 KiB allocated on disk until populated)
truncate -s 4G ./sdcard.img
```

Without `--sd-image`, the session uses an in-memory virtual microSD capped at
`32 MiB` per uploaded file.

### 3. Push Firmware ELFs & SD Files from a Laptop or CI

Use the zero-dependency CLI uploader [`tools/push_elf_web.py`](../tools/push_elf_web.py)
(streams SD uploads in 64 KiB chunks via `http.client`, supporting up to
`4 GiB - 1` files without buffering the whole file in RAM):

```sh
export RA8_WEB_TOKEN="<your-token>"

python3 tools/push_elf_web.py \
  --url https://emu.example.com \
  --sd ./books/alice.epub:BOOKS/alice.epub \
  --sd ./music/track01.flac:MUSIC/track01.flac \
  --cpu0 zig-out/bin/ra8_dap_ereader_cpu0_m85.elf \
  --cpu1 zig-out/bin/ra8_dap_ereader_cpu1_m33.elf \
  --wait-status
```

Pass `--no-reboot` to stage ELFs without triggering an immediate reboot, or
run `python3 tools/push_elf_web.py --selftest` for an offline in-process test.

## Phone Usage Walkthrough

1. **Authenticate safely from a bookmark or QR code:**
   Open `https://emu.example.com/?token=<secret>` on your phone. The server
   verifies `<secret>` in constant time, sets
   `Set-Cookie: ra8_web_token=<secret>; HttpOnly; SameSite=Lax; Path=/`, and
   immediately returns `302 Found` to `/`. The token is never kept in the
   address bar or browser history after the initial redirect.
2. **Add to Home Screen (iOS Safari / Android Chrome):**
   In iOS Safari, tap **Share -> Add to Home Screen**. The UI uses
   `viewport-fit=cover`, `env(safe-area-inset-*)` padding, and `>= 44x44px`
   coarse-pointer touch targets so the virtual E-Ink bezel fills the screen
   cleanly without browser chrome overlap.
3. **Interact with the E-Ink panel & bezel:**
   Tap, long-press, swipe, or multi-touch (up to 10 contacts, `TT21100` IDs `0..9`)
   directly on the `1072x1448` canvas. On desktop, hold `Ctrl` + mouse wheel to
   simulate a 2-finger pinch-zoom gesture at the cursor. Frontlight cool/warm
   tint updates automatically from `X-Frontlight-Cool` and `X-Frontlight-Warm`
   frame headers.
   - **Top bezel:** labels the front optical ambient light sensor **`ALS (OPT4001)`**
     on the top-left and renders live virtual status LEDs (**`PWR`**, **`CHG`**,
     **`FLASH`**, **`FAULT`**) on the top-right.
   - **Bottom bezel edge:** mirrors the Rev 1.1 enclosure port layout with
     clickable labels for **`4.4 BAL`** (4.4 mm balanced jack), **`3.5 SE`**
     (3.5 mm single-ended + CTIA mic), recessed **`MIC`** (onboard MEMS microphone
     with acoustic mesh guard cue), **`USB-C PD (>=20W)`** (Port 1 charging &
     Desktop +/-12V HV supply), and **`USB-C DATA/DAC`** (Port 2 PC transfer &
     XMOS XU316 USB-DAC).
4. **Use hardware buttons, chords, shortcuts, and sensors:**
   - The bottom thumb bar provides quick access to `Page <`, `Page >`, `Vol -`,
     `Vol +`, `Shutter`, `Power` (tap 80 ms / hold >= 600 ms for 1500 ms), `Audio`,
     `Upload`, and `Controls`. All 5 side buttons use `pointerdown`/`pointerup`
     (`button.set`) so long-press works naturally.
   - Click **`?`** in the top bar (or press `?` on the keyboard) to view the full
     desktop Keyboard Shortcuts & Gestures legend (`ArrowLeft/Right`, `ArrowUp/Down`,
     `+/-`, `C` shutter, `P`/`Shift+P` power, `G` GC16 Refresh chord, `K` Play/Pause
     chord, `M` audio, `Space` pause/resume, `U` upload, `H` controls, `Ctrl+Wheel`
     pinch). Modifier chords (`Ctrl`/`Meta`/`Alt`) are never hijacked.
   - Tap **Controls** to open the Hardware & Sensors slide-over drawer:
     holdable hardware buttons with a **Hold Mode** toggle + explicit chord buttons
     (`GC16 Refresh (Prev+Next)`, `Play/Pause (Vol-+Vol+)`) and pinch simulators,
     power short/long/cycle, Hall magnetic cover open/closed (decoupled from
     accelerometer Face Up/Down), 3.5 mm SE and 4.4 mm balanced headphone jacks,
     TRRS inline mic button & 1 kHz mic tone, microSD card presence, Ambient Light
     Sensor (`OPT4001`), Orientation (`LIS2DTW12`), Battery SoC + Current slider
     (`MAX17261`), dual USB-C ports (`USB-C PD` `0V/5V/9V/12V/15V/20V` + Port 2
     Data/DAC `XU316` stream), all 4 thermal zones (Audio `TMP1075`, E-Ink panel
     `TPS651851`, Board `LIS2DTW12`, Battery `MAX17261/BQ25798`), a collapsible
     **Fault Injection & Radio Lab** (Wi-Fi/BT/wet-port/moisture/I2C/drop/AF),
     fault clearing, and live telemetry.
5. **Upload firmware ELFs, SD card content, and camera scenes:**
   Tap **Upload** to hot-swap `cpu0.elf` / `cpu1.elf` (with per-read idle timeout
   for slow links and optional automatic reboot), upload `.epub`, `.cbz`, `.rbook`,
   `.flac`, `.mp3`, `.wav`, `.rdic`, `.ttf`, or `.fwapp` files into `BOOKS/`,
   `MUSIC/`, `DICTS/`, `FONTS/`, `APPS/`, or a custom subfolder, upload any browser
   photo (`.png`, `.jpg`, `.webp`, `.bmp`, or `.pgm`) into the virtual `IMX708`
   camera sensor via `POST /api/camera/image`, inspect the live SD directory
   listing, or click **Reboot** / **Pause** / **Resume**.
6. **Enable live WebAudio:**
   Tap **Audio** in the bottom thumb bar. Because iOS Safari requires a direct
   user gesture to unlock `AudioContext`, audio starts muted until tapped and
   then streams gapless interleaved stereo `i16` PCM from `GET /api/audio`.

## Security Model & Remote Deployment

- **Loopback by default:** `--bind` defaults to `127.0.0.1` so local sessions
  are never accidentally exposed on a LAN or public interface.
- **Token authentication:** When `--token` is provided, every request to `/`
  and `/api/*` requires either `Authorization: Bearer <token>` or
  `Cookie: ra8_web_token=<token>` compared in constant time. Unauthenticated
  requests receive `401 Unauthorized`.
- **Cookie bootstrap:** `GET /?token=<secret>` exchanges the query parameter
  for an `HttpOnly; SameSite=Lax; Path=/` cookie and redirects to `/`.
  Always serve remote instances over HTTPS so cookies and Bearer headers are
  encrypted in transit.
- **Strict CSP & offline zero-CDN UI:** `GET /` sets `Cache-Control: no-store`
  and:
  ```text
  Content-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'
  ```
  All HTML, CSS, and JavaScript are embedded directly in the binary via
  `@embedFile("web_ui.html")` with zero external CDN requests and zero
  `innerHTML` injection of server or filename strings.
- **Bounded uploads & path validation:**
  - `POST /api/elf` enforces `<= 16 MiB` and validates the `\x7fELF` header.
  - `POST /api/sd/upload` streams request bodies in 64 KiB chunks, enforces the
    session's dynamic `sd.max_upload_bytes` (`32 MiB` in-memory; up to `4 GB` /
    `4_000_000_000` bytes on writable disk-backed `--sd-image`), and rejects
    `..` traversal, leading `/`, backslashes (`\`), and NUL bytes.
- **Recommended remote access:** Terminate TLS in front of the loopback or
  cluster-internal server using one of:
  - **Reverse proxy (nginx / Caddy)** serving `https://emu.example.com`:
    disable proxy buffering for SSE (`/api/events`) and request buffering for
    streaming multi-GB SD uploads, raise read timeouts, and configure
    `client_max_body_size` for your disk-backed SD limit (e.g. `4g`):
    ```nginx
    server {
        listen 443 ssl http2;
        server_name emu.example.com;

        client_max_body_size 4g;

        location / {
            proxy_pass http://127.0.0.1:8080;
            proxy_http_version 1.1;
            proxy_buffering off;
            proxy_request_buffering off;
            proxy_read_timeout 3600s;
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-Proto https;
        }
    }
    ```
  - **Tailscale Serve / SSH tunnel:** Keep `--bind 127.0.0.1 --port 8080` and
    expose it privately with `tailscale serve https / http://127.0.0.1:8080` or
    `ssh -L 8080:127.0.0.1:8080 user@emu.example.com`.
  - **Container / Kubernetes:** See [`deploy/Dockerfile.web`](../deploy/Dockerfile.web)
    and [`deploy/k8s-web-example.yaml`](../deploy/k8s-web-example.yaml).

## HTTP API Reference

When `--token` is enabled, all endpoints accept `Authorization: Bearer <token>`
or `Cookie: ra8_web_token=<token>`.

| Method & Path | Query / Body | Response | Notes |
| :--- | :--- | :--- | :--- |
| `GET /` | Optional `?token=<secret>` | `200 text/html` (or `302` to `/`) | Embedded `web_ui.html` with strict CSP and `Cache-Control: no-store`; `?token=` sets `HttpOnly` cookie and redirects |
| `GET /api/status` | *(none)* | `200 application/json` | Loaded ELF names/sizes, `paused`, `refresh_count`, `audio_seq`, telemetry items, active faults, SD summary (`present`, `mounted`, `capacity_bytes`, `file_count`, `total_bytes`, `max_upload_bytes`, `disk_backed`) |
| `GET /api/frame` | Optional `?after=<gen>` | `200 image/png` or `304 Not Modified` | `1072x1448` grayscale PNG with headers `X-Epd-Refresh`, `X-Epd-Width`, `X-Epd-Height`, `X-Frontlight-Cool`, `X-Frontlight-Warm` |
| `GET /api/events` | *(none)* | `200 text/event-stream` | Server-Sent Events pushing JSON refresh, telemetry, and `audio_seq` updates plus `: keepalive` comments |
| `POST /api/touch` | JSON `{"action":"down"\|"move"\|"up"\|"cancel"\|"tap","x":0..1071,"y":0..1447,"id"?:0..9,"ms"?:u32}` | `200 application/json` | Injects `TT21100` multi-touch event (up to 10 contact IDs `0..9`); out-of-range coordinates or IDs return `400` |
| `POST /api/control` | JSON `{"cmd":"<knob>","arg":"<value>"}` | `200 application/json` | Dispatches any `parts/board_controls.zig` knob (`button.press`, `button.set`, `button.chord`, `power.button_ms`, `power.cycle`, `als.lux`, `accel.orientation`, `cover.set`, `battery.set`, `pd.contract`, `pd_b.contract`, `amp.jack`, `adc.headset_btn`, `adc.mic_tone`, `thermal.temp_mc`, `thermal.epd_temp_c`, `thermal.board_temp_mc`, `thermal.battery_temp_mc`, `sd.present`, `faults.clear`, etc.) |
| `POST /api/elf` | `?slot=cpu0\|cpu1&name=<file>&reboot=0\|1`; raw ELF bytes | `200 application/json` | Hot-swaps `cpu0` or `cpu1` ELF (`<= 16 MiB`, per-read idle timeout, requires `\x7fELF` magic; returns `400`/`413` on invalid magic/size) |
| `POST /api/sd/upload` | `?path=<rel/path>`; raw file bytes | `200 application/json` | Streams a file in 64 KiB chunks into the virtual FAT32 microSD (`<= sd.max_upload_bytes`: `32 MiB` in-memory or up to `4 GB` on writable `--sd-image`; rejects traversal with `400` and disk-full with `507 Insufficient Storage`) |
| `POST /api/camera/image` | Optional `?clear=1`; raw binary `P5`/`P2` PGM bytes (`<= 8 MiB`) | `200 application/json` | Loads a host grayscale scene into the virtual `IMX708` CEU camera sensor (persists across reboots; empty body or `?clear=1` reverts to synthetic optics) |
| `GET /api/sd/list` | *(none)* | `200 application/json` | Lists files and sizes currently stored on the virtual microSD |
| `POST /api/reboot` | *(empty)* | `200 application/json` | Reboots the dual-core session using the currently loaded ELF images |
| `POST /api/pause` | *(empty)* | `200 application/json` | Pauses the simulation pump without dropping state |
| `POST /api/resume` | *(empty)* | `200 application/json` | Resumes a paused simulation pump |
| `GET /api/audio` | Optional `?since=<seq>` | `200 application/octet-stream` | Interleaved stereo `i16` little-endian PCM chunk with headers `X-Audio-Seq` and `X-Audio-Rate` |

For the full list of `POST /api/control` hardware knobs and argument formats,
see [`parts/README.md`](../parts/README.md#runtime-control-knobs-mountedcontrol).

## Additional Endpoints (Auth & SD File Management)

- `POST /api/auth`: Exchanges JSON `{"token":"<secret>"}` for an `HttpOnly; SameSite=Lax` session cookie (`ra8_web_token`). Unauthenticated `GET /` serves an HTML token unlock screen with HTTP `401 Unauthorized`.
- `GET /api/sd/file?path=<rel_path>`: Downloads a file from the virtual microSD FAT32 volume as `application/octet-stream` (`Content-Disposition: attachment`).
- `DELETE /api/sd/file?path=<rel_path>`: Deletes a file (including VFAT LFN entries and FAT cluster chain) from the virtual microSD volume and pulses SDHI card-detect presence.

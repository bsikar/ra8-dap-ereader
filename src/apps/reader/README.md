# E-Reader App (`src/apps/reader/`)

First-party E-Reader application module for [bsikar/ra8-dap-ereader](https://github.com/bsikar/ra8-dap-ereader), built on `libs/os/fw_os/` and `src/apps/ui_gfx/` (`fw_ttf` + embedded `literata_latin1.ttf` and drop-in `/FONTS/*.TTF`/`.OTF`/`.TTC` fallback) with zero heap allocation in the steady-state tick loop and freestanding Cortex-M85 compatibility.

## Module Layout

| File | Responsibility |
| --- | --- |
| `library.zig` | Book shelf, grid/list layout metrics, bitmask collections, sort/filter, reading progress %, and pluggable `FullTextSearchProvider` contract. |
| `reader.zig` | EPUB/CBZ/CBR/Manga (RTL)/Longstrip/`.RBOOK` reader state machine, tap-zone/swipe/hardware-button navigation, pinch & double-tap zoom with pan clamping, TOC jump + return stack, progress save/resume, and E-Ink refresh hinting. |
| `annotations.zig` | Bookmarks, highlights, notes, zero-heap RFC 8259 JSON persistence (`JSON_VERSION = 1`), and zero-heap Markdown/JSON export/import round-trip. |
| `translate_overlay.zig` | Offline Ethos-U55 NPU manga speech-bubble translation overlay state machine, source/target language switching, confidence badges, per-bubble original-text peek, and graceful fallback when NPU is unavailable or thermal-throttled. |
| `translate_bridge.zig` | Bridges the translation overlay to live NPU model/sidecar probes and page-level translation results without heap allocation. |
| `npu_model_probe.zig` | Zero-heap container validators aligning `ra8-dap-ereader` with [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware) `NPU1` (`.npub`) Ethos-U55 models and [bsikar/fw-translate](https://github.com/bsikar/fw-translate) `TMNT` (`.tmnt`) NMT + `TRN1` (`.trn1`) translation sidecars. |
| `sync.zig` | OPDS 1.2 Atom catalog browser, Calibre/LAN drop upload session state, KOSync bi-directional conflict resolution policies, and USB-MSC host-mount lock & safe-eject rescan hook. |
| `position_sync.zig` | Deterministic cross-format reading-position synchronization helpers across EPUB/CBZ/`.RBOOK` and `/STATE/DEVICE.JSN`. |
| `settings.zig` | Typography (font family/size, margins, line spacing), dual cool/warm frontlight presets with gamma PWM duty mixing, GC16 cadence policy, RTL default, and zero-heap RFC 8259 JSON persistence. |
| `settings_input.zig` | Touch and button input handlers for the reader typography, frontlight, and E-Ink settings sheet. |
| `controller.zig` | Screen router and unified E-Reader controller coordinating shelf, reader engine, annotations, NPU overlay, sync, and settings. |
| `layout.zig` | Shared 1072x1448 viewport geometry, tap-zone, HUD, and drawer layout metrics. |
| `render.zig` | Core 1072x1448 16-gray `fw_os.Canvas` renderer for the reading viewport (LTR/RTL, zoom minimap, HUD) and Manga Translate bubbles + peek popup with the E-Paper light theme. |
| `render_library.zig` | 16-gray `fw_os.Canvas` renderer for the Library grid/list shelf, filters, and collection badges. |
| `render_sheets.zig` | 16-gray `fw_os.Canvas` renderer for TOC drawer, Annotations drawer, Settings sheet, and OPDS/KOSync modals. |
| `book_loader.zig` | Unified microSD/buffer loader dispatching EPUB, CBZ, and `.RBOOK` (`"RBOK"` v1 `deflate_gray4`) titles into the reader engine. |
| `stream_book.zig` | Chunked zero-heap book streaming adapter for large EPUB/CBZ/`.RBOOK` files over `sd_stream_io`. |
| `stream_zip.zig` | Streaming ZIP entry reader avoiding full-archive RAM buffering on constrained microSD reads. |
| `epub_adapter.zig` | Zero-heap streaming EPUB parser, XML/HTML entity decoder, configurable XHTML word-wrap reflow, chapter-local page index, and deterministic byte-offset bookmark mapping. |
| `epub_opf.zig` | Zero-heap EPUB OPF/NCX/NAV package metadata, spine, and table-of-contents parser. |
| `cbz_adapter.zig` | CBZ/Manga natural-sorted page index, RTL dual-page spread & landscape solo pairing, gutter-crop rects, zoom minimap normalized viewport math, and lookahead preload window. |
| `cbz_decoder.zig` | Zero-heap CBZ image-page decompression and 16-gray panel rasterization pipeline. |
| `cbz_pages.zig` | CBZ archive page-table discovery and natural-order sorting helpers. |
| `jpeg_gray_decoder.zig` | Zero-heap baseline JPEG-to-4-bit-grayscale decoder for CBZ/manga pages and cover art. |
| `sync_protocol.zig` | Pure-Zig OPDS 1.2 Atom XML parser, float-free KOSync JSON progress encode/decode & conflict reconciliation, and 6-digit PIN LAN drop chunked receiver with SHA-256 verification. |
| `zip_reader.zig` | Zero-heap ZIP central directory parser and pure-Zig RFC 1951 raw DEFLATE (stored/fixed/dynamic Huffman) entry reader with IEEE CRC-32 verification, tested directly against real EPUBs in `content/library/`. |
| `search.zig` | Zero-heap in-book full-text search over XHTML/plain chapters with tag stripping, entity decode, whole-word matching, page mapping, and context snippets. |
| `dict_popup.zig` | Offline dictionary popup with built-in sorted lexicon, inflection stemmer fallback, pluggable external `DictBackend` vtable, history stack, and `fw_os.Canvas` card rendering. |
| `sd_dict.zig` | Zero-heap microSD `"RDIC"` v1 (`/DICTS/EN.RDIC`) binary dictionary backend with 256-entry prefix buckets, 16-slot LRU cache, and uncompressed StarDict `.idx`/`.dict` reader. |
| `sd_dict_ja.zig` | Japanese UTF-8 delimiter, boundary, and conjugation stemming helpers for `sd_dict.zig`. |
| `vocab_builder.zig` | Lookup history and vocabulary export (`/STATE/VOCAB.TXT`) integrated with the dictionary popup. |
| `catalog_scanner.zig` | O(1)-RAM EPUB metadata catalog scanner built on `zip_reader` + `epub_adapter` (title, author, RTL/LTR, spine count, deterministic 64-bit book ID), sweep-tested across the 4-book EPUB fixture corpus in `content/library/`. |
| `stats.zig` | Zero-heap reading session timer, rolling WPM estimator, daily reading-goal progress, multi-day streak tracker, book completion ETA, and RFC 8259 JSON snapshot persistence. |
| `export_notes.zig` | Zero-heap RFC 8259 JSON and structured Markdown export/import round-trip for bookmarks, highlights, and notes with exact UTF-8 & escape handling. |
| `app.zig` | `fw_os.App` vtable adapter (`ReaderApp`) mapping `fw_os.Event` inputs, syncing frontlight & GC16 cadence to `fw_os.AppContext`, and rendering 16-gray E-Ink screens onto `fw_os.Canvas`. |
| `epub_fuzz.zig` | Adversarial ZIP/EPUB/OPF/NCX/XHTML/OPDS/JSON hardening helpers (`HardeningPolicy`, `auditZipArchive`, `validateEntryLimits`) and deterministic fuzz/regression test suite covering zip-bombs, 32-bit offset wraparounds, Zip-Slip traversal, DEFLATE block floods, XML nesting DoS, and real-EPUB corpus mutation fuzzing. |
| `deep_hardening.zig` | Deep reader integration & fault-injection test suite across JSON persistence, dictionaries, NPU probes, and streaming loaders. |
| `root.zig` | Package facade re-exporting all sub-modules and `ReaderApp`. |

## Testing

Every domain sub-module is standalone-testable on host with `zig test`:

```sh
zig test src/apps/reader/settings.zig
zig test src/apps/reader/library.zig
zig test src/apps/reader/annotations.zig
zig test src/apps/reader/translate_overlay.zig
zig test src/apps/reader/sync.zig
zig test src/apps/reader/reader.zig
zig test src/apps/reader/controller.zig
```

Full `fw_os.App` integration tests run with `fw_os` wired via `zig build test` in `bsikar/ra8-dap-ereader`.

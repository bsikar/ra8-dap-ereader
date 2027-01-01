//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Honest zero-heap translation bridge for `src/apps/reader/translate_overlay.zig`.
//!
//! 1. Sidecar-first routing: probes `/TRANSLATIONS/<book_id>.TRN1` FIRST,
//!    completely independent of NPU model presence, so pre-baked PC or cached
//!    chapter `.TRN1` sidecars render even when `/MODELS/*` are absent.
//! 2. Per-language Ethos-U55 `NPU1` (`.npub`) + `TMNT` (`.tmnt`) model probe
//!    aligned with `fw_translate.lang` (`ja_en`, `ko_en`, `zh_en`) with generic
//!    fallback paths, legacy `.VELA`/TFL3 diagnostic detection, and a formatted
//!    Translation Pack Status diagnostic report + Rescan SD entry point.
//! 3. Optional user-configured Wi-Fi translation bridge (`TranslateHttpHook`)
//!    with bounded JSON request/response codec (`translate_json.zig`).

const std = @import("std");
const fw_translate = @import("fw_translate");
const overlay = @import("translate_overlay.zig");
pub const npu_probe = @import("npu_model_probe.zig");
pub const json = @import("translate_json.zig");

pub const ContainerError = npu_probe.ContainerError;
pub const ModelContainerFormat = npu_probe.ModelContainerFormat;
pub const DiagnosticReason = npu_probe.DiagnosticReason;
pub const Npu1Header = npu_probe.Npu1Header;
pub const Npu1Region = npu_probe.Npu1Region;
pub const Npu1RegionRole = npu_probe.Npu1RegionRole;
pub const Npu1BlobInfo = npu_probe.Npu1BlobInfo;
pub const TmntHeader = npu_probe.TmntHeader;
pub const Trn1Header = npu_probe.Trn1Header;
pub const detectContainerFormat = npu_probe.detectContainerFormat;
pub const validateNpu1Header = npu_probe.validateNpu1Header;
pub const validateNpu1Blob = npu_probe.validateNpu1Blob;
pub const validateTmntHeader = npu_probe.validateTmntHeader;
pub const validateTrn1Header = npu_probe.validateTrn1Header;
pub const validateTrn1Sidecar = npu_probe.validateTrn1Sidecar;
pub const isValidNpu1Header = npu_probe.isValidNpu1Header;
pub const isValidTmntHeader = npu_probe.isValidTmntHeader;
pub const isValidTrn1Header = npu_probe.isValidTrn1Header;
pub const isValidModelHeader = npu_probe.isValidModelHeader;
pub const isValidContainerHeader = npu_probe.isValidContainerHeader;

pub const BridgeError = json.BridgeError;
pub const RequestOptions = json.RequestOptions;
pub const buildRequestJson = json.buildRequestJson;
pub const parseResponseJson = json.parseResponseJson;
pub const isSafeHttpEndpoint = json.isSafeHttpEndpoint;
pub const max_json_depth = json.max_json_depth;

pub const default_det_model_path: []const u8 = "/MODELS/MANGA_DET.NPUB";
pub const default_ocr_model_path: []const u8 = "/MODELS/MANGA_OCR.NPUB";
pub const default_nmt_model_path: []const u8 = "/MODELS/MANGA_NMT.TMNT";
pub const default_sidecar_dir: []const u8 = "/TRANSLATIONS";

pub const ocr_ja_model_path: []const u8 = "/MODELS/MANGA_OCR_JA.NPUB";
pub const ocr_ko_model_path: []const u8 = "/MODELS/MANGA_OCR_KO.NPUB";
pub const ocr_zh_model_path: []const u8 = "/MODELS/MANGA_OCR_ZH.NPUB";
pub const nmt_ja_en_model_path: []const u8 = "/MODELS/MANGA_NMT_JA_EN.TMNT";
pub const nmt_ko_en_model_path: []const u8 = "/MODELS/MANGA_NMT_KO_EN.TMNT";
pub const nmt_zh_en_model_path: []const u8 = "/MODELS/MANGA_NMT_ZH_EN.TMNT";
pub const legacy_ocr_vela_path: []const u8 = "/MODELS/MANGA_OCR.VELA";
pub const legacy_det_vela_path: []const u8 = "/MODELS/MANGA_DET.VELA";

pub const max_endpoint_url_len: usize = 160;
pub const max_api_key_len: usize = 96;
pub const max_http_req_len: usize = 1024;
pub const max_http_resp_len: usize = 8192;
pub const min_npu_model_bytes: u64 = npu_probe.npu1_header_bytes;

pub const TranslateRoute = enum(u8) {
    none = 0,
    local_npu = 1,
    wifi_http = 2,
    local_sidecar = 3,
};

pub const BridgeMode = enum(u8) {
    auto = 0,
    local_npu_only = 1,
    wifi_only = 2,
};

pub const BridgeFailure = enum(u8) {
    none = 0,
    models_missing = 1,
    npu_runtime_unbound = 2,
    wifi_not_configured = 3,
    wifi_offline = 4,
    http_timeout = 5,
    http_error = 6,
    malformed_response = 7,
    response_too_large = 8,
    staging_buffer_too_small = 9,
};

/// Maps `TranslateOverlay.Language` to `fw_translate.lang.Language`.
pub fn toFwLanguage(lang: overlay.Language) fw_translate.lang.Language {
    return switch (lang) {
        .ko => .korean,
        .ja => .japanese,
        .zh_hans, .zh_hant => .chinese,
        else => .unknown,
    };
}

/// Returns the per-language OCR `.NPUB` path aligned with `fw_translate.lang.ocrModelFor`.
pub fn ocrModelPathFor(src: overlay.Language) []const u8 {
    return switch (fw_translate.lang.ocrModelFor(toFwLanguage(src))) {
        .japanese => ocr_ja_model_path,
        .korean => ocr_ko_model_path,
        .chinese => ocr_zh_model_path,
        .none => default_ocr_model_path,
    };
}

/// Returns the per-language NMT `.TMNT` path aligned with `fw_translate.lang.nmtModelFor`.
pub fn nmtModelPathFor(src: overlay.Language) []const u8 {
    return switch (fw_translate.lang.nmtModelFor(toFwLanguage(src))) {
        .ja_en => nmt_ja_en_model_path,
        .ko_en => nmt_ko_en_model_path,
        .zh_en => nmt_zh_en_model_path,
        .none,
        .es_en,
        .fr_en,
        .de_en,
        .en_es,
        .en_fr,
        .en_de,
        .en_ja,
        .en_ko,
        .en_zh,
        => default_nmt_model_path,
    };
}

/// Formats the deterministic SD path `/TRANSLATIONS/<8-HEX>.TRN1` for `book_id`.
pub fn formatSidecarPath(book_id: u32, out: *[64]u8) []const u8 {
    const prefix = default_sidecar_dir ++ "/";
    const suffix = ".TRN1";
    const hex = "0123456789ABCDEF";
    @memcpy(out[0..prefix.len], prefix);
    var shift: u5 = 28;
    for (0..8) |i| {
        out[prefix.len + i] = hex[@as(usize, (book_id >> shift) & 0xF)];
        shift -|= 4;
    }
    @memcpy(out[prefix.len + 8 .. prefix.len + 8 + suffix.len], suffix);
    return out[0 .. prefix.len + 8 + suffix.len];
}

pub const ModelFileStatus = struct {
    exists: bool = false,
    size_bytes: u64 = 0,
    format: ModelContainerFormat = .unknown,
    valid_header: bool = false,
    /// Compatibility alias populated by SD head-probe hooks.
    valid_vela_header: bool = false,
    reason: DiagnosticReason = .missing,

    pub fn isReady(self: ModelFileStatus) bool {
        return self.exists and self.size_bytes >= min_npu_model_bytes and (self.valid_header or self.valid_vela_header);
    }

    pub fn isReadyAs(self: ModelFileStatus, expected: ModelContainerFormat) bool {
        if (!self.isReady()) return false;
        const min_sz: u64 = switch (expected) {
            .npu1 => npu_probe.npu1_header_bytes,
            .tmnt => npu_probe.tmnt_header_bytes,
            .trn1 => npu_probe.trn1_header_bytes,
            .unknown => min_npu_model_bytes,
        };
        if (self.size_bytes < min_sz) return false;
        return self.format == .unknown or self.format == expected;
    }

    pub fn diagnosticReason(self: ModelFileStatus, expected: ModelContainerFormat) DiagnosticReason {
        if (!self.exists) return .missing;
        if (self.isReadyAs(expected)) return .ok;
        if (self.reason != .missing and self.reason != .ok) return self.reason;
        if (self.format != .unknown and expected != .unknown and self.format != expected) {
            return .wrong_container;
        }
        return .invalid_magic;
    }

    /// Construct a validated `ModelFileStatus` from a file prefix read off microSD.
    pub fn fromHeaderPrefix(head: []const u8, file_size: u64) ModelFileStatus {
        const diag = npu_probe.probeHeaderDiagnostic(head, file_size);
        const valid = diag.reason == .ok;
        return .{
            .exists = true,
            .size_bytes = file_size,
            .format = diag.format,
            .valid_header = valid,
            .valid_vela_header = valid,
            .reason = diag.reason,
        };
    }
};

/// Pluggable microSD probe validating `NPU1` (`.npub`), `TMNT` (`.tmnt`), and `TRN1` (`.trn1`) headers.
pub const ModelProbeHook = struct {
    ctx: ?*anyopaque = null,
    probe_file: *const fn (ctx: ?*anyopaque, path: []const u8) ModelFileStatus,

    pub fn probe(self: ModelProbeHook, path: []const u8) ModelFileStatus {
        return self.probe_file(self.ctx, path);
    }
};

pub const ModelProbeReport = struct {
    probed: bool = false,
    source_lang: overlay.Language = .ja,
    det: ModelFileStatus = .{},
    ocr: ModelFileStatus = .{},
    nmt: ModelFileStatus = .{},
    sidecar: ModelFileStatus = .{},
    det_path: []const u8 = default_det_model_path,
    ocr_path: []const u8 = default_ocr_model_path,
    nmt_path: []const u8 = default_nmt_model_path,
    sidecar_path_buf: [64]u8 = @splat(0),
    sidecar_path_len: u8 = 0,
    legacy_vela_detected: bool = false,

    pub fn sidecarPath(self: *const ModelProbeReport) []const u8 {
        return self.sidecar_path_buf[0..self.sidecar_path_len];
    }

    pub fn setSidecarPath(self: *ModelProbeReport, path: []const u8) void {
        const n = @min(path.len, self.sidecar_path_buf.len);
        @memcpy(self.sidecar_path_buf[0..n], path[0..n]);
        self.sidecar_path_len = @intCast(n);
    }

    pub fn bothReady(self: ModelProbeReport) bool {
        if (!self.probed) return false;
        if (!self.ocr.isReadyAs(.npu1) or !self.nmt.isReadyAs(.tmnt)) return false;
        if (self.det.exists and !self.det.isReadyAs(.npu1)) return false;
        return true;
    }

    pub fn hasSidecar(self: ModelProbeReport) bool {
        return self.sidecar.isReadyAs(.trn1);
    }

    /// Formats a human-readable diagnostic sheet summary listing exact filenames,
    /// container validation statuses, and `.VELA` packaging guidance.
    pub fn formatDiagnostics(self: *const ModelProbeReport, out: []u8) []const u8 {
        const sc_path = if (self.sidecar_path_len > 0) self.sidecarPath() else "/TRANSLATIONS/<id>.TRN1";
        const sc_reason = self.sidecar.diagnosticReason(.trn1).label();
        const det_reason = self.det.diagnosticReason(.npu1).label();
        const ocr_reason = self.ocr.diagnosticReason(.npu1).label();
        const nmt_reason = self.nmt.diagnosticReason(.tmnt).label();
        const note = if (self.legacy_vela_detected) " [note: raw .VELA found; wrap as .NPUB]" else "";

        return std.fmt.bufPrint(
            out,
            "Lang:{s} TRN1:{s}={s} DET:{s}={s} OCR:{s}={s} NMT:{s}={s}{s}",
            .{
                self.source_lang.isoCode(),
                sc_path,
                sc_reason,
                self.det_path,
                det_reason,
                self.ocr_path,
                ocr_reason,
                self.nmt_path,
                nmt_reason,
                note,
            },
        ) catch out[0..0];
    }
};

/// Compatibility wrapper used by SD head probes; validates real `NPU1` (`.npub`)
/// and `TMNT` (`.tmnt`) headers only (rejects raw `"TFL3"` / `"VELA"` bytes).
pub fn isValidVelaHeader(head: []const u8) bool {
    return isValidModelHeader(head);
}

pub const HttpPostRequest = struct {
    endpoint: []const u8,
    api_key: []const u8,
    content_type: []const u8 = "application/json",
    body: []const u8,
};

pub const HttpPostOutcome = enum(u8) {
    ok = 0,
    offline = 1,
    timeout = 2,
    http_error = 3,
    buffer_too_small = 4,
};

pub const HttpPostResponse = struct {
    outcome: HttpPostOutcome = .offline,
    status_code: u16 = 0,
    body_len: usize = 0,
};

/// Pluggable HTTP client hook for optional user-configured Wi-Fi translation bridge.
pub const TranslateHttpHook = struct {
    ctx: ?*anyopaque = null,
    is_online: *const fn (ctx: ?*anyopaque) bool,
    post_json: *const fn (ctx: ?*anyopaque, req: HttpPostRequest, resp_buf: []u8) HttpPostResponse,

    pub fn online(self: TranslateHttpHook) bool {
        return self.is_online(self.ctx);
    }

    pub fn post(self: TranslateHttpHook, req: HttpPostRequest, resp_buf: []u8) HttpPostResponse {
        return self.post_json(self.ctx, req, resp_buf);
    }
};

/// Honest zero-heap bridge implementing `translate_overlay.NpuBackend`.
pub const TranslateBridge = struct {
    mode: BridgeMode = .auto,
    model_probe: ?ModelProbeHook = null,
    local_runner: ?overlay.NpuBackend = null,
    http_hook: ?TranslateHttpHook = null,

    wifi_enabled: bool = false,
    endpoint_buf: [max_endpoint_url_len]u8 = @splat(0),
    endpoint_len: u16 = 0,
    api_key_buf: [max_api_key_len]u8 = @splat(0),
    api_key_len: u16 = 0,

    active_book_id: ?u32 = null,
    last_probe: ModelProbeReport = .{},
    last_failure: BridgeFailure = .none,
    active_route: TranslateRoute = .none,
    rescan_count: u32 = 0,
    pending_wifi: bool = false,
    pending_req: overlay.TranslateJobRequest = .{
        .book_id = 0,
        .page_index = 0,
        .source_lang = .ja,
        .target_lang = .en,
    },
    pending_opts: RequestOptions = .{},
    req_buf: [max_http_req_len]u8 = @splat(0),
    req_len: usize = 0,
    resp_buf: [max_http_resp_len]u8 = @splat(0),

    pub fn init(model_probe: ?ModelProbeHook, http_hook: ?TranslateHttpHook) TranslateBridge {
        return .{
            .model_probe = model_probe,
            .http_hook = http_hook,
        };
    }

    pub fn setMode(self: *TranslateBridge, mode: BridgeMode) void {
        self.mode = mode;
    }

    pub fn setLocalRunner(self: *TranslateBridge, runner: ?overlay.NpuBackend) void {
        self.local_runner = runner;
    }

    pub fn setModelProbe(self: *TranslateBridge, probe_hook: ?ModelProbeHook) void {
        self.model_probe = probe_hook;
    }

    pub fn setHttpHook(self: *TranslateBridge, http_hook: ?TranslateHttpHook) void {
        self.http_hook = http_hook;
    }

    pub fn setActiveBookId(self: *TranslateBridge, book_id: ?u32) void {
        self.active_book_id = book_id;
    }

    /// Configures optional user-supplied HTTP/HTTPS translation endpoint.
    /// Rejects non-HTTP(S) schemes, empty hosts, and control characters.
    pub fn configureWifi(self: *TranslateBridge, endpoint_url: []const u8, api_key: []const u8) BridgeError!void {
        if (!isSafeHttpEndpoint(endpoint_url)) return error.InvalidEndpoint;
        if (endpoint_url.len > max_endpoint_url_len) return error.BufferTooSmall;
        if (api_key.len > max_api_key_len) return error.BufferTooSmall;
        for (api_key) |c| {
            if (c < 0x20 or c == 0x7F) return error.InvalidEndpoint;
        }
        @memcpy(self.endpoint_buf[0..endpoint_url.len], endpoint_url);
        self.endpoint_len = @intCast(endpoint_url.len);
        @memcpy(self.api_key_buf[0..api_key.len], api_key);
        self.api_key_len = @intCast(api_key.len);
        self.wifi_enabled = true;
    }

    pub fn disableWifi(self: *TranslateBridge) void {
        self.wifi_enabled = false;
        self.endpoint_len = 0;
        self.api_key_len = 0;
        self.pending_wifi = false;
    }

    pub fn endpoint(self: *const TranslateBridge) []const u8 {
        return self.endpoint_buf[0..self.endpoint_len];
    }

    pub fn apiKey(self: *const TranslateBridge) []const u8 {
        return self.api_key_buf[0..self.api_key_len];
    }

    pub fn setPageMetadata(self: *TranslateBridge, opts: RequestOptions) void {
        self.pending_opts = opts;
    }

    /// Probes default model paths on microSD (backwards-compatible wrapper).
    pub fn probeModels(self: *TranslateBridge) ModelProbeReport {
        return self.probeModelsFor(.auto);
    }

    /// Probes per-language OCR `.NPUB` and NMT `.TMNT` paths from `fw_translate.lang`
    /// with fallback to generic `/MODELS/MANGA_OCR.NPUB` and `/MODELS/MANGA_NMT.TMNT`,
    /// plus legacy `.VELA` filename diagnostic detection.
    pub fn probeModelsFor(self: *TranslateBridge, src: overlay.Language) ModelProbeReport {
        const hook = self.model_probe orelse {
            self.last_probe = .{
                .probed = false,
                .source_lang = src,
                .sidecar = self.last_probe.sidecar,
                .sidecar_path_buf = self.last_probe.sidecar_path_buf,
                .sidecar_path_len = self.last_probe.sidecar_path_len,
            };
            return self.last_probe;
        };

        var report = ModelProbeReport{
            .probed = true,
            .source_lang = src,
            .det_path = default_det_model_path,
            .ocr_path = default_ocr_model_path,
            .nmt_path = default_nmt_model_path,
            .det = hook.probe(default_det_model_path),
            .sidecar = self.last_probe.sidecar,
            .sidecar_path_buf = self.last_probe.sidecar_path_buf,
            .sidecar_path_len = self.last_probe.sidecar_path_len,
        };

        // Check per-language OCR path first, then generic fallback.
        const lang_ocr_path = ocrModelPathFor(src);
        if (!std.mem.eql(u8, lang_ocr_path, default_ocr_model_path)) {
            const lang_ocr = hook.probe(lang_ocr_path);
            if (lang_ocr.exists) {
                report.ocr = lang_ocr;
                report.ocr_path = lang_ocr_path;
            } else {
                const def_ocr = hook.probe(default_ocr_model_path);
                report.ocr = def_ocr;
                report.ocr_path = if (def_ocr.exists) default_ocr_model_path else lang_ocr_path;
            }
        } else {
            report.ocr = hook.probe(default_ocr_model_path);
        }

        // Check per-language NMT path first, then generic fallback.
        const lang_nmt_path = nmtModelPathFor(src);
        if (!std.mem.eql(u8, lang_nmt_path, default_nmt_model_path)) {
            const lang_nmt = hook.probe(lang_nmt_path);
            if (lang_nmt.exists) {
                report.nmt = lang_nmt;
                report.nmt_path = lang_nmt_path;
            } else {
                const def_nmt = hook.probe(default_nmt_model_path);
                report.nmt = def_nmt;
                report.nmt_path = if (def_nmt.exists) default_nmt_model_path else lang_nmt_path;
            }
        } else {
            report.nmt = hook.probe(default_nmt_model_path);
        }

        // Flag legacy raw `.VELA` files when `.NPUB` is missing or invalid.
        if (!report.ocr.isReadyAs(.npu1)) {
            if (report.ocr.reason == .legacy_raw_vela or report.ocr.reason == .legacy_raw_tfl3) {
                report.legacy_vela_detected = true;
            } else if (!report.ocr.exists) {
                const leg = hook.probe(legacy_ocr_vela_path);
                if (leg.exists) {
                    report.legacy_vela_detected = true;
                    report.ocr = leg;
                    report.ocr.reason = .legacy_raw_vela;
                    report.ocr_path = legacy_ocr_vela_path;
                }
            }
        }
        if (!report.det.isReadyAs(.npu1) and !report.det.exists) {
            const leg_det = hook.probe(legacy_det_vela_path);
            if (leg_det.exists) {
                report.legacy_vela_detected = true;
                report.det = leg_det;
                report.det.reason = .legacy_raw_vela;
                report.det_path = legacy_det_vela_path;
            }
        }

        self.last_probe = report;
        return report;
    }

    /// Probes a cached `TRN1` (`.trn1`) chapter translation sidecar on microSD.
    pub fn probeSidecar(self: *TranslateBridge, path: []const u8) ModelFileStatus {
        self.last_probe.setSidecarPath(path);
        const hook = self.model_probe orelse {
            self.last_probe.sidecar = .{};
            return .{};
        };
        const st = hook.probe(path);
        self.last_probe.sidecar = st;
        return st;
    }

    /// Probes `/TRANSLATIONS/<8-HEX>.TRN1` for `book_id` independent of NPU models.
    pub fn probeSidecarForBook(self: *TranslateBridge, book_id: u32) ModelFileStatus {
        var path_buf: [64]u8 = undefined;
        const path = formatSidecarPath(book_id, &path_buf);
        return self.probeSidecar(path);
    }

    /// Re-scans SD card for both sidecar and per-language model packs (Rescan SD button).
    pub fn rescanSd(self: *TranslateBridge, book_id: ?u32, src: overlay.Language) ModelProbeReport {
        self.rescan_count +|= 1;
        if (book_id orelse self.active_book_id) |bid| {
            _ = self.probeSidecarForBook(bid);
        }
        return self.probeModelsFor(src);
    }

    /// Returns a drop-in `translate_overlay.NpuBackend` vtable for `TranslateOverlay`.
    pub fn asNpuBackend(self: *TranslateBridge) overlay.NpuBackend {
        return .{
            .ctx = @ptrCast(self),
            .availability_fn = availVtable,
            .submit_fn = submitVtable,
            .poll_fn = pollVtable,
            .cancel_fn = cancelVtable,
            .availability_for_book_fn = availForBookVtable,
        };
    }

    pub fn checkAvailability(
        self: *TranslateBridge,
        src: overlay.Language,
        dst: overlay.Language,
    ) overlay.NpuAvailability {
        return self.checkAvailabilityForBook(self.active_book_id, src, dst);
    }

    /// Checks availability with sidecar-first priority:
    /// 1. Pre-baked `/TRANSLATIONS/<book_id>.TRN1` sidecar (or resident runner sidecar)
    ///    works completely independently of NPU model presence.
    /// 2. Per-language local NPU models (`MANGA_OCR[_<lang>].NPUB` + `MANGA_NMT[_<lang>].TMNT`).
    /// 3. Optional Wi-Fi endpoint when `mode == .auto` and online.
    pub fn checkAvailabilityForBook(
        self: *TranslateBridge,
        book_id: ?u32,
        src: overlay.Language,
        dst: overlay.Language,
    ) overlay.NpuAvailability {
        self.last_failure = .none;

        if (self.mode == .wifi_only) {
            return self.checkWifiOnlyAvailability();
        }

        // 1. Check .TRN1 sidecar cache FIRST (independent of NPU model files!).
        if (self.hasReadySidecarForBook(book_id, src, dst)) {
            return .available;
        }

        // 2. Probe per-language + fallback Ethos-U55/TMNT model packs on microSD.
        const report = self.probeModelsFor(src);
        if (report.bothReady()) {
            if (self.local_runner) |runner| {
                const local_av = if (book_id) |bid|
                    runner.availabilityForBook(bid, src, dst)
                else
                    runner.availability(src, dst);
                if (local_av == .available or self.mode == .local_npu_only) {
                    return local_av;
                }
                if (self.canUseWifi()) return .available;
                return local_av;
            }
            if (self.mode == .local_npu_only) {
                self.last_failure = .npu_runtime_unbound;
                return .unavailable;
            }
            if (self.canUseWifi()) return .available;
            self.last_failure = .npu_runtime_unbound;
            return .unavailable;
        }

        // Local models absent or invalid -> check optional Wi-Fi route in auto mode.
        if (self.mode == .auto and self.canUseWifi()) {
            return .available;
        }

        if (report.probed) {
            self.last_failure = .models_missing;
            return .model_missing;
        }

        if (self.wifi_enabled and self.endpoint_len > 0) {
            self.last_failure = .wifi_offline;
        } else {
            self.last_failure = .models_missing;
        }
        return .unavailable;
    }

    fn hasReadySidecarForBook(
        self: *TranslateBridge,
        book_id: ?u32,
        src: overlay.Language,
        dst: overlay.Language,
    ) bool {
        const runner = self.local_runner orelse return false;
        if (book_id) |bid| {
            if (self.model_probe != null) {
                const sc = self.probeSidecarForBook(bid);
                if (sc.format == .trn1 and sc.isReadyAs(.trn1)) {
                    return runner.availabilityForBook(bid, src, dst) == .available;
                }
            }
            if (runner.availability_for_book_fn != null) {
                if (runner.availabilityForBook(bid, src, dst) == .available) {
                    return true;
                }
            }
        } else if (self.last_probe.sidecar.format == .trn1 and self.last_probe.hasSidecar()) {
            return runner.availability(src, dst) == .available;
        }
        return false;
    }

    fn checkWifiOnlyAvailability(self: *TranslateBridge) overlay.NpuAvailability {
        if (!self.wifi_enabled or self.endpoint_len == 0 or self.http_hook == null) {
            self.last_failure = .wifi_not_configured;
            return .unavailable;
        }
        if (!self.http_hook.?.online()) {
            self.last_failure = .wifi_offline;
            return .unavailable;
        }
        return .available;
    }

    fn canUseWifi(self: *const TranslateBridge) bool {
        if (!self.wifi_enabled or self.endpoint_len == 0) return false;
        const hook = self.http_hook orelse return false;
        return hook.online();
    }

    fn availVtable(ctx: *anyopaque, src: overlay.Language, dst: overlay.Language) overlay.NpuAvailability {
        const self: *TranslateBridge = @ptrCast(@alignCast(ctx));
        return self.checkAvailability(src, dst);
    }

    fn availForBookVtable(ctx: *anyopaque, book_id: u32, src: overlay.Language, dst: overlay.Language) overlay.NpuAvailability {
        const self: *TranslateBridge = @ptrCast(@alignCast(ctx));
        return self.checkAvailabilityForBook(book_id, src, dst);
    }

    fn submitVtable(ctx: *anyopaque, req: overlay.TranslateJobRequest) bool {
        const self: *TranslateBridge = @ptrCast(@alignCast(ctx));
        self.pending_wifi = false;
        self.active_route = .none;
        self.last_failure = .none;

        if (self.mode != .wifi_only) {
            // 1. Route to local sidecar FIRST even when NPU models are completely absent.
            if (self.hasReadySidecarForBook(req.book_id, req.source_lang, req.target_lang)) {
                if (self.local_runner) |runner| {
                    if (runner.submit(req)) {
                        self.active_route = .local_sidecar;
                        return true;
                    }
                }
            }

            // 2. Route to local Ethos-U55/TMNT runner when models are verified ready.
            const report = self.probeModelsFor(req.source_lang);
            if (report.bothReady()) {
                if (self.local_runner) |runner| {
                    if (runner.availabilityForBook(req.book_id, req.source_lang, req.target_lang) == .available) {
                        if (runner.submit(req)) {
                            self.active_route = .local_npu;
                            return true;
                        }
                        return false;
                    }
                }
            }
        }

        if (self.mode == .local_npu_only) {
            self.last_failure = if (self.last_probe.bothReady()) .npu_runtime_unbound else .models_missing;
            return false;
        }

        if (!self.canUseWifi()) {
            self.last_failure = if (self.wifi_enabled) .wifi_offline else .wifi_not_configured;
            return false;
        }

        const json_slice = buildRequestJson(&self.req_buf, req, self.pending_opts) catch {
            self.last_failure = .http_error;
            return false;
        };
        self.req_len = json_slice.len;
        self.pending_req = req;
        self.pending_wifi = true;
        self.active_route = .wifi_http;
        return true;
    }

    fn pollVtable(ctx: *anyopaque, out_bubbles: []overlay.TranslatedBubble) overlay.PollOutcome {
        const self: *TranslateBridge = @ptrCast(@alignCast(ctx));
        switch (self.active_route) {
            .none => return .failed,
            .local_npu, .local_sidecar => {
                const runner = self.local_runner orelse {
                    self.active_route = .none;
                    self.last_failure = .npu_runtime_unbound;
                    return .failed;
                };
                const res = runner.poll(out_bubbles);
                if (res == .completed or res == .failed) {
                    self.active_route = .none;
                }
                return res;
            },
            .wifi_http => {
                if (!self.pending_wifi) return .failed;
                self.pending_wifi = false;
                self.active_route = .none;

                const hook = self.http_hook orelse {
                    self.last_failure = .wifi_not_configured;
                    return .failed;
                };
                if (!hook.online()) {
                    self.last_failure = .wifi_offline;
                    return .failed;
                }

                const resp = hook.post(.{
                    .endpoint = self.endpoint(),
                    .api_key = self.apiKey(),
                    .body = self.req_buf[0..self.req_len],
                }, &self.resp_buf);

                switch (resp.outcome) {
                    .ok => {},
                    .offline => {
                        self.last_failure = .wifi_offline;
                        return .failed;
                    },
                    .timeout => {
                        self.last_failure = .http_timeout;
                        return .failed;
                    },
                    .http_error => {
                        self.last_failure = .http_error;
                        return .failed;
                    },
                    .buffer_too_small => {
                        self.last_failure = .response_too_large;
                        return .failed;
                    },
                }

                if (resp.status_code < 200 or resp.status_code >= 300 or resp.body_len > self.resp_buf.len) {
                    self.last_failure = .http_error;
                    return .failed;
                }

                const count = parseResponseJson(self.resp_buf[0..resp.body_len], out_bubbles) catch {
                    self.last_failure = .malformed_response;
                    return .failed;
                };
                return .{ .completed = count };
            },
        }
    }

    fn cancelVtable(ctx: *anyopaque) void {
        const self: *TranslateBridge = @ptrCast(@alignCast(ctx));
        if (self.active_route == .local_npu or self.active_route == .local_sidecar) {
            if (self.local_runner) |runner| runner.cancel();
        }
        self.pending_wifi = false;
        self.active_route = .none;
    }
};

test {
    _ = npu_probe;
    _ = json;
}

test "translate_bridge NPU1/TMNT/TRN1 probe returns fallback_model_missing when absent and rejects raw TFL3/VELA" {
    const MockSdProbe = struct {
        has_ocr: bool = false,
        has_nmt: bool = false,
        has_trn1: bool = false,
        probed_ocr: u32 = 0,
        probed_nmt: u32 = 0,

        fn probe(ctx: ?*anyopaque, path: []const u8) ModelFileStatus {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, default_ocr_model_path)) {
                self.probed_ocr += 1;
                return .{
                    .exists = self.has_ocr,
                    .size_bytes = if (self.has_ocr) 2_400_000 else 0,
                    .format = if (self.has_ocr) .npu1 else .unknown,
                    .valid_header = self.has_ocr,
                };
            }
            if (std.mem.eql(u8, path, default_nmt_model_path)) {
                self.probed_nmt += 1;
                return .{
                    .exists = self.has_nmt,
                    .size_bytes = if (self.has_nmt) 6_100_000 else 0,
                    .format = if (self.has_nmt) .tmnt else .unknown,
                    .valid_header = self.has_nmt,
                };
            }
            if (std.mem.eql(u8, path, "/TRANSLATIONS/CH01.TRN1")) {
                return .{
                    .exists = self.has_trn1,
                    .size_bytes = if (self.has_trn1) 1024 else 0,
                    .format = if (self.has_trn1) .trn1 else .unknown,
                    .valid_header = self.has_trn1,
                };
            }
            return .{};
        }
    };

    var sd = MockSdProbe{};
    var bridge = TranslateBridge.init(.{ .ctx = &sd, .probe_file = MockSdProbe.probe }, null);
    var ov = overlay.TranslateOverlay.init(bridge.asNpuBackend());

    try std.testing.expectEqual(overlay.OverlayStatus.fallback_model_missing, ov.toggle(1, 0));
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);
    try std.testing.expectEqual(BridgeFailure.models_missing, bridge.last_failure);
    try std.testing.expectEqual(@as(u32, 1), sd.probed_ocr);
    try std.testing.expectEqual(@as(u32, 1), sd.probed_nmt);

    sd.has_ocr = true;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_model_missing, ov.requestPage(1, 1));
    try std.testing.expect(!bridge.last_probe.bothReady());

    sd.has_nmt = true;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_no_npu, ov.requestPage(1, 2));
    try std.testing.expect(bridge.last_probe.bothReady());
    try std.testing.expectEqual(BridgeFailure.npu_runtime_unbound, bridge.last_failure);
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    try std.testing.expect(!bridge.probeSidecar("/TRANSLATIONS/CH01.TRN1").isReadyAs(.trn1));
    sd.has_trn1 = true;
    try std.testing.expect(bridge.probeSidecar("/TRANSLATIONS/CH01.TRN1").isReadyAs(.trn1));
    try std.testing.expect(bridge.last_probe.hasSidecar());

    try std.testing.expect(!isValidVelaHeader("\x20\x00\x00\x00TFL3extra"));
    try std.testing.expect(!isValidVelaHeader("VELA\x01\x00\x00\x00"));
    try std.testing.expect(!isValidVelaHeader("GARBAGE0"));
    try std.testing.expect(!isValidVelaHeader("short"));

    var npu_hdr: [64]u8 = @splat(0);
    std.mem.writeInt(u32, npu_hdr[0..4], npu_probe.npu1_magic, .little);
    std.mem.writeInt(u32, npu_hdr[4..8], npu_probe.npu1_version, .little);
    std.mem.writeInt(u32, npu_hdr[8..12], 4096, .little);
    std.mem.writeInt(u32, npu_hdr[12..16], 1, .little);
    std.mem.writeInt(u32, npu_hdr[16..20], 48, .little);
    std.mem.writeInt(u32, npu_hdr[20..24], 128, .little);
    try std.testing.expect(isValidVelaHeader(&npu_hdr));
    const st = ModelFileStatus.fromHeaderPrefix(&npu_hdr, 4096);
    try std.testing.expect(st.isReadyAs(.npu1));
    try std.testing.expect(!st.isReadyAs(.tmnt));
}

test "translate_bridge allows TRN1 sidecar rendering when all NPU models are absent and formats diagnostics" {
    const SidecarOnlyProbe = struct {
        has_legacy_vela: bool = false,

        fn probe(ctx: ?*anyopaque, path: []const u8) ModelFileStatus {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, "/TRANSLATIONS/0000002A.TRN1")) {
                return .{
                    .exists = true,
                    .size_bytes = 512,
                    .format = .trn1,
                    .valid_header = true,
                    .reason = .ok,
                };
            }
            if (self.has_legacy_vela and std.mem.eql(u8, path, legacy_ocr_vela_path)) {
                return .{
                    .exists = true,
                    .size_bytes = 1024,
                    .format = .unknown,
                    .valid_header = false,
                    .reason = .legacy_raw_vela,
                };
            }
            return .{};
        }
    };
    const StubSidecarRunner = struct {
        fn avail(_: *anyopaque, _: overlay.Language, _: overlay.Language) overlay.NpuAvailability {
            return .available;
        }
        fn submit(_: *anyopaque, _: overlay.TranslateJobRequest) bool {
            return true;
        }
        fn poll(_: *anyopaque, out: []overlay.TranslatedBubble) overlay.PollOutcome {
            out[0] = overlay.TranslateOverlay.makeBubble(1, .{ .x = 80, .y = 90, .w = 200, .h = 100 }, "Annyeong", "Hello", 95, false);
            return .{ .completed = 1 };
        }
        fn cancel(_: *anyopaque) void {}
    };

    var sd = SidecarOnlyProbe{};
    var runner = StubSidecarRunner{};
    var bridge = TranslateBridge.init(.{ .ctx = &sd, .probe_file = SidecarOnlyProbe.probe }, null);
    bridge.setLocalRunner(.{
        .ctx = &runner,
        .availability_fn = StubSidecarRunner.avail,
        .submit_fn = StubSidecarRunner.submit,
        .poll_fn = StubSidecarRunner.poll,
        .cancel_fn = StubSidecarRunner.cancel,
    });

    // Book 0x2A has /TRANSLATIONS/0000002A.TRN1 and ZERO NPU models -> MUST succeed via .local_sidecar!
    var ov = overlay.TranslateOverlay.init(bridge.asNpuBackend());
    try std.testing.expectEqual(overlay.OverlayStatus.detecting_bubbles, ov.toggle(0x2A, 0));
    try std.testing.expectEqual(TranslateRoute.local_sidecar, bridge.active_route);
    try std.testing.expectEqual(overlay.OverlayStatus.ready, ov.poll());
    try std.testing.expectEqualStrings("Hello", ov.bubbles[0].translatedText());

    // Book 0x99 has neither sidecar nor models; with legacy .VELA present, diagnostics explain the exact files.
    sd.has_legacy_vela = true;
    const rep = bridge.rescanSd(0x99, .ko);
    try std.testing.expect(rep.legacy_vela_detected);
    var diag_buf: [320]u8 = undefined;
    const diag = rep.formatDiagnostics(&diag_buf);
    try std.testing.expect(std.mem.indexOf(u8, diag, "Lang:ko") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag, "MANGA_NMT_KO_EN.TMNT=MISSING") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag, "RAW_VELA_USE_NPUB") != null);
}

test "translate_bridge Wi-Fi HTTP JSON round-trip populates TranslateOverlay bubbles and peek" {
    const MockHttp = struct {
        online_flag: bool = true,
        status_code: u16 = 200,
        outcome: HttpPostOutcome = .ok,
        response_json: []const u8 = "",
        last_body_len: usize = 0,
        last_body: [max_http_req_len]u8 = @splat(0),
        last_endpoint_len: usize = 0,

        fn isOnline(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.online_flag;
        }

        fn postJson(ctx: ?*anyopaque, req: HttpPostRequest, resp_buf: []u8) HttpPostResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.last_endpoint_len = req.endpoint.len;
            const blen = @min(req.body.len, self.last_body.len);
            @memcpy(self.last_body[0..blen], req.body[0..blen]);
            self.last_body_len = blen;
            if (self.outcome != .ok) return .{ .outcome = self.outcome };
            if (self.response_json.len > resp_buf.len) return .{ .outcome = .buffer_too_small };
            @memcpy(resp_buf[0..self.response_json.len], self.response_json);
            return .{
                .outcome = .ok,
                .status_code = self.status_code,
                .body_len = self.response_json.len,
            };
        }
    };

    var http = MockHttp{
        .response_json =
        \\{"version":1,"bubbles":[
        \\  {"id":1,"x":100,"y":180,"w":220,"h":140,"source":"Nani?!","translated":"What?!","confidence":91,"vertical":true},
        \\  {"id":2,"x":540,"y":360,"w":240,"h":130,"source":"Matte\u0021","translated":"Wait!","confidence":68,"vertical":false}
        \\]}
        ,
    };

    var bridge = TranslateBridge.init(null, .{
        .ctx = &http,
        .is_online = MockHttp.isOnline,
        .post_json = MockHttp.postJson,
    });
    try bridge.configureWifi("https://translate.example.invalid/v1/manga", "demo-token");
    bridge.setPageMetadata(.{ .page_width = 1072, .page_height = 1448 });

    var ov = overlay.TranslateOverlay.init(bridge.asNpuBackend());
    try std.testing.expectEqual(overlay.OverlayStatus.detecting_bubbles, ov.toggle(7, 12));
    try std.testing.expectEqual(overlay.OverlayStatus.ready, ov.poll());
    try std.testing.expectEqual(@as(usize, 2), ov.bubble_count);

    const sent = http.last_body[0..http.last_body_len];
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"book_id\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"page_index\":12") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"source_lang\":\"ja\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"target_lang\":\"en\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"page_w\":1072") != null);

    try std.testing.expectEqual(overlay.ConfidenceBadge.high, ov.bubbles[0].badge());
    try std.testing.expectEqual(overlay.ConfidenceBadge.medium, ov.bubbles[1].badge());
    try std.testing.expectEqualStrings("What?!", ov.bubbles[0].activeText());
    try std.testing.expectEqual(@as(?usize, 0), ov.tapBubbleAt(150, 220));
    try std.testing.expectEqualStrings("Nani?!", ov.bubbles[0].activeText());
    try std.testing.expectEqualStrings("Matte!", ov.bubbles[1].sourceText());
    try std.testing.expect(!ov.bubbles[1].vertical_source);

    http.online_flag = false;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_no_npu, ov.requestPage(7, 13));
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    http.online_flag = true;
    http.response_json = "{\"bubbles\":[{\"x\":10,\"y\":10,\"w\":50,\"h\":50,\"translated\":\"Hi\"}]}";
    try std.testing.expectEqual(overlay.OverlayStatus.detecting_bubbles, ov.requestPage(7, 14));
    try std.testing.expectEqual(overlay.OverlayStatus.error_recoverable, ov.poll());
    try std.testing.expectEqual(BridgeFailure.malformed_response, bridge.last_failure);
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    http.status_code = 503;
    http.response_json = "{\"bubbles\":[]}";
    try std.testing.expectEqual(overlay.OverlayStatus.detecting_bubbles, ov.requestPage(7, 15));
    try std.testing.expectEqual(overlay.OverlayStatus.error_recoverable, ov.poll());
    try std.testing.expectEqual(BridgeFailure.http_error, bridge.last_failure);
}

test "translate_bridge endpoint validation and strict JSON parser edge cases" {
    var bridge = TranslateBridge.init(null, null);
    try std.testing.expectError(error.InvalidEndpoint, bridge.configureWifi("ftp://example.invalid/tr", ""));
    try std.testing.expectError(error.InvalidEndpoint, bridge.configureWifi("https://example.invalid/\r\nX:1", ""));
    try std.testing.expectError(error.InvalidEndpoint, bridge.configureWifi("http://", ""));
    try bridge.configureWifi("http://translate.example.invalid:8080/api", "");

    var out: [4]overlay.TranslatedBubble = @splat(.{});
    try std.testing.expectEqual(@as(usize, 0), try parseResponseJson("{\"bubbles\":[]}", &out));

    try std.testing.expectError(
        error.OutOfRange,
        parseResponseJson(
            "{\"bubbles\":[{\"x\":1,\"y\":2,\"w\":30,\"h\":20,\"source\":\"a\",\"translated\":\"b\",\"confidence\":101}]}",
            &out,
        ),
    );

    try std.testing.expectError(
        error.OutOfRange,
        parseResponseJson(
            "{\"bubbles\":[{\"x\":1,\"y\":2,\"w\":0,\"h\":20,\"source\":\"a\",\"translated\":\"b\",\"confidence\":80}]}",
            &out,
        ),
    );

    try std.testing.expectError(error.InvalidJson, parseResponseJson("{\"bubbles\":[]} junk", &out));

    const unicode_json =
        \\{"meta":{"nested":[1,true,null,-3.5e2]},"bubbles":[
        \\  {"x":10,"y":20,"w":80,"h":40,"source":"\u306a\u306b","translated":"what","confidence":55,"extra":{"a":1}}
        \\]}
    ;
    try std.testing.expectEqual(@as(usize, 1), try parseResponseJson(unicode_json, &out));
    try std.testing.expectEqualStrings("\xe3\x81\xaa\xe3\x81\xab", out[0].sourceText());
    try std.testing.expectEqual(overlay.ConfidenceBadge.low, out[0].badge());
}

test "translate_bridge modes (local_npu_only, wifi_only) and real local runner delegation" {
    const ReadyProbe = struct {
        fn probe(_: ?*anyopaque, _: []const u8) ModelFileStatus {
            return .{ .exists = true, .size_bytes = 1024 * 1024, .valid_vela_header = true };
        }
    };
    const MockLocalRunner = struct {
        avail_state: overlay.NpuAvailability = .available,
        cancelled: u32 = 0,

        fn avail(ctx: *anyopaque, _: overlay.Language, _: overlay.Language) overlay.NpuAvailability {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.avail_state;
        }
        fn submit(_: *anyopaque, _: overlay.TranslateJobRequest) bool {
            return true;
        }
        fn poll(_: *anyopaque, out: []overlay.TranslatedBubble) overlay.PollOutcome {
            out[0] = overlay.TranslateOverlay.makeBubble(
                1,
                .{ .x = 50, .y = 60, .w = 180, .h = 90 },
                "Hai",
                "Yes",
                88,
                true,
            );
            return .{ .completed = 1 };
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancelled += 1;
        }
    };

    var runner = MockLocalRunner{};
    var bridge = TranslateBridge.init(.{ .probe_file = ReadyProbe.probe }, null);
    bridge.setMode(.local_npu_only);
    bridge.setLocalRunner(.{
        .ctx = &runner,
        .availability_fn = MockLocalRunner.avail,
        .submit_fn = MockLocalRunner.submit,
        .poll_fn = MockLocalRunner.poll,
        .cancel_fn = MockLocalRunner.cancel,
    });

    var ov = overlay.TranslateOverlay.init(bridge.asNpuBackend());
    try std.testing.expectEqual(overlay.OverlayStatus.detecting_bubbles, ov.toggle(2, 0));
    try std.testing.expectEqual(overlay.OverlayStatus.ready, ov.poll());
    try std.testing.expectEqual(@as(usize, 1), ov.bubble_count);
    try std.testing.expectEqualStrings("Yes", ov.bubbles[0].translatedText());

    runner.avail_state = .thermal_throttled;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_thermal, ov.requestPage(2, 1));

    bridge.setMode(.wifi_only);
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_no_npu, ov.requestPage(2, 2));
    try std.testing.expectEqual(BridgeFailure.wifi_not_configured, bridge.last_failure);
}

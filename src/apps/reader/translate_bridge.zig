//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Honest zero-heap translation bridge for `src/apps/reader/translate_overlay.zig`.
//!
//! 1. Real microSD Ethos-U55 `NPU1` (`.npub`) + `TMNT` (`.tmnt`) model probe
//!    (`ModelProbeHook`) inspecting `/MODELS/MANGA_OCR.NPUB` (+ optional
//!    `/MODELS/MANGA_DET.NPUB`) and `/MODELS/MANGA_NMT.TMNT`, plus `TRN1`
//!    (`.trn1`) chapter sidecar probing. Returns honest `.model_missing`
//!    (-> `.fallback_model_missing`) when models are absent or invalid, and
//!    NEVER fabricates translations or fake confidence scores.
//! 2. Optional user-configured Wi-Fi translation bridge (`TranslateHttpHook`):
//!    deterministic HTTP POST JSON request builder + strict bounded JSON
//!    response parser populating `TranslateOverlay` speech bubbles with real
//!    `ConfidenceBadge` scores and original-text peek, failing cleanly to
//!    `.error_recoverable` or `.fallback_no_npu` when offline or malformed.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const overlay = @import("translate_overlay.zig");
pub const npu_probe = @import("npu_model_probe.zig");

pub const ContainerError = npu_probe.ContainerError;
pub const ModelContainerFormat = npu_probe.ModelContainerFormat;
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

pub const default_det_model_path: []const u8 = "/MODELS/MANGA_DET.NPUB";
pub const default_ocr_model_path: []const u8 = "/MODELS/MANGA_OCR.NPUB";
pub const default_nmt_model_path: []const u8 = "/MODELS/MANGA_NMT.TMNT";
pub const default_sidecar_dir: []const u8 = "/TRANSLATIONS";

pub const max_endpoint_url_len: usize = 160;
pub const max_api_key_len: usize = 96;
pub const max_http_req_len: usize = 1024;
pub const max_http_resp_len: usize = 8192;
pub const max_json_depth: usize = 8;
pub const min_npu_model_bytes: u64 = npu_probe.npu1_header_bytes;

pub const BridgeError = error{
    BufferTooSmall,
    InvalidEndpoint,
    InvalidJson,
    MissingField,
    OutOfRange,
    NestingTooDeep,
};

pub const TranslateRoute = enum(u8) {
    none = 0,
    local_npu = 1,
    wifi_http = 2,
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
};

pub const ModelFileStatus = struct {
    exists: bool = false,
    size_bytes: u64 = 0,
    format: ModelContainerFormat = .unknown,
    valid_header: bool = false,
    /// Compatibility alias populated by SD head-probe hooks.
    valid_vela_header: bool = false,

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

    /// Construct a validated `ModelFileStatus` from a file prefix read off microSD.
    pub fn fromHeaderPrefix(head: []const u8, file_size: u64) ModelFileStatus {
        const fmt = detectContainerFormat(head);
        const valid = switch (fmt) {
            .npu1 => if (validateNpu1Header(head, file_size)) |_| true else |_| false,
            .tmnt => if (validateTmntHeader(head, file_size)) |_| true else |_| false,
            .trn1 => if (validateTrn1Header(head, file_size)) |_| true else |_| false,
            .unknown => false,
        };
        return .{
            .exists = true,
            .size_bytes = file_size,
            .format = fmt,
            .valid_header = valid,
            .valid_vela_header = valid,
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
    det: ModelFileStatus = .{},
    ocr: ModelFileStatus = .{},
    nmt: ModelFileStatus = .{},
    sidecar: ModelFileStatus = .{},

    pub fn bothReady(self: ModelProbeReport) bool {
        if (!self.probed) return false;
        if (!self.ocr.isReadyAs(.npu1) or !self.nmt.isReadyAs(.tmnt)) return false;
        if (self.det.exists and !self.det.isReadyAs(.npu1)) return false;
        return true;
    }

    pub fn hasSidecar(self: ModelProbeReport) bool {
        return self.sidecar.isReadyAs(.trn1);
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

pub const RequestOptions = struct {
    page_width: u16 = 0,
    page_height: u16 = 0,
    image_sha256_hex: []const u8 = "",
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

    last_probe: ModelProbeReport = .{},
    last_failure: BridgeFailure = .none,
    active_route: TranslateRoute = .none,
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

    /// Probes `/MODELS/MANGA_OCR.NPUB`, optional `/MODELS/MANGA_DET.NPUB`, and
    /// `/MODELS/MANGA_NMT.TMNT` on microSD.
    pub fn probeModels(self: *TranslateBridge) ModelProbeReport {
        const hook = self.model_probe orelse {
            self.last_probe = .{ .probed = false };
            return self.last_probe;
        };
        const report = ModelProbeReport{
            .probed = true,
            .det = hook.probe(default_det_model_path),
            .ocr = hook.probe(default_ocr_model_path),
            .nmt = hook.probe(default_nmt_model_path),
            .sidecar = self.last_probe.sidecar,
        };
        self.last_probe = report;
        return report;
    }

    /// Probes a cached `TRN1` (`.trn1`) chapter translation sidecar on microSD.
    pub fn probeSidecar(self: *TranslateBridge, path: []const u8) ModelFileStatus {
        const hook = self.model_probe orelse {
            self.last_probe.sidecar = .{};
            return .{};
        };
        const st = hook.probe(path);
        self.last_probe.sidecar = st;
        return st;
    }

    /// Returns a drop-in `translate_overlay.NpuBackend` vtable for `TranslateOverlay`.
    pub fn asNpuBackend(self: *TranslateBridge) overlay.NpuBackend {
        return .{
            .ctx = @ptrCast(self),
            .availability_fn = availVtable,
            .submit_fn = submitVtable,
            .poll_fn = pollVtable,
            .cancel_fn = cancelVtable,
        };
    }

    pub fn checkAvailability(
        self: *TranslateBridge,
        src: overlay.Language,
        dst: overlay.Language,
    ) overlay.NpuAvailability {
        self.last_failure = .none;

        if (self.mode == .wifi_only) {
            return self.checkWifiOnlyAvailability();
        }

        const report = self.probeModels();
        if (report.bothReady()) {
            if (self.local_runner) |runner| {
                const local_av = runner.availability(src, dst);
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

        // Local Vela models are absent or invalid.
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

    fn submitVtable(ctx: *anyopaque, req: overlay.TranslateJobRequest) bool {
        const self: *TranslateBridge = @ptrCast(@alignCast(ctx));
        self.pending_wifi = false;
        self.active_route = .none;
        self.last_failure = .none;

        // Route to real local Ethos-U55 runner only when Vela models are verified ready.
        if (self.mode != .wifi_only) {
            const report = self.probeModels();
            if (report.bothReady()) {
                if (self.local_runner) |runner| {
                    if (runner.availability(req.source_lang, req.target_lang) == .available) {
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
            .local_npu => {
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
        if (self.active_route == .local_npu) {
            if (self.local_runner) |runner| runner.cancel();
        }
        self.pending_wifi = false;
        self.active_route = .none;
    }
};

/// Builds a deterministic JSON translation request payload into `out`.
pub fn buildRequestJson(
    out: []u8,
    req: overlay.TranslateJobRequest,
    opts: RequestOptions,
) BridgeError![]const u8 {
    var pos: usize = 0;
    pos = try appendFmt(out, pos, "{{\"schema\":1,\"book_id\":{d},\"page_index\":{d},\"source_lang\":\"", .{
        req.book_id,
        req.page_index,
    });
    pos = try appendJsonEscaped(out, pos, req.source_lang.isoCode());
    pos = try appendLit(out, pos, "\",\"target_lang\":\"");
    pos = try appendJsonEscaped(out, pos, req.target_lang.isoCode());
    pos = try appendLit(out, pos, "\"");

    if (opts.page_width > 0 and opts.page_height > 0) {
        pos = try appendFmt(out, pos, ",\"page_w\":{d},\"page_h\":{d}", .{
            opts.page_width,
            opts.page_height,
        });
    }
    if (opts.image_sha256_hex.len > 0) {
        pos = try appendLit(out, pos, ",\"image_sha256\":\"");
        pos = try appendJsonEscaped(out, pos, opts.image_sha256_hex);
        pos = try appendLit(out, pos, "\"");
    }
    pos = try appendLit(out, pos, "}");
    return out[0..pos];
}

/// Strictly parses a bounded JSON translation response `{"bubbles":[...]}` into
/// `out_bubbles`. Rejects malformed JSON, missing required fields, or invalid
/// confidence scores (never fabricates translations or confidence values).
pub fn parseResponseJson(
    json: []const u8,
    out_bubbles: []overlay.TranslatedBubble,
) BridgeError!usize {
    var p = JsonParser{ .src = json };
    p.skipWs();
    try p.expectChar('{');
    p.skipWs();

    var found_bubbles = false;
    var count: usize = 0;
    var key_buf: [32]u8 = undefined;

    if (!p.consumeIf('}')) {
        while (true) {
            p.skipWs();
            const key = try p.parseString(&key_buf);
            p.skipWs();
            try p.expectChar(':');
            p.skipWs();

            if (std.mem.eql(u8, key, "bubbles")) {
                if (found_bubbles) return error.InvalidJson;
                found_bubbles = true;
                count = try p.parseBubblesArray(out_bubbles);
            } else {
                try p.skipValue(0);
            }

            p.skipWs();
            if (p.consumeIf(',')) continue;
            try p.expectChar('}');
            break;
        }
    }

    p.skipWs();
    if (p.pos != p.src.len) return error.InvalidJson;
    if (!found_bubbles) return error.MissingField;
    return count;
}

/// Validates that `endpoint` is an HTTP or HTTPS URL with non-empty host and no control chars.
pub fn isSafeHttpEndpoint(endpoint: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, endpoint, "https://"))
        endpoint["https://".len..]
    else if (std.mem.startsWith(u8, endpoint, "http://"))
        endpoint["http://".len..]
    else
        return false;

    if (rest.len == 0 or rest[0] == '/' or rest[0] == ':' or rest[0] == ' ') return false;
    for (endpoint) |c| {
        if (c <= 0x20 or c >= 0x7F) return false;
    }
    return true;
}

const JsonParser = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *JsonParser) void {
        while (self.pos < self.src.len) : (self.pos += 1) {
            switch (self.src[self.pos]) {
                ' ', '\t', '\r', '\n' => {},
                else => break,
            }
        }
    }

    fn peek(self: *const JsonParser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn consumeIf(self: *JsonParser, ch: u8) bool {
        if (self.pos < self.src.len and self.src[self.pos] == ch) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn expectChar(self: *JsonParser, ch: u8) BridgeError!void {
        if (!self.consumeIf(ch)) return error.InvalidJson;
    }

    fn parseBubblesArray(self: *JsonParser, out: []overlay.TranslatedBubble) BridgeError!usize {
        try self.expectChar('[');
        self.skipWs();
        var count: usize = 0;
        const limit = @min(out.len, overlay.max_bubbles);

        if (self.consumeIf(']')) return 0;

        while (true) {
            self.skipWs();
            const bubble = try self.parseBubbleObj(@intCast(count + 1));
            if (count < limit) {
                out[count] = bubble;
                count += 1;
            }
            self.skipWs();
            if (self.consumeIf(',')) continue;
            try self.expectChar(']');
            break;
        }
        return count;
    }

    fn parseBubbleObj(self: *JsonParser, default_id: u16) BridgeError!overlay.TranslatedBubble {
        try self.expectChar('{');
        self.skipWs();

        var id: u16 = default_id;
        var x: ?u16 = null;
        var y: ?u16 = null;
        var w: ?u16 = null;
        var h: ?u16 = null;
        var conf: ?u8 = null;
        var vertical: bool = true;

        var src_buf: [overlay.max_source_text_len]u8 = @splat(0);
        var src_len: ?usize = null;
        var tr_buf: [overlay.max_translated_text_len]u8 = @splat(0);
        var tr_len: ?usize = null;
        var key_buf: [32]u8 = undefined;

        if (!self.consumeIf('}')) {
            while (true) {
                self.skipWs();
                const key = try self.parseString(&key_buf);
                self.skipWs();
                try self.expectChar(':');
                self.skipWs();

                if (std.mem.eql(u8, key, "id")) {
                    const v = try self.parseU64();
                    if (v > std.math.maxInt(u16)) return error.OutOfRange;
                    id = @intCast(v);
                } else if (std.mem.eql(u8, key, "x")) {
                    x = try self.parseU16();
                } else if (std.mem.eql(u8, key, "y")) {
                    y = try self.parseU16();
                } else if (std.mem.eql(u8, key, "w")) {
                    w = try self.parseU16();
                } else if (std.mem.eql(u8, key, "h")) {
                    h = try self.parseU16();
                } else if (std.mem.eql(u8, key, "confidence")) {
                    const v = try self.parseU64();
                    if (v > 100) return error.OutOfRange;
                    conf = @intCast(v);
                } else if (std.mem.eql(u8, key, "vertical")) {
                    vertical = try self.parseBool();
                } else if (std.mem.eql(u8, key, "source")) {
                    const s = try self.parseStringTrunc(&src_buf);
                    src_len = s.len;
                } else if (std.mem.eql(u8, key, "translated")) {
                    const t = try self.parseStringTrunc(&tr_buf);
                    tr_len = t.len;
                } else {
                    try self.skipValue(1);
                }

                self.skipWs();
                if (self.consumeIf(',')) continue;
                try self.expectChar('}');
                break;
            }
        }

        const rx = x orelse return error.MissingField;
        const ry = y orelse return error.MissingField;
        const rw = w orelse return error.MissingField;
        const rh = h orelse return error.MissingField;
        const rc = conf orelse return error.MissingField;
        const sl = src_len orelse return error.MissingField;
        const tl = tr_len orelse return error.MissingField;
        if (rw == 0 or rh == 0 or tl == 0) return error.OutOfRange;

        return overlay.TranslateOverlay.makeBubble(
            id,
            .{ .x = rx, .y = ry, .w = rw, .h = rh },
            src_buf[0..sl],
            tr_buf[0..tl],
            rc,
            vertical,
        );
    }

    fn parseU16(self: *JsonParser) BridgeError!u16 {
        const v = try self.parseU64();
        if (v > std.math.maxInt(u16)) return error.OutOfRange;
        return @intCast(v);
    }

    fn parseU64(self: *JsonParser) BridgeError!u64 {
        const start = self.pos;
        if (start >= self.src.len or !std.ascii.isDigit(self.src[start])) return error.InvalidJson;
        if (self.src[start] == '0' and start + 1 < self.src.len and std.ascii.isDigit(self.src[start + 1])) {
            return error.InvalidJson;
        }
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        return std.fmt.parseInt(u64, self.src[start..self.pos], 10) catch return error.OutOfRange;
    }

    fn parseBool(self: *JsonParser) BridgeError!bool {
        if (std.mem.startsWith(u8, self.src[self.pos..], "true")) {
            self.pos += 4;
            return true;
        }
        if (std.mem.startsWith(u8, self.src[self.pos..], "false")) {
            self.pos += 5;
            return false;
        }
        return error.InvalidJson;
    }

    fn parseString(self: *JsonParser, dst: []u8) BridgeError![]const u8 {
        return self.parseStringInner(dst, false);
    }

    fn parseStringTrunc(self: *JsonParser, dst: []u8) BridgeError![]const u8 {
        return self.parseStringInner(dst, true);
    }

    fn parseStringInner(self: *JsonParser, dst: []u8, allow_trunc: bool) BridgeError![]const u8 {
        try self.expectChar('"');
        var out_len: usize = 0;

        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == '"') {
                const safe_len = ui_gfx.utf8SafeLen(dst[0..out_len]);
                return dst[0..safe_len];
            }
            if (c < 0x20) return error.InvalidJson;
            if (c != '\\') {
                if (out_len < dst.len) {
                    dst[out_len] = c;
                    out_len += 1;
                } else if (!allow_trunc) {
                    return error.BufferTooSmall;
                }
                continue;
            }
            if (self.pos >= self.src.len) return error.InvalidJson;
            const esc = self.src[self.pos];
            self.pos += 1;
            if (esc == 'u') {
                const cp = try self.parseUnicodeEscape();
                var enc: [4]u8 = undefined;
                const elen = std.unicode.utf8Encode(cp, &enc) catch return error.InvalidJson;
                if (out_len + elen <= dst.len) {
                    @memcpy(dst[out_len .. out_len + elen], enc[0..elen]);
                    out_len += elen;
                } else if (!allow_trunc) {
                    return error.BufferTooSmall;
                }
                continue;
            }
            const decoded: u8 = switch (esc) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 0x08,
                'f' => 0x0C,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return error.InvalidJson,
            };
            if (out_len < dst.len) {
                dst[out_len] = decoded;
                out_len += 1;
            } else if (!allow_trunc) {
                return error.BufferTooSmall;
            }
        }
        return error.InvalidJson;
    }

    fn parseUnicodeEscape(self: *JsonParser) BridgeError!u21 {
        if (self.pos + 4 > self.src.len) return error.InvalidJson;
        const unit = std.fmt.parseInt(u16, self.src[self.pos .. self.pos + 4], 16) catch return error.InvalidJson;
        self.pos += 4;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            if (self.pos + 6 > self.src.len or self.src[self.pos] != '\\' or self.src[self.pos + 1] != 'u') {
                return error.InvalidJson;
            }
            const low = std.fmt.parseInt(u16, self.src[self.pos + 2 .. self.pos + 6], 16) catch return error.InvalidJson;
            if (low < 0xDC00 or low > 0xDFFF) return error.InvalidJson;
            self.pos += 6;
            const hi_part: u21 = @as(u21, unit - 0xD800) << 10;
            const lo_part: u21 = @as(u21, low - 0xDC00);
            return 0x10000 + hi_part + lo_part;
        }
        if (unit >= 0xDC00 and unit <= 0xDFFF) return error.InvalidJson;
        return @intCast(unit);
    }

    fn skipValue(self: *JsonParser, depth: usize) BridgeError!void {
        if (depth >= max_json_depth) return error.NestingTooDeep;
        self.skipWs();
        const ch = self.peek() orelse return error.InvalidJson;
        switch (ch) {
            '"' => {
                var scratch: [16]u8 = undefined;
                _ = try self.parseStringTrunc(&scratch);
            },
            '{' => {
                self.pos += 1;
                self.skipWs();
                if (self.consumeIf('}')) return;
                var scratch: [16]u8 = undefined;
                while (true) {
                    self.skipWs();
                    _ = try self.parseStringTrunc(&scratch);
                    self.skipWs();
                    try self.expectChar(':');
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.consumeIf(',')) continue;
                    try self.expectChar('}');
                    return;
                }
            },
            '[' => {
                self.pos += 1;
                self.skipWs();
                if (self.consumeIf(']')) return;
                while (true) {
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.consumeIf(',')) continue;
                    try self.expectChar(']');
                    return;
                }
            },
            't' => _ = try self.parseBool(),
            'f' => _ = try self.parseBool(),
            'n' => {
                if (!std.mem.startsWith(u8, self.src[self.pos..], "null")) return error.InvalidJson;
                self.pos += 4;
            },
            '-', '0'...'9' => try self.skipNumber(),
            else => return error.InvalidJson,
        }
    }

    fn skipNumber(self: *JsonParser) BridgeError!void {
        if (self.consumeIf('-')) {}
        if (self.pos >= self.src.len or !std.ascii.isDigit(self.src[self.pos])) return error.InvalidJson;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        if (self.consumeIf('.')) {
            if (self.pos >= self.src.len or !std.ascii.isDigit(self.src[self.pos])) return error.InvalidJson;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        }
        if (self.consumeIf('e') or self.consumeIf('E')) {
            _ = self.consumeIf('+') or self.consumeIf('-');
            if (self.pos >= self.src.len or !std.ascii.isDigit(self.src[self.pos])) return error.InvalidJson;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        }
    }
};

fn appendLit(out: []u8, pos: usize, lit: []const u8) BridgeError!usize {
    if (pos + lit.len > out.len) return error.BufferTooSmall;
    @memcpy(out[pos .. pos + lit.len], lit);
    return pos + lit.len;
}

fn appendFmt(out: []u8, pos: usize, comptime fmt: []const u8, args: anytype) BridgeError!usize {
    const s = std.fmt.bufPrint(out[pos..], fmt, args) catch return error.BufferTooSmall;
    return pos + s.len;
}

fn appendJsonEscaped(out: []u8, start_pos: usize, text: []const u8) BridgeError!usize {
    var pos = start_pos;
    for (text) |c| {
        switch (c) {
            '"' => pos = try appendLit(out, pos, "\\\""),
            '\\' => pos = try appendLit(out, pos, "\\\\"),
            '\n' => pos = try appendLit(out, pos, "\\n"),
            '\r' => pos = try appendLit(out, pos, "\\r"),
            '\t' => pos = try appendLit(out, pos, "\\t"),
            else => {
                if (c < 0x20) {
                    pos = try appendFmt(out, pos, "\\u00{x:0>2}", .{c});
                } else {
                    if (pos >= out.len) return error.BufferTooSmall;
                    out[pos] = c;
                    pos += 1;
                }
            },
        }
    }
    return pos;
}

test {
    _ = npu_probe;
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

    // Neither model present -> honest fallback_model_missing, zero fabricated bubbles.
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_model_missing, ov.toggle(1, 0));
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);
    try std.testing.expectEqual(BridgeFailure.models_missing, bridge.last_failure);
    try std.testing.expectEqual(@as(u32, 1), sd.probed_ocr);
    try std.testing.expectEqual(@as(u32, 1), sd.probed_nmt);

    // Only OCR .npub present, NMT .tmnt still missing -> still fallback_model_missing.
    sd.has_ocr = true;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_model_missing, ov.requestPage(1, 1));
    try std.testing.expect(!bridge.last_probe.bothReady());

    // Both NPU1 OCR and TMNT NMT present, but no local Ethos-U55 runtime bound -> honest fallback_no_npu.
    sd.has_nmt = true;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_no_npu, ov.requestPage(1, 2));
    try std.testing.expect(bridge.last_probe.bothReady());
    try std.testing.expectEqual(BridgeFailure.npu_runtime_unbound, bridge.last_failure);
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    // TRN1 sidecar probe reports readiness cleanly.
    try std.testing.expect(!bridge.probeSidecar("/TRANSLATIONS/CH01.TRN1").isReadyAs(.trn1));
    sd.has_trn1 = true;
    try std.testing.expect(bridge.probeSidecar("/TRANSLATIONS/CH01.TRN1").isReadyAs(.trn1));
    try std.testing.expect(bridge.last_probe.hasSidecar());

    // Raw uncontainerized TFL3/VELA headers are now rejected.
    try std.testing.expect(!isValidVelaHeader("\x20\x00\x00\x00TFL3extra"));
    try std.testing.expect(!isValidVelaHeader("VELA\x01\x00\x00\x00"));
    try std.testing.expect(!isValidVelaHeader("GARBAGE0"));
    try std.testing.expect(!isValidVelaHeader("short"));

    // Valid NPU1 32-byte header prefix passes fromHeaderPrefix and isValidVelaHeader.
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

    // Verify request JSON payload was properly constructed.
    const sent = http.last_body[0..http.last_body_len];
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"book_id\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"page_index\":12") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"source_lang\":\"ja\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"target_lang\":\"en\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"page_w\":1072") != null);

    // Verify confidence badges and original-text peek.
    try std.testing.expectEqual(overlay.ConfidenceBadge.high, ov.bubbles[0].badge());
    try std.testing.expectEqual(overlay.ConfidenceBadge.medium, ov.bubbles[1].badge());
    try std.testing.expectEqualStrings("What?!", ov.bubbles[0].activeText());
    try std.testing.expectEqual(@as(?usize, 0), ov.tapBubbleAt(150, 220));
    try std.testing.expectEqualStrings("Nani?!", ov.bubbles[0].activeText());
    try std.testing.expectEqualStrings("Matte!", ov.bubbles[1].sourceText());
    try std.testing.expect(!ov.bubbles[1].vertical_source);

    // Offline -> honest fallback_no_npu.
    http.online_flag = false;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_no_npu, ov.requestPage(7, 13));
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    // Malformed JSON -> honest error_recoverable (zero fabricated bubbles).
    http.online_flag = true;
    http.response_json = "{\"bubbles\":[{\"x\":10,\"y\":10,\"w\":50,\"h\":50,\"translated\":\"Hi\"}]}";
    try std.testing.expectEqual(overlay.OverlayStatus.detecting_bubbles, ov.requestPage(7, 14));
    try std.testing.expectEqual(overlay.OverlayStatus.error_recoverable, ov.poll());
    try std.testing.expectEqual(BridgeFailure.malformed_response, bridge.last_failure);
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    // HTTP 503 error -> error_recoverable.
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
    // Empty bubble list is valid (scenery page with 0 bubbles).
    try std.testing.expectEqual(@as(usize, 0), try parseResponseJson("{\"bubbles\":[]}", &out));

    // Confidence > 100 rejected.
    try std.testing.expectError(
        error.OutOfRange,
        parseResponseJson(
            "{\"bubbles\":[{\"x\":1,\"y\":2,\"w\":30,\"h\":20,\"source\":\"a\",\"translated\":\"b\",\"confidence\":101}]}",
            &out,
        ),
    );

    // Zero width rejected.
    try std.testing.expectError(
        error.OutOfRange,
        parseResponseJson(
            "{\"bubbles\":[{\"x\":1,\"y\":2,\"w\":0,\"h\":20,\"source\":\"a\",\"translated\":\"b\",\"confidence\":80}]}",
            &out,
        ),
    );

    // Trailing garbage rejected.
    try std.testing.expectError(error.InvalidJson, parseResponseJson("{\"bubbles\":[]} junk", &out));

    // Unicode BMP escape (\u306a\u306b) and extra unknown nested fields skipped cleanly.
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

    // Thermal throttle propagates honestly.
    runner.avail_state = .thermal_throttled;
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_thermal, ov.requestPage(2, 1));

    // wifi_only without configured Wi-Fi returns honest fallback_no_npu.
    bridge.setMode(.wifi_only);
    try std.testing.expectEqual(overlay.OverlayStatus.fallback_no_npu, ov.requestPage(2, 2));
    try std.testing.expectEqual(BridgeFailure.wifi_not_configured, bridge.last_failure);
}

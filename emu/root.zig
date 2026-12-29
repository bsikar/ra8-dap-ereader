//! Root namespace for `bsikar/ra8-dap-ereader/emu/`.
const std = @import("std");

pub const parts = @import("parts");
pub const board = parts;
pub const driver_parity = @import("driver_parity.zig");
pub const e2e_boot = @import("e2e_boot.zig");
pub const epd_panel = parts.epd_panel;
pub const fault_soak = @import("fault_soak.zig");
pub const files_and_apps_e2e = @import("files_and_apps_e2e.zig");
pub const full_device_e2e = @import("full_device_e2e.zig");
pub const ics = parts.ics;
pub const mcp_http_e2e = @import("mcp_http_e2e.zig");
pub const mcp_main = @import("mcp_main.zig");
pub const mcp_protocol = @import("mcp_protocol.zig");
pub const mcp_server = @import("mcp_server.zig");
pub const rewind_e2e = @import("rewind_e2e.zig");
pub const scenarios = @import("scenarios.zig");
pub const sd_persistence_e2e = @import("sd_persistence_e2e.zig");
pub const web_audio = @import("web_audio.zig");
pub const web_http = @import("web_http.zig");
pub const web_http_e2e = @import("web_http_e2e.zig");
pub const web_png = @import("web_png.zig");
pub const web_sd = @import("web_sd.zig");
pub const web_sd_fat = @import("web_sd_fat.zig");
pub const web_server = @import("web_server.zig");
pub const web_session = @import("web_session.zig");
pub const web_session_json = @import("web_session_json.zig");

test {
    std.testing.refAllDecls(@This());
}

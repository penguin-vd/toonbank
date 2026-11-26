//! The root of `toonbank.clap`: our own plugins (`plugins/plugins.zig`) for other CLAP hosts.

const c = @import("clap");
const plugins = @import("plugins/plugins.zig");

export const clap_entry: c.clap_plugin_entry_t = plugins.entry.*;

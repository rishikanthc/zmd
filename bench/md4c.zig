//! Minimal hand-written bindings for md4c 0.5.2 (md4c.h / md4c-html.h).
pub const Callback = *const fn (c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_int;
pub const TextCallback = *const fn (c_int, [*]const u8, c_uint, ?*anyopaque) callconv(.c) c_int;

pub const Parser = extern struct {
    abi_version: c_uint = 0,
    flags: c_uint,
    enter_block: Callback,
    leave_block: Callback,
    enter_span: Callback,
    leave_span: Callback,
    text: TextCallback,
    debug_log: ?*const anyopaque = null,
    syntax: ?*const anyopaque = null,
};

pub const OutputCallback = *const fn ([*]const u8, c_uint, ?*anyopaque) callconv(.c) void;

pub extern fn md_parse(text: [*]const u8, size: c_uint, parser: *const Parser, userdata: ?*anyopaque) c_int;
pub extern fn md_html(input: [*]const u8, size: c_uint, out: OutputCallback, userdata: ?*anyopaque, parser_flags: c_uint, renderer_flags: c_uint) c_int;

pub const FLAG_PERMISSIVEAUTOLINKS: c_uint = 0x0008 | 0x0004 | 0x0400;
pub const FLAG_TABLES: c_uint = 0x0100;
pub const FLAG_STRIKETHROUGH: c_uint = 0x0200;
pub const FLAG_TASKLISTS: c_uint = 0x0800;
pub const FLAG_LATEXMATHSPANS: c_uint = 0x1000;
pub const DIALECT_GITHUB: c_uint = FLAG_PERMISSIVEAUTOLINKS | FLAG_TABLES | FLAG_STRIKETHROUGH | FLAG_TASKLISTS;

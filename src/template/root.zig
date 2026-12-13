//! zmd's template language: turns data into Markdown with variables, filters and logic.
//! A Zig port of knap (https://github.com/obsidianmd/knap), the TypeScript reference.
//! knap is MIT-licensed, Copyright (c) 2026 Obsidian; see src/template/LICENSE.

pub const js = @import("js.zig");
pub const value = @import("value.zig");
pub const json = @import("json.zig");
pub const tokenizer = @import("tokenizer.zig");
pub const errors = @import("errors.zig");
pub const limits = @import("limits.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const validate = @import("validate.zig");
pub const filter = @import("filter.zig");
pub const jsops = @import("jsops.zig");
pub const render = @import("render.zig");
pub const engine = @import("engine.zig");
pub const filter_util = @import("filter_util.zig");
pub const filters = @import("filters.zig");
pub const filter_testing = @import("filter_testing.zig");
pub const regex = @import("regex.zig");
pub const parser_utils = @import("parser_utils.zig");

pub const parity_test = @import("parity_test.zig");

pub const Value = value.Value;
pub const Object = value.Object;

test {
    @import("std").testing.refAllDecls(@This());
}

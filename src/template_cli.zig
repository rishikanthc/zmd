//! `zmd template`: render, batch and validate templates from the command line.
//! Ported from knap's src/cli.ts and src/cli/*.ts (see src/template/LICENSE).

const std = @import("std");
const Allocator = std.mem.Allocator;
const tmpl = @import("template");
const help_data = @import("template/help_data.zig");

const Value = tmpl.Value;
const Object = tmpl.Object;

const version = @import("build_options").version;

const Failure = error{CliFailure};

// ---------------------------------------------------------------------------
// I/O helpers
// ---------------------------------------------------------------------------

const Io = struct {
    io: std.Io,
    arena: Allocator,
    stdout_buf: std.ArrayList(u8) = .empty,
    exit_code: u8 = 0,
    fail_message: []const u8 = "",

    fn out(c: *Io, bytes: []const u8) !void {
        try c.stdout_buf.appendSlice(c.arena, bytes);
    }

    fn err(c: *Io, bytes: []const u8) !void {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stderr().writer(c.io, &buf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    fn errFmt(c: *Io, comptime fmt: []const u8, args: anytype) !void {
        try c.err(try std.fmt.allocPrint(c.arena, fmt, args));
    }

    fn flushStdout(c: *Io) void {
        var buf: [65536]u8 = undefined;
        var w = std.Io.File.stdout().writer(c.io, &buf);
        w.interface.writeAll(c.stdout_buf.items) catch return;
        w.interface.flush() catch return;
    }

    fn fail(c: *Io, comptime fmt: []const u8, args: anytype) Failure {
        c.fail_message = std.fmt.allocPrint(c.arena, fmt, args) catch "out of memory";
        return error.CliFailure;
    }

    fn readStdin(c: *Io) ![]const u8 {
        if (std.Io.File.stdin().isTty(c.io) catch false) {
            return c.fail("No piped input. Pass a template file, use --template, or pipe input to stdin.", .{});
        }
        var buf: [16384]u8 = undefined;
        var fr = std.Io.File.stdin().reader(c.io, &buf);
        return fr.interface.allocRemaining(c.arena, .unlimited);
    }

    fn readFile(c: *Io, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .unlimited) catch |e| return c.fsFail(e, "open", path);
    }

    /// Mimic Node's `ENOENT: no such file or directory, open 'path'` messages.
    fn fsFail(c: *Io, e: anyerror, syscall: []const u8, path: []const u8) Failure {
        const desc: struct { code: []const u8, text: []const u8 } = switch (e) {
            error.FileNotFound => .{ .code = "ENOENT", .text = "no such file or directory" },
            error.AccessDenied, error.PermissionDenied => .{ .code = "EACCES", .text = "permission denied" },
            error.IsDir => .{ .code = "EISDIR", .text = "illegal operation on a directory" },
            error.NotDir => .{ .code = "ENOTDIR", .text = "not a directory" },
            error.PathAlreadyExists => .{ .code = "EEXIST", .text = "file already exists" },
            else => .{ .code = "EIO", .text = @errorName(e) },
        };
        return c.fail("{s}: {s}, {s} '{s}'", .{ desc.code, desc.text, syscall, path });
    }
};

// ---------------------------------------------------------------------------
// Argument parsing (mirrors node:util parseArgs in strict mode)
// ---------------------------------------------------------------------------

const OptKind = enum { string, boolean };

const OptSpec = struct { name: []const u8, short: ?u8 = null, kind: OptKind, multiple: bool = false };

const specs = [_]OptSpec{
    .{ .name = "template", .short = 't', .kind = .string },
    .{ .name = "data", .short = 'd', .kind = .string },
    .{ .name = "data-json", .kind = .string },
    .{ .name = "set", .kind = .string, .multiple = true },
    .{ .name = "output", .short = 'o', .kind = .string },
    .{ .name = "output-dir", .kind = .string },
    .{ .name = "filename", .kind = .string },
    .{ .name = "overwrite", .kind = .boolean },
    .{ .name = "format", .kind = .string },
    .{ .name = "dry-run", .kind = .boolean },
    .{ .name = "help", .short = 'h', .kind = .boolean },
    .{ .name = "version", .short = 'v', .kind = .boolean },
};

const Parsed = struct {
    /// Option name → values (booleans store "true"), in the order given.
    seen: std.ArrayList(struct { name: []const u8, value: []const u8 }) = .empty,
    positionals: std.ArrayList([]const u8) = .empty,

    fn has(p: *const Parsed, name: []const u8) bool {
        return p.get(name) != null;
    }

    /// Last value for `name`.
    fn get(p: *const Parsed, name: []const u8) ?[]const u8 {
        var i = p.seen.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, p.seen.items[i].name, name)) return p.seen.items[i].value;
        }
        return null;
    }

    fn count(p: *const Parsed) usize {
        return p.seen.items.len;
    }
};

fn specByName(name: []const u8) ?OptSpec {
    for (specs) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn specByShort(c: u8) ?OptSpec {
    for (specs) |s| if (s.short != null and s.short.? == c) return s;
    return null;
}

fn optionLabel(c: *Io, s: OptSpec) ![]const u8 {
    const val: []const u8 = if (s.kind == .string) " <value>" else "";
    if (s.short) |sh| return std.fmt.allocPrint(c.arena, "-{c}, --{s}{s}", .{ sh, s.name, val });
    return std.fmt.allocPrint(c.arena, "--{s}{s}", .{ s.name, val });
}

fn isOptionLike(s: []const u8) bool {
    return s.len > 1 and s[0] == '-';
}

fn parseArgs(c: *Io, args: []const []const u8) !Parsed {
    var p: Parsed = .{};
    var i: usize = 0;
    var terminated = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (terminated or a.len < 2 or a[0] != '-') {
            try p.positionals.append(c.arena, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            terminated = true;
            continue;
        }
        if (a[1] == '-') {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const name = a[2 .. eq orelse a.len];
            const spec = specByName(name) orelse return c.fail("Unknown option '--{s}'. To specify a positional argument starting with a '-', place it at the end of the command after '--', as in '-- \"--{s}\"", .{ name, name });
            if (spec.kind == .boolean) {
                if (eq != null) return c.fail("Option '--{s}' does not take an argument", .{name});
                try p.seen.append(c.arena, .{ .name = spec.name, .value = "true" });
                continue;
            }
            if (eq) |e| {
                try p.seen.append(c.arena, .{ .name = spec.name, .value = a[e + 1 ..] });
                continue;
            }
            if (i + 1 >= args.len) return c.fail("Option '{s}' argument missing", .{try optionLabel(c, spec)});
            const next = args[i + 1];
            if (isOptionLike(next)) {
                return c.fail("Option '{s}' argument is ambiguous.\nDid you forget to specify the option argument for '{s}'?\nTo specify an option argument starting with a dash use '--{s}=-XYZ'.", .{ if (spec.short) |sh| try std.fmt.allocPrint(c.arena, "-{c}", .{sh}) else try std.fmt.allocPrint(c.arena, "--{s}", .{spec.name}), if (spec.short) |sh| try std.fmt.allocPrint(c.arena, "-{c}", .{sh}) else try std.fmt.allocPrint(c.arena, "--{s}", .{spec.name}), spec.name });
            }
            i += 1;
            try p.seen.append(c.arena, .{ .name = spec.name, .value = next });
            continue;
        }
        // Short option group: -abc, -tvalue
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            const spec = specByShort(a[k]) orelse return c.fail("Unknown option '-{c}'. To specify a positional argument starting with a '-', place it at the end of the command after '--', as in '-- \"-{c}\"", .{ a[k], a[k] });
            if (spec.kind == .boolean) {
                try p.seen.append(c.arena, .{ .name = spec.name, .value = "true" });
                continue;
            }
            if (k + 1 < a.len) {
                try p.seen.append(c.arena, .{ .name = spec.name, .value = a[k + 1 ..] });
                break;
            }
            if (i + 1 >= args.len) return c.fail("Option '{s}' argument missing", .{try optionLabel(c, spec)});
            const next = args[i + 1];
            if (isOptionLike(next)) {
                return c.fail("Option '-{c}' argument is ambiguous.\nDid you forget to specify the option argument for '-{c}'?\nTo specify an option argument starting with a dash use '--{s}=-XYZ' or '-{c}-XYZ'.", .{ a[k], a[k], spec.name, a[k] });
            }
            i += 1;
            try p.seen.append(c.arena, .{ .name = spec.name, .value = next });
            break;
        }
    }
    return p;
}

// ---------------------------------------------------------------------------
// Data
// ---------------------------------------------------------------------------

fn stripBom(s: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s[3..] else s;
}

fn parseJsonText(c: *Io, text: []const u8, source: []const u8) !Value {
    return tmpl.json.parse(c.arena, stripBom(text)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => c.fail("Invalid JSON in {s}. Expected a JSON object or array of objects containing template variables.", .{source}),
    };
}

fn requireObject(c: *Io, v: Value, source: []const u8) !*Object {
    if (v != .object) return c.fail("Data in {s} must be a JSON object containing template variables.", .{source});
    return v.object;
}

fn parseData(c: *Io, text: []const u8, source: []const u8) !*Object {
    return requireObject(c, try parseJsonText(c, text, source), source);
}

fn mergeOverrides(c: *Io, base: *const Object, overrides: *const Object) !*Object {
    const out = try tmpl.render.cloneObject(c.arena, base);
    for (overrides.keys.items, overrides.vals.items) |k, v| try out.set(c.arena, k, v);
    return out;
}

// ---------------------------------------------------------------------------
// CSV (port of src/cli/csv.ts)
// ---------------------------------------------------------------------------

fn parseCsv(c: *Io, input: []const u8, source: []const u8) ![]*Object {
    const text = stripBom(input);
    var rows: std.ArrayList([]const []const u8) = .empty;
    var row: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var quoted = false;
    var closed_quote = false;
    var started = false;
    var line: u32 = 1;

    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (quoted) {
            if (ch == '"') {
                if (i + 1 < text.len and text[i + 1] == '"') {
                    try field.append(c.arena, '"');
                    i += 1;
                } else {
                    quoted = false;
                    closed_quote = true;
                }
            } else {
                try field.append(c.arena, ch);
                if (ch == '\n' or (ch == '\r' and !(i + 1 < text.len and text[i + 1] == '\n'))) line += 1;
            }
            continue;
        }
        if (ch == ',') {
            try row.append(c.arena, field.items);
            field = .empty;
            closed_quote = false;
            started = true;
        } else if (ch == '\n' or ch == '\r') {
            if (started or row.items.len > 0) {
                try row.append(c.arena, field.items);
                field = .empty;
                closed_quote = false;
                try rows.append(c.arena, row.items);
            }
            row = .empty;
            started = false;
            if (ch == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
            line += 1;
        } else if (closed_quote) {
            return c.fail("{s}:{d}: Invalid CSV: Unexpected character after a closing quote.", .{ source, line });
        } else if (ch == '"') {
            if (field.items.len > 0) return c.fail("{s}:{d}: Invalid CSV: Quote inside an unquoted field.", .{ source, line });
            quoted = true;
            started = true;
        } else {
            try field.append(c.arena, ch);
            started = true;
        }
    }
    if (quoted) return c.fail("{s}:{d}: Invalid CSV: Unclosed quoted field.", .{ source, line });
    if (started or row.items.len > 0) {
        try row.append(c.arena, field.items);
        try rows.append(c.arena, row.items);
    }
    if (rows.items.len == 0) return c.fail("{s}: CSV requires nonempty column headers.", .{source});
    const headers = rows.items[0];
    if (headers.len == 0) return c.fail("{s}: CSV requires nonempty column headers.", .{source});
    for (headers) |h| if (tmpl.js.trim(h).len == 0) return c.fail("{s}: CSV requires nonempty column headers.", .{source});
    for (headers, 0..) |h, a| for (headers[a + 1 ..]) |g| {
        if (std.mem.eql(u8, h, g)) return c.fail("{s}: CSV column headers must be unique.", .{source});
    };
    const out = try c.arena.alloc(*Object, rows.items.len - 1);
    for (rows.items[1..], 0..) |values, idx| {
        if (values.len != headers.len) return c.fail("{s}: CSV record {d} has {d} fields; expected {d}.", .{ source, idx + 1, values.len, headers.len });
        const o = try Object.create(c.arena);
        for (headers, values) |h, v| try o.set(c.arena, h, .{ .string = v });
        out[idx] = o;
    }
    return out;
}

// ---------------------------------------------------------------------------
// Diagnostics
// ---------------------------------------------------------------------------

fn isStandardFilter(name: []const u8) bool {
    for (tmpl.filters.order) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn reportDiagnostics(c: *Io, errs: []const tmpl.errors.TemplateError, warns: []const tmpl.errors.TemplateWarning, label: []const u8) !void {
    for (warns) |w| try c.errFmt("{s}:{d}:{d}: warning {s} ({s}): {s}\n", .{ label, w.line, w.column, @tagName(w.code), w.filter, w.message });
    for (errs) |e| {
        try c.errFmt("{s}:{d}:{d}: error {s}: {s}\n", .{ label, e.line, e.column, @tagName(e.code), e.message });
        if (e.code == .UNKNOWN_FILTER or e.code == .INVALID_FILTER_ARGUMENTS) {
            var name: ?[]const u8 = null;
            if (e.code == .UNKNOWN_FILTER) {
                if (std.mem.indexOf(u8, e.message, "Did you mean \"")) |p| {
                    const rest = e.message[p + 14 ..];
                    if (std.mem.indexOfScalar(u8, rest, '"')) |q| name = rest[0..q];
                }
            } else if (std.mem.startsWith(u8, e.message, "Filter \"")) {
                const rest = e.message[8..];
                if (std.mem.indexOfScalar(u8, rest, '"')) |q| name = rest[0..q];
            }
            if (name != null and isStandardFilter(name.?)) {
                try c.errFmt("  Help: zmd template help filter {s}\n", .{name.?});
            } else try c.err("  Help: zmd template help filters\n");
        } else if (e.code == .PARSE_ERROR) {
            const topic: []const u8 = if (std.mem.indexOf(u8, e.message, "tag") != null or std.mem.indexOf(u8, e.message, "{%") != null) "tags" else "syntax";
            try c.errFmt("  Help: zmd template help {s}\n", .{topic});
        }
    }
}

// ---------------------------------------------------------------------------
// Help
// ---------------------------------------------------------------------------

fn helpText(key: []const u8) ?[]const u8 {
    for (help_data.entries) |e| if (std.mem.eql(u8, e.key, key)) return e.text;
    return null;
}

fn topicHelp(c: *Io, args: []const []const u8) ![]const u8 {
    if (args.len == 0) return helpText("").?;
    const topic = args[0];
    if (std.mem.eql(u8, topic, "syntax") and args.len == 1) return helpText("syntax").?;
    if (std.mem.eql(u8, topic, "filters") and args.len == 1) return helpText("filters").?;
    if (std.mem.eql(u8, topic, "tags") and args.len == 1) return helpText("tags").?;
    if (std.mem.eql(u8, topic, "filter") and args.len == 2) {
        const key = try std.fmt.allocPrint(c.arena, "filter {s}", .{args[1]});
        if (helpText(key)) |t| return t;
        if (std.mem.eql(u8, args[1], "html_to_json") or std.mem.eql(u8, args[1], "remove_html"))
            return c.fail("Filter \"{s}\" needs a DOM and is not available in the CLI. Run zmd template help filters for available filters.", .{args[1]});
        return c.fail("Unknown filter \"{s}\". Run zmd template help filters for available filters.", .{args[1]});
    }
    if (std.mem.eql(u8, topic, "tag") and args.len == 2) {
        const key = try std.fmt.allocPrint(c.arena, "tag {s}", .{args[1]});
        if (helpText(key)) |t| return t;
        return c.fail("Unknown tag \"{s}\". Run zmd template help tags for available tags.", .{args[1]});
    }
    return c.fail("Expected zmd template help syntax, filters, tags, filter <name>, or tag <name>.", .{});
}

// ---------------------------------------------------------------------------
// Entry
// ---------------------------------------------------------------------------

/// Runs `zmd template ARGS...`. `argv[0]` is the subcommand name ("template").
/// Returns the process exit code.
pub fn main(io: std.Io, arena: Allocator, argv: []const []const u8) u8 {
    var c: Io = .{ .io = io, .arena = arena };
    run(&c, argv) catch |e| switch (e) {
        error.CliFailure => {
            c.err(std.fmt.allocPrint(arena, "zmd template: {s}\n", .{c.fail_message}) catch "zmd template: error\n") catch {};
            c.exit_code = 1;
        },
        else => {
            c.err(std.fmt.allocPrint(arena, "zmd template: {s}\n", .{@errorName(e)}) catch "zmd template: error\n") catch {};
            c.exit_code = 1;
        },
    };
    c.flushStdout();
    return c.exit_code;
}

fn run(c: *Io, argv: []const []const u8) !void {
    const arena = c.arena;
    const args = argv[1..];
    const p = try parseArgs(c, args);

    const first: ?[]const u8 = if (p.positionals.items.len > 0) p.positionals.items[0] else null;
    const is = struct {
        fn eq(a: ?[]const u8, b: []const u8) bool {
            return a != null and std.mem.eql(u8, a.?, b);
        }
    };

    if (p.has("help") or argv.len == 1) {
        return c.out(helpText(if (is.eq(first, "validate")) "validate" else "").?);
    }
    if (p.has("version")) return c.out("zmd " ++ version ++ "\n");
    if (is.eq(first, "help")) {
        if (p.count() > 0) return c.fail("The help command does not accept rendering options. Run zmd template help for usage.", .{});
        return c.out(try topicHelp(c, p.positionals.items[1..]));
    }
    const validate = is.eq(first, "validate");
    const batch = is.eq(first, "batch");
    if (!is.eq(first, "render") and !batch and !validate) {
        return c.fail("Expected \"render\", \"batch\", \"validate\", or \"help\". Run zmd template --help for usage.", .{});
    }
    if (p.positionals.items.len > 2) return c.fail("Expected only one template file.", .{});

    // Options other than --set may only be given once.
    for (p.seen.items, 0..) |o, i| {
        if (std.mem.eql(u8, o.name, "set")) continue;
        for (p.seen.items[0..i]) |prev| if (std.mem.eql(u8, prev.name, o.name)) {
            return c.fail("Option --{s} may only be supplied once.", .{o.name});
        };
    }
    if (validate) {
        for (p.seen.items) |o| if (!std.mem.eql(u8, o.name, "template")) {
            return c.fail("Option --{s} is not supported by validate. Run zmd template validate --help for usage.", .{o.name});
        };
    }
    const format = p.get("format");
    if (batch) {
        if (p.has("output")) return c.fail("Use --output-dir with batch, not --output.", .{});
        if (!p.has("output-dir") or p.get("output-dir").?.len == 0) return c.fail("Batch requires --output-dir.", .{});
        if (!p.has("data") and !p.has("data-json")) return c.fail("Batch requires --data or --data-json.", .{});
        if (format) |f| if (!std.mem.eql(u8, f, "csv") and !std.mem.eql(u8, f, "json")) return c.fail("--format must be csv or json.", .{});
        if (is.eq(format, "csv") and p.has("data-json")) return c.fail("--data-json requires JSON; use --data with --format csv.", .{});
    } else if (p.has("output-dir") or p.has("filename") or p.has("overwrite") or p.has("format") or p.has("dry-run")) {
        return c.fail("--output-dir, --filename, --overwrite, --format, and --dry-run are only available with batch.", .{});
    }
    const source: ?[]const u8 = if (p.positionals.items.len > 1) p.positionals.items[1] else null;
    if (source != null and p.has("template")) return c.fail("Choose a template file or --template, not both.", .{});
    if (p.has("data") and p.has("data-json")) return c.fail("Choose --data or --data-json, not both.", .{});
    const template_from_stdin = !p.has("template") and (source == null or std.mem.eql(u8, source.?, "-"));
    if (template_from_stdin and is.eq(p.get("data"), "-")) {
        return c.fail("Template and data cannot both read stdin. Supply a template file or --template with --data -.", .{});
    }

    // --set key=value overrides
    const overrides = try Object.create(arena);
    for (p.seen.items) |o| {
        if (!std.mem.eql(u8, o.name, "set")) continue;
        const sep = std.mem.indexOfScalar(u8, o.value, '=') orelse return c.fail("--set requires key=value with a nonempty key.", .{});
        if (sep < 1) return c.fail("--set requires key=value with a nonempty key.", .{});
        try overrides.set(arena, o.value[0..sep], .{ .string = o.value[sep + 1 ..] });
    }

    const template: []const u8 = if (p.get("template")) |t| t else if (template_from_stdin) try c.readStdin() else try c.readFile(source.?);

    const registry = try arena.create(tmpl.filter.Registry);
    registry.* = .empty;
    try tmpl.filters.populate(arena, registry);
    const engine: tmpl.engine.Engine = .{ .registry = registry };
    const label: []const u8 = if (template_from_stdin) "<stdin>" else source orelse "<template>";

    if (validate) {
        const errs = try engine.validateTemplate(arena, template);
        try reportDiagnostics(c, errs, &.{}, label);
        if (errs.len > 0) {
            c.exit_code = 1;
        } else try c.errFmt("{s}: Template is valid (static checks only; runtime values are not checked).\n", .{label});
        return;
    }
    if (batch) return renderBatch(c, p, engine, overrides, template, label);

    var variables: *Object = try Object.create(arena);
    if (p.get("data")) |d| {
        const data = if (std.mem.eql(u8, d, "-")) try c.readStdin() else try c.readFile(d);
        variables = try parseData(c, data, if (std.mem.eql(u8, d, "-")) "stdin" else d);
    } else if (p.get("data-json")) |dj| {
        variables = try parseData(c, dj, "--data-json");
    }
    variables = try mergeOverrides(c, variables, overrides);

    const result = try engine.render(arena, template, .{ .variables = .{ .object = variables } }, .{});
    try reportDiagnostics(c, result.errors, result.warnings, label);
    if (result.errors.len > 0) {
        c.exit_code = 1;
        return;
    }
    if (p.get("output")) |o| if (!std.mem.eql(u8, o, "-")) {
        writeOutput(c, o, result.output) catch {
            const detail = if (c.fail_message.len > 0) c.fail_message else "write failed";
            return c.fail("Cannot write output {s}: {s}", .{ try jsonQuote(arena, o), detail });
        };
        return;
    };
    try c.out(result.output);
}

fn jsonQuote(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try tmpl.json.writeString(arena, &out, s);
    return out.items;
}

fn dirname(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

fn writeOutput(c: *Io, path: []const u8, content: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    dir.createDirPath(c.io, dirname(path)) catch |e| return c.fsFail(e, "mkdir", dirname(path));
    const file = dir.createFile(c.io, path, .{}) catch |e| return c.fsFail(e, "open", path);
    defer file.close(c.io);
    var buf: [65536]u8 = undefined;
    var w = file.writer(c.io, &buf);
    w.interface.writeAll(content) catch |e| return c.fsFail(e, "write", path);
    w.interface.flush() catch |e| return c.fsFail(e, "write", path);
}

// ---------------------------------------------------------------------------
// Batch
// ---------------------------------------------------------------------------

const Record = struct { variables: *Object, filename: []const u8, label: []const u8 };

/// Node's `path.join` for POSIX paths (normalises `.`, `..` and repeated slashes).
fn nodeJoin(arena: Allocator, a: []const u8, b: []const u8) ![]const u8 {
    const joined = try std.fmt.allocPrint(arena, "{s}/{s}", .{ a, b });
    const absolute = joined.len > 0 and joined[0] == '/';
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, joined, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
                continue;
            }
            if (absolute) continue;
        }
        try parts.append(arena, seg);
    }
    var out: std.ArrayList(u8) = .empty;
    if (absolute) try out.append(arena, '/');
    for (parts.items, 0..) |s, i| {
        if (i > 0) try out.append(arena, '/');
        try out.appendSlice(arena, s);
    }
    if (out.items.len == 0) return ".";
    return out.items;
}

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

fn readRecords(c: *Io, p: Parsed, format: ?[]const u8) ![]Record {
    const arena = c.arena;
    const data_json = p.get("data-json");
    const source: []const u8 = p.get("data") orelse "--data-json";
    var text: []const u8 = undefined;
    if (data_json) |dj| {
        text = dj;
    } else if (std.mem.eql(u8, source, "-")) {
        text = try c.readStdin();
    } else {
        const st = std.Io.Dir.cwd().statFile(c.io, source, .{}) catch |e| return c.fsFail(e, "stat", source);
        if (st.kind == .directory) {
            if (is_eq(format, "csv")) return c.fail("--format csv requires a file or stdin; folder input contains JSON objects.", .{});
            var names: std.ArrayList([]const u8) = .empty;
            var dir = std.Io.Dir.cwd().openDir(c.io, source, .{ .iterate = true }) catch |e| return c.fsFail(e, "scandir", source);
            defer dir.close(c.io);
            var it = dir.iterate();
            while (it.next(c.io) catch |e| return c.fsFail(e, "scandir", source)) |entry| {
                if (entry.kind != .file) continue;
                if (!endsWithIgnoreCase(entry.name, ".json")) continue;
                try names.append(arena, try arena.dupe(u8, entry.name));
            }
            std.mem.sort([]const u8, names.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            const recs = try arena.alloc(Record, names.items.len);
            for (names.items, 0..) |name, i| {
                const path = try nodeJoin(arena, source, name);
                recs[i] = .{
                    .variables = try parseData(c, try c.readFile(path), path),
                    .filename = try std.fmt.allocPrint(arena, "{s}.md", .{name[0 .. name.len - 5]}),
                    .label = path,
                };
            }
            return recs;
        }
        text = try c.readFile(source);
    }

    const label: []const u8 = if (std.mem.eql(u8, source, "-")) "<stdin>" else source;
    var variables: []*Object = undefined;
    if (is_eq(format, "csv") or (format == null and data_json == null and endsWithIgnoreCase(source, ".csv"))) {
        variables = try parseCsv(c, text, label);
    } else {
        const data = try parseJsonText(c, text, label);
        if (data != .array) return c.fail("Batch data in {s} must be a JSON array of objects.", .{label});
        variables = try arena.alloc(*Object, data.array.len);
        for (data.array, 0..) |rec, i| {
            variables[i] = try requireObject(c, rec, try std.fmt.allocPrint(arena, "{s} record {d}", .{ label, i + 1 }));
        }
    }
    const recs = try arena.alloc(Record, variables.len);
    for (variables, 0..) |v, i| recs[i] = .{
        .variables = v,
        .filename = try std.fmt.allocPrint(arena, "{d}.md", .{i + 1}),
        .label = try std.fmt.allocPrint(arena, "{s} record {d}", .{ label, i + 1 }),
    };
    return recs;
}

fn is_eq(a: ?[]const u8, b: []const u8) bool {
    return a != null and std.mem.eql(u8, a.?, b);
}

fn isReservedName(filename: []const u8) bool {
    const reserved = [_][]const u8{ "con", "prn", "aux", "nul" };
    for (reserved) |r| if (startsWithNameIgnoreCase(filename, r)) return true;
    for ([_][]const u8{ "com", "lpt" }) |r| {
        if (filename.len >= 4 and std.ascii.eqlIgnoreCase(filename[0..3], r) and std.ascii.isDigit(filename[3]) and (filename.len == 4 or filename[4] == '.')) return true;
    }
    return false;
}

fn startsWithNameIgnoreCase(s: []const u8, name: []const u8) bool {
    if (s.len < name.len or !std.ascii.eqlIgnoreCase(s[0..name.len], name)) return false;
    return s.len == name.len or s[name.len] == '.';
}

fn validateFilename(c: *Io, filename: []const u8, label: []const u8, intentional_dotfile: bool, from_template: bool) !void {
    const source_advice = "Rename the source file or provide a --filename template.";
    const q = try jsonQuote(c.arena, filename);
    if (filename.len > 0) {
        const d = tmpl.js.decodeAt(filename, 0);
        if (tmpl.js.isJsSpace(d.cp)) {
            const advice = if (from_template) "Apply the trim or safe_name filter to data values." else source_advice;
            return c.fail("{s}: Invalid output filename {s}: leading whitespace is not allowed. {s}", .{ label, q, advice });
        }
    }
    const name = if (intentional_dotfile and std.mem.startsWith(u8, filename, ".")) filename[1..] else filename;
    const ext = std.mem.lastIndexOfScalar(u8, name, '.');
    const basename = if (ext) |e| name[0..e] else name;
    var only_filler = true;
    var i: usize = 0;
    while (i < basename.len) {
        const d = tmpl.js.decodeAt(basename, i);
        if (!(tmpl.js.isJsSpace(d.cp) or d.cp == '.' or d.cp == '_' or d.cp == '-')) {
            only_filler = false;
            break;
        }
        i += d.len;
    }
    if (only_filler) {
        const advice = if (from_template)
            "filename template produced no name. Use a basename containing more than spaces, dots, hyphens, or underscores; provide a fallback value for missing data."
        else
            "basename contains only spaces, dots, hyphens, or underscores. " ++ source_advice;
        return c.fail("{s}: Invalid output filename {s}: {s}", .{ label, q, advice });
    }
    var bad = filename.len == 0 or std.mem.eql(u8, filename, ".") or std.mem.eql(u8, filename, "..");
    for (filename) |ch| {
        switch (ch) {
            '<', '>', ':', '"', '/', '\\', '|', '?', '*', 0...0x1f, 0x7f => bad = true,
            else => {},
        }
    }
    if (filename.len > 0 and (filename[filename.len - 1] == '.' or filename[filename.len - 1] == ' ')) bad = true;
    if (isReservedName(filename) or filename.len > 255) bad = true;
    if (bad) {
        const advice = if (from_template) "Use a single filename without directories; apply the safe_name filter to data values." else source_advice;
        return c.fail("{s}: Invalid output filename {s}. {s}", .{ label, q, advice });
    }
}

fn validateOutputDirectory(c: *Io, output_dir: []const u8) !void {
    var path: []const u8 = output_dir;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(c.io, &abs_buf) catch 0;
    const resolved = if (std.fs.path.isAbsolute(output_dir)) output_dir else try nodeJoin(c.arena, abs_buf[0..cwd_len], output_dir);
    path = resolved;
    var climbed = false;
    while (true) {
        if (std.Io.Dir.cwd().statFile(c.io, path, .{})) |st| {
            if (st.kind != .directory) {
                // A file found while climbing means the full path hit ENOTDIR.
                if (climbed) return c.fail("Output directory {s} contains a path component that is not a directory.", .{try jsonQuote(c.arena, output_dir)});
                return c.fail("Output directory {s} is not a directory.", .{try jsonQuote(c.arena, output_dir)});
            }
            return;
        } else |e| switch (e) {
            error.FileNotFound => {
                const parent = std.fs.path.dirname(path) orelse return c.fsFail(e, "stat", path);
                if (std.mem.eql(u8, parent, path)) return c.fsFail(e, "stat", path);
                path = parent;
                climbed = true;
            },
            error.NotDir => return c.fail("Output directory {s} contains a path component that is not a directory.", .{try jsonQuote(c.arena, output_dir)}),
            else => return c.fsFail(e, "stat", path),
        }
    }
}

fn renderBatch(c: *Io, p: Parsed, engine: tmpl.engine.Engine, overrides: *const Object, template: []const u8, label: []const u8) !void {
    const arena = c.arena;
    const records = try readRecords(c, p, p.get("format"));
    if (records.len == 0) return c.fail("No records found in batch input.", .{});
    const output_dir = p.get("output-dir").?;
    try validateOutputDirectory(c, output_dir);

    const filename_template = p.get("filename");
    var intentional_dotfile = filename_template == null;
    if (filename_template) |ft| {
        const parsed = try engine.parse(arena, ft);
        for (parsed.ast) |n| {
            if (n.data == .set) continue;
            if (n.data == .text and std.mem.startsWith(u8, n.data.text, ".")) intentional_dotfile = true;
            break;
        }
    }

    const Output = struct { path: []const u8, content: []const u8 };
    var outputs: std.ArrayList(Output) = .empty;
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    const overwrite = p.has("overwrite");

    for (records) |rec| {
        const variables = try mergeOverrides(c, rec.variables, overrides);
        var filename = rec.filename;
        if (filename_template) |ft| {
            const r = try engine.render(arena, ft, .{ .variables = .{ .object = variables } }, .{});
            try reportDiagnostics(c, r.errors, r.warnings, try std.fmt.allocPrint(arena, "{s} filename", .{rec.label}));
            if (r.errors.len > 0) return c.fail("Batch stopped before writing files.", .{});
            filename = r.output;
        }
        try validateFilename(c, filename, rec.label, intentional_dotfile, filename_template != null);
        const key = try std.ascii.allocLowerString(arena, filename);
        if (names.get(key)) |prev| {
            return c.fail("Duplicate output filename {s} from {s} and {s}.", .{ try jsonQuote(arena, filename), rec.label, prev });
        }
        try names.put(arena, key, rec.label);
        const path = try nodeJoin(arena, output_dir, filename);
        if (std.Io.Dir.cwd().statFile(c.io, path, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .file) return c.fail("Output {s} is not a regular file.", .{path});
            if (!overwrite) return c.fail("Output {s} already exists. Use --overwrite to replace existing files.", .{path});
        } else |e| switch (e) {
            error.FileNotFound => {},
            else => return c.fsFail(e, "lstat", path),
        }
        const r = try engine.render(arena, template, .{ .variables = .{ .object = variables } }, .{});
        try reportDiagnostics(c, r.errors, r.warnings, try std.fmt.allocPrint(arena, "{s} ({s})", .{ label, rec.label }));
        if (r.errors.len > 0) return c.fail("Batch stopped before writing files.", .{});
        try outputs.append(arena, .{ .path = path, .content = r.output });
    }

    if (p.has("dry-run")) {
        for (outputs.items, 0..) |o, i| {
            if (i > 0) try c.out("\n");
            try c.out(o.path);
        }
        try c.out("\n");
        try c.errFmt("Would write {d} {s} to {s}.\n", .{ outputs.items.len, if (outputs.items.len == 1) "file" else "files", output_dir });
        return;
    }

    var written: usize = 0;
    std.Io.Dir.cwd().createDirPath(c.io, output_dir) catch |e| {
        return c.fail("Batch stopped after writing 0 of {d} files: {s}", .{ outputs.items.len, @errorName(e) });
    };
    for (outputs.items) |o| {
        const file = std.Io.Dir.cwd().createFile(c.io, o.path, .{ .exclusive = !overwrite }) catch |e| {
            return c.fail("Batch stopped after writing {d} of {d} files: {s}", .{ written, outputs.items.len, @errorName(e) });
        };
        defer file.close(c.io);
        var buf: [65536]u8 = undefined;
        var w = file.writer(c.io, &buf);
        w.interface.writeAll(o.content) catch |e| return c.fail("Batch stopped after writing {d} of {d} files: {s}", .{ written, outputs.items.len, @errorName(e) });
        w.interface.flush() catch |e| return c.fail("Batch stopped after writing {d} of {d} files: {s}", .{ written, outputs.items.len, @errorName(e) });
        written += 1;
    }
    try c.errFmt("Wrote {d} {s} to {s}.\n", .{ written, if (written == 1) "file" else "files", output_dir });
}

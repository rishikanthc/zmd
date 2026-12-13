//! Ported reference unit tests (tests/filters/*.test.ts) for the collections group.
//!
//! Tests that only the TS harness can express (custom `inspect` filters, `Date`
//! values, inherited-prototype objects, `applyFiltersWithRegistry`) and tests that
//! need filters from other groups (upper, wikilink, indent, round, number_format,
//! split) are not ported; the render-parity corpus covers the engine paths.

const std = @import("std");
const t = std.testing;
const Harness = @import("../filter_testing.zig").Harness;
const filter = @import("../filter.zig");
const filters = @import("../filters.zig");
const engine_mod = @import("../engine.zig");
const errors = @import("../errors.zig");
const value_mod = @import("../value.zig");
const Value = value_mod.Value;
const c = @import("collections.zig");

fn raw(items: []const Value) Value {
    return .{ .array = items };
}

fn n(x: f64) Value {
    return .{ .number = x };
}

fn s(x: []const u8) Value {
    return .{ .string = x };
}

fn engineFor(h: *Harness) !engine_mod.Engine {
    const reg = try h.arena().create(filter.Registry);
    reg.* = .empty;
    try filters.populate(h.arena(), reg);
    return .{ .registry = reg };
}

fn renderResult(h: *Harness, template: []const u8, vars_json: []const u8) !engine_mod.Result {
    const eng = try engineFor(h);
    const vars = try h.parseJson(vars_json);
    return eng.render(h.arena(), template, .{ .variables = vars }, .{});
}

/// renderOrThrow
fn render(h: *Harness, template: []const u8, vars_json: []const u8) ![]const u8 {
    const r = try renderResult(h, template, vars_json);
    if (r.errors.len > 0) {
        std.debug.print("render error: {s}\n", .{r.errors[0].message});
        return error.RenderFailed;
    }
    return r.output;
}

fn expectRender(template: []const u8, vars_json: []const u8, expected: []const u8) !void {
    var h = try Harness.create();
    defer h.destroy();
    try t.expectEqualStrings(expected, try render(h, template, vars_json));
}

fn expectInvalid(template: []const u8, contains: []const u8) !void {
    var h = try Harness.create();
    defer h.destroy();
    const eng = try engineFor(h);
    const errs = try eng.validateTemplate(h.arena(), template);
    try t.expect(errs.len > 0);
    try t.expectEqual(errors.ErrorCode.INVALID_FILTER_ARGUMENTS, errs[0].code);
    try t.expect(std.mem.indexOf(u8, errs[0].message, contains) != null);
}

// ------------------------------------------------------------------ first/last

test "first filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectJson(c.first, "[\"a\",\"b\",\"c\"]", null, null, "\"a\"");
    try h.expectJson(c.first, "  [\"a\",\"b\",\"c\"]", null, null, "\"a\"");
    try h.expectJson(c.first, "hello", null, null, "\"hello\"");
    try h.expectJson(c.first, "[\"only\"]", null, null, "\"only\"");
    try h.expectJson(c.first, "[1,2,3]", null, null, "1");
    try h.expectJson(c.first, "[]", null, null, "null");
    try h.expectJson(c.first, "[{\"a\":1},{\"b\":2}]", null, null, "{\"a\":1}");
    try h.expectJson(c.first, "[null,\"x\"]", null, null, "null");
    try h.expectJson(c.first, "[[1,2],[3]]", null, null, "[1,2]");
    try h.expectJson(c.first, "42", null, raw(&.{n(42)}), "42");
    try h.expectJson(c.first, "", null, raw(&.{s("")}), "\"\"");
    const obj = try h.parseJson("{\"a\":1}");
    const v = try h.call(c.first, "{\"a\":1}", null, obj);
    try t.expect(v == .object and v.object == obj.object);
}

test "first filter in templates" {
    try expectRender("{{ items | first }}", "{\"items\":[]}", "");
    try expectRender("{{ items | first | yaml_property:\"v\" }}", "{\"items\":[]}", "v: null");
    try expectRender("{{ items | first | yaml_property:\"v\" }}", "{\"items\":[42]}", "v: 42");
    try expectRender("{{ items | first | yaml_property:\"v\" }}", "{\"items\":[\"42\"]}", "v: \"42\"");
}

test "last filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectJson(c.last, "[\"a\",\"b\",\"c\"]", null, null, "\"c\"");
    try h.expectJson(c.last, "hello", null, null, "\"hello\"");
    try h.expectJson(c.last, "[\"only\"]", null, null, "\"only\"");
    try h.expectJson(c.last, "[1,2,3]", null, null, "3");
    try h.expectJson(c.last, "[]", null, null, "null");
    try h.expectJson(c.last, "[\"x\",null]", null, null, "null");
    try h.expectJson(c.last, "[[1,2],[3]]", null, null, "[3]");
    try h.expectJson(c.last, "42", null, raw(&.{n(42)}), "42");
    try h.expectJson(c.last, "", null, raw(&.{s("")}), "\"\"");
}

// ------------------------------------------------------------------------- nth

test "nth filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectJson(c.nth, "[\"a\",\"b\",\"c\",\"d\",\"e\"]", "3", null, "[\"c\"]");
    try h.expectJson(c.nth, "[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\"]", "2n", null, "[\"b\",\"d\",\"f\"]");
    try h.expectJson(c.nth, "[\"a\",\"b\",\"c\",\"d\",\"e\"]", "n+3", null, "[\"c\",\"d\",\"e\"]");
    try h.expectJson(c.nth, "[1,2,3,4,5,6,7,8,9,10]", "1,2,3:5", null, "[1,2,3,6,7,8]");
    try h.expectJson(c.nth, "[]", "3", null, "[]");
    try h.expectJson(c.nth, "[null,\"x\"]", "1", null, "[null]");
    try h.expectJson(c.nth, "42", "1", raw(&.{n(42)}), "[42]");
    try h.expectJson(c.nth, "", "2", raw(&.{s("")}), "[]");
    const values = "[\"42\",42,true,null,[1],{\"a\":1}]";
    try h.expectJson(c.nth, values, "1,2,3,4,5,6:6", null, values);
    try h.expectJson(c.nth, "hello", "3", null, "\"hello\"");
}

test "nth param validation" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    try t.expect((try c.validateNth(a, null)).valid);
    for ([_][]const u8{ "3", "5n", "n+7", "1,2,3:5" }) |p| try t.expect((try c.validateNth(a, p)).valid);
    const bad = try c.validateNth(a, "abc");
    try t.expect(!bad.valid);
    try t.expect(std.mem.indexOf(u8, bad.err.?, "invalid syntax") != null);
    const bad2 = try c.validateNth(a, "1,2:abc");
    try t.expect(!bad2.valid);
    try t.expect(std.mem.indexOf(u8, bad2.err.?, "basis") != null);
}

test "nth via renderer" {
    try expectRender("{{msg|nth:2}}", "{\"msg\":\"[\\\"a\\\",\\\"b\\\",\\\"c\\\",\\\"d\\\",\\\"e\\\"]\"}", "b");
    try expectRender("{{msg|nth:2n}}", "{\"msg\":\"[\\\"a\\\",\\\"b\\\",\\\"c\\\",\\\"d\\\",\\\"e\\\",\\\"f\\\"]\"}", "[\"b\",\"d\",\"f\"]");
    try expectRender("{{msg|nth:n+3}}", "{\"msg\":\"[\\\"a\\\",\\\"b\\\",\\\"c\\\",\\\"d\\\",\\\"e\\\"]\"}", "[\"c\",\"d\",\"e\"]");
    try expectRender("{{msg|nth:2,3:4}}", "{\"msg\":\"[1,2,3,4,5,6,7,8]\"}", "[2,3,6,7]");
}

test "nth warns on unparsable text" {
    var h = try Harness.create();
    defer h.destroy();
    _ = try h.call(c.nth, "[oops", "1", null);
    try t.expectEqual(@as(usize, 1), h.warnings.items.len);
}

// ----------------------------------------------------------------------- slice

test "slice filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(c.slice, "hello", "1,4", "ell");
    try h.expectString(c.slice, "[\"a\",\"b\",\"c\",\"d\"]", "1,3", "[\"b\",\"c\"]");
    try h.expectString(c.slice, "hello", "2", "llo");
    try h.expectString(c.slice, "hello", "-3", "llo");
    try h.expectString(c.slice, "hello", "0,-2", "hel");
    try h.expectString(c.slice, "hello", null, "hello");
    try h.expectString(c.slice, "", "0,5", "");
    try h.expectString(c.slice, "[1,2,3,4,5]", "1,4", "[2,3,4]");
    try h.expectString(c.slice, "[null,\"x\"]", "0,1", "");
}

test "slice param validation" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    for ([_][]const u8{ "0,5", "0", "-3", "1,-1" }) |p| try t.expect((try c.validateSlice(a, p)).valid);
    const missing = try c.validateSlice(a, null);
    try t.expect(!missing.valid and std.mem.indexOf(u8, missing.err.?, "requires") != null);
    const nan = try c.validateSlice(a, "abc");
    try t.expect(!nan.valid and std.mem.indexOf(u8, nan.err.?, "not a valid number") != null);
    const many = try c.validateSlice(a, "1,2,3");
    try t.expect(!many.valid and std.mem.indexOf(u8, many.err.?, "at most 2") != null);
}

// --------------------------------------------------------------------- reverse

test "reverse filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(c.reverse, "[\"a\",\"b\",\"c\"]", null, "[\"c\",\"b\",\"a\"]");
    try h.expectString(c.reverse, "hello", null, "olleh");
    try h.expectString(c.reverse, "[\"only\"]", null, "[\"only\"]");
    try h.expectString(c.reverse, "[]", null, "[]");
    try h.expectString(c.reverse, "", null, "");
    try h.expectString(c.reverse, "[1,2,3]", null, "[3,2,1]");
    try h.expectString(c.reverse, "{\"a\":1,\"b\":2}", null, "{\"b\":2,\"a\":1}");
    // Deliberate divergence: reversal is per code point (JS swaps surrogate halves).
    try h.expectString(c.reverse, "a\u{1F600}b", null, "b\u{1F600}a");
}

// ------------------------------------------------------------------------ sort

test "sort filter" {
    try expectRender("{{ value | sort }}", "{\"value\":[10,2,1]}", "[1,2,10]");
    try expectRender("{{ value | sort:desc }}", "{\"value\":[\"a\",\"c\",\"b\"]}", "[\"c\",\"b\",\"a\"]");
    try expectRender(
        "{{ value | sort:(details.rank, desc) }}",
        "{\"value\":[{\"name\":\"Ada\",\"details\":{\"rank\":2}},{\"name\":\"Lin\",\"details\":{\"rank\":1}},{\"name\":\"Unknown\"}]}",
        "[{\"name\":\"Ada\",\"details\":{\"rank\":2}},{\"name\":\"Lin\",\"details\":{\"rank\":1}},{\"name\":\"Unknown\"}]",
    );
    try expectRender("{{ value | sort }}", "{\"value\":\"[3,1,2]\"}", "[1,2,3]");
    try expectRender("{{ value | sort }}", "{\"value\":\"3\"}", "3");
    try expectRender("{{ value | sort }}", "{\"value\":\" [3,1,2]\"}", " [3,1,2]");
    try expectInvalid("{{ value | sort:(\"name\", \"sideways\") }}", "invalid direction \"sideways\"");
}

// ---------------------------------------------------------------------- unique

test "unique filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(c.unique, "[1,2,2,3,3]", null, "[1,2,3]");
    try h.expectString(c.unique, "[\"a\",\"b\",\"a\",\"c\",\"b\"]", null, "[\"a\",\"b\",\"c\"]");
    try h.expectString(c.unique, "[{\"a\":1},{\"b\":2},{\"a\":1}]", null, "[{\"a\":1},{\"b\":2}]");
    try h.expectString(c.unique, "[]", null, "[]");
    try h.expectString(c.unique, "[\"only\"]", null, "[\"only\"]");
    try h.expectString(c.unique, "hello", null, "hello");
    try h.expectString(c.unique, "{\"a\":1,\"b\":2,\"c\":1}", null, "{\"b\":2,\"c\":1}");
}

// --------------------------------------------------------------------- compact

test "compact filter" {
    try expectRender("{{ value | compact }}", "{\"value\":[null,\"\",\"  \",0,false,\"value\"]}", "[0,false,\"value\"]");
    try expectRender("{{ value | compact }}", "{\"value\":{\"empty\":\"\",\"missing\":null,\"count\":0,\"enabled\":false}}", "{\"count\":0,\"enabled\":false}");
    try expectRender("{{ value | compact }}", "{\"value\":\"text\"}", "text");
}

// ----------------------------------------------------------------------- merge

test "merge filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(c.merge, "[\"a\",\"b\"]", "\"c\",\"d\"", "[\"a\",\"b\",\"c\",\"d\"]");
    try h.expectString(c.merge, "[\"a\",\"b\"]", "\"c\"", "[\"a\",\"b\",\"c\"]");
    try h.expectString(c.merge, "\"a\"", "\"b\",\"c\"", "[\"\\\"a\\\"\",\"b\",\"c\"]");
    try h.expectString(c.merge, "[]", "\"a\"", "[\"a\"]");
    try h.expectString(c.merge, "[\"a\"]", "(\"b\",\"c\")", "[\"a\",\"b\",\"c\"]");
    try h.expectString(c.merge, "[]", "(\"C:\\\\value\")", "[\"C:\\\\\\\\value\"]");
}

// ------------------------------------------------------------------------ join

test "join filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(c.join, "[\"a\",\"b\",\"c\"]", null, "a,b,c");
    try h.expectString(c.join, "[\"a\",\"b\",\"c\"]", " ", "a b c");
    try h.expectString(c.join, "[\"a\",\"b\"]", "\\n", "a\nb");
    try h.expectString(c.join, "[\"only\"]", null, "only");
    try h.expectString(c.join, "[]", null, "");
    try h.expectString(c.join, "hello", null, "hello");
    try h.expectString(c.join, "[\"a\",\"b\",\"c\"]", "-", "a-b-c");
    try h.expectString(c.join, "[\"a\",\"b\"]", "\"\\\\\"", "a\\\\b");
    try h.expectString(c.join, "[\"a\",\"b\"]", "\"\n\n\"", "a\n\nb");
    try expectRender("{{ items | join:\"\\\\\\\\\" }}", "{\"items\":[\"a\",\"b\"]}", "a\\\\b");
}

// ---------------------------------------------------------------------- length

test "length filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectJson(c.length, "hello", null, null, "5");
    try h.expectJson(c.length, "[\"a\",\"b\",\"c\"]", null, null, "3");
    try h.expectJson(c.length, "  [\"a\",\"b\",\"c\"]", null, null, "3");
    try h.expectJson(c.length, "{\"a\":1,\"b\":2}", null, null, "2");
    try h.expectJson(c.length, "", null, null, "0");
    try h.expectJson(c.length, "[]", null, null, "0");
    try h.expectJson(c.length, "{}", null, null, "0");
    try h.expectJson(c.length, "42", null, raw(&.{n(42)}), "1");
    try h.expectJson(c.length, "42", null, n(42), "2");
    try h.expectJson(c.length, "true", null, .{ .bool = true }, "4");
    try h.expectJson(c.length, "", null, .null, "0");
    // Deliberate divergence: code points, not UTF-16 units.
    try h.expectJson(c.length, "a\u{1F600}", null, null, "2");
}

test "length keeps numeric comparison behaviour" {
    try expectRender(
        "{% set count = items | length %}{% if count > 9 %}YES{% else %}NO{% endif %}",
        "{\"items\":[1,2,3,4,5,6,7,8,9,10]}",
        "YES",
    );
}

// ------------------------------------------------------------------------- map

test "map filter" {
    const expression = "item => ({label: \"Last, First\", url: \"https://example.com\"})";
    const expected = "[{\"label\":\"Last, First\",\"url\":\"https://example.com\"}]";
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(c_map, "[{\"id\":1}]", expression, expected);
    try expectRender("{{ items | map:" ++ expression ++ " }}", "{\"items\":[{\"id\":1}]}", expected);

    const items = "{\"items\":[{\"author\":{\"name\":\"Ada\"},\"active\":false},{\"author\":{\"name\":\"Lin\"},\"active\":true}]}";
    try expectRender("{{ items | map:\"author.name\" }}", items, "[\"Ada\",\"Lin\"]");
    try expectRender("{{ items | map:\"active\" }}", items, "[false,true]");
    try expectRender("{{ items | map:\"value\" }}", "{\"items\":[{\"value\":0},{\"value\":false},{\"value\":null},{}]}", "[0,false,null,null]");
    try expectRender("{{ items | map:path }}", "{\"items\":[{\"author\":{\"name\":\"Ada\"}}],\"path\":\"author.name\"}", "Ada");
    try expectRender("{{ value | map:item => item }}", "{\"value\":\"plain\"}", "[\"plain\"]");
    try expectRender("{{ value | map:\"name\" }}", "{\"value\":\"plain\"}", "plain");
}

const c_map = @import("collections_map.zig").map;

test "map arrow expressions" {
    var h = try Harness.create();
    defer h.destroy();
    const data = "[{\"name\":\"A\",\"n\":{\"x\":1}},{\"name\":\"B\",\"n\":{\"x\":2}}]";
    try h.expectString(c_map, data, "x => x.name", "[\"A\",\"B\"]");
    try h.expectString(c_map, data, "x => x.n.x", "[1,2]");
    try h.expectString(c_map, data, "x => ({a: x.name, b: x.n.x})", "[{\"a\":\"A\",\"b\":1},{\"a\":\"B\",\"b\":2}]");
    try h.expectString(c_map, "[\"a\",\"b\"]", "x => \"<${x}>\"", "[\"<a>\",\"<b>\"]");
    try h.expectString(c_map, "{\"a\":1}", "x => x.a", "{\"a\":1}");
}

// ----------------------------------------------------------------------- where

test "where filter" {
    const items = "{\"items\":[{\"id\":1,\"details\":{\"active\":true}},{\"id\":2,\"details\":{\"active\":false}},{\"id\":3,\"details\":{\"active\":true}}]}";
    try expectRender("{{ items | where:(\"details.active\", true) | map:\"id\" | join:\",\" }}", items, "1,3");

    const kinds = "{\"items\":[{\"kind\":\"number\",\"value\":1},{\"kind\":\"string\",\"value\":\"1\"}]";
    try expectRender("{{ items | where:(\"value\", 1) | map:\"kind\" | join:\",\" }}", kinds ++ "}", "number");
    try expectRender("{{ items | where:(\"value\", \"1\") | map:\"kind\" | join:\",\" }}", kinds ++ "}", "string");
    try expectRender("{{ items | where:(\"value\", target) | map:\"kind\" | join:\",\" }}", kinds ++ ",\"target\":\"1\"}", "string");

    try expectRender(
        "{{ items | where:(\"parent\", null) | map:\"id\" | join:\",\" }}",
        "{\"items\":[{\"id\":1,\"parent\":null},{\"id\":2},{\"id\":3,\"parent\":\"Ada\"}]}",
        "1",
    );
    try expectRender("{{ value | where:(\"active\", true) }}", "{\"value\":\"plain\"}", "plain");
}

test "where decodes literals once in both syntaxes" {
    const Case = struct { literal: []const u8, value: []const u8, other: []const u8 };
    const cases = [_]Case{
        .{ .literal = "'\"Ada\"'", .value = "\"Ada\"", .other = "Ada" },
        .{ .literal = "\"\\\\\\\\server\\\\share\"", .value = "\\\\server\\share", .other = "\\server\\share" },
        .{ .literal = "\"a\\nb\"", .value = "a\nb", .other = "a\\nb" },
        .{ .literal = "\"a\\tb\"", .value = "a\tb", .other = "a\\tb" },
        .{ .literal = "\"a\\rb\"", .value = "a\rb", .other = "a\\rb" },
        .{ .literal = "\"a\\\\nb\"", .value = "a\\nb", .other = "a\nb" },
        .{ .literal = "\"a\\qb\"", .value = "aqb", .other = "a\\qb" },
    };
    for (cases) |cs| {
        var h = try Harness.create();
        defer h.destroy();
        const a = h.arena();
        const mk = struct {
            fn item(arena: std.mem.Allocator, v: []const u8) !Value {
                const o = try value_mod.Object.create(arena);
                try o.set(arena, "value", .{ .string = v });
                return .{ .object = o };
            }
        };
        const vars = try value_mod.Object.create(a);
        try vars.set(a, "items", .{ .array = &.{ try mk.item(a, cs.value), try mk.item(a, cs.other) } });
        const expected = try h.toJson(.{ .array = &.{try mk.item(a, cs.value)} });
        const eng = try engineFor(h);
        const forms = [_][]const u8{
            try std.fmt.allocPrint(a, "{{{{ items | where:(\"value\", {s}) }}}}", .{cs.literal}),
            try std.fmt.allocPrint(a, "{{{{ items | where:\"value\", {s} }}}}", .{cs.literal}),
        };
        for (forms) |tpl| {
            const r = try eng.render(a, tpl, .{ .variables = .{ .object = vars } }, .{});
            try t.expectEqual(@as(usize, 0), r.errors.len);
            try t.expectEqualStrings(expected, r.output);
        }
    }
}

// ------------------------------------------------------------------------- sum

test "sum filter" {
    try expectRender(
        "{{ values | sum }}",
        "{\"values\":[1,\" 2.5 \",\"\",\"no\",null,false,1e999,-3]}",
        "0.5",
    );
    const items = "{\"items\":[{\"details\":{\"amount\":2}},{\"details\":{\"amount\":\"3.5\"}},{\"details\":{\"amount\":\"\"}},{}]}";
    try expectRender("{{ items | sum:\"details.amount\" }}", items, "5.5");
    try expectRender("{{ values | sum }}", "{\"values\":[]}", "0");
    try expectRender("{{ value | sum }}", "{\"value\":\"plain\"}", "plain");
}

// ---------------------------------------------------------------------- object

test "object filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(c.object, "{\"a\":1,\"b\":2}", "array", "[[\"a\",1],[\"b\",2]]");
    try h.expectString(c.object, "{\"a\":1,\"b\":2}", "keys", "[\"a\",\"b\"]");
    try h.expectString(c.object, "{\"a\":1,\"b\":2}", "values", "[1,2]");
    try h.expectString(c.object, "{}", "keys", "[]");
    try h.expectString(c.object, "hello", "keys", "hello");
    try t.expectEqual(@as(usize, 1), h.warnings.items.len);
}

test "object param validation" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    const missing = try c.validateObject(a, null);
    try t.expect(!missing.valid and std.mem.indexOf(u8, missing.err.?, "requires a parameter") != null);
    for ([_][]const u8{ "array", "keys", "values" }) |p| try t.expect((try c.validateObject(a, p)).valid);
    const bad = try c.validateObject(a, "entries");
    try t.expect(!bad.valid and std.mem.indexOf(u8, bad.err.?, "invalid parameter") != null);
}

test "parse_json" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectJson(c.parse_json, "42", null, null, "42");
    try h.expectJson(c.parse_json, "{\"a\":[1]}", null, null, "{\"a\":[1]}");
    try h.expectJson(c.parse_json, "nope", null, null, "\"nope\"");
    try t.expectEqual(@as(usize, 1), h.warnings.items.len);
    try h.expectJson(c.parse_json, "7", null, n(7), "7");
    try expectRender("number: {{ text | parse_json | yaml }}", "{\"text\":\"42\"}", "number: 42");
}

// ------------------------------------------------------------------------ yaml

const yaml_f = @import("collections_yaml.zig").yaml;
const yaml_prop_f = @import("collections_yaml.zig").yaml_property;

test "yaml quotes scalar strings" {
    var h = try Harness.create();
    defer h.destroy();
    const cases = [_][2][]const u8{
        .{ "42", "\"42\"" },
        .{ "-12.5", "\"-12.5\"" },
        .{ "true", "\"true\"" },
        .{ "FALSE", "\"FALSE\"" },
        .{ "null", "\"null\"" },
        .{ "Null", "\"Null\"" },
        .{ " null ", "\" null \"" },
        .{ "Ready", "\"Ready\"" },
        .{ "A: value #1", "\"A: value #1\"" },
        .{ "", "\"\"" },
        .{ " ", "\" \"" },
        .{ "007", "\"007\"" },
        .{ "0x1F", "\"0x1F\"" },
        .{ "1e5", "\"1e5\"" },
        .{ "1.0", "\"1.0\"" },
        .{ "line one\nline two", "\"line one\\nline two\"" },
    };
    for (cases) |cs| try h.expectString(yaml_f, cs[0], null, cs[1]);
}

test "yaml typed scalars and engine" {
    try expectRender(
        "Name: {{name | yaml}}\nCount: {{count | yaml}}\nZip: {{zip | yaml}}",
        "{\"name\":\"A: value #1\",\"count\":\"42\",\"zip\":\"007\"}",
        "Name: \"A: value #1\"\nCount: \"42\"\nZip: \"007\"",
    );
    try expectRender(
        "number: {{ number | yaml }}\nboolean: {{ boolean | yaml }}\nnull: {{ nullValue | yaml }}\nparsed: {{ text | parse_json | yaml }}",
        "{\"number\":42,\"boolean\":false,\"nullValue\":null,\"text\":\"42\"}",
        "number: 42\nboolean: false\nnull: null\nparsed: 42",
    );
}

test "yaml block collections" {
    var h = try Harness.create();
    defer h.destroy();
    const input =
        "{\"year\":1999,\"genre\":[\"Action\",\"Sci-fi\"],\"details\":{\"released\":true,\"rating\":null}," ++
        "\"people\":[{\"name\":\"Lana\",\"roles\":[\"director\",\"writer\"]}],\"matrix\":[[1,2],[3]]," ++
        "\"emptyList\":[],\"emptyObject\":{}}";
    const want = "year: 1999\ngenre:\n  - \"Action\"\n  - \"Sci-fi\"\ndetails:\n  released: true\n  rating: null\n" ++
        "people:\n  - name: \"Lana\"\n    roles:\n      - \"director\"\n      - \"writer\"\n" ++
        "matrix:\n  - - 1\n    - 2\n  - - 3\nemptyList: []\nemptyObject: {}";
    try h.expectString(yaml_f, input, null, want);
    try h.expectString(yaml_f, "[]", null, "[]");
    try h.expectString(yaml_f, "{}", null, "{}");
}

test "yaml scalar types within collections and ambiguous keys" {
    var h = try Harness.create();
    defer h.destroy();
    const input = "{\"values\":[\"true\",true,\"42\",42,\"null\",null,\"\",\"2026-09-06\",\"[[Lana Wachowski]]\"]," ++
        "\"true\":\"yes\",\"007\":\"zip\",\"<<\":\"merge\",\"A: #1\":\"quoted \\\"text\\\"\\nnext line\"}";
    const want = "values:\n  - \"true\"\n  - true\n  - \"42\"\n  - 42\n  - \"null\"\n  - null\n" ++
        "  - \"\"\n  - \"2026-09-06\"\n  - \"[[Lana Wachowski]]\"\n" ++
        "\"true\": \"yes\"\n\"007\": \"zip\"\n\"<<\": \"merge\"\n\"A: #1\": \"quoted \\\"text\\\"\\nnext line\"";
    try h.expectString(yaml_f, input, null, want);
}

test "yaml escapes unicode line breaks" {
    var h = try Harness.create();
    defer h.destroy();
    const value = "[\"one\u{85}two\u{2028}three\u{2029}four\u{7f}\"]";
    try h.expectString(yaml_f, value, null, "- \"one\\u0085two\\u2028three\\u2029four\\u007f\"");
    try h.expectString(yaml_f, value, "flow", "[\"one\\u0085two\\u2028three\\u2029four\\u007f\"]");
}

test "yaml flow" {
    var h = try Harness.create();
    defer h.destroy();
    for ([_][]const u8{ "flow", "\"flow\"", "(\"flow\")" }) |param| {
        try h.expectString(yaml_f, "{\"genre\":[\"Action\",\"Sci-fi\"],\"details\":{\"year\":1999},\"empty\":[]}", param, "{\"genre\":[\"Action\",\"Sci-fi\"],\"details\":{\"year\":1999},\"empty\":[]}");
        try h.expectString(yaml_f, "Ready", param, "\"Ready\"");
    }
    try h.expectString(yaml_f, " \n [\"Action\", \"Sci-fi\"] ", null, "- \"Action\"\n- \"Sci-fi\"");
    try h.expectString(yaml_f, "[not JSON]", null, "\"[not JSON]\"");
}

test "yaml non-finite numbers" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(yaml_f, "{\"count\":1e400}", null, "\"{\\\"count\\\":1e400}\"");
    try h.expectString(yaml_f, "{\"count\":1e400}", "flow", "\"{\\\"count\\\":1e400}\"");
    const r = try renderResult(h, "{{ value | yaml }}", "{\"value\":\"{\\\"count\\\":1e400}\"}");
    try t.expectEqualStrings("\"{\\\"count\\\":1e400}\"", r.output);
    try t.expectEqual(@as(usize, 0), r.errors.len);
    try t.expectEqual(@as(usize, 1), r.warnings.len);
    try t.expectEqual(errors.WarningCode.INVALID_FILTER_INPUT, r.warnings[0].code);
    try t.expectEqualStrings("yaml", r.warnings[0].filter);
}

test "yaml singleton arrays and null" {
    try expectRender("{{ value | yaml }}", "{\"value\":[\"one\"]}", "- \"one\"");
    try expectRender("{{ value | yaml:flow }}", "{\"value\":[\"one\"]}", "[\"one\"]");
    try expectRender("{{ value | yaml }}", "{\"value\":null}", "null");
    try expectRender("{{ value | yaml:flow }}", "{\"value\":null}", "null");
}

test "yaml rejects unsupported options" {
    for ([_][]const u8{ "\"compact\"", "\"flow\",2", "(\"flow\",2)" }) |p| {
        var h = try Harness.create();
        defer h.destroy();
        const eng = try engineFor(h);
        const tpl = try std.fmt.allocPrint(h.arena(), "{{{{ value | yaml:{s} }}}}", .{p});
        const errs = try eng.validateTemplate(h.arena(), tpl);
        try t.expect(errs.len > 0);
        try t.expectEqual(errors.ErrorCode.INVALID_FILTER_ARGUMENTS, errs[0].code);
    }
}

// --------------------------------------------------------------- yaml_property

test "yaml_property places values beside keys" {
    const Case = struct { vars: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .vars = "{\"value\":1999,\"key\":\"year\"}", .expected = "year: 1999" },
        .{ .vars = "{\"value\":false,\"key\":\"enabled\"}", .expected = "enabled: false" },
        .{ .vars = "{\"value\":null,\"key\":\"rating\"}", .expected = "rating: null" },
        .{ .vars = "{\"value\":\"\",\"key\":\"description\"}", .expected = "description: \"\"" },
        .{ .vars = "{\"value\":\"007\",\"key\":\"id\"}", .expected = "id: \"007\"" },
        .{ .vars = "{\"value\":\"first\\nsecond\",\"key\":\"description\"}", .expected = "description: \"first\\nsecond\"" },
        .{ .vars = "{\"value\":\"[not JSON]\",\"key\":\"value\"}", .expected = "value: \"[not JSON]\"" },
        .{ .vars = "{\"value\":[],\"key\":\"tags\"}", .expected = "tags: []" },
        .{ .vars = "{\"value\":{},\"key\":\"details\"}", .expected = "details: {}" },
    };
    for (cases) |cs| try expectRender("{{ value | yaml_property:key }}", cs.vars, cs.expected);
}

test "yaml_property preserves scalar strings" {
    const cases = [_][2][]const u8{
        .{ "null", "page: \"null\"" },
        .{ "Null", "page: \"Null\"" },
        .{ "TRUE", "page: \"TRUE\"" },
        .{ "false", "page: \"false\"" },
        .{ "123", "page: \"123\"" },
        .{ "1.5", "page: \"1.5\"" },
        .{ " null ", "page: \" null \"" },
    };
    for (cases) |cs| {
        var h = try Harness.create();
        defer h.destroy();
        const vars = try std.fmt.allocPrint(h.arena(), "{{\"value\":\"{s}\"}}", .{cs[0]});
        try t.expectEqualStrings(cs[1], try render(h, "{{ value | yaml_property:\"page\" }}", vars));
    }
}

test "yaml_property collections, names and frontmatter" {
    try expectRender(
        "{{ value | yaml_property:\"movie\" }}",
        "{\"value\":{\"year\":1999,\"genres\":[\"Action\",\"Sci-fi\"],\"cast\":[{\"name\":\"Keanu\",\"roles\":[\"Neo\"]}]}}",
        "movie:\n  year: 1999\n  genres:\n    - \"Action\"\n    - \"Sci-fi\"\n  cast:\n    - name: \"Keanu\"\n      roles:\n        - \"Neo\"",
    );
    for ([_][]const u8{ "genre", "\"genre\"", "(\"genre\")" }) |param| {
        var h = try Harness.create();
        defer h.destroy();
        const tpl = try std.fmt.allocPrint(h.arena(), "{{{{ value | yaml_property:{s} }}}}", .{param});
        try t.expectEqualStrings("genre:\n  - \"Action\"\n  - \"Sci-fi\"", try render(h, tpl, "{\"value\":\"[\\\"Action\\\",\\\"Sci-fi\\\"]\"}"));
    }
    const keys = [_][2][]const u8{
        .{ "true", "\"true\"" },
        .{ "007", "\"007\"" },
        .{ "<<", "\"<<\"" },
        .{ "A: #1", "\"A: #1\"" },
        .{ "Last, first", "\"Last, first\"" },
        .{ "line\\nnext", "\"line\\nnext\"" },
        .{ "__proto__", "__proto__" },
    };
    for (keys) |k| {
        var h = try Harness.create();
        defer h.destroy();
        const vars = try std.fmt.allocPrint(h.arena(), "{{\"value\":[\"one\"],\"key\":\"{s}\"}}", .{k[0]});
        const want = try std.fmt.allocPrint(h.arena(), "{s}:\n  - \"one\"", .{k[1]});
        try t.expectEqualStrings(want, try render(h, "{{ value | yaml_property:key }}", vars));
    }
    try expectRender("{{ name | yaml_property:\"Last, first\" }}", "{\"name\":\"Wachowski, Lana\"}", "\"Last, first\": \"Wachowski, Lana\"");
    try expectRender("{{ directors | yaml_property:\"director\" }}", "{\"directors\":[\"Lana\"]}", "director:\n  - \"Lana\"");
}

test "yaml_property non-finite and invalid keys" {
    var h = try Harness.create();
    defer h.destroy();
    const r = try renderResult(h, "{{ value | yaml_property:\"payload\" }}", "{\"value\":\"{\\\"count\\\":1e400}\"}");
    try t.expectEqualStrings("payload: \"{\\\"count\\\":1e400}\"", r.output);
    try t.expectEqual(@as(usize, 0), r.errors.len);
    try t.expectEqual(@as(usize, 1), r.warnings.len);
    try t.expectEqualStrings("yaml_property", r.warnings[0].filter);

    for ([_][]const u8{ "", ":\"\"", ":\" \"", ":(\"key\", \"other\")" }) |suffix| {
        const eng = try engineFor(h);
        const tpl = try std.fmt.allocPrint(h.arena(), "{{{{ value | yaml_property{s} }}}}", .{suffix});
        const errs = try eng.validateTemplate(h.arena(), tpl);
        try t.expect(errs.len > 0);
        try t.expectEqual(errors.ErrorCode.INVALID_FILTER_ARGUMENTS, errs[0].code);
    }
    const dyn = try renderResult(h, "{{ value | yaml_property:key }}", "{\"value\":\"one\",\"key\":\"\"}");
    try t.expect(dyn.errors.len > 0);
    try t.expectEqual(errors.ErrorCode.INVALID_FILTER_ARGUMENTS, dyn.errors[0].code);
}

// ----------------------------------------------------------------------- table

const table_f = @import("collections_table.zig").table;
const table_pretty_f = @import("collections_table.zig").table_pretty;

test "table filter" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(table_f, "[{\"name\":\"Alice\",\"age\":30},{\"name\":\"Bob\",\"age\":25}]", null, "| name | age |\n| - | - |\n| Alice | 30 |\n| Bob | 25 |");
    try h.expectString(table_f, "[{\"a\":1}]", null, "| a |\n| - |\n| 1 |");
    try h.expectString(table_f, "[\"a\",\"b\",\"c\"]", null, "| Value |\n| - |\n| a |\n| b |\n| c |");
    try h.expectString(table_f, "[\"a\",\"b\",\"c\",\"d\"]", "(\"Col1\", \"Col2\")", "| Col1 | Col2 |\n| - | - |\n| a | b |\n| c | d |");
    try h.expectString(table_pretty_f, "[{\"name\":\"Alice\",\"age\":30},{\"name\":\"Bob\",\"age\":25}]", null, "| name  | age |\n| ----- | --- |\n| Alice | 30  |\n| Bob   | 25  |");
    try h.expectString(table_pretty_f, "[\"Ada\",\"Engineer\",\"Lin\",\"Designer\"]", "(\"Name\", \"Role\")", "| Name | Role     |\n| ---- | -------- |\n| Ada  | Engineer |\n| Lin  | Designer |");
    try h.expectString(table_f, "[\"value\"]", "pretty", "| pretty |\n| - |\n| value |");
    try h.expectString(table_f, "[[\"Alice\",30],[\"Bob\",25]]", "(\"Name\", \"Age\")", "| Name | Age |\n| - | - |\n| Alice | 30 |\n| Bob | 25 |");
    try h.expectString(table_f, "[[\"Alice\",30,\"Admin\"]]", "(\"Name\", \"Age\")", "| Name | Age |  |\n| - | - | - |\n| Alice | 30 | Admin |");
    try h.expectString(table_f, "[{\"count\":0,\"enabled\":false}]", null, "| count | enabled |\n| - | - |\n| 0 | false |");
    try h.expectString(table_f, "[[\"Ada\",\"Writer\"]]", "(\"Name, full\", \"Role\")", "| Name, full | Role |\n| - | - |\n| Ada | Writer |");
    try h.expectString(table_f, "[\"value\"]", "(\"C:\\\\header\")", "| C:\\\\header |\n| - |\n| value |");
    try h.expectString(table_f, "[]", null, "| Value |\n| - |");
    try h.expectString(table_f, "plain text", null, "plain text");
    try h.expectString(table_f, "{\"a\":1,\"b\":2}", null, "| a | 1 |\n| - | - |\n| b | 2 |");
    try h.expectString(table_f, "[\"a|b\"]", null, "| Value |\n| - |\n| a\\|b |");
}

test "table warns on bad JSON" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(table_f, "[oops", null, "[oops");
    try t.expectEqual(@as(usize, 1), h.warnings.items.len);
}

test "table_pretty large tables" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '[');
    for (0..200_000) |i| {
        if (i > 0) try buf.append(a, ',');
        try buf.appendSlice(a, "[\"x\"]");
    }
    try buf.append(a, ']');
    const v = try h.call(table_pretty_f, buf.items, null, null);
    try t.expect(std.mem.startsWith(u8, v.string, "|     |\n| --- |\n"));
    try t.expect(std.mem.endsWith(u8, v.string, "| x   |"));
}

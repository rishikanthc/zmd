//! Ports of the reference unit tests for the markup filters
//! (tests/filters/{markdown,blockquote,callout,footnote,indent,wikilink,image,
//! link,list,fragment_link}.test.ts).

const std = @import("std");
const t = std.testing;
const filter = @import("../filter.zig");
const filters = @import("../filters.zig");
const engine = @import("../engine.zig");
const errors = @import("../errors.zig");
const Harness = @import("../filter_testing.zig").Harness;
const m = @import("markup.zig");

fn lookup(name: []const u8) filter.FilterFn {
    for (m.entries) |e| if (std.mem.eql(u8, e.name, name)) return e.filter.func;
    unreachable;
}

fn validatorFor(name: []const u8) filter.ParamValidator {
    for (m.entries) |e| if (std.mem.eql(u8, e.name, name)) return e.filter.validate.?;
    unreachable;
}

fn renderErrors(h: *Harness, template: []const u8, vars_json: []const u8) !engine.Result {
    const a = h.arena();
    const reg = try a.create(filter.Registry);
    reg.* = .empty;
    try filters.populate(a, reg);
    const eng = engine.Engine{ .registry = reg };
    return eng.render(a, template, .{ .variables = try h.parseJson(vars_json) }, .{});
}

/// Render a template with JSON variables, asserting there were no errors.
fn render(h: *Harness, template: []const u8, vars_json: []const u8) ![]const u8 {
    const r = try renderErrors(h, template, vars_json);
    try t.expectEqual(@as(usize, 0), r.errors.len);
    return r.output;
}

fn expectRender(template: []const u8, vars_json: []const u8, expected: []const u8) !void {
    var h = try Harness.create();
    defer h.destroy();
    try t.expectEqualStrings(expected, try render(h, template, vars_json));
}

/// First validation error's message, or null when the template is valid.
fn validationMessage(h: *Harness, template: []const u8) !?[]const u8 {
    const a = h.arena();
    const reg = try a.create(filter.Registry);
    reg.* = .empty;
    try filters.populate(a, reg);
    const eng = engine.Engine{ .registry = reg };
    const errs = try eng.validateTemplate(a, template);
    if (errs.len == 0) return null;
    try t.expectEqual(errors.ErrorCode.INVALID_FILTER_ARGUMENTS, errs[0].code);
    return errs[0].message;
}

fn expectInvalid(template: []const u8, needle: []const u8) !void {
    var h = try Harness.create();
    defer h.destroy();
    const msg = (try validationMessage(h, template)) orelse return error.TestExpectedInvalid;
    try t.expect(std.mem.indexOf(u8, msg, needle) != null);
}

fn call(h: *Harness, name: []const u8, input: []const u8, param: ?[]const u8) ![]const u8 {
    const v = try h.call(lookup(name), input, param, null);
    try t.expect(v == .string);
    return v.string;
}

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("expected {s} to contain {s}\n", .{ hay, needle });
        return error.TestExpectedContains;
    }
}

// ---- markdown.test.ts ----

test "headings: all six levels format each nonempty line" {
    inline for (.{ "h1", "h2", "h3", "h4", "h5", "h6" }, 1..) |name, level| {
        const hashes = "######"[0..level];
        const tpl = "{{ value | " ++ name ++ " }}";
        try expectRender(tpl, "{\"value\":\"One\\n\\nTwo\"}", hashes ++ " One\n\n" ++ hashes ++ " Two");
    }
}

test "escape_md" {
    try expectRender("{{ value | escape_md }}", "{\"value\":\"# Draft *title* [link](url) | `code`\"}", "\\# Draft \\*title\\* \\[link\\]\\(url\\) \\| \\`code\\`");
    try expectRender("{{ value | escape_md }}", "{\"value\":\"_under_ ~~strike~~ ==highlight==\\n1. item\\n- item\\n> quote\"}", "\\_under\\_ \\~\\~strike\\~\\~ \\=\\=highlight\\=\\=\n1\\. item\n\\- item\n\\> quote");
    try expectRender("{{ value | escape_md }}", "{\"value\":\"\\\\*literal*\"}", "\\\\\\*literal\\*");
    try expectRender("{{ value | escape_md }}", "{\"value\":{\"# key\":\"*value*\",\"nested\":[\"[item]\",2]}}", "{\"# key\":\"\\\\*value\\\\*\",\"nested\":[\"\\\\[item\\\\]\",2]}");
}

test "hard_break" {
    try expectRender("{{ value | hard_break }}", "{\"value\":\"One\\nTwo\\n\\nThree\"}", "One  \nTwo\n\nThree");
    try expectRender("{{ value | hard_break }}", "{\"value\":\"One  \\nTwo\"}", "One  \nTwo");
    try expectRender("{{ value | hard_break }}", "{\"value\":[\"One\\nTwo\",2]}", "[\"One  \\nTwo\",2]");
}

test "inline emphasis preserves outer whitespace" {
    try expectRender("{{ value | bold }}", "{\"value\":\"  hello  \"}", "  **hello**  ");
    try expectRender("{{ value | italic }}", "{\"value\":\"hello\"}", "*hello*");
    try expectRender("{{ value | strike }}", "{\"value\":\"hello\"}", "~~hello~~");
    try expectRender("{{ value | highlight }}", "{\"value\":\"hello\"}", "==hello==");
}

test "alternate bold and italic markers" {
    try expectRender("{{ value | bold:_ }}", "{\"value\":\"hello\"}", "__hello__");
    try expectRender("{{ value | bold:\"*\" }}", "{\"value\":\"hello\"}", "**hello**");
    try expectRender("{{ value | italic:_ }}", "{\"value\":\"hello\"}", "_hello_");
    try expectRender("{{ value | italic:\"*\" }}", "{\"value\":\"hello\"}", "*hello*");
}

test "unsupported emphasis markers fail validation" {
    try expectInvalid("{{ value | bold:\"__\" }}", "invalid marker \"__\"");
    try expectInvalid("{{ value | italic:\"__\" }}", "invalid marker \"__\"");
}

test "highlight colors" {
    const colors = [_][2][]const u8{
        .{ "red", "🔴" },
        .{ "orange", "🟠" },
        .{ "yellow", "🟡" },
        .{ "green", "🟢" },
        .{ "blue", "🔵" },
        .{ "purple", "🟣" },
    };
    var h = try Harness.create();
    defer h.destroy();
    for (colors) |c| {
        const tpl = try std.fmt.allocPrint(h.arena(), "{{{{ value | highlight:{s} }}}}", .{c[0]});
        const want = try std.fmt.allocPrint(h.arena(), "=={s}hello==", .{c[1]});
        try t.expectEqualStrings(want, try render(h, tpl, "{\"value\":\"hello\"}"));
    }
    try expectRender("{{ values | highlight:blue }}", "{\"values\":[\"one\",{\"label\":\"two\"}]}", "[\"==🔵one==\",{\"label\":\"==🔵two==\"}]");
}

test "unknown highlight colors fail validation" {
    try expectInvalid("{{ value | highlight:\"pink\" }}", "invalid color \"pink\"");
    try expectInvalid("{{ value | highlight:\"🔴\" }}", "invalid color \"🔴\"");
}

test "hr placement" {
    try expectRender("{{ value | hr }}", "{\"value\":\"hello\"}", "hello\n\n---");
    try expectRender("{{ value | hr:before }}", "{\"value\":\"hello\"}", "---\n\nhello");
    try expectRender("{{ value | hr:both }}", "{\"value\":\"hello\"}", "---\n\nhello\n\n---");
    try expectRender("{{ value | hr }}", "{\"value\":\"\"}", "---");
}

test "code and code_block" {
    try expectRender("{{ value | code }}", "{\"value\":\"const x = 1\"}", "`const x = 1`");
    try expectRender("{{ value | code }}", "{\"value\":\"const x = 1;\\nreturn x;\"}", "```\nconst x = 1;\nreturn x;\n```");
    try expectRender("{{ value | code:typescript }}", "{\"value\":\"const x = 1\"}", "```typescript\nconst x = 1\n```");
    try expectRender("{{ value | code_block:\"c++\" }}", "{\"value\":\"int main() {}\"}", "```c++\nint main() {}\n```");
}

test "longer code delimiters for backticks" {
    try expectRender("{{ value | code }}", "{\"value\":\"`value`\"}", "`` `value` ``");
    try expectRender("{{ value | code_block }}", "{\"value\":\"```nested```\"}", "````\n```nested```\n````");
}

test "math" {
    try expectRender("{{ value | math }}", "{\"value\":\"x^2\"}", "$x^2$");
    try expectRender("{{ value | math }}", "{\"value\":\"x^2\\n+ y^2\"}", "$$\nx^2\n+ y^2\n$$");
    try expectRender("{{ value | math_block }}", "{\"value\":\"x^2\"}", "$$\nx^2\n$$");
}

test "comment" {
    try expectRender("{{ value | comment }}", "{\"value\":\"hidden\"}", "%%hidden%%");
    try expectRender("{{ value | comment }}", "{\"value\":\"first\\nsecond\"}", "%%\nfirst\nsecond\n%%");
}

test "collection string values are formatted recursively" {
    try expectRender(
        "{{ value | bold }}",
        "{\"value\":{\"label\":\"hello\",\"nested\":[\"world\",{\"text\":\"again\",\"count\":2,\"enabled\":true,\"empty\":null}]}}",
        "{\"label\":\"**hello**\",\"nested\":[\"**world**\",{\"text\":\"**again**\",\"count\":2,\"enabled\":true,\"empty\":null}]}",
    );
}

test "scalar values go through the string interface" {
    try expectRender("{{ value | bold }}", "{\"value\":5}", "**5**");
    try expectRender("{{ value | h1 }}", "{\"value\":true}", "# true");
}

test "inline or block formatting separately per collection value" {
    try expectRender("{{ values | code }}", "{\"values\":[\"one\",\"two\\nthree\"]}", "[\"`one`\",\"```\\ntwo\\nthree\\n```\"]");
}

test "block formatting when code has a trailing newline" {
    try expectRender("{{ value | code }}", "{\"value\":\"one line\\n\"}", "```\none line\n```\n");
}

test "serialized collections are accepted without parse_json" {
    try expectRender("{{ value | bold }}", "{\"value\":\"[\\\"one\\\",\\\"two\\\"]\"}", "[\"**one**\",\"**two**\"]");
}

// ---- blockquote.test.ts ----

test "blockquote" {
    var h = try Harness.create();
    defer h.destroy();
    try h.expectString(lookup("blockquote"), "single line", null, "> single line");
    try h.expectString(lookup("blockquote"), "line1\nline2", null, "> line1\n> line2");
    try h.expectString(lookup("blockquote"), "a\nb\nc", null, "> a\n> b\n> c");
    try h.expectString(lookup("blockquote"), "", null, "> ");
    try h.expectString(lookup("blockquote"), "Hello\nWorld", null, "> Hello\n> World");
    // Beyond the reference tests: JSON arrays nest, objects pretty-print.
    try h.expectString(lookup("blockquote"), "[\"a\",[\"b\"]]", null, "> a\n> > b");
}

// ---- callout.test.ts ----

test "callout" {
    var h = try Harness.create();
    defer h.destroy();
    try expectContains(try call(h, "callout", "content", null), "[!info]");
    try expectContains(try call(h, "callout", "content", null), "content");
    try expectContains(try call(h, "callout", "content", "warning"), "[!warning]");
    const titled = try call(h, "callout", "content", "(\"note\", \"My Title\")");
    try expectContains(titled, "[!note]");
    try expectContains(titled, "My Title");
    try h.expectString(lookup("callout"), "content", "(\"note\", \"C:\\\\title\")", "> [!note] C:\\\\title\n> content");
    try expectContains(try call(h, "callout", "", null), "[!info]");
    const multi = try call(h, "callout", "line1\nline2", null);
    try expectContains(multi, "line1");
    try expectContains(multi, "line2");
}

test "callout via renderer" {
    try expectRender("{{msg|callout:(\"info\",\"My Title\",true)}}", "{\"msg\":\"content\"}", "> [!info]- My Title\n> content");
    try expectRender("{{msg|callout:\"warning\"}}", "{\"msg\":\"content\"}", "> [!warning]\n> content");
    try expectRender("{{msg|callout:(\"note\",\"C:\\\\\\\\title\")}}", "{\"msg\":\"content\"}", "> [!note] C:\\\\title\n> content");
    try expectRender("{{\"prompt text\"|callout:(\"info\",\"Summary\",false)}}", "{}", "> [!info]+ Summary\n> prompt text");
}

// ---- footnote.test.ts ----

test "footnote" {
    var h = try Harness.create();
    defer h.destroy();
    const arr = try call(h, "footnote", "[\"first item\",\"second item\"]", null);
    try t.expectEqualStrings("[^1]: first item\n\n[^2]: second item", arr);
    const obj = try call(h, "footnote", "{\"First Note\": \"Content 1\", \"Second Note\": \"Content 2\"}", null);
    try t.expectEqualStrings("[^first-note]: Content 1\n\n[^second-note]: Content 2", obj);
    try t.expectEqualStrings("[^camel-case-key]: x", try call(h, "footnote", "{\"camelCase_key\":\"x\"}", null));
    try t.expectEqualStrings("[^1]: only item", try call(h, "footnote", "[\"only item\"]", null));
    try t.expectEqualStrings("", try call(h, "footnote", "[]", null));
    try t.expectEqualStrings("plain text", try call(h, "footnote", "plain text", null));
}

// ---- indent.test.ts ----

test "indent" {
    var h = try Harness.create();
    defer h.destroy();
    const f = lookup("indent");
    try h.expectString(f, "first\n  nested\nlast", null, "  first\n    nested\n  last");
    try h.expectString(f, "\r\nfirst\r\n\r\nlast\rnext\n", null, "\r\n  first\r\n\r\n  last\r  next\n");
    try h.expectString(f, "", null, "");
    try h.expectString(f, "\n\n", null, "\n\n");
    for ([_][]const u8{ "4", "\"4\"", "(4)" }) |p| {
        const tpl = try std.fmt.allocPrint(h.arena(), "{{{{ text | indent:{s} }}}}", .{p});
        try t.expectEqualStrings("    first\n    last", try render(h, tpl, "{\"text\":\"first\\nlast\"}"));
    }
    try expectRender("{{ text | indent:0 }}", "{\"text\":\"first\\nlast\\n\"}", "first\nlast\n");
    const v = try call(h, "indent", "x", "1000");
    try t.expectEqual(@as(usize, 1001), v.len);
}

test "indent rejects invalid widths" {
    for ([_][]const u8{ "-1", "1.5", "\"two\"", "2,4", "\"\"", "1001", "9007199254740991", "9007199254740992" }) |p| {
        var h = try Harness.create();
        defer h.destroy();
        const tpl = try std.fmt.allocPrint(h.arena(), "{{{{ text | indent:{s} }}}}", .{p});
        const msg = try validationMessage(h, tpl);
        if (msg == null) {
            std.debug.print("width {s} should be invalid\n", .{p});
            return error.TestExpectedInvalid;
        }
    }
}

// ---- wikilink.test.ts ----

test "wikilink" {
    var h = try Harness.create();
    defer h.destroy();
    const f = lookup("wikilink");
    try h.expectString(f, "page", null, "[[page]]");
    try h.expectString(f, "page", "alias", "[[page|alias]]");
    try h.expectString(f, "[\"page1\",\"page2\"]", null, "[\"[[page1]]\",\"[[page2]]\"]");
    try h.expectString(f, "[\"page1\",\"page2\"]", "alias", "[\"[[page1|alias]]\",\"[[page2|alias]]\"]");
    try h.expectString(f, "{\"page1\": \"alias1\", \"page2\": \"alias2\"}", null, "[\"[[page1|alias1]]\",\"[[page2|alias2]]\"]");
    try h.expectString(f, "", null, "");
    try h.expectString(f, "page", "\"alias\"", "[[page|alias]]");
    try h.expectString(f, "page", "\"C:\\\\alias\"", "[[page|C:\\\\alias]]");
    try h.expectString(f, "{\"one\":\"First\"}", null, "[\"[[one|First]]\"]");
}

test "embed" {
    var h = try Harness.create();
    defer h.destroy();
    const f = lookup("embed");
    try h.expectString(f, "image.png", null, "![[image.png]]");
    try h.expectString(f, "note", "Preview", "![[note|Preview]]");
    try h.expectString(f, "[\"one\",\"two\"]", null, "[\"![[one]]\",\"![[two]]\"]");
    try h.expectString(f, "{\"one\":\"First\",\"two\":\"Second\"}", null, "[\"![[one|First]]\",\"![[two|Second]]\"]");
}

test "wikilink uses an array raw value" {
    var h = try Harness.create();
    defer h.destroy();
    const raw = try h.parseJson("[\"a\",\"b\"]");
    try h.expectJson(lookup("wikilink"), "a,b", null, raw, "\"[\\\"[[a]]\\\",\\\"[[b]]\\\"]\"");
}

// ---- image.test.ts ----

test "image" {
    var h = try Harness.create();
    defer h.destroy();
    const f = lookup("image");
    try h.expectString(f, "image.jpg", "alt text", "![alt text](image.jpg)");
    try h.expectString(f, "image.jpg", null, "![](image.jpg)");
    try h.expectJson(f, "[\"img1.jpg\",\"img2.jpg\"]", "alt", null, "[\"![alt](img1.jpg)\",\"![alt](img2.jpg)\"]");
    try h.expectJson(f, "{\"img1.jpg\": \"Alt 1\", \"img2.jpg\": \"Alt 2\"}", null, null, "[\"![Alt 1](img1.jpg)\",\"![Alt 2](img2.jpg)\"]");
    try h.expectString(f, "", null, "");
    try h.expectString(f, "image (1).jpg", "alt", "![alt](image%20%281%29.jpg)");
    try h.expectString(f, "image.jpg", "\"C:\\\\image\"", "![C:\\\\\\\\image](image.jpg)");
}

// ---- link.test.ts ----

test "link" {
    var h = try Harness.create();
    defer h.destroy();
    const f = lookup("link");
    try h.expectString(f, "https://example.com", "Example", "[Example](https://example.com)");
    try h.expectString(f, "https://example.com", null, "[link](https://example.com)");
    try h.expectString(f, "[\"url1\",\"url2\"]", "Link", "[Link](url1)\n[Link](url2)");
    try h.expectString(f, "{\"url1\": \"Link 1\", \"url2\": \"Link 2\"}", null, "[Link 1](url1)\n[Link 2](url2)");
    try h.expectString(f, "", null, "");
    try h.expectString(f, "https://example.com", "Test [link]", "[Test \\[link\\]](https://example.com)");
    try h.expectString(f, "https://example.com", "\"C:\\\\label\"", "[C:\\\\\\\\label](https://example.com)");
    try expectRender("{{ url | link:\"C:\\\\\\\\label\" }}", "{\"url\":\"https://example.com\"}", "[C:\\\\\\\\label](https://example.com)");
    try h.expectString(f, "javascript:alert(1)", "x", "[x]()");
}

// ---- list.test.ts ----

test "list" {
    var h = try Harness.create();
    defer h.destroy();
    const f = lookup("list");
    try h.expectString(f, "[\"a\",\"b\",\"c\"]", null, "- a\n- b\n- c");
    try h.expectString(f, "[\"a\",\"b\",\"c\"]", "numbered", "1. a\n2. b\n3. c");
    try h.expectString(f, "[\"a\",\"b\"]", "task", "- [ ] a\n- [ ] b");
    try h.expectString(f, "[\"a\",\"b\"]", "numbered-task", "1. [ ] a\n2. [ ] b");
    try h.expectString(f, "[]", null, "");
    try h.expectString(f, "[\"only\"]", null, "- only");
    try h.expectString(f, "plain text", null, "- plain text");
    try h.expectString(f, "[\"a\",[\"b\",\"c\"]]", null, "- a\n\t- b\n\t- c");
}

test "list param validation" {
    var h = try Harness.create();
    defer h.destroy();
    const v = validatorFor("list");
    const a = h.arena();
    try t.expect((try v(a, null)).valid);
    try t.expect((try v(a, "numbered")).valid);
    try t.expect((try v(a, "task")).valid);
    try t.expect((try v(a, "numbered-task")).valid);
    const bad = try v(a, "bullets");
    try t.expect(!bad.valid);
    try expectContains(bad.err.?, "invalid list type");
}

// ---- fragment_link.test.ts ----

test "fragment_link" {
    var h = try Harness.create();
    defer h.destroy();
    const f = lookup("fragment_link");
    try h.expectJson(f, "[\"text content\"]", "https://example.com", null, "[\"text content [link](https://example.com#:~:text=text%20content)\"]");
    try h.expectJson(f, "[\"text\"]", "\"custom title\":https://example.com", null, "[\"text [custom title](https://example.com#:~:text=text)\"]");
    try h.expectJson(f, "[\"hello world\"]", "https://example.com", null, "[\"hello world [link](https://example.com#:~:text=hello%20world)\"]");
    try h.expectJson(f, "[\"text\"]", null, null, "[\"[\\\"text\\\"]\"]");
    try h.expectJson(f, "", "https://example.com", null, "[\"\"]");
    try h.expectJson(f, "[\"first\",\"second\"]", "https://example.com", null, "[\"first [link](https://example.com#:~:text=first)\",\"second [link](https://example.com#:~:text=second)\"]");
    try h.expectJson(f, "[\"text\"]", "\"https://example.com\"", null, "[\"text [link](https://example.com#:~:text=text)\"]");
    // Long selections use a start,end text range of 5 words each.
    try h.expectJson(f, "[\"a b c d e f g h i j k l\"]", "https://x.io", null, "[\"a b c d e f g h i j k l [link](https://x.io#:~:text=a%20b%20c%20d%20e,h%20i%20j%20k%20l)\"]");
}

test "validators" {
    var h = try Harness.create();
    defer h.destroy();
    const a = h.arena();
    try t.expect(!(try validatorFor("hr")(a, "middle")).valid);
    try t.expect((try validatorFor("hr")(a, "both")).valid);
    try t.expect(!(try validatorFor("code")(a, "a`b")).valid);
    try t.expect((try validatorFor("code")(a, "ts")).valid);
}

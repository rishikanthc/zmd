//! Template parser — port of src/parser.ts (parsing half).

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const ast = @import("ast.zig");
const limits_mod = @import("limits.zig");
const tokenizer = @import("tokenizer.zig");
const errors_mod = @import("errors.zig");

const Token = tokenizer.Token;
const TokenType = tokenizer.TokenType;
const Expr = ast.Expr;
const Node = ast.Node;

pub const ParserError = struct {
    message: []const u8,
    line: u32,
    column: u32,
    code: ?errors_mod.ErrorCode = null,
};

pub const Result = struct {
    ast: []Node,
    errors: []ParserError,
};

const ParseErr = Allocator.Error || error{MaxDepth};

const eof_token: Token = .{ .type = .eof, .value = "", .line = 0, .column = 0 };

const P = struct {
    arena: Allocator,
    tokens: std.ArrayList(Token),
    pos: usize = 0,
    errors: std.ArrayList(ParserError),
    depth: u64 = 0,
    max_depth: u64,

    fn peek(p: *const P) Token {
        return if (p.pos < p.tokens.items.len) p.tokens.items[p.pos] else eof_token;
    }
    fn isAtEnd(p: *const P) bool {
        return p.peek().type == .eof;
    }
    fn advance(p: *P) Token {
        const t = p.peek();
        if (!p.isAtEnd()) p.pos += 1;
        return t;
    }
    fn check(p: *const P, ty: TokenType) bool {
        return p.peek().type == ty;
    }
    fn err(p: *P, message: []const u8, line: u32, column: u32) Allocator.Error!void {
        try p.errors.append(p.arena, .{ .message = message, .line = line, .column = column });
    }
    fn errAtPeek(p: *P, message: []const u8) Allocator.Error!void {
        const t = p.peek();
        try p.err(message, t.line, t.column);
    }
    fn errFmt(p: *P, line: u32, column: u32, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try p.err(try std.fmt.allocPrint(p.arena, fmt, args), line, column);
    }
    fn enter(p: *P) ParseErr!void {
        p.depth += 1;
        if (p.depth > p.max_depth) return error.MaxDepth;
    }
    fn leave(p: *P) void {
        p.depth -= 1;
    }

    fn newExpr(p: *P, line: u32, column: u32, data: Expr.Data) Allocator.Error!*Expr {
        const e = try p.arena.create(Expr);
        e.* = .{ .line = line, .column = column, .data = data };
        return e;
    }

    fn literalStr(p: *P, line: u32, column: u32, s: []const u8) Allocator.Error!*Expr {
        return p.newExpr(line, column, .{ .literal = .{ .value = .{ .string = s }, .raw = s } });
    }
};

pub fn parse(arena: Allocator, input: []const u8, overrides: limits_mod.Overrides) Allocator.Error!Result {
    const lim = switch (limits_mod.resolve(overrides)) {
        .ok => |l| l,
        .invalid => |name| return limitFailure(arena, try std.fmt.allocPrint(arena, "Invalid {s} limit", .{name})),
    };
    if (input.len > lim.max_template_length and js.utf16Len(input) > lim.max_template_length)
        return limitFailure(arena, "Template exceeded maxTemplateLength");
    const tk = try tokenizer.tokenize(arena, input);
    return parseTokens(arena, tk.tokens, tk.errors, overrides);
}

fn limitFailure(arena: Allocator, message: []const u8) Allocator.Error!Result {
    const errs = try arena.alloc(ParserError, 1);
    errs[0] = .{ .message = message, .line = 1, .column = 1, .code = .LIMIT_EXCEEDED };
    return .{ .ast = &.{}, .errors = errs };
}

/// Parse tokens directly, with the same depth checks as string input.
pub fn parseTokens(
    arena: Allocator,
    tokens: []const Token,
    tokenizer_errors: []const tokenizer.Error,
    overrides: limits_mod.Overrides,
) Allocator.Error!Result {
    const lim = switch (limits_mod.resolve(overrides)) {
        .ok => |l| l,
        .invalid => |name| return limitFailure(arena, try std.fmt.allocPrint(arena, "Invalid {s} limit", .{name})),
    };
    var p: P = .{
        .arena = arena,
        .tokens = .empty,
        .errors = .empty,
        .max_depth = lim.max_depth,
    };
    try p.tokens.appendSlice(arena, tokens);
    for (tokenizer_errors) |e| try p.errors.append(arena, .{ .message = e.message, .line = e.line, .column = e.column });

    const nodes = parseTemplate(&p) catch |e| switch (e) {
        error.MaxDepth => return limitFailure(arena, "Template exceeded maxDepth"),
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (try exceedsDepth(arena, nodes, lim.max_depth)) return limitFailure(arena, "Template exceeded maxDepth");
    return .{ .ast = nodes, .errors = p.errors.items };
}

// ---------------------------------------------------------------------------
// Depth check that replaces the reference's iterative walk over AST objects:
// a child object is one level deeper, arrays are transparent.
// ---------------------------------------------------------------------------

const Item = union(enum) { node: *const Node, expr: *const Expr };
const Pending = struct { item: Item, depth: u64 };

fn exceedsDepth(arena: Allocator, nodes: []const Node, max_depth: u64) Allocator.Error!bool {
    var stack: std.ArrayList(Pending) = .empty;
    for (nodes) |*n| try stack.append(arena, .{ .item = .{ .node = n }, .depth = 0 });
    while (stack.pop()) |cur| {
        if (cur.depth > max_depth) return true;
        const d = cur.depth + 1;
        switch (cur.item) {
            .node => |n| switch (n.data) {
                .text => {},
                .variable => |v| try stack.append(arena, .{ .item = .{ .expr = v.expression }, .depth = d }),
                .@"if" => |i| {
                    try stack.append(arena, .{ .item = .{ .expr = i.condition }, .depth = d });
                    for (i.consequent) |*c| try stack.append(arena, .{ .item = .{ .node = c }, .depth = d });
                    for (i.elseifs) |e| {
                        // The `{condition, body}` object is itself one level.
                        if (d > max_depth) return true;
                        try stack.append(arena, .{ .item = .{ .expr = e.condition }, .depth = d + 1 });
                        for (e.body) |*c| try stack.append(arena, .{ .item = .{ .node = c }, .depth = d + 1 });
                    }
                    if (i.alternate) |alt| for (alt) |*c| try stack.append(arena, .{ .item = .{ .node = c }, .depth = d });
                },
                .@"for" => |f| {
                    try stack.append(arena, .{ .item = .{ .expr = f.iterable }, .depth = d });
                    for (f.body) |*c| try stack.append(arena, .{ .item = .{ .node = c }, .depth = d });
                },
                .set => |s| try stack.append(arena, .{ .item = .{ .expr = s.value }, .depth = d }),
            },
            .expr => |e| switch (e.data) {
                .literal, .identifier => {},
                .binary => |b| {
                    try stack.append(arena, .{ .item = .{ .expr = b.left }, .depth = d });
                    try stack.append(arena, .{ .item = .{ .expr = b.right }, .depth = d });
                },
                .unary => |u| try stack.append(arena, .{ .item = .{ .expr = u.argument }, .depth = d }),
                .filter => |f| {
                    try stack.append(arena, .{ .item = .{ .expr = f.value }, .depth = d });
                    for (f.args) |a| try stack.append(arena, .{ .item = .{ .expr = a }, .depth = d });
                },
                .group => |g| try stack.append(arena, .{ .item = .{ .expr = g }, .depth = d }),
                .member => |m| {
                    try stack.append(arena, .{ .item = .{ .expr = m.object }, .depth = d });
                    try stack.append(arena, .{ .item = .{ .expr = m.property }, .depth = d });
                },
            },
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Template / tags
// ---------------------------------------------------------------------------

fn parseTemplate(p: *P) ParseErr![]Node {
    var nodes: std.ArrayList(Node) = .empty;
    while (!p.isAtEnd()) {
        if (try parseNode(p)) |n| try nodes.append(p.arena, n);
    }
    return nodes.items;
}

fn parseNode(p: *P) ParseErr!?Node {
    const token = p.peek();
    switch (token.type) {
        .text => return try parseText(p),
        .variable_start => return try parseVariable(p),
        .tag_start => return try parseTag(p),
        .eof => {
            _ = p.advance();
            return null;
        },
        else => {
            try p.errFmt(token.line, token.column, "Unexpected \"{s}\" in template", .{token.value});
            _ = p.advance();
            return null;
        },
    }
}

fn parseText(p: *P) ParseErr!Node {
    const token = p.advance();
    if (!p.check(.text)) return .{ .line = token.line, .column = token.column, .data = .{ .text = token.value } };
    var parts: std.ArrayList(u8) = .empty;
    try parts.appendSlice(p.arena, token.value);
    while (p.check(.text)) try parts.appendSlice(p.arena, p.advance().value);
    return .{ .line = token.line, .column = token.column, .data = .{ .text = parts.items } };
}

fn parseVariable(p: *P) ParseErr!?Node {
    const start = p.advance();
    const trim_left = start.trim orelse false;

    // Collapse a run of leading identifiers: {{ First name | upper }}.
    if (p.check(.identifier) and p.pos + 1 < p.tokens.items.len and p.tokens.items[p.pos + 1].type == .identifier) {
        const first = p.tokens.items[p.pos];
        var end = p.pos + 1;
        var parts: std.ArrayList(u8) = .empty;
        try parts.appendSlice(p.arena, first.value);
        while (end < p.tokens.items.len and p.tokens.items[end].type == .identifier) {
            try parts.append(p.arena, ' ');
            try parts.appendSlice(p.arena, p.tokens.items[end].value);
            end += 1;
        }
        var merged = first;
        merged.value = parts.items;
        try p.tokens.replaceRange(p.arena, p.pos, end - p.pos, &.{merged});
    }

    const expression = (try parseExpression(p)) orelse {
        try p.err("Empty variable - add a variable name between {{ and }}", start.line, start.column);
        skipToEnd(p, .variable_end);
        return null;
    };

    var trim_right = false;
    if (p.check(.variable_end)) {
        trim_right = p.advance().trim orelse false;
    } else {
        try p.errAtPeek("Missing closing }}");
    }
    return .{ .line = start.line, .column = start.column, .data = .{ .variable = .{
        .expression = expression,
        .trim_left = trim_left,
        .trim_right = trim_right,
    } } };
}

fn parseTag(p: *P) ParseErr!?Node {
    const start = p.advance();
    const trim_left = start.trim orelse false;
    const kw = p.peek();
    switch (kw.type) {
        .keyword_if => return try parseIf(p, start, trim_left),
        .keyword_for => return try parseFor(p, start, trim_left),
        .keyword_set => return try parseSet(p, start, trim_left),
        .keyword_else, .keyword_elseif, .keyword_endif, .keyword_endfor => {
            try p.errFmt(kw.line, kw.column, "Unexpected {{% {s} %}} - no matching opening tag", .{kw.value});
            skipToEnd(p, .tag_end);
            return null;
        },
        else => {
            try p.errFmt(kw.line, kw.column, "Unknown tag: {{% {s} %}}", .{kw.value});
            skipToEnd(p, .tag_end);
            return null;
        },
    }
}

fn consumeTagEndOrErr(p: *P, message: []const u8) Allocator.Error!bool {
    if (p.check(.tag_end)) return p.advance().trim orelse false;
    try p.errAtPeek(message);
    return false;
}

fn parseIf(p: *P, start: Token, trim_left: bool) ParseErr!?Node {
    _ = p.advance(); // if
    const condition = (try parseExpression(p)) orelse {
        try p.err("{% if %} requires a condition", start.line, start.column);
        skipToEnd(p, .tag_end);
        return null;
    };
    const trim_right = try consumeTagEndOrErr(p, "Missing %} to close {% if %}");

    const stop_if = [_]TokenType{ .keyword_elseif, .keyword_else, .keyword_endif };
    const consequent = try parseBody(p, &stop_if, true);

    var elseifs: std.ArrayList(Node.ElseIf) = .empty;
    while (checkTagKeyword(p, &.{.keyword_elseif})) {
        _ = p.advance(); // tag_start
        _ = p.advance(); // elseif
        const cond = (try parseExpression(p)) orelse {
            try p.errAtPeek("{% elseif %} requires a condition");
            skipToEnd(p, .tag_end);
            continue;
        };
        try consumeTagEnd(p);
        const body = try parseBody(p, &stop_if, true);
        try elseifs.append(p.arena, .{ .condition = cond, .body = body });
    }

    var alternate: ?[]Node = null;
    if (checkTagKeyword(p, &.{.keyword_else})) {
        _ = p.advance();
        _ = p.advance();
        try consumeTagEnd(p);
        alternate = try parseBody(p, &.{.keyword_endif}, true);
    }

    if (checkTagKeyword(p, &.{.keyword_endif})) {
        _ = p.advance();
        _ = p.advance();
        try consumeTagEnd(p);
    } else {
        try p.errAtPeek("Missing {% endif %} to close {% if %}");
    }

    return .{ .line = start.line, .column = start.column, .data = .{ .@"if" = .{
        .condition = condition,
        .consequent = consequent,
        .elseifs = elseifs.items,
        .alternate = alternate,
        .trim_left = trim_left,
        .trim_right = trim_right,
    } } };
}

fn parseFor(p: *P, start: Token, trim_left: bool) ParseErr!?Node {
    _ = p.advance(); // for
    if (!p.check(.identifier)) {
        try p.errAtPeek("{% for %} requires a variable name, e.g. {% for item in items %}");
        skipToEnd(p, .tag_end);
        return null;
    }
    const iterator = p.advance().value;
    if (!p.check(.keyword_in)) {
        try p.errAtPeek("{% for %} requires \"in\" keyword, e.g. {% for item in items %}");
        skipToEnd(p, .tag_end);
        return null;
    }
    _ = p.advance();
    const iterable = (try parseExpression(p)) orelse {
        try p.errAtPeek("{% for %} requires something to loop over after \"in\"");
        skipToEnd(p, .tag_end);
        return null;
    };
    const trim_right = try consumeTagEndOrErr(p, "Missing %} to close {% for %}");
    const body = try parseBody(p, &.{.keyword_endfor}, false);
    if (checkTagKeyword(p, &.{.keyword_endfor})) {
        _ = p.advance();
        _ = p.advance();
        try consumeTagEnd(p);
    } else {
        try p.errAtPeek("Missing {% endfor %} to close {% for %}");
    }
    return .{ .line = start.line, .column = start.column, .data = .{ .@"for" = .{
        .iterator = iterator,
        .iterable = iterable,
        .body = body,
        .trim_left = trim_left,
        .trim_right = trim_right,
    } } };
}

fn parseSet(p: *P, start: Token, trim_left: bool) ParseErr!?Node {
    _ = p.advance(); // set
    if (!p.check(.identifier)) {
        try p.errAtPeek("{% set %} requires a variable name, e.g. {% set name = value %}");
        skipToEnd(p, .tag_end);
        return null;
    }
    const variable = p.advance().value;
    if (!p.check(.op_assign)) {
        try p.errAtPeek("{% set %} requires \"=\" after variable name");
        skipToEnd(p, .tag_end);
        return null;
    }
    _ = p.advance();
    const value = (try parseExpression(p)) orelse {
        try p.errAtPeek("{% set %} requires a value after \"=\"");
        skipToEnd(p, .tag_end);
        return null;
    };
    const trim_right = try consumeTagEndOrErr(p, "Missing %} to close {% set %}");
    return .{ .line = start.line, .column = start.column, .data = .{ .set = .{
        .variable = variable,
        .value = value,
        .trim_left = trim_left,
        .trim_right = trim_right,
    } } };
}

fn parseBody(p: *P, stop: []const TokenType, trim_closing_line: bool) ParseErr![]Node {
    try p.enter();
    defer p.leave();
    var nodes: std.ArrayList(Node) = .empty;
    while (!p.isAtEnd()) {
        if (checkTagKeyword(p, stop)) {
            if (trim_closing_line) {
                // Drop only the source newline before a standalone branch/closing tag.
                var end = p.pos;
                while (end < p.tokens.items.len and p.tokens.items[end].type != .tag_end) end += 1;
                const after: ?Token = if (end + 1 < p.tokens.items.len) p.tokens.items[end + 1] else null;
                const standalone = if (after) |a|
                    a.type == .eof or (a.type == .text and startsWithBlankLine(a.value))
                else
                    false;
                if (standalone and nodes.items.len > 0) {
                    const last = &nodes.items[nodes.items.len - 1];
                    if (last.data == .text) last.data.text = stripTrailingNewline(last.data.text);
                }
            }
            break;
        }
        if (try parseNode(p)) |n| try nodes.append(p.arena, n);
    }
    return nodes.items;
}

/// `/^[\t ]*(?:\r?\n|$)/.test(s)`
fn startsWithBlankLine(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    if (i == s.len) return true;
    if (s[i] == '\n') return true;
    return s[i] == '\r' and i + 1 < s.len and s[i + 1] == '\n';
}

/// `s.replace(/\r?\n[\t ]*$/, '')`
fn stripTrailingNewline(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and (s[end - 1] == ' ' or s[end - 1] == '\t')) end -= 1;
    if (end == 0 or s[end - 1] != '\n') return s;
    end -= 1;
    if (end > 0 and s[end - 1] == '\r') end -= 1;
    return s[0..end];
}

fn checkTagKeyword(p: *const P, keywords: []const TokenType) bool {
    if (!p.check(.tag_start)) return false;
    const next = p.pos + 1;
    if (next >= p.tokens.items.len) return false;
    const ty = p.tokens.items[next].type;
    for (keywords) |k| if (k == ty) return true;
    return false;
}

fn consumeTagEnd(p: *P) Allocator.Error!void {
    if (p.check(.tag_end)) {
        _ = p.advance();
        return;
    }
    try p.errAtPeek("Missing closing %}");
}

fn skipToEnd(p: *P, ty: TokenType) void {
    while (!p.isAtEnd() and !p.check(ty)) _ = p.advance();
    if (p.check(ty)) _ = p.advance();
}

// ---------------------------------------------------------------------------
// Expressions
// ---------------------------------------------------------------------------

fn parseExpression(p: *P) ParseErr!?*Expr {
    return parseNullish(p);
}

fn binary(p: *P, op: ast.BinaryOp, left: *Expr, right: *Expr, tok: Token) Allocator.Error!*Expr {
    return p.newExpr(tok.line, tok.column, .{ .binary = .{ .op = op, .left = left, .right = right } });
}

fn parseNullish(p: *P) ParseErr!?*Expr {
    var left = (try parseFilterExpression(p)) orelse return null;
    while (p.check(.op_nullish)) {
        const op = p.advance();
        const right = (try parseFilterExpression(p)) orelse {
            try p.err("Missing fallback value after ??", op.line, op.column);
            break;
        };
        left = try binary(p, .nullish, left, right, op);
    }
    return left;
}

fn litToString(arena: Allocator, v: ast.LiteralValue) Allocator.Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .number => |n| try js.numberToString(arena, n),
        .boolean => |b| if (b) "true" else "false",
        .null => "null",
    };
}

fn quoted(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "\"{s}\"", .{s});
}

fn parseFilterArgument(p: *P) ParseErr!?*Expr {
    const start = p.peek();

    if (p.check(.slash) or p.check(.star)) {
        const t = p.advance();
        return try p.literalStr(t.line, t.column, t.value);
    }

    if (p.check(.lbracket)) {
        var value: std.ArrayList(u8) = .empty;
        var depth: i32 = 0;
        const sl = p.peek().line;
        const sc = p.peek().column;
        while (!p.isAtEnd()) {
            const t = p.peek();
            if (t.type == .lbracket) {
                depth += 1;
            } else if (t.type == .rbracket) {
                depth -= 1;
                if (depth == 0) {
                    try value.appendSlice(p.arena, t.value);
                    _ = p.advance();
                    break;
                }
            }
            if (depth == 0 and (t.type == .pipe or t.type == .variable_end or t.type == .comma)) break;
            try value.appendSlice(p.arena, t.value);
            _ = p.advance();
        }
        return try p.literalStr(sl, sc, value.items);
    }

    if (p.check(.identifier)) {
        const saved = p.pos;
        const id = p.advance();
        if (p.check(.arrow)) {
            var value: std.ArrayList(u8) = .empty;
            try value.appendSlice(p.arena, id.value);
            try value.append(p.arena, ' ');
            try value.appendSlice(p.arena, p.advance().value);
            try value.append(p.arena, ' ');
            var brace: i32 = 0;
            var paren: i32 = 0;
            while (!p.isAtEnd()) {
                const t = p.peek();
                if (brace == 0 and paren == 0) {
                    if (t.type == .pipe or t.type == .variable_end or t.type == .tag_end) break;
                }
                if (t.type == .lbrace) {
                    brace += 1;
                } else if (t.type == .lparen) {
                    paren += 1;
                } else if (t.type == .rbrace) {
                    brace -= 1;
                    if (brace < 0 or paren < 0) break;
                } else if (t.type == .rparen) {
                    paren -= 1;
                    if (brace < 0 or paren < 0) break;
                }
                if (t.type == .string) {
                    try value.append(p.arena, '"');
                    try value.appendSlice(p.arena, t.value);
                    try value.append(p.arena, '"');
                } else try value.appendSlice(p.arena, t.value);
                _ = p.advance();
            }
            const trimmed = js.trim(value.items);
            return try p.literalStr(start.line, start.column, trimmed);
        }
        p.pos = saved;
    }

    const first = (try parsePrimary(p)) orelse return null;

    // Quoted strings chain :"string" pairs into one argument.
    if (first.data == .literal and start.type == .string) {
        var combined: std.ArrayList(u8) = .empty;
        try combined.appendSlice(p.arena, try quoted(p.arena, first.data.literal.value.string));
        var is_pair = false;
        while (p.check(.colon)) {
            const saved = p.pos;
            _ = p.advance();
            if (p.check(.string)) {
                const next = try parsePrimary(p);
                if (next) |n| if (n.data == .literal) {
                    try combined.append(p.arena, ':');
                    try combined.appendSlice(p.arena, try quoted(p.arena, n.data.literal.value.string));
                    is_pair = true;
                };
            } else {
                p.pos = saved;
                break;
            }
        }
        return try p.newExpr(first.line, first.column, .{ .literal = .{
            .value = .{ .string = combined.items },
            .raw = combined.items,
            .unquoted = if (!is_pair) first.data.literal.value.string else null,
        } });
    }

    // identifier+number: n+3
    if (first.data == .identifier and p.check(.plus)) {
        const saved = p.pos;
        _ = p.advance();
        if (p.check(.number)) {
            const num = p.advance();
            const combined = try std.fmt.allocPrint(p.arena, "{s}+{s}", .{ first.data.identifier.name, num.value });
            return try p.literalStr(first.line, first.column, combined);
        }
        p.pos = saved;
    }

    // number+letter: 2n
    if (first.data == .literal and start.type == .number and p.check(.identifier)) {
        const id = p.peek();
        if (id.value.len == 1 and std.ascii.isAlphabetic(id.value[0])) {
            _ = p.advance();
            const combined = try std.fmt.allocPrint(p.arena, "{s}{s}", .{ try litToString(p.arena, first.data.literal.value), id.value });
            return try p.literalStr(first.line, first.column, combined);
        }
    }

    if (!p.check(.colon)) return first;

    var value: std.ArrayList(u8) = .empty;
    switch (first.data) {
        .literal => |l| try value.appendSlice(p.arena, try litToString(p.arena, l.value)),
        .identifier => |id| try value.appendSlice(p.arena, id.name),
        else => return first,
    }
    while (p.check(.colon) and !p.isAtEnd()) {
        _ = p.advance();
        try value.append(p.arena, ':');
        const next = try parsePrimary(p);
        if (next) |n| {
            switch (n.data) {
                .literal => |l| try value.appendSlice(p.arena, try litToString(p.arena, l.value)),
                .identifier => |id| try value.appendSlice(p.arena, id.name),
                else => {},
            }
        } else break;
    }
    return try p.literalStr(start.line, start.column, value.items);
}

fn parseFilterExpression(p: *P) ParseErr!?*Expr {
    var left = (try parseOr(p)) orelse return null;
    while (p.check(.pipe)) {
        _ = p.advance();
        if (!p.check(.identifier)) {
            try p.errAtPeek("Missing filter name after |");
            break;
        }
        const name_tok = p.advance();
        var args: std.ArrayList(*Expr) = .empty;

        if (p.check(.colon)) {
            _ = p.advance();
            if (p.check(.lparen)) {
                _ = p.advance();
                while (!p.check(.rparen) and !p.isAtEnd()) {
                    const arg = (try parseOr(p)) orelse break;
                    if (arg.data == .literal and arg.data.literal.value == .string and p.check(.colon)) {
                        var combined: std.ArrayList(u8) = .empty;
                        try combined.appendSlice(p.arena, try quoted(p.arena, arg.data.literal.value.string));
                        while (p.check(.colon)) {
                            _ = p.advance();
                            const next = try parseOr(p);
                            if (next) |n| if (n.data == .literal and n.data.literal.value == .string) {
                                try combined.append(p.arena, ':');
                                try combined.appendSlice(p.arena, try quoted(p.arena, n.data.literal.value.string));
                                continue;
                            };
                            break;
                        }
                        try args.append(p.arena, try p.literalStr(arg.line, arg.column, combined.items));
                    } else try args.append(p.arena, arg);

                    if (p.check(.comma)) {
                        _ = p.advance();
                    } else break;
                }
                if (p.check(.rparen)) _ = p.advance();
            } else {
                if (try parseFilterArgument(p)) |a| try args.append(p.arena, a);
                while (p.check(.comma)) {
                    _ = p.advance();
                    if (try parseFilterArgument(p)) |a| try args.append(p.arena, a);
                }
            }
        }

        left = try p.newExpr(name_tok.line, name_tok.column, .{ .filter = .{
            .value = left,
            .name = name_tok.value,
            .args = args.items,
        } });
    }
    return left;
}

fn parseOr(p: *P) ParseErr!?*Expr {
    try p.enter();
    defer p.leave();
    var left = (try parseAnd(p)) orelse return null;
    while (p.check(.op_or)) {
        const op = p.advance();
        const right = (try parseAnd(p)) orelse {
            try p.err("Missing value after \"or\"", op.line, op.column);
            break;
        };
        left = try binary(p, .@"or", left, right, op);
    }
    return left;
}

fn parseAnd(p: *P) ParseErr!?*Expr {
    var left = (try parseNot(p)) orelse return null;
    while (p.check(.op_and)) {
        const op = p.advance();
        const right = (try parseNot(p)) orelse {
            try p.err("Missing value after \"and\"", op.line, op.column);
            break;
        };
        left = try binary(p, .@"and", left, right, op);
    }
    return left;
}

fn parseNot(p: *P) ParseErr!?*Expr {
    try p.enter();
    defer p.leave();
    if (p.check(.op_not)) {
        const op = p.advance();
        const arg = (try parseNot(p)) orelse {
            try p.err("Missing value after \"not\"", op.line, op.column);
            return null;
        };
        return try p.newExpr(op.line, op.column, .{ .unary = .{ .argument = arg } });
    }
    return parseComparison(p);
}

fn parseComparison(p: *P) ParseErr!?*Expr {
    const left = (try parsePostfix(p)) orelse return null;
    const op: ?ast.BinaryOp = switch (p.peek().type) {
        .op_eq => .eq,
        .op_neq => .neq,
        .op_gt => .gt,
        .op_lt => .lt,
        .op_gte => .gte,
        .op_lte => .lte,
        .op_contains => .contains,
        else => null,
    };
    if (op) |o| {
        const tok = p.advance();
        const right = (try parsePostfix(p)) orelse {
            try p.errFmt(tok.line, tok.column, "Missing value after \"{s}\"", .{tok.value});
            return left;
        };
        return try binary(p, o, left, right, tok);
    }
    return left;
}

fn isPropertyPart(part: []const u8) bool {
    if (part.len == 0) return false;
    const c0 = part[0];
    if (!(std.ascii.isAlphabetic(c0) or c0 == '_' or c0 == '@')) return false;
    for (part[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '@' or c == '-')) return false;
    }
    return true;
}

fn parsePostfix(p: *P) ParseErr!?*Expr {
    var left = (try parsePrimary(p)) orelse return null;
    while (p.check(.lbracket) or p.check(.dot)) {
        if (p.check(.dot)) {
            const dot = p.advance();
            const property = p.peek();
            var ok = property.type != .string;
            if (ok) {
                var it = std.mem.splitScalar(u8, property.value, '.');
                while (it.next()) |part| {
                    if (!isPropertyPart(part)) {
                        ok = false;
                        break;
                    }
                }
            }
            if (!ok) {
                try p.err("Expected a property name after .", dot.line, dot.column);
                break;
            }
            _ = p.advance();
            var column = property.column;
            var it = std.mem.splitScalar(u8, property.value, '.');
            while (it.next()) |part| {
                const prop = try p.literalStr(property.line, column, part);
                left = try p.newExpr(property.line, column, .{ .member = .{ .object = left, .property = prop, .computed = false } });
                column += @intCast(part.len + 1);
            }
            continue;
        }

        const bracket = p.advance();
        const property = (try parseOr(p)) orelse {
            try p.err("Empty brackets [] - add an index or key", bracket.line, bracket.column);
            break;
        };
        if (p.check(.rbracket)) {
            _ = p.advance();
        } else try p.errAtPeek("Missing closing ]");
        left = try p.newExpr(bracket.line, bracket.column, .{ .member = .{ .object = left, .property = property, .computed = true } });
    }
    return left;
}

fn parsePrimary(p: *P) ParseErr!?*Expr {
    const token = p.peek();

    if (p.check(.lparen)) {
        _ = p.advance();
        const expr = (try parseOr(p)) orelse {
            try p.err("Empty parentheses () - add an expression", token.line, token.column);
            return null;
        };
        if (p.check(.rparen)) {
            _ = p.advance();
        } else try p.errAtPeek("Missing closing )");
        return try p.newExpr(token.line, token.column, .{ .group = expr });
    }

    if (p.check(.string)) {
        const t = p.advance();
        return try p.literalStr(t.line, t.column, t.value);
    }

    if (p.check(.number)) {
        const t = p.advance();
        return try p.newExpr(t.line, t.column, .{ .literal = .{
            .value = .{ .number = js.stringToNumber(t.value) },
            .raw = t.value,
        } });
    }

    if (p.check(.boolean)) {
        const t = p.advance();
        return try p.newExpr(t.line, t.column, .{ .literal = .{
            .value = .{ .boolean = std.ascii.eqlIgnoreCase(t.value, "true") },
            .raw = t.value,
        } });
    }

    if (p.check(.null)) {
        const t = p.advance();
        return try p.newExpr(t.line, t.column, .{ .literal = .{ .value = .null, .raw = "null" } });
    }

    if (p.check(.identifier)) {
        const id = p.advance();
        var name = id.value;
        if (p.check(.colon)) {
            _ = p.advance();
            var rest: std.ArrayList(u8) = .empty;
            while (switch (p.peek().type) {
                .identifier, .dot, .colon, .lbracket, .rbracket, .number, .string, .star => true,
                else => false,
            }) try rest.appendSlice(p.arena, p.advance().value);
            name = try std.fmt.allocPrint(p.arena, "{s}:{s}", .{ name, rest.items });
        }
        return try p.newExpr(id.line, id.column, .{ .identifier = .{ .name = name } });
    }

    return null;
}

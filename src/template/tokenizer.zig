//! Template tokenizer — port of knap's src/tokenizer.ts.
//!
//! Works on UTF-8 bytes but reports columns in UTF-16 code units, like the
//! reference. All output is allocated from the caller's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const utils = @import("parser_utils.zig");

pub const TokenType = enum {
    text,
    variable_start,
    variable_end,
    tag_start,
    tag_end,
    keyword_if,
    keyword_elseif,
    keyword_else,
    keyword_endif,
    keyword_for,
    keyword_in,
    keyword_endfor,
    keyword_set,
    op_eq,
    op_neq,
    op_gte,
    op_lte,
    op_gt,
    op_lt,
    op_and,
    op_or,
    op_not,
    op_contains,
    op_nullish,
    op_assign,
    identifier,
    string,
    number,
    boolean,
    null,
    pipe,
    lparen,
    rparen,
    lbracket,
    rbracket,
    lbrace,
    rbrace,
    colon,
    comma,
    dot,
    star,
    slash,
    plus,
    arrow,
    dollar,
    eof,
};

pub const Token = struct {
    type: TokenType,
    value: []const u8,
    line: u32,
    column: u32,
    /// `trimLeft` on *_start tokens, `trimRight` on *_end tokens.
    trim: ?bool = null,
};

pub const Error = struct {
    message: []const u8,
    line: u32,
    column: u32,
};

pub const Result = struct {
    tokens: []Token,
    errors: []Error,
};

const Mode = enum { text, variable, tag };

const keywords = std.StaticStringMap(TokenType).initComptime(.{
    .{ "if", .keyword_if },
    .{ "elseif", .keyword_elseif },
    .{ "else", .keyword_else },
    .{ "endif", .keyword_endif },
    .{ "for", .keyword_for },
    .{ "in", .keyword_in },
    .{ "endfor", .keyword_endfor },
    .{ "set", .keyword_set },
    .{ "and", .op_and },
    .{ "or", .op_or },
    .{ "not", .op_not },
    .{ "contains", .op_contains },
    .{ "true", .boolean },
    .{ "false", .boolean },
    .{ "null", .null },
});

const State = struct {
    arena: Allocator,
    input: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    column: u32 = 1,
    mode: Mode = .text,
    tokens: std.ArrayList(Token) = .empty,
    errors: std.ArrayList(Error) = .empty,

    fn at(s: *const State, i: usize) ?u8 {
        return if (i < s.input.len) s.input[i] else null;
    }

    fn lookAhead(s: *const State, str: []const u8) bool {
        return std.mem.startsWith(u8, s.input[s.pos..], str);
    }

    /// Advance over one code point (JavaScript advances per UTF-16 unit).
    fn advanceChar(s: *State) void {
        if (s.pos >= s.input.len) return;
        if (s.input[s.pos] == '\n') {
            s.line += 1;
            s.column = 1;
            s.pos += 1;
            return;
        }
        const d = js.decodeAt(s.input, s.pos);
        s.column += if (d.cp >= 0x10000) 2 else 1;
        s.pos += d.len;
    }

    fn advance(s: *State, n: usize) void {
        for (0..n) |_| s.advanceChar();
    }

    /// Jump to `target`, keeping line and column (in UTF-16 units) right.
    fn advanceTo(s: *State, target: usize) void {
        if (target <= s.pos) return;
        var i = s.pos;
        while (i < target) {
            const c = s.input[i];
            if (c == '\n') {
                s.line += 1;
                s.column = 1;
                i += 1;
            } else if (c < 0x80) {
                // Run of ASCII without newlines.
                var j = i;
                while (j < target and s.input[j] < 0x80 and s.input[j] != '\n') j += 1;
                s.column += @intCast(j - i);
                i = j;
            } else {
                const d = js.decodeAt(s.input, i);
                s.column += if (d.cp >= 0x10000) 2 else 1;
                i += d.len;
            }
        }
        s.pos = target;
    }

    fn skipWhitespace(s: *State) void {
        while (s.pos < s.input.len) {
            switch (s.input[s.pos]) {
                ' ', '\t', '\n', '\r' => s.advanceChar(),
                else => return,
            }
        }
    }

    fn push(s: *State, ty: TokenType, value: []const u8, line: u32, column: u32) Allocator.Error!void {
        try s.tokens.append(s.arena, .{ .type = ty, .value = value, .line = line, .column = column });
    }

    fn pushTrim(s: *State, ty: TokenType, value: []const u8, line: u32, column: u32, trim: bool) Allocator.Error!void {
        try s.tokens.append(s.arena, .{ .type = ty, .value = value, .line = line, .column = column, .trim = trim });
    }

    fn err(s: *State, line: u32, column: u32, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const msg = try std.fmt.allocPrint(s.arena, fmt, args);
        try s.errors.append(s.arena, .{ .message = msg, .line = line, .column = column });
    }
};

pub fn tokenize(arena: Allocator, input: []const u8) Allocator.Error!Result {
    var s: State = .{ .arena = arena, .input = input };
    while (s.pos < s.input.len) {
        switch (s.mode) {
            .text => try tokenizeText(&s),
            .variable => try tokenizeVariable(&s),
            .tag => try tokenizeTag(&s),
        }
    }
    try s.push(.eof, "", s.line, s.column);
    return .{ .tokens = s.tokens.items, .errors = s.errors.items };
}

fn tokenizeText(s: *State) Allocator.Error!void {
    const start_pos = s.pos;
    const start_line = s.line;
    const start_col = s.column;
    const input = s.input;

    while (s.pos < input.len) {
        const brace = std.mem.indexOfScalarPos(u8, input, s.pos, '{') orelse break;
        const next = s.at(brace + 1);
        const is_variable = next == '{';
        const is_tag = next == '%';
        const is_comment = next == '#';
        if (!is_variable and !is_tag and !is_comment) {
            s.advanceTo(brace + 1);
            continue;
        }
        s.advanceTo(brace);
        if (s.pos > start_pos) try s.push(.text, input[start_pos..s.pos], start_line, start_col);

        if (is_comment) {
            const end = std.mem.indexOfPos(u8, input, s.pos + 2, "#}");
            if (end == null) try s.err(s.line, s.column, "Unclosed comment - missing '#}}'", .{});
            s.advanceTo(if (end) |e| e + 2 else input.len);
            return;
        }

        s.advance(2);
        try s.pushTrim(
            if (is_variable) .variable_start else .tag_start,
            if (is_variable) "{{" else "{%",
            s.line,
            s.column - 2,
            false,
        );
        s.mode = if (is_variable) .variable else .tag;
        return;
    }

    s.advanceTo(input.len);
    if (s.pos > start_pos) try s.push(.text, input[start_pos..s.pos], start_line, start_col);
}

fn lastTokenOfType(s: *const State, ty: TokenType) ?usize {
    var i = s.tokens.items.len;
    while (i > 0) {
        i -= 1;
        if (s.tokens.items[i].type == ty) return i;
    }
    return null;
}

fn tokenizeVariable(s: *State) Allocator.Error!void {
    s.skipWhitespace();

    if (s.lookAhead("}}")) {
        try s.pushTrim(.variable_end, "}}", s.line, s.column, false);
        s.advance(2);
        s.mode = .text;
        return;
    }

    const next_char = s.at(s.pos + 1);
    if (s.at(s.pos) == '}' and next_char != '}') {
        const valid_after = if (next_char) |c| switch (c) {
            '|', ',', ')', ']', ' ', '\t', '\n', '\r' => true,
            else => false,
        } else false;
        if (!valid_after) {
            try s.err(s.line, s.column, "Malformed variable: expected '}}}}' but found '}}'. Did you forget a '}}'?", .{});
            try s.pushTrim(.variable_end, "}", s.line, s.column, false);
            s.advanceChar();
            s.mode = .text;
            return;
        }
    }

    if (s.lookAhead("{%") or s.lookAhead("{{")) {
        const idx = lastTokenOfType(s, .variable_start);
        const tok: ?Token = if (idx) |i| s.tokens.items[i] else null;
        try s.err(
            if (tok) |t| t.line else s.line,
            if (tok) |t| t.column else s.column,
            "Missing closing '}}}}' for variable",
            .{},
        );
        if (idx) |i| s.tokens.shrinkRetainingCapacity(i);
        s.mode = .text;
        return;
    }

    try tokenizeExpression(s, .variable);
}

fn tokenizeTag(s: *State) Allocator.Error!void {
    s.skipWhitespace();

    if (s.lookAhead("%}")) {
        try s.pushTrim(.tag_end, "%}", s.line, s.column, true);
        s.advance(2);
        s.mode = .text;
        return;
    }
    if (s.lookAhead("-%}")) {
        try s.pushTrim(.tag_end, "-%}", s.line, s.column, true);
        s.advance(3);
        s.mode = .text;
        return;
    }
    if (s.at(s.pos) == '}' and s.pos > 0 and s.input[s.pos - 1] != '%') {
        try s.err(s.line, s.column, "Malformed tag: expected '%}}' but found '}}'. Did you forget the '%'?", .{});
        try s.pushTrim(.tag_end, "}", s.line, s.column, true);
        s.advanceChar();
        s.mode = .text;
        return;
    }
    if (s.lookAhead("{%") or s.lookAhead("{{")) {
        const idx = lastTokenOfType(s, .tag_start);
        const tok: ?Token = if (idx) |i| s.tokens.items[i] else null;
        try s.err(
            if (tok) |t| t.line else s.line,
            if (tok) |t| t.column else s.column,
            "Missing closing '%}}' for tag",
            .{},
        );
        if (idx) |i| s.tokens.shrinkRetainingCapacity(i);
        s.mode = .text;
        return;
    }
    try tokenizeExpression(s, .tag);
}

fn isDigit(c: ?u8) bool {
    return if (c) |x| x >= '0' and x <= '9' else false;
}

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '@';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or isDigit(c) or c == '-' or c == '.';
}

const Op2 = struct { text: []const u8, ty: TokenType };
const two_char_ops = [_]Op2{
    .{ .text = "==", .ty = .op_eq },
    .{ .text = "!=", .ty = .op_neq },
    .{ .text = ">=", .ty = .op_gte },
    .{ .text = "<=", .ty = .op_lte },
    .{ .text = "&&", .ty = .op_and },
    .{ .text = "||", .ty = .op_or },
    .{ .text = "??", .ty = .op_nullish },
    .{ .text = "=>", .ty = .arrow },
};

fn tokenizeExpression(s: *State, mode: enum { variable, tag }) Allocator.Error!void {
    s.skipWhitespace();

    if (s.pos >= s.input.len) {
        if (mode == .variable) {
            try s.err(s.line, s.column, "Unclosed variable - missing '}}}}'", .{});
        } else try s.err(s.line, s.column, "Unclosed tag - missing '%}}'", .{});
        return;
    }

    const c = s.input[s.pos];
    const line = s.line;
    const col = s.column;

    if (c == '"' or c == '\'') return tokenizeString(s);
    if (isDigit(c) or (c == '-' and isDigit(s.at(s.pos + 1)))) return tokenizeNumber(s);

    for (two_char_ops) |op| {
        if (s.lookAhead(op.text)) {
            try s.push(op.ty, op.text, line, col);
            s.advance(2);
            return;
        }
    }

    const single: ?TokenType = switch (c) {
        '>' => .op_gt,
        '<' => .op_lt,
        '!' => .op_not,
        '=' => .op_assign,
        '|' => .pipe,
        '(' => .lparen,
        ')' => .rparen,
        '[' => .lbracket,
        ']' => .rbracket,
        ':' => .colon,
        ',' => .comma,
        '.' => .dot,
        '*' => .star,
        '/' => .slash,
        '+' => .plus,
        '{' => .lbrace,
        '}' => .rbrace,
        '$' => .dollar,
        else => null,
    };
    if (single) |ty| {
        try s.push(ty, s.input[s.pos .. s.pos + 1], line, col);
        s.advanceChar();
        return;
    }

    if (isIdentStart(c)) return tokenizeIdentifier(s);
    if (c == '\\') return tokenizeEscapedArgument(s);

    // Unknown character: JavaScript reports one error per UTF-16 unit.
    const d = js.decodeAt(s.input, s.pos);
    if (d.cp >= 0x10000) {
        const v = d.cp - 0x10000;
        const hi: u21 = 0xD800 + (v >> 10);
        const lo: u21 = 0xDC00 + (v & 0x3FF);
        for ([_]u21{ hi, lo }, 0..) |unit, k| {
            var buf: std.ArrayList(u8) = .empty;
            try js.appendCodePoint(s.arena, &buf, unit);
            try s.err(s.line, s.column + @as(u32, @intCast(k)), "Unexpected character '{s}' in template", .{buf.items});
        }
    } else {
        try s.err(s.line, s.column, "Unexpected character '{s}' in template", .{s.input[s.pos .. s.pos + d.len]});
    }
    s.advanceChar();
}

fn tokenizeString(s: *State) Allocator.Error!void {
    const quote = s.input[s.pos];
    const start_line = s.line;
    const start_col = s.column;
    var value: std.ArrayList(u8) = .empty;
    var raw: std.ArrayList(u8) = .empty;

    s.advanceChar();

    while (s.pos < s.input.len) {
        const ch = s.input[s.pos];
        const next = s.at(s.pos + 1);

        if (ch == quote) {
            s.advanceChar();
            var out: []const u8 = value.items;
            if (utils.isRegexPattern(raw.items)) out = try utils.unescapeRegexQuotes(s.arena, raw.items);
            try s.push(.string, out, start_line, start_col);
            return;
        }

        if ((ch == '}' and next == '}') or (ch == '%' and next == '}')) {
            try s.err(start_line, start_col, "Unclosed string - missing {c} before {c}}}", .{ quote, ch });
            try s.push(.string, value.items, start_line, start_col);
            return;
        }

        if (ch == '\\' and s.pos + 1 < s.input.len) {
            s.advanceChar();
            const d = js.decodeAt(s.input, s.pos);
            const escaped = s.input[s.pos .. s.pos + d.len];
            try raw.append(s.arena, '\\');
            try raw.appendSlice(s.arena, escaped);
            if (d.len == 1) {
                switch (escaped[0]) {
                    'n' => try value.append(s.arena, '\n'),
                    't' => try value.append(s.arena, '\t'),
                    'r' => try value.append(s.arena, '\r'),
                    else => try value.appendSlice(s.arena, escaped),
                }
            } else try value.appendSlice(s.arena, escaped);
            s.advanceChar();
            continue;
        }

        const d = js.decodeAt(s.input, s.pos);
        try value.appendSlice(s.arena, s.input[s.pos .. s.pos + d.len]);
        try raw.appendSlice(s.arena, s.input[s.pos .. s.pos + d.len]);
        s.advanceChar();
    }

    try s.err(start_line, start_col, "Unclosed string - missing closing {c}", .{quote});
    try s.push(.string, value.items, start_line, start_col);
}

fn tokenizeEscapedArgument(s: *State) Allocator.Error!void {
    const start_line = s.line;
    const start_col = s.column;
    var value: std.ArrayList(u8) = .empty;

    while (s.pos < s.input.len) {
        const ch = s.input[s.pos];
        const next = s.at(s.pos + 1);
        if (ch == '|' or ch == '%' or ch == '}' or ch == ')') break;
        if (ch == '+' and (next == '%' or next == '}')) break;

        if (ch == '\\' and s.pos + 1 < s.input.len) {
            const d = js.decodeAt(s.input, s.pos + 1);
            const escaped = s.input[s.pos + 1 .. s.pos + 1 + d.len];
            if (d.len == 1) {
                switch (escaped[0]) {
                    'n' => try value.append(s.arena, '\n'),
                    't' => try value.append(s.arena, '\t'),
                    'r' => try value.append(s.arena, '\r'),
                    else => try value.appendSlice(s.arena, escaped),
                }
            } else try value.appendSlice(s.arena, escaped);
            s.advanceChar();
            s.advanceChar();
            continue;
        }

        const d = js.decodeAt(s.input, s.pos);
        try value.appendSlice(s.arena, s.input[s.pos .. s.pos + d.len]);
        s.advanceChar();
    }
    try s.push(.string, value.items, start_line, start_col);
}

fn tokenizeNumber(s: *State) Allocator.Error!void {
    const start = s.pos;
    const line = s.line;
    const col = s.column;
    if (s.input[s.pos] == '-') s.advanceChar();
    while (s.pos < s.input.len and isDigit(s.input[s.pos])) s.advanceChar();
    if (s.pos < s.input.len and s.input[s.pos] == '.') {
        s.advanceChar();
        while (s.pos < s.input.len and isDigit(s.input[s.pos])) s.advanceChar();
    }
    try s.push(.number, s.input[start..s.pos], line, col);
}

fn tokenizeIdentifier(s: *State) Allocator.Error!void {
    const line = s.line;
    const col = s.column;
    const start = s.pos;
    while (s.pos < s.input.len and isIdentChar(s.input[s.pos])) s.advanceChar();
    var value: []const u8 = s.input[start..s.pos];

    if ((std.mem.eql(u8, value, "selector") or std.mem.eql(u8, value, "selectorHtml")) and
        s.pos < s.input.len and s.input[s.pos] == ':')
    {
        s.advanceChar();
        value = try tokenizeCssSelector(s, start);
    }

    var lower_buf: [16]u8 = undefined;
    const ty: TokenType = blk: {
        if (value.len <= lower_buf.len) {
            const lower = std.ascii.lowerString(&lower_buf, value);
            if (keywords.get(lower)) |k| break :blk k;
        }
        break :blk .identifier;
    };
    try s.push(ty, value, line, col);
}

/// Continues after "selector:" / "selectorHtml:"; `start` is the byte offset
/// where the identifier began. Returns the whole value, end-trimmed.
fn tokenizeCssSelector(s: *State, start: usize) Allocator.Error![]const u8 {
    var bracket_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var in_string: ?u8 = null;

    while (s.pos < s.input.len) {
        const ch = s.input[s.pos];
        const next = s.at(s.pos + 1);

        if (in_string == null and bracket_depth == 0 and paren_depth == 0) {
            if (ch == '|') break;
            if (ch == '%' and next == '}') break;
            if (ch == '}' and next == '}') break;
            if (ch == '-' and next == '%') break;
            if (ch == '-' and next == '}') break;
            if (ch == '}' and next != '}') break;
        }

        if ((ch == '}' and next == '}') or (ch == '%' and next == '}')) {
            if (in_string) |q| {
                try s.err(s.line, s.column, "Unclosed string in selector - missing closing {c}", .{q});
                break;
            }
            if (bracket_depth > 0) {
                try s.err(s.line, s.column, "Unclosed '[' in selector - missing ']'", .{});
                break;
            }
            if (paren_depth > 0) {
                try s.err(s.line, s.column, "Unclosed '(' in selector - missing ')'", .{});
                break;
            }
        }

        if (in_string == null and ch == '\\' and (next == '"' or next == '\'')) {
            s.advanceChar();
            s.advanceChar();
            continue;
        }
        if (in_string == null and (ch == '"' or ch == '\'')) {
            in_string = ch;
            s.advanceChar();
            continue;
        }
        if (in_string != null and ch == in_string.?) {
            in_string = null;
            s.advanceChar();
            continue;
        }
        if (in_string != null and ch == '\\' and s.pos + 1 < s.input.len) {
            s.advanceChar();
            s.advanceChar();
            continue;
        }

        if (in_string == null) {
            if (ch == '[') {
                bracket_depth += 1;
            } else if (ch == ']') {
                bracket_depth -= 1;
                if (bracket_depth < 0) {
                    try s.err(s.line, s.column, "Extra ']' in selector - no matching '['", .{});
                    bracket_depth = 0;
                }
            } else if (ch == '(') {
                paren_depth += 1;
            } else if (ch == ')') {
                paren_depth -= 1;
                if (paren_depth < 0) {
                    try s.err(s.line, s.column, "Extra ')' in selector - no matching '('", .{});
                    paren_depth = 0;
                }
            }
        }
        s.advanceChar();
    }
    // The selector text is contiguous in the input, so it can be sliced.
    return js.trimEnd(s.input[start..s.pos]);
}

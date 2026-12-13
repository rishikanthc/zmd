//! AST types — port of the node interfaces in src/parser.ts.
//! All nodes are arena-allocated.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;

pub const BinaryOp = enum {
    nullish,
    @"or",
    @"and",
    eq,
    neq,
    gt,
    lt,
    gte,
    lte,
    contains,

    pub fn str(op: BinaryOp) []const u8 {
        return switch (op) {
            .nullish => "??",
            .@"or" => "or",
            .@"and" => "and",
            .eq => "==",
            .neq => "!=",
            .gt => ">",
            .lt => "<",
            .gte => ">=",
            .lte => "<=",
            .contains => "contains",
        };
    }
};

pub const LiteralValue = union(enum) {
    string: []const u8,
    number: f64,
    boolean: bool,
    null,
};

pub const Expr = struct {
    line: u32,
    column: u32,
    data: Data,

    pub const Data = union(enum) {
        literal: Literal,
        identifier: Identifier,
        binary: Binary,
        unary: Unary,
        filter: Filter,
        group: *Expr,
        member: Member,
    };

    pub const Literal = struct {
        value: LiteralValue,
        raw: []const u8,
        /// Decoded string before quotes were added for legacy parameter serialisation.
        unquoted: ?[]const u8 = null,
    };
    pub const Identifier = struct { name: []const u8 };
    pub const Binary = struct { op: BinaryOp, left: *Expr, right: *Expr };
    /// Only `not` exists.
    pub const Unary = struct { argument: *Expr };
    pub const Filter = struct { value: *Expr, name: []const u8, args: []*Expr };
    pub const Member = struct { object: *Expr, property: *Expr, computed: bool };
};

pub const Node = struct {
    line: u32,
    column: u32,
    data: Data,

    pub const Data = union(enum) {
        text: []const u8,
        variable: Variable,
        @"if": If,
        @"for": For,
        set: Set,
    };

    pub const Variable = struct { expression: *Expr, trim_left: bool, trim_right: bool };
    pub const ElseIf = struct { condition: *Expr, body: []Node };
    pub const If = struct {
        condition: *Expr,
        consequent: []Node,
        elseifs: []ElseIf,
        alternate: ?[]Node,
        trim_left: bool,
        trim_right: bool,
    };
    pub const For = struct {
        iterator: []const u8,
        iterable: *Expr,
        body: []Node,
        trim_left: bool,
        trim_right: bool,
    };
    pub const Set = struct { variable: []const u8, value: *Expr, trim_left: bool, trim_right: bool };
};

// ---------------------------------------------------------------------------
// JSON-shaped view (matches the reference's AST objects), used by tests and
// tooling.
// ---------------------------------------------------------------------------

fn setNum(o: *Object, a: Allocator, k: []const u8, n: u32) Allocator.Error!void {
    try o.set(a, k, .{ .number = @floatFromInt(n) });
}

pub fn exprToValue(a: Allocator, e: *const Expr) Allocator.Error!Value {
    const o = try Object.create(a);
    switch (e.data) {
        .literal => |l| {
            try o.set(a, "type", .{ .string = "literal" });
            try o.set(a, "value", switch (l.value) {
                .string => |s| Value{ .string = s },
                .number => |n| Value{ .number = n },
                .boolean => |b| Value{ .bool = b },
                .null => Value.null,
            });
            try o.set(a, "raw", .{ .string = l.raw });
            if (l.unquoted) |u| try o.set(a, "unquotedValue", .{ .string = u });
        },
        .identifier => |id| {
            try o.set(a, "type", .{ .string = "identifier" });
            try o.set(a, "name", .{ .string = id.name });
            if (std.mem.indexOfScalar(u8, id.name, '.') != null) {
                var parts: std.ArrayList(Value) = .empty;
                var it = std.mem.splitScalar(u8, id.name, '.');
                while (it.next()) |p| try parts.append(a, .{ .string = p });
                try o.set(a, "path", .{ .array = parts.items });
            }
        },
        .binary => |b| {
            try o.set(a, "type", .{ .string = "binary" });
            try o.set(a, "operator", .{ .string = b.op.str() });
            try o.set(a, "left", try exprToValue(a, b.left));
            try o.set(a, "right", try exprToValue(a, b.right));
        },
        .unary => |u| {
            try o.set(a, "type", .{ .string = "unary" });
            try o.set(a, "operator", .{ .string = "not" });
            try o.set(a, "argument", try exprToValue(a, u.argument));
        },
        .filter => |f| {
            try o.set(a, "type", .{ .string = "filter" });
            try o.set(a, "value", try exprToValue(a, f.value));
            try o.set(a, "name", .{ .string = f.name });
            var args: std.ArrayList(Value) = .empty;
            for (f.args) |arg| try args.append(a, try exprToValue(a, arg));
            try o.set(a, "args", .{ .array = args.items });
        },
        .group => |g| {
            try o.set(a, "type", .{ .string = "group" });
            try o.set(a, "expression", try exprToValue(a, g));
        },
        .member => |m| {
            try o.set(a, "type", .{ .string = "member" });
            try o.set(a, "object", try exprToValue(a, m.object));
            try o.set(a, "property", try exprToValue(a, m.property));
            try o.set(a, "computed", .{ .bool = m.computed });
        },
    }
    try setNum(o, a, "line", e.line);
    try setNum(o, a, "column", e.column);
    return .{ .object = o };
}

pub fn nodesToValue(a: Allocator, nodes: []const Node) Allocator.Error!Value {
    var items: std.ArrayList(Value) = .empty;
    for (nodes) |*n| try items.append(a, try nodeToValue(a, n));
    return .{ .array = items.items };
}

pub fn nodeToValue(a: Allocator, n: *const Node) Allocator.Error!Value {
    const o = try Object.create(a);
    switch (n.data) {
        .text => |t| {
            try o.set(a, "type", .{ .string = "text" });
            try o.set(a, "value", .{ .string = t });
        },
        .variable => |v| {
            try o.set(a, "type", .{ .string = "variable" });
            try o.set(a, "expression", try exprToValue(a, v.expression));
            try o.set(a, "trimLeft", .{ .bool = v.trim_left });
            try o.set(a, "trimRight", .{ .bool = v.trim_right });
        },
        .@"if" => |i| {
            try o.set(a, "type", .{ .string = "if" });
            try o.set(a, "condition", try exprToValue(a, i.condition));
            try o.set(a, "consequent", try nodesToValue(a, i.consequent));
            var eifs: std.ArrayList(Value) = .empty;
            for (i.elseifs) |e| {
                const eo = try Object.create(a);
                try eo.set(a, "condition", try exprToValue(a, e.condition));
                try eo.set(a, "body", try nodesToValue(a, e.body));
                try eifs.append(a, .{ .object = eo });
            }
            try o.set(a, "elseifs", .{ .array = eifs.items });
            try o.set(a, "alternate", if (i.alternate) |alt| try nodesToValue(a, alt) else Value.null);
            try o.set(a, "trimLeft", .{ .bool = i.trim_left });
            try o.set(a, "trimRight", .{ .bool = i.trim_right });
        },
        .@"for" => |f| {
            try o.set(a, "type", .{ .string = "for" });
            try o.set(a, "iterator", .{ .string = f.iterator });
            try o.set(a, "iterable", try exprToValue(a, f.iterable));
            try o.set(a, "body", try nodesToValue(a, f.body));
            try o.set(a, "trimLeft", .{ .bool = f.trim_left });
            try o.set(a, "trimRight", .{ .bool = f.trim_right });
        },
        .set => |s| {
            try o.set(a, "type", .{ .string = "set" });
            try o.set(a, "variable", .{ .string = s.variable });
            try o.set(a, "value", try exprToValue(a, s.value));
            try o.set(a, "trimLeft", .{ .bool = s.trim_left });
            try o.set(a, "trimRight", .{ .bool = s.trim_right });
        },
    }
    try setNum(o, a, "line", n.line);
    try setNum(o, a, "column", n.column);
    return .{ .object = o };
}

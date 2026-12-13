//! Syntax highlighting for fenced code: a small lexer, table-driven, that
//! sorts a block's text into a dozen kinds of token (comment, string,
//! keyword, function …) for an exporter to colour. It knows the shapes most
//! languages share (comments, strings, numbers, identifiers and calls) and,
//! per language, its comment and string forms and its words; markup, CSS,
//! diff and key-value files (YAML, TOML, JSON) have their own small passes.
//! Not a parser: good colouring of ordinary code, never an error (an
//! unknown language is plain text).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    comment,
    string,
    number,
    keyword,
    constant,
    type,
    function,
    meta,
    variable,
    tag,
    attr,
    inserted,
    deleted,

    /// The class an HTML exporter writes (`hl-` + this).
    pub fn short(k: Kind) []const u8 {
        return switch (k) {
            .comment => "c",
            .string => "s",
            .number => "n",
            .keyword => "k",
            .constant => "o",
            .type => "t",
            .function => "f",
            .meta => "m",
            .variable => "v",
            .tag => "g",
            .attr => "a",
            .inserted => "i",
            .deleted => "d",
        };
    }
};

pub const kinds = std.enums.values(Kind);

pub const Token = struct { kind: Kind, start: usize, end: usize };

/// A piece of the text: a token's, or the plain text between (`kind` null).
pub const Piece = struct { kind: ?Kind, text: []const u8 };

/// The text cut into pieces by `toks` (in order, not overlapping).
pub fn pieces(a: Allocator, src: []const u8, toks: []const Token) ![]const Piece {
    var out: std.ArrayList(Piece) = .empty;
    var at: usize = 0;
    for (toks) |t| {
        if (t.start > at) try out.append(a, .{ .kind = null, .text = src[at..t.start] });
        try out.append(a, .{ .kind = t.kind, .text = src[t.start..t.end] });
        at = t.end;
    }
    if (at < src.len) try out.append(a, .{ .kind = null, .text = src[at..] });
    return out.items;
}

/// The tokens of `src` in language `lang` (a fence's info word, any case:
/// `py`, `TypeScript`, `sh` …), or null for a language it doesn't know.
pub fn tokens(a: Allocator, lang: []const u8, src: []const u8) !?[]const Token {
    const l = find(lang) orelse return null;
    var lx: Lexer = .{ .a = a, .src = src, .l = l };
    switch (l.mode) {
        .code => try lx.code(),
        .markup => try lx.markup(),
        .css => try lx.css(),
        .diff => try lx.diff(),
    }
    return lx.out.items;
}

pub fn known(lang: []const u8) bool {
    return find(lang) != null;
}

fn find(lang: []const u8) ?*const Lang {
    var buf: [24]u8 = undefined;
    if (lang.len == 0 or lang.len > buf.len) return null;
    const low = std.ascii.lowerString(&buf, lang);
    for (&langs) |*l| for (l.names) |n| if (std.mem.eql(u8, n, low)) return l;
    return null;
}

// ============================================================ languages

const Mode = enum { code, markup, css, diff };

const Lang = struct {
    names: []const []const u8,
    mode: Mode = .code,
    line_comments: []const []const u8 = &.{},
    block_comment: ?[2][]const u8 = null,
    /// Quote characters that open a string.
    quotes: []const u8 = "\"'",
    /// `"""…"""` and `'''…'''` (Python, Kotlin, Swift …).
    triple: bool = false,
    /// A `#` comment only where a word could start (shell: `a#b` is a word).
    hash_needs_space: bool = false,
    keywords: []const []const u8 = &.{},
    constants: []const []const u8 = &.{},
    types: []const []const u8 = &.{},
    /// Words in any case (SQL, Dockerfile).
    nocase: bool = false,
    /// `Name` is a type, `NAME` a constant.
    caps: bool = true,
    /// `$name`, `${…}`, `$1` are variables (shell, PHP, Makefile).
    dollar: bool = false,
    /// `@name` is meta (decorators, annotations, Zig's builtins).
    at_meta: bool = false,
    /// `#…` at a line's start is meta (C's preprocessor); `#[…]` (Rust's attributes).
    hash_meta: bool = false,
    /// `name:` (YAML, JSON) or `name =` (TOML, INI) at a line's start is a key.
    keys: enum { none, colon, equals } = .none,
    /// Keys only where a line (or a `- ` item) starts (YAML: `url: https://…` has one key).
    keys_at_start: bool = false,
    /// `[section]` lines (TOML, INI).
    sections: bool = false,
    /// `name!(…)` is a macro (Rust).
    bang_macros: bool = false,
    /// Identifiers may hold `-` (CSS, Lisp) or `$` (JS).
    ident_extra: []const u8 = "",
};

const c_kw = [_][]const u8{ "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern", "for", "goto", "if", "inline", "register", "restrict", "return", "sizeof", "static", "struct", "switch", "typedef", "union", "volatile", "while" };
const c_types = [_][]const u8{ "void", "char", "short", "int", "long", "float", "double", "signed", "unsigned", "bool", "size_t", "ssize_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "uintptr_t", "FILE" };
const cpp_kw = c_kw ++ [_][]const u8{ "class", "namespace", "template", "typename", "public", "private", "protected", "virtual", "override", "final", "new", "delete", "this", "using", "try", "catch", "throw", "noexcept", "constexpr", "consteval", "static_cast", "dynamic_cast", "reinterpret_cast", "const_cast", "operator", "friend", "explicit", "mutable", "co_await", "co_return", "co_yield", "concept", "requires", "decltype" };
const js_kw = [_][]const u8{ "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else", "export", "extends", "finally", "for", "from", "function", "if", "import", "in", "instanceof", "let", "new", "of", "return", "static", "super", "switch", "this", "throw", "try", "typeof", "var", "void", "while", "with", "yield", "get", "set", "as" };
const ts_kw = js_kw ++ [_][]const u8{ "interface", "type", "enum", "implements", "namespace", "declare", "abstract", "readonly", "private", "public", "protected", "keyof", "infer", "is", "satisfies", "module" };
const js_const = [_][]const u8{ "true", "false", "null", "undefined", "NaN", "Infinity" };
const ts_types = [_][]const u8{ "string", "number", "boolean", "any", "unknown", "never", "object", "symbol", "bigint", "void" };
const py_kw = [_][]const u8{ "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield", "match", "case" };
const py_const = [_][]const u8{ "True", "False", "None", "self", "cls" };
const py_types = [_][]const u8{ "int", "float", "str", "bool", "bytes", "list", "dict", "set", "tuple", "object", "type" };
const rust_kw = [_][]const u8{ "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "static", "struct", "super", "trait", "type", "unsafe", "use", "where", "while" };
const rust_const = [_][]const u8{ "true", "false", "self", "Self", "None", "Some", "Ok", "Err" };
const rust_types = [_][]const u8{ "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128", "usize", "f32", "f64", "bool", "char", "str", "String", "Vec", "Option", "Result", "Box" };
const go_kw = [_][]const u8{ "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var" };
const go_const = [_][]const u8{ "true", "false", "nil", "iota" };
const go_types = [_][]const u8{ "bool", "byte", "rune", "string", "error", "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "float32", "float64", "complex64", "complex128", "any" };
const zig_kw = [_][]const u8{ "addrspace", "align", "allowzero", "and", "anyframe", "asm", "break", "callconv", "catch", "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export", "extern", "fn", "for", "if", "inline", "noalias", "noinline", "nosuspend", "opaque", "or", "orelse", "packed", "pub", "resume", "return", "linksection", "struct", "suspend", "switch", "test", "threadlocal", "try", "union", "unreachable", "usingnamespace", "var", "volatile", "while" };
const zig_const = [_][]const u8{ "true", "false", "null", "undefined" };
const zig_types = [_][]const u8{ "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128", "usize", "f16", "f32", "f64", "f80", "f128", "bool", "void", "noreturn", "type", "anyerror", "anytype", "anyopaque", "comptime_int", "comptime_float", "c_int", "c_uint", "c_long", "c_char" };
const java_kw = [_][]const u8{ "abstract", "assert", "break", "case", "catch", "class", "const", "continue", "default", "do", "else", "enum", "extends", "final", "finally", "for", "goto", "if", "implements", "import", "instanceof", "interface", "native", "new", "package", "private", "protected", "public", "return", "static", "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try", "volatile", "while", "var", "record", "yield", "sealed", "permits" };
const java_types = [_][]const u8{ "boolean", "byte", "char", "short", "int", "long", "float", "double", "void", "String" };
const kt_kw = [_][]const u8{ "as", "break", "class", "continue", "do", "else", "for", "fun", "if", "in", "interface", "is", "object", "package", "return", "super", "this", "throw", "try", "typealias", "val", "var", "when", "while", "by", "catch", "constructor", "companion", "data", "enum", "final", "finally", "import", "init", "internal", "open", "override", "private", "protected", "public", "sealed", "suspend", "inline", "lateinit" };
const swift_kw = [_][]const u8{ "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout", "internal", "let", "open", "operator", "private", "protocol", "public", "static", "struct", "subscript", "typealias", "var", "break", "case", "continue", "default", "defer", "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return", "switch", "where", "while", "as", "catch", "is", "rethrows", "throw", "throws", "try", "async", "await", "some", "any", "self", "Self", "mutating", "override", "final", "lazy", "weak" };
const cs_kw = [_][]const u8{ "abstract", "as", "base", "break", "case", "catch", "checked", "class", "const", "continue", "default", "delegate", "do", "else", "enum", "event", "explicit", "extern", "finally", "fixed", "for", "foreach", "goto", "if", "implicit", "in", "interface", "internal", "is", "lock", "namespace", "new", "operator", "out", "override", "params", "private", "protected", "public", "readonly", "ref", "return", "sealed", "sizeof", "stackalloc", "static", "struct", "switch", "this", "throw", "try", "typeof", "unchecked", "unsafe", "using", "virtual", "volatile", "while", "var", "async", "await", "record", "get", "set", "init", "yield" };
const cs_types = [_][]const u8{ "bool", "byte", "sbyte", "char", "decimal", "double", "float", "int", "uint", "long", "ulong", "short", "ushort", "object", "string", "void", "dynamic" };
const rb_kw = [_][]const u8{ "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif", "end", "ensure", "for", "if", "in", "module", "next", "not", "or", "redo", "rescue", "retry", "return", "super", "then", "undef", "unless", "until", "when", "while", "yield", "require", "attr_accessor", "attr_reader", "puts" };
const rb_const = [_][]const u8{ "true", "false", "nil", "self" };
const sh_kw = [_][]const u8{ "if", "then", "else", "elif", "fi", "case", "esac", "for", "while", "until", "do", "done", "in", "function", "select", "return", "exit", "local", "export", "readonly", "declare", "set", "unset", "shift", "source", "alias", "time", "trap", "eval", "exec" };
const sh_builtins = [_][]const u8{ "echo", "printf", "cd", "ls", "cat", "grep", "sed", "awk", "test", "read", "pwd", "mkdir", "rm", "cp", "mv", "curl", "git", "npm", "pip", "python", "node", "make", "sudo", "brew", "zig", "cargo", "go", "docker", "kubectl", "find", "xargs", "chmod", "touch", "tar", "ssh" };
const sql_kw = [_][]const u8{ "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete", "create", "table", "drop", "alter", "add", "index", "view", "join", "inner", "left", "right", "outer", "full", "cross", "on", "as", "group", "by", "order", "having", "limit", "offset", "union", "all", "distinct", "case", "when", "then", "else", "end", "in", "is", "like", "between", "exists", "primary", "key", "foreign", "references", "default", "unique", "check", "with", "returning", "asc", "desc", "begin", "commit", "rollback", "transaction", "if", "replace", "over", "partition", "window", "using", "cascade", "constraint", "grant", "revoke" };
const sql_const = [_][]const u8{ "null", "true", "false" };
const sql_types = [_][]const u8{ "int", "integer", "bigint", "smallint", "serial", "bigserial", "text", "varchar", "char", "boolean", "bool", "date", "timestamp", "timestamptz", "time", "interval", "numeric", "decimal", "real", "float", "double", "json", "jsonb", "uuid", "bytea", "blob" };
const lua_kw = [_][]const u8{ "and", "break", "do", "else", "elseif", "end", "for", "function", "goto", "if", "in", "local", "not", "or", "repeat", "return", "then", "until", "while" };
const lua_const = [_][]const u8{ "true", "false", "nil", "self" };
const php_kw = [_][]const u8{ "abstract", "and", "array", "as", "break", "case", "catch", "class", "clone", "const", "continue", "declare", "default", "do", "echo", "else", "elseif", "empty", "enddeclare", "endfor", "endforeach", "endif", "endswitch", "endwhile", "extends", "final", "finally", "fn", "for", "foreach", "function", "global", "if", "implements", "include", "instanceof", "interface", "isset", "list", "match", "namespace", "new", "or", "print", "private", "protected", "public", "require", "return", "static", "switch", "throw", "trait", "try", "unset", "use", "var", "while", "yield" };
const r_kw = [_][]const u8{ "if", "else", "repeat", "while", "function", "for", "in", "next", "break", "return", "library", "require" };
const r_const = [_][]const u8{ "TRUE", "FALSE", "NULL", "NA", "Inf", "NaN", "T", "F" };
const docker_kw = [_][]const u8{ "from", "run", "cmd", "label", "expose", "env", "add", "copy", "entrypoint", "volume", "user", "workdir", "arg", "onbuild", "stopsignal", "healthcheck", "shell", "as" };
const make_kw = [_][]const u8{ "ifeq", "ifneq", "ifdef", "ifndef", "else", "endif", "include", "define", "endef", "export", "override", ".PHONY" };
const yaml_const = [_][]const u8{ "true", "false", "null", "yes", "no", "on", "off", "~" };
const json_const = [_][]const u8{ "true", "false", "null" };
const hs_kw = [_][]const u8{ "case", "class", "data", "default", "deriving", "do", "else", "if", "import", "in", "infix", "infixl", "infixr", "instance", "let", "module", "newtype", "of", "then", "type", "where", "qualified", "as", "hiding" };
const ex_kw = [_][]const u8{ "def", "defp", "defmodule", "defstruct", "defmacro", "do", "end", "fn", "if", "else", "unless", "case", "cond", "with", "when", "and", "or", "not", "in", "import", "alias", "require", "use", "raise", "rescue", "try", "receive", "after" };
const ex_const = [_][]const u8{ "true", "false", "nil" };
const scala_kw = [_][]const u8{ "abstract", "case", "catch", "class", "def", "do", "else", "extends", "final", "finally", "for", "forSome", "if", "implicit", "import", "lazy", "match", "new", "object", "override", "package", "private", "protected", "return", "sealed", "super", "this", "throw", "trait", "try", "type", "val", "var", "while", "with", "yield", "given", "using", "enum", "then" };
const dart_kw = [_][]const u8{ "abstract", "as", "assert", "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "do", "else", "enum", "export", "extends", "extension", "external", "factory", "final", "finally", "for", "get", "if", "implements", "import", "in", "is", "late", "library", "mixin", "new", "on", "part", "required", "rethrow", "return", "set", "static", "super", "switch", "this", "throw", "try", "typedef", "var", "void", "while", "with", "yield" };
const jl_kw = [_][]const u8{ "begin", "break", "catch", "const", "continue", "do", "else", "elseif", "end", "export", "finally", "for", "function", "global", "if", "import", "let", "local", "macro", "module", "quote", "return", "struct", "try", "using", "while", "mutable", "abstract", "where", "in" };

const langs = [_]Lang{
    .{ .names = &.{ "c", "h" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .keywords = &c_kw, .constants = &.{ "NULL", "true", "false" }, .types = &c_types, .hash_meta = true },
    .{ .names = &.{ "cpp", "c++", "cc", "cxx", "hpp", "hh", "hxx", "objc", "objective-c", "cuda", "cu" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .keywords = &cpp_kw, .constants = &.{ "nullptr", "NULL", "true", "false" }, .types = &(c_types ++ [_][]const u8{ "std", "string", "vector", "auto" }), .hash_meta = true },
    .{ .names = &.{ "javascript", "js", "jsx", "mjs", "cjs", "node" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .quotes = "\"'`", .keywords = &js_kw, .constants = &js_const, .ident_extra = "$", .at_meta = true },
    .{ .names = &.{ "typescript", "ts", "tsx", "mts", "cts" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .quotes = "\"'`", .keywords = &ts_kw, .constants = &js_const, .types = &ts_types, .ident_extra = "$", .at_meta = true },
    .{ .names = &.{ "python", "py", "python3", "py3", "pyi", "ipython", "sage" }, .line_comments = &.{"#"}, .triple = true, .keywords = &py_kw, .constants = &py_const, .types = &py_types, .at_meta = true },
    .{ .names = &.{ "rust", "rs" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .quotes = "\"", .keywords = &rust_kw, .constants = &rust_const, .types = &rust_types, .hash_meta = true, .bang_macros = true },
    .{ .names = &.{ "go", "golang" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .quotes = "\"'`", .keywords = &go_kw, .constants = &go_const, .types = &go_types },
    .{ .names = &.{"zig"}, .line_comments = &.{"//"}, .keywords = &zig_kw, .constants = &zig_const, .types = &zig_types, .at_meta = true },
    .{ .names = &.{"java"}, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .keywords = &java_kw, .constants = &.{ "true", "false", "null" }, .types = &java_types, .at_meta = true },
    .{ .names = &.{ "kotlin", "kt", "kts" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .triple = true, .keywords = &kt_kw, .constants = &.{ "true", "false", "null", "this" }, .at_meta = true, .dollar = true },
    .{ .names = &.{"swift"}, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .quotes = "\"", .triple = true, .keywords = &swift_kw, .constants = &.{ "true", "false", "nil" }, .at_meta = true },
    .{ .names = &.{ "csharp", "cs", "c#" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .keywords = &cs_kw, .constants = &.{ "true", "false", "null" }, .types = &cs_types, .hash_meta = true },
    .{ .names = &.{"scala"}, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .triple = true, .keywords = &scala_kw, .constants = &.{ "true", "false", "null" }, .at_meta = true },
    .{ .names = &.{"dart"}, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .triple = true, .keywords = &dart_kw, .constants = &.{ "true", "false", "null" }, .at_meta = true },
    .{ .names = &.{ "ruby", "rb", "gemfile", "rake" }, .line_comments = &.{"#"}, .keywords = &rb_kw, .constants = &rb_const },
    .{ .names = &.{ "php", "php8" }, .line_comments = &.{ "//", "#" }, .block_comment = .{ "/*", "*/" }, .keywords = &php_kw, .constants = &.{ "true", "false", "null", "TRUE", "FALSE", "NULL" }, .nocase = false, .dollar = true },
    .{ .names = &.{ "lua", "luau" }, .line_comments = &.{"--"}, .block_comment = .{ "--[[", "]]" }, .keywords = &lua_kw, .constants = &lua_const },
    .{ .names = &.{ "r", "rscript" }, .line_comments = &.{"#"}, .keywords = &r_kw, .constants = &r_const, .caps = false },
    .{ .names = &.{ "julia", "jl" }, .line_comments = &.{"#"}, .block_comment = .{ "#=", "=#" }, .triple = true, .keywords = &jl_kw, .constants = &.{ "true", "false", "nothing", "missing" }, .at_meta = true },
    .{ .names = &.{ "haskell", "hs" }, .line_comments = &.{"--"}, .block_comment = .{ "{-", "-}" }, .quotes = "\"", .keywords = &hs_kw, .constants = &.{ "True", "False", "Nothing", "Just" } },
    .{ .names = &.{ "elixir", "ex", "exs" }, .line_comments = &.{"#"}, .triple = true, .keywords = &ex_kw, .constants = &ex_const, .at_meta = true },
    .{ .names = &.{ "bash", "sh", "shell", "zsh", "fish", "ksh", "console", "shellsession", "terminal" }, .line_comments = &.{"#"}, .hash_needs_space = true, .keywords = &sh_kw, .types = &sh_builtins, .caps = false, .dollar = true, .ident_extra = "-" },
    .{ .names = &.{ "powershell", "ps1", "pwsh" }, .line_comments = &.{"#"}, .block_comment = .{ "<#", "#>" }, .keywords = &.{ "if", "else", "elseif", "foreach", "for", "while", "do", "switch", "function", "param", "return", "try", "catch", "finally", "throw", "begin", "process", "end" }, .constants = &.{ "$true", "$false", "$null" }, .nocase = true, .dollar = true, .ident_extra = "-" },
    .{ .names = &.{ "sql", "psql", "postgresql", "postgres", "mysql", "sqlite", "plsql", "tsql" }, .line_comments = &.{"--"}, .block_comment = .{ "/*", "*/" }, .keywords = &sql_kw, .constants = &sql_const, .types = &sql_types, .nocase = true, .caps = false },
    .{ .names = &.{ "dockerfile", "docker", "containerfile" }, .line_comments = &.{"#"}, .keywords = &docker_kw, .nocase = true, .caps = false, .dollar = true },
    .{ .names = &.{ "makefile", "make", "mk" }, .line_comments = &.{"#"}, .keywords = &make_kw, .caps = false, .dollar = true },
    .{ .names = &.{ "json", "jsonc", "json5", "jsonl", "geojson", "ipynb" }, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" }, .quotes = "\"", .constants = &json_const, .caps = false, .keys = .colon },
    .{ .names = &.{ "yaml", "yml" }, .line_comments = &.{"#"}, .hash_needs_space = true, .constants = &yaml_const, .caps = false, .keys = .colon, .keys_at_start = true, .ident_extra = "-" },
    .{ .names = &.{ "toml", "ini", "cfg", "conf", "properties", "env", "dotenv" }, .line_comments = &.{ "#", ";" }, .triple = true, .constants = &json_const, .caps = false, .keys = .equals, .sections = true, .ident_extra = "-" },
    .{ .names = &.{ "html", "xml", "svg", "xhtml", "vue", "svelte", "plist", "xsl", "rss", "atom", "jsx-html" }, .mode = .markup },
    .{ .names = &.{ "css", "scss", "sass", "less", "postcss" }, .mode = .css, .line_comments = &.{"//"}, .block_comment = .{ "/*", "*/" } },
    .{ .names = &.{ "diff", "patch", "udiff" }, .mode = .diff },
};

// ================================================================ lexer

const Lexer = struct {
    a: Allocator,
    src: []const u8,
    l: *const Lang,
    out: std.ArrayList(Token) = .empty,
    i: usize = 0,

    fn emit(lx: *Lexer, kind: Kind, start: usize, end: usize) !void {
        if (end > start) try lx.out.append(lx.a, .{ .kind = kind, .start = start, .end = end });
    }

    fn at(lx: *const Lexer, s: []const u8) bool {
        return std.mem.startsWith(u8, lx.src[lx.i..], s);
    }

    fn lineStart(lx: *const Lexer, k: usize) bool {
        var j = k;
        while (j > 0) {
            j -= 1;
            const c = lx.src[j];
            if (c == '\n') return true;
            if (c != ' ' and c != '\t') return false;
        }
        return true;
    }

    fn toEol(lx: *const Lexer, k: usize) usize {
        return std.mem.indexOfScalarPos(u8, lx.src, k, '\n') orelse lx.src.len;
    }

    fn identChar(lx: *const Lexer, c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80 or std.mem.indexOfScalar(u8, lx.l.ident_extra, c) != null;
    }

    fn word(lx: *const Lexer, list: []const []const u8, w: []const u8) bool {
        for (list) |k| if (if (lx.l.nocase) std.ascii.eqlIgnoreCase(k, w) else std.mem.eql(u8, k, w)) return true;
        return false;
    }

    /// A string from `lx.i` (at its quote); returns its end.
    fn string(lx: *Lexer) usize {
        const s = lx.src;
        const q = s[lx.i];
        if (lx.l.triple and lx.i + 2 < s.len and s[lx.i + 1] == q and s[lx.i + 2] == q) {
            const close = [3]u8{ q, q, q };
            const e = std.mem.indexOfPos(u8, s, lx.i + 3, &close) orelse return s.len;
            return e + 3;
        }
        var j = lx.i + 1;
        while (j < s.len) : (j += 1) {
            const c = s[j];
            if (c == '\\') {
                j += 1;
                continue;
            }
            if (c == q) return j + 1;
            // an unclosed ordinary string stops at the line's end
            if (c == '\n' and q != '`') return j;
        }
        return s.len;
    }

    fn number(lx: *const Lexer) usize {
        const s = lx.src;
        var j = lx.i;
        while (j < s.len) : (j += 1) {
            const c = s[j];
            if (std.ascii.isAlphanumeric(c) or c == '_') continue;
            if (c == '.' and j + 1 < s.len and std.ascii.isDigit(s[j + 1])) continue;
            if ((c == '+' or c == '-') and j > lx.i and (s[j - 1] == 'e' or s[j - 1] == 'E') and !(j > lx.i + 1 and (s[lx.i + 1] == 'x' or s[lx.i + 1] == 'X'))) continue;
            break;
        }
        return j;
    }

    fn comment(lx: *Lexer) !bool {
        const l = lx.l;
        if (l.block_comment) |bc| if (lx.at(bc[0])) {
            const e = if (std.mem.indexOfPos(u8, lx.src, lx.i + bc[0].len, bc[1])) |x| x + bc[1].len else lx.src.len;
            try lx.emit(.comment, lx.i, e);
            lx.i = e;
            return true;
        };
        for (l.line_comments) |m| if (lx.at(m)) {
            if (l.hash_needs_space and m[0] == '#' and lx.i > 0 and !std.ascii.isWhitespace(lx.src[lx.i - 1])) return false;
            const e = lx.toEol(lx.i);
            try lx.emit(.comment, lx.i, e);
            lx.i = e;
            return true;
        };
        return false;
    }

    fn code(lx: *Lexer) !void {
        const s = lx.src;
        const l = lx.l;
        while (lx.i < s.len) {
            const c = s[lx.i];
            const start = lx.i;
            if (try lx.comment()) continue;
            if (l.hash_meta and c == '#' and (lx.lineStart(lx.i) or (lx.i + 1 < s.len and (s[lx.i + 1] == '[' or s[lx.i + 1] == '!')))) {
                const e = if (lx.i + 1 < s.len and s[lx.i + 1] == '[') (if (std.mem.indexOfScalarPos(u8, s, lx.i, ']')) |x| x + 1 else lx.toEol(lx.i)) else lx.toEol(lx.i);
                try lx.emit(.meta, lx.i, e);
                lx.i = e;
                continue;
            }
            if (l.sections and c == '[' and lx.lineStart(lx.i)) {
                const e = lx.toEol(lx.i);
                const close = std.mem.lastIndexOfScalar(u8, s[lx.i..e], ']');
                const end = if (close) |x| lx.i + x + 1 else e;
                try lx.emit(.tag, lx.i, end);
                lx.i = end;
                continue;
            }
            if (std.mem.indexOfScalar(u8, l.quotes, c) != null) {
                // `it's` in a shell word isn't a string; a Rust lifetime `'a` isn't either
                const e = lx.string();
                const key = l.keys == .colon and lx.followedBy(e, ':') and lx.keyStart(start);
                try lx.emit(if (key) .attr else .string, start, e);
                lx.i = e;
                continue;
            }
            if (l.dollar and c == '$' and lx.i + 1 < s.len) {
                var e = lx.i + 1;
                if (s[e] == '{' or s[e] == '(') {
                    const close: u8 = if (s[e] == '{') '}' else ')';
                    e = if (std.mem.indexOfScalarPos(u8, s, e, close)) |x| x + 1 else lx.toEol(e);
                } else {
                    while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '_')) e += 1;
                    if (e == lx.i + 1 and e < s.len and std.mem.indexOfScalar(u8, "@*#?$!-", s[e]) != null) e += 1;
                }
                if (e > lx.i + 1) {
                    try lx.emit(.variable, start, e);
                    lx.i = e;
                    continue;
                }
            }
            if (l.at_meta and c == '@' and lx.i + 1 < s.len and (std.ascii.isAlphabetic(s[lx.i + 1]) or s[lx.i + 1] == '_')) {
                var e = lx.i + 1;
                while (e < s.len and (lx.identChar(s[e]) or s[e] == '.')) e += 1;
                try lx.emit(.meta, start, e);
                lx.i = e;
                continue;
            }
            const prev_ident = lx.i > 0 and lx.identChar(s[lx.i - 1]);
            if (!prev_ident and (std.ascii.isDigit(c) or (c == '.' and lx.i + 1 < s.len and std.ascii.isDigit(s[lx.i + 1])))) {
                const e = lx.number();
                try lx.emit(.number, start, e);
                lx.i = e;
                continue;
            }
            if (std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80 or (c == '$' and std.mem.indexOfScalar(u8, l.ident_extra, '$') != null)) {
                var e = lx.i + 1;
                while (e < s.len and lx.identChar(s[e])) e += 1;
                // a trailing `-` belongs to the operator after it
                while (e > lx.i + 1 and s[e - 1] == '-') e -= 1;
                const w = s[lx.i..e];
                // Python's string prefixes: f"…", r'…', b"…"
                if (e < s.len and std.mem.indexOfScalar(u8, l.quotes, s[e]) != null and w.len <= 2 and l.triple and isPrefix(w)) {
                    lx.i = e;
                    const se = lx.string();
                    try lx.emit(.string, start, se);
                    lx.i = se;
                    continue;
                }
                if (l.bang_macros and e < s.len and s[e] == '!' and !lx.word(l.keywords, w)) {
                    try lx.emit(.meta, start, e + 1);
                    lx.i = e + 1;
                    continue;
                }
                if (lx.classify(w, e)) |k| try lx.emit(k, start, e);
                lx.i = e;
                continue;
            }
            lx.i += if (c >= 0x80) utf8Len(c) else 1;
        }
    }

    /// A key may start at `k`: anywhere, or (`keys_at_start`) where a line or a `- ` item starts.
    fn keyStart(lx: *const Lexer, k: usize) bool {
        if (!lx.l.keys_at_start) return true;
        var j = k;
        while (j > 0 and (lx.src[j - 1] == ' ' or lx.src[j - 1] == '\t')) j -= 1;
        if (j > 0 and lx.src[j - 1] == '-') j -= 1;
        return lx.lineStart(j);
    }

    /// After `e` (spaces skipped) comes `c`.
    fn followedBy(lx: *const Lexer, e: usize, c: u8) bool {
        var j = e;
        while (j < lx.src.len and (lx.src[j] == ' ' or lx.src[j] == '\t')) j += 1;
        return j < lx.src.len and lx.src[j] == c;
    }

    /// A word's kind, or null for a plain one (a variable's name, say).
    fn classify(lx: *Lexer, w: []const u8, e: usize) ?Kind {
        const l = lx.l;
        const s = lx.src;
        if (l.keys == .colon and lx.followedBy(e, ':') and !(e + 1 < s.len and s[e] == ':' and s[e + 1] == ':') and lx.keyStart(e - w.len)) return .attr;
        if (l.keys == .equals and lx.lineStart(e - w.len) and lx.followedBy(e, '=')) return .attr;
        if (lx.word(l.keywords, w)) return .keyword;
        if (lx.word(l.constants, w)) return .constant;
        if (lx.word(l.types, w)) return .type;
        if (e < s.len and s[e] == '(') return .function;
        if (l.caps and std.ascii.isUpper(w[0])) {
            // `Name` and `T` are types, `MAX_LEN` a constant
            if (w.len == 1) return .type;
            for (w) |ch| if (std.ascii.isLower(ch)) return .type;
            return .constant;
        }
        return null;
    }

    fn markup(lx: *Lexer) !void {
        const s = lx.src;
        while (lx.i < s.len) {
            if (lx.at("<!--")) {
                const e = if (std.mem.indexOfPos(u8, s, lx.i + 4, "-->")) |x| x + 3 else s.len;
                try lx.emit(.comment, lx.i, e);
                lx.i = e;
                continue;
            }
            if (lx.at("<![CDATA[")) {
                const e = if (std.mem.indexOfPos(u8, s, lx.i, "]]>")) |x| x + 3 else s.len;
                try lx.emit(.string, lx.i, e);
                lx.i = e;
                continue;
            }
            if (s[lx.i] == '&') {
                const e = std.mem.indexOfScalarPos(u8, s, lx.i, ';');
                if (e != null and e.? - lx.i < 12) {
                    try lx.emit(.constant, lx.i, e.? + 1);
                    lx.i = e.? + 1;
                    continue;
                }
            }
            if (s[lx.i] == '<' and lx.i + 1 < s.len and (std.ascii.isAlphabetic(s[lx.i + 1]) or s[lx.i + 1] == '/' or s[lx.i + 1] == '!' or s[lx.i + 1] == '?')) {
                const start = lx.i;
                var j = lx.i + 1;
                if (s[j] == '/' or s[j] == '!' or s[j] == '?') j += 1;
                while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '-' or s[j] == ':' or s[j] == '_' or s[j] == '.')) j += 1;
                try lx.emit(if (s[lx.i + 1] == '!' or s[lx.i + 1] == '?') .meta else .tag, start, j);
                // attributes up to the tag's end
                while (j < s.len and s[j] != '>') {
                    const c = s[j];
                    if (c == '"' or c == '\'') {
                        const e = std.mem.indexOfScalarPos(u8, s, j + 1, c) orelse s.len - 1;
                        try lx.emit(.string, j, e + 1);
                        j = e + 1;
                    } else if (std.ascii.isAlphabetic(c) or c == '@' or c == ':' or c == '_') {
                        var e = j + 1;
                        while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '-' or s[e] == ':' or s[e] == '_' or s[e] == '.')) e += 1;
                        try lx.emit(.attr, j, e);
                        j = e;
                    } else j += 1;
                }
                if (j < s.len) {
                    const close_start = if (j > 0 and s[j - 1] == '/') j - 1 else j;
                    try lx.emit(.tag, close_start, j + 1);
                    j += 1;
                }
                lx.i = j;
                continue;
            }
            lx.i += 1;
        }
    }

    fn css(lx: *Lexer) !void {
        const s = lx.src;
        var depth: usize = 0;
        while (lx.i < s.len) {
            const c = s[lx.i];
            const start = lx.i;
            if (try lx.comment()) continue;
            if (c == '{') depth += 1;
            if (c == '}' and depth > 0) depth -= 1;
            if (c == '"' or c == '\'') {
                const e = lx.string();
                try lx.emit(.string, start, e);
                lx.i = e;
                continue;
            }
            if (c == '@') {
                var e = lx.i + 1;
                while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '-')) e += 1;
                try lx.emit(.keyword, start, e);
                lx.i = e;
                continue;
            }
            if (c == '!' and lx.at("!important")) {
                try lx.emit(.keyword, start, start + 10);
                lx.i += 10;
                continue;
            }
            if (c == '#' and depth > 0) {
                var e = lx.i + 1;
                while (e < s.len and std.ascii.isHex(s[e])) e += 1;
                try lx.emit(.number, start, e);
                lx.i = e;
                continue;
            }
            const prev_ident = lx.i > 0 and (std.ascii.isAlphanumeric(s[lx.i - 1]) or s[lx.i - 1] == '-' or s[lx.i - 1] == '_');
            if (!prev_ident and (std.ascii.isDigit(c) or (c == '.' and depth > 0 and lx.i + 1 < s.len and std.ascii.isDigit(s[lx.i + 1])))) {
                var e = lx.i;
                while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '.' or s[e] == '%')) e += 1;
                try lx.emit(.number, start, e);
                lx.i = e;
                continue;
            }
            if (std.ascii.isAlphabetic(c) or c == '-' or c == '_' or ((c == '.' or c == '#' or c == ':') and depth == 0)) {
                var e = lx.i + 1;
                while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '-' or s[e] == '_')) e += 1;
                const w = s[lx.i..e];
                if (depth == 0) {
                    try lx.emit(if (c == ':') .meta else .tag, start, e);
                } else if (lx.followedBy(e, ':') and !std.mem.startsWith(u8, w, "--") or std.mem.startsWith(u8, w, "--")) {
                    try lx.emit(if (std.mem.startsWith(u8, w, "--")) .variable else .attr, start, e);
                } else if (e < s.len and s[e] == '(') {
                    try lx.emit(.function, start, e);
                }
                lx.i = e;
                continue;
            }
            lx.i += 1;
        }
    }

    fn diff(lx: *Lexer) !void {
        const s = lx.src;
        while (lx.i < s.len) {
            const e = lx.toEol(lx.i);
            const line = s[lx.i..e];
            const kind: ?Kind = if (std.mem.startsWith(u8, line, "+++") or std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "diff ") or std.mem.startsWith(u8, line, "index "))
                .meta
            else if (std.mem.startsWith(u8, line, "@@"))
                .function
            else if (line.len > 0 and line[0] == '+')
                .inserted
            else if (line.len > 0 and line[0] == '-')
                .deleted
            else
                null;
            if (kind) |k| try lx.emit(k, lx.i, e);
            lx.i = e + 1;
        }
    }
};

fn isPrefix(w: []const u8) bool {
    const ps = [_][]const u8{ "f", "r", "b", "u", "rb", "br", "fr", "rf", "F", "R", "B", "U" };
    for (ps) |p| if (std.mem.eql(u8, p, w)) return true;
    return false;
}

fn utf8Len(c: u8) usize {
    return std.unicode.utf8ByteSequenceLength(c) catch 1;
}

// ================================================================ tests

fn kindsOf(a: Allocator, lang: []const u8, src: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ((try tokens(a, lang, src)).?) |t| try out.print(a, "{s}:{s} ", .{ t.kind.short(), src[t.start..t.end] });
    return out.items;
}

test "highlight: python" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "m:@cache k:def f:fib t:int k:return k:if n:2 c:# small o:None s:f\"x{n}\" ",
        try kindsOf(a, "py", "@cache\ndef fib(n: int):\n    return n if n < 2 # small\nNone; f\"x{n}\""),
    );
}

test "highlight: c-family, shell, json, diff, html" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("m:#include <stdio.h> t:int f:main c:/* hi */ f:printf s:\"%d\\n\" n:0x1F ", try kindsOf(a, "c", "#include <stdio.h>\nint main() { /* hi */ printf(\"%d\\n\", 0x1F); }"));
    try std.testing.expectEqualStrings("t:echo s:\"$HOME\" v:$PATH c:# done ", try kindsOf(a, "bash", "echo \"$HOME\" $PATH a#b # done"));
    try std.testing.expectEqualStrings("a:\"name\" s:\"zmd\" a:\"n\" n:1.5e3 a:\"ok\" o:true ", try kindsOf(a, "json", "{\"name\": \"zmd\", \"n\": 1.5e3, \"ok\": true}"));
    try std.testing.expectEqualStrings("m:--- a f:@@ -1 +1 @@ d:-old i:+new ", try kindsOf(a, "diff", "--- a\n@@ -1 +1 @@\n-old\n+new\n same"));
    try std.testing.expectEqualStrings("g:<a a:href s:\"x\" g:> g:</a g:> ", try kindsOf(a, "html", "<a href=\"x\">link</a>"));
    try std.testing.expect((try tokens(a, "brainfuck", "+++")) == null);
}

test "highlight: rust, sql in any case, yaml keys, toml sections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("m:#[derive(Debug)] k:struct t:P k:fn f:new o:Self m:println! s:\"{}\" ", try kindsOf(a, "rust", "#[derive(Debug)]\nstruct P;\nfn new() -> Self { println!(\"{}\", x) }"));
    try std.testing.expectEqualStrings("k:SELECT k:from k:WHERE n:1 ", try kindsOf(a, "sql", "SELECT a from Users WHERE id = 1"));
    try std.testing.expectEqualStrings("a:name s:\"x\" a:list o:true c:# end a:url a:id n:1 ", try kindsOf(a, "yaml", "name: \"x\"\nlist:\n  - true # end\nurl: https://x.org\n- id: 1"));
    try std.testing.expectEqualStrings("g:[tool.zmd] a:version s:\"1\" ", try kindsOf(a, "toml", "[tool.zmd]\nversion = \"1\""));
}

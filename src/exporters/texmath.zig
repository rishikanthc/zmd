//! TeX math to presentation MathML (EPUB 3) and Office Math Markup (DOCX).
//!
//! Self-contained (imports only `std`, no I/O). A snippet is parsed into a
//! small AST, then rendered by one of two writers. Covered: letters, numbers
//! (`0.94` is one number), Greek, a table of operators/relations/arrows,
//! sub/superscripts and primes, \frac \binom \sqrt[n], styled letters
//! (\mathrm \mathbf \mathit \mathsf \mathtt \mathcal \mathbb \mathfrak and
//! \rm-style switches), \text-family, \operatorname(*), function names
//! (\sin \log ...) and limit-type ones (\max_{x} → under-script), large
//! operators (\sum \int ...), accents, \overline \underline, \overbrace
//! \underbrace with labels, \overset \underset \stackrel, \left..\middle..
//! \right, the \big family, matrix-like environments (matrix, p/b/B/v/Vmatrix,
//! cases, aligned, align*, array, gathered, split ...), spacing commands, and
//! escaped characters. Never fails on odd input: unknown commands become
//! their name as upright text and unbalanced braces are tolerated; only
//! allocation errors propagate.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const eql = std.mem.eql;

/// `<math …><mrow>…</mrow></math>`, well-formed XML, UTF-8.
pub fn toMathml(a: Allocator, tex: []const u8, display: bool) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const src = try clean(arena.allocator(), tex);
    var p: P = .{ .a = arena.allocator(), .s = src };
    const root = try p.seq(0);
    var o: Out = .{ .a = a };
    errdefer o.buf.deinit(a);
    try o.raw("<math xmlns=\"http://www.w3.org/1998/Math/MathML\" display=\"");
    try o.raw(if (display) "block\" displaystyle=\"true\"" else "inline\"");
    try o.raw(" alttext=\"");
    try o.esc(std.mem.trim(u8, src, " "));
    try o.raw("\"><mrow>");
    var m: Ml = .{ .o = &o, .display = display };
    try m.list(root);
    try o.raw("</mrow></math>");
    return o.buf.toOwnedSlice(a);
}

/// `<m:oMath>…</m:oMath>`, wrapped in `<m:oMathPara>` for display math. The
/// `m` prefix must be declared by the caller's root element.
pub fn toOmml(a: Allocator, tex: []const u8, display: bool) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const src = try clean(arena.allocator(), tex);
    var p: P = .{ .a = arena.allocator(), .s = src };
    const root = try p.seq(0);
    var o: Out = .{ .a = a };
    errdefer o.buf.deinit(a);
    if (display) try o.raw("<m:oMathPara>");
    try o.raw("<m:oMath>");
    var w: Om = .{ .o = &o };
    try w.list(root);
    try o.raw("</m:oMath>");
    if (display) try o.raw("</m:oMathPara>");
    return o.buf.toOwnedSlice(a);
}

/// Control characters become spaces (XML forbids them); invalid UTF-8 bytes '?'.
fn clean(a: Allocator, s: []const u8) Error![]const u8 {
    const valid = std.unicode.utf8ValidateSlice(s);
    const out = try a.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = if (c < 0x20 or c == 0x7f) ' ' else if (c >= 0x80 and !valid) '?' else c;
    return out;
}

// ================================================================== AST

const Variant = enum { italic, normal, bold, it, sf, tt, cal, bb, frak };
const Cls = enum { id, up, op, bin, rel, open, close, punct, big, bigint };
const Space = enum { thin, med, thick, neg, quad, qquad, nbsp };
const Align = enum { center, left, rl };
const Tok = struct { t: []const u8, v: Variant = .italic };

const Node = union(enum) {
    seq: []const Node,
    ident: Tok,
    num: Tok,
    text: Tok,
    op: struct { t: []const u8, c: Cls = .op, size: u8 = 0, fence: bool = false },
    space: Space,
    frac: struct { num: *const Node, den: *const Node, bar: bool = true },
    sqrt: struct { index: ?*const Node, body: *const Node },
    script: struct { base: *const Node, sub: ?*const Node, sup: ?*const Node },
    bigop: struct { t: []const u8, int: bool, limits: ?bool = null, sub: ?*const Node = null, sup: ?*const Node = null },
    /// A limit-type function name (\max) before scripts turn it into a stack.
    limfn: []const u8,
    accent: struct { ml: []const u8, om: []const u8, body: *const Node, wide: bool },
    bar: struct { body: *const Node, top: bool },
    groupchr: struct { body: *const Node, over: bool },
    stack: struct { base: *const Node, over: ?*const Node = null, under: ?*const Node = null },
    delim: struct { open: []const u8, close: []const u8, body: []const Node },
    matrix: struct { rows: []const []const Node, open: []const u8, close: []const u8, al: Align },
};

// ================================================================== tables

/// Per class: "name char name char …".
const symbols = [_]struct { Cls, []const u8 }{
    .{ .id, "alpha α beta β gamma γ delta δ epsilon ϵ varepsilon ε zeta ζ eta η theta θ vartheta ϑ iota ι kappa κ lambda λ mu μ nu ν xi ξ omicron ο pi π varpi ϖ rho ρ varrho ϱ sigma σ varsigma ς tau τ upsilon υ phi ϕ varphi φ chi χ psi ψ omega ω" },
    .{ .up, "Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Upsilon Υ Phi Φ Psi Ψ Omega Ω" },
    .{ .id, "infty ∞ partial ∂ nabla ∇ ell ℓ hbar ℏ hslash ℏ Re ℜ Im ℑ aleph ℵ beth ℶ emptyset ∅ varnothing ∅ top ⊤ bot ⊥ imath ı jmath ȷ wp ℘ angle ∠ triangle △ Box □ dagger † ddagger ‡ S § clubsuit ♣ heartsuit ♡ spadesuit ♠ diamondsuit ♢ flat ♭ sharp ♯ natural ♮" },
    .{ .bin, "cdot ⋅ times × div ÷ pm ± mp ∓ ast ∗ star ⋆ circ ∘ bullet ∙ oplus ⊕ ominus ⊖ otimes ⊗ odot ⊙ oslash ⊘ cup ∪ cap ∩ wedge ∧ land ∧ vee ∨ lor ∨ setminus ∖ smallsetminus ∖ sqcup ⊔ sqcap ⊓ uplus ⊎ amalg ⨿ wr ≀ diamond ⋄ bigtriangleup △ bigtriangledown ▽ triangleleft ◃ triangleright ▹ bmod mod" },
    .{ .rel, "le ≤ leq ≤ ge ≥ geq ≥ ne ≠ neq ≠ leqslant ⩽ geqslant ⩾ ll ≪ gg ≫ approx ≈ sim ∼ simeq ≃ cong ≅ equiv ≡ propto ∝ in ∈ notin ∉ ni ∋ subset ⊂ subseteq ⊆ supset ⊃ supseteq ⊇ subsetneq ⊊ supsetneq ⊋ sqsubseteq ⊑ sqsupseteq ⊒ perp ⊥ parallel ∥ mid ∣ nmid ∤ to → rightarrow → leftarrow ← gets ← Rightarrow ⇒ Leftarrow ⇐ leftrightarrow ↔ Leftrightarrow ⇔ iff ⟺ implies ⟹ impliedby ⟸ mapsto ↦ longrightarrow ⟶ longleftarrow ⟵ longleftrightarrow ⟷ Longrightarrow ⟹ Longleftarrow ⟸ Longleftrightarrow ⟺ longmapsto ⟼ uparrow ↑ downarrow ↓ Uparrow ⇑ Downarrow ⇓ updownarrow ↕ hookrightarrow ↪ hookleftarrow ↩ nearrow ↗ searrow ↘ swarrow ↙ nwarrow ↖ rightleftharpoons ⇌ leftrightarrows ⇆ models ⊨ vdash ⊢ dashv ⊣ asymp ≍ doteq ≐ prec ≺ succ ≻ preceq ⪯ succeq ⪰ lesssim ≲ gtrsim ≳ coloneqq ≔ triangleq ≜ lt < gt > nleq ≰ ngeq ≱ approxeq ≊ bowtie ⋈" },
    .{ .op, "ldots … cdots ⋯ dots … dotsc … dotsb ⋯ vdots ⋮ ddots ⋱ neg ¬ lnot ¬ forall ∀ exists ∃ nexists ∄ vert | Vert ‖ lvert | rvert | lVert ‖ rVert ‖ therefore ∴ because ∵ prime ′ backslash \\ surd √ sqrtsign √ degree °" },
    .{ .open, "langle ⟨ lfloor ⌊ lceil ⌈ lbrace { lbrack [ lgroup ⟮" },
    .{ .close, "rangle ⟩ rfloor ⌋ rceil ⌉ rbrace } rbrack ] rgroup ⟯" },
    .{ .punct, "colon : ldotp . cdotp ⋅" },
    .{ .big, "sum ∑ prod ∏ coprod ∐ bigcup ⋃ bigcap ⋂ bigoplus ⨁ bigotimes ⨂ bigodot ⨀ bigvee ⋁ bigwedge ⋀ bigsqcup ⨆ biguplus ⨄" },
    .{ .bigint, "int ∫ iint ∬ iiint ∭ oint ∮ oiint ∯" },
};

const funcs = "arccos arcsin arctan arg cos cosh cot coth csc deg dim exp hom ker lg ln log sec sin sinh tan tanh";
const limfns = "det gcd inf lim liminf limsup max min Pr sup argmax argmin";

/// name, MathML accent character, OMML combining character.
const accents = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "hat", "^", "\u{302}" },             .{ "widehat", "^", "\u{302}" },
    .{ "bar", "\u{AF}", "\u{305}" },        .{ "tilde", "\u{2DC}", "\u{303}" },
    .{ "widetilde", "\u{2DC}", "\u{303}" },
    .{ "vec", "→", "\u{20D7}" },
    .{ "dot", "\u{2D9}", "\u{307}" },       .{ "ddot", "\u{A8}", "\u{308}" },
    .{ "check", "\u{2C7}", "\u{30C}" },     .{ "breve", "\u{2D8}", "\u{306}" },
    .{ "acute", "\u{B4}", "\u{301}" },      .{ "grave", "`", "\u{300}" },
    .{ "overrightarrow", "→", "\u{20D7}" },
    .{ "overleftarrow", "←", "\u{20D6}" },
    .{ "mathring", "\u{2DA}", "\u{30A}" },
};

const Sym = struct { t: []const u8, c: Cls };

fn lookup(name: []const u8) ?Sym {
    for (symbols) |group| {
        var it = std.mem.tokenizeScalar(u8, group[1], ' ');
        while (it.next()) |n| {
            const t = it.next() orelse break;
            if (eql(u8, n, name)) return .{ .t = t, .c = group[0] };
        }
    }
    return null;
}

fn isIn(list: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |n| if (eql(u8, n, name)) return true;
    return false;
}

fn spaceOf(n: []const u8) ?Space {
    const map = [_]struct { []const u8, Space }{
        .{ ",", .thin },       .{ "thinspace", .thin },   .{ ":", .med },            .{ ">", .med },
        .{ "medspace", .med }, .{ ";", .thick },          .{ "thickspace", .thick }, .{ "enspace", .thick },
        .{ "!", .neg },        .{ "negthinspace", .neg }, .{ "quad", .quad },        .{ "qquad", .qquad },
        .{ " ", .nbsp },       .{ "space", .nbsp },
    };
    for (map) |e| if (eql(u8, e[0], n)) return e[1];
    return null;
}

fn mathStyle(n: []const u8) ?Variant {
    const map = [_]struct { []const u8, Variant }{
        .{ "mathrm", .normal },     .{ "mathbf", .bold }, .{ "boldsymbol", .bold }, .{ "bm", .bold },
        .{ "mathit", .it },         .{ "mathsf", .sf },   .{ "mathtt", .tt },       .{ "mathcal", .cal },
        .{ "mathscr", .cal },       .{ "mathbb", .bb },   .{ "Bbb", .bb },          .{ "mathfrak", .frak },
        .{ "mathnormal", .italic },
    };
    for (map) |e| if (eql(u8, e[0], n)) return e[1];
    return null;
}

fn switchStyle(n: []const u8) ?Variant {
    const map = [_]struct { []const u8, Variant }{
        .{ "rm", .normal }, .{ "bf", .bold }, .{ "it", .it }, .{ "sf", .sf }, .{ "tt", .tt }, .{ "cal", .cal },
    };
    for (map) |e| if (eql(u8, e[0], n)) return e[1];
    return null;
}

fn textStyle(n: []const u8) ?Variant {
    const map = [_]struct { []const u8, Variant }{
        .{ "text", .normal }, .{ "textrm", .normal }, .{ "textnormal", .normal }, .{ "textup", .normal },
        .{ "mbox", .normal }, .{ "hbox", .normal },   .{ "textbf", .bold },       .{ "textit", .it },
        .{ "emph", .it },     .{ "textsf", .sf },     .{ "texttt", .tt },
    };
    for (map) |e| if (eql(u8, e[0], n)) return e[1];
    return null;
}

/// Unicode mathematical alphanumerics for \mathbb \mathcal \mathfrak.
fn styledCp(v: Variant, c: u8) ?u21 {
    const up = c >= 'A' and c <= 'Z';
    const lo = c >= 'a' and c <= 'z';
    const ex: []const struct { u8, u21 } = switch (v) {
        .bb => &.{ .{ 'C', 0x2102 }, .{ 'H', 0x210D }, .{ 'N', 0x2115 }, .{ 'P', 0x2119 }, .{ 'Q', 0x211A }, .{ 'R', 0x211D }, .{ 'Z', 0x2124 } },
        .cal => &.{ .{ 'B', 0x212C }, .{ 'E', 0x2130 }, .{ 'F', 0x2131 }, .{ 'H', 0x210B }, .{ 'I', 0x2110 }, .{ 'L', 0x2112 }, .{ 'M', 0x2133 }, .{ 'R', 0x211B }, .{ 'e', 0x212F }, .{ 'g', 0x210A }, .{ 'o', 0x2134 } },
        .frak => &.{ .{ 'C', 0x212D }, .{ 'H', 0x210C }, .{ 'I', 0x2111 }, .{ 'R', 0x211C }, .{ 'Z', 0x2128 } },
        else => return null,
    };
    for (ex) |e| if (e[0] == c) return e[1];
    const bases: [3]u21 = switch (v) {
        .bb => .{ 0x1D538, 0x1D552, 0x1D7D8 },
        .cal => .{ 0x1D49C, 0x1D4B6, 0 },
        else => .{ 0x1D504, 0x1D51E, 0 },
    };
    if (up) return bases[0] + (c - 'A');
    if (lo) return bases[1] + (c - 'a');
    if (c >= '0' and c <= '9' and bases[2] != 0) return bases[2] + (c - '0');
    return null;
}

fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

// ================================================================== parser

const P = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    style: Variant = .italic,
    env: u32 = 0,
    left: u32 = 0,

    fn box(p: *P, n: Node) Error!*const Node {
        const ptr = try p.a.create(Node);
        ptr.* = n;
        return ptr;
    }

    fn peek(p: *P) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }

    fn ws(p: *P) void {
        while (p.i < p.s.len and p.s[p.i] == ' ') p.i += 1;
    }

    /// Name of the command at `\` (letters, or one character).
    fn peekCmd(p: *P) []const u8 {
        var j = p.i + 1;
        if (j >= p.s.len) return "";
        const c = p.s[j];
        if (!isAlpha(c)) {
            const len = if (c < 0x80) 1 else std.unicode.utf8ByteSequenceLength(c) catch 1;
            return p.s[j..@min(p.s.len, j + len)];
        }
        while (j < p.s.len and isAlpha(p.s[j])) j += 1;
        return p.s[p.i + 1 .. j];
    }

    fn isCmd(p: *P, name: []const u8) bool {
        return p.peek() == '\\' and eql(u8, p.peekCmd(), name);
    }

    fn takeCmd(p: *P) []const u8 {
        const n = p.peekCmd();
        p.i += 1 + n.len;
        return n;
    }

    /// One UTF-8 character at the cursor.
    fn char(p: *P) []const u8 {
        const len = std.unicode.utf8ByteSequenceLength(p.s[p.i]) catch 1;
        const st = p.i;
        p.i = @min(p.s.len, p.i + len);
        return p.s[st..p.i];
    }

    /// Atoms until end, `close` ('}' or ']'), or an environment / \right stop.
    fn seq(p: *P, close: u8) Error![]const Node {
        var list: std.ArrayList(Node) = .empty;
        while (true) {
            p.ws();
            if (p.i >= p.s.len) break;
            const c = p.s[p.i];
            if (c == '}') {
                if (close != 0) break;
                p.i += 1;
                continue;
            }
            if (c == ']' and close == ']') break;
            if (c == '&') {
                if (p.env > 0) break;
                p.i += 1;
                continue;
            }
            if (c == '\\') {
                const n = p.peekCmd();
                if (eql(u8, n, "\\") or eql(u8, n, "cr")) {
                    if (p.env > 0) break;
                    p.i += 1 + n.len;
                    try list.append(p.a, .{ .space = .quad });
                    continue;
                }
                if (eql(u8, n, "end") and p.env > 0) break;
                if (eql(u8, n, "right") and p.left > 0) break;
            }
            if (try p.atom(false)) |n| try list.append(p.a, try p.postfix(n));
        }
        return list.toOwnedSlice(p.a);
    }

    fn group(p: *P) Error!Node {
        p.i += 1;
        const saved = p.style;
        defer p.style = saved;
        const items = try p.seq('}');
        if (p.peek() == '}') p.i += 1;
        return .{ .seq = items };
    }

    /// A command or script argument: a group or a single token.
    fn arg(p: *P) Error!*const Node {
        p.ws();
        const c = p.peek();
        if (c == 0 or c == '}' or c == '&') return p.box(.{ .seq = &.{} });
        return p.box((try p.atom(true)) orelse .{ .seq = &.{} });
    }

    fn atom(p: *P, single: bool) Error!?Node {
        const c = p.s[p.i];
        switch (c) {
            '{' => return try p.group(),
            '^', '_' => return .{ .seq = &.{} }, // empty base; postfix takes the script
            '\\' => return p.command(p.takeCmd()),
            '~' => {
                p.i += 1;
                return .{ .space = .nbsp };
            },
            '\'' => {
                p.i += 1;
                return .{ .op = .{ .t = "′" } };
            },
            '0'...'9', '.' => if (c != '.' or (p.i + 1 < p.s.len and isDigit(p.s[p.i + 1]))) return try p.number(single),
            'a'...'z', 'A'...'Z' => return try p.letters(single),
            else => {},
        }
        if (c >= 0x80) return .{ .ident = .{ .t = p.char() } };
        p.i += 1;
        const t = p.s[p.i - 1 .. p.i];
        return .{ .op = switch (c) {
            '-' => .{ .t = "−", .c = .bin },
            '+' => .{ .t = t, .c = .bin },
            '*' => .{ .t = "∗", .c = .bin },
            '=', '<', '>', ':' => .{ .t = t, .c = .rel },
            '(', '[' => .{ .t = t, .c = .open },
            ')', ']', '}' => .{ .t = t, .c = .close },
            ',', ';' => .{ .t = t, .c = .punct },
            else => .{ .t = t },
        } };
    }

    fn number(p: *P, single: bool) Error!Node {
        const st = p.i;
        if (single) p.i += 1 else {
            while (p.i < p.s.len and isDigit(p.s[p.i])) p.i += 1;
            if (p.i + 1 < p.s.len and p.s[p.i] == '.' and isDigit(p.s[p.i + 1])) {
                p.i += 1;
                while (p.i < p.s.len and isDigit(p.s[p.i])) p.i += 1;
            }
        }
        return .{ .num = .{ .t = try p.styled(p.s[st..p.i], p.style), .v = p.style } };
    }

    /// Italic letters are one identifier each; upright/bold/... runs merge.
    fn letters(p: *P, single: bool) Error!Node {
        const st = p.i;
        p.i += 1;
        const v = p.style;
        if (!single and v != .italic) {
            while (p.i < p.s.len and isAlpha(p.s[p.i])) p.i += 1;
        }
        return .{ .ident = .{ .t = try p.styled(p.s[st..p.i], v), .v = v } };
    }

    fn styled(p: *P, word: []const u8, v: Variant) Error![]const u8 {
        if (v != .bb and v != .cal and v != .frak) return word;
        var out: std.ArrayList(u8) = .empty;
        for (word) |c| {
            var buf: [4]u8 = undefined;
            const n = if (styledCp(v, c)) |cp| std.unicode.utf8Encode(cp, &buf) catch 0 else 0;
            if (n == 0) try out.append(p.a, c) else try out.appendSlice(p.a, buf[0..n]);
        }
        return out.toOwnedSlice(p.a);
    }

    /// Scripts and primes after an atom.
    fn postfix(p: *P, first: Node) Error!Node {
        var base = first;
        var sub: ?*const Node = null;
        var sup: ?*const Node = null;
        var primes: usize = 0;
        while (true) {
            p.ws();
            const c = p.peek();
            if (c == '_' and sub == null) {
                p.i += 1;
                sub = try p.arg();
            } else if (c == '^' and sup == null) {
                p.i += 1;
                sup = try p.arg();
            } else if (c == '\'') {
                p.i += 1;
                primes += 1;
            } else if (base == .bigop and (p.isCmd("limits") or p.isCmd("nolimits"))) {
                base.bigop.limits = p.takeCmd().len == 6;
            } else break;
        }
        if (primes > 0) {
            const pr: Node = .{ .op = .{ .t = switch (primes) {
                1 => "′",
                2 => "″",
                3 => "‴",
                else => "⁗",
            } } };
            sup = if (sup) |s| try p.box(.{ .seq = try p.a.dupe(Node, &.{ pr, s.* }) }) else try p.box(pr);
        }
        if (sub == null and sup == null) return base;
        switch (base) {
            .bigop => {
                base.bigop.sub = sub;
                base.bigop.sup = sup;
                return base;
            },
            .limfn => |t| return .{ .stack = .{ .base = try p.box(.{ .ident = .{ .t = t, .v = .normal } }), .under = sub, .over = sup } },
            .groupchr => |g| if (if (g.over) sup else sub) |label| {
                var st: Node = .{ .stack = .{ .base = try p.box(base) } };
                if (g.over) {
                    st.stack.over = label;
                    sup = null;
                } else {
                    st.stack.under = label;
                    sub = null;
                }
                if (sub == null and sup == null) return st;
                base = st;
            },
            else => {},
        }
        return .{ .script = .{ .base = try p.box(base), .sub = sub, .sup = sup } };
    }

    fn command(p: *P, name: []const u8) Error!?Node {
        if (name.len == 0) return null;
        if (spaceOf(name)) |sp| return .{ .space = sp };
        if (name.len == 1 and std.mem.indexOfScalar(u8, "#$%&_{}|", name[0]) != null) {
            return .{ .op = .{
                .t = if (name[0] == '|') "‖" else name,
                .c = if (name[0] == '{') .open else if (name[0] == '}') .close else .op,
            } };
        }
        if (lookup(name)) |e| return switch (e.c) {
            .id => .{ .ident = .{ .t = e.t, .v = if (p.style == .bold or p.style == .normal) p.style else .italic } },
            .up => .{ .ident = .{ .t = e.t, .v = if (p.style == .bold) .bold else .normal } },
            .big, .bigint => .{ .bigop = .{ .t = e.t, .int = e.c == .bigint } },
            else => .{ .op = .{ .t = e.t, .c = e.c } },
        };
        if (isIn(funcs, name)) return .{ .ident = .{ .t = name, .v = .normal } };
        if (isIn(limfns, name)) {
            if (name.len == 6) return .{ .limfn = try std.mem.concat(p.a, u8, &.{ name[0..3], "\u{2009}", name[3..] }) };
            return .{ .limfn = name };
        }
        for (accents) |ac| if (eql(u8, ac[0], name)) {
            const wide = std.mem.startsWith(u8, name, "wide") or std.mem.startsWith(u8, name, "over");
            return .{ .accent = .{ .ml = ac[1], .om = ac[2], .body = try p.arg(), .wide = wide } };
        };
        if (mathStyle(name)) |v| {
            const saved = p.style;
            defer p.style = saved;
            p.style = v;
            return (try p.arg()).*;
        }
        if (switchStyle(name)) |v| {
            p.style = v;
            return null;
        }
        if (textStyle(name)) |v| return .{ .text = .{ .t = try p.textArg(), .v = v } };

        const is = struct {
            fn f(n: []const u8, comptime list: []const []const u8) bool {
                inline for (list) |x| if (eql(u8, n, x)) return true;
                return false;
            }
        }.f;
        if (is(name, &.{ "frac", "dfrac", "tfrac", "cfrac" })) {
            const num = try p.arg();
            return .{ .frac = .{ .num = num, .den = try p.arg() } };
        }
        if (is(name, &.{ "binom", "dbinom", "tbinom" })) {
            const num = try p.arg();
            const fr: Node = .{ .frac = .{ .num = num, .den = try p.arg(), .bar = false } };
            return .{ .delim = .{ .open = "(", .close = ")", .body = try p.a.dupe(Node, &.{fr}) } };
        }
        if (eql(u8, name, "sqrt")) {
            p.ws();
            var index: ?*const Node = null;
            if (p.peek() == '[') {
                p.i += 1;
                index = try p.box(.{ .seq = try p.seq(']') });
                if (p.peek() == ']') p.i += 1;
            }
            return .{ .sqrt = .{ .index = index, .body = try p.arg() } };
        }
        if (is(name, &.{ "operatorname", "mathop" })) {
            const star = p.peek() == '*';
            if (star) p.i += 1;
            const t = std.mem.trim(u8, try p.textArg(), " ");
            return if (star or name[1] == 'a') .{ .limfn = t } else .{ .ident = .{ .t = t, .v = .normal } };
        }
        if (is(name, &.{ "overline", "underline" })) return .{ .bar = .{ .body = try p.arg(), .top = name[0] == 'o' } };
        if (is(name, &.{ "overbrace", "underbrace" })) return .{ .groupchr = .{ .body = try p.arg(), .over = name[0] == 'o' } };
        if (is(name, &.{ "overset", "stackrel", "underset" })) {
            const script = try p.arg();
            const base = try p.arg();
            return if (name[0] == 'u') .{ .stack = .{ .base = base, .under = script } } else .{ .stack = .{ .base = base, .over = script } };
        }
        if (eql(u8, name, "left")) {
            const open = p.delimTok();
            p.left += 1;
            const body = try p.seq('}');
            p.left -= 1;
            var close: []const u8 = "";
            if (p.isCmd("right")) {
                _ = p.takeCmd();
                close = p.delimTok();
            }
            return .{ .delim = .{ .open = open, .close = close, .body = body } };
        }
        if (eql(u8, name, "middle")) return .{ .op = .{ .t = p.delimTok(), .fence = true } };
        if (eql(u8, name, "right")) return .{ .op = .{ .t = p.delimTok(), .c = .close } };
        if (bigSize(name)) |size| {
            const t = p.delimTok();
            if (t.len == 0) return null;
            const last = name[name.len - 1];
            return .{ .op = .{ .t = t, .size = size, .c = if (last == 'l') .open else if (last == 'r') .close else .op } };
        }
        if (eql(u8, name, "begin")) return try p.environment(try p.textArg());
        if (eql(u8, name, "not")) {
            p.ws();
            if (p.i >= p.s.len) return null;
            const n = (try p.atom(true)) orelse return null;
            if (n != .op) return n;
            return .{ .op = .{ .t = try std.mem.concat(p.a, u8, &.{ n.op.t, "\u{338}" }), .c = n.op.c } };
        }
        if (is(name, &.{ "end", "label", "tag", "color", "hspace", "vspace", "phantom", "hphantom", "vphantom" })) {
            _ = try p.textArg();
            return null;
        }
        if (is(name, &.{ "displaystyle", "textstyle", "scriptstyle", "scriptscriptstyle", "limits", "nolimits", "nonumber", "notag", "nobreak", "allowbreak", "relax" })) return null;
        return .{ .ident = .{ .t = name, .v = .normal } };
    }

    /// The delimiter after \left \right \big…; "" for `.` or nothing.
    fn delimTok(p: *P) []const u8 {
        p.ws();
        if (p.i >= p.s.len) return "";
        const c = p.s[p.i];
        if (c == '\\') {
            const n = p.takeCmd();
            if (n.len == 1) return switch (n[0]) {
                '{' => "{",
                '}' => "}",
                '|' => "‖",
                else => "",
            };
            return if (lookup(n)) |e| e.t else "";
        }
        if (c >= 0x80) return p.char();
        p.i += 1;
        return switch (c) {
            '.' => "",
            '<' => "⟨",
            '>' => "⟩",
            '{', '}' => "",
            else => p.s[p.i - 1 .. p.i],
        };
    }

    /// Raw text of a braced argument (spaces kept, braces dropped).
    fn textArg(p: *P) Error![]const u8 {
        p.ws();
        if (p.i >= p.s.len) return "";
        if (p.s[p.i] != '{') {
            if (p.s[p.i] == '\\') return textCmd(p.takeCmd());
            return p.char();
        }
        p.i += 1;
        var out: std.ArrayList(u8) = .empty;
        var depth: usize = 1;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            switch (c) {
                '{' => {
                    depth += 1;
                    p.i += 1;
                },
                '}' => {
                    depth -= 1;
                    p.i += 1;
                    if (depth == 0) break;
                },
                '\\' => try out.appendSlice(p.a, textCmd(p.takeCmd())),
                '~' => {
                    p.i += 1;
                    try out.appendSlice(p.a, "\u{A0}");
                },
                '$' => p.i += 1,
                else => {
                    try out.append(p.a, c);
                    p.i += 1;
                },
            }
        }
        return out.toOwnedSlice(p.a);
    }

    fn textCmd(n: []const u8) []const u8 {
        if (n.len == 1 and n[0] == '\\') return " ";
        if (n.len == 1 and n[0] == '!') return "";
        if (spaceOf(n) != null) return " ";
        if (n.len == 1) return n;
        if (lookup(n)) |e| return e.t;
        if (textStyle(n) != null or mathStyle(n) != null or switchStyle(n) != null) return "";
        return n;
    }

    fn bigSize(name: []const u8) ?u8 {
        var b = name;
        const last = b[b.len - 1];
        if (b.len > 3 and (last == 'l' or last == 'r' or last == 'm')) b = b[0 .. b.len - 1];
        const sizes = [_][]const u8{ "big", "Big", "bigg", "Bigg" };
        for (sizes, 1..) |s, k| if (eql(u8, b, s)) return @intCast(k);
        return null;
    }

    fn environment(p: *P, name: []const u8) Error!Node {
        var open: []const u8 = "";
        var close: []const u8 = "";
        var al: Align = .center;
        const fences = [_]struct { []const u8, []const u8, []const u8 }{
            .{ "pmatrix", "(", ")" }, .{ "bmatrix", "[", "]" }, .{ "Bmatrix", "{", "}" },
            .{ "vmatrix", "|", "|" },
            .{ "Vmatrix", "‖", "‖" },
        };
        for (fences) |f| if (std.mem.startsWith(u8, name, f[0])) {
            open = f[1];
            close = f[2];
        };
        const starts = std.mem.startsWith;
        if (starts(u8, name, "cases") or starts(u8, name, "dcases")) {
            open = "{";
            al = .left;
        } else if (starts(u8, name, "rcases")) {
            close = "}";
            al = .left;
        } else if (starts(u8, name, "align") or starts(u8, name, "split") or starts(u8, name, "eqnarray")) {
            al = .rl;
        }
        if (starts(u8, name, "array") or starts(u8, name, "alignat") or starts(u8, name, "subarray")) {
            p.ws();
            if (p.peek() == '[') {
                while (p.i < p.s.len and p.s[p.i] != ']') p.i += 1;
                p.i = @min(p.s.len, p.i + 1);
            }
            _ = try p.textArg();
        }
        p.env += 1;
        defer p.env -= 1;
        var rows: std.ArrayList([]const Node) = .empty;
        var row: std.ArrayList(Node) = .empty;
        while (true) {
            try row.append(p.a, .{ .seq = try p.seq('}') });
            p.ws();
            if (p.peek() == '&') {
                p.i += 1;
                continue;
            }
            if (p.isCmd("\\") or p.isCmd("cr")) {
                _ = p.takeCmd();
                if (p.peek() == '[') { // \\[2pt]
                    while (p.i < p.s.len and p.s[p.i] != ']') p.i += 1;
                    p.i = @min(p.s.len, p.i + 1);
                }
                try rows.append(p.a, try row.toOwnedSlice(p.a));
                continue;
            }
            if (p.isCmd("end")) {
                _ = p.takeCmd();
                _ = try p.textArg();
            }
            break;
        }
        const trailing = row.items.len == 1 and row.items[0].seq.len == 0;
        if (!trailing or rows.items.len == 0) try rows.append(p.a, try row.toOwnedSlice(p.a));
        return .{ .matrix = .{ .rows = try rows.toOwnedSlice(p.a), .open = open, .close = close, .al = al } };
    }
};

// ================================================================== output

const Out = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn raw(o: *Out, s: []const u8) Error!void {
        try o.buf.appendSlice(o.a, s);
    }

    fn esc(o: *Out, s: []const u8) Error!void {
        for (s) |c| switch (c) {
            '&' => try o.raw("&amp;"),
            '<' => try o.raw("&lt;"),
            '>' => try o.raw("&gt;"),
            '"' => try o.raw("&quot;"),
            else => try o.buf.append(o.a, c),
        };
    }

    fn elem(o: *Out, tag: []const u8, attrs: []const u8, text: []const u8) Error!void {
        try o.buf.print(o.a, "<{s}{s}>", .{ tag, attrs });
        try o.esc(text);
        try o.buf.print(o.a, "</{s}>", .{tag});
    }
};

const Ml = struct {
    o: *Out,
    display: bool,

    fn list(m: *Ml, items: []const Node) Error!void {
        for (items) |n| try m.node(n);
    }

    /// Exactly one element (script and fraction children must be).
    fn one(m: *Ml, n: *const Node) Error!void {
        if (n.* == .seq and n.seq.len == 1) return m.one(&n.seq[0]);
        try m.node(n.*);
    }

    fn variant(v: Variant) []const u8 {
        return switch (v) {
            .normal => " mathvariant=\"normal\"",
            .bold => " mathvariant=\"bold\"",
            .it => " mathvariant=\"italic\"",
            .sf => " mathvariant=\"sans-serif\"",
            .tt => " mathvariant=\"monospace\"",
            else => "",
        };
    }

    fn fence(m: *Ml, t: []const u8, form: []const u8) Error!void {
        if (t.len == 0) return;
        try m.o.buf.print(m.o.a, "<mo fence=\"true\" stretchy=\"true\" form=\"{s}\">", .{form});
        try m.o.esc(t);
        try m.o.raw("</mo>");
    }

    fn scripts(m: *Ml, tags: [3][]const u8, base: *const Node, sub: ?*const Node, sup: ?*const Node) Error!void {
        const tag = if (sub != null and sup != null) tags[2] else if (sub != null) tags[0] else if (sup != null) tags[1] else return m.one(base);
        try m.o.buf.print(m.o.a, "<{s}>", .{tag});
        try m.one(base);
        if (sub) |s| try m.one(s);
        if (sup) |s| try m.one(s);
        try m.o.buf.print(m.o.a, "</{s}>", .{tag});
    }

    fn node(m: *Ml, n: Node) Error!void {
        const o = m.o;
        switch (n) {
            .seq => |s| {
                try o.raw("<mrow>");
                try m.list(s);
                try o.raw("</mrow>");
            },
            .ident => |t| try o.elem("mi", variant(t.v), t.t),
            .num => |t| try o.elem("mn", if (t.v == .bold) variant(.bold) else "", t.t),
            .text => |t| try o.elem("mtext", if (t.v == .normal) "" else variant(t.v), t.t),
            .limfn => |t| try o.elem("mi", variant(.normal), t),
            .op => |op| {
                if (op.t.len == 0) return;
                var attrs: [64]u8 = undefined;
                const em = [_][]const u8{ "", "1.2em", "1.623em", "2.047em", "2.470em" };
                const a = if (op.size > 0)
                    std.fmt.bufPrint(&attrs, " minsize=\"{s}\" maxsize=\"{s}\"", .{ em[op.size], em[op.size] }) catch ""
                else if (op.fence) " stretchy=\"true\"" else if (op.c == .open or op.c == .close) " stretchy=\"false\"" else "";
                try o.elem("mo", a, op.t);
            },
            .space => |s| try o.buf.print(o.a, "<mspace width=\"{s}\"/>", .{switch (s) {
                .thin => "0.1667em",
                .med => "0.2222em",
                .thick => "0.2778em",
                .neg => "-0.1667em",
                .quad => "1em",
                .qquad => "2em",
                .nbsp => "0.3333em",
            }}),
            .frac => |f| {
                try o.raw(if (f.bar) "<mfrac>" else "<mfrac linethickness=\"0\">");
                try m.one(f.num);
                try m.one(f.den);
                try o.raw("</mfrac>");
            },
            .sqrt => |s| if (s.index) |idx| {
                try o.raw("<mroot>");
                try m.one(s.body);
                try m.one(idx);
                try o.raw("</mroot>");
            } else {
                try o.raw("<msqrt>");
                try m.one(s.body);
                try o.raw("</msqrt>");
            },
            .script => |s| try m.scripts(.{ "msub", "msup", "msubsup" }, s.base, s.sub, s.sup),
            .bigop => |b| {
                const base: Node = .{ .op = .{ .t = b.t } };
                const under = b.limits orelse (!b.int and m.display);
                const tags: [3][]const u8 = if (under) .{ "munder", "mover", "munderover" } else .{ "msub", "msup", "msubsup" };
                try m.scripts(tags, &base, b.sub, b.sup);
            },
            .stack => |s| try m.scripts(.{ "munder", "mover", "munderover" }, s.base, s.under, s.over),
            .accent => |ac| {
                try o.raw("<mover accent=\"true\">");
                try m.one(ac.body);
                try o.elem("mo", if (ac.wide) " stretchy=\"true\"" else " stretchy=\"false\"", ac.ml);
                try o.raw("</mover>");
            },
            .bar => |b| {
                try o.raw(if (b.top) "<mover accent=\"true\">" else "<munder accentunder=\"true\">");
                try m.one(b.body);
                try o.elem("mo", " stretchy=\"true\"", if (b.top) "\u{AF}" else "_");
                try o.raw(if (b.top) "</mover>" else "</munder>");
            },
            .groupchr => |g| {
                try o.raw(if (g.over) "<mover accent=\"true\">" else "<munder accentunder=\"true\">");
                try m.one(g.body);
                try o.elem("mo", " stretchy=\"true\"", if (g.over) "\u{23DE}" else "\u{23DF}");
                try o.raw(if (g.over) "</mover>" else "</munder>");
            },
            .delim => |d| {
                try o.raw("<mrow>");
                try m.fence(d.open, "prefix");
                try m.list(d.body);
                try m.fence(d.close, "postfix");
                try o.raw("</mrow>");
            },
            .matrix => |mx| {
                try o.raw("<mrow>");
                try m.fence(mx.open, "prefix");
                try o.raw(switch (mx.al) {
                    .center => "<mtable>",
                    .left => "<mtable columnalign=\"left\">",
                    .rl => "<mtable columnalign=\"right left right left right left right left\">",
                });
                for (mx.rows) |row| {
                    try o.raw("<mtr>");
                    for (row) |cell| {
                        try o.raw("<mtd>");
                        try m.list(cell.seq);
                        try o.raw("</mtd>");
                    }
                    try o.raw("</mtr>");
                }
                try o.raw("</mtable>");
                try m.fence(mx.close, "postfix");
                try o.raw("</mrow>");
            },
        }
    }
};

const Om = struct {
    o: *Out,

    const upright = "<m:rPr><m:sty m:val=\"p\"/></m:rPr>";

    fn rpr(v: Variant) []const u8 {
        return switch (v) {
            .italic, .it => "",
            .bold => "<m:rPr><m:sty m:val=\"b\"/></m:rPr>",
            .sf => "<m:rPr><m:scr m:val=\"sans-serif\"/><m:sty m:val=\"p\"/></m:rPr>",
            .tt => "<m:rPr><m:scr m:val=\"monospace\"/><m:sty m:val=\"p\"/></m:rPr>",
            else => upright,
        };
    }

    fn run(w: *Om, t: []const u8, props: []const u8) Error!void {
        try w.o.raw("<m:r>");
        try w.o.raw(props);
        try w.o.raw("<m:t xml:space=\"preserve\">");
        try w.o.esc(t);
        try w.o.raw("</m:t></m:r>");
    }

    fn val(w: *Om, tag: []const u8, v: []const u8) Error!void {
        try w.o.buf.print(w.o.a, "<{s} m:val=\"", .{tag});
        try w.o.esc(v);
        try w.o.raw("\"/>");
    }

    /// `<tag>content</tag>`; content may be absent.
    fn wrap(w: *Om, tag: []const u8, n: ?*const Node) Error!void {
        try w.o.buf.print(w.o.a, "<{s}>", .{tag});
        if (n) |x| if (x.* == .seq) try w.list(x.seq) else try w.list(&.{x.*});
        try w.o.buf.print(w.o.a, "</{s}>", .{tag});
    }

    /// A large operator takes the following atoms (up to a relation, binary
    /// operator or punctuation) as its operand.
    fn list(w: *Om, items: []const Node) Error!void {
        var i: usize = 0;
        while (i < items.len) : (i += 1) {
            if (items[i] != .bigop) {
                try w.node(items[i]);
                continue;
            }
            var j = i + 1;
            while (j < items.len) : (j += 1) {
                const n = items[j];
                if (n == .op and (n.op.c == .rel or n.op.c == .bin or n.op.c == .punct)) break;
            }
            try w.nary(items[i].bigop, items[i + 1 .. j]);
            i = j - 1;
        }
    }

    fn nary(w: *Om, b: @FieldType(Node, "bigop"), operand: []const Node) Error!void {
        const o = w.o;
        try o.raw("<m:nary><m:naryPr>");
        try w.val("m:chr", b.t);
        try w.val("m:limLoc", if (b.limits orelse !b.int) "undOvr" else "subSup");
        if (b.sub == null) try w.val("m:subHide", "1");
        if (b.sup == null) try w.val("m:supHide", "1");
        try o.raw("</m:naryPr>");
        try w.wrap("m:sub", b.sub);
        try w.wrap("m:sup", b.sup);
        try o.raw("<m:e>");
        try w.list(operand);
        try o.raw("</m:e></m:nary>");
    }

    fn delimOpen(w: *Om, open: []const u8, close: []const u8) Error!void {
        try w.o.raw("<m:d><m:dPr>");
        try w.val("m:begChr", open);
        try w.val("m:endChr", close);
        try w.o.raw("</m:dPr><m:e>");
    }

    fn node(w: *Om, n: Node) Error!void {
        const o = w.o;
        switch (n) {
            .seq => |s| try w.list(s),
            .ident => |t| try w.run(t.t, rpr(t.v)),
            .num => |t| try w.run(t.t, if (t.v == .bold) rpr(.bold) else ""),
            .text => |t| try w.run(t.t, if (t.v == .bold) "<m:rPr><m:nor/><m:sty m:val=\"b\"/></m:rPr>" else "<m:rPr><m:nor/><m:sty m:val=\"p\"/></m:rPr>"),
            .limfn => |t| try w.run(t, upright),
            .op => |op| if (op.t.len > 0) try w.run(op.t, ""),
            .space => |s| if (s != .neg) try w.run(switch (s) {
                .thin => "\u{2009}",
                .med => "\u{205F}",
                .thick => "\u{2004}",
                .quad => "\u{2003}",
                .qquad => "\u{2003}\u{2003}",
                else => "\u{A0}",
            }, ""),
            .frac => |f| {
                try o.raw(if (f.bar) "<m:f>" else "<m:f><m:fPr><m:type m:val=\"noBar\"/></m:fPr>");
                try w.wrap("m:num", f.num);
                try w.wrap("m:den", f.den);
                try o.raw("</m:f>");
            },
            .sqrt => |s| {
                try o.raw(if (s.index == null) "<m:rad><m:radPr><m:degHide m:val=\"1\"/></m:radPr>" else "<m:rad><m:radPr></m:radPr>");
                try w.wrap("m:deg", s.index);
                try w.wrap("m:e", s.body);
                try o.raw("</m:rad>");
            },
            .script => |s| {
                const tag = if (s.sub != null and s.sup != null) "m:sSubSup" else if (s.sub != null) "m:sSub" else "m:sSup";
                try o.buf.print(o.a, "<{s}>", .{tag});
                try w.wrap("m:e", s.base);
                if (s.sub) |x| try w.wrap("m:sub", x);
                if (s.sup) |x| try w.wrap("m:sup", x);
                try o.buf.print(o.a, "</{s}>", .{tag});
            },
            .bigop => |b| try w.nary(b, &.{}),
            .accent => |ac| {
                try o.raw("<m:acc><m:accPr>");
                try w.val("m:chr", ac.om);
                try o.raw("</m:accPr>");
                try w.wrap("m:e", ac.body);
                try o.raw("</m:acc>");
            },
            .bar => |b| {
                try o.raw("<m:bar><m:barPr>");
                try w.val("m:pos", if (b.top) "top" else "bot");
                try o.raw("</m:barPr>");
                try w.wrap("m:e", b.body);
                try o.raw("</m:bar>");
            },
            .groupchr => |g| {
                try o.raw("<m:groupChr><m:groupChrPr>");
                try w.val("m:chr", if (g.over) "\u{23DE}" else "\u{23DF}");
                try w.val("m:pos", if (g.over) "top" else "bot");
                try w.val("m:vertJc", if (g.over) "bot" else "top");
                try o.raw("</m:groupChrPr>");
                try w.wrap("m:e", g.body);
                try o.raw("</m:groupChr>");
            },
            .stack => |s| {
                if (s.over != null) try o.raw("<m:limUpp><m:e>");
                if (s.under) |u| {
                    try o.raw("<m:limLow>");
                    try w.wrap("m:e", s.base);
                    try w.wrap("m:lim", u);
                    try o.raw("</m:limLow>");
                } else try w.node(s.base.*);
                if (s.over) |x| {
                    try o.raw("</m:e>");
                    try w.wrap("m:lim", x);
                    try o.raw("</m:limUpp>");
                }
            },
            .delim => |d| {
                try w.delimOpen(d.open, d.close);
                try w.list(d.body);
                try o.raw("</m:e></m:d>");
            },
            .matrix => |mx| {
                const fenced = mx.open.len > 0 or mx.close.len > 0;
                if (fenced) try w.delimOpen(mx.open, mx.close);
                var cols: usize = 1;
                for (mx.rows) |row| cols = @max(cols, row.len);
                try o.raw("<m:m><m:mPr><m:mcs>");
                for (0..cols) |c| {
                    const jc = switch (mx.al) {
                        .center => "center",
                        .left => "left",
                        .rl => if (c % 2 == 0) "right" else "left",
                    };
                    try o.buf.print(o.a, "<m:mc><m:mcPr><m:count m:val=\"1\"/><m:mcJc m:val=\"{s}\"/></m:mcPr></m:mc>", .{jc});
                }
                try o.raw("</m:mcs></m:mPr>");
                for (mx.rows) |row| {
                    try o.raw("<m:mr>");
                    for (0..cols) |c| {
                        try o.raw("<m:e>");
                        if (c < row.len) try w.list(row[c].seq);
                        try o.raw("</m:e>");
                    }
                    try o.raw("</m:mr>");
                }
                try o.raw("</m:m>");
                if (fenced) try o.raw("</m:e></m:d>");
            },
        }
    }
};

// ================================================================== tests

const testing = std.testing;

/// Every `<tag` closed by `</tag>` or self-closed, and `&` only in entities.
fn wellFormed(s: []const u8) !void {
    var stack: [256][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '&') {
            const ents = [_][]const u8{ "&amp;", "&lt;", "&gt;", "&quot;" };
            for (ents) |e| {
                if (std.mem.startsWith(u8, s[i..], e)) break;
            } else return error.BadEntity;
        }
        if (s[i] == '>') return error.StrayGt;
        if (s[i] != '<') continue;
        var j = i + 1;
        var quoted = false;
        while (j < s.len and (quoted or s[j] != '>')) : (j += 1) {
            if (s[j] == '"') quoted = !quoted;
            if (s[j] == '<') return error.LtInTag;
        }
        if (j >= s.len) return error.Unterminated;
        const inner = s[i + 1 .. j];
        i = j;
        if (inner.len == 0) return error.EmptyTag;
        if (inner[0] == '/') {
            if (n == 0 or !eql(u8, stack[n - 1], inner[1..])) return error.Mismatch;
            n -= 1;
        } else if (inner[inner.len - 1] != '/') {
            const end = std.mem.indexOfAny(u8, inner, " /") orelse inner.len;
            stack[n] = inner[0..end];
            n += 1;
        }
    }
    if (n != 0) return error.Unclosed;
}

const Both = struct { ml: []const u8, om: []const u8 };

fn both(tex: []const u8, display: bool) !Both {
    const ml = try toMathml(testing.allocator, tex, display);
    errdefer testing.allocator.free(ml);
    const om = try toOmml(testing.allocator, tex, display);
    wellFormed(ml) catch |e| {
        std.debug.print("bad MathML for {s}:\n{s}\n", .{ tex, ml });
        return e;
    };
    wellFormed(om) catch |e| {
        std.debug.print("bad OMML for {s}:\n{s}\n", .{ tex, om });
        return e;
    };
    try testing.expect(ml.len > 0 and om.len > 0);
    return .{ .ml = ml, .om = om };
}

fn check(tex: []const u8, display: bool, ml_wants: []const []const u8, om_wants: []const []const u8) !void {
    const r = try both(tex, display);
    defer testing.allocator.free(r.ml);
    defer testing.allocator.free(r.om);
    for (ml_wants) |want| if (std.mem.indexOf(u8, r.ml, want) == null) {
        std.debug.print("missing: {s}\n--- in:\n{s}\n", .{ want, r.ml });
        return error.TestUnexpectedResult;
    };
    for (om_wants) |want| if (std.mem.indexOf(u8, r.om, want) == null) {
        std.debug.print("missing: {s}\n--- in:\n{s}\n", .{ want, r.om });
        return error.TestUnexpectedResult;
    };
}

const samples = [_][]const u8{
    \\w_n\; = \; \min\bigl( P(\mathrm{needed}_n), \; \, P(\mathrm{needed}_{\mathrm{courts}})\bigr)
    ,
    \\c_{\mathrm{set}}\; = \; \min\! \Bigl( 1\: - \: \frac{1\: + \: k}{2\: + \: t}, \, \frac{m}{5}, \, 0.94\Bigr)
    ,
    \\\mathrm{share}_{f, \mathrm{period}}\; = \; \frac{\#\{e\; \in\; \mathrm{period}\; : \; d_e(f)\; \ge\; 0.5\}}{\#\{e\; \in\; \mathrm{period}\; : \; d_e(f) \text{measured}\}}
    ,
    \\\max_{e \in E_s}\, \, u(s, \, e) \; \ge\; 0.2
    ,
    \\\sum_{i=1}^{n} \sigma(x_i)^2 \approx \underbrace{\exp(-\lambda t)}_{\text{decay}}
    ,
    \\\tilde{x}'
    ,
    \\\left(\frac{a}{b}\right)
    ,
    \\\begin{cases} 1 & x \ge 0 \\ 0 & \text{otherwise}\end{cases}
    ,
    \\\sqrt[3]{x}
    ,
    \\\mathbb{R}^n
    ,
};

test "texmath: real inputs give well-formed output in both formats and modes" {
    for (samples) |tex| for ([_]bool{ false, true }) |display| {
        const r = try both(tex, display);
        testing.allocator.free(r.ml);
        testing.allocator.free(r.om);
    };
}

test "texmath: every prefix of every input is tolerated" {
    for (samples) |tex| for (0..tex.len + 1) |k| {
        const r = try both(tex[0..k], false);
        testing.allocator.free(r.ml);
        testing.allocator.free(r.om);
    };
}

test "texmath: spot checks" {
    try check(samples[0], false, &.{
        "<math xmlns=\"http://www.w3.org/1998/Math/MathML\" display=\"inline\" alttext=\"w_n",
        "<msub><mi mathvariant=\"normal\">needed</mi><mi>n</mi></msub>",
        "<mi mathvariant=\"normal\">min</mi>",
        "<mo minsize=\"1.2em\" maxsize=\"1.2em\">(</mo>",
        "<mspace width=\"0.2778em\"/>",
    }, &.{
        "<m:sSub><m:e><m:r><m:t xml:space=\"preserve\">w</m:t></m:r></m:e><m:sub>",
        "<m:r><m:rPr><m:sty m:val=\"p\"/></m:rPr><m:t xml:space=\"preserve\">needed</m:t></m:r>",
    });
    try check(samples[1], true, &.{ "display=\"block\" displaystyle=\"true\"", "<mfrac>", "<mn>0.94</mn>", "<mo>−</mo>" }, &.{ "<m:oMathPara><m:oMath>", "<m:f><m:num>", "0.94</m:t>" });
    try check(samples[2], false, &.{ "<mo>#</mo>", "<mo stretchy=\"false\">{</mo>", "<mtext>measured</mtext>", "<mn>0.5</mn>", "<mo>≥</mo>" }, &.{"<m:nor/>"});
    try check(samples[3], false, &.{"<munder><mi mathvariant=\"normal\">max</mi><mrow><mi>e</mi><mo>∈</mo><msub><mi>E</mi><mi>s</mi></msub></mrow></munder>"}, &.{"<m:limLow><m:e><m:r><m:rPr><m:sty m:val=\"p\"/></m:rPr><m:t xml:space=\"preserve\">max</m:t></m:r></m:e><m:lim>"});
    try check(samples[4], true, &.{ "<munderover><mo>∑</mo>", "<mo stretchy=\"true\">\u{23DF}</mo>", "<mi mathvariant=\"normal\">exp</mi>", "<mtext>decay</mtext>" }, &.{
        "<m:nary><m:naryPr><m:chr m:val=\"∑\"/><m:limLoc m:val=\"undOvr\"/></m:naryPr><m:sub>",
        "</m:sup><m:e><m:r><m:t xml:space=\"preserve\">σ</m:t></m:r>",
        "<m:limLow><m:e><m:groupChr><m:groupChrPr><m:chr m:val=\"\u{23DF}\"/><m:pos m:val=\"bot\"/><m:vertJc m:val=\"top\"/></m:groupChrPr>",
    });
    try check(samples[4], false, &.{"<msubsup><mo>∑</mo>"}, &.{});
    try check(samples[5], false, &.{"<msup><mover accent=\"true\"><mi>x</mi><mo stretchy=\"false\">\u{2DC}</mo></mover><mo>′</mo></msup>"}, &.{"<m:sSup><m:e><m:acc><m:accPr><m:chr m:val=\"\u{303}\"/></m:accPr><m:e>"});
    try check(samples[6], false, &.{"<mrow><mo fence=\"true\" stretchy=\"true\" form=\"prefix\">(</mo><mfrac>"}, &.{"<m:d><m:dPr><m:begChr m:val=\"(\"/><m:endChr m:val=\")\"/></m:dPr><m:e><m:f>"});
    try check(samples[7], true, &.{ "<mo fence=\"true\" stretchy=\"true\" form=\"prefix\">{</mo><mtable columnalign=\"left\"><mtr><mtd><mn>1</mn></mtd>", "<mtext>otherwise</mtext></mtd></mtr></mtable>" }, &.{ "<m:begChr m:val=\"{\"/><m:endChr m:val=\"\"/></m:dPr><m:e><m:m>", "<m:mcJc m:val=\"left\"/>" });
    try check(samples[8], false, &.{"<mroot><mi>x</mi><mn>3</mn></mroot>"}, &.{"<m:rad><m:radPr></m:radPr><m:deg><m:r><m:t xml:space=\"preserve\">3</m:t></m:r></m:deg><m:e>"});
    try check("\\sqrt{2}", false, &.{"<msqrt><mn>2</mn></msqrt>"}, &.{"<m:rad><m:radPr><m:degHide m:val=\"1\"/></m:radPr><m:deg></m:deg><m:e>"});
    try check(samples[9], false, &.{"<msup><mi>ℝ</mi><mi>n</mi></msup>"}, &.{"ℝ"});
    try check("\\mathcal{L} + \\mathbb{Z} + \\mathbf{v}", false, &.{ "<mi>ℒ</mi>", "<mi>ℤ</mi>", "<mi mathvariant=\"bold\">v</mi>" }, &.{"<m:sty m:val=\"b\"/>"});
    try check("\\int_0^1 f(x)\\,dx = 1", true, &.{"<msubsup><mo>∫</mo><mn>0</mn><mn>1</mn></msubsup>"}, &.{"<m:limLoc m:val=\"subSup\"/>"});
    try check("\\sum x", false, &.{}, &.{"<m:subHide m:val=\"1\"/><m:supHide m:val=\"1\"/></m:naryPr><m:sub></m:sub><m:sup></m:sup><m:e><m:r>"});
    try check("\\overbrace{a+b}^{n}", false, &.{"<mover><mover accent=\"true\">"}, &.{"<m:limUpp><m:e><m:groupChr>"});
    try check("\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}", false, &.{"<mtr><mtd><mi>c</mi></mtd><mtd><mi>d</mi></mtd></mtr></mtable><mo fence=\"true\" stretchy=\"true\" form=\"postfix\">)</mo>"}, &.{"<m:mr><m:e><m:r><m:t xml:space=\"preserve\">c</m:t></m:r></m:e>"});
    try check("\\binom{n}{k}", false, &.{"<mfrac linethickness=\"0\">"}, &.{"<m:type m:val=\"noBar\"/>"});
    try check("a < b \\& c", false, &.{ "alttext=\"a &lt; b \\&amp; c\"", "<mo>&lt;</mo>", "<mo>&amp;</mo>" }, &.{"&lt;"});
    try check("\\alpha \\Gamma \\cdot \\to \\infty", false, &.{ "<mi>α</mi>", "<mi mathvariant=\"normal\">Γ</mi>", "<mo>⋅</mo>", "<mo>→</mo>", "<mi>∞</mi>" }, &.{});
}

test "texmath: OMML fraction shape" {
    const om = try toOmml(testing.allocator, "\\frac{a}{b}", false);
    defer testing.allocator.free(om);
    try testing.expectEqualStrings("<m:oMath><m:f><m:num><m:r><m:t xml:space=\"preserve\">a</m:t></m:r></m:num>" ++
        "<m:den><m:r><m:t xml:space=\"preserve\">b</m:t></m:r></m:den></m:f></m:oMath>", om);
}

test "texmath: odd input never fails" {
    const odd = [_][]const u8{
        "\\foo{x}",                               "{x",     "x}}",     "\\left( x", "\\right)",                     "\\end{x}", "\\",               "x^",       "_",                              "&&",    "a \\\\ b",
        "\\begin{matrix} a & {b \\\\ c",          "\\frac", "\\sqrt[", "\\text{a",  "\\left\\{ \\middle| \\right.", "x''^2_3",  "\\not\\in \\not=", "\x01\xff", "\\operatorname*{arg\\,max}_x f", "\\big", "x^^",
        "\\begin{array}{c|c} 1 & 2 \\end{array}",
    };
    for (odd) |tex| {
        const r = try both(tex, true);
        testing.allocator.free(r.ml);
        testing.allocator.free(r.om);
    }
    try check("\\foo", false, &.{"<mi mathvariant=\"normal\">foo</mi>"}, &.{">foo</m:t>"});
}

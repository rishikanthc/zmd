import CZmd
import Foundation

/// A docma Markdown document after zmd has resolved it: numbered headings,
/// figures and tables, element ids, the table of contents, cross-reference
/// labels, captions linked to what they caption, and table grids with merged
/// cells. It's the data a renderer needs, in any UI toolkit.
///
///     let doc = try ResolvedDocument(markdown: text)
///     doc.title          // frontmatter title
///     doc.toc            // [TocEntry]
///     doc.body.children  // [ResolvedNode]
///
/// Mirrors `zmd.exporters.json` (src/exporters/json.zig).
public struct ResolvedDocument: Decodable, Sendable {
    /// Frontmatter merged over the series config.
    public let meta: JSONValue
    public let toc: [TocEntry]
    /// Cross-reference labels by id: "s1" → "Section 01", "fig2" → "Figure 2".
    public let labels: [String: String]
    public let body: ResolvedNode
    /// "numeric" ([1]) or "author-year" ((Smith 2020)).
    public let citationStyle: String
    /// Footnotes by number; each definition is a `footnote_def` node with the same `num`.
    public let notes: [Note]
    /// The reference list: cited bibliography entries, in list order.
    public let references: [Reference]

    public struct Note: Decodable, Sendable, Hashable {
        public let num: Int
        public let label: String
    }

    public struct Reference: Decodable, Sendable, Hashable {
        public let num: Int
        public let key: String
        public let authors: String?
        public let short: String?
        public let year: String?
        public let title: String?
        public let container: String?
        public let publisher: String?
        public let url: String?
        public let note: String?
    }

    enum CodingKeys: String, CodingKey {
        case meta, toc, labels, body, notes, references
        case citationStyle = "citation_style"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        meta = try c.decode(JSONValue.self, forKey: .meta)
        toc = try c.decode([TocEntry].self, forKey: .toc)
        labels = try c.decode([String: String].self, forKey: .labels)
        body = try c.decode(ResolvedNode.self, forKey: .body)
        citationStyle = try c.decodeIfPresent(String.self, forKey: .citationStyle) ?? "numeric"
        notes = try c.decodeIfPresent([Note].self, forKey: .notes) ?? []
        references = try c.decodeIfPresent([Reference].self, forKey: .references) ?? []
    }

    public struct TocEntry: Decodable, Sendable, Hashable {
        public enum Kind: String, Decodable, Sendable { case entry, sub, sub2, part }
        public let kind: Kind
        public let id: String
        public let num: String
        public let text: String
        /// Where the block it points at starts in the source (UTF-8
        /// bytes); nil for the references, which have no one place.
        public let pos: Int?

        public init(kind: Kind, id: String, num: String, text: String, pos: Int? = nil) {
            self.kind = kind; self.id = id; self.num = num; self.text = text; self.pos = pos
        }
    }

    /// The contents of a live document's current parse, as `toc` would be
    /// after resolving it, without exporting the rest: cheap enough to run
    /// as the text changes.
    public static func toc(of document: MarkdownDocument, config: String? = nil) throws -> [TocEntry] {
        var n = 0
        let out: UnsafeMutablePointer<CChar>?
        if let config {
            out = config.utf8CString.withUnsafeBufferPointer { zmd_doc_toc_json(document.handle, $0.baseAddress, $0.count - 1, &n) }
        } else {
            out = zmd_doc_toc_json(document.handle, nil, 0, &n)
        }
        guard let out else { throw ResolveError.failed }
        defer { zmd_free(out) }
        struct Contents: Decodable { let toc: [TocEntry] }
        return try JSONDecoder().decode(Contents.self, from: Data(bytes: out, count: n)).toc
    }

    public enum ResolveError: Error { case failed }

    /// Parse and resolve `markdown` (by default with the docma dialect).
    /// `config` is optional series YAML (a `docma.yml`) that the frontmatter
    /// overrides.
    /// Resolve a live document's current parse: nothing is parsed again, so
    /// after edits this costs only the resolve passes. The document's
    /// options are the dialect.
    public init(document: MarkdownDocument, config: String? = nil) throws {
        var n = 0
        let out: UnsafeMutablePointer<CChar>?
        if let config {
            out = config.utf8CString.withUnsafeBufferPointer { zmd_doc_resolve_json(document.handle, $0.baseAddress, $0.count - 1, &n) }
        } else {
            out = zmd_doc_resolve_json(document.handle, nil, 0, &n)
        }
        guard let out else { throw ResolveError.failed }
        defer { zmd_free(out) }
        self = try JSONDecoder().decode(ResolvedDocument.self, from: Data(bytes: out, count: n))
    }

    public init(markdown: String, config: String? = nil, options: MarkdownOptions = .docma) throws {
        let data: Data = try markdown.utf8CString.withUnsafeBufferPointer { md in
            let mdLen = md.count - 1
            let call: (UnsafePointer<CChar>?, Int) -> UnsafeMutablePointer<CChar>? = { cfg, cfgLen in
                var n = 0
                return zmd_resolve_json(md.baseAddress, mdLen, cfg, cfgLen, options.rawValue, &n)
            }
            let out: UnsafeMutablePointer<CChar>?
            if let config {
                out = config.utf8CString.withUnsafeBufferPointer { call($0.baseAddress, $0.count - 1) }
            } else {
                out = call(nil, 0)
            }
            guard let out else { throw ResolveError.failed }
            defer { zmd_free(out) }
            return Data(bytes: out, count: strlen(out))
        }
        self = try JSONDecoder().decode(ResolvedDocument.self, from: data)
    }

    /// A string field of the metadata ("title", "subtitle", …), or "".
    public func string(_ key: String) -> String { meta[key]?.string ?? "" }
    public var title: String { string("title") }
}

/// One node of the resolved tree.
public final class ResolvedNode: Decodable, @unchecked Sendable {
    /// zmd's kind name: "paragraph", "heading", "div", "table_cell", "emph", …
    public let kind: String
    public let children: [ResolvedNode]
    /// Leaf text: text and entity nodes; code, math and html content.
    public let text: String?
    public let level: Int?
    public let id: String?
    /// Display number: "01", "1.2", "A", "3".
    public let num: String?
    /// Caption role: "table_caption", "figure_caption", "eq_caption", "consumed".
    public let role: String?
    /// The node's own `{…}` attribute block.
    public let attrs: String?
    /// A standalone `{…}` line attached to this block.
    public let lineAttrs: String?
    /// Container name for `::: name`.
    public let name: String?
    /// Code block info string.
    public let info: String?
    /// Link / image destination.
    public let dest: String?
    public let target: String?
    /// Cross-reference label ("Section 1.2").
    public let label: String?
    /// Cell alignment: "left", "center", "right".
    public let align: String?
    /// Tables: attribute line plus caption attributes.
    public let tableAttrs: String?
    /// Table rows: "grp-start" / "grp-cont".
    public let group: String?
    public let rowspan: Int?
    public let colspan: Int?
    /// A cell covered by a merge (`^` / `<`); don't draw it.
    public let hidden: Bool?
    /// Math rendered by a math callback, when one was configured.
    public let html: String?
    /// Blocks: the source range, markup included (UTF-8 bytes; convert with
    /// `MarkdownDocument.nsRange` for TextKit).
    public let sourceRange: Range<Int>?
    /// Lists.
    public let ordered: Bool?
    public let start: Int?
    public let tight: Bool?
    /// List items: "open" / "checked" for task items.
    public let task: String?
    /// Callouts (`> [!TIP] title`): "note", "tip", "important", "warning", "caution".
    public let callout: String?
    public let title: String?
    /// Math: display (block) style.
    public let display: Bool?
    /// An xref that cites the bibliography: the works it names.
    public let cites: [Cite]?
    /// A ```` ```yaml ```` block in `::: widget`: the widget's data as JSON
    /// text (keys in their written order).
    public let data: String?

    public struct Cite: Decodable, Sendable, Hashable {
        public let key: String
        /// "3" or "Smith 2020", locator included; add the brackets.
        public let text: String
        public let locator: String?
    }

    enum CodingKeys: String, CodingKey {
        case kind, children, text, level, id, num, role, attrs, name, info, dest, target, label, align, group, rowspan,
             colspan, hidden, html, ordered, start, tight, task, callout, title, display, cites, data, pos
        case lineAttrs = "line_attrs"
        case tableAttrs = "table_attrs"
    }

    public required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        children = try c.decodeIfPresent([ResolvedNode].self, forKey: .children) ?? []
        text = try c.decodeIfPresent(String.self, forKey: .text)
        level = try c.decodeIfPresent(Int.self, forKey: .level)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        num = try c.decodeIfPresent(String.self, forKey: .num)
        role = try c.decodeIfPresent(String.self, forKey: .role)
        attrs = try c.decodeIfPresent(String.self, forKey: .attrs)
        lineAttrs = try c.decodeIfPresent(String.self, forKey: .lineAttrs)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        info = try c.decodeIfPresent(String.self, forKey: .info)
        dest = try c.decodeIfPresent(String.self, forKey: .dest)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        align = try c.decodeIfPresent(String.self, forKey: .align)
        tableAttrs = try c.decodeIfPresent(String.self, forKey: .tableAttrs)
        group = try c.decodeIfPresent(String.self, forKey: .group)
        rowspan = try c.decodeIfPresent(Int.self, forKey: .rowspan)
        colspan = try c.decodeIfPresent(Int.self, forKey: .colspan)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden)
        html = try c.decodeIfPresent(String.self, forKey: .html)
        let pos = try c.decodeIfPresent([Int].self, forKey: .pos)
        sourceRange = pos.flatMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]..<$0[1] : nil }
        ordered = try c.decodeIfPresent(Bool.self, forKey: .ordered)
        start = try c.decodeIfPresent(Int.self, forKey: .start)
        tight = try c.decodeIfPresent(Bool.self, forKey: .tight)
        task = try c.decodeIfPresent(String.self, forKey: .task)
        callout = try c.decodeIfPresent(String.self, forKey: .callout)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        display = try c.decodeIfPresent(Bool.self, forKey: .display)
        cites = try c.decodeIfPresent([Cite].self, forKey: .cites)
        data = try c.decodeIfPresent(String.self, forKey: .data)
    }

    /// The parsed attributes: own block plus any attribute line.
    public var attributes: Attributes { Attributes(parsing: [lineAttrs, attrs, tableAttrs].compactMap { $0 }) }

    /// All descendant text, markup dropped.
    public var plainText: String {
        if let text, children.isEmpty { return kind == "soft_break" ? " " : text }
        switch kind {
        case "soft_break", "hard_break": return " "
        default: return children.map(\.plainText).joined()
        }
    }
}

/// A parsed `{#id .class key=value}` block.
public struct Attributes: Sendable, Hashable {
    public var id: String?
    public var classes: [String] = []
    public var values: [String: String] = [:]

    public init(parsing blocks: [String]) {
        for b in blocks { parse(b) }
    }

    public func has(_ cls: String) -> Bool { classes.contains(cls) }
    public subscript(key: String) -> String? { values[key] }

    private mutating func parse(_ block: String) {
        var s = Substring(block.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("{") { s = s.dropFirst() }
        if s.hasSuffix("}") { s = s.dropLast() }
        while true {
            s = s.drop(while: { $0 == " " || $0 == "\t" })
            guard let first = s.first else { return }
            if first == "#" || first == "." {
                let tok = s.dropFirst().prefix(while: { $0 != " " && $0 != "\t" })
                s = s.dropFirst(tok.count + 1)
                if first == "#" { id = String(tok) } else { classes.append(String(tok)) }
                continue
            }
            let key = s.prefix(while: { $0 != "=" && $0 != " " && $0 != "\t" })
            s = s.dropFirst(key.count)
            guard s.first == "=" else {
                if !key.isEmpty, key != "-" { values[String(key)] = "" } else if key == "-" { classes.append("unnumbered") }
                if key.isEmpty { s = s.dropFirst() }
                continue
            }
            s = s.dropFirst()
            var value: Substring
            if let q = s.first, q == "\"" || q == "'" {
                let body = s.dropFirst().prefix(while: { $0 != q })
                value = body
                s = s.dropFirst(body.count + 2)
            } else {
                value = s.prefix(while: { $0 != " " && $0 != "\t" })
                s = s.dropFirst(value.count)
            }
            values[String(key)] = String(value)
        }
    }
}

/// Arbitrary JSON (the document's metadata).
public enum JSONValue: Decodable, Sendable, Hashable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    /// Strings as-is; numbers and booleans as text (YAML scalars can arrive typed).
    public var string: String? {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() && abs(n) < 1e15 ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    public var array: [JSONValue] {
        if case .array(let a) = self { return a }
        return []
    }
}

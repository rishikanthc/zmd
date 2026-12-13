import CZmd
import Foundation

/// Parse options (mirrors `ZMD_OPT_*`).
public struct MarkdownOptions: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let tables = MarkdownOptions(rawValue: 1 << 0)
    public static let strikethrough = MarkdownOptions(rawValue: 1 << 1)
    public static let taskLists = MarkdownOptions(rawValue: 1 << 2)
    /// Bare `https://…`, `www.…` and email links.
    public static let autolinks = MarkdownOptions(rawValue: 1 << 3)
    /// `$…$`, `$$…$$`, `\(…\)`, `\[…\]`.
    public static let math = MarkdownOptions(rawValue: 1 << 4)
    /// `[[target]]` / `[[target|label]]`.
    public static let wikiLinks = MarkdownOptions(rawValue: 1 << 5)
    /// `> [!NOTE] title` alerts.
    public static let callouts = MarkdownOptions(rawValue: 1 << 6)
    public static let frontmatter = MarkdownOptions(rawValue: 1 << 7)
    public static let footnotes = MarkdownOptions(rawValue: 1 << 8)
    /// `{#id .class k=v}` on headings, paragraphs, cells, rows; `[text]{…}` spans.
    public static let attributes = MarkdownOptions(rawValue: 1 << 9)
    /// `::: name` fenced containers.
    public static let divs = MarkdownOptions(rawValue: 1 << 10)
    /// Definition lists and `: caption` paragraphs.
    public static let definitionLists = MarkdownOptions(rawValue: 1 << 11)
    /// `[@id]` cross-references.
    public static let crossReferences = MarkdownOptions(rawValue: 1 << 12)

    public static let commonMark: MarkdownOptions = []
    public static let gfm: MarkdownOptions = [.tables, .strikethrough, .taskLists, .autolinks]
    /// GFM plus math, wiki links, callouts, frontmatter and footnotes (mirrors `Options.all`).
    public static let all = MarkdownOptions(rawValue: 0x1FF)
    /// The docma dialect (mirrors `Options.docma`).
    public static let docma: MarkdownOptions = [.tables, .strikethrough, .taskLists, .autolinks, .math, .callouts,
                                                .frontmatter, .footnotes, .attributes, .divs, .definitionLists,
                                                .crossReferences]
}

/// What a mutation re-parsed (mirrors `ZmdChange`; see src/incremental.zig).
///
/// Nodes `oldNodes` of the previous parse became `nodes` in this one,
/// covering `oldRange` of the old text and `range` of the new (UTF-8 bytes).
/// Everything outside is the previous parse moved by the edit, so an editor
/// restyles only `document.nsRange(change.range)`. A change is a run of
/// whole top-level blocks; `isFull` means the whole document was re-parsed.
public struct MarkdownChange: Sendable, Hashable {
    public let nodes: Range<Int>
    public let oldNodes: Range<Int>
    public let range: Range<Int>
    public let oldRange: Range<Int>
    /// The top-level list, quote, div or footnote the change sits in, if
    /// any: its length and flags (a list turning loose) may change too.
    public let container: Int?
    public let isFull: Bool

    init(_ c: ZmdChange) {
        nodes = Int(c.node_start)..<Int(c.new_node_end)
        oldNodes = Int(c.node_start)..<Int(c.old_node_end)
        range = Int(c.byte_start)..<Int(c.new_byte_end)
        oldRange = Int(c.byte_start)..<Int(c.old_byte_end)
        container = c.container == ZMD_NONE ? nil : Int(c.container)
        isFull = c.full != 0
    }
}

public enum MarkdownError: Error {
    case outOfMemory
    case inputTooLarge
}

/// A Markdown document: its UTF-8 text and the parsed, source-mapped AST.
///
/// Mutating the text reparses synchronously (sub-millisecond for typical
/// notes) and bumps `generation`; `Node` values from an older generation trap
/// if you navigate from them. Not thread-safe: use one document per thread.
public final class MarkdownDocument {
    private let rawHandle: OpaquePointer
    /// Set by the owning canvas when it frees this document (its node was
    /// removed or stopped being text): using it after that traps instead of
    /// reading freed memory.
    private var invalidated = false
    var handle: OpaquePointer {
        precondition(!invalidated, "MarkdownDocument used after its canvas node was removed")
        return rawHandle
    }
    /// A text node's document is the canvas's: kept alive by it, not freed.
    private let owner: AnyObject?
    /// Incremented on every reparse.
    public private(set) var generation = 0
    /// What the last mutation re-parsed.
    public private(set) var lastChange: MarkdownChange
    private var utf16Map: UTF16Map?
    /// The text is known to be valid UTF-8, so the offset map can be patched
    /// after an edit instead of rebuilt (an edit through `replace(utf8Range:)`
    /// may split a character).
    private var validUTF8 = true

    public init(_ text: String = "", options: MarkdownOptions = .gfm) {
        precondition(zmd_node_size() == MemoryLayout<ZmdNode>.size, "zmd header/library mismatch")
        guard let h = zmd_doc_new(options.rawValue) else { fatalError("zmd: out of memory") }
        rawHandle = h
        owner = nil
        self.options = options
        lastChange = MarkdownChange(ZmdChange(node_start: 0, old_node_end: 0, new_node_end: 0, byte_start: 0, old_byte_end: 0, new_byte_end: 0, container: ZMD_NONE, full: 1))
        if !text.isEmpty { try! setText(text) }
    }

    /// A document owned by `owner` (a canvas's text node).
    init(borrowing h: OpaquePointer, owner: AnyObject, options: MarkdownOptions) {
        rawHandle = h
        self.owner = owner
        self.options = options
        var c = ZmdChange()
        zmd_doc_last_change(h, &c)
        lastChange = MarkdownChange(c)
    }

    deinit { if owner == nil { zmd_doc_free(rawHandle) } }

    /// Called by the owning canvas just before it frees the document.
    func invalidate() { invalidated = true }

    public var options: MarkdownOptions {
        didSet {
            guard options != oldValue else { return }
            // A canvas card parses with the canvas's options.
            precondition(owner == nil, "a canvas card's options are the canvas's")
            try! check(zmd_doc_set_options(handle, options.rawValue))
        }
    }

    /// The document text. Setting it reparses.
    public var text: String {
        get { String(decoding: utf8, as: UTF8.self) }
        set { try! setText(newValue) }
    }

    @discardableResult
    public func setText(_ text: String) throws -> MarkdownChange {
        validUTF8 = true
        var t = text
        try t.withUTF8 { buf in
            try check(buf.withMemoryRebound(to: CChar.self) { zmd_doc_set_text(handle, $0.baseAddress, $0.count) })
        }
        return lastChange
    }

    /// Replace a UTF-8 byte range and re-parse what it can have changed.
    @discardableResult
    public func replace(utf8Range range: Range<Int>, with replacement: String) throws -> MarkdownChange {
        // Clamped as zmd clamps it.
        let old = utf8
        let lo = min(range.lowerBound, old.count)
        let hi = min(range.upperBound, old.count)
        func boundary(_ i: Int) -> Bool { i == 0 || i == old.count || old[i] & 0xC0 != 0x80 }
        validUTF8 = validUTF8 && boundary(lo) && boundary(hi)
        let map = validUTF8 ? utf16Map : nil
        var r = replacement
        let inserted = r.utf8.count
        try r.withUTF8 { buf in
            try check(buf.withMemoryRebound(to: CChar.self) {
                zmd_doc_edit(handle, range.lowerBound, range.count, $0.baseAddress, $0.count)
            })
        }
        if var m = map {
            m.patch(lo: lo, oldHi: hi, newHi: lo + inserted, in: utf8)
            utf16Map = m
        }
        return lastChange
    }

    /// Replace a UTF-16 range (as reported by NSTextStorage) and re-parse
    /// what it can have changed.
    @discardableResult
    public func replace(utf16Range range: NSRange, with replacement: String) throws -> MarkdownChange {
        let lo = utf8Offset(utf16: range.location)
        let hi = utf8Offset(utf16: range.location + range.length)
        return try replace(utf8Range: lo..<hi, with: replacement)
    }

    private func check(_ rc: Int32) throws {
        switch rc {
        case ZMD_OK:
            generation += 1
            utf16Map = nil
            var c = ZmdChange()
            zmd_doc_last_change(handle, &c)
            lastChange = MarkdownChange(c)
        case ZMD_ETOOBIG: throw MarkdownError.inputTooLarge
        default: throw MarkdownError.outOfMemory
        }
    }

    // MARK: Raw access

    /// The node array, zero-copy. Valid until the next mutation.
    public var rawNodes: UnsafeBufferPointer<ZmdNode> {
        var n = 0
        let p = zmd_doc_nodes(handle, &n)
        return UnsafeBufferPointer(start: p, count: n)
    }

    /// The UTF-8 text, zero-copy. Valid until the next mutation.
    public var utf8: UnsafeBufferPointer<UInt8> {
        var n = 0
        guard let p = zmd_doc_text(handle, &n) else { return UnsafeBufferPointer(start: nil, count: 0) }
        return UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), count: n)
    }

    public var count: Int { rawNodes.count }
    public var root: Node { Node(document: self, index: 0) }
    public subscript(index: Int) -> Node { Node(document: self, index: index) }

    /// All nodes in document order.
    public var allNodes: [Node] { (0..<count).map { Node(document: self, index: $0) } }

    /// Decode a UTF-8 byte range of the text.
    public func string(_ range: Range<Int>) -> String {
        let buf = utf8
        let r = range.clamped(to: 0..<buf.count)
        return String(decoding: UnsafeBufferPointer(rebasing: buf[r]), as: UTF8.self)
    }

    /// HTML for the current parse.
    public func html() -> String {
        var n = 0
        guard let p = zmd_doc_render_html(handle, &n) else { return "" }
        defer { zmd_free(p) }
        return String(cString: p)
    }

    // MARK: UTF-16 ↔ UTF-8

    /// UTF-16 offset for a UTF-8 offset from the AST (NSString / TextKit units).
    public func utf16Offset(utf8 offset: Int) -> Int { map.utf16(offset) }
    /// UTF-8 offset for a UTF-16 offset from TextKit.
    public func utf8Offset(utf16 offset: Int) -> Int { map.utf8(offset) }

    /// A UTF-8 range as an NSRange for TextKit.
    public func nsRange(_ range: Range<Int>) -> NSRange {
        let lo = utf16Offset(utf8: range.lowerBound)
        let hi = utf16Offset(utf8: range.upperBound)
        return NSRange(location: lo, length: hi - lo)
    }

    /// The offset map as it stands (for tests: patched maps must equal
    /// rebuilt ones).
    var currentUTF16Map: UTF16Map { map }

    private var map: UTF16Map {
        if let m = utf16Map { return m }
        let m = UTF16Map(utf8)
        utf16Map = m
        return m
    }

    // MARK: Traversal

    public enum WalkEvent { case enter, exit }
    public enum WalkAction { case `continue`, skipChildren, stop }

    /// Visit every node in document order with enter/exit events. Iterative:
    /// nesting depth never touches the call stack.
    public func walk(_ visit: (Node, WalkEvent) throws -> WalkAction) rethrows {
        let nodes = rawNodes
        let gen = generation
        var stack: [Int] = []
        var i = 0
        while i < nodes.count {
            let parent = Int(Int32(bitPattern: nodes[i].parent))
            while let top = stack.last, top != parent {
                stack.removeLast()
                if try visit(Node(document: self, index: top, generation: gen), .exit) == .stop { return }
            }
            let node = Node(document: self, index: i, generation: gen)
            switch try visit(node, .enter) {
            case .stop: return
            case .skipChildren:
                if try visit(node, .exit) == .stop { return }
                i = subtreeEnd(i, nodes)
                continue
            case .continue:
                stack.append(i)
                i += 1
            }
        }
        while let top = stack.popLast() {
            if try visit(Node(document: self, index: top, generation: gen), .exit) == .stop { return }
        }
    }

    /// One past the last descendant of `i`.
    func subtreeEnd(_ i: Int, _ nodes: UnsafeBufferPointer<ZmdNode>) -> Int {
        var a = i
        while true {
            let n = nodes[a]
            if n.next != ZMD_NONE { return Int(n.next) }
            if n.parent == ZMD_NONE { return nodes.count }
            a = Int(n.parent)
        }
    }
}

/// UTF-8 ↔ UTF-16 offsets. Records only the points where the two drift apart
/// (none for ASCII), so a lookup is one binary search.
struct UTF16Map: Equatable {
    struct Point: Equatable {
        var utf8: Int
        var delta: Int
    }
    private(set) var points: [Point] = []

    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        _ = Self.scan(bytes, 0, bytes.count, 0, into: &points)
    }

    /// Record the drift points of `bytes[from..<to]`, starting from drift
    /// `delta`. Returns the drift at the end.
    private static func scan(_ bytes: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int, _ start: Int, into points: inout [Point]) -> Int {
        var i = from, delta = start
        while i < to {
            let b = bytes[i]
            let (width, units): (Int, Int) = b < 0x80 ? (1, 1) : b < 0xE0 ? (2, 1) : b < 0xF0 ? (3, 1) : (4, 2)
            i += width
            let next = delta + units - width
            if next != delta {
                delta = next
                points.append(Point(utf8: i, delta: delta))
            }
        }
        return delta
    }

    /// The edit replaced old bytes `lo..<oldHi` with new bytes `lo..<newHi`
    /// of `bytes` (the new text), on character boundaries of valid UTF-8.
    /// Points before it stay, the edited span is rescanned, points after it
    /// move by the edit.
    mutating func patch(lo: Int, oldHi: Int, newHi: Int, in bytes: UnsafeBufferPointer<UInt8>) {
        let head = firstPoint(after: lo)
        let tail = firstPoint(after: oldHi)
        let before = head > 0 ? points[head - 1].delta : 0
        let oldEnd = tail > 0 ? points[tail - 1].delta : 0
        var mid: [Point] = []
        let newEnd = Self.scan(bytes, lo, newHi, before, into: &mid)
        points.replaceSubrange(head..<tail, with: mid)
        let bytesBy = (newHi - lo) - (oldHi - lo), driftBy = newEnd - oldEnd
        if bytesBy != 0 || driftBy != 0 {
            for k in (head + mid.count)..<points.count {
                points[k].utf8 += bytesBy
                points[k].delta += driftBy
            }
        }
    }

    /// Index of the first point past UTF-8 offset `off`.
    private func firstPoint(after off: Int) -> Int {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].utf8 <= off { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    func utf16(_ off: Int) -> Int {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].utf8 <= off { lo = mid + 1 } else { hi = mid }
        }
        return off + (lo > 0 ? points[lo - 1].delta : 0)
    }

    func utf8(_ off: Int) -> Int {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].utf8 + points[mid].delta <= off { lo = mid + 1 } else { hi = mid }
        }
        return off - (lo > 0 ? points[lo - 1].delta : 0)
    }
}

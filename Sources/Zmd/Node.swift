import CZmd
import Foundation

/// Node kinds (mirrors `ZmdKind`).
public enum NodeKind: UInt16, Sendable {
    // blocks
    case document = 0, paragraph, heading, blockQuote, list, listItem, codeBlock,
         thematicBreak, table, tableRow, tableCell, mathBlock, frontmatter,
         footnoteDefinition, linkDefinition, htmlBlock,
         div, attributes, caption, definitionList, definitionTerm, definitionDescription
    // inlines
    case text = 32, softBreak, hardBreak, emphasis, strong, strikethrough, codeSpan,
         link, image, autolink, mathSpan, wikiLink, footnoteReference, entity, htmlInline,
         span, crossReference
    case unknown = 0xFFFF

    public var isBlock: Bool { rawValue < 32 }
}

public enum Callout: UInt16, Sendable { case none = 0, note, tip, important, warning, caution }
public enum CellAlignment: UInt16, Sendable { case none = 0, left, center, right }
public enum TaskState: Sendable { case unchecked, checked }

/// A view of one AST node. Holds a snapshot of the node plus its document;
/// navigation (parent/children) requires the document not to have changed.
public struct Node {
    public let document: MarkdownDocument
    public let index: Int
    public let raw: ZmdNode
    let generation: Int

    init(document: MarkdownDocument, index: Int, generation: Int? = nil) {
        let nodes = document.rawNodes
        precondition(index >= 0 && index < nodes.count, "node index out of range")
        self.document = document
        self.index = index
        self.raw = nodes[index]
        self.generation = generation ?? document.generation
    }

    public var kind: NodeKind { NodeKind(rawValue: raw.kind) ?? .unknown }
    public var flags: UInt16 { raw.flags }

    // MARK: Ranges (UTF-8 byte offsets into `document.utf8`)

    /// The node's content: heading text, link label, code body, emphasis
    /// without its delimiters.
    public var range: Range<Int> { Int(raw.off)..<Int(raw.off + raw.len) }
    /// The full extent including markup (`## `, `**`, `[..](..)`, fences).
    public var outerRange: Range<Int> { Int(raw.outer_off)..<Int(raw.outer_off + raw.outer_len) }
    /// Secondary range: link destination, code info string, label, task box.
    public var auxRange: Range<Int> { Int(raw.aux_off)..<Int(raw.aux_off + raw.aux_len) }

    /// Markup-only ranges: the parts of `outerRange` outside `range`.
    public var markupRanges: [Range<Int>] {
        let o = outerRange, c = range
        guard !o.isEmpty else { return [] }
        if c.isEmpty || !o.contains(c.lowerBound) { return [o] }
        return [o.lowerBound..<c.lowerBound, c.upperBound..<o.upperBound].filter { !$0.isEmpty }
    }

    public var text: String { document.string(range) }
    public var outerText: String { document.string(outerRange) }
    public var auxText: String { document.string(auxRange) }

    /// Content range in UTF-16 units, for NSAttributedString / TextKit.
    public var nsRange: NSRange { document.nsRange(range) }
    public var outerNSRange: NSRange { document.nsRange(outerRange) }

    // MARK: Tree

    private func checkFresh() {
        precondition(generation == document.generation, "Node used after its document changed")
    }

    public var parent: Node? {
        checkFresh()
        return raw.parent == ZMD_NONE ? nil : Node(document: document, index: Int(raw.parent), generation: generation)
    }

    public var nextSibling: Node? {
        checkFresh()
        return raw.next == ZMD_NONE ? nil : Node(document: document, index: Int(raw.next), generation: generation)
    }

    /// Pre-order layout: the first child, if any, is the next node.
    public var firstChild: Node? {
        checkFresh()
        let nodes = document.rawNodes
        let i = index + 1
        guard i < nodes.count, Int(nodes[i].parent) == index else { return nil }
        return Node(document: document, index: i, generation: generation)
    }

    public var children: Children { Children(first: firstChild) }

    /// All descendants, in document order (a contiguous index range).
    public var descendants: Range<Int> {
        checkFresh()
        return (index + 1)..<document.subtreeEnd(index, document.rawNodes)
    }

    public struct Children: Sequence, IteratorProtocol {
        var current: Node?
        init(first: Node?) { current = first }
        public mutating func next() -> Node? {
            defer { current = current?.nextSibling }
            return current
        }
    }

    // MARK: Typed accessors

    /// 1–6 for headings.
    public var headingLevel: Int? { kind == .heading ? Int(flags & 7) : nil }
    public var isOrderedList: Bool { kind == .list && flags & UInt16(ZMD_LIST_ORDERED) != 0 }
    public var isTightList: Bool { kind == .list && flags & UInt16(ZMD_LIST_TIGHT) != 0 }
    public var listStart: Int? { isOrderedList ? Int(raw.aux_off) : nil }

    /// For task list items: the box state. Toggle by replacing the middle
    /// byte of `auxRange` (`[ ]` ↔ `[x]`).
    public var task: TaskState? {
        guard kind == .listItem, flags & UInt16(ZMD_ITEM_TASK) != 0 else { return nil }
        return flags & UInt16(ZMD_ITEM_CHECKED) != 0 ? .checked : .unchecked
    }

    /// Link / image / autolink / wikilink target.
    public var destination: String? {
        switch kind {
        case .link, .image, .wikiLink, .linkDefinition: return auxText
        case .autolink:
            if flags & UInt16(ZMD_AUTOLINK_EMAIL) != 0 { return "mailto:" + auxText }
            if flags & UInt16(ZMD_AUTOLINK_WWW) != 0 { return "http://" + auxText }
            return auxText
        default: return nil
        }
    }

    /// First word of a fenced code block's info string.
    public var language: String? {
        guard kind == .codeBlock, raw.aux_len > 0 else { return nil }
        return auxText.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)
    }

    public var callout: Callout { kind == .blockQuote ? Callout(rawValue: flags) ?? .none : .none }
    public var alignment: CellAlignment { kind == .tableCell ? CellAlignment(rawValue: flags) ?? .none : .none }
    public var isDisplayMath: Bool { (kind == .mathSpan || kind == .mathBlock) && flags & UInt16(ZMD_MATH_DISPLAY) != 0 }
}

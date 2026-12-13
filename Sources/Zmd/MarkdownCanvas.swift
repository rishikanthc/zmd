import CZmd
import Foundation

// Markdown canvases (docs/canvas.md): an infinite canvas stored as one
// Markdown file. The body holds every text node's Markdown; a `canvas:`
// frontmatter key holds the layout (JSON Canvas 1.0, compressed).

public enum CanvasSide: Int8, Sendable, Hashable { case top = 0, right, bottom, left }
public enum CanvasEnd: Int8, Sendable, Hashable { case none = 0, arrow }
public enum CanvasBackgroundStyle: Int32, Sendable, Hashable { case cover = 0, ratio, `repeat` }

/// A node's fields (a text node's Markdown lives in its document).
public struct CanvasNode: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case text, file, link, group
        /// A type JSON Canvas 1.0 doesn't define, as written.
        case other(String)
    }

    public var id: String
    public var kind: Kind
    public var x: Double, y: Double, width: Double, height: Double
    /// "1"–"6" (a preset) or "#RRGGBB".
    public var color: String?
    public var file: String?, subpath: String?
    public var url: String?
    public var label: String?, background: String?
    public var backgroundStyle: CanvasBackgroundStyle?

    public init(id: String, kind: Kind = .text, x: Double = 0, y: Double = 0, width: Double = 400, height: Double = 400,
                color: String? = nil, file: String? = nil, subpath: String? = nil, url: String? = nil,
                label: String? = nil, background: String? = nil, backgroundStyle: CanvasBackgroundStyle? = nil) {
        self.id = id
        self.kind = kind
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.color = color
        self.file = file
        self.subpath = subpath
        self.url = url
        self.label = label
        self.background = background
        self.backgroundStyle = backgroundStyle
    }
}

public struct CanvasEdge: Sendable, Hashable {
    public var id: String
    public var fromNode: String, toNode: String
    public var fromSide: CanvasSide?, toSide: CanvasSide?
    public var fromEnd: CanvasEnd?, toEnd: CanvasEnd?
    public var color: String?, label: String?

    public init(id: String, from: String, to: String, fromSide: CanvasSide? = nil, toSide: CanvasSide? = nil,
                fromEnd: CanvasEnd? = nil, toEnd: CanvasEnd? = nil, color: String? = nil, label: String? = nil) {
        self.id = id
        fromNode = from
        toNode = to
        self.fromSide = fromSide
        self.toSide = toSide
        self.fromEnd = fromEnd
        self.toEnd = toEnd
        self.color = color
        self.label = label
    }
}

public enum CanvasError: Error, Equatable {
    case outOfMemory
    case inputTooLarge
    /// Not a valid canvas (the message says why).
    case invalid(String)
    /// The body changed since the layout was written (load with
    /// `checkHash: false` to accept it).
    case stale(String)
    case duplicateID
    /// An edge names a node that doesn't exist.
    case nodeNotFound
    case invalidArgument

    init(code: Int32, message: String = "") {
        switch code {
        case ZMD_ENOMEM: self = .outOfMemory
        case ZMD_ETOOBIG: self = .inputTooLarge
        case ZMD_ECANVAS: self = .invalid(message)
        case ZMD_ESTALE: self = .stale(message)
        case ZMD_EDUPID: self = .duplicateID
        case ZMD_ENOTFOUND: self = .nodeNotFound
        default: self = .invalidArgument
        }
    }
}

/// A live canvas: nodes in z-order (0 = bottom), edges, and a
/// `MarkdownDocument` per text node — edit a card through its document,
/// exactly as a single Markdown document. Not thread-safe.
///
/// A node's document is valid while the node exists and stays a text node.
public final class MarkdownCanvas {
    let handle: OpaquePointer
    public let options: MarkdownOptions
    /// Node documents handed out, held weakly: a document keeps its canvas
    /// alive (it borrows the canvas's memory), so a strong cache here would be
    /// a retain cycle and no canvas would ever be freed.
    private var docs: [OpaquePointer: WeakDocument] = [:]

    public init(options: MarkdownOptions = .gfm) {
        guard let h = zmd_canvas_new(options.rawValue) else { fatalError("zmd: out of memory") }
        handle = h
        self.options = options
    }

    /// Open a Markdown file. One without a `canvas:` key opens as a single
    /// text node holding its body.
    public init(markdown: String, options: MarkdownOptions = .gfm, checkHash: Bool = true) throws {
        var err: Int32 = 0
        var msg: UnsafeMutablePointer<CChar>?
        var m = markdown
        let h = m.withUTF8 { buf in
            buf.withMemoryRebound(to: CChar.self) {
                zmd_canvas_load($0.baseAddress, $0.count, options.rawValue, checkHash ? 0 : UInt32(ZMD_CANVAS_NO_HASH_CHECK), &err, &msg)
            }
        }
        guard let h else { throw CanvasError(code: err, message: Self.take(msg)) }
        handle = h
        self.options = options
    }

    /// Open a JSON Canvas (`.canvas`) file.
    public init(jsonCanvas json: String, options: MarkdownOptions = .gfm) throws {
        var err: Int32 = 0
        var msg: UnsafeMutablePointer<CChar>?
        var j = json
        let h = j.withUTF8 { buf in
            buf.withMemoryRebound(to: CChar.self) {
                zmd_canvas_load_json_canvas($0.baseAddress, $0.count, options.rawValue, &err, &msg)
            }
        }
        guard let h else { throw CanvasError(code: err, message: Self.take(msg)) }
        handle = h
        self.options = options
    }

    deinit { zmd_canvas_free(handle) }

    private static func take(_ p: UnsafeMutablePointer<CChar>?) -> String {
        guard let p else { return "" }
        defer { zmd_free(p) }
        return String(cString: p)
    }

    // MARK: Files

    /// The canvas as a Markdown file (the loaded file's frontmatter kept).
    /// `wrap` > 0 wraps the layout value at that many characters.
    public func markdown(wrap: Int = 0) -> String { save(wrap: wrap).markdown }

    /// The Markdown file, and how many text nodes may still merge with a
    /// neighbor in other Markdown readers (zmd reads each alone).
    public func save(wrap: Int = 0) -> (markdown: String, nonPortable: Int) {
        var n = 0, np = 0
        guard let p = zmd_canvas_save(handle, UInt32(wrap), &n, &np) else { fatalError("zmd: out of memory") }
        defer { zmd_free(p) }
        return (String(decoding: UnsafeRawBufferPointer(start: p, count: n), as: UTF8.self), np)
    }

    /// The canvas as a JSON Canvas (`.canvas`) file.
    public func jsonCanvas() -> String {
        var n = 0
        guard let p = zmd_canvas_to_json_canvas(handle, &n) else { fatalError("zmd: out of memory") }
        defer { zmd_free(p) }
        return String(decoding: UnsafeRawBufferPointer(start: p, count: n), as: UTF8.self)
    }

    // MARK: Nodes

    public var nodeCount: Int { zmd_canvas_node_count(handle) }
    public var nodes: [CanvasNode] { (0..<nodeCount).map { node(at: $0) } }

    public func node(at i: Int) -> CanvasNode {
        var n = ZmdCanvasNode()
        precondition(zmd_canvas_node(handle, i, &n) == ZMD_OK, "node index out of range")
        let kind: CanvasNode.Kind
        switch n.type {
        case 0: kind = .text
        case 1: kind = .file
        case 2: kind = .link
        case 3: kind = .group
        default: kind = .other(str(n.type_name) ?? "")
        }
        return CanvasNode(id: str(n.id) ?? "", kind: kind, x: n.x, y: n.y, width: n.width, height: n.height,
                          color: str(n.color), file: str(n.file), subpath: str(n.subpath), url: str(n.url),
                          label: str(n.label), background: str(n.background),
                          backgroundStyle: n.background_style < 0 ? nil : CanvasBackgroundStyle(rawValue: n.background_style))
    }

    public func index(ofNode id: String) -> Int? {
        var s = id
        let i = s.withUTF8 { b in b.withMemoryRebound(to: CChar.self) { zmd_canvas_find_node(handle, $0.baseAddress, $0.count) } }
        return i < 0 ? nil : Int(i)
    }

    /// A text node's document (nil for other types).
    public func document(at i: Int) -> MarkdownDocument? {
        guard let h = zmd_canvas_node_doc(handle, i) else { return nil }
        if let d = docs[h]?.doc { return d }
        // Cards never have frontmatter of their own: the canvas's is the file's.
        let d = MarkdownDocument(borrowing: h, owner: self, options: options.subtracting(.frontmatter))
        if docs.count > 64 && docs.count > nodeCount { docs = docs.filter { $0.value.doc != nil } }
        docs[h] = WeakDocument(doc: d)
        return d
    }

    /// A text node's Markdown (nil for other types).
    public func text(at i: Int) -> String? { document(at: i)?.text }

    /// Add a node on top and return its index; `text` seeds a text node.
    @discardableResult
    public func addNode(_ node: CanvasNode, text: String = "") throws -> Int {
        let r = withNode(node, text: text) { zmd_canvas_add_node(handle, $0) }
        if r < 0 { throw CanvasError(code: Int32(r)) }
        return Int(r)
    }

    /// Replace a node's fields. Its text stays (`text` seeds a node turned
    /// into a text node); a new id is renamed in its edges.
    public func setNode(at i: Int, _ node: CanvasNode, text: String = "") throws {
        let wasDoc = zmd_canvas_node_doc(handle, i)
        let r = withNode(node, text: text) { zmd_canvas_set_node(handle, i, $0) }
        if r != ZMD_OK { throw CanvasError(code: r) }
        if let h = wasDoc, zmd_canvas_node_doc(handle, i) != h {
            docs[h]?.doc?.invalidate()
            docs[h] = nil
        }
    }

    public func setFrame(at i: Int, x: Double, y: Double, width: Double, height: Double) throws {
        let r = zmd_canvas_set_rect(handle, i, x, y, width, height)
        if r != ZMD_OK { throw CanvasError(code: r) }
    }

    /// Node `i`'s extension key (one JSON Canvas doesn't define, such as
    /// `scale`) as compact JSON, or nil when absent.
    public func extra(at i: Int, key: String) -> String? {
        var k = key
        let s = k.withUTF8 { b in b.withMemoryRebound(to: CChar.self) { zmd_canvas_node_extra(handle, i, $0.baseAddress, $0.count) } }
        return str(s)
    }

    /// Set node `i`'s color (a preset "1"–"6" or a hex color), or remove it with nil.
    public func setColor(at i: Int, _ color: String?) throws {
        let r: Int32 = color.map { c in c.withCString { zmd_canvas_set_color(handle, i, $0, c.utf8.count) } } ?? zmd_canvas_set_color(handle, i, nil, 0)
        if r != ZMD_OK { throw CanvasError(code: r) }
    }

    /// Set node `i`'s extension key to a JSON value (written back verbatim),
    /// or remove it with nil.
    public func setExtra(at i: Int, key: String, json: String?) throws {
        var k = key
        let r: Int32 = k.withUTF8 { kb in
            kb.withMemoryRebound(to: CChar.self) { kp in
                guard let j = json else { return zmd_canvas_set_extra(handle, i, kp.baseAddress, kp.count, nil, 0) }
                // withCString: non-NULL even for "" (empty is invalid JSON, not "remove").
                return j.withCString { zmd_canvas_set_extra(handle, i, kp.baseAddress, kp.count, $0, j.utf8.count) }
            }
        }
        if r != ZMD_OK { throw CanvasError(code: r) }
    }

    /// Remove a node and the edges attached to it.
    public func removeNode(at i: Int) {
        precondition(i >= 0 && i < nodeCount, "node index out of range")
        if let h = zmd_canvas_node_doc(handle, i) {
            docs[h]?.doc?.invalidate()
            docs[h] = nil
        }
        precondition(zmd_canvas_remove_node(handle, i) == ZMD_OK, "node index out of range")
    }

    /// Move a node to z-position `to` (0 = bottom).
    public func moveNode(at i: Int, to: Int) {
        precondition(zmd_canvas_move_node(handle, i, max(0, to)) == ZMD_OK, "node index out of range")
    }

    // MARK: Edges

    public var edgeCount: Int { zmd_canvas_edge_count(handle) }
    public var edges: [CanvasEdge] { (0..<edgeCount).map { edge(at: $0) } }

    public func edge(at i: Int) -> CanvasEdge {
        var e = ZmdCanvasEdge()
        precondition(zmd_canvas_edge(handle, i, &e) == ZMD_OK, "edge index out of range")
        return CanvasEdge(id: str(e.id) ?? "", from: str(e.from_node) ?? "", to: str(e.to_node) ?? "",
                          fromSide: CanvasSide(rawValue: e.from_side), toSide: CanvasSide(rawValue: e.to_side),
                          fromEnd: CanvasEnd(rawValue: e.from_end), toEnd: CanvasEnd(rawValue: e.to_end),
                          color: str(e.color), label: str(e.label))
    }

    public func index(ofEdge id: String) -> Int? {
        var s = id
        let i = s.withUTF8 { b in b.withMemoryRebound(to: CChar.self) { zmd_canvas_find_edge(handle, $0.baseAddress, $0.count) } }
        return i < 0 ? nil : Int(i)
    }

    @discardableResult
    public func addEdge(_ edge: CanvasEdge) throws -> Int {
        let r = withEdge(edge) { zmd_canvas_add_edge(handle, $0) }
        if r < 0 { throw CanvasError(code: Int32(r)) }
        return Int(r)
    }

    public func setEdge(at i: Int, _ edge: CanvasEdge) throws {
        let r = withEdge(edge) { zmd_canvas_set_edge(handle, i, $0) }
        if r != ZMD_OK { throw CanvasError(code: r) }
    }

    public func removeEdge(at i: Int) {
        precondition(zmd_canvas_remove_edge(handle, i) == ZMD_OK, "edge index out of range")
    }

    // MARK: Bridging

    private func str(_ s: ZmdStr) -> String? {
        guard let p = s.ptr else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: p, count: s.len), as: UTF8.self)
    }

    private func withNode<R>(_ n: CanvasNode, text: String, _ body: (UnsafePointer<ZmdCanvasNode>) -> R) -> R {
        let pool = CStrings()
        var c = ZmdCanvasNode()
        c.id = pool.str(n.id)
        switch n.kind {
        case .text: c.type = 0
        case .file: c.type = 1
        case .link: c.type = 2
        case .group: c.type = 3
        case .other(let name): c.type = 4; c.type_name = pool.str(name)
        }
        c.background_style = n.backgroundStyle?.rawValue ?? -1
        c.x = n.x; c.y = n.y; c.width = n.width; c.height = n.height
        c.color = pool.str(n.color)
        c.file = pool.str(n.file)
        c.subpath = pool.str(n.subpath)
        c.url = pool.str(n.url)
        c.label = pool.str(n.label)
        c.background = pool.str(n.background)
        c.text = pool.str(text)
        return withExtendedLifetime(pool) { body(&c) }
    }

    private func withEdge<R>(_ e: CanvasEdge, _ body: (UnsafePointer<ZmdCanvasEdge>) -> R) -> R {
        let pool = CStrings()
        var c = ZmdCanvasEdge()
        c.id = pool.str(e.id)
        c.from_node = pool.str(e.fromNode)
        c.to_node = pool.str(e.toNode)
        c.from_side = e.fromSide?.rawValue ?? -1
        c.to_side = e.toSide?.rawValue ?? -1
        c.from_end = e.fromEnd?.rawValue ?? -1
        c.to_end = e.toEnd?.rawValue ?? -1
        c.color = pool.str(e.color)
        c.label = pool.str(e.label)
        return withExtendedLifetime(pool) { body(&c) }
    }
}

private struct WeakDocument { weak var doc: MarkdownDocument? }

/// UTF-8 copies that live as long as the pool (for one C call).
private final class CStrings {
    private var bufs: [UnsafeMutableRawPointer] = []

    func str(_ s: String?) -> ZmdStr {
        guard let s else { return ZmdStr(ptr: nil, len: 0) }
        let u = Array(s.utf8)
        let p = UnsafeMutableRawPointer.allocate(byteCount: max(u.count, 1), alignment: 1)
        if !u.isEmpty { u.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: u.count) } }
        bufs.append(p)
        return ZmdStr(ptr: p.assumingMemoryBound(to: CChar.self), len: u.count)
    }

    deinit { for p in bufs { p.deallocate() } }
}

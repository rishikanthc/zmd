// zmd-demo: parse a file (or stdin) and show what an editor would get —
// an outline, the markup ranges to dim, and the task items.
import Foundation
import Zmd

let args = CommandLine.arguments.dropFirst()
let source: String
if let path = args.first(where: { !$0.hasPrefix("-") }) {
    source = try String(contentsOfFile: path, encoding: .utf8)
} else {
    source = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
}

let doc = MarkdownDocument(source, options: .all)
if args.contains("--html") {
    print(doc.html(), terminator: "")
    exit(0)
}

var depth = 0
var markup = 0
doc.walk { node, event in
    if event == .exit {
        if node.kind.isBlock { depth -= 1 }
        return .continue
    }
    markup += node.markupRanges.count
    if node.kind.isBlock {
        let pad = String(repeating: "  ", count: depth)
        var line = "\(pad)\(node.kind) \(node.outerNSRange)"
        if let l = node.headingLevel { line += " h\(l) \"\(node.text)\"" }
        if let t = node.task { line += " task=\(t) box=\(node.document.nsRange(node.auxRange))" }
        if let lang = node.language { line += " lang=\(lang)" }
        print(line)
        depth += 1
    }
    return .continue
}
print("\(doc.count) nodes, \(markup) markup ranges, \(doc.utf8.count) bytes")

import CZmd
import Foundation

/// A resolved Markdown document as vanilla, semantic HTML: the body alone, or
/// a page with the title block mapped from the front matter. Styling is a
/// theme's: pass its stylesheets and scripts.
///
///     let html = try HTMLPage.render(markdown: text, chrome: .article, styles: ["theme.css"])
///
/// Math is left as TeX (`<span class="math">`) for the page to typeset.
/// Mirrors `zmd.exporters.html.render` (src/exporters/html.zig).
public enum HTMLPage {
    public enum Chrome: UInt32, Sendable {
        /// A whole page: head, title block, body.
        case full = 0
        /// The same as `full` (kept for source compatibility).
        case article = 1
        /// The body alone.
        case body = 2
    }

    public enum RenderError: Error { case failed }

    /// - Parameters:
    ///   - config: optional series YAML that the front matter overrides.
    ///   - slug: unused (kept for source compatibility).
    ///   - head: raw HTML in `<head>`, before the stylesheets.
    ///   - styles: stylesheet URLs, before the document's own `styles:`.
    ///   - scripts: script URLs (deferred), before the document's own `scripts:`.
    public static func render(markdown: String, config: String? = nil, options: MarkdownOptions = .all,
                              chrome: Chrome = .article, slug: String = "", head: String = "",
                              styles: [String] = [], scripts: [String] = []) throws -> String {
        // C strings that live for the call
        var owned: [UnsafeMutablePointer<CChar>?] = []
        defer { owned.forEach { free($0) } }
        func c(_ s: String) -> UnsafePointer<CChar>? {
            let p = strdup(s)
            owned.append(p)
            return UnsafePointer(p)
        }
        let styleArr = styles.map { c($0) }
        let scriptArr = scripts.map { c($0) }
        let slugC = c(slug), headC = c(head)
        let md = Array(markdown.utf8)
        let cfg = config.map { Array($0.utf8) }

        let out: UnsafeMutablePointer<CChar>? = styleArr.withUnsafeBufferPointer { st in
            scriptArr.withUnsafeBufferPointer { sc in
                var page = ZmdPageOptions(chrome: chrome.rawValue, slug: slugC, head: headC,
                                          styles: st.baseAddress, styles_len: st.count,
                                          scripts: sc.baseAddress, scripts_len: sc.count)
                return md.withUnsafeBufferPointer { mdp in
                    mdp.withMemoryRebound(to: CChar.self) { mdc in
                        var n = 0
                        guard let cfg else {
                            return zmd_resolve_html(mdc.baseAddress, mdc.count, nil, 0, options.rawValue, &page, &n)
                        }
                        return cfg.withUnsafeBufferPointer { cp in
                            cp.withMemoryRebound(to: CChar.self) { cc in
                                zmd_resolve_html(mdc.baseAddress, mdc.count, cc.baseAddress, cc.count, options.rawValue, &page, &n)
                            }
                        }
                    }
                }
            }
        }
        guard let out else { throw RenderError.failed }
        defer { zmd_free(out) }
        return String(cString: out)
    }
}

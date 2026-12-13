import Testing
@testable import Zmd

@Test func rendersAnArticlePage() throws {
    let md = """
    ---
    title: A Paper
    author: By *me*
    ---
    ## Intro

    Text with $x$.
    """
    let html = try HTMLPage.render(markdown: md, chrome: .article, head: "<meta name=\"x\">\n", styles: ["theme.css"], scripts: ["theme.js"])
    #expect(html.contains("<meta name=\"x\">\n<link rel=\"stylesheet\" href=\"theme.css\">"))
    #expect(html.contains("<script src=\"theme.js\" defer></script>"))
    #expect(html.contains("<h1 class=\"title\">A Paper</h1>"))
    #expect(html.contains("<p class=\"author\">By <em>me</em></p>"))
    #expect(html.contains("class=\"math\""))
    let body = try HTMLPage.render(markdown: md, chrome: .body)
    #expect(!body.contains("<html") && body.contains("Intro"))
}

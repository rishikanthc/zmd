/* Compiles against the public header and links the static library: checks
 * that header and library agree on layout and that the API works end to end. */
#include "zmd.h"
#include <assert.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

_Static_assert(sizeof(ZmdNode) == 36, "ZmdNode size");
_Static_assert(offsetof(ZmdNode, off) == 12, "ZmdNode.off");
_Static_assert(offsetof(ZmdNode, aux_len) == 32, "ZmdNode.aux_len");
_Static_assert(sizeof(ZmdChange) == 32, "ZmdChange size");
_Static_assert(ZMD_OPT_ALL == 0x1FFFu, "all extensions option ABI");

static const ZmdNode *find(const ZmdNode *n, size_t count, uint16_t kind) {
    for (size_t i = 0; i < count; i++) if (n[i].kind == kind) return &n[i];
    return NULL;
}

static ZmdStr S(const char *s) { ZmdStr r = {s, strlen(s)}; return r; }
static int streq(ZmdStr a, const char *b) { return a.ptr && a.len == strlen(b) && memcmp(a.ptr, b, a.len) == 0; }

/* A canvas: build it, edit a card through its document, save, reload. */
static void canvas_test(void) {
    ZmdCanvas *c = zmd_canvas_new(ZMD_OPT_GFM);
    assert(c);
    ZmdCanvasNode a = {.id = S("a"), .type = ZMD_CANVAS_TEXT, .background_style = -1,
                       .x = 0, .y = 0, .width = 300, .height = 200, .text = S("- one")};
    ZmdCanvasNode b = {.id = S("b"), .type = ZMD_CANVAS_TEXT, .background_style = -1,
                       .x = 400, .y = 0, .width = 300, .height = 200, .text = S("- two")};
    ZmdCanvasNode g = {.id = S("g"), .type = ZMD_CANVAS_GROUP, .background_style = ZMD_BG_COVER,
                       .x = -50, .y = -50, .width = 900, .height = 400, .label = S("Group")};
    assert(zmd_canvas_add_node(c, &a) == 0 && zmd_canvas_add_node(c, &b) == 1 && zmd_canvas_add_node(c, &g) == 2);
    assert(zmd_canvas_add_node(c, &a) == ZMD_EDUPID);
    ZmdCanvasEdge e = {.id = S("e"), .from_node = S("a"), .to_node = S("b"),
                       .from_side = ZMD_SIDE_RIGHT, .to_side = ZMD_SIDE_LEFT, .from_end = -1, .to_end = ZMD_END_ARROW,
                       .label = S("then")};
    assert(zmd_canvas_add_edge(c, &e) == 0);
    ZmdCanvasEdge bad = e;
    bad.id = S("e2");
    bad.to_node = S("nope");
    assert(zmd_canvas_add_edge(c, &bad) == ZMD_ENOTFOUND);

    /* type in card a: an ordinary document edit */
    ZmdDoc *d = zmd_canvas_node_doc(c, 0);
    assert(d && zmd_canvas_node_doc(c, 2) == NULL);
    assert(zmd_doc_edit(d, 5, 0, "\n- three", 8) == ZMD_OK);
    assert(zmd_canvas_set_rect(c, 1, 450, 10, 300, 200) == ZMD_OK);
    assert(zmd_canvas_move_node(c, 2, 0) == ZMD_OK); /* the group to the bottom */

    size_t len = 0, np = 99;
    char *md = zmd_canvas_save(c, 0, &len, &np);
    assert(md && strlen(md) == len && np == 0);
    assert(strncmp(md, "---\ncanvas: jc1.", 16) == 0);
    assert(strstr(md, "- one\n- three\n\n<!-- -->\n\n- two")); /* two lists kept apart */
    zmd_canvas_free(c);

    int err = 0;
    char *msg = NULL;
    c = zmd_canvas_load(md, len, ZMD_OPT_GFM, 0, &err, &msg);
    assert(c && zmd_canvas_node_count(c) == 3 && zmd_canvas_edge_count(c) == 1);
    ZmdCanvasNode n;
    assert(zmd_canvas_node(c, 0, &n) == ZMD_OK && streq(n.id, "g") && n.type == ZMD_CANVAS_GROUP);
    assert(streq(n.label, "Group") && n.background_style == ZMD_BG_COVER && n.text.ptr == NULL);
    int64_t ia = zmd_canvas_find_node(c, "a", 1);
    assert(ia >= 0 && zmd_canvas_node(c, (size_t)ia, &n) == ZMD_OK && streq(n.text, "- one\n- three"));
    assert(zmd_canvas_node(c, (size_t)zmd_canvas_find_node(c, "b", 1), &n) == ZMD_OK && n.x == 450);
    ZmdCanvasEdge ee;
    assert(zmd_canvas_edge(c, 0, &ee) == ZMD_OK && streq(ee.label, "then") && ee.to_end == ZMD_END_ARROW && ee.from_end == -1);
    /* rename a node: its edges follow */
    assert(zmd_canvas_node(c, (size_t)ia, &n) == ZMD_OK);
    n.id = S("a2");
    assert(zmd_canvas_set_node(c, (size_t)ia, &n) == ZMD_OK);
    assert(zmd_canvas_edge(c, 0, &ee) == ZMD_OK && streq(ee.from_node, "a2"));
    char *json = zmd_canvas_to_json_canvas(c, &len);
    assert(json && strstr(json, "\"text\":\"- one\\n- three\""));
    zmd_free(json);
    assert(zmd_canvas_remove_node(c, (size_t)zmd_canvas_find_node(c, "b", 1)) == ZMD_OK);
    assert(zmd_canvas_edge_count(c) == 0);
    zmd_canvas_free(c);

    /* a changed body is refused, with a message */
    md[len - 2] = 'X';
    assert(zmd_canvas_load(md, len, ZMD_OPT_GFM, 0, &err, &msg) == NULL && err == ZMD_ESTALE && msg);
    zmd_free(msg);
    c = zmd_canvas_load(md, len, ZMD_OPT_GFM, ZMD_CANVAS_NO_HASH_CHECK, &err, NULL);
    assert(c);
    zmd_canvas_free(c);
    assert(zmd_canvas_load("---\ncanvas: jc1.@@\n---\n", 22, 0, 0, &err, NULL) == NULL && err == ZMD_ECANVAS);
    zmd_free(md);
}

int main(void) {
    assert(zmd_node_size() == sizeof(ZmdNode));
    ZmdDoc *d = zmd_doc_new(ZMD_OPT_ALL);
    assert(d);
    const char *md =
        "---\nk: v\n---\n# Title\n\n- [x] done **bold**\n\n| a |\n|---|\n| 1 |\n\n"
        "> [!NOTE] Hi\n> body\n\n$$\nx^2\n$$\n\n[[Page]] `c` $y$ <b>h</b> https://x.io\n\n"
        "```zig\nconst a = 1;\n```\n\n<div>\nraw\n</div>\n\n[^1]: note\n";
    assert(zmd_doc_set_text(d, md, strlen(md)) == ZMD_OK);

    size_t n = 0;
    const ZmdNode *nodes = zmd_doc_nodes(d, &n);
    assert(nodes && n > 10 && nodes[0].kind == ZMD_DOCUMENT && nodes[0].parent == ZMD_NONE);
    uint16_t want[] = {ZMD_FRONTMATTER, ZMD_HEADING, ZMD_LIST_ITEM, ZMD_STRONG, ZMD_TABLE_CELL,
                       ZMD_BLOCK_QUOTE, ZMD_MATH_BLOCK, ZMD_WIKILINK, ZMD_CODE_SPAN, ZMD_MATH_SPAN,
                       ZMD_HTML_INLINE, ZMD_AUTOLINK, ZMD_CODE_BLOCK, ZMD_HTML_BLOCK, ZMD_FOOTNOTE_DEF};
    for (size_t i = 0; i < sizeof want / sizeof want[0]; i++) {
        if (!find(nodes, n, want[i])) { fprintf(stderr, "missing kind %u\n", want[i]); return 1; }
    }
    const ZmdNode *item = find(nodes, n, ZMD_LIST_ITEM);
    assert(item->flags == (ZMD_ITEM_TASK | ZMD_ITEM_CHECKED));
    size_t len = 0;
    const char *text = zmd_doc_text(d, &len);
    assert(len == strlen(md) && memcmp(text + item->aux_off, "[x]", 3) == 0);
    const ZmdNode *q = find(nodes, n, ZMD_BLOCK_QUOTE);
    assert(q->flags == ZMD_CALLOUT_NOTE);

    /* Toggle the checkbox by editing one byte, as an editor would. */
    assert(zmd_doc_edit(d, item->aux_off + 1, 1, " ", 1) == ZMD_OK);
    nodes = zmd_doc_nodes(d, &n);
    assert(find(nodes, n, ZMD_LIST_ITEM)->flags == ZMD_ITEM_TASK);
    /* ...and ask what it re-parsed. */
    ZmdChange ch;
    assert(zmd_doc_last_change(d, &ch) == ZMD_OK);
    assert(ch.byte_start <= item->aux_off + 1 && ch.new_byte_end >= item->aux_off + 2 && ch.new_node_end <= n);
    assert(ch.new_byte_end - ch.byte_start == ch.old_byte_end - ch.byte_start); /* one byte for one */
    assert(zmd_doc_last_change(NULL, &ch) == ZMD_EINVAL && zmd_doc_last_change(d, NULL) == ZMD_EINVAL);
    /* Resolve the live parse without parsing again; blocks carry "pos". */
    char *rj = zmd_doc_resolve_json(d, NULL, 0, &len);
    assert(rj && strlen(rj) == len && strstr(rj, "\"kind\":\"heading\",\"pos\":[13,20]"));
    zmd_free(rj);

    char *html = zmd_doc_render_html(d, &len);
    assert(html && strlen(html) == len && strstr(html, "<h1>Title</h1>"));
    zmd_free(html);

    assert(zmd_doc_set_options(d, ZMD_OPT_COMMONMARK) == ZMD_OK);
    nodes = zmd_doc_nodes(d, &n);
    assert(!find(nodes, n, ZMD_TABLE));
    zmd_doc_free(d);

    /* The resolved document as a page: the title block from the front matter. */
    const char *page_md = "---\ntitle: A Paper\nsubtitle: On *things*\n---\n## Intro\n\nText.\n";
    const char *styles[] = {"theme.css"};
    ZmdPageOptions po = {.chrome = ZMD_PAGE_ARTICLE, .styles = styles, .styles_len = 1};
    char *page = zmd_resolve_html(page_md, strlen(page_md), NULL, 0, 0, &po, &len);
    assert(page && strlen(page) == len);
    assert(strstr(page, "<link rel=\"stylesheet\" href=\"theme.css\">"));
    assert(strstr(page, "<h1 class=\"title\">A Paper</h1>") && strstr(page, "<p class=\"subtitle\">On <em>things</em></p>"));
    zmd_free(page);
    char *body = zmd_resolve_html(page_md, strlen(page_md), NULL, 0, 0, NULL, &len);
    assert(body && !strstr(body, "<html") && strstr(body, "Intro"));
    zmd_free(body);
    canvas_test();
    printf("c api ok (%s)\n", zmd_version());
    return 0;
}

/*
 * zmd — fast, robust Markdown parser with a flat, source-mapped AST.
 *
 * The AST is one array of ZmdNode in pre-order: a node's descendants follow
 * it contiguously, its first child (if any) is the next element, and siblings
 * are linked through `next`. Index links use ZMD_NONE for "no node".
 * Node 0 is the document.
 *
 * Every node has two UTF-8 byte ranges into the document text:
 *   content  off/len               heading text, link label, code body ...
 *   outer    outer_off/outer_len   the full extent, markup included
 * outer minus content is the markup an editor dims (`## `, `**`, `[..](..)`).
 *
 * Lifetimes: pointers from zmd_doc_nodes / zmd_doc_text stay valid until the
 * next zmd_doc_set_text / zmd_doc_edit / zmd_doc_set_options / zmd_doc_free on
 * that document. Strings from zmd_doc_render_html are caller-owned: zmd_free.
 * A document must not be used from two threads at once; separate documents
 * are independent.
 */
#ifndef ZMD_H
#define ZMD_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZMD_NONE 0xFFFFFFFFu

/* Node kinds. Values are stable ABI. */
typedef enum ZmdKind {
    /* blocks */
    ZMD_DOCUMENT       = 0,
    ZMD_PARAGRAPH      = 1,
    ZMD_HEADING        = 2,  /* flags & 7 = level; ZMD_HEADING_SETEXT */
    ZMD_BLOCK_QUOTE    = 3,  /* flags = ZmdCallout; aux = callout title */
    ZMD_LIST           = 4,  /* flags = ZMD_LIST_*; aux_off = start number */
    ZMD_LIST_ITEM      = 5,  /* flags = ZMD_ITEM_*; aux = the "[ ]" box */
    ZMD_CODE_BLOCK     = 6,  /* flags = ZMD_CODE_*; aux = info string; children: TEXT per line */
    ZMD_THEMATIC_BREAK = 7,
    ZMD_TABLE          = 8,  /* flags = column count */
    ZMD_TABLE_ROW      = 9,  /* flags = ZMD_ROW_HEADER */
    ZMD_TABLE_CELL     = 10, /* flags = ZmdAlign */
    ZMD_MATH_BLOCK     = 11, /* flags = ZMD_MATH_*; children: TEXT per line */
    ZMD_FRONTMATTER    = 12, /* children: TEXT per line */
    ZMD_FOOTNOTE_DEF   = 13, /* aux = label */
    ZMD_LINK_DEF       = 14, /* content = label; aux = destination */
    ZMD_HTML_BLOCK     = 15, /* children: TEXT per line */
    ZMD_DIV            = 16, /* "::: name {attrs}" container; aux = info string */
    ZMD_ATTRIBUTES     = 17, /* "{attrs}" line; content = the block, braces included */
    ZMD_CAPTION        = 18, /* ": text" after a blank line; aux = trailing {attrs} */
    ZMD_DEF_LIST       = 19, /* children: DEF_TERM, DEF_DESC */
    ZMD_DEF_TERM       = 20, /* aux = trailing {attrs} */
    ZMD_DEF_DESC       = 21, /* children: blocks */

    /* inlines */
    ZMD_TEXT           = 32, /* in code/math/html blocks: flags = leading spaces */
    ZMD_SOFT_BREAK     = 33,
    ZMD_HARD_BREAK     = 34,
    ZMD_EMPH           = 35,
    ZMD_STRONG         = 36,
    ZMD_STRIKETHROUGH  = 37,
    ZMD_CODE_SPAN      = 38, /* children: TEXT pieces per line, join with ' ' */
    ZMD_LINK           = 39, /* aux = destination */
    ZMD_IMAGE          = 40, /* aux = destination; children = alt text */
    ZMD_AUTOLINK       = 41, /* aux = destination; flags = ZMD_AUTOLINK_* */
    ZMD_MATH_SPAN      = 42, /* flags = ZMD_MATH_*; children: TEXT pieces */
    ZMD_WIKILINK       = 43, /* content = label; aux = target */
    ZMD_FOOTNOTE_REF   = 44, /* aux = label */
    ZMD_ENTITY         = 45, /* content = "&amp;" etc. */
    ZMD_HTML_INLINE    = 46, /* children: TEXT pieces, join with '\n' */
    ZMD_SPAN           = 47, /* "[text]{attrs}"; aux = the attribute block */
    ZMD_XREF           = 48  /* "[@id]"; aux = the id */
} ZmdKind;

/* Flags */
#define ZMD_HEADING_SETEXT  (1u << 3)
#define ZMD_LIST_ORDERED    (1u << 0)
#define ZMD_LIST_TIGHT      (1u << 1)
#define ZMD_ITEM_TASK       (1u << 0)
#define ZMD_ITEM_CHECKED    (1u << 1)
#define ZMD_CODE_FENCED     (1u << 0)
#define ZMD_CODE_INDENTED   (1u << 1)
#define ZMD_ROW_HEADER      (1u << 0)
#define ZMD_MATH_LATEX      (1u << 0) /* \( \) or \[ \] delimiters */
#define ZMD_MATH_DISPLAY    (1u << 1)
#define ZMD_AUTOLINK_EMAIL  (1u << 0)
#define ZMD_AUTOLINK_WWW    (1u << 1)

typedef enum ZmdAlign { ZMD_ALIGN_NONE = 0, ZMD_ALIGN_LEFT = 1, ZMD_ALIGN_CENTER = 2, ZMD_ALIGN_RIGHT = 3 } ZmdAlign;

typedef enum ZmdCallout {
    ZMD_CALLOUT_NONE = 0, ZMD_CALLOUT_NOTE = 1, ZMD_CALLOUT_TIP = 2,
    ZMD_CALLOUT_IMPORTANT = 3, ZMD_CALLOUT_WARNING = 4, ZMD_CALLOUT_CAUTION = 5
} ZmdCallout;

/* Parse options */
#define ZMD_OPT_TABLES        (1u << 0)
#define ZMD_OPT_STRIKETHROUGH (1u << 1)
#define ZMD_OPT_TASKLISTS     (1u << 2)
#define ZMD_OPT_AUTOLINKS     (1u << 3) /* bare URLs, www., emails */
#define ZMD_OPT_MATH          (1u << 4)
#define ZMD_OPT_WIKILINKS     (1u << 5)
#define ZMD_OPT_CALLOUTS      (1u << 6)
#define ZMD_OPT_FRONTMATTER   (1u << 7)
#define ZMD_OPT_FOOTNOTES     (1u << 8)
#define ZMD_OPT_ATTRIBUTES    (1u << 9)  /* {attrs} on blocks, cells, rows; [spans]{attrs} */
#define ZMD_OPT_DIVS          (1u << 10) /* ::: fenced containers */
#define ZMD_OPT_DEFLISTS      (1u << 11) /* definition lists and ": caption" */
#define ZMD_OPT_XREFS         (1u << 12) /* [@id] cross-references, [@key; @key2, p. 4] citations */
#define ZMD_OPT_COMMONMARK    0u
#define ZMD_OPT_GFM           (ZMD_OPT_TABLES | ZMD_OPT_STRIKETHROUGH | ZMD_OPT_TASKLISTS | ZMD_OPT_AUTOLINKS)
#define ZMD_OPT_ALL           0x1FFu /* GFM + math, wiki links, callouts, frontmatter, footnotes (bits 0-8) */
#define ZMD_OPT_DOCMA         (ZMD_OPT_GFM | ZMD_OPT_MATH | ZMD_OPT_CALLOUTS | ZMD_OPT_FRONTMATTER | ZMD_OPT_FOOTNOTES | ZMD_OPT_ATTRIBUTES | ZMD_OPT_DIVS | ZMD_OPT_DEFLISTS | ZMD_OPT_XREFS)

/* Return codes */
#define ZMD_OK       0
#define ZMD_ENOMEM  (-1)
#define ZMD_ETOOBIG (-2) /* input >= 4 GiB */
#define ZMD_EINVAL  (-3)

typedef struct ZmdNode {
    uint16_t kind;       /* ZmdKind */
    uint16_t flags;
    uint32_t parent;     /* ZMD_NONE for the document */
    uint32_t next;       /* next sibling or ZMD_NONE */
    uint32_t off;        /* content range (UTF-8 bytes) */
    uint32_t len;
    uint32_t outer_off;  /* full extent, markup included */
    uint32_t outer_len;
    uint32_t aux_off;    /* destination / info string / label / title */
    uint32_t aux_len;
} ZmdNode;

typedef struct ZmdDoc ZmdDoc;

/* Create an empty document. NULL on allocation failure. */
ZmdDoc *zmd_doc_new(uint32_t options);
void    zmd_doc_free(ZmdDoc *doc);

/* Replace the text (UTF-8, `len` bytes, need not be NUL-terminated). */
int zmd_doc_set_text(ZmdDoc *doc, const char *utf8, size_t len);
/* Replace `del_len` bytes at `off` with `ins` (offsets clamped), reparse. */
int zmd_doc_edit(ZmdDoc *doc, size_t off, size_t del_len, const char *ins, size_t ins_len);
int zmd_doc_set_options(ZmdDoc *doc, uint32_t options);

/* What the last set_text / edit / set_options re-parsed. Nodes
 * [node_start, old_node_end) of the previous parse became [node_start,
 * new_node_end), covering bytes [byte_start, old_byte_end) of the old text
 * and [byte_start, new_byte_end) of the new. Outside it the parse is the
 * previous one moved by the edit: offsets at or past old_byte_end by
 * (new_byte_end - old_byte_end), indices at or past old_node_end by
 * (new_node_end - old_node_end); only the document node's length and the
 * `next` of the sibling before the change differ, and `container` (the
 * top-level list, quote, div or footnote the change sits in, or ZMD_NONE):
 * its length, flags and `next`. A change is a run of whole sibling blocks;
 * `full` is 1 when everything was re-parsed. */
typedef struct ZmdChange {
    uint32_t node_start, old_node_end, new_node_end;
    uint32_t byte_start, old_byte_end, new_byte_end;
    uint32_t container; /* the list/quote/div/footnote it sits in, or ZMD_NONE */
    uint32_t full;
} ZmdChange;
int zmd_doc_last_change(const ZmdDoc *doc, ZmdChange *out);

const ZmdNode *zmd_doc_nodes(const ZmdDoc *doc, size_t *count);
const char    *zmd_doc_text(const ZmdDoc *doc, size_t *len);

/* HTML of the current parse, NUL-terminated. Free with zmd_free. */
char *zmd_doc_render_html(ZmdDoc *doc, size_t *len);
void  zmd_free(void *ptr);

/* Parse `utf8` and resolve it: numbering, ids, contents, cross-reference
 * labels, captions, table grids. Returns the resolved document as JSON
 * (zmd.exporters.json; see src/exporters/json.zig). `config_yaml` (may be
 * NULL) is series config the frontmatter is merged over. `options` are
 * ZMD_OPT_* bits; 0 means ZMD_OPT_DOCMA. NUL-terminated, free with zmd_free.
 * NULL on bad config YAML or no memory. */
char *zmd_resolve_json(const char *utf8, size_t len, const char *config_yaml, size_t config_len,
                       uint32_t options, size_t *out_len);
/* The same for a live document's current parse: nothing is parsed again
 * (after edits, resolving costs only the resolve passes). The document's
 * options are the dialect. Block nodes carry "pos": [start, end), their
 * source range in UTF-8 bytes. */
char *zmd_doc_resolve_json(const ZmdDoc *doc, const char *config_yaml, size_t config_len, size_t *out_len);
/* The contents alone of a live document's current parse, as JSON:
 * {"toc": [{"kind", "id", "num", "text", "pos"?}, ...]}, "pos" the source
 * offset (UTF-8 bytes) of the block an entry points at. Runs the resolve
 * passes the contents depend on but exports no body: for an editor that
 * lists the contents as the text changes. Free with zmd_free. */
char *zmd_doc_toc_json(const ZmdDoc *doc, const char *config_yaml, size_t config_len, size_t *out_len);

/* What a page carries besides the document. Strings are NUL-terminated and
 * may be NULL. */
enum {
    ZMD_PAGE_FULL    = 0, /* a whole page: head, title block, body */
    ZMD_PAGE_ARTICLE = 1, /* the same as ZMD_PAGE_FULL (kept for ABI) */
    ZMD_PAGE_BODY    = 2, /* the body alone */
};
typedef struct ZmdPageOptions {
    uint32_t chrome;              /* ZMD_PAGE_* */
    const char *slug;             /* unused (kept for ABI) */
    const char *head;             /* raw HTML in <head>, before the stylesheets */
    const char *const *styles;    /* stylesheet URLs, before the document's own `styles:` */
    size_t styles_len;
    const char *const *scripts;   /* script URLs (deferred), before the document's own `scripts:` */
    size_t scripts_len;
} ZmdPageOptions;

/* Parse and resolve as zmd_resolve_json, then export vanilla, semantic HTML:
 * a whole page (the head, the title block mapped from the front matter) per
 * `page`, or the body alone when `page` is NULL. Styling is the page's
 * (a theme such as docma's adds it). Math is
 * left as TeX (<span class="math">, <div class="math">). NUL-terminated,
 * free with zmd_free. NULL on bad config YAML or no memory. */
char *zmd_resolve_html(const char *utf8, size_t len, const char *config_yaml, size_t config_len,
                       uint32_t options, const ZmdPageOptions *page, size_t *out_len);

/* ---- Canvases (docs/canvas.md) ----
 *
 * An infinite canvas stored as one Markdown file: the body holds every text
 * node's Markdown, a `canvas:` frontmatter key the layout (JSON Canvas 1.0,
 * compressed). A ZmdCanvas is the live model: nodes in z-order (0 = bottom),
 * edges, and one ZmdDoc per text node, edited with the zmd_doc_* calls.
 * Views (ZmdStr, node docs' text) stay valid until the next mutating call on
 * the canvas (or on that node's document). Not thread-safe per canvas. */

#define ZMD_ECANVAS   (-4) /* not a valid canvas (message in *msg) */
#define ZMD_ESTALE    (-5) /* the body changed since the layout was written */
#define ZMD_EDUPID    (-6) /* a node or edge with that id exists */
#define ZMD_ENOTFOUND (-7) /* an edge names a node that doesn't exist */

#define ZMD_CANVAS_NO_HASH_CHECK 1u /* zmd_canvas_load: accept a changed body */

typedef struct ZmdStr { const char *ptr; size_t len; } ZmdStr; /* ptr NULL = absent */

typedef enum ZmdCanvasNodeType {
    ZMD_CANVAS_TEXT = 0, ZMD_CANVAS_FILE = 1, ZMD_CANVAS_LINK = 2, ZMD_CANVAS_GROUP = 3,
    ZMD_CANVAS_OTHER = 4 /* a type JSON Canvas 1.0 doesn't define; see type_name */
} ZmdCanvasNodeType;
enum { ZMD_SIDE_TOP = 0, ZMD_SIDE_RIGHT = 1, ZMD_SIDE_BOTTOM = 2, ZMD_SIDE_LEFT = 3 }; /* -1 = unset */
enum { ZMD_END_NONE = 0, ZMD_END_ARROW = 1 };                                        /* -1 = unset */
enum { ZMD_BG_COVER = 0, ZMD_BG_RATIO = 1, ZMD_BG_REPEAT = 2 };                      /* -1 = unset */

typedef struct ZmdCanvasNode {
    ZmdStr   id;
    uint32_t type;             /* ZmdCanvasNodeType */
    int32_t  background_style; /* ZMD_BG_*, -1 = unset (groups) */
    ZmdStr   type_name;        /* the type as written (ZMD_CANVAS_OTHER) */
    double   x, y, width, height;
    ZmdStr   color;            /* "1".."6" or "#RRGGBB" */
    ZmdStr   file, subpath;    /* file nodes */
    ZmdStr   url;              /* link nodes */
    ZmdStr   label, background;/* groups */
    ZmdStr   text;             /* text nodes: the Markdown (add: initial text) */
} ZmdCanvasNode;

typedef struct ZmdCanvasEdge {
    ZmdStr id, from_node, to_node;
    int8_t from_side, to_side; /* ZMD_SIDE_*, -1 = unset */
    int8_t from_end, to_end;   /* ZMD_END_*, -1 = unset */
    ZmdStr color, label;
} ZmdCanvasEdge;

typedef struct ZmdCanvas ZmdCanvas;

/* An empty canvas; text nodes parse with `options` (ZMD_OPT_*). */
ZmdCanvas *zmd_canvas_new(uint32_t options);
/* A Markdown file → a canvas; a file without `canvas:` opens as one text
 * node. On failure NULL, *err = ZMD_E*, *msg (if msg) a message to zmd_free. */
ZmdCanvas *zmd_canvas_load(const char *utf8, size_t len, uint32_t options, uint32_t flags, int *err, char **msg);
/* A JSON Canvas (.canvas) file → a canvas. */
ZmdCanvas *zmd_canvas_load_json_canvas(const char *json, size_t len, uint32_t options, int *err, char **msg);
void       zmd_canvas_free(ZmdCanvas *c);
int        zmd_canvas_set_options(ZmdCanvas *c, uint32_t options);

/* The Markdown file (over the loaded file's frontmatter; `wrap` > 0 wraps
 * the value). *not_portable (optional): text nodes that may still merge
 * with a neighbor in other Markdown readers (zmd reads each node alone, so
 * nothing is lost). Free with zmd_free. */
char *zmd_canvas_save(const ZmdCanvas *c, uint32_t wrap, size_t *out_len, size_t *not_portable);
/* The canvas as a JSON Canvas (.canvas) file. Free with zmd_free. */
char *zmd_canvas_to_json_canvas(const ZmdCanvas *c, size_t *out_len);

size_t  zmd_canvas_node_count(const ZmdCanvas *c);
int     zmd_canvas_node(const ZmdCanvas *c, size_t i, ZmdCanvasNode *out);
/* A text node's document (NULL otherwise): owned by the canvas, don't free. */
ZmdDoc *zmd_canvas_node_doc(const ZmdCanvas *c, size_t i);
int64_t zmd_canvas_find_node(const ZmdCanvas *c, const char *id, size_t len); /* -1: none */
/* Add on top; strings copied. The new index, or a ZMD_E* code. */
int64_t zmd_canvas_add_node(ZmdCanvas *c, const ZmdCanvasNode *spec);
/* Replace a node's fields (its text stays; `text` seeds a node turned into
 * text). A new id is renamed in its edges. */
int     zmd_canvas_set_node(ZmdCanvas *c, size_t i, const ZmdCanvasNode *spec);
int     zmd_canvas_set_rect(ZmdCanvas *c, size_t i, double x, double y, double width, double height);
/* Extension keys (ones JSON Canvas doesn't define, such as "scale"): the
 * value as compact JSON (ptr NULL: absent); set one to a JSON value, kept
 * verbatim, or remove it with json NULL. A defined key or invalid JSON:
 * ZMD_ECANVAS. */
ZmdStr  zmd_canvas_node_extra(const ZmdCanvas *c, size_t i, const char *key, size_t key_len);
int     zmd_canvas_set_extra(ZmdCanvas *c, size_t i, const char *key, size_t key_len, const char *json, size_t json_len);
/* A node's color: a preset "1"-"6" or a hex color; NULL or empty removes it. */
int     zmd_canvas_set_color(ZmdCanvas *c, size_t i, const char *color, size_t color_len);
int     zmd_canvas_remove_node(ZmdCanvas *c, size_t i); /* and its edges */
int     zmd_canvas_move_node(ZmdCanvas *c, size_t i, size_t to); /* z-order */

size_t  zmd_canvas_edge_count(const ZmdCanvas *c);
int     zmd_canvas_edge(const ZmdCanvas *c, size_t i, ZmdCanvasEdge *out);
int64_t zmd_canvas_find_edge(const ZmdCanvas *c, const char *id, size_t len);
int64_t zmd_canvas_add_edge(ZmdCanvas *c, const ZmdCanvasEdge *spec);
int     zmd_canvas_set_edge(ZmdCanvas *c, size_t i, const ZmdCanvasEdge *spec);
int     zmd_canvas_remove_edge(ZmdCanvas *c, size_t i);

const char *zmd_version(void);
size_t      zmd_node_size(void); /* == sizeof(ZmdNode) */

#ifdef __cplusplus
}
#endif
#endif /* ZMD_H */

// Drives zmd-canvas.wasm the way a web canvas app would: build a canvas,
// type into a card, save the Markdown file, reload it, read the state.
//   zig build test-canvas-wasm      (or: node smoke.mjs path/to/zmd-canvas.wasm)
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";

const path = process.argv[2] ?? new URL("../../zig-out/bin/zmd-canvas.wasm", import.meta.url);
const { instance } = await WebAssembly.instantiate(readFileSync(path), {});
const x = instance.exports;
const enc = new TextEncoder(), dec = new TextDecoder();

/** Copy a string into wasm memory for one call. */
function withStr(s, f) {
  const b = enc.encode(s);
  const p = x.cv_alloc(b.length);
  new Uint8Array(x.memory.buffer, p, b.length).set(b);
  try { return f(p, b.length); } finally { x.cv_free(p, b.length); }
}
const out = () => dec.decode(new Uint8Array(x.memory.buffer, x.cv_out_ptr(), x.cv_out_len()));
const ok = (rc) => { if (rc < 0) throw new Error(`zmd ${rc}: ${out()}`); return rc; };

const GFM = 0b1111; // tables, strikethrough, task lists, autolinks
ok(x.cv_init(GFM));
const a = ok(withStr(JSON.stringify({ id: "a", type: "text", x: 0, y: 0, width: 300, height: 200, text: "# Card\n\n- one" }), x.cv_add_node));
ok(withStr(JSON.stringify({ id: "b", type: "text", x: 400, y: 0, width: 300, height: 200, text: "- two" }), x.cv_add_node));
ok(withStr(JSON.stringify({ id: "l", type: "link", x: 0, y: 300, width: 300, height: 100, url: "https://jsoncanvas.org" }), x.cv_add_node));
ok(withStr(JSON.stringify({ id: "e", fromNode: "a", toNode: "b", toEnd: "arrow", label: "next" }), x.cv_add_edge));
assert.equal(withStr(JSON.stringify({ id: "a", type: "group", x: 0, y: 0, width: 1, height: 1 }), x.cv_add_node), -6); // duplicate id
assert.equal(withStr(JSON.stringify({ id: "e2", fromNode: "a", toNode: "nope" }), x.cv_add_edge), -7); // no such node

// typing in card a (UTF-8 offsets)
ok(x.cv_node_text(a));
const end = enc.encode(out()).length;
ok(withStr("\n- three", (p, n) => x.cv_edit(a, end, 0, p, n)));
ok(x.cv_node_html(a));
assert.equal(out(), "<h1>Card</h1>\n<ul>\n<li>one</li>\n<li>three</li>\n</ul>\n");
ok(x.cv_set_rect(1, 450, 20, 300, 200));

ok(x.cv_save(0));
const md = out();
assert.equal(x.cv_not_portable(), 0);
assert.match(md, /^---\ncanvas: jc1\.[A-Za-z0-9_-]+\n---\n# Card\n\n- one\n- three\n\n<!-- -->\n\n- two\n$/);

ok(withStr(md, (p, n) => x.cv_load(p, n, GFM, 0)));
ok(x.cv_state());
const state = JSON.parse(out());
assert.deepEqual(state.nodes.map((n) => n.id), ["a", "b", "l"]);
assert.equal(state.nodes[0].text, "# Card\n\n- one\n- three");
assert.equal(state.nodes[1].x, 450);
assert.deepEqual(state.edges, [{ id: "e", fromNode: "a", toNode: "b", toEnd: "arrow", label: "next" }]);

// a changed body is refused, with a message
assert.equal(withStr(md + "x", (p, n) => x.cv_load(p, n, GFM, 0)), -5);
assert.match(out(), /changed/);
// a .canvas file opens too
ok(withStr(JSON.stringify(state), (p, n) => x.cv_load_json_canvas(p, n, GFM)));
assert.equal(x.cv_node_count(), 3);
console.log(`canvas wasm ok (${md.length} byte file)`);

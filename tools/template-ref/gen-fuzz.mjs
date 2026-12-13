// Seeded fuzz inputs run through the TS reference.
// usage: TZ=UTC node gen-fuzz.mjs <corpus.jsonl> <out.jsonl> [ref-dir] [count]
import { readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const [corpusPath, outPath, ref = '/tmp/knap-ref', countArg = '2500'] = process.argv.slice(2);
const count = Number(countArg);
const { tokenize, parse, validateVariables, createEngine, standardFilters } = await import(pathToFileURL(`${ref}/dist/index.js`).href);

const engine = createEngine({ filters: standardFilters });
let seed = 0x1234abcd;
const rnd = () => { seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0; return seed / 2 ** 32; };
const pick = a => a[Math.floor(rnd() * a.length)];

const pieces = ['{{', '}}', '{%', '%}', '{#', '#}', '{{-', '-}}', '{%-', '-%}', ' ', ' ', '\n', '\t', '\r\n',
	'if ', 'elseif ', 'else', 'endif', 'for x in ', 'endfor', 'set y = ', 'x', 'items', 'a.b', 'loop.index', '|', ':', '"', "'", '\\', '(', ')',
	'[', ']', '{', '}', ',', '1', '-1.5', '0', '😀', 'é', '日本', ' ', 'selector:', 'selectorHtml:div > p', 'a[href="x"]',
	'==', '!=', '>=', '<', '&&', '||', '??', '=>', '/re/g', '/a\\/b/i', 'upper', 'trim', 'join:", "', 'map:x => x', 'default:"z"',
	'and', 'or', 'not', 'contains', 'true', 'false', 'null', '-', '+', '*', '/', '$', '@', '.', '=', '!', '>'];

function fromPieces() {
	const n = 1 + Math.floor(rnd() * 14);
	let s = '';
	for (let i = 0; i < n; i++) s += pick(pieces);
	return s;
}

const base = [];
for (const line of readFileSync(corpusPath, 'utf8').split('\n')) {
	if (!line) continue;
	const e = JSON.parse(line);
	const t = e.kind === 'render' ? e.template : e.input;
	if (typeof t === 'string' && t.length > 0 && t.length < 240) base.push(t);
}

function mutate(s) {
	const ops = 1 + Math.floor(rnd() * 3);
	for (let i = 0; i < ops; i++) {
		const p = Math.floor(rnd() * (s.length + 1));
		switch (Math.floor(rnd() * 4)) {
			case 0: s = s.slice(0, p) + pick(pieces) + s.slice(p); break;
			case 1: s = s.slice(0, p) + s.slice(p + 1 + Math.floor(rnd() * 3)); break;
			case 2: s = s.slice(0, p) + s.slice(Math.floor(rnd() * (s.length + 1))); break;
			case 3: { const q = Math.floor(rnd() * (s.length + 1)); s = s.slice(0, p) + s.slice(Math.min(p, q), Math.max(p, q)) + s.slice(p); break; }
		}
	}
	return s;
}

// Grammar-based generator: expressions with filters and every argument style.
const idents = ['x', 'title', 'a.b', 'items', 'user.name', 'loop.index', 'tags[0]', 'obj["k"]', 'First name', 'selector:div > p', 'schema:@Type.name', 'n'];
const literals = ['"str"', "'it\\'s'", '"a,b"', '1', '-2', '3.5', '007', 'true', 'false', 'null', '"x":"y"', '"a":"b":"c"', '/re/g', '"/x/i"'];
const argStyles = [
	() => pick(literals), () => pick(literals) + ',' + pick(literals), () => '(' + pick(literals) + ', ' + pick(literals) + ')',
	() => '("a":"b","c":"d")', () => '5:7', () => '1,2,3,5,7:7', () => '2n', () => 'n+3', () => '/', () => '*', () => '-', () => '[0-9]', () => '[a-z]+',
	() => 'item => item.name', () => 'tweet => ({text: tweet.text, n: 1})', () => 'x => "lit"', () => '"old":"new"', () => 'foo', () => 'foo:bar',
	() => '\\n', () => '\\", \\"', () => '(x == 1)', () => '[1', () => ')', () => '', () => 'a b c', () => '"unterminated',
];
const filters = ['upper', 'join', 'replace', 'split', 'slice', 'nth', 'map', 'where', 'table', 'default', 'date', 'callout', 'wikilink', 'nofilter'];
function expr(depth = 0) {
	const r = rnd();
	if (depth > 3 || r < 0.35) return rnd() < 0.7 ? pick(idents) : pick(literals);
	if (r < 0.6) { let e = expr(depth + 1); const n = 1 + Math.floor(rnd() * 3); for (let i = 0; i < n; i++) { e += ' | ' + pick(filters); if (rnd() < 0.7) e += ':' + pick(argStyles)(); } return e; }
	if (r < 0.7) return expr(depth + 1) + ' ?? ' + expr(depth + 1);
	if (r < 0.8) return expr(depth + 1) + ' ' + pick(['and', 'or', '&&', '||', '==', '!=', '<', '>=', 'contains']) + ' ' + expr(depth + 1);
	if (r < 0.88) return pick(['not ', '!']) + expr(depth + 1);
	if (r < 0.94) return '(' + expr(depth + 1) + ')';
	return expr(depth + 1) + pick(['[0]', '.k', '["a"]', '[x]', '.', '[', '[]']);
}
function template() {
	const r = rnd();
	const e = expr();
	if (r < 0.5) return `{{ ${e} }}`;
	if (r < 0.6) return `a {{ ${e} }} b\n{{ ${expr()} }}`;
	if (r < 0.75) return `{% if ${e} %}\n  y {{ ${expr()} }}\n{% elseif ${expr()} %}\nz\n{% else %}\nw\n{% endif %}\n`;
	if (r < 0.85) return `{% for i in ${e} %}\n- {{ i }}\n{% endfor %}`;
	if (r < 0.93) return `{% set v = ${e} %}{{ v }}`;
	return `{% if ${e} %}{% for i in x %}{{ ${expr()} }}{% endfor %}{% endif %}`;
}

const seen = new Set();
const out = [];
function add(input, options) {
	const key = input + '\u0000' + JSON.stringify(options ?? null);
	if (seen.has(key) || input.length > 400) return;
	seen.add(key);
	if (!options) out.push(JSON.stringify({ kind: 'tokenize', input, ...tokenize(input) }));
	{ const r = parse(input, options); out.push(JSON.stringify({ kind: 'parse', input, options, ...r, variableWarnings: validateVariables(r.ast) })); }
}
for (let i = 0; i < count; i++) add(fromPieces());
for (let i = 0; i < count; i++) add(mutate(pick(base)));
for (let i = 0; i < count * 2; i++) add(template());
for (let i = 0; i < count; i++) add(mutate(template()));
// Limits: nesting depth, template length, invalid limits.
for (let d = 1; d <= 12; d++) {
	add('{{ ' + '('.repeat(d) + 'x' + ')'.repeat(d) + ' }}', { maxDepth: 6 });
	add('{{ ' + 'not '.repeat(d) + 'x }}', { maxDepth: 5 });
	add('{% if a %}'.repeat(d) + 'x' + '{% endif %}'.repeat(d), { maxDepth: 4 });
	add('{{ x' + ' ?? y'.repeat(d) + ' }}', { maxDepth: 5 });
	add('{{ x' + '.a'.repeat(d) + ' }}', { maxDepth: 5 });
	add('{{ x' + ' | upper'.repeat(d) + ' }}', { maxDepth: 5 });
	add('{{ a' + '[b'.repeat(d) + ']'.repeat(d) + ' }}', { maxDepth: 5 });
}
for (const o of [{ maxTemplateLength: 5 }, { maxTemplateLength: 12 }, { maxDepth: 0 }, { maxDepth: 300 }, { maxOperations: 0 }, { maxOutputLength: -1 }, { maxValueLength: 1.5 }, { maxTemplateLength: 1 }, { maxDepth: 256 }, {}]) {
	for (const input of ['{{ x }}', 'héllo 😀 {{ x }}', '', 'abc']) add(input, o);
}
// Render fuzz: random templates against a pool of variables.
const varPool = [
	{ x: 'hello', title: 'T', a: { b: 'deep', k: 1 }, items: ['one', 'two', 'three'], n: 3, user: { name: 'Ann' }, tags: ['t1', 't2'], obj: { k: 'v' } },
	{ x: '', title: 'Line\r\nbreak', a: { b: null }, items: [], n: 0, user: {}, tags: [] },
	{ x: 42, title: '  padded  ', a: { b: [1, 2] }, items: [{ n: 1 }, { n: 2 }], n: -1.5, user: { name: 'Bo', 'x-y': 2 }, tags: ['solo'], '{{wrapped}}': 'W' },
	{ x: true, items: 'not-array', n: '3', a: 'str', 'First name': 'Zed', loop: 5, '1': 'one', '10': 'ten' },
	{ x: [1, 2, 3], items: ['[1,2]', '"q"'], title: '😀 émoji', user: { name: 'Çelik' }, n: 1e21, a: { b: { c: 'x' } } },
];
const noFilterExpr = (d = 0) => {
	const r = rnd();
	if (d > 2 || r < 0.5) return rnd() < 0.7 ? pick(['x', 'title', 'a.b', 'items', 'user.name', 'loop.index', 'tags[0]', 'obj["k"]', 'n', 'items[1]', 'a.b.c', 'missing', 'First name', 'loop.length', 'i', 'i_index', 'wrapped']) : pick(['"str"', '1', '-2', '3.5', 'true', 'false', 'null', '"3"', '0', '""']);
	if (r < 0.65) return noFilterExpr(d + 1) + ' ?? ' + noFilterExpr(d + 1);
	if (r < 0.9) return noFilterExpr(d + 1) + ' ' + pick(['and', 'or', '&&', '||', '==', '!=', '<', '>', '>=', '<=', 'contains']) + ' ' + noFilterExpr(d + 1);
	if (r < 0.95) return pick(['not ', '!']) + noFilterExpr(d + 1);
	return '(' + noFilterExpr(d + 1) + ')';
};
function renderTemplate() {
	const nl = rnd() < 0.3 ? '\r\n' : '\n';
	const e = noFilterExpr();
	const r = rnd();
	const body = () => `${pick(['', '  ', '- '])}{{ ${noFilterExpr()} }}${pick(['', ' tail'])}`;
	if (r < 0.2) return `A {{ ${e} }} B`;
	if (r < 0.4) return `{% if ${e} %}${nl}${body()}${nl}{% elseif ${noFilterExpr()} %}${nl}${body()}${nl}{% else %}${nl}${body()}${nl}{% endif %}${nl}end`;
	if (r < 0.6) return `{% for i in ${e} %}${nl}${body()}${nl}{% endfor %}${nl}after`;
	if (r < 0.7) return `{% for i in items %}${nl}{% if i ${pick(['==', 'contains', '!='])} "two" %}${nl}${body()}${nl}{% endif %}${nl}{% endfor %}`;
	if (r < 0.8) return `{% set v = ${e} %}${nl}{{ v }}${nl}{% for j in items %}{{ v }}{{ j }}{% endfor %}`;
	if (r < 0.9) return `x${nl}  {% if ${e} %}${nl}  yes${nl}  {% endif %}${nl}y`;
	return `{# note #}{{ ${e} }}${pick(['', ' '])}{% if ${noFilterExpr()} %}z{% endif %}{# c #}  tail`;
}
const renderOpts = [undefined, undefined, undefined, { trimOutput: true }, { limits: { maxOperations: 40 } }, { limits: { maxOutputLength: 12 } }, { limits: { maxDepth: 3 } }, { limits: { maxValueLength: 30 } }];
for (let i = 0; i < count * 2; i++) {
	const template = renderTemplate();
	const variables = pick(varPool);
	const options = pick(renderOpts);
	const key = 'R' + template + JSON.stringify(variables) + JSON.stringify(options ?? null);
	if (seen.has(key)) continue;
	seen.add(key);
	const r = await engine.render(template, { variables: structuredClone(variables) }, options);
	out.push(JSON.stringify({ kind: 'render', template, variables, options, ...r }));
}
writeFileSync(outPath, out.join('\n') + '\n');
console.error(`fuzz: ${out.length / 2} inputs`);

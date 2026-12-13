// Mutates recorded filter-using render cases (swapping variable values and
// tweaking templates) and records the TS reference's results.
// usage: TZ=UTC node gen-filter-fuzz.mjs <corpus.jsonl> <out.jsonl> [ref-dir] [variants-per-case]
import { readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const [corpusPath, outPath, ref = '/tmp/knap-ref', variantsArg = '12'] = process.argv.slice(2);
const variants = Number(variantsArg);
const { parse, createEngine, standardFilters } = await import(pathToFileURL(`${ref}/dist/index.js`).href);
const nStd = Object.keys(standardFilters).length;
const engine = createEngine({ filters: standardFilters });

let seed = 0x51ed270b;
const rnd = () => { seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0; return seed / 2 ** 32; };
const pick = a => a[Math.floor(rnd() * a.length)];

const valuePool = [
	'', ' ', 'hello world', '  padded  ', 'a,b,c', '["a","b"]', '[1,2,3]', '[]', '{}', '{"a":1,"b":{"c":2}}', '[{"n":1},{"n":2}]',
	'<p>Hello <b>world</b></p>', '<div class="x" id="y"><a href="/z">link</a><img src="i.png" alt="pic"></div>',
	'2024-01-15', '2024-01-15T10:30:00Z', '2024-01-15 10:30', '1 January 2024', 'January 5, 2023', 'PT1H30M', 'P1DT2H', '90', '3661',
	'12345.678', '-3', '1e3', '0', '3.14159', 'ünïcödé 日本語 😀', 'snake_case_text', 'camelCaseText', 'PascalCaseText', 'kebab-case-text', 'Title Case Here',
	'https://example.com/a b?x=1&y=é', 'a/b\\c:d*e?f"g<h>i|j', 'line1\nline2\n', '[[wiki link]]', '**bold** _it_ `code` [l](http://u)', '# Heading\n\ntext',
	'The quick brown fox jumps over the lazy dog many times today', 'x'.repeat(120), 'a\tb', 'null', 'undefined', 'true',
	0, 1, -1, 2, 3.14, 1e21, 100, 0.5, -0.5, 1234567.891, true, false, null,
	[], ['a'], ['b', 'a', 'c', 'a'], [3, 1, 2], [{ n: 1, k: 'x' }, { n: 2, k: 'y' }, { n: 3, k: 'x' }], [[1, 2], [3]], ['a', null, ''], ['1', '10', '2'],
	[{ name: 'Ann', tags: ['t'], n: 5 }, { name: 'Bo', tags: [], n: 7 }], ['x,y', 'z'], [' a ', 'B '],
	{}, { a: 1 }, { name: 'x', tags: ['t', 'u'], nested: { k: 'v' } }, { b: 2, a: 1, 10: 'ten', 2: 'two' }, { date: '2024-01-15', n: 3 },
];

const filtersIn = (node, acc) => {
	if (!node || typeof node !== 'object') return;
	if (Array.isArray(node)) { for (const n of node) filtersIn(n, acc); return; }
	if (node.type === 'filter') acc.add(node.name);
	for (const v of Object.values(node)) filtersIn(v, acc);
};

const base = [];
for (const line of readFileSync(corpusPath, 'utf8').split('\n')) {
	if (!line) continue;
	const e = JSON.parse(line);
	if (e.kind !== 'render' || e.hasResolver || e.engineFilters !== nStd || e.allowRegex === false) continue;
	if (typeof e.template !== 'string' || e.template.length > 600) continue;
	const used = new Set();
	filtersIn(parse(e.template).ast, used);
	if (used.size === 0) continue;
	base.push(e);
}

const insertions = ['|trim', '|upper', '|first', '|length', '|join', '|reverse', '|compact', '|unique', '|sort', '|list', '|split:","', '|slice:0,2', '|default:"x"'];
function mutateTemplate(t) {
	const m = t.match(/\{\{[^}]*\}\}/g);
	if (!m || rnd() < 0.5) return t;
	const target = pick(m);
	const ins = pick(insertions);
	const replaced = target.replace(/\s*\}\}$/, `${ins} }}`);
	return t.replace(target, replaced);
}
function mutateVariables(vars) {
	const out = structuredClone(vars);
	const keys = Object.keys(out);
	if (keys.length === 0) return out;
	const n = 1 + Math.floor(rnd() * Math.min(2, keys.length));
	for (let i = 0; i < n; i++) out[pick(keys)] = structuredClone(pick(valuePool));
	return out;
}

const seen = new Set();
const lines = [];
let skipped = 0;
async function run(template, variables, options) {
	const r = await engine.render(template, { variables: structuredClone(variables) }, options);
	return r;
}
for (const e of base) {
	for (let v = 0; v < variants; v++) {
		const template = v % 3 === 2 ? mutateTemplate(e.template) : e.template;
		const variables = v === 0 ? e.variables : mutateVariables(e.variables);
		const options = v === 0 ? e.options : undefined;
		const key = template + '\u0000' + JSON.stringify(variables) + JSON.stringify(options ?? null);
		if (seen.has(key)) continue;
		seen.add(key);
		const a = await run(template, variables, options);
		const b = await run(template, variables, options);
		if (JSON.stringify(a) !== JSON.stringify(b)) { skipped++; continue; }
		const used = new Set();
		filtersIn(parse(template).ast, used);
		lines.push(JSON.stringify({ kind: 'render', template, variables, options, filters: [...used], ...a }));
	}
}
writeFileSync(outPath, lines.join('\n') + '\n');
console.error(`filter fuzz: ${lines.length} cases from ${base.length} bases (${skipped} unstable dropped)`);

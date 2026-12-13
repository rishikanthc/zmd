// Replays the recorded corpus through the TS reference and writes golden outputs.
// usage: TZ=UTC node gen-golden.mjs <corpus.jsonl> <out.jsonl> [ref-dir]
import { readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const [corpusPath, outPath, ref = '/tmp/knap-ref'] = process.argv.slice(2);
const knap = await import(pathToFileURL(`${ref}/dist/index.js`).href);
const { tokenize, parse, createEngine, standardFilters, validateVariables } = knap;
const nStd = Object.keys(standardFilters).length;
const engine = createEngine({ filters: standardFilters });

const seen = new Set();
const entries = [];
for (const line of readFileSync(corpusPath, 'utf8').split('\n')) {
	if (!line || seen.has(line)) continue;
	seen.add(line);
	entries.push(JSON.parse(line));
}

async function run(e) {
	if (e.kind === 'tokenize') return { input: e.input, ...tokenize(e.input) };
	if (e.kind === 'parse') { const r = parse(e.input, e.options); return { input: e.input, options: e.options, ...r, variableWarnings: validateVariables(r.ast) }; }
	if (e.kind === 'render') {
		if (e.hasResolver || e.engineFilters !== nStd || e.allowRegex === false) return null;
		const r = await engine.render(e.template, { variables: structuredClone(e.variables) }, e.options);
		return { template: e.template, variables: e.variables, options: e.options, ...r };
	}
	return null;
}

const out = [];
let skipped = 0, unstable = 0;
for (const e of entries) {
	const a = await run(e);
	if (a === null) { skipped++; continue; }
	const b = await run(e);
	const sa = JSON.stringify(a);
	if (sa !== JSON.stringify(b)) { unstable++; continue; }
	out.push(JSON.stringify({ kind: e.kind, ...a }));
}
writeFileSync(outPath, out.join('\n') + '\n');
console.error(`golden: ${out.length} kept, ${skipped} skipped (non-standard engine), ${unstable} unstable`);

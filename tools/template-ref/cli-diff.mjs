// Runs CLI scenarios against the TS reference CLI (knap) and `zmd template`, and compares
// stdout, stderr, exit status and written files. The reference's output is renamed
// first (knap -> zmd template), and --version is not compared.
// usage: node cli-diff.mjs <zmd-binary> [ref-dir]
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readdirSync, readFileSync, statSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { rebrandHelp } from './rebrand-help.mjs';

const [zigArg, refArg = '/tmp/knap-ref'] = process.argv.slice(2);
if (!zigArg) {
	console.error('usage: node cli-diff.mjs <zmd-binary> [ref-dir]');
	process.exit(2);
}
// Each scenario runs in its own temp directory, so relative paths must be resolved first.
const zigBin = resolve(zigArg);
const ref = resolve(refArg);
const refCli = join(ref, 'dist/cli.js');

const fixtures = {
	'template.md': '# {{ title | upper }}\n{{ content }}',
	'plain.md': 'Hello {{ name }}!\n',
	'article.json': JSON.stringify({ title: 'Hello', content: 'Body', name: 'Ann' }),
	'bad.json': '{invalid',
	'array.json': '[1,2]',
	'people.json': JSON.stringify([{ name: 'Ann', title: 'A' }, { name: 'Bo', title: 'B' }]),
	'people.csv': 'name,title\nAnn,A\n"Bo, Jr.","B ""x"""\n',
	'dupes.csv': 'name,title\nAnn,A\nann,B\n',
	'badcsv.csv': 'name,title\nAnn\n',
	'folder/one.json': JSON.stringify({ name: 'One' }),
	'folder/two.JSON': JSON.stringify({ name: 'Two' }),
	'folder/skip.txt': 'x',
	'existing/1.md': 'old',
};

const cases = [
	[[]], [['--help']], [['render', '-h']], [['validate', '--help']], [['--version']], [['-v']],
	[['help']], [['help', 'syntax']], [['help', 'filters']], [['help', 'tags']], [['help', 'tag', 'for']], [['help', 'tag', 'nope']],
	[['help', 'filter', 'upper']], [['help', 'filter', 'nope']], [['help', 'filter', 'html_to_json']], [['help', 'bogus']], [['help', '--data', 'x']],
	[['render', '-t', 'Static text']], [['render', '-t', '']],
	[['render', '-t', '{{ title }}|{{ flag }}|{{ empty }}|{{ query }}', '--set', 'title=First', '--data-json', '{"title":"Base","flag":true,"empty":"value"}', '--set', 'title=Last', '--set', 'flag=false', '--set', 'empty=', '--set', 'query=a=b']],
	[['render', '-t', '{{ First name }}', '--set', 'First name=Ada']],
	[['render', '-t', '{% if enabled %}{{ user.name }}: {{ items }} ({{ count }}){% endif %}', '--data-json', '{"enabled":true,"user":{"name":"Hi"},"items":["a","b"],"count":2}']],
	[['render', 'template.md', '-d', 'article.json']],
	[['render', '-t', '{{ items | join:", " }} {{ n | calc:"+1" }} {{ d | date:"YYYY-MM-DD" }}', '--data-json', '{"items":["a","b"],"n":2,"d":"2024-03-05"}']],
	[['render', '-t', '{{ x | uppper }}']], [['validate', '-t', '{{ x | uppper }}']], [['validate', '-t', '{{ x | slice:"a" }}']], [['render', '-t', '{{ x | slice:"a" }}', '--set', 'x=y']],
	[['render', '-t', '{{ v | replace:"a":"b" | upper }}', '--set', 'v=banana']],
	[['render', '-t', '{{ v | table }}', '--data-json', '{"v":[{"a":1,"b":2}]}']],
	[['batch', 'template.md', '--data', 'people.json', '--output-dir', 'outf']],
	[['batch', '-t', '{{ title }}', '--data', 'people.json', '--output-dir', 'outg', '--filename', '{{ name | safe_name | lower }}.md']],
	[['render', 'plain.md', '-d', 'article.json']], [['render', 'plain.md', '--data', 'article.json', '-o', 'note.md']],
	[['render', '-t', 'Body', '-o', 'nested/notes/note.md']],
	[['render', '-t', '{{ title', '-o', 'invalid/note.md']],
	[['render', '-', '-d', 'article.json'], '{{ title }}'], [['render', '-d', 'article.json'], '{{ title }}'],
	[['render', 'plain.md', '--data', '-', '--output', '-'], '{"name":"Piped"}'],
	[['render', 'template.md', '-t', 'text']], [['render', '-t', 'text', '-d', 'article.json', '--data-json', '{}']],
	[['render', '-', '--data', '-']], [['render', '--data', '-']], [['render', '-t', 'text', '--set', 'invalid']], [['render', '-t', 'text', '--set', '=value']],
	[['render', '-t', 'one', '--template', 'two']], [['render', 'one.md', 'two.md']], [['unknown']], [['render', '--unknown']], [['render', '--template']],
	[['render', '-t', 'x', '-d']], [['render', '-t', '-x']], [['render', '--overwrite=1', '-t', 'x']], [['render', '-t', 'x', '--output-dir', 'o']],
	[['render', '-t', 'x', '--data-json', '{invalid']], [['render', '-t', 'x', '--data-json', 'null']], [['render', '-t', 'x', '--data-json', '[]']], [['render', '-t', 'x', '--data-json', '"s"']],
	[['render', '-t', 'x', '-d', 'bad.json']], [['render', '-t', 'x', '-d', 'array.json']], [['render', '-t', 'x', '-d', 'missing.json']], [['render', 'missing.md']],
	[['render', '-t', '{{ unknownvar }}x']], [['render', '-t', '{% for x in nope %}{% endfor %}ok']], [['render', '-t', '{% if x %}']], [['render', '-t', '{{ x | nofilter }}']],
	[['validate', '-t', '{{ title }}']], [['validate', '-t', '{{ title | nofilter }}']], [['validate', '-t', '{% if x %}']], [['validate', 'plain.md']], [['validate'], '{{ a }}'],
	[['validate', '-t', 'x', '--data-json', '{}']],
	[['batch', 'plain.md', '--data', 'people.json', '--output-dir', 'out1']],
	[['batch', 'plain.md', '--data', 'people.csv', '--output-dir', 'out2']],
	[['batch', 'plain.md', '--data', 'folder', '--output-dir', 'out3']],
	[['batch', '-t', 'Hi {{ name }}', '--data', 'people.json', '--output-dir', 'out4', '--filename', '{{ name }}-{{ title }}.md']],
	[['batch', '-t', 'Hi {{ name }}', '--data', 'people.json', '--output-dir', 'out5', '--dry-run']],
	[['batch', '-t', 'Hi', '--data', 'people.json', '--output-dir', 'existing']],
	[['batch', '-t', 'Hi', '--data', 'people.json', '--output-dir', 'existing', '--overwrite']],
	[['batch', '-t', 'Hi', '--data', 'dupes.csv', '--output-dir', 'out6', '--filename', '{{ name }}.md']],
	[['batch', '-t', 'Hi', '--data', 'badcsv.csv', '--output-dir', 'out7']],
	[['batch', '-t', 'Hi', '--data', 'article.json', '--output-dir', 'out8']],
	[['batch', '-t', 'Hi', '--data-json', '[{"a":1},{"a":2}]', '--output-dir', 'out9']],
	[['batch', '-t', 'Hi', '--data-json', '[{"a":" x"}]', '--output-dir', 'out10', '--filename', '{{ a }}.md']],
	[['batch', '-t', 'Hi', '--data-json', '[{"a":""}]', '--output-dir', 'out11', '--filename', '{{ a }}.md']],
	[['batch', '-t', 'Hi', '--data-json', '[{"a":"x/y"}]', '--output-dir', 'out12', '--filename', '{{ a }}.md']],
	[['batch', '-t', 'Hi', '--data-json', '[{"a":"con"}]', '--output-dir', 'out13', '--filename', '{{ a }}.txt']],
	[['batch', '-t', 'Hi', '--data-json', '[{"a":"x"}]', '--output-dir', 'out14', '--filename', '.{{ a }}']],
	[['batch', '-t', 'Hi', '--data-json', '[{"a":"x"}]']], [['batch', '-t', 'Hi', '--output-dir', 'o']], [['batch', '-t', 'Hi', '--data-json', '[]', '--output-dir', 'o']],
	[['batch', '-t', 'Hi', '--data', 'x.csv', '--output-dir', 'o', '--output', 'f']], [['batch', '-t', 'Hi', '--data-json', '[{}]', '--output-dir', 'o', '--format', 'xml']],
	[['batch', '-t', 'Hi', '--data-json', '[{}]', '--output-dir', 'o', '--format', 'csv']], [['batch', '-t', 'Hi', '--data', 'folder', '--output-dir', 'o', '--format', 'csv']],
	[['batch', '-t', 'Hi', '--data-json', '[{}]', '--output-dir', 'template.md']], [['batch', '-t', 'Hi', '--data-json', '[{}]', '--output-dir', 'template.md/sub']],
];

function setup(dir) {
	for (const [name, content] of Object.entries(fixtures)) {
		const p = join(dir, name);
		mkdirSync(join(p, '..'), { recursive: true });
		writeFileSync(p, content);
	}
}
function snapshot(dir, prefix = '') {
	const out = {};
	for (const e of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
		const p = join(dir, e.name);
		if (e.isDirectory()) Object.assign(out, snapshot(p, prefix + e.name + '/'));
		else out[prefix + e.name] = readFileSync(p, 'utf8');
	}
	return out;
}
function run(cmd, args, input, cwd) {
	const r = spawnSync(cmd[0], [...cmd.slice(1), ...args], { input: input ?? '', encoding: 'utf8', cwd, timeout: 20000 });
	if (r.error) {
		console.error(`failed to run ${cmd[0]}: ${r.error.message}`);
		process.exit(2);
	}
	return { status: r.status, stdout: r.stdout, stderr: r.stderr };
}

// The reference's output as `zmd template` words it.
function rename(r) {
	const fix = t => rebrandHelp(t)
		.replace(/^knap: /gm, 'zmd template: ')
		.replace('requires DOM globals and the knap/html library preset; it is not available in the CLI.', 'needs a DOM and is not available in the CLI.');
	return { ...r, stdout: fix(r.stdout), stderr: fix(r.stderr) };
}

let failures = 0;
for (const [args, input] of cases) {
	const a = mkdtempSync(join(tmpdir(), 'knap-ref-'));
	const b = mkdtempSync(join(tmpdir(), 'zmd-template-'));
	setup(a); setup(b);
	const ra = rename(run(['node', refCli], args, input, a));
	const rb = run([zigBin, 'template'], args, input, b);
	if (args[0] === '--version' || args[0] === '-v') ra.stdout = rb.stdout;
	const fa = snapshot(a), fb = snapshot(b);
	const same = ra.status === rb.status && ra.stdout === rb.stdout && ra.stderr === rb.stderr && JSON.stringify(fa) === JSON.stringify(fb);
	if (!same) {
		failures++;
		console.log(`DIFF ${JSON.stringify(args)} input=${JSON.stringify(input ?? '')}`);
		if (ra.status !== rb.status) console.log(`  status ref=${ra.status} zig=${rb.status}`);
		if (ra.stdout !== rb.stdout) console.log(`  stdout ref=${JSON.stringify(ra.stdout).slice(0, 300)}\n         zig=${JSON.stringify(rb.stdout).slice(0, 300)}`);
		if (ra.stderr !== rb.stderr) console.log(`  stderr ref=${JSON.stringify(ra.stderr).slice(0, 400)}\n         zig=${JSON.stringify(rb.stderr).slice(0, 400)}`);
		if (JSON.stringify(fa) !== JSON.stringify(fb)) console.log(`  files ref=${JSON.stringify(Object.keys(fa).filter(k => !(k in fixtures)))} zig=${JSON.stringify(Object.keys(fb).filter(k => !(k in fixtures)))}`);
	}
	rmSync(a, { recursive: true, force: true });
	rmSync(b, { recursive: true, force: true });
}
console.log(`${cases.length} scenarios, ${failures} differ`);
process.exit(failures ? 1 : 0);

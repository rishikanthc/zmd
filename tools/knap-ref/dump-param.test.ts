// Run inside the reference scratch dir (see regen.sh): dumps parser-utils behaviour.
import { test } from 'vitest';
import { writeFileSync } from 'node:fs';
import * as u from '../src/parser-utils';

let seed = 0x9e3779b1;
const rnd = () => { seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0; return seed / 2 ** 32; };
const pick = <T,>(a: T[]) => a[Math.floor(rnd() * a.length)];
const pieces = ['"', "'", '\\', '(', ')', '[', ']', '{', '}', ',', ':', '|', ' ', 'a', 'b c', '1', '-2.5', '1e3', '0x1', 'true', 'null', '"x"', "'y'", '"a,b"', '\\"', '\\,', '\\n', '\\\\', 'é', '😀', '/re/g', '=>', '\t', '1.', '007', '-0', '1e400'];

test('dump param helpers', () => {
	const inputs = new Set<string>(['', ' ', '()', '(a)', '(a, b)', '("a","b")', '"a,b"', "'x'", '"x', 'a:b', '"a":"b"', '(a:b, c)']);
	for (let i = 0; i < 6000; i++) {
		let s = '';
		const n = 1 + Math.floor(rnd() * 9);
		for (let j = 0; j < n; j++) s += pick(pieces);
		inputs.add(s);
	}
	const out: string[] = [];
	for (const input of inputs) {
		const rec: Record<string, unknown> = { input };
		rec.unwrapParamList = u.unwrapParamList(input);
		rec.unquoteParamToken = u.unquoteParamToken(input);
		rec.decodeParamEscapes = u.decodeParamEscapes(input);
		rec.cleanParamToken = u.cleanParamToken(input);
		rec.unquoteScalarParam = u.unquoteScalarParam(input) ?? null;
		rec.cleanScalarParam = u.cleanScalarParam(input) ?? null;
		rec.splitParams = u.splitParams(input);
		rec.splitParamList = u.splitParamList(input);
		rec.normalizeParamList = u.normalizeParamList(input);
		rec.splitParamPair = u.splitParamPair(input);
		rec.parseTypedParams = u.parseTypedParams(input) ?? null;
		out.push(JSON.stringify(rec));
	}
	writeFileSync(process.env.PARAM_OUT ?? '/tmp/param-golden.jsonl', out.join('\n') + '\n');
});

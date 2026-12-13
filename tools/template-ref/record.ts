import { appendFileSync } from 'node:fs';
export function record(kind: string, payload: Record<string, unknown>) {
	const file = process.env.KNAP_RECORD;
	if (!file) return;
	try {
		const line = JSON.stringify({ kind, ...payload });
		if (JSON.stringify(JSON.parse(line)) !== line) return;
		appendFileSync(file, line + '\n');
	} catch {}
}

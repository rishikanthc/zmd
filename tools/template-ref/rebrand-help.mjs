// Rewrites the reference CLI's help text for zmd: the `knap` command becomes
// `zmd template`, and prose that names the engine names zmd. Example data and
// outputs are left alone. Columns of `knap ...  description` lines are re-aligned.
// Keep in step with gen-help.mjs, which applies this to every captured topic.

const PROSE = [
	['Render a Knap template', 'Render a template'],
	['Knap template syntax', 'Template syntax'],
	['included in Knap.', 'included in zmd.'],
	['accepted by Knap;', 'accepted by zmd;'],
	['Knap supports the six', 'zmd supports the six'],
	['plugins that Knap does not enable', 'plugins that zmd does not enable'],
	['Knap does not support', 'zmd does not support'],
];

const CMD = /\bknap(?= (?:help|render|batch|validate|--help)\b)/g;
const ROW = /^( +)(knap \S.*?)( {2,})(\S.*)$/;

export function rebrandHelp(text) {
	const lines = text.split('\n');
	// Re-align each run of consecutive `  knap cmd   description` rows.
	for (let i = 0; i < lines.length; ) {
		if (!ROW.test(lines[i])) { i++; continue; }
		let j = i;
		const rows = [];
		while (j < lines.length && ROW.test(lines[j])) rows.push(lines[j++].match(ROW));
		const col = Math.max(...rows.map(([, ind, cmd, gap]) => Math.max(ind.length + cmd.length + gap.length, ind.length + cmd.replace(CMD, 'zmd template').length + 2)));
		rows.forEach(([, ind, cmd, , desc], k) => {
			const head = ind + cmd.replace(CMD, 'zmd template');
			lines[i + k] = head + ' '.repeat(col - head.length) + desc;
		});
		i = j;
	}
	let out = lines.join('\n').replace(CMD, 'zmd template');
	for (const [from, to] of PROSE) out = out.split(from).join(to);
	return out;
}

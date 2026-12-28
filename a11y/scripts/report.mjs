import { readFileSync, writeFileSync, existsSync } from 'node:fs';

const IN = 'report/findings.jsonl';
const OUT = 'report/findings.md';
if (!existsSync(IN)) {
  console.error('No findings file; did the tests run?');
  process.exit(1);
}

const rows = readFileSync(IN, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l));
const merged = new Map();
for (const r of rows) {
  const k = [r.page, r.kind, r.rule, r.selector].join('|');
  const m = merged.get(k) || { ...r, themes: new Set() };
  m.themes.add(r.theme);
  merged.set(k, m);
}

const byPage = new Map();
for (const m of merged.values()) byPage.set(m.page, [...(byPage.get(m.page) || []), m]);

const known = [
  ['avatar menu label', (r) => r.rule === 'button-name' && /avatar/.test(r.selector)],
  ['footer contrast', (r) => r.rule === 'color-contrast' && /footer/.test(r.selector)],
  ['page h1', (r) => r.rule === 'page-has-heading-one'],
  ['select names', (r) => r.rule === 'select-name'],
];

const lines = ['# catalog-web accessibility findings', '', '## Known items', ''];
for (const [label, test] of known) {
  const hits = [...merged.values()].filter(test);
  const pages = [...new Set(hits.map((h) => h.page))].join(', ');
  lines.push(`- ${label}: ${hits.length ? `STILL FAILING on ${pages}` : 'resolved'}`);
}
for (const [page, items] of [...byPage].sort()) {
  lines.push('', `## ${page}`, '');
  for (const f of items.sort((a, b) => a.rule.localeCompare(b.rule))) {
    lines.push(`- **${f.rule}** (${f.impact}, ${[...f.themes].join('/')}) \`${f.selector}\``,
      `  ${f.help}. Fix: ${f.fix || 'see ' + (f.helpUrl || 'axe docs')}`);
  }
}
writeFileSync(OUT, lines.join('\n') + '\n');
console.log(`${merged.size} findings across ${byPage.size} pages -> a11y/${OUT}`);

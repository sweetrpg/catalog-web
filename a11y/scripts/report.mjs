import { readFileSync, writeFileSync, existsSync } from 'node:fs';

const IN = 'report/findings.jsonl';
const OUT = 'report/findings.md';
if (!existsSync(IN)) {
  console.error('No findings file; did the tests run?');
  process.exit(1);
}

const all = readFileSync(IN, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l));
const scanned = new Set(all.filter((r) => r.kind === 'scanned').map((r) => r.page));
const rows = all.filter((r) => r.kind !== 'scanned');
const merged = new Map();
for (const r of rows) {
  const k = [r.page, r.kind, r.rule, r.selector].join('|');
  const m = merged.get(k) || { ...r, themes: new Set() };
  m.themes.add(r.theme);
  merged.set(k, m);
}

const byPage = new Map();
for (const m of merged.values()) byPage.set(m.page, [...(byPage.get(m.page) || []), m]);

// [label, matches a finding, pages that must have been axe-scanned (null = any page)]
const known = [
  ['avatar menu label', (r) => r.rule === 'button-name' && /avatar/.test(r.selector), null],
  ['footer contrast', (r) => r.rule === 'color-contrast' && /footer/.test(r.selector), null],
  ['page h1', (r) => r.rule === 'page-has-heading-one', null],
  ['select names', (r) => r.rule === 'select-name', ['volumes/new', 'volumes/edit']],
];

const lines = ['# catalog-web accessibility findings', '', `Axe-scanned pages: ${[...scanned].sort().join(', ') || 'none'}`, '', '## Known items', ''];
for (const [label, test, required] of known) {
  const hits = rows.filter(test);
  const missing = required ? required.filter((p) => !scanned.has(p)) : (scanned.size ? [] : ['any page']);
  let state;
  if (hits.length) state = `STILL FAILING on ${[...new Set(hits.map((h) => h.page))].join(', ')}`;
  else if (missing.length) state = `not scanned (${missing.join(', ')})`;
  else state = 'resolved';
  lines.push(`- ${label}: ${state}`);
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

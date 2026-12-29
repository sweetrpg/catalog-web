import AxeBuilder from '@axe-core/playwright';
import { appendFileSync, mkdirSync } from 'node:fs';
import { dirname } from 'node:path';

export const FINDINGS = 'report/findings.jsonl';
const TAGS = ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa'];

export function record(finding) {
  mkdirSync(dirname(FINDINGS), { recursive: true });
  appendFileSync(FINDINGS, JSON.stringify(finding) + '\n');
}

/** Node-side CSS.escape for ids in recorded selectors. */
export const cssEscape = (s) => s.replace(/[^\w-]/g, '\\$&').replace(/^\d/, (d) => `\\3${d} `);

/** Forces the theme key catalog-web reads in base.leaf before first paint. */
export async function applyTheme(context, theme) {
  await context.addInitScript((t) => {
    try { localStorage.setItem('sweetrpg_theme_v1', t); } catch (e) { /* storage blocked */ }
  }, theme);
}

/** Aborts every non-GET/HEAD request so a scan can never change state on the target. */
export async function blockWrites(context) {
  await context.route('**/*', (route) => {
    const m = route.request().method();
    return m === 'GET' || m === 'HEAD' ? route.continue() : route.abort();
  });
}

/** Throws when the browser landed on a login page (saved session expired or lacks access). */
export function assertNotLogin(page) {
  const url = page.url();
  const u = new URL(url);
  if (/\/(login|authorize|u\/login)/.test(u.pathname + u.search) || /auth0\.com/.test(u.host)) {
    throw new Error(`Redirected to login at ${url}. Storage state expired: run "make a11y-login".`);
  }
}

/** Opens a page; returns null (and records a note) when it can't be reached. */
export async function open(page, name, path, theme) {
  const resp = await page.goto(path, { waitUntil: 'networkidle' });
  assertNotLogin(page);
  const status = resp ? resp.status() : 0;
  if (status >= 400) {
    record({ page: name, path, theme, kind: 'unreachable', rule: `http-${status}`, impact: 'n/a',
      selector: path, help: `Page returned HTTP ${status}; not scanned`, fix: 'Check the account roles and that the record exists.' });
    return null;
  }
  return resp;
}

export async function scanAxe(page, name, path, theme) {
  record({ page: name, path, theme, kind: 'scanned' });
  const { violations } = await new AxeBuilder({ page }).withTags(TAGS).analyze();
  for (const v of violations) {
    for (const n of v.nodes) {
      record({ page: name, path, theme, kind: 'axe', rule: v.id, impact: v.impact,
        selector: n.target.join(' '), help: v.help, helpUrl: v.helpUrl,
        fix: (n.failureSummary || '').split('\n').slice(0, 3).join(' ').trim() });
    }
  }
  return violations.length;
}

/** First link on `listPath` whose href matches `re`; used to find a real record id. */
export async function firstLink(page, listPath, re) {
  await page.goto(listPath, { waitUntil: 'networkidle' });
  assertNotLogin(page);
  const hrefs = await page.$$eval('a[href]', (as) => as.map((a) => a.getAttribute('href')));
  return hrefs.find((h) => re.test(h)) || null;
}

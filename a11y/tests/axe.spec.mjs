import { test } from '@playwright/test';
import { applyTheme, blockWrites, open, scanAxe, record } from './helpers.mjs';
import { resolvePages } from './pages.mjs';

test('axe scan of catalog-web pages', async ({ page, context }, testInfo) => {
  const theme = testInfo.project.metadata.theme;
  await applyTheme(context, theme);
  await blockWrites(context);
  const pages = await resolvePages(page);
  for (const p of pages) {
    if (await open(page, p.name, p.path, theme)) {
      await scanAxe(page, p.name, p.path, theme);
    }
  }
  const wanted = ['volume detail', 'volumes/edit', 'combined review'];
  for (const w of wanted) {
    if (!pages.some((p) => p.name === w)) {
      record({ page: w, path: '', theme, kind: 'unreachable', rule: 'no-record', impact: 'n/a',
        selector: '', help: 'No record found to open; not scanned', fix: 'Create or seed a record the account can see.' });
    }
  }
});

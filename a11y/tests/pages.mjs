import { firstLink } from './helpers.mjs';

const B = '/catalog';
const entities = ['publishers', 'studios', 'licenses', 'persons'];

/** Resolves the page list against the live site, discovering record ids from list pages. */
export async function resolvePages(page) {
  const pages = [
    { name: 'catalog browse', path: `${B}/browse` },
    { name: 'my submissions', path: `${B}/my-submissions` },
    { name: 'review queue', path: `${B}/review-queue` },
    { name: 'volumes/new', path: `${B}/volumes/new` },
  ];

  const volume = await firstLink(page, `${B}/browse`, new RegExp(`^${B}/volumes/[^/?#]+$`));
  if (volume && !volume.endsWith('/new')) {
    pages.push({ name: 'volume detail', path: volume });
    pages.push({ name: 'volumes/edit', path: `${volume}/edit` });
  }

  const combined = await firstLink(page, `${B}/review-queue`, new RegExp(`^${B}/review-queue/[^/]+/[^/]+/combined$`));
  if (combined) pages.push({ name: 'combined review', path: combined });

  for (const e of entities) {
    pages.push({ name: `${e}/new`, path: `${B}/${e}/new` });
    const detail = await firstLink(page, `${B}/${e}`, new RegExp(`^${B}/${e}/[^/?#]+$`));
    if (detail && !/\/(new|bulk-add)$/.test(detail)) pages.push({ name: `${e}/edit`, path: `${detail}/edit` });
  }
  return pages;
}

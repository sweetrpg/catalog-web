import { test } from '@playwright/test';
import { applyTheme, blockWrites, cssEscape, open, record } from './helpers.mjs';
import { resolvePages } from './pages.mjs';

const MAX_TABS = 250;
const FOCUSABLE = 'a[href],button,input,select,textarea,summary,[tabindex]';

/** Describes the active element, its focus ring, and whether an ancestor clips the ring. */
const describeActive = () => {
  const el = document.activeElement;
  if (!el || el === document.body) return null;
  const sel = (e) => e.tagName.toLowerCase() + (e.id ? `#${CSS.escape(e.id)}` : '') +
    (e.classList.length ? '.' + [...e.classList].slice(0, 2).join('.') : '');
  const cs = getComputedStyle(el);
  const ow = parseFloat(cs.outlineWidth) || 0;
  const ring = (cs.outlineStyle !== 'none' && ow > 0) || (cs.boxShadow && cs.boxShadow !== 'none');
  const reach = ow + (parseFloat(cs.outlineOffset) || 0) + 2;
  const r = el.getBoundingClientRect();
  let clippedBy = null;
  for (let p = el.parentElement; p && p !== document.documentElement; p = p.parentElement) {
    const o = getComputedStyle(p);
    if (/hidden|clip|auto|scroll/.test(o.overflowX + o.overflowY)) {
      const pr = p.getBoundingClientRect();
      if (r.left - reach < pr.left || r.right + reach > pr.right || r.top - reach < pr.top || r.bottom + reach > pr.bottom) {
        clippedBy = sel(p);
        break;
      }
    }
  }
  if (!el.dataset.a11yIdx) el.dataset.a11yIdx = `late-${++window.__a11yN}`;
  return { sel: sel(el), idx: el.dataset.a11yIdx, ring: !!ring, clippedBy };
};

/** Every control that should be reachable: visible, enabled, not tabindex=-1. */
const reachableControls = (focusable) => {
  window.__a11yN = window.__a11yN || 0;
  return [...document.querySelectorAll(focusable)].filter((e) => {
    const r = e.getBoundingClientRect();
    const cs = getComputedStyle(e);
    return !e.disabled && e.tabIndex >= 0 && cs.visibility !== 'hidden' && cs.display !== 'none' &&
      !e.closest('dialog:not([open]),[hidden]') && r.width > 0 && r.height > 0;
  }).map((e) => {
    e.dataset.a11yIdx = `i${++window.__a11yN}`;
    return { idx: e.dataset.a11yIdx, html: e.outerHTML.slice(0, 80) };
  });
};

async function tabWalk(page, ctx) {
  const expected = await page.evaluate(reachableControls, FOCUSABLE);
  await page.evaluate(() => { document.activeElement?.blur(); window.scrollTo(0, 0); });
  const visited = new Set();
  let last = null;
  let repeats = 0;
  for (let i = 0; i < MAX_TABS; i++) {
    await page.keyboard.press('Tab');
    const d = await page.evaluate(describeActive);
    if (!d) break; // focus left the document: normal wrap to browser chrome
    if (visited.has(d.idx) && d.idx !== last) break; // wrapped around to the start
    repeats = d.idx === last ? repeats + 1 : 0;
    last = d.idx;
    if (repeats >= 2) {
      record({ ...ctx, kind: 'keyboard', rule: 'focus-trap', impact: 'serious', selector: d.sel,
        help: 'Tab does not move focus past this element', fix: 'Remove the key handler or tabindex logic that keeps focus here.' });
      return;
    }
    if (visited.has(d.idx)) continue;
    visited.add(d.idx);
    if (!d.ring) {
      record({ ...ctx, kind: 'keyboard', rule: 'focus-not-visible', impact: 'serious', selector: d.sel,
        help: 'No visible focus indicator (no outline or box-shadow)', fix: 'Add a :focus-visible outline with 3:1 contrast.' });
    }
    if (d.clippedBy) {
      record({ ...ctx, kind: 'keyboard', rule: 'focus-ring-clipped', impact: 'moderate', selector: d.sel,
        help: `Focus ring is cut off by ancestor ${d.clippedBy}`, fix: 'Use a negative outline-offset or give the ancestor padding or overflow: visible.' });
    }
  }
  for (const e of expected) {
    if (visited.has(e.idx)) continue;
    record({ ...ctx, kind: 'keyboard', rule: 'not-in-tab-order', impact: 'serious', selector: e.html,
      help: 'Control is visible but Tab never reached it', fix: 'Make it focusable and keep it in DOM order.' });
  }
}

async function fileInputs(page, ctx) {
  for (const input of await page.$$('input[type=file]')) {
    const id = await input.getAttribute('id');
    const ok = await input.evaluate((el) => {
      const cs = getComputedStyle(el);
      const label = el.id ? document.querySelector(`label[for="${el.id}"]`) : el.closest('label');
      const focusable = cs.display !== 'none' && cs.visibility !== 'hidden' && el.tabIndex >= 0;
      return focusable || (label && label.tabIndex >= 0);
    });
    if (ok) continue;
    record({ ...ctx, kind: 'keyboard', rule: 'file-input-unreachable', impact: 'serious',
      selector: id ? `input#${cssEscape(id)}` : 'input[type=file]', help: 'File input and its label cannot receive keyboard focus',
      fix: 'Hide the input visually (clip) instead of display:none, or give the label tabindex=0 and an Enter/Space handler.' });
  }
}

async function dialogs(page, ctx) {
  const seen = new Set();
  for (const t of await page.$$('[data-confirm-dialog]')) {
    const id = await t.getAttribute('data-confirm-dialog');
    if (seen.has(id)) continue;
    const untested = (reason) => record({ ...ctx, kind: 'untested', rule: 'dialog-not-tested', impact: 'n/a',
      selector: `dialog#${cssEscape(id)}`, help: `Dialog not tested: ${reason}`, fix: 'Check it by hand.' });
    if (!(await t.isVisible()) || !(await t.isEnabled())) { untested('trigger is hidden or disabled'); continue; }
    // Submit buttons and anything inside a form could post on Enter; never fire those.
    if (await t.evaluate((el) => el.type === 'submit' || !!el.closest('form'))) { untested('trigger is a submit button or inside a form'); continue; }
    seen.add(id);
    const flag = (rule, help, fix) => record({ ...ctx, kind: 'keyboard', rule, impact: 'serious', selector: `dialog#${cssEscape(id)}`, help, fix });
    await t.focus();
    await page.keyboard.press('Enter');
    if (!(await page.evaluate((i) => document.getElementById(i)?.open === true, id))) {
      flag('dialog-not-opened', 'Enter on the trigger did not open the dialog', 'Check the trigger handler for keyboard activation.');
      continue;
    }
    for (let i = 0; i < 8; i++) {
      await page.keyboard.press('Tab');
      if (!(await page.evaluate((x) => !!document.getElementById(x)?.contains(document.activeElement), id))) {
        flag('dialog-focus-escape', 'Tab moved focus outside the open dialog', 'Open it with showModal() so focus stays inside.');
        break;
      }
    }
    await page.keyboard.press('Escape');
    if (!(await page.evaluate((i) => document.getElementById(i)?.open !== true, id))) {
      flag('dialog-escape', 'Escape does not close the dialog', 'Use <dialog>.showModal() or handle keydown Escape.');
      await page.evaluate((i) => document.getElementById(i).close(), id);
      continue;
    }
    if (!(await t.evaluate((el) => document.activeElement === el))) {
      flag('dialog-focus-not-restored', 'Focus did not return to the trigger after Escape', 'Re-focus the opener when the dialog closes.');
    }
  }
}

/** Types a no-match query in each entity picker, opens the "Create new" popup, and checks the dialog. */
async function entityPopups(page, ctx) {
  const pickers = page.locator('[data-entity-picker][data-can-create="true"]');
  for (let n = 0; n < await pickers.count(); n++) {
    const picker = pickers.nth(n);
    const type = await picker.getAttribute('data-entity-type');
    const where = `[data-entity-picker][data-entity-type="${type}"]`;
    const flag = (rule, help, fix, selector = where) =>
      record({ ...ctx, kind: 'keyboard', rule, impact: 'serious', selector, help, fix });
    const untested = (help) => record({ ...ctx, kind: 'untested', rule: 'popup-not-tested', impact: 'n/a',
      selector: where, help: `Not tested: ${help}`, fix: 'Check it by hand.' });
    const add = picker.locator('.chip-add-trigger');
    if (!(await add.isVisible())) continue;
    await add.focus();
    await page.keyboard.press('Enter');
    await picker.locator('.picker-filter').fill('zzqx no match a11y');
    const row = picker.locator('.picker-create-new');
    if (!(await row.waitFor({ state: 'visible', timeout: 3000 }).then(() => true, () => false))) {
      untested('the Create new row did not appear');
      continue;
    }
    if (await row.evaluate((el) => el.tabIndex < 0 && !el.getAttribute('role'))) {
      flag('create-row-not-keyboard-operable', '"Create new" row is a plain list item: no role, not focusable, click-only',
        'Make it a role=option/button with tabindex, arrow-key selection, and Enter handling.', `[data-entity-type="${type}"] .picker-create-new`);
    }
    await row.click();
    const overlay = page.locator(`[data-entity-create-popup][data-entity-type="${type}"]`).first();
    if (!(await overlay.waitFor({ state: 'visible', timeout: 3000 }).then(() => true, () => false))) {
      untested('the Create popup did not open');
      continue;
    }
    const oid = await overlay.getAttribute('id');
    const sel = `#${cssEscape(oid)}`;
    const inside = () => page.evaluate((i) => !!document.getElementById(i)?.contains(document.activeElement), oid);
    const within = (fn, arg) => page.waitForFunction(fn, arg, { timeout: 1500 }).then(() => true, () => false);
    if (!(await within((i) => document.getElementById(i)?.contains(document.activeElement), oid))) {
      flag('popup-focus-not-moved', 'Focus stayed outside the popup when it opened', 'Focus the name field on open.', sel);
    }
    for (let i = 0; i < 10; i++) {
      await page.keyboard.press('Tab');
      if (!(await inside())) { flag('popup-focus-escape', 'Tab moved focus out of the open popup', 'Trap focus inside the role=dialog while it is open.', sel); break; }
    }
    await page.keyboard.press('Escape');
    if (!(await within((i) => document.getElementById(i)?.hidden === true, oid))) {
      flag('popup-escape', 'Escape does not close the popup', 'Handle keydown Escape on the dialog.', sel);
      await page.evaluate((i) => { document.getElementById(i).hidden = true; }, oid);
      continue;
    }
    if (!(await within(() => document.activeElement && document.activeElement !== document.body, null))) {
      flag('popup-focus-not-restored', 'Focus fell to <body> after the popup closed', 'Return focus to the picker input or add button.', sel);
    }
  }
}

test('keyboard pass', async ({ page, context }, testInfo) => {
  test.skip(testInfo.project.metadata.theme !== 'light', 'keyboard behavior is theme independent');
  await applyTheme(context, 'light');
  await blockWrites(context);
  for (const p of await resolvePages(page)) {
    if (!(await open(page, p.name, p.path, 'light'))) continue;
    const ctx = { page: p.name, path: p.path, theme: 'light' };
    await tabWalk(page, ctx);
    await fileInputs(page, ctx);
    await dialogs(page, ctx);
    if (p.name === 'volumes/new') await entityPopups(page, ctx);
  }
});

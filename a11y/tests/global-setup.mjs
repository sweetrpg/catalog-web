import { mkdirSync, statSync, writeFileSync } from 'node:fs';
import { STORAGE } from '../playwright.config.mjs';
import { dirname } from 'node:path';
import { FINDINGS } from './helpers.mjs';

/** Starts each run with an empty findings file. */
export default function globalSetup() {
  const mode = statSync(STORAGE).mode;
  if (mode & 0o077) {
    throw new Error(`${STORAGE} is readable by group/other (mode ${(mode & 0o777).toString(8)}). Run: chmod 600 "${STORAGE}"`);
  }
  mkdirSync(dirname(FINDINGS), { recursive: true });
  writeFileSync(FINDINGS, '');
}

import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { FINDINGS } from './helpers.mjs';

/** Starts each run with an empty findings file. */
export default function globalSetup() {
  mkdirSync(dirname(FINDINGS), { recursive: true });
  writeFileSync(FINDINGS, '');
}

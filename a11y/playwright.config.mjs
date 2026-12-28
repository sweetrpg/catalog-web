import { defineConfig } from '@playwright/test';
import { homedir } from 'node:os';
import { join } from 'node:path';

export const BASE_URL = (process.env.A11Y_BASE_URL || 'https://dev.sweetrpg.com').replace(/\/$/, '');
export const STORAGE = process.env.A11Y_STORAGE || join(homedir(), '.config', 'sweetrpg', 'a11y-storage.json');

const project = (theme) => ({
  name: theme,
  metadata: { theme },
  use: { colorScheme: theme, storageState: STORAGE },
});

export default defineConfig({
  testDir: './tests',
  globalSetup: './tests/global-setup.mjs',
  workers: 1,
  timeout: 90_000,
  reporter: [['list'], ['html', { outputFolder: 'report/playwright', open: 'never' }]],
  outputDir: 'report/artifacts',
  use: { baseURL: BASE_URL, viewport: { width: 1280, height: 900 }, trace: 'off' },
  projects: [project('light'), project('dark')],
});

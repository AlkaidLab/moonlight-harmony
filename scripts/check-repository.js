#!/usr/bin/env node
/*
 * Repository hygiene checks shared by local development and CI.
 */

const { execFileSync } = require('child_process');
const { readFileSync } = require('node:fs');
const { resolve } = require('node:path');

function checkAppIdentity() {
  const read = file => readFileSync(resolve(__dirname, '..', file));
  const app = 'AppScope/resources/base';
  const entry = 'entry/src/main/resources/base';
  const label = (base, key) => JSON.parse(read(`${base}/element/string.json`).toString())
    .string.find(item => item.name === key)?.value;
  const name = label(app, 'app_name');
  const brand = read('entry/src/main/ets/common/AppBrand.ets').toString()
    .match(/export const APP_NAME\s*=\s*['"]([^'"]+)['"]/);
  if (!name || name !== label(entry, 'EntryAbility_label') || name !== brand?.[1]) {
    throw new Error('AppScope, EntryAbility and APP_NAME must use the same display name.');
  }
  for (const file of ['app_icon.png', 'app_icon_background.png', 'app_icon_foreground.png']) {
    if (!read(`${app}/media/${file}`).equals(read(`${entry}/media/${file}`))) {
      throw new Error(`AppScope and entry must use the same ${file}.`);
    }
  }
}

function findIgnoredTrackedFiles() {
  return execFileSync('git', ['ls-files', '-ci', '--exclude-standard'], {
    encoding: 'utf8'
  }).trim();
}

try {
  const ignoredFiles = findIgnoredTrackedFiles();
  if (ignoredFiles) {
    console.error('Tracked files must not match .gitignore:');
    console.error(ignoredFiles);
    process.exit(1);
  }

  checkAppIdentity();
  console.log('Repository hygiene checks passed.');
} catch (error) {
  const message = error instanceof Error ? error.message : String(error);
  console.error(`Repository hygiene checks failed: ${message}`);
  process.exit(1);
}

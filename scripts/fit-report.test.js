// Tests for scripts/fit-report.js: shot ids split into screen, size and theme; grouping, counts and the summary.
'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { readReport, splitId, group, summary, html } = require('./fit-report');

test('splits a shot id with and without a suffix', () => {
  assert.deepStrictEqual(splitId('settings_p360_dark'), { screen: 'settings', size: 'p360', theme: 'dark' });
  assert.deepStrictEqual(splitId('settings-editing_end_tablet_light'), { screen: 'settings-editing_end', size: 'tablet', theme: 'light' });
});

test('skips a torn line', () => {
  assert.strictEqual(readReport('{"id":"a_p360_dark"}\n{"id":"b_p3').length, 1);
});

test('groups by screen, sorts by size and counts findings', () => {
  const rows = [
    { id: 'files_desktop_dark', errors: [], truncated: [], small: [] },
    { id: 'files_p360_light', errors: [], truncated: ['Long name'], small: ['a', 'b'] },
    { id: 'files_p360_dark', errors: ['overflow'], truncated: [], small: ['a'] },
    { id: 'arrange_p360_dark', errors: [], truncated: [], small: [] },
  ];
  const g = group(rows, ['p360', 's22', 'p412x13', 'tablet', 'desktop']);
  assert.deepStrictEqual(g.map(x => x.screen), ['arrange', 'files']);
  assert.deepStrictEqual(g[1].shots.map(s => s.id), ['files_p360_dark', 'files_p360_light', 'files_desktop_dark']);
  assert.strictEqual(g[1].small, 3);
  const md = summary(g);
  assert.match(md, /2 screens: 3 tap targets under 48 dp \(phone sizes\), 1 truncated texts, 1 layout errors/);
  assert.match(md, /\| files \| 3 \| 1 \| 1 \|/);
  assert.doesNotMatch(md, /\| arrange \|/);
  assert.match(html(g), /files_p360_dark\.png/);
});

test('escapes text in the contact sheet', () => {
  const g = group([{ id: 'x_p360_dark', errors: ['<b>'], truncated: [], small: [] }], ['p360']);
  assert.doesNotMatch(html(g), /<li><b>/);
});

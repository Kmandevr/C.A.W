// Layout fit report: turns app/test/layout_fit_test.dart's FIT_SHOTS output (report.jsonl and screenshots) into a
// contact sheet (index.html, every screen at every size side by side) and a markdown summary of what needs fixing.
'use strict';
const fs = require('fs');
const path = require('path');

const esc = s => String(s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

/** Reads report.jsonl's lines; a malformed line is skipped, not fatal. */
function readReport(text) {
  const rows = [];
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    try { rows.push(JSON.parse(line)); } catch { /* a torn last line */ }
  }
  return rows;
}

/** Splits a shot id (`<screen>[_<suffix>]_<size>_<theme>`) into the screen and the size and theme. */
function splitId(id) {
  const parts = id.split('_');
  const theme = parts.pop();
  const size = parts.pop();
  return { screen: parts.join('_'), size, theme };
}

/** One entry per screen, its shots in size order, with the counts of small targets, truncated text and errors. */
function group(rows, sizes) {
  const by = new Map();
  for (const r of rows) {
    const { screen, size, theme } = splitId(r.id);
    if (!by.has(screen)) by.set(screen, { screen, shots: [], small: 0, truncated: 0, errors: 0 });
    const g = by.get(screen);
    g.shots.push({ id: r.id, size, theme, small: r.small || [], truncated: r.truncated || [], errors: r.errors || [] });
    g.small += (r.small || []).length;
    g.truncated += (r.truncated || []).length;
    g.errors += (r.errors || []).length;
  }
  const rank = s => { const i = sizes.indexOf(s.size); return (i < 0 ? sizes.length : i) * 2 + (s.theme === 'light' ? 1 : 0); };
  for (const g of by.values()) g.shots.sort((a, b) => rank(a) - rank(b));
  return [...by.values()].sort((a, b) => a.screen.localeCompare(b.screen));
}

function summary(groups) {
  const total = k => groups.reduce((n, g) => n + g[k], 0);
  const out = [
    '## Layout fit',
    '',
    `${groups.length} screens: ${total('small')} tap targets under 48 dp (phone sizes), ${total('truncated')} truncated texts, ${total('errors')} layout errors.`,
    '',
  ];
  const worst = groups.filter(g => g.small || g.truncated || g.errors)
    .sort((a, b) => (b.errors - a.errors) || (b.small - a.small) || (b.truncated - a.truncated));
  if (worst.length) {
    out.push('| Screen | Under 48 dp | Truncated | Errors |', '|---|---:|---:|---:|');
    for (const g of worst) out.push(`| ${g.screen} | ${g.small} | ${g.truncated} | ${g.errors} |`);
  }
  return out.join('\n') + '\n';
}

function html(groups) {
  const list = items => items.length ? `<ul>${items.map(t => `<li>${esc(t)}</li>`).join('')}</ul>` : '';
  const shot = s => `<figure><a href="${esc(s.id)}.png"><img loading="lazy" src="${esc(s.id)}.png" alt="${esc(s.id)}"></a>` +
    `<figcaption>${esc(s.size)} ${esc(s.theme)}${s.small.length ? ` · ${s.small.length} small` : ''}${s.truncated.length ? ` · ${s.truncated.length} cut` : ''}${s.errors.length ? ` · <b>${s.errors.length} errors</b>` : ''}</figcaption>` +
    `${s.small.length || s.truncated.length || s.errors.length ? `<details><summary>Details</summary>${list(s.errors)}${list(s.truncated.map(t => 'Cut: ' + t))}${list(s.small)}</details>` : ''}</figure>`;
  return `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>C.A.W layout fit</title>
<style>body{margin:0;padding:12px;background:#07070B;color:#E9E9F2;font:13px system-ui,sans-serif}h2{font-size:15px;margin:20px 0 6px}
.row{display:flex;gap:10px;overflow-x:auto;align-items:flex-start}figure{margin:0;flex:none;max-width:280px}
img{display:block;max-height:420px;max-width:280px;border:1px solid #2A2A3C}figcaption{color:#8C8CA3;margin-top:4px}
b{color:#FF2BD6}details{color:#8C8CA3;font-size:11px;max-width:280px}a{color:inherit}</style>
<h1>Layout fit: ${groups.length} screens</h1>
${groups.map(g => `<h2 id="${esc(g.screen)}">${esc(g.screen)}</h2><div class="row">${g.shots.map(shot).join('')}</div>`).join('\n')}
`;
}

function main(dir) {
  const report = path.join(dir, 'report.jsonl');
  if (!fs.existsSync(report)) { console.error(`No ${report}: run the layout fit test with FIT_SHOTS=${dir}`); process.exit(1); }
  const groups = group(readReport(fs.readFileSync(report, 'utf8')), ['p360', 's22', 'p412x13', 'tablet', 'desktop']);
  fs.writeFileSync(path.join(dir, 'index.html'), html(groups));
  const md = summary(groups);
  fs.writeFileSync(path.join(dir, 'summary.md'), md);
  process.stdout.write(md);
}

if (require.main === module) {
  if (process.argv.length !== 3) { console.error('Usage: node scripts/fit-report.js <FIT_SHOTS dir>'); process.exit(2); }
  main(process.argv[2]);
}

module.exports = { readReport, splitId, group, summary, html };

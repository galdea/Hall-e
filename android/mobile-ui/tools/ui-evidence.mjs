// Screenshot evidence for the packaged WebView UI. Every state uses the browser preview's synthetic data
// plus synthetic fixtures pushed through the same `hallEReceive` bridge native uses. No account, no network.
//
//   node tools/ui-evidence.mjs <baseUrl> <outDir> <scenarioModule>
//
// The scenario module exports `scenarios`: [{name, width?, height?, fontScale?, run: async page => note}].
import { mkdir, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { launch, sleep } from './cdp.mjs';

const [baseUrl, outDir, scenarioPath] = process.argv.slice(2);
if (!baseUrl || !outDir || !scenarioPath) { console.error('usage: ui-evidence.mjs <baseUrl> <outDir> <scenarioModule>'); process.exit(2); }
const { scenarios } = await import(pathToFileURL(resolve(scenarioPath)).href);
const browser = await launch();
const { page } = browser;
await mkdir(outDir, { recursive: true });
const report = [];
for (const s of scenarios) {
  const width = s.width || 390, height = s.height || 844;
  await page.open(baseUrl, { width, height, fontScale: s.fontScale });
  let note = null;
  try { note = await s.run(page); } catch (error) { note = 'ERROR: ' + error.message; }
  await sleep(250);
  const metrics = await page.eval('({scrollHeight:document.documentElement.scrollHeight,focused:document.activeElement&&(document.activeElement.getAttribute("aria-label")||document.activeElement.tagName)})');
  await writeFile(join(outDir, s.name + '.png'), await page.screenshot());
  report.push({ name: s.name, width, height, fontScale: s.fontScale || 1, ...metrics, note: note ?? null });
  console.log(s.name, JSON.stringify(metrics), note ? JSON.stringify(note) : '');
}
await writeFile(join(outDir, 'report.json'), JSON.stringify(report, null, 2) + '\n');
await browser.close();

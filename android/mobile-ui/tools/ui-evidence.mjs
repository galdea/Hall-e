// Screenshot evidence for the packaged WebView UI. Every state uses the browser preview's synthetic data
// plus synthetic fixtures pushed through the same `hallEReceive` bridge native uses. No account, no network.
//
//   npm run evidence                                        # serves the packaged bundle itself
//   node tools/ui-evidence.mjs <baseUrl> <outDir> <scenarioModule>
//
// Defaults: the committed bundle, docs/design/grafito/evidence/mobile, tools/scenarios-after.mjs.
// The scenario module exports `scenarios`: [{name, width?, height?, fontScale?, motion?, run: async page => note}].
import { mkdir, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { launch, serve, sleep } from './cdp.mjs';

const [baseUrlArg, outDirArg, scenarioArg] = process.argv.slice(2);
const bundle = fileURLToPath(new URL('../../app/src/main/assets/orbita/', import.meta.url));
const outDir = outDirArg || fileURLToPath(new URL('../../../docs/design/grafito/evidence/mobile/', import.meta.url));
const scenarioPath = scenarioArg || fileURLToPath(new URL('./scenarios-after.mjs', import.meta.url));

const { scenarios } = await import(pathToFileURL(resolve(scenarioPath)).href);
const server = baseUrlArg ? null : await serve(bundle);
const baseUrl = baseUrlArg || server.url;
const browser = await launch();
const { page } = browser;
await mkdir(outDir, { recursive: true });
const report = [];
for (const s of scenarios) {
  const width = s.width || 390, height = s.height || 844;
  await page.open(baseUrl, { width, height, fontScale: s.fontScale, motion: s.motion });
  let note = null;
  try { note = await s.run(page); } catch (error) { note = 'ERROR: ' + error.message; }
  await sleep(250);
  const metrics = await page.eval('({scrollHeight:document.documentElement.scrollHeight,focused:document.activeElement&&(document.activeElement.getAttribute("aria-label")||document.activeElement.tagName)})');
  await writeFile(join(outDir, s.name + '.png'), await page.screenshot());
  report.push({ name: s.name, width, height, fontScale: s.fontScale || 1, motion: Boolean(s.motion), ...metrics, note: note ?? null });
  console.log(s.name, JSON.stringify(metrics), note ? JSON.stringify(note) : '');
}
await writeFile(join(outDir, 'report.json'), JSON.stringify(report, null, 2) + '\n');
await browser.close();
if (server) await server.close();

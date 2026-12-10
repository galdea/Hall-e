// Writes the @font-face block at the end of src/app.css from the two woff2 files the design system ships
// (docs/design/grafito/prototype/assets). The fonts are embedded as data: URLs because MainActivity's
// asset allow-list only serves index.html, app.js and app.css: a woff2 served as a file would 403.
//
//   node tools/embed-fonts.mjs          # rewrite the block
//   node tools/embed-fonts.mjs --check  # fail if the block is stale
//
// Both families are SIL OFL 1.1; the licence texts ship in THIRD_PARTY_NOTICES.txt.
import { readFile, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

const MARK = '/* === fuentes (generadas por tools/embed-fonts.mjs — no editar a mano) === */';
const cssPath = fileURLToPath(new URL('../src/app.css', import.meta.url));
const assets = new URL('../../../docs/design/grafito/prototype/assets/', import.meta.url);

const FONTS = [
  { file: 'ibm-plex-sans-latin-wght-normal.woff2', family: 'IBM Plex Sans', weight: '100 700', stretch: '' },
  { file: 'martian-mono-latin-wdth-normal.woff2', family: 'Martian Mono', weight: '100 800', stretch: 'font-stretch:75% 112.5%;' },
];

const faces = [];
for (const font of FONTS) {
  const base64 = (await readFile(new URL(font.file, assets))).toString('base64');
  faces.push(`@font-face{font-family:"${font.family}";src:url(data:font/woff2;base64,${base64}) format("woff2");` +
    `font-weight:${font.weight};${font.stretch}font-style:normal;font-display:swap}`);
}

const css = await readFile(cssPath, 'utf8');
const head = css.split(MARK)[0];
if (head === css) { console.error('embed-fonts: the marker comment is missing from src/app.css'); process.exit(1); }
const next = head + MARK + '\n' + faces.join('\n') + '\n';

if (process.argv.includes('--check')) {
  if (next !== css) { console.error('embed-fonts: src/app.css fonts are stale; run node tools/embed-fonts.mjs'); process.exit(1); }
  console.log('embed-fonts: src/app.css matches the design-system woff2 files.');
} else {
  await writeFile(cssPath, next);
  console.log(`embed-fonts: embedded ${FONTS.length} fonts (${Math.round(next.length / 1024)} KB of app.css).`);
}

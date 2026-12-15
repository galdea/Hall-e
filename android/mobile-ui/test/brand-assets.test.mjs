import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { outputs, SCALE, OUTER, MONO_WIDTH } from '../tools/build-icons.mjs';
import { markPaths, markSvg, GRID, LAUNCHER, TRACES } from '../src/brand-mark.mjs';

const res = new URL('../../app/src/main/res/', import.meta.url);
const read = path => readFileSync(new URL(path, res), 'utf8');

test('launcher vectors, the in-app mark and the adaptive icons come from one geometry', () => {
  for (const [file, text] of outputs) assert.equal(readFileSync(file, 'utf8'), text, `stale ${file}: run node tools/build-icons.mjs`);
  const foreground = read('drawable/ic_launcher_foreground.xml');
  const mark = read('drawable/ic_imba_mark.xml');
  const glyph = markSvg();
  for (const d of markPaths()) {
    assert.ok(foreground.includes(`android:pathData="${d}"`), 'launcher trace ' + d);
    assert.ok(mark.includes(`android:pathData="${d}"`), 'in-app trace ' + d);
    assert.ok(glyph.includes(`d="${d}"`), 'in-app glyph trace ' + d);
  }
});

test('the mark sits inside the adaptive icon safe zone (66dp circle of 108dp)', () => {
  const drawnRadius = OUTER * SCALE;
  assert.ok(drawnRadius <= 33, `outer radius ${drawnRadius}dp exceeds 33dp`);
  assert.ok(drawnRadius >= 24, `outer radius ${drawnRadius}dp is too small to read at launcher size`);
});

test('adaptive icons carry a monochrome layer for Android 13+ themed icons', () => {
  for (const name of ['ic_launcher.xml', 'ic_launcher_round.xml']) {
    const xml = read('mipmap-anydpi-v26/' + name);
    assert.match(xml, /<monochrome android:drawable="@drawable\/ic_launcher_monochrome"/);
    assert.match(xml, /<foreground android:drawable="@drawable\/ic_launcher_foreground"/);
  }
  const monochrome = read('drawable/ic_launcher_monochrome.xml');
  assert.doesNotMatch(monochrome, /#(?!FFFFFFFF)[0-9A-F]{6,8}"/i, 'monochrome is a single colour');
  // One colour means hue no longer separates the traces; the strokes have to leave a gap of their own.
  // Centre lines are 4 units apart, so the gap is 4 - MONO_WIDTH.
  assert.ok(MONO_WIDTH <= 3, 'monochrome strokes are no heavier than the colour ones');
  assert.ok(4 - MONO_WIDTH >= 1.25, `monochrome traces merge: ${4 - MONO_WIDTH} units of gap`);
  assert.equal((monochrome.match(/android:strokeWidth="2\.5"/g) || []).length, TRACES.length);
});

// WCAG 2.x relative luminance / contrast, as OrbitaStyleTest does natively.
const lum = hex => { const c = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16) / 255).map(v => v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]; };
const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((m, n) => n - m); return (x + 0.05) / (y + 0.05); };

test('launcher and interface colours meet contrast at small sizes', () => {
  assert.ok(contrast(LAUNCHER.paper, LAUNCHER.background) >= 7, 'paper trace on canvas');
  assert.ok(contrast(LAUNCHER.accent, LAUNCHER.background) >= 4.5, 'accent trace on canvas');
  // The innermost trace is the quietest of the three and only has to stay a visible graphical object.
  assert.ok(contrast(LAUNCHER.lead, LAUNCHER.background) >= 3, 'lead trace on canvas');
  const css = readFileSync(new URL('../src/app.css', import.meta.url), 'utf8');
  const token = name => css.match(new RegExp(`--${name}:(#[0-9a-f]{6})`, 'i'))[1];
  // --rec (#ff4d4d) is the record dot and the wordmark dot, never text, so it answers to the 3:1
  // non-text threshold; --err is the same signal at text weight and answers to 4.5:1.
  const pairs = [['fg', 'bg', 7], ['fg-dim', 'bg', 4.5], ['fg-faint', 'bg', 4.5], ['fg-dim', 'bg-elev', 4.5], ['fg-faint', 'bg-elev', 4.5],
    ['accent-ink', 'accent', 7], ['rec-ink', 'rec', 4.5], ['accent', 'bg', 4.5], ['rec', 'bg', 3], ['needs', 'bg', 4.5],
    ['err', 'bg', 4.5], ['err', 'bg-elev', 4.5]];
  for (const [fg, bg, min] of pairs) {
    const ratio = contrast(token(fg), token(bg));
    assert.ok(ratio >= min, `${fg} on ${bg}: ${ratio.toFixed(2)} < ${min}`);
  }
});

// Grafito adaptable: both palettes, including the pairs the audit found under AA (secondary text and danger
// on a pressed/selected tone, the selected nav icon, the sheet handle). Each pair is the one the CSS uses.
test('both Grafito palettes (dark and light) keep text >= 4.5:1 and state icons >= 3:1', () => {
  const css = readFileSync(new URL('../src/app.css', import.meta.url), 'utf8');
  const tokensOf = block => Object.fromEntries([...block.matchAll(/--([a-z0-9-]+):(#[0-9a-f]{6})/gi)].map(m => [m[1], m[2]]));
  const dark = tokensOf(css.slice(css.indexOf(':root{'), css.indexOf('}', css.indexOf(':root{'))));
  const lightStart = css.indexOf('@media (prefers-color-scheme:light)');
  assert.ok(lightStart > 0, 'a light Grafito palette exists');
  const light = { ...dark, ...tokensOf(css.slice(lightStart, css.indexOf('}', css.indexOf(':root{', lightStart)))) };
  assert.notEqual(light.bg, dark.bg);
  assert.notEqual(light.bg.toLowerCase(), '#ffffff', 'Grafito never uses a white page');
  const pairs = [['fg', 'bg', 7], ['fg-dim', 'bg', 4.5], ['fg-faint', 'bg', 4.5], ['fg-dim', 'bg-elev', 4.5], ['fg-faint', 'bg-elev', 4.5],
    ['fg', 'bg-elev-2', 4.5], ['err', 'bg', 4.5], ['err', 'bg-elev', 4.5], ['paper-ink', 'paper', 7], ['needs', 'bg', 4.5],
    ['accent', 'bg', 3], ['accent', 'bg-elev', 3], ['rec', 'bg', 3], ['fg-faint', 'bg-elev', 3],
    // Selected states on --bg-elev-2: recipient detail text, option check, the selected day's event dot.
    ['fg', 'bg-elev-2', 4.5],
    // The Detener square on its raised surfaces.
    ['rec-elev', 'bg-elev', 3], ['rec-elev', 'bg-elev-2', 3]];
  for (const [name, palette] of [['dark', dark], ['light', light]])
    for (const [fg, bg, min] of pairs) {
      const ratio = contrast(palette[fg], palette[bg]);
      assert.ok(ratio >= min, `${name}: ${fg} on ${bg}: ${ratio.toFixed(2)} < ${min}`);
    }
  // The CSS rules that make those pairs the ones actually on screen.
  assert.match(css, /\.bottom-nav button\[data-selected=true\]\{[^}]*background:var\(--bg\)/, 'selected tab recesses to --bg');
  assert.match(css, /\.option\[aria-current=true\] \.option-detail[^{]*\{color:var\(--fg\)\}/, 'selected option detail uses --fg');
  assert.match(css, /\.row\[data-tone=danger\]:active\{background:var\(--bg\)\}/, 'pressed danger recesses');
  assert.match(css, /\.sheet-handle\{[^}]*background:var\(--fg-faint\)/, 'sheet handle is a visible object');
  assert.match(css, /--fs-nav:\.75rem/, 'nav labels are 12px');
  assert.match(css, /\.team-option\[data-on=true\] \.row-hint\{color:var\(--fg\)\}/, 'selected recipient detail uses --fg');
  assert.match(css, /\.option\[aria-current=true\] \.option-check\{color:var\(--fg\)\}/, 'selected option check uses --fg');
  assert.match(css, /\.calendar-day\[data-selected=true\]\[data-events=true\]:after\{background:var\(--fg\)\}/, 'event dot on the selected day uses --fg');
  assert.match(css, /\.stopdot\{[^}]*background:var\(--rec-elev\)/, 'the stop square uses --rec-elev');
  assert.match(css, /\.stop\{background:var\(--bg-elev-2\)/, 'Detener rests on --bg-elev-2');
  assert.match(css, /\.pill-stop\{background:var\(--bg-elev\)/, 'the stop pill rests on --bg-elev');
  // The pairs that were under AA before (kept as a regression guard on the dark palette).
  assert.ok(contrast(dark['fg-faint'], dark['bg-elev-2']) < 4.5 && contrast(dark.accent, dark['bg-elev-2']) < 3 && contrast(dark.rec, dark['bg-elev-2']) < 3);
  assert.doesNotMatch(css, /\.bottom-nav button\{font-size:9px\}/);
});

test('the robot is retired from the packaged app', () => {
  const assets = new URL('../../app/src/main/assets/orbita/', import.meta.url);
  assert.deepEqual(readdirSync(assets).filter(f => f.endsWith('.webp')), []);
  // The robot webp stays only as the source of scripts/generate-icons.py (Mac bundle icon, out of scope);
  // no Android resource may point at it.
  for (const xml of ['drawable/ic_launcher_foreground.xml', 'drawable/ic_launcher_monochrome.xml', 'drawable/ic_imba_mark.xml', 'mipmap-anydpi-v26/ic_launcher.xml', 'mipmap-anydpi-v26/ic_launcher_round.xml'])
    assert.doesNotMatch(read(xml), /hall_e_launcher_full/);
  const js = readFileSync(new URL('app.js', assets), 'utf8');
  assert.doesNotMatch(js, /hall-e\.webp|robot-rig|landing-intro/);
  assert.match(readFileSync(new URL('index.html', assets), 'utf8'), /<title>Imba Context<\/title>/);
});

test('the app is labelled Imba Context; package id, namespace and links are unchanged', () => {
  const gradle = readFileSync(new URL('../../app/build.gradle.kts', import.meta.url), 'utf8');
  assert.match(gradle, /manifestPlaceholders\["appLabel"\] = if \(staging\) "Imba Context Staging" else "Imba Context"/);
  assert.match(gradle, /namespace = "app\.halle\.companion"/);
  assert.match(gradle, /applicationId = if \(staging\) "app\.halle\.companion\.staging" else "app\.halle\.companion"/);
});

test('the mark keeps the IMBA three-trace construction', () => {
  assert.equal(TRACES.length, 3);
  const corners = new Set(TRACES.map(t => t.x + t.radius));
  assert.equal(corners.size, 1, 'the three traces share one corner centre, so they stay parallel');
  const rises = TRACES.map(t => t.x).sort((a, b) => a - b);
  assert.deepEqual(rises.map((x, i) => i ? x - rises[i - 1] : 4), [4, 4, 4], 'evenly spaced rising edges');
  for (const trace of TRACES) {
    assert.ok(trace.width >= 3, 'traces stay heavy enough to read at 48px');
    assert.ok(trace.top + trace.radius < GRID.foot, 'every trace rises before it turns');
  }
  for (const d of markPaths()) {
    assert.equal((d.match(/A/g) || []).length, 1, 'one rounded corner: ' + d);
    assert.match(d, /^M\d+ 54 L\d+ \d+ A\d+ \d+ 0 0 1 \d+ \d+ L52 \d+$/, 'absolute path data: ' + d);
  }
  assert.match(markSvg(), /stroke-linecap="round"/);
  assert.match(markSvg({ title: 'Imba Context' }), /role="img" aria-label="Imba Context"/);
  assert.match(markSvg(), /aria-hidden="true"/);
});

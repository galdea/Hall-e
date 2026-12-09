import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { outputs, SCALE, OUTER } from '../tools/build-icons.mjs';
import { markArcs, markSvg, APERTURE, LAUNCHER } from '../src/brand-mark.mjs';

const res = new URL('../../app/src/main/res/', import.meta.url);
const read = path => readFileSync(new URL(path, res), 'utf8');

test('launcher vectors and adaptive icons are generated from the same geometry as the in-app glyph', () => {
  for (const [file, text] of outputs) assert.equal(readFileSync(file, 'utf8'), text, `stale ${file}: run node tools/build-icons.mjs`);
  const foreground = read('drawable/ic_launcher_foreground.xml');
  const glyph = markSvg();
  for (const d of markArcs()) {
    assert.ok(foreground.includes(`android:pathData="${d}"`), 'launcher arc ' + d);
    assert.ok(glyph.includes(`d="${d}"`), 'in-app arc ' + d);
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
  assert.doesNotMatch(read('drawable/ic_launcher_monochrome.xml'), /#(?!FFFFFFFF)[0-9A-F]{6,8}"/i, 'monochrome is a single colour');
});

// WCAG 2.x relative luminance / contrast, as OrbitaStyleTest does natively.
const lum = hex => { const c = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16) / 255).map(v => v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]; };
const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((m, n) => n - m); return (x + 0.05) / (y + 0.05); };

test('launcher and interface colours meet contrast at small sizes', () => {
  assert.ok(contrast(LAUNCHER.ring, LAUNCHER.background) >= 7, 'ring on canvas');
  assert.ok(contrast(LAUNCHER.dot, LAUNCHER.background) >= 4.5, 'dot on canvas');
  const css = readFileSync(new URL('../src/app.css', import.meta.url), 'utf8');
  const token = name => css.match(new RegExp(`--${name}:(#[0-9a-f]{6})`, 'i'))[1];
  const pairs = [['fg', 'bg', 7], ['fg-dim', 'bg', 4.5], ['fg-faint', 'bg', 4.5], ['fg-dim', 'bg-elev', 4.5], ['fg-faint', 'bg-elev', 4.5],
    ['accent-ink', 'accent', 7], ['rec-ink', 'rec', 4.5], ['accent', 'bg', 4.5], ['rec', 'bg', 4.5], ['needs', 'bg', 4.5]];
  for (const [fg, bg, min] of pairs) {
    const ratio = contrast(token(fg), token(bg));
    assert.ok(ratio >= min, `${fg} on ${bg}: ${ratio.toFixed(2)} < ${min}`);
  }
});

test('the robot is retired from the packaged app', () => {
  const assets = new URL('../../app/src/main/assets/orbita/', import.meta.url);
  assert.deepEqual(readdirSync(assets).filter(f => f.endsWith('.webp')), []);
  // The robot webp stays only as the source of scripts/generate-icons.py (Mac bundle icon, out of scope);
  // no Android resource may point at it.
  for (const xml of ['drawable/ic_launcher_foreground.xml', 'drawable/ic_launcher_monochrome.xml', 'mipmap-anydpi-v26/ic_launcher.xml', 'mipmap-anydpi-v26/ic_launcher_round.xml'])
    assert.doesNotMatch(read(xml), /hall_e_launcher_full/);
  const js = readFileSync(new URL('app.js', assets), 'utf8');
  assert.doesNotMatch(js, /hall-e\.webp|robot-rig|landing-intro/);
  assert.match(readFileSync(new URL('index.html', assets), 'utf8'), /<title>IMBA Context<\/title>/);
});

test('the app is labelled IMBA Context; package id, namespace and links are unchanged', () => {
  const gradle = readFileSync(new URL('../../app/build.gradle.kts', import.meta.url), 'utf8');
  assert.match(gradle, /manifestPlaceholders\["appLabel"\] = if \(staging\) "IMBA Context Staging" else "IMBA Context"/);
  assert.match(gradle, /namespace = "app\.halle\.companion"/);
  assert.match(gradle, /applicationId = if \(staging\) "app\.halle\.companion\.staging" else "app\.halle\.companion"/);
});

test('the glyph keeps its round, open-aperture construction', () => {
  assert.equal(APERTURE.arcs.length, 3);
  for (const [from, to] of APERTURE.arcs) assert.ok(to - from < 120 && to - from >= 80, 'fragments leave visible gaps');
  assert.match(markSvg({ title: 'IMBA Context' }), /role="img" aria-label="IMBA Context"/);
  assert.match(markSvg(), /aria-hidden="true"/);
});

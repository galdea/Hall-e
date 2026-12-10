# Android UI map for Grafito: main vs `design/imba-context-mobile`

Read-only investigation; nothing was built, edited or run that writes. Paths are relative to `/Users/Gabriel/Hall-e` unless absolute. `WT` = `/Users/Gabriel/Hall-e/.claude/worktrees/design-imba-context-mobile`.

## 0. Corrections to the brief

- **Divergence is 3 ahead / 4 behind, not 3/3.** Merge-base is `7c684c2`.
- **`tools/` exists only on the design branch.** Main has no `tools/build-icons.mjs`, `tools/ui-evidence.mjs`, `test/ui-dom.test.mjs` or `test/brand-assets.test.mjs`.
- **Several native files named in the brief do not exist in either checkout:** `colors.xml`, `themes.xml`, `strings.xml` with `app_name`, any splash (`windowSplashScreen*`), any custom notification icon.

## 1. Screens, sheets and states

All UI lives in one file per checkout: `android/mobile-ui/src/app.imba` (main 497 lines, WT 708 lines). The root tag is `halle-app` in both.

| Surface | main `app.imba` | WT `app.imba` |
|---|---|---|
| Preview label ("Vista de prueba · datos de ejemplo") | 128–129 | 345–346 |
| Top bar (brand + live recording pill) | none | 347–354 (`ic-brand` 42–45) |
| Error banner / signed-out notice | 130–135 | 355–360 |
| State: account loading | 137–139 | 362–366 |
| State: signed out (with in-progress capture controls) | 140–151 | 367–381 |
| Home / record: hero | 152–180 (`.orbit-hero`, h1 "Deja fluir las ideas.", `halle-intro` robot 5–13, `.hero-record.tech-record` with `REC`/`MIC`/`PAUSA` channel labels 167–180) | 382–412 (`.capture`, `.record-mark` button 387–389, `.record-live` 394–395, separate "Detener" 398–404) |
| Home: name / project / language block | 183–204 (`.project-bay`, chips `halle-account-projects` 70–83, `<select>` `halle-project-picker` 85–94, ES/EN toggle 195–199) | 415–435 (`.panel.capture-details`, `ic-project-field` 52–163, Español/Inglés 426–430) |
| Screen-capture controls while recording | 207–212 | 405–412 |
| After capture: card, short-recording prompt, share | 213–224 (`halle-short-recording` 59–66) | 436–449 (`ic-short-recording` 279–287) |
| Home: today list | 226–233 (`halle-agenda-notice` 16–28, `halle-meetings` 30–55) | 450–458 (`ic-agenda-notice` 229–241, `ic-meetings` 243–275) |
| Calendar (month/week, grid, day list) | 234–257 | 459–483 |
| Meeting detail | 258–309 | 484–542 |
| Schedule new meeting | 310–325 (h1 "Hazle espacio.") | 543–560 |
| Projects (ready / signedOut / error / loading) | 326–355 | 561–607 |
| Settings (Mac link panel, two groups, privacy `<details>`) | 356–440 | 608–646 |
| Undo bar / message toast | 442–449 | 648–656 |
| Bottom nav (4 tabs, plus Cuentas when available) | 450–467 (unicode glyph icons `⌂ ▦ ◇ ◎ ☷`) | 657–676 (SVG icons, `aria-current`) |
| Sheet: project picker (search, sections, inline create) | none | 119–163 |
| Sheet: share | none (separate buttons) | `ic-share-sheet` 167–226, mounted 677–678 |
| Dialog: move to trash | 468–475 | 679–686 |
| Dialog: delete from phone | 476–482 | 687–693 |
| Dialog: new project | 483–491 | 694–702 |

Supporting modules:
- **main only:** `src/intro.mjs`, `src/robot.mjs`, `src/landing-assembly.mjs`, `src/landing-intro.svg`, four `.webp` robot images.
- **WT only:** `src/brand-mark.mjs` (the rejected ring mark), `src/icons.mjs` (29 line icons, 24 grid, 1.75 stroke), `src/project-picker.mjs` (pure search/sections logic).
- **`src/model.mjs`** differs only in copy and preview demo names (Hall-e to "tu cuenta" / "Clínica Oriente").

Smells visible in main, for the later cleanup:
- **Monospace furniture:** 11 `ui-monospace` declarations in `app.css`; `REC`/`MIC`/`PAUSA` at `app.imba` 170, 175, 180; `.project-bay-heading` at `app.css:32`.
- **Eyebrows:** `app.imba` 154, 235 ("Tu tiempo"), 261, 312, 358 ("A tu manera").
- **Performative copy:** 155, 313, 360, 369.
- **Decorative gradients:** `app.css` 13, 30, 44, 45.
- **Unicode glyphs as icons:** 381–429, 453–466.
- **Staging/back-end leakage:** 376; "Se sube y transcribe automáticamente…" at 193 and 200.

Smells still present in WT:
- A static state badge with a dot in settings (613; `.badge:before` at `app.css:173`).
- Two disabled "Próximamente" rows in the share sheet (216–225).
- A pulsing ring while recording (`app.css` 118–119); this one is arguably motivated.
- Card-style `.panel`/`.rows`/`.callout` with inset 1px borders (`app.css` 68, 69, 141), which conflicts with Grafito's "depth by tone, not borders".

## 2. Where colours, fonts, radii and motion are defined

| | main | WT |
|---|---|---|
| Tokens | `src/app.css:1` (`--bg:#080e10 --panel --line --text --muted --mint:#74e5c5 --red`); many raw hexes inline through lines 2–95 | `src/app.css:4–19` (`--bg:#111113`, `--accent:#34d399`, `--rec:#fb5a6b`, radii `--r-1..4` = 6/10/14/20px, spacing, type scale, durations) |
| Font | `'Avenir Next',system-ui` (line 1) plus `ui-monospace` in 11 places | `system-ui,…Roboto` (line 17); no monospace |
| `@font-face` | none | none |
| Radii | inline per rule (5px to 22px, 999px chips) | tokens, plus 999px pill and 50% |
| CSS animation | `@keyframes deploy-bay` (34) | `@keyframes live` (119), `sheet-in` (200) |
| JS animation | robot assembly and rig via `requestAnimationFrame` in `intro.mjs`, `landing-assembly.mjs`, `robot.mjs` | none |
| Reduced motion | lines 15, 36, and `intro.mjs` | blanket rule at line 234 |
| Units | px | rem (so Android text size scales layout; see `MainActivity.kt:186` `textZoom`) |
| `theme-color` | `src/index.html` `#080e10` | `#111113` |

Native palette, which must match the web tokens:
- `android/app/src/main/java/app/halle/companion/OrbitaStyle.kt:38–53` (`OrbitaColors`); used only by `OrbitaStyle.kt` and `AccountCalendarActivity.kt`.
- `android/app/src/main/res/values/styles.xml`: `OrbitaTheme` (window, status and nav bar colours, accent) and a light `AppTheme` that is the application default.
- `MainActivity.kt:1747`: `BACKGROUND = Color.rgb(8, 14, 16)`, the WebView background before load. It is the old teal-black in both checkouts; the design branch did not update it.

## 3. Bundling, verification, and what blocks two woff2 files plus the wordmark

**Build** (`android/mobile-ui/build.mjs`):
- esbuild bundles `src/app.imba` into one IIFE, `android/app/src/main/assets/orbita/app.js`, minified, target `chrome100`, `.svg` loaded as text.
- It then copies a fixed list of files: `app.css`, `index.html`, `THIRD_PARTY_NOTICES.txt`, and in main the four `.webp` files. It also writes `build-info.json` with `networkDependencies: 0`.
- Imba is pinned at `2.0.0-alpha.253`, Node at `22.22.1` (`.nvmrc`). Node v22.22.1 is installed on this machine.
- `node_modules` is absent in main's `android/mobile-ui` and present in WT.

**Built output is committed** (`docs/android.md:18`, ADR `docs/architecture/decisions/0008-orbita-android-interface.md:44`):
- `verify-assets.mjs` rebuilds, then fails if `git status --porcelain` on the assets directory is non-empty or Node is not the pinned version. It therefore only passes on a tree where the rebuilt bundle is already committed.
- In both checkouts `src/app.css` and `src/index.html` are byte-identical to the committed copies. Whether `app.js` matches a clean rebuild is unknown, because I did not run the build.

**Every gate a font or script has to pass:**
1. **CSP** (`src/index.html`): `default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'none'`. There is no `font-src`, so fonts are blocked today, including `data:` fonts. The CSP needs `font-src 'self'` (or `font-src data:`).
2. **Native allowlist** (`MainActivity.kt:189–195`): `shouldInterceptRequest` serves only `/index.html`, `/app.js`, `/app.css` and the four webp names; anything else gets a 403. A woff2 served as a file needs a new entry with a `font/woff2` MIME here.
   - The design README (line 5) says `MainActivity.kt` belongs to another agent ("Antigravity") and that branch deliberately did not touch it.
   - The alternative that avoids the file is base64 fonts inside `app.css` with `font-src data:`. That adds roughly 80 KB to `app.css`.
3. **`build.mjs`** copy list must gain the two font files if they are served as files.
4. **`THIRD_PARTY_NOTICES.txt`** ships in the bundle and currently lists only Imba. The font licence texts are not in `/private/tmp/claude-501/s/296468733538/scratchpad/proto/assets/`, so the exact licence and copyright lines are unknown from the files on hand and must be sourced before commit.
5. **Wordmark script** (`/private/tmp/claude-501/s/296468733538/scratchpad/proto/assets/imba-wordmark.js`, 9.3 KB):
   - `script-src 'self'` forbids the prototype's inline `<script>`.
   - Importing it into `app.imba` puts it inside `app.js` and needs no allowlist change. It is an IIFE that sets `window.IMBAWordmark`.
   - It builds the SVG with `createElementNS` and CSSOM `el.style`, which the CSP allows, and it already honours `prefers-reduced-motion`.
6. **CSS feature floor:** the prototype uses `color-mix()` (lines 75, 81, 144), the `translate` property (73, 167), `inert` (256) and `100dvh`. WT's `app.css:1–3` states a Chrome 100 target and avoids these. `minSdk` is 31 (`android/app/build.gradle.kts:56`). The actual WebView version on target devices is unknown, and esbuild does not transpile CSS.
7. **Fake telemetry in the prototype:** the glow level is driven by `Math.random` (prototype lines 301–309). `model.mjs` has no audio-level field from native. Shipping it as-is would be the "fake telemetry" smell; a real level needs a bridge change.

Other WebView constraints: `domStorageEnabled = false`, no file access, mixed content never allowed (`MainActivity.kt:180–185`). Assets are served from `https://appassets.androidplatform.net/` (`MainActivity.kt:1728–1729`).

**Icons:**
- **main:** the launcher is a layer-list over `res/drawable-nodpi/hall_e_launcher_full.webp` (the robot), with no monochrome layer.
- **WT:** `tools/build-icons.mjs` generates five resource files from `src/brand-mark.mjs`, plus `docs/design/imba-context-mobile/mark-sheet.html`:
  - `res/drawable/ic_launcher_foreground.xml`
  - `res/drawable/ic_launcher_monochrome.xml`
  - `res/mipmap-anydpi-v26/ic_launcher.xml` and `ic_launcher_round.xml`
  - `res/values/ic_launcher_background.xml`
- `npm run icons:check` fails on drift. The generator is reusable, but its geometry is the rejected ring.

## 4. Tests and what a restyle breaks

**main** (`android/mobile-ui/test/*.test.mjs`, 7 files, run with `node --test`):
- All are pure logic tests of `model.mjs` and `context-review.mjs`. None reads `app.imba`, `app.css`, `index.html` or the bundle, so a restyle breaks nothing.
- A copy cleanup does break them:
  - `transcript-copy.test.mjs` 92, 94, 107 and `account-startup.test.mjs:34` assert "…Hall-e" status strings.
  - `model.test.mjs` has 11 asserts on Spanish literals, and uses "Hall-e" as a project name at 34, 91, 95, 151, 153, 344, 345.

**WT adds three files:**
- **`test/project-picker.test.mjs`:** pure logic, safe.
- **`test/ui-dom.test.mjs`:** headless Chrome against the committed bundle; skipped if Chrome is absent. It is bound to these selectors: `.capture-details .field-trigger`, `.field-value`, `.sheet`, `.sheet .option`, `.option-create`, `.option-name`, `.sheet-search input`, `.record-mark`, `.live-pill`, `.toast`, `.meeting-actions .icon-button`, `.bottom-nav button`, `.capture .button`. It also asserts:
  - the exact label `Grabar ahora` and text `Grabar` (104–105);
  - an exact "Detener" button;
  - native payloads (`recordProject`, `newRecordProject`, `quickRecord`, `shareMarkdown`, `copyTranscript`, `shareAudio`);
  - every visible button is at least 44×44 px and named (163–173);
  - the sheet stays inside the viewport at 130% text (175–181);
  - `imbaContextBack()` (76–79).
  - **Direct conflict with Grafito:** lines 108–111 assert the record mark disappears while recording ("not a stop button in disguise"). The approved prototype makes the wordmark itself a toggle (prototype lines 217, 327, 350).
- **`test/brand-assets.test.mjs`:**
  - Generated icon files must equal `build-icons` output (11–17).
  - A monochrome layer must exist (26–33).
  - CSS token names `--fg`, `--bg`, `--fg-dim`, `--fg-faint`, `--bg-elev`, `--accent`, `--accent-ink`, `--rec`, `--rec-ink`, `--needs` must exist with contrast floors (42–49).
  - No `.webp` in assets and no robot strings in `app.js` (54–60).
  - The page title must be exactly `IMBA Context` (61).
  - The Gradle label must be exactly `IMBA Context` / `IMBA Context Staging` (66).
  - The ring must have 3 arcs (71–75), which dies with the ring.

**Kotlin:** `android/app/src/test/java/app/halle/companion/OrbitaStyleTest.kt:21–43` requires at least 4.5:1 for 15 `OrbitaColors` pairs. No Kotlin test reads the web bundle.

**Grafito contrast, computed from the prototype tokens:**

| Pair | Ratio | Against 4.5:1 |
|---|---|---|
| fg on bg | 11.07 | pass |
| dim on bg | 7.15 | pass |
| faint on bg | 5.93 | pass |
| dim on sur-1 | 5.88 | pass |
| faint on sur-1 | 4.88 | pass |
| blue on bg | 4.97 | pass |
| ink on paper | 15.77 | pass |
| faint on sur-2 | 4.10 | fail |
| blue on sur-1 | 4.09 | fail |
| red on bg | 3.87 | fail |
| red on stop pill `#393c42` | 3.38 | fail |

The red and blue failures only matter if those colours carry text. As dots or strokes the 3:1 non-text threshold applies. The Kotlin `RED`/`RECORDING`/`MINT`-on-panel pairs will need tuned values or the test pairs revisited.

## 5. Evidence tool (design branch only)

`WT/android/mobile-ui/tools/ui-evidence.mjs`:

```
node tools/ui-evidence.mjs <baseUrl> <outDir> <scenarioModule>
```

- **Needs:** Google Chrome at `/Applications/Google Chrome.app/…` (present here; override with `CHROME=`), Node 22 (built-in WebSocket), no npm dependencies, no account, no network.
- **It does not start a server.** You must serve `android/app/src/main/assets/orbita/` yourself and pass the URL. `tools/cdp.mjs` exports `serve(dir)`, but only `ui-dom.test.mjs` calls it.
- **Output:** one PNG per scenario (390×844 at 2x by default) plus `report.json`.
- **Scenarios:** `tools/scenarios-after.mjs` (23 states) and `tools/scenarios-before.mjs` (12). Both are selector-bound (`.record-mark`, `.hero-record`, `.capture-details .field-trigger`) and need rewriting for Grafito markup.
- **Data:** without `HallENative`, `model.start()` enters preview mode with demo data (`model.mjs:396–398`). Fixtures are pushed through `hallEReceive` (`tools/evidence-fixtures.mjs`).

Caveats:
- `cdp.mjs` forces `prefers-reduced-motion: reduce`, so the wordmark draw/undraw loop will never appear in screenshots.
- `fontScale` only changes the root font size, so a px-based stylesheet like the prototype would pass large-text checks falsely.
- `serve()` has no `.woff2` MIME type (it falls back to `application/octet-stream`). Whether Chrome then renders the fonts is unverified.

## 6. Native brand surfaces

| Surface | Path | State |
|---|---|---|
| App label | `android/app/build.gradle.kts:53` (`appLabel` placeholder, used at `AndroidManifest.xml:20`) | main "Hall-e" / "Hall-e Staging"; WT "IMBA Context" / "IMBA Context Staging" |
| Launcher icon | `res/mipmap-anydpi-v26/ic_launcher.xml`, `ic_launcher_round.xml`, `res/drawable/ic_launcher_foreground.xml`, `res/values/ic_launcher_background.xml` | main robot webp on `#101419`; WT ring on `#1B1D28` plus `ic_launcher_monochrome.xml` |
| Robot image | `res/drawable-nodpi/hall_e_launcher_full.webp` | kept in both; `scripts/generate-icons.py` uses it for the Mac and Play icons |
| Themes | `res/values/styles.xml` | `OrbitaTheme` on `MainActivity` and `SharedSessionActivity` (manifest 61, 67); light `AppTheme` is the application default (manifest 23) |
| Native palette | `OrbitaStyle.kt:38–53` | see section 2 |
| WebView pre-load background | `MainActivity.kt:1747` | old colour in both |
| Notifications | `MeetingRecordingService.kt:619, 631, 840`; `MeetingAlertReceiver.kt:39`; `PhoneTranscriptReminder.kt:55`; `MainActivity.kt:1660` | stock `android.R.drawable` icons; recording colour is `Color.RED` or amber; no brand icon |
| Splash | none | — |
| "Hall-e" in native copy | 179 occurrences across Kotlin and `res/values*/` | untouched on both branches; top files are `AccountCalendarActivity.kt` (34) and `MainActivity.kt` (24) |
| Play store | `docs/store/android/` (`hall-e-play-icon-512.png`, feature graphic, 4 screenshots, listings) | main only; WT has an uncopied `docs/design/imba-context-mobile/play-icon-candidate-512.png` |

Whether the product is called "Hall-e" or "IMBA Context" is unknown to me. The prototype title says "IMBA Context · Grafito", but the design README (blocker 5) flags renaming native and OAuth strings as an open product decision.

## 7. Commits and conflicts

Design side (3):
- `d9d75f1` Android: IMBA Context identity and UX redesign (presentation only)
- `660cb5a` Android redesign: review fixes and broader checks
- `d0e8853` Android redesign: top-bar fixes found on a Pixel 7 Pro

Main side (4):
- `bd8fa36` imba: wire ElevenLabs scribe_v2 and flag-gated Gemini Decisions
- `5a6a3ed` imba: set ElevenLabs scribe_v2 and keyed Gemini Decisions as defaults
- `c193041` imba: add free-tier 429 rate-limit fallback for Gemini Decisions
- `db0b5cd` Launch-ready direct cloud transcription, App Links, and store packages

Conflicts: none.
- `git merge-tree --write-tree main design/imba-context-mobile` returned a clean tree.
- The only file touched on both sides is `OrbitaStyle.kt` (main adds one `providerName` line; design rewrites the colour block), in different hunks.
- Main's four commits touch nothing under `android/mobile-ui` or `assets/orbita`.

## 8. Recommendation: branch from `design/imba-context-mobile`, brought up to date with main

Reasons:
- **The structure Grafito asks for already exists there and is tested.** That covers the bottom sheets (picker with search, sections and inline create; share), the SVG icon set that replaces glyph icons, rem units, a blanket reduced-motion rule, the robot and its 1.4 MB of webp removed, `tools/` for evidence, the DOM test harness, the launcher-icon generator with a monochrome layer, and the model copy already stripped of "Hall-e".
- **From main all of that is redone.** The evidence tool and DOM tests would not exist to prove the result.
- **Integration cost is near zero:** clean merge, and no overlap in the UI source.

What still has to be redone when starting from design:
- All of `app.css` tokens and component styling: teal `#34d399` to blue `#60a5fa`, `#111113` to `#313338`, inset-border cards to tonal surfaces.
- `brand-mark.mjs` and every use of `MARK` (`app.imba` 10–11, 44, 364, 369, 388, 395), replaced by the wordmark.
- `tools/build-icons.mjs` geometry and `LAUNCHER` colours, then regenerating the five resource files.
- The home layout: inline fields become chips that open a sheet.
- The record-control behaviour and the tests in section 4 that pin it.
- `OrbitaStyle.kt` and `styles.xml` values.
- The settings badge and "Próximamente" rows.
- The evidence scenarios.

What is lost by starting from design: nothing functional from main once merged. The inherited open items are the Android back button not closing sheets (README blocker 1, needs `MainActivity`) and the app-label change to "IMBA Context", which comes along unless reverted.

What starting from main would save: only not inheriting the rejected look and the name change, both of which are replaced anyway.

Unknown: whether the owner wants the rejected branch's history in the lineage at all. If not, cherry-picking the three commits onto a fresh branch from main is equivalent, since they apply cleanly.

## 9. Main's dirty working tree

`git status --short` in `/Users/Gabriel/Hall-e` shows three entries. Two touch `android/`:
- `M android/app/src/main/java/app/halle/companion/PhoneFileSpeech.kt`
- `M android/app/src/test/java/app/halle/companion/PhoneFileSpeechTest.kt`

The third is `?? docs/audits/2026-12-02-app-audit.md`, outside `android/`. Neither Android file is changed on the design branch, and nothing under `android/mobile-ui`, `assets/orbita` or `res/` is dirty. The worktree itself is clean.
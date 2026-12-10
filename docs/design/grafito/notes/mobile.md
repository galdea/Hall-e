# Grafito — Android web UI (`android/mobile-ui`)

Key: `mobile`. Branch `design/grafito`, worktree `/Users/Gabriel/Hall-e/.claude/worktrees/design-grafito`.
Scope: `android/mobile-ui/**` (except `tools/build-icons.mjs`, `test/brand-assets.test.mjs` and the launcher
geometry in `src/brand-mark.mjs`, which another agent owns) plus the built bundle
`android/app/src/main/assets/orbita/**`. No `.kt`, no `res/`, no gradle file was touched.

An earlier run of this task was interrupted part-way. Most of the work below was already on disk when this
run started; this run verified all of it against the sources and finished the remainder. Each section says
which. Nothing here was committed — the coordinator commits.

---

## 1. What changed, by file

### `src/imba-wordmark.mjs` (new; was already on disk, verified this run)

The prototype asset `docs/design/grafito/prototype/assets/imba-wordmark.js`, unwrapped from its IIFE into an
ES module so esbuild can inline it (the WebView CSP is `script-src 'self'`, so a second script file is
impossible and `MainActivity.kt`'s asset allow-list stays untouched).

Verified identical to the prototype, programmatically, this run:

```
diff <(grep -o "export const STROKES = .*" src/imba-wordmark.mjs | sed 's/export const STROKES = //') \
     <(grep -o "const STROKES = .*" ../../docs/design/grafito/prototype/assets/imba-wordmark.js | sed 's/.*const STROKES = //')
→ STROKES IDENTICAL          (same for DOTS)
```

Constants compared line by line and identical: `W=1000`, `TOP=30`, `BOTTOM=372`, `STROKE=0.02*W`,
`LEAD_STROKE=3.2`, `CORNER=13`, `leadDepth` default 150, timing `{draw:2600, hold:1500, undraw:1700, rest:350}`.
Only the module wrapper, the doc comment and `export` differ.

### `src/app.imba`

- The rejected ring mark is gone: `brand-mark.mjs`'s `MARK` / `MARK_SMALL` are no longer imported or used
  (`grep -n "MARK\|brand-mark" src/app.imba` → no hits). `brand-mark.mjs` itself survives only as the
  launcher-geometry source for the other agent's `tools/build-icons.mjs`.
- New `ic-wordmark` tag wraps the module. `mode` is its only state: `'full'` (drawn and calm) for idle and
  saved, `'loop'` while recording. `sync` returns early when `playing == mode`, so a re-render — the timer
  re-renders every second — does **not** restart `play('loop')` and cut the 1500 ms hold short. The
  guard in `sync` and `test/ui-dom.test.mjs`'s `the mark moves only while recording, and never when motion
  is reduced` are what establish that; `06-recording-mid-draw` is a single instant and only shows that the
  loop is running (four different dashoffsets at t = 2950 ms), not that it was never restarted.
- Home/record rebuilt to the prototype: top line (date), fixed-height status block (timer + status line with
  the red dot), wordmark hero as a record toggle, one wide action pill, a row of quiet chips
  (proyecto · idioma · nombre) each opening its own bottom sheet, one-line consent with `Más`, floating
  rounded bottom nav.
- The brand bar (`IMBA Context` + ring mark on every screen) was deleted (smell W6).
- Signed-out and loading states now show the wordmark instead of the ring.
- **This run:** `Detener` moved from the paper pill to a graphite one (`.pill-stop`) in both the
  `recording` and `starting` states — see §3.
- **This run:** three settings hints that only restated their label were deleted, and one roadmap aside — see §2.
  The rows themselves (`Probar un aviso`, `Avisos a la hora exacta`, `Papelera`) are real functions and stayed.
- **This run:** the cloud agenda notice is a card only when it offers `Actualizar agenda`. While the
  calendars are merely being read (`Consultando los calendarios de Google…`) it is a plain line
  (`.agenda-line`), per audit 5.7: "a card only when there is an action".

### `src/app.css`

Full Grafito restyle: the tokens from `GRAFITO.md` §Tokens, soft radii (pill / 28 / 16 / 14), depth by tone,
no 1px borders anywhere, `rem` units throughout so Android's `textZoom` scales the layout, one `pulse`
keyframe for the status dot and one `sheet-in`, and a blanket `prefers-reduced-motion` rule.

**This run** additionally:

- Deleted `--rec-paper:#d12f2f`, a second red. `.stopdot` now uses `--rec` (`#ff4d4d`), the single red
  `GRAFITO.md` names.
- Deleted `[data-capture=recording] .stopdot{animation:pulse …}`. The prototype states it explicitly
  (`prototype/index.html:101`): the stop square does not blink, the status-line dot already does. Keeping
  both was the same state shown twice (Smell 3).
- Added `.pill-stop` (graphite surface, `--fg` text, the standard float shadow).
- Deleted `[data-capture=recording] .wm{--wm-dot:var(--rec)}`, which turned the five logo dots red while
  recording. The prototype keeps them `--blue` in every state — verified by rendering
  `prototype/index.html?state=idle|recording|saved` in the same headless Chrome and reading
  `getComputedStyle(.wm-dot).fill`: `rgb(96, 165, 250)` in all three. `GRAFITO.md`'s token table agrees:
  the accent owns "los puntos del logo", and red is "solo el punto de grabar/detener y su estado".
- Added `.row[data-tone=needs]`. `app.imba` already set `tone='needs'` on the "Activar notificaciones" row and
  the `--needs` token existed, but **no rule consumed either** — the attribute was inert. It now renders as
  `GRAFITO.md` specifies for an aviso: normal text on surface 2, no yellow. The row's hint is pulled up to
  `--needs` with it, because `--fg-faint` on `--bg-elev-2` is only 3.8:1 (`--needs` on it is 6.7:1). Seen in
  `36-settings-paired`.
- Added `.callout .quiet, .dialog .quiet{background:var(--bg-elev-2)}`. **This was a real affordance bug.**
  `.quiet` and `.callout`/`.dialog` were both `--bg-elev`, so a quiet button on either surface had no
  surface of its own and rendered as bold text. It affected the only action in several states: "Iniciar
  sesión" in the offline banner, "Abrir Ajustes" in the blocked-calendar notice, "Activar transcripción",
  "Reintentar" on the projects error, and "Cancelar"/"Conservar reunión" in every dialog. Compare
  `12`, `14`, `34`, `42`, `43` before and after.
- Changed `halle-app{…}` to `body halle-app{…}`. **This was a real layout bug.** Imba's runtime appends its
  own `halle-app{display:block}` stylesheet *after* `app.css`; at equal specificity the later sheet won, so
  `halle-app` computed to `display:block`, `main{flex:1}` never applied, and `.stage{justify-content:center}`
  had no free space to centre in. The recording and saved screens hung from the top of the viewport with
  ~200 px of dead space underneath. Measured before and after with the CDP driver:

  | element | before (top, height) | after |
  |---|---|---|
  | `halle-app` display | `block` | `flex` |
  | `main` | 27, **541** | 27, **733** |
  | `.stage` | 60, 472 | 60, **664** |
  | `.action` | top **351** | top **448** |

- Added `.capture{flex:1 0 auto}` so the capture section grows when it is the whole page. With the "Hoy"
  list below it (home idle, `scrollHeight` 962 > 844) there is no free space and nothing moves — confirmed
  by re-running the evidence set and comparing `01-home-idle` before and after: unchanged. That holds only
  where the page overflows, which is **every home scenario that has a "Hoy" section**: `01`, `02`, `03`,
  `13` are 962, `04` 1001, `09` 863, `12` 981, `14` 1130, `15` 984/568, `16` 1319, `42` 945, `45` 962,
  `46` 924, `50` 958, `51` 943 — all taller than their viewport. The home pages that *do* fit exactly
  (`scrollHeight == height == 844`) are the capture-only states `05`, `06`, `07`, `10`, `11`, `41`, `48`,
  `49`, and those are the ones the rule is for: looked at, they are centred, not gapped. **No fixture
  exercises a home page that has a "Hoy" section and still fits the viewport**, so the in-between case —
  a short list plus free space — is unverified.

- Replaced the recording reminder's full-viewport wash. `.recording-reminder:after` was
  `background:rgba(255,77,77,.1)` over `inset:0`; `globalThis.hallEReminder()` (native-service-owned) adds
  the class for one second while recording. Rendered for the first time this run as scenario `48`, it tinted
  the entire page mauve — paper wordmark, every label and the nav — which reads as a rendering fault, and it
  spent the single red on a wash. It is now `box-shadow:inset 0 0 0 .25rem var(--rec)`: a red frame, equally
  visible at a glance, content untouched. Compare `48-recording-reminder` before and after.
- Gave the toasts room. `.toast` sat at `bottom:calc(var(--nav-h) + safe)` and `--nav-h` (5.25rem) reaches
  exactly the nav's top edge, so a toast was flush on the nav; `.toast+.toast`'s 3.75rem offset is one toast
  height, so two toasts were flush on each other. Both gained `var(--s-2)` and the stack offset went to
  4.25rem. Seen in `45-toasts` before and after.
- Added `.agenda-line` for the notice that has no action (above).
- Added `.row[data-tone=needs]:active{background:var(--bg-elev)}` — the ordinary pressed tone is that row's
  resting tone, so it presses downward instead of not moving.

### `src/project-picker.mjs`

`Mismo nombre · ref. {last 4 of the id, upper-cased}` removed (`mobile-smells.md` W2: a database id fragment
turned into a label, Smell 2). `detail` is now just `option.workspace`; `duplicate` is still computed and
reported. Consequence, stated plainly: when native sends two projects with the same name and **no**
`workspace`, the picker shows two rows a screen reader cannot tell apart. There is nothing real to put
there — native sends `{id, name}` only — and an id slice is not something a person can act on.
`tools/evidence-fixtures.mjs`'s duplicates do carry a workspace, so `test/ui-dom.test.mjs`'s
"duplicate names are distinguishable to a screen reader" still holds; only `test/project-picker.test.mjs`
needed updating (see §4).

### `src/index.html`

`git diff --word-diff` shows exactly two changes and nothing else — title, noscript text and the rest of the
CSP are byte-identical to HEAD:

- `theme-color` `#111113` → `#33353a`
- CSP gained `font-src data:` and nothing looser.

### `src/model.mjs`

Copy (see §2), plus one real fix found by rendering scenario `48`: the browser demo's
`setInterval(…,1000)` overwrote `data.active.elapsedMs` with `Date.now()-demoStarted` even after a native
snapshot had arrived and `demoStarted` was still 0, so a native-pushed recording showed a timer of
`29947781:36` instead of `12:34`. It is a race — `11-recording-screen-capture` happened to be captured
between ticks and looked right — and it hid behind the evidence harness until now. The loop is now guarded
by `data.preview`, which is correct everywhere: `start()` only reaches that line in the browser preview, and
on a phone the elapsed time is native's to report. **Scope, honestly:** `start()` returns early when
`globalThis.HallENative` exists, so on a real phone the interval is never created and this bug could not
reach a user. It is a harness fix that stops the evidence set lying about the timer, not a shipped-bug fix.

### `THIRD_PARTY_NOTICES.txt`

Gained SIL OFL 1.1 notices for both fonts. **Verified against upstream this run**, not trusted from the
earlier run:

```
curl -sS https://raw.githubusercontent.com/IBM/plex/master/LICENSE.txt
curl -sS https://raw.githubusercontent.com/evilmartians/mono/main/OFL.txt
```

- Both upstream copyright/preamble blocks are quoted verbatim (`diff` against the fetched files: no
  differences; IBM's file is CRLF, ours LF).
- The two upstream OFL bodies are byte-identical to each other once CRLF is normalised, so the licence text
  is quoted once, under a line saying so, and our copy `diff`s clean against upstream.
- `build.mjs` still copies the file (`copyFile('THIRD_PARTY_NOTICES.txt', out+'/THIRD_PARTY_NOTICES.txt')`),
  and `cmp src vs built` passes.

### Fonts

IBM Plex Sans (variable, latin) and Martian Mono (variable, latin) are embedded as base64 `@font-face` at the
end of `app.css`. Verified byte-identical to the prototype assets this run:

| | bytes | sha256 (first 16) |
|---|---|---|
| embedded IBM Plex Sans | 32580 | `89117d7b5c787107` |
| `prototype/assets/ibm-plex-sans-latin-wght-normal.woff2` | 32580 | `89117d7b5c787107` |
| embedded Martian Mono | 27588 | `371753d31b68afb6` |
| `prototype/assets/martian-mono-latin-wdth-normal.woff2` | 27588 | `371753d31b68afb6` |

`font-weight` / `font-stretch` ranges match the prototype's declarations. `tools/embed-fonts.mjs` (new) is
the generator. No new file is served, so `MainActivity.kt`'s allow-list needs no entry.

### Built bundle `android/app/src/main/assets/orbita/`

Rebuilt from `src` with Node 22.22.1; on disk and consistent. `app.js` 248 637 bytes,
`build-info.json` `networkDependencies: 0`. `cmp` of `app.css`, `index.html` and `THIRD_PARTY_NOTICES.txt`
against their `src` originals: identical.

---

## 2. Strings changed or removed (old → new)

UI language unchanged: Spanish of Chile, tuteo.

### Removed outright

| Old | Why |
|---|---|
| `Guardar .md en el teléfono` / `Próximamente` | smell W1 — roadmap shown as disabled buttons |
| `Compartir enlace` / `Próximamente` | same |
| `Compartir no publica la reunión ni cambia quién puede verla.` | W3 — reassurance nobody asked for |
| `Se puede asignar después` | W4 — hint repeats the control |
| `Para crear uno nuevo, escribe su nombre en el buscador.` | W4 — the placeholder already says it |
| `Para pegarla en otra app` | W4 |
| `El archivo de audio de este teléfono` | W4 |
| `Sin vincular` / `Vinculado` / `No disponible` (settings badge) | "Not fixed" §4 — permanent badge repeating the h2 beside it |
| `Esta versión de prueba (staging) no puede vincular dispositivos porque usa el servicio de producción.` | leak; now `No disponible en esta versión de prueba.` |
| `Confirmada en tu cuenta` (meeting status) | 3.3 — the server's sync state for the normal case |
| `Por comenzar` (meeting status) | 3.2 — default permanent state shown as a status |
| `Editar` (default label on every project row) | audit line 194 — a chevron is enough |
| `Los eventos de las cuentas de Android aparecen cuando se sincronizan con el calendario de este teléfono.` | explains the mechanism |
| `Revisa que los avisos lleguen a este teléfono` | **this run** — hint restates `Probar un aviso` |
| `Permiso de Android para avisar a la hora exacta` | **this run** — audit: `Avisos a la hora exacta`, no hint |
| `Recupera reuniones que eliminaste` | **this run** — hint restates `Papelera` |
| `Mismo nombre · ref. {4 chars of the id}` | **this run** — W2, a database id fragment as a label |
| `Elige cuáles quieres ver y tu agenda vuelve a llenarse.` | **this run** — audit §3 D: the body repeated the `Elegir calendarios` button. The card now has none; `ic-agenda-notice` skips the `<p>` when `body` is empty |
| `IMBA Context` as a brand bar on every screen | W6 — furniture |

### Rewritten

| Old | New |
|---|---|
| `Se crea en tu cuenta. Crearlo no comparte ni publica nada.` | `Se crea en tu cuenta.` |
| `Compartir archivo parcial` | `Compartir audio incompleto` |
| `Los cambios quedan en este teléfono hasta que el servidor confirme la sincronización.` | `Los cambios quedan en este teléfono hasta que se sincronicen.` |
| `Android ya no preguntará por el calendario.` | `El acceso al calendario está bloqueado.` |
| `Abre los ajustes de IMBA Context y activa Permisos › Calendario; al volver, tu agenda se actualiza sola.` | `Abre los ajustes de IMBA Context y activa Permisos › Calendario.` |
| `Detener grabación` / `Terminar grabación` / `Detener reunión` (three verbs, one action) | `Detener` |
| `Grabando · {mm:ss}` in the return pill | `Grabando` + a separate clock span |
| full two-sentence consent always on screen | `Graba solo con el permiso de quienes participan.` + `Más` revealing the audio-deletion sentence |
| `{n} reuniones` (rendered `1 reuniones`) | `1 reunión` / `{n} reuniones` |
| `Usa tu correo de Gmail u otro … Después puedes conectar otros calendarios.` | **this run:** second sentence dropped (roadmap aside) |
| `No se encontraron calendarios en este teléfono.` | **this run:** `No hay calendarios en este teléfono.` |
| `En Cuentas puedes conectar Google Calendar para ver sus eventos aquí.` | **this run:** `Conecta Google Calendar en Cuentas.` |
| `El calendario de este teléfono no respondió. Dejamos a la vista lo último que sí leímos.` | **this run:** `Ves lo último que se pudo leer.` — what the person sees, not how the phone misbehaved |
| `Transcripción lista · tu cuenta` | **this run:** `Transcripción lista` (fallback only; a native-supplied `accountAudioState` still passes through unchanged, which `test/transcript-copy.test.mjs` pins) |
| `No hay reuniones. Cuando quieras, graba una.` | **this run:** `No hay reuniones este día.` — it also renders for any selected calendar day |

### Tests updated for these strings

`test/account-startup.test.mjs` and `test/model.test.mjs` were updated by the earlier run for the status and
agenda-notice copy. `test/ui-dom.test.mjs` was updated for the approved behaviour change (see §4).

### Strings pinned outside my paths

Every removed or rewritten string above was grepped across `android/app` (excluding the generated
`assets/orbita` bundle and the gitignored `app/build/` intermediates). **No Kotlin unit or instrumented
test pins any of them**: the three test files that mention "orbita" use it only as a SharedPreferences key
prefix. What the grep did find, for the coordinator rather than for me to change — these are native strings
in `.kt` files, which are outside my paths:

| String | Native file(s) |
|---|---|
| `Terminar grabación`, `Detener reunión` | `MeetingRecordingService.kt`, `MicConflictController.kt`, `AccountCalendarActivity.kt`, and `MicConflictTest.kt` (a native test, pinning native copy) |
| `Guardar .md …` | `AccountCalendarActivity.kt`, `MainActivity.kt` |
| `Compartir enlace` | `AccountCalendarActivity.kt`, `TranscriptSharing.kt` |
| `…hasta que el servidor confirme la sincronización` | `AccountCalendarActivity.kt` |

The web UI now says `Detener` for the stop action while the notification and the mic-conflict dialog still
say `Terminar grabación` / `Detener reunión`. Worth aligning, in a `.kt` change I am not allowed to make.
The design branch README's claim of ~99 remaining `Hall-e` literals in Kotlin was **not** verified.

---

## 3. Deliberate deviations from the prototype

| # | Prototype | Shipped | Why |
|---|---|---|---|
| D1 | `Detener` is a **paper** pill with a red dot (`proto:236`) | **graphite** pill, red dot `--rec` | The task text specifies "graphite pill with red dot". It also removes the second red `#d12f2f` the earlier run had introduced to make the dot readable on paper, restoring `GRAFITO.md`'s "un solo rojo". Contrast of the dot is ~2.9:1 either way (it is `aria-hidden` and the word `Detener` carries the meaning); `--fg` on graphite is 8.3:1. |
| D2 | blurred red glow behind the wordmark, driven by `Math.random()` (`proto:301–309`) | **not shipped** | `GRAFITO.md` §Decisiones: "Sin telemetría falsa." `model.mjs` has no audio level from native. This is conflict G1 in `mobile-smells.md`, resolved against the prototype. |
| D3 | `translate` property, `inert`, `100dvh`, `color-mix()` | `transform`, `aria-hidden` + removal, `--vvh` with a `100vh` line before the `@supports(height:100dvh)` override, hex only | Chrome 100 floor. Verified by grep: no `color-mix(`, no `translate:`/`scale:`/`rotate:` properties, no `:has(`, no `@container`, no bare `dvh`. (`inset:0` is used twice and is supported since Chrome 87.) |
| D4 | — | `.stop` (the signed-out callout's Detener) is graphite too | Changed **this run**. It had stayed paper because a graphite button on a `--bg-elev` callout would vanish; `--bg-elev-2` (the same tone the quiet buttons on callouts now take) solves that, so the callout no longer has two paper buttons side by side with the red dot sitting on paper. Seen in `41-signed-out-recording`. |
| D5 | mono, uppercase, tracked kicker `Context` on the top line (`proto:54`, `:205`) | **no kicker**; the top line is the date alone | `mobile-smells.md` conflict G2: the guide's Smell 1 is exactly a mono uppercase tracked eyebrow. The product name is already in the title and the launcher; the date is the only thing on that line that tells the person anything. |
| D6 | mono nav labels (`proto:151`) and mono uppercase sheet/field labels (`proto:175`) | sans, sentence case | Same G2 decision. `grep "text-transform\|var(--mono)" src/app.css` now returns three lines: `.date::first-letter` and `.calendar-toolbar h2::first-letter` (sentence case, not uppercase labels), the timer, and the return pill's clock — mono only for changing figures, as `GRAFITO.md` asks. |

---

## 3b. `audit/mobile-smells.md`, finding by finding

The audit has three parts: §1–§3 against **`main`**, §4's W-rows against this **design branch**, and §5's
G-rows (conflicts inside the approved prototype). `main`'s `app.imba`/`app.css` had already been replaced on
this branch before either run of this task, so most §1–§3 findings are "gone with the rewrite" rather than
fixed one at a time. Each row below was checked by grepping its exact text or selector against the current
`src/`. The greps whose output is quoted here were re-run against the final tree:

```
grep -n "gradient" src/app.css
  36:  background-image:radial-gradient(130% 62% at 50% 0%,var(--bg-2) 0%,var(--bg) 64%);
grep -n "border:1px\|border: 1px\|inset 0 0 0 1px" src/app.css   → no output
grep -n "var(--mono)\|text-transform" src/app.css
  76:  .live-pill .clock{font-family:var(--mono);…}
  121: .date::first-letter,.calendar-toolbar h2::first-letter{text-transform:uppercase}
  162: .timer{font:300 var(--fs-timer)/1 var(--mono);…}
```

**Correction to an earlier draft of this file:** it claimed the gradient grep returned no hits. It returns
one, and the line is **byte-identical to `prototype/index.html:38`** — the page background that audit §5 G4
flags ("never use a gradient where a flat colour works… very subtle"). It is kept because it is the approved
prototype's own background, not something introduced here; see §6.10 for the owner. The prototype's **other**
radial gradient (`proto:80`, the red glow behind the wordmark) is **not** shipped — that is D2.

| Group | Status |
|---|---|
| **1.1–1.16** mono eyebrows, `REC`/`MIC`/`PAUSA` channel readout, rivets, lamp sockets, mint corner tabs, `deploy-bay`, `ES`/`EN`, `device-orbit`, `↗`, `Ver calendario →` | Gone. No `.eyebrow`, `.record-channel`, `.tech-record`, `.device-orbit`, `.link-deck`, `'PAUSA'`, `'ES'`, `'↗'` or `→` survives in `src/`. `Español`/`Inglés` are the language labels. |
| **3.1–3.5** badges and fake telemetry | Gone: no `Por vincular` pill, `DRAFT` renders no status, `Confirmada en…`/`Reunión de Hall-e` removed, the detail status is a plain line, statuses are `--fg-dim` with colour only for recording and error. |
| **3.x** stop square blinking | **Fixed this run** (§1, `app.css`). |
| **4.1–4.7** main's gradients, glows, aurora, robot intro | Gone: no `linear-gradient`, no `landing-assembly`, no `halle-intro`. One `radial-gradient` remains, the prototype's own page background (see above and §6.10). |
| **5.1–5.6** card nesting, identical boxes, bordered nav | Gone: no `border:1px` anywhere in `app.css`, depth is tone + shadow, the 52-project pill wall became one chip plus a sheet, `.capture-card` is a tone-only row (the class name is all that is left of the old card). |
| **5.7** loading text in a bordered card | **Fixed this run**: `.agenda-line` (§1). |
| **6** glyph icons `⌂ ▦ ◇ ◎ ☷ ◌ ⊙ ◈ ⌑ × ‹ ›` | Gone; `src/icons.mjs` stroke SVGs throughout, trash icon for delete, SVG chevrons. |
| **7** performative copy (`Deja fluir las ideas.`, `Hazle espacio.`, `Tu teléfono y tu Mac, en sintonía.`, `Todo empieza con un QR.`, `A tu manera`, `Tu tiempo`) | Gone. |
| **7** `Tu día tiene espacio. Graba una idea cuando aparezca.` | **Fixed this run** → `No hay reuniones este día.` |
| **§3 R rows** `Compartir .md`, `Terminar grabación`/`Detener reunión`, `Nueva reunión de Hall-e`, `Ver reunión de Hall-e`, `Nota local`, `Compartir archivo parcial`, `← Volver`, `el servidor confirme`, `Se sube y transcribe…`, the two-sentence consent, the sign-in second sentence | All applied (some by the earlier run, some this run — see §2). |
| **§3 R rows** `no_calendars` title + body, `query_failed` body, `none_selected` body, `Transcripción lista · …` | **Fixed this run** (§2). |
| **W2** duplicate-name `ref.` fragment | **Fixed this run** (§1). |
| §3 `app.imba` rows 193–end: `Editar` on every project row, `+ Nuevo proyecto de la cuenta` / `+ Nuevo proyecto local`, `{n} reuniones` plural bug, the staging leak, `Todo empieza con un QR.`, `Tu Mac, vinculado.`, `↗`, `A tu manera`, the linked badge, the four restating hints (402, 408, 419, 431) | All applied. Four separate greps over `src/`, each returning nothing: `grep -rn "'Editar'" src/`, `grep -rn "↗" src/`, `grep -rn "servidor confirme" src/`, `grep -rn "versión de staging\|(staging)" src/`. (A bare `staging` grep would still hit `data.staging`, the real flag — hence the narrower pattern.) `32`/`33` show `Nuevo proyecto` and `1 reunión`; `35` shows `Vincula tu computador` with no badge; `37` shows `No disponible en esta versión de prueba.` |
| §3 `model.mjs` rows: 13 `· Hall-e`, 15/16 `Grabación de Hall-e`/`Confirmada en`/`Reunión de Hall-e`, 19 `Por comenzar`, 35 the Android-sync explanation, 38 the blocked-permission card, 39 `no_calendars`, 40 `none_selected` body, 41 `query_failed` body | All applied (39, 40, 41 and 13 this run). |
| §3 `model.mjs` row 51 — the four cloud-agenda notices (`No se han podido consultar…`, `Comprueba tu conexión y revisa los permisos en Cuentas`, `Se muestran los últimos eventos…`, `Consultando…`) | **Marked K by the audit** — real state, kept verbatim. Seen in `49` and `50`. Their presentation changed (5.7), their wording did not. |
| §3 `index.html` row: `<title>Hall-e · Órbita</title>` (`Órbita` is an internal codename) | Already `IMBA Context` on this branch; `grep "Órbita" src/` → no output. The noscript line is `Activa JavaScript para abrir IMBA Context.` |
| §4 **W1, W3, W4, W6, W7, W8, W9, W12** | All applied by the earlier run (roadmap rows, reassurance copy, restating hints, brand bar, 1px outlines, nested callout, the ring-mark disc, the old palette). `border:1px` grep above is empty. |
| §4 **W5** "one state shown six times while recording" | Applied: the capture screen has clock + one status line + `Detener` (`05`). The return pill renders only when `!capturePage!` (`app.imba:480`), the nav tab is still `Inicio`, and nothing pulses but the status dot. |
| §4 **W10** uppercase tracked sheet/settings headers | Applied: `Usados hace poco`, `Todos los proyectos` (`21`), `Agenda y avisos`, `Tus grabaciones` (`35`) are sans, sentence case. Consistent with the D5/D6 decision on G2. |
| §4 **W11** `play` icon on the two share rows | Applied: both are `<ic-icon name='share'>` (`app.imba:307`, `:312`). |
| §4 **W2** duplicate-name `ref.` fragment | **Fixed this run** (§1). The audit's own note confirms the cause: native does not send `workspace` (README `:111`). |
| §5 **G1** the `Math.random()` glow | Resolved against the prototype — D2. |
| §5 **G2** mono uppercase kicker / nav / sheet labels | Resolved against the prototype — D5, D6. |
| §5 **G3** `Listo para grabar` in the idle state | Kept. The audit itself calls it borderline: plain text holding a fixed-height slot, not a badge. Seen in `01`. |
| §5 **G4** the page-background gradient | **Kept, and it is the one gradient in the file** — see above and §6.10. |
| `Agenda privada` (§3, target **unknown**) | Left alone — see §6.2. |
| `Transcripciones de mi cuenta` hint | Left alone, with a reason — see §6.3. |
| §3 `model.mjs:38` body | Partly applied. The audit's rewrite is `Actívalo en Permisos › Calendario.`; shipped is `Abre los ajustes de IMBA Context y activa Permisos › Calendario.` The title is the audit's. Kept longer on purpose: it names where to go, and the person is leaving the app. Judgment call, flagged. |
| `Compartir audio incompleto` hint `La parte que alcanzó a grabarse` | Kept. It is close to restating "incompleto", but it says *why* it is incomplete. Judgment call, flagged. |

---

## 4. Tests

`test/ui-dom.test.mjs` was updated for what the approved design changes on purpose:

- `the mark records in one tap; recording shows a timer and an explicit Detener` →
  `the wordmark records in one tap and stops on the next; the pill names the same action`
- added `the mark moves only while recording, and never when motion is reduced`
- added `both embedded fonts load under the page CSP`
- added `the name and language chips open their own sheets`

The accessibility assertions were kept as-is: `every visible button has a name and a 44px touch target`, and
`large text (130%) keeps the sheet inside the viewport`.

`test/project-picker.test.mjs` — **this run** — `duplicate names are told apart by workspace, or by a
reference when native sends none` → `duplicate names are told apart by workspace; without one nothing is
invented`, and its assertion changed from `['Mismo nombre · ref. 1111', 'Mismo nombre · ref. 2222', '']` to
`['', '', '']`. The `duplicate` flag assertions were kept.

`test/model.test.mjs` — **this run** — two assertions were updated for the agenda-card copy above
(`no_calendars` body, `none_selected` body now empty with its `label` asserted instead, `query_failed` body),
and `every agenda state … gets its own card and action` no longer requires a `body`: a card whose title names
the problem and whose button names the action does not need a line between them repeating one of the two.

`test/brand-assets.test.mjs` is another agent's file and was not touched. It reads `src/app.css` and asserts
contrast for `accent-ink`, `rec-ink` and `needs`, which is why those three tokens are still declared
(see §6.4). It passes.

---

## 5. Checks run (Node v22.22.1, matching `.nvmrc`)

All from `/Users/Gabriel/Hall-e/.claude/worktrees/design-grafito/android/mobile-ui`, with
`PATH=/Users/Gabriel/.nvm/versions/node/v22.22.1/bin:$PATH` (`node -v` → `v22.22.1`).

| Command | Result |
|---|---|
| `npm test` | **75 pass, 0 fail** against the final tree (re-run after every edit batch; the last run was after the agenda-card, toast, reminder and demo-timer changes) |
| `npm run build` | ok — `Imba mobile UI: 248637 bytes JS; packaged locally, no network assets.` |
| `npm run evidence` | 51 screenshots + `report.json` into `docs/design/grafito/evidence/mobile/` |
| `cmp THIRD_PARTY_NOTICES.txt ../app/src/main/assets/orbita/THIRD_PARTY_NOTICES.txt` | identical |
| font sha256 vs prototype woff2 | identical, both files |
| wordmark STROKES/DOTS/constants vs prototype | identical |
| OFL text vs upstream `IBM/plex` and `evilmartians/mono` | identical |
| `git diff --word-diff src/index.html` | only `theme-color` and `font-src data:` |

`npm ci` was **not** needed: `node_modules` was present and `npm test`/`npm run build` both ran clean.

`verify-assets.mjs` was **not** run and cannot pass here: it fails whenever `git status --porcelain` on the
assets directory is non-empty, which it is by design until the coordinator commits the rebuilt bundle.

### Evidence reviewed by eye

Method, so the claim is checkable: before each regeneration the whole PNG set was copied to a scratch
directory and `cmp`'d against the new one, so "what changed" is a fact, not a guess. Every file that
differed was opened, plus every file not yet opened at full size. **All 51 of the final run have now been
looked at**, not only their metrics. Four defects were found this way and fixed (the quiet-button
affordance, the toast spacing, the reminder wash and the clobbered timer — all in §1); the rest is clean:

- The capture screens (`05`, `06`, `07`, `10`, `11`, `48`) are vertically centred and calm, the wordmark is
  large, and `06-recording-mid-draw` catches the lead lines rising mid-draw as the prototype does.
- The chips wrap instead of truncating at 320 px (`15`, `27`, `38`, `47`) and at 130 % text (`16`, `26`).
  The five-tab nav fits at 320 px.
- Every sheet (`08`, `17`, `18`, `19`–`27`) sits inside the viewport, including with the keyboard up (`25`).
- The sole action reads as a button in `12`, `14`, `34`, `42` and both dialogs (`43`, `44`).
- `44-dialog-new-project` shows `1 reunión`, singular — the old `1 reuniones` bug.
- The logo dots are the accent in idle (`01`), recording (`05`), saved (`07`), paused (`10`), signed-out
  (`40`) and loading (`39`).
- Four scenarios were added this run for states nothing covered: `48-recording-reminder` (the red frame),
  `49-agenda-notice-loading` (plain line, no card), `50-agenda-notice-retry` (card with `Actualizar
  agenda`) and `51-agenda-card-no-body` (the one card whose body was deleted). Each asserts its own DOM
  shape in `report.json`: `card? false line? true`, `card? true`, and
  `{"paragraphs":0,"gapTitleToButton":16}` — the card's spacing comes from its flex gap, not from the
  paragraph that is now absent, so the title and button do not touch.

One caveat on `cmp`: the set is **not** byte-reproducible across runs. Two dates appear within a single run
— preview scenarios say "Miércoles, 9 de diciembre" and native ones "Jueves, 10 de diciembre" — because
`tools/scenarios-after.mjs` builds `TODAY` with `toISOString().slice(0,10)`, which is UTC, while the preview
derives its own date locally. That is a harness artifact, not a UI bug, and it is **not** what I first
assumed (a run crossing midnight). Whether it fully explains the byte differences between runs is
**unverified**; it is the reason `cmp` is used only to decide what to look at, never as a pass criterion.

`report.json` records `scrollHeight` per scenario. The figures quoted in this file were dumped from the
**final** `report.json` with
`node -e "require('./report.json').filter(x=>x.scrollHeight<=x.height)"` and its complement, not recalled.
Nineteen scenarios fit their viewport exactly: `05`, `06`, `07`, `08`, `10`, `11`, `29`, `30`, `31`, `32`,
`33`, `34`, `35`, `39`, `40`, `41`, `44`, `48`, `49` — all 844/844. The rest are taller because they carry a
list, a banner or an expanded section below the fold, which is expected on a scrolling page.

Not fixed, noted: in `09-starting` the disabled graphite `Detener` pill sits at the global
`button:disabled{opacity:.45}`, which on graphite is murky. It is a disabled control shown for the moment
the mic is activating, the status line says `Activando el micrófono…`, and WCAG exempts disabled controls,
so the blanket rule was left alone rather than special-cased.

---

## 6. Left undone, unverified, or for someone else

1. **Duplicate project names with no workspace are now indistinguishable.** W2 was applied (see
   `src/project-picker.mjs` in §1). Native sends `{id, name}`, so when two projects share a name the picker
   shows two identical rows. Giving them a real disambiguator needs a `workspace` field from native — a
   bridge change, outside this task. Not visible in the evidence: `23-picker-duplicates` uses fixtures that
   do carry a workspace.
2. **`Agenda privada`** and its hint `Reuniones, grabaciones y transcripciones de tu cuenta` were left alone.
   `mobile-smells.md` marks the target wording **unknown** and says it needs the owner.
3. **`Transcripciones de mi cuenta`** kept its hint `Del teléfono y del computador`. The audit's D verdict was
   for main's `Leer transcripciones del teléfono y del Mac`, which fully restated its label; this rewrite adds
   scope the label does not carry. Judgment call, flagged here.
4. **`--bg-deep` was deleted** (unused). `--accent-ink`, `--rec-ink` and `--needs` were *restored* after being
   briefly deleted, because `test/brand-assets.test.mjs` — another agent's file — asserts contrast ratios for
   them by reading `src/app.css`. `--needs` now has a rule (§1); `--accent-ink` and `--rec-ink` remain
   declared but unconsumed. That is the other agent's call, not mine.
5. **Chrome 100 behaviour is unverified on a real device.** The evidence runs in current headless Chrome on
   macOS. The floor was checked by grepping for the features `GRAFITO.md` forbids, not by running on
   Chrome 100 or on an Android WebView.
6. **No `.kt`, `res/` or gradle file was touched**, so `OrbitaStyle.kt`, `styles.xml` and
   `MainActivity.kt:1747`'s pre-load `BACKGROUND` colour are someone else's to align with `#33353a`.
7. **macOS app untouched**, per the owner's decision: `Sources/`, `Tests/`, `Package.swift` and the root
   `THIRD_PARTY_NOTICES.md` were not opened.
8. **The recording reminder is unverified end to end.** `globalThis.hallEReminder()` is called by the
   native service, which is `.kt` and out of my paths. Scenario `48` calls it directly from JS, so what is
   verified is the CSS and the one-second class, not that native still invokes it correctly.
9. **The red reminder frame is my design call, not the prototype's and not the audit's.** Neither document
   says anything about `hallEReminder`. I replaced a full-page red wash with an inset frame because the wash
   recoloured the wordmark and every label; the frame is a judgment, and the owner may want something else
   (a different thickness, a toast, nothing at all). Its visibility is also **unverified** on real hardware:
   a `position:fixed` inset ring can be clipped by rounded display corners, a notch, or the system bars,
   none of which headless Chrome at 390×844 reproduces.
10. **The page background keeps one `radial-gradient`**, identical to `prototype/index.html:38`. Audit §5 G4
   flags it against "never use a gradient where a flat colour works" and calls it very subtle. Kept because
   it is the approved prototype's own background; **it is an owner decision**, and flattening it to `--bg`
   is a one-line change.
11. **46 files under `Sources/` are modified in this worktree and they are not mine**
    (`git status --short -- Sources Tests Package.swift | wc -l` → 46). They are the
   macOS Swift app. I did not open, edit or inspect them, and my task put macOS out of scope — but the
   owner's instruction in this session was that **only the Windows desktop app gets Grafito and the Mac app
   stays Swift as it is**. Whoever reviews this branch should check what those changes are before the branch
   is merged. The same applies to the `.kt`, `res/` and `OrbitaStyle` changes, which belong to the other
   Android agent.
12. **Three states have no screenshot.** Each is built only from classes several images already cover
    (`.callout`, `.dialog`, `.row`, `.pill`, `.button`), so no scenario was added, but none was looked at:
    the short-recording prompt (`app.imba:378` `.callout` — `¿Guardar esta grabación breve?` / `Descartar`),
    the move-to-trash dialog (`:830` `.dialog` — `¿Mover a la papelera?`, whose sibling `43-dialog-trash`
    *was* looked at), and the calendar-event detail (`:653`–`:684` `.row`/`.button` — `Abrir llamada`,
    `Grabar esta reunión`). All three need native data the fixtures do not produce.
13. Nothing was committed, pushed, deployed or installed. No CI was dispatched.

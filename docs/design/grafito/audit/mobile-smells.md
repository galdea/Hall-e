# Android web UI — LLM UI smell audit (read-only; nothing was edited)

Main's Android UI has every smell in the guide except the purple palette and emoji. The design branch removes most of them but adds new leaks and replaces the gradients with an outline on every surface. The approved Grafito prototype itself contains four patterns the guide flags (last section).

**Paths**
- `M/` = `/Users/Gabriel/Hall-e/android/mobile-ui/src/` (main; `git diff HEAD -- android/mobile-ui` is empty, so this is committed state)
- `D/` = `/Users/Gabriel/Hall-e/.claude/worktrees/design-imba-context-mobile/android/mobile-ui/src/`
- Guide: `/private/tmp/claude-501/s/296468733538/scratchpad/gist/LLM_UI_SMELLS.md`
- Prototype: `/private/tmp/claude-501/s/296468733538/scratchpad/proto/v1/index.html` (`proto:N`)

**Evidence limits**
- Viewed: all 12 `before/*.png` (main, browser preview with demo data), all 6 `device/*.png` (design branch), and 4 of 23 `after/*.png` (06, 09, 11, 22).
- No screenshot of main shows: loading and signed-out screens, agenda cards, paired or staging link card, Cuentas tab, PAUSA state, short-recording prompt, dialogs, toasts, schedule page. Findings there are marked **code-only**.
- `M/app.css` lines 2, 4, 13, 30, 44 and 45 each hold dozens of rules, so I cite line plus selector.

## 1. Main: rendered findings

### Smell 1 — Monospace eyebrows and tactical furniture

| # | Where | Exact text / CSS | Seen in | Why unmotivated | Fix |
|---|---|---|---|---|---|
| 1.1 | `M/app.css:2` `.eyebrow` | `font:400 11px/1.5 ui-monospace,monospace;letter-spacing:1.4px;text-transform:uppercase` | 01, 08, 09, 11 | Mono caps tracking on ordinary dates and slogans | Delete the rule. Where the content is real (1.2), restyle as proto `.date` (`proto:55`, 13px sans, sentence case) |
| 1.2 | `M/app.imba:154`, `:261` | date eyebrow (`MIÉRCOLES, 9 DE DICIEMBRE`, `9 DE DICIEMBRE`) | 01, 09 | Content is real, styling is not | Keep the date, restyle |
| 1.3 | `M/app.imba:235` | `'Tu tiempo'` above `Calendario` | 08 | Adds nothing to the h1 | Delete |
| 1.4 | `M/app.imba:358` | `'A tu manera'` above `Ajustes` | 11 | Same | Delete |
| 1.5 | `M/app.imba:312` | `'Nueva reunión'` as eyebrow, slogan as h1 (`:313`) | code-only | Real title demoted under a slogan | Make `Nueva reunión` the h1 |
| 1.6 | `M/app.imba:170`, `:175`, `:180` + `M/app.css:13` `.record-channel` | `'PAUSA'`, `'REC'`, `'MIC'`; `font:400 9px/1.4 ui-monospace,monospace;letter-spacing:1px` | 01, 06 (`PAUSA` code-only) | Fake channel readout; the label and red square already carry the state | Delete the three spans and the rule |
| 1.7 | `M/app.css:13` `.tech-record:before, :after` | 3px "rivets": `background:#b5a384;box-shadow:0 0 0 1px #11191b` | 01, 06, 12 | Fake screws on a button | Delete |
| 1.8 | `M/app.css:13` `.tech-record .record-glyph` and `.record-glyph:after` | ringed socket `border:1px solid #9a967e…box-shadow:inset 0 1px 5px #000,0 1px 0 #ffffff24`; lamp `box-shadow:0 0 7px #74e5c55c` | 01, 06 | Skeuomorphic indicator lamp | Delete; proto uses a flat 9px `.reddot` only while recording (`proto:66`, `:224`) |
| 1.9 | `M/app.css:31` `.record-project:before, :after` | two 20×3px mint tabs with `box-shadow:0 0 8px #74e5c54a` | 01–04, 06, 07, 12 | Corner brackets / fingernail tabs | Delete |
| 1.10 | `M/app.css:30` `.record-project` | `border-radius:5px 5px 18px 18px;…animation:deploy-bay .65s`; keyframes at `:34` | 01 (static) | A "bay deploying" under the button; the panel is always open (`M/app.imba:183` `data-open=true`) | Delete animation and asymmetric radius |
| 1.11 | `M/app.css:74` `.speech-label`; `M/app.imba:196` | `font:9px/1.4 ui-monospace,monospace;letter-spacing:1.7px;text-transform:uppercase` → `IDIOMA` | 01, 06, 07 | 9px mono caps for a form label | Restyle as a normal label, or move into the sheet as in proto |
| 1.12 | `M/app.css:76` `.segmented.speech-toggle button`; `M/app.imba:198–199` | mono `'ES'` / `'EN'` | 01 | Codes instead of words | `Español` / `Inglés` (`proto:270–271`) |
| 1.13 | `M/app.css:44` `.link-deck:before` | 32×3px mint tab, `box-shadow:0 0 12px #78e7c563` | 11 | Same bracket motif | Delete |
| 1.14 | `M/app.css:44` `.device-orbit`, `.device-screen` | 48px ringed disc with halo `box-shadow:0 0 0 6px #89c7ad06`, CSS-drawn laptop | 11 | Decorative emblem | Delete, or use one plain icon |
| 1.15 | `M/app.imba:373` | `'↗'` inside the scan button | 11 | Arrow means "external link"; the button opens a scanner | Delete |
| 1.16 | `M/app.imba:229` | `'Ver calendario →'` | 03, 05 | Decorative arrow; duplicates the Calendario tab on the same screen | Delete the link, or drop the arrow |

Mono that is motivated (the guide's Eyebrows check allows it for real output; proto uses mono for the timer, `proto:62`, `:125`):
- `M/app.css:12` `.capture-clock` (timer)
- `M/app.css:2` `.meeting time` (clock time)

### Smell 3 — Badges and fake telemetry

| # | Where | Exact | Seen in | Why | Fix |
|---|---|---|---|---|---|
| 3.1 | `M/app.imba:367`; `M/app.css:44` `.link-status:before` | dot pill `'Por vincular'` / `'Vinculado'` / `'No disponible'`; linked dot glows `box-shadow:0 0 7px #8be1c080` | 11 (`Por vincular`) | Always visible; repeats the h2 beside it (`:369`, `:375`) | Delete the pill |
| 3.2 | `M/model.mjs:19` `DRAFT:'Por comenzar'`; `M/app.css:2` `.meeting-status{color:var(--mint)}` | accent-coloured status under every future meeting | 05 | Default, permanent state shown as a status | Render nothing for `DRAFT` |
| 3.3 | `M/model.mjs:16` | `confirmed:'Confirmada en Hall-e'`, fallback `'Reunión de Hall-e'`; `:15` `'Grabación de Hall-e'` | code-only | The server's sync state, in accent colour, for the normal case | Render nothing; keep only `'Pendiente de sincronizar'` and `'Conflicto por resolver'` |
| 3.4 | `M/app.imba:264`; `M/app.css:2` `.notice` | status wrapped in a bordered 18px-radius card | 09 | One line of normal status in a box identical to the buttons below it | Plain text line under the title |
| 3.5 | `M/app.css:2` `.meeting-status` | all statuses in mint, e.g. `Audio guardado en el teléfono` | 03, 05, 08 | Accent colour makes plain status look like a link | Secondary text colour; colour only for recording or error |

No infinite or pulsing animation exists in main's CSS. The recording chest glow (`M/robot.mjs:75–82`, `M/app.css:11`) is tied to `data-active`, so it is state-motivated.

### Smell 4 — Gradients, glows, aurora

No purple or indigo anywhere. Decorative gradients that render:

| # | Where | Exact | Seen in | Fix |
|---|---|---|---|---|
| 4.1 | `M/app.css:13` `.hero-record.tech-record` | `background:linear-gradient(150deg,#3b4b4c,#142125 48%,#263539);box-shadow:inset 0 1px 0 #adc2b64d,inset 0 -3px 0 #060c0f,0 5px 15px #0005`, plus `:active` and `[data-active=true]` gradients | 01, 06 | Flat paper pill `#f6f4f0` / `#1d1a17` (`proto:97`) |
| 4.2 | `M/app.css:30` `.record-project` | `background:linear-gradient(135deg,#172426e8,#0d171be8);box-shadow:inset 0 1px #6d82733d,0 8px 20px #0002` | 01 | Delete; this is the guide's literal "135° diagonal gradient" |
| 4.3 | `M/app.css:44` `.link-deck` | `background:radial-gradient(ellipse at 12% 0,#25433c88,transparent 72%),linear-gradient(140deg,#1a292a,#0e191b);box-shadow:inset 0 1px #a5c5b22b,0 12px 30px #0002` | 11 | Flat `#3d4046` |
| 4.4 | `M/app.css:45` `.settings-surface` | `background:linear-gradient(145deg,#122021,#0d181b)` | 11 | Flat |
| 4.5 | `M/app.css:44` `.link-action` | `border:1px solid #b1edd7;box-shadow:inset 0 1px #ffffff40,0 3px 8px #0002` | 11 | Flat pill |
| 4.6 | `M/landing-assembly.mjs:10–16` | radial "aura" `#84e6d0`, two dashed ellipses rotating `rotate(${time*31} 24 35)` for 4.5s on first load | code-only | Delete with the robot intro |
| 4.7 | `M/app.css:11` `halle-intro[data-active=true] .robot-art:after` | `radial-gradient(#ffd0a8aa,#ff2b2470 35%,transparent 72%);filter:blur(2px)` | code-only (fallback image path) | Delete with the robot |

### Smell 5 — Card nesting and identical boxes

| # | Where | What | Seen in | Fix |
|---|---|---|---|---|
| 5.1 | `M/app.imba:183–204`; `M/app.css:30`, `:65`, `:67`, `:75` | bordered panel → bordered input → bordered chips → segmented box → pressed button: four outline levels | 01 | No panel. Three tone-only chips that open one sheet (`proto:229–234`, `:256–279`) |
| 5.2 | `M/app.imba:74–78` `.project-chips` | every project as a 48px bordered pill; 52 projects run several screens and slide under the nav | 04, 12 | One chip plus a sheet. The design branch's picker (`D/project-picker.mjs`) solves the structure |
| 5.3 | `M/app.imba:264–307`; `M/app.css:2` `.secondary`, `.notice` | detail page is a stack of same-size bordered boxes (status, Nota local, name, Escuchar, Compartir…) with no primary action | 09 | One primary action, the rest as a plain list |
| 5.4 | `M/app.imba:380–433`; `M/app.css:45` `.setting-symbol` | bordered tinted tile around each glyph, inside a bordered gradient card | 11 | Plain icon, rows on one tone surface |
| 5.5 | `M/app.imba:217`; `M/app.css:86` `.capture-card` | a second bordered card directly under the bordered panel | 07 | Tone-only row (`proto:120–123`, `:235–237`) |
| 5.6 | `M/app.css:2` `.bottom-nav` | `border:1px solid var(--line)` plus `box-shadow:0 -12px 30px #080e10cc` | all | Tone and shadow only (`proto:141–147`) |
| 5.7 | `M/app.imba:20–28`; `M/app.css:4` `.agenda-card` | loading text (`'Consultando los calendarios de Google…'`) gets a bordered card | code-only | Plain status line; a card only when there is an action |

### Smell 6 — Icons

No emoji in either checkout. Main uses Unicode glyphs as icons, rendered in whatever font the device has:

| Where | Glyph → meaning | Seen in | Fix |
|---|---|---|---|
| `M/app.imba:453`, `:456`, `:459`, `:463`, `:466` | `⌂` Inicio, `▦` Calendario, `◇` Proyectos, `◎` Cuentas, `☷` Ajustes | all (`◎` code-only) | Stroke SVGs as `proto:249–252`; `D/icons.mjs` already has a set |
| `M/app.imba:381`, `:387`, `:394`, `:400`, `:406`, `:416`, `:423`, `:429` | `▦ ◷ ◉ ◌ ⊙ ≡ ◈ ⌑` | 11 | `◌`, `⊙`, `◈`, `⌑` carry no meaning. Use real icons or none |
| `M/app.imba:55` | `'×'` as the delete button on each meeting row | 03, 05, 08 | × means close, not delete. Trash icon or overflow menu |
| `M/app.imba:241`, `:243`, `:260`, `:311`, `:385` (and each `.setting-chevron`), `:449` | `‹ › ← ›` and `×` as text | 08, 09, 11 | SVG chevrons |

### Smell 7 — Performative copy

| Where | Exact | Seen in | Fix |
|---|---|---|---|
| `M/app.imba:155` | `'Deja fluir las ideas.'` (h1 of the home screen) | 01, 06, 12 | Delete. Proto has a status line `Listo para grabar` in that slot (`proto:212`) |
| `M/app.imba:313` | `'Hazle espacio.'` | code-only | Delete; h1 = `Nueva reunión` |
| `M/app.imba:360` | `'Tu teléfono y tu Mac, en sintonía.'` | 11 | Delete |
| `M/app.imba:369` | `'Todo empieza con un QR.'` / `'Tu Mac, vinculado.'` | 11 / code-only | `Vincula tu Mac` / `Mac vinculado` |
| `M/app.imba:38` | `'Tu día tiene espacio. Graba una idea cuando aparezca.'` | code-only | `No hay reuniones este día.` (it also renders for any selected calendar day, `:255`) |

### Smell 8 — "Tasteful AI"

- **Main:** not present; no cream, serif or terracotta. Main's own monoculture is dark teal with mint `#74e5c5` (`M/app.css:1`), brass rivets and a rendered robot mascot.
- **Robot hero:** `M/intro.mjs`, `M/robot.mjs` and `hall-e.webp` take about 300px of the home screen (01). Grafito replaces it with the wordmark; delete it with the rest.

## 2. Main: dead or overridden code

Delete these; they are not visible smells.

**Overridden**
- `M/app.css:2` `.orbit-hero{background-image:radial-gradient(#24372f .65px,transparent .65px);background-size:24px 24px}` (dot grid) is cancelled by `M/app.css:8` `background:none`. Confirmed absent in 01.
- `M/app.css:2` `.hero-record{background:var(--mint)…}` is replaced by `.tech-record` at `:13`.
- The same layout rules are re-declared four times (`:9`, `:24`, `:38`, `:94` for `halle-intro`; `:22`, `:92` for `.orbit-hero`; `:29`, `:40`, `:91` for `.project-bay`).

**No matching element in `M/app.imba` or any `.mjs`**
- `M/app.css:2`: `.topbar` (only a `querySelector` at `M/model.mjs:340`), `.hal-control`, `.chest-lens` (triple glow `box-shadow:0 0 8px 3px #77ffb7b0,0 0 22px 10px #35e77b75,0 0 42px 15px #35e77b3d`), `.chest-light`, `.eye-clock` (mono), `.connection`, `.capture-hint`, `.stop-button`, `.week-day`, `.icon-button`.
- `M/app.css:4`: `.recording-panel`, `.record-heading`, `.settings-row`.
- `M/app.css:32`: `.project-bay-heading` (9px mono, 1.7px tracking) and `.bay-signal` (4px glowing square).
- `M/app.css:44`: `.device-choice`.

**Hidden or unused in the robot intro**
- `M/landing-intro.svg:17`, `:21`, `:24`: mono captions `WALL-E / HEART`, `HAL 9000 / MIND`, `HEART + MIND`, forced off by `M/app.css:27` `display:none!important`.
- `M/landing-intro.svg:2–11`: defs `metal`, `bevel`, `glass`, `tealGlow`, `portraitWindow`, `signal`, `topOrbit`, `bottomOrbit`, `fastener`, `indexMark` are referenced nowhere in `M/`.
- `android/mobile-ui/build.mjs:17` still copies `wall-e.webp` (410,736 bytes) and `hal.webp` (119,376 bytes), which only those hidden groups use.

## 3. Main: every user-facing string

Verdict: K = keep, R = rewrite, D = delete. Product name: main says `Hall-e`; the prototype says `IMBA Context` only in its `<title>` and kicker `Context` (`proto:6`, `:205`). Whether in-copy `Hall-e` becomes `IMBA Context` is **unknown** from the files I was given; rows marked † depend on it.

### `M/app.imba`

| Line | String | V | Rewrite / note |
|---|---|---|---|
| 28 | `Actualizar agenda` | K | |
| 38 | `Tu día tiene espacio. Graba una idea cuando aparezca.` | R | `No hay reuniones este día.` |
| 42 | `Nueva reunión de Hall-e` | R | `Nueva reunión` |
| 44 | `Nuevo evento de Google` | K | |
| 50, 74, 91, 263 | `Sin proyecto` | K | |
| 53, 222, 295 | `Compartir .md`; aria `Compartir archivo .md de {título}` | R | `Compartir` (`proto:225`); the file format is the builder's detail |
| 55 | `×`; aria `Eliminar {título}` | R | icon (see Smell 6); aria K |
| 63–66 | aria `Grabación breve sin decidir`; `¿Guardar esta grabación breve?`; `Guardar en mi cuenta`; `Descartar` | K | code-only |
| 73 | aria `Proyecto de la grabación` | K | |
| 78 | `+ Nuevo` | K | |
| 81–83 | `Nombre del proyecto`; aria `Nombre del proyecto nuevo`; `Crear`; `Cancelar` | K | |
| 89, 94 | `Proyecto`; `+ Nuevo proyecto` | K | |
| 129 | `Vista de prueba · datos de ejemplo` | K | browser preview only (`M/model.mjs:398`) |
| 134–135 | `Estás viendo los datos guardados en este teléfono. Vuelve a iniciar sesión para sincronizar tu cuenta.`; `Iniciar sesión` | R | `Ves lo guardado en este teléfono. Inicia sesión para sincronizar.` |
| 138–139 | `Comprobando tu cuenta de Hall-e…`; `Volver a comprobar` | K† | |
| 141 | `Inicia sesión en Hall-e` | K† | |
| 142 | `Usa Gmail u otro correo para ver tus reuniones en el teléfono y en el computador. Después podrás conectar otras cuentas de calendario.` | R | Drop the second sentence (roadmap aside) |
| 143–144 | `Iniciar sesión`; `Tus grabaciones de este teléfono siguen guardadas. Entra para sincronizarlas.` | K | |
| 146 | `Grabación en pausa mientras otra app usa el micrófono.` / `Hay una grabación en curso en este teléfono.` | K | |
| 148, 166 | `Reanudar grabación` | K | |
| 150, 210 | `Detener captura de pantalla` | K | |
| 151, 174 | `Terminar grabación` | R | `Detener` (`proto:224`); main uses three verbs for one action |
| 155 | `Deja fluir las ideas.` | D | |
| 159 | aria `Duración de la grabación` | K | |
| 160 | `En pausa · otra app usa el micrófono` / `Grabando` / `Activando micrófono…` | K / R / K | `Grabando en este teléfono` (`proto:326`) |
| 162 | `Grabación guardada` | K | same as `proto:333` |
| 164 | `Graba con el consentimiento de los participantes. Al guardarse la transcripción, el audio se elimina automáticamente del teléfono.` (variant: `Al sincronizarse…`) | R | `Graba solo con el permiso de quienes participan.` plus `Más` revealing `Cuando la transcripción se sincroniza, el audio se borra del teléfono.` (`proto:242–244`) |
| 169 | `Detener reunión` | R | `Detener`; it stops the recording, not the meeting |
| 170, 175, 180 | `PAUSA`, `REC`, `MIC` | D | |
| 177, 179 | aria `Grabar ahora`; `Grabar` / `Activando…` | K | |
| 186–187, 286 | `Nombre`; placeholder `Nombre de la reunión` | R | `Nombre (opcional)` / `Ej. Reunión con cliente` (`proto:275–276`); the placeholder repeats the label |
| 193 | `Se sube y transcribe automáticamente en tu cuenta de Hall-e.` | R | Permanent pipeline narration. Move behind `Más` or into Privacidad |
| 196–199 | `Idioma`; aria `Idioma de la transcripción`; `ES`; `EN` | K / K / R / R | `Español` / `Inglés` |
| 200 | `Se transcribe en este teléfono y el texto se guarda en tu cuenta.` | R | same as 193 |
| 203–204 | `Transcripción automática desactivada`; `Activar` | K | non-default state with an action; code-only |
| 209, 212 | `Grabando la pantalla`; `Grabar pantalla…` | K | |
| 217 | aria `Grabación {título}. {estado}` | K | |
| 224, 299 | `Copiar transcripción` | K | |
| 228–229 | `Reuniones de hoy`; `Ver calendario →` | K / D | |
| 233, 418 | `Transcripciones de mi cuenta` | K | |
| 235 | `Tu tiempo` | D | |
| 236–239 | `Calendario`; aria `Vista del calendario`; `Mes`; `Semana` | K | |
| 241, 243 | `‹`, `›`; aria `Período anterior` / `Período siguiente` | R | icons; aria K |
| 245 | `L M M J V S D` | K | |
| 257, 425 | `Agenda privada` | R | Meaning unclear next to `Calendario`; `:426` has to explain it. Target wording **unknown**, needs the owner |
| 260 | `← Volver` | R | icon + `Volver` |
| 271 | `Abrir llamada` | K | |
| 273 | `Ver reunión de Hall-e` | R† | `Ver reunión` |
| 279 | `Grabar esta reunión` | K | |
| 280 | `Nota local` | R | `Nota`; "local" is a storage detail |
| 283 | `Abrir en Calendario` | K | |
| 293, 297, 301, 303 | `Ver video de pantalla`; `Leer transcripción`; `Escuchar audio`; `Compartir audio` | K | |
| 305 | `Compartir archivo parcial` | R | The policy enum `SHARE_PARTIAL_FILE` turned into a label. `Compartir audio incompleto` |
| 307, 309 | `Eliminar`; `Ocultar de Hall-e` | K / K† | |
| 311–313 | `← Calendario`; `Nueva reunión`; `Hazle espacio.` | R / K as h1 / D | Page is preview-only: native returns early at `M/model.mjs:327`, `:349` |
| 315–316, 320, 323, 325 | `Nombre · opcional`; `Nueva reunión`; `Fecha`; `Hora`; `Crear reunión` | K | |
| 327, 329, 344 | `Proyectos`; `Proyectos de tu cuenta`; `Proyectos de este teléfono` | K | |
| 333 | `Los cambios se guardan en este teléfono hasta que el servidor confirme la sincronización.` | R | `Los cambios quedan en este teléfono hasta que se sincronicen.` |
| 335 | `Todavía no hay proyectos en esta cuenta.` | K | |
| 339 | `Revisar cambio` / `Eliminación pendiente` / `Pendiente de sincronizar` / `Archivado` / `Editar` | K ×4 / D | `Editar` is a permanent label on every row; a chevron is enough |
| 340 | `+ Nuevo proyecto de la cuenta` | R | `Nuevo proyecto` |
| 341–342 | `Gestionar o copiar proyectos…`; `Actualizar proyectos` | K | |
| 348 | `{n} reuniones` | R | Renders `1 reuniones` (seen in 10); singular needed |
| 349 | `+ Nuevo proyecto local` | R | `Nuevo proyecto` |
| 350, 352, 353, 355 | `Abrir Cuentas`; `No se pudieron leer los proyectos de la cuenta.`; `Reintentar`; `Cargando proyectos…` | K | |
| 358, 360 | `A tu manera`; `Tu teléfono y tu Mac, en sintonía.` | D | |
| 359 | `Ajustes` | K | |
| 362 | `Dónde se transcriben tus grabaciones…` | K | |
| 363 | aria `Conexión con tu Mac` | K | |
| 367 | `No disponible` / `Vinculado` / `Por vincular` | D | |
| 369 | `Tu Mac, vinculado.` / `Todo empieza con un QR.` | R | `Mac vinculado` / `Vincula tu Mac` |
| 370 | `Tus reuniones compartidas viajan cifradas entre tus dispositivos.` / `Abre Hall-e en tu Mac y escanea su código con este teléfono.` | K / K† | |
| 372–373 | `Ver dispositivos` / `Escanear QR del Mac`; `↗` | K / D | |
| 375–376 | `Vinculación no disponible`; `Vincular dispositivos no está disponible en esta versión de staging porque usa el servicio de vinculación de producción.` | K / R | Staging-versus-production is the developer's reason. `No disponible en esta versión de prueba.` Code-only |
| 378, 412 | `Agenda y avisos`; `Tus grabaciones` | K | |
| 383, 389–390 | `Calendarios del teléfono`; `Antes de cada reunión`; `Avisar {n} minutos antes` / `Sin aviso previo` | K | |
| 396–397 | `Activar notificaciones`; `Recibe avisos y controla la grabación` | K | non-default state |
| 402–403 | `Probar notificación`; `Comprueba que los avisos llegan a este teléfono` | K / D | Hint restates the label |
| 408–409 | `Precisión de los avisos`; `Revisar el permiso de Android` | R | `Avisos a la hora exacta`, no hint |
| 419 | `Leer transcripciones del teléfono y del Mac` | D | restates the label |
| 426 | `Reuniones, grabaciones y transcripciones de tu cuenta` | — | depends on line 257 |
| 431–432 | `Papelera`; `Recupera reuniones que hayas eliminado` | K / D | |
| 435, 437, 439, 440 | `Privacidad de tus grabaciones` and its three paragraphs | K | Collapsed disclosure; fine. `:437` says "automáticamente" twice |
| 444–445, 449 | `Reunión en la papelera`; `Deshacer`; aria `Cerrar aviso` | K | |
| 451–467 | aria `Navegación principal`; `Inicio`, `Calendario`, `Proyectos`, `Cuentas`, `Ajustes` | K | |
| 470–475 | aria `Eliminar reunión`; `¿Mover a la papelera?`; `Se oculta en este teléfono. Conservamos sus archivos para que puedas restaurarla. El evento del calendario original no se elimina.`; `Mover a la papelera`; `Conservar reunión` | K | |
| 478–482 | aria `Eliminar del teléfono`; `¿Eliminar del teléfono?`; `Eliminar`; `Cancelar` | K | |
| 485–491 | aria and h2 `Nuevo proyecto`; `Nombre del proyecto`; `Crear proyecto`; `Cancelar` | K | |

### `M/model.mjs`, `M/context-review.mjs`, `M/index.html`, `M/intro.mjs`

| Line | String | V | Note |
|---|---|---|---|
| model 12 | `Transcripción guardada · audio eliminado automáticamente` | K | |
| 13 | `Transcripción lista · Hall-e` | R | `Transcripción lista` |
| 14 | `Transcribiendo en Hall-e…` | K† | in-flight |
| 15 | `Grabación de Hall-e` | D | see 3.3 |
| 16 | `Pendiente de sincronizar` / `Confirmada en Hall-e` / `Conflicto por resolver` / `Reunión de Hall-e` | K / D / K / D | |
| 17 | `Evento de Google Calendar` | K | origin label |
| 19 | `Por comenzar` (also the no-status fallback) | D | see 3.2 |
| 19 | `Preparando micrófono`; `Grabando en este teléfono`; `En pausa · otra app usa el micrófono`; `Audio guardado en el teléfono`; `Grabación interrumpida · audio conservado`; `No se pudo grabar` | K | |
| 19 | `Estado desconocido` | K | Deliberate (comment at `:18`); better wording **unknown** |
| 35 | `Los eventos de las cuentas de Android aparecen cuando se sincronizan con el calendario de este teléfono.` | D | explains the mechanism |
| 37 | `Calendarios del teléfono` / `Permite el acceso para ver también los eventos guardados por Android.` / `Permitir acceso` | K | |
| 38 | `Android ya no preguntará por el calendario.` / `Abre los ajustes de Hall-e y activa Permisos › Calendario; al volver, tu agenda se actualiza sola.` / `Abrir Ajustes` | R / R† / K | Title describes the OS, not the task. `El acceso al calendario está bloqueado.` / `Actívalo en Permisos › Calendario.` |
| 39 | `Hall-e no encontró calendarios del teléfono.` / `En Cuentas puedes conectar Google Calendar para ver sus eventos en Hall-e.` / `Abrir Cuentas` | R† / R† / K | `No hay calendarios en este teléfono.` / `Conecta Google Calendar en Cuentas.` |
| 40 | `No hay calendarios elegidos.` / `Elige cuáles quieres ver y tu agenda vuelve a llenarse.` + line 35 / `Elegir calendarios` | K / D / K | Body repeats the button |
| 41 | `No pudimos leer tu agenda.` / `El calendario de este teléfono no respondió. Dejamos a la vista lo último que sí leímos.` / `Reintentar` | K / R / K | `Ves lo último que se pudo leer.` |
| 50 | `No se han podido actualizar las reuniones de Hall-e. Se muestran las guardadas en el teléfono.`; `Actualizando las reuniones de Hall-e…` | K† | |
| 51 | `Se muestran los últimos eventos de Google guardados en el teléfono.`; `Algunos calendarios de Google no respondieron. Comprueba tu conexión y revisa los permisos en Cuentas.`; `No se han podido consultar los calendarios de Google.`; `Consultando los calendarios de Google…` | K | |
| 60–63 | `Conecta tu agenda de este teléfono`; `Permiso bloqueado · ábrelo en Ajustes de Android`; `Este teléfono aún no tiene calendarios`; `Ningún calendario elegido`; `No se pudo leer el calendario de este teléfono`; `Mostrando {n} de {m} calendarios`; `Elegir qué calendarios aparecen` | K | real state |
| 119 | `Continúa` | K | |
| 124 | aria `{fecha}, {n} reunión/reuniones` | K | |
| 159, 326 | `Escribe un nombre para el proyecto.` | K | |
| 327 | `Elige fecha y hora.`; default `Nueva reunión` | K | |
| 367, 369, 383, 390, 391, 398 | demo strings: `Grabación HH:MM`; `Transcribiendo en este teléfono…`; `¿Eliminar esta grabación?`; `Se eliminarán de este teléfono «…» y su archivo de audio. No se puede deshacer.`; `Proyecto «…» creado.`; `¿Eliminar esta reunión?`; `Se eliminará «…» de este teléfono. No se puede deshacer.`; `Disponible en la app Android.`; sample names | K | browser preview only |
| context-review 14 | `Tema detectado` | — | Not rendered: `contextRecommendationFor` / `confirmContextSegment` (`M/model.mjs:163`, `:172`) have no caller in `app.imba` in either checkout |
| index.html 2 | `<title>Hall-e · Órbita</title>` | R | `Órbita` is the internal style codename (`android/app/src/main/java/app/halle/companion/OrbitaStyle.kt:36`). Whether the WebView ever shows the title: **unknown** |
| index.html 2 | `Activa JavaScript para abrir Hall-e.` | K | Whether it can ever show in the WebView: **unknown** |
| intro 11, 16 | alt and aria-label `Hall-e` | — | moot once the robot goes |

**Text supplied by native code — content unknown, not audited** (outside `src`):
- `data.error` (`M/app.imba:131`)
- `ui.message` from `snapshot.message`, `result.error`, `result.message` (`M/model.mjs:110`, `:358`)
- `accountAudioState` (`M/model.mjs:13`, `:222`; `M/app.imba:266`)
- `chosen.error` (`:214`, `:269`)
- `deleteTitle` / `deleteMessage` (`:479–480`)
- `accountProjects.notice` (`:331`)
- `location` (`:276`)

The design branch README says about 99 `Hall-e` literals remain in 16 Kotlin files (`…/docs/design/imba-context-mobile/README.md:117`); I did not verify that.

## 4. Design branch against the same list

**Fixed (verified at the cited lines)**
- **Slogans:** `Deja fluir las ideas.`, `Tu tiempo`, `A tu manera`, `Tu teléfono y tu Mac, en sintonía.`, `Hazle espacio.` and `Todo empieza con un QR.` are absent from `D/app.imba`. Titles are plain at `:460`, `:547`, `:609`, `:615`.
- **Eyebrow:** `D/app.css:77` is sans, sentence case, no tracking. The stylesheet has no `monospace` at all; the timer uses `tabular-nums` (`:120`).
- **Furniture:** rivets, `MIC` / `REC` / `PAUSA`, bracket tabs, deploy animation and the robot are gone (seen in `device/home.png`, `after/06`).
- **Icons:** `D/icons.mjs:5–34` is a single 1.75-stroke SVG set; trash replaces `×` (`D/app.imba:274–275`).
- **Chip wall:** replaced by a closed field plus searchable sheet (`D/app.imba:52–163`, `D/project-picker.mjs`; seen in `device/sheet.png`, `device/search.png`). This is the reusable structural work. Proto's sheet uses option pills (`proto:261–265`) and no search, so the 52-project case is not covered by the prototype.
- **Copy:** `Español` / `Inglés` (`:429–430`); `Nota` with hint `Solo en este teléfono` (`:536`); `Detener` (`:400–404`); placeholder `Ej. Reunión con cliente` (`:418`); `Nueva reunión` (`:257`).
- **Detail page:** one primary action, the rest in a list (`:507–542`; `after/09`).
- **Dead CSS:** all of main's dead and overridden rules are gone (full rewrite, 234 lines).

**Not fixed**
- **Linked badge:** `D/app.imba:613` with `D/app.css:172–174` keeps the permanent dot badge `Sin vincular` / `Vinculado` / `No disponible` beside an h2 that says the same (`after/11`). Only the glow went.
- **Leaks:** `D/app.imba:620` `Esta versión de prueba (staging) no puede vincular dispositivos porque usa el servicio de producción.`; `D/app.imba:568` `…hasta que el servidor confirme la sincronización.`
- **Row copy:** `D/app.imba:581` default `Editar` on every project row; `D/app.imba:599` `{n} reuniones` plural bug.
- **Status:** `D/model.mjs:19` still shows `Por comenzar`; `:16` `Confirmada en tu cuenta` (only the brand word changed).
- **Consent:** `D/app.imba:390` keeps the full two-sentence text on screen (proto splits it behind `Más`).
- **Standing notes:** `D/app.imba:424` and `:431` are still permanent.

**Worsened or newly introduced**

| # | Where | Exact | Smell | Fix |
|---|---|---|---|---|
| W1 | `D/app.imba:216–225` (comment `:215`: "Planned in UX-R1 and not built yet") | two disabled rows `Guardar .md en el teléfono` / `Compartir enlace`, each `Próximamente`; in `after/22` two of three rows are dead | 2, 7 (roadmap shown as disabled buttons) | Delete both |
| W2 | `D/project-picker.mjs:25` | `Mismo nombre · ref. ${id.slice(-4).toUpperCase()}` | 2 (database id fragment as a label) | Delete. A real disambiguator needs a `workspace` field, which native does not send (README `:111`) |
| W3 | `D/app.imba:161`, `:226` | `Se crea en tu cuenta. Crearlo no comparte ni publica nada.`; `Compartir no publica la reunión ni cambia quién puede verla.` | 2, 7 (reassurance nobody asked for) | `Se crea en tu cuenta.`; delete the second |
| W4 | `D/app.imba:138`, `:163`, `:202`, `:208` | `Se puede asignar después`; `Para crear uno nuevo, escribe su nombre en el buscador.`; `Para pegarla en otra app`; `El archivo de audio de este teléfono` | 7 (hint repeats the control; the placeholder at `:129` already says `Buscar o escribir un nombre`) | Delete all four |
| W5 | `D/app.imba:352–354`, `:394–397`, `:660–663`; `D/app.css:118–119`, `:188` | while recording, the capture screen shows six indicators: top pill `Grabando · 00:01`, red disc with pulsing ring (`animation:live 2s … infinite`), clock, `Grabando en este teléfono`, red `Detener`, nav tab renamed `Grabando` with red dot (`after/06`) | 3 (one state six times) | On the capture screen keep clock, one line and Detener. Show the pill only on other pages. Do not rename the tab. Proto pulses only a 9px dot (`proto:67`) |
| W6 | `D/app.imba:347–348`, `:42–45` | brand bar `IMBA Context` with ring mark on every screen | 1 (furniture), and it is the rejected logo | Delete the bar; proto's top line is kicker plus date (`proto:204–207`) |
| W7 | `D/app.css:55`, `:68`, `:69`, `:88`, `:92`, `:98`, `:100`, `:105`, `:124`, `:141`, `:182`, `:192`, `:196`, `:199` | every surface carries `inset 0 0 0 1px` or `border:1px`. Panel → bordered input → segmented box → pressed button (`device/home.png`) | 5; contradicts Grafito "depth by tone, not borders" | Drop the outlines; three tones only |
| W8 | `D/app.imba:433` inside `:415` | `.callout` card inside `.panel` card | 5 | Plain row |
| W9 | `D/app.css:105`; `D/brand-mark.mjs` | 240px disc `radial-gradient(circle at 50% 42%,var(--bg-elev-2),var(--bg-elev) 70%)` with inset ring and `0 1.5rem 3rem -1.5rem #000`, holding the ring logo | 4; the rejected look | Replace with the wordmark button and paper pill |
| W10 | `D/app.css:29`, `:176` | `letter-spacing:.04em;text-transform:uppercase` on sheet and settings headers (`TODOS LOS PROYECTOS`, `AGENDA Y AVISOS`; `device/sheet.png`, `after/11`) | 1, mild (sans, real labels) | Proto does the same in mono (`proto:175`); align with whatever the owner decides for G2 below |
| W11 | `D/app.imba:205`, `:211` | `play` icon on `Compartir audio` and `Compartir archivo parcial` | 6 (icon contradicts the action) | Use the share icon |
| W12 | `D/app.css:9`, `:6`, `:17` | `--accent:#34d399`, `--bg:#111113`, `system-ui` | palette (the rejected look) | Grafito tokens (`proto:13–27`) |

## 5. Conflicts inside the approved prototype

These are in the approved prototype and are also on the guide's list. They need a decision before "apply Grafito" and "remove smells" are both run.

| # | Where | What | Guide |
|---|---|---|---|
| G1 | `proto:301–309`, `:72–82` | blurred radial glow behind the wordmark driven by `Math.random()`; the comment calls it "nivel simulado" | Smell 3 (fake telemetry) plus Smell 4 (glow blob). Either drive it from the real mic level or drop it |
| G2 | `proto:54` + `:205`; `:175`; `:151` | mono, uppercase, tracked kicker `Context`; mono uppercase sheet labels; mono nav labels | Smell 1 as written. If the owner wants them, main's `IDIOMA` label (1.11) is the same pattern and should be judged the same way |
| G3 | `proto:212` | `Listo para grabar` in the idle state | Smell 3 names `SYSTEM READY` on a normal state. Borderline: plain text holding a fixed-height slot, not a badge |
| G4 | `proto:35` | page background `radial-gradient(120% 60% at 50% 0%,#383a40,#313338 62%)` | "Never use a gradient where a flat colour works". Very subtle |

Paper `#f6f4f0` is used only as a button fill and wordmark stroke, not as a background, so Smell 8 does not apply.
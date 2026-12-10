# android-native — Grafito en el chrome nativo y el ícono de lanzador

Alcance: paleta nativa (`OrbitaStyle.kt`, `res/values/styles.xml`), ícono de lanzador
(`brand-mark.mjs`, `build-icons.mjs` y los recursos que genera) y los dos tests que los fijan.
No se tocó `MainActivity.kt`, `AccountCalendarActivity.kt`, `app.imba`, `app.css` ni macOS.

Una corrida anterior quedó a medio camino; esta la retomó. La parte de ícono ya estaba terminada y
verificada; la paleta estaba aplicada pero con un defecto grave que se corrigió aquí (ver §2).

## 1. Paleta nativa

`OrbitaColors` quedó apuntando a los tokens de `GRAFITO.md`, conservando **todas** las claves para que
las pantallas compilen sin cambios:

| Clave | Antes | Ahora | Rol en Grafito |
|---|---|---|---|
| `BG` | `#111113` | `#33353a` | fondo |
| `PANEL` | `#1a1a1e` | `#43464d` | superficie 1: tarjeta, hoja, diálogo |
| `LINE` | `#27272a` | `#43464d` | ya no es filete de 1dp: es el tono elevado |
| `TEXT` | `#ececef` | `#eef0f3` | texto |
| `MUTED` | `#a9a9b2` | `#c3c7ce` | texto secundario |
| `MINT`/`MINT_PRESSED`/`ON_MINT` | verde menta | `#f6f4f0` / `#e8e4dc` / `#1d1a17` | papel + tinta: acción primaria |
| `ACCENT` (nueva) | — | `#60a5fa` | acento IMBA: foco, cursor, selección |
| `CONTROL` (nueva) | — | `#50545c` | superficie 2: control relleno en reposo |
| `CONTROL_PRESSED` (nueva) | — | `#3b3e44` | presionado |
| `PRESSED`/`MESSAGE` | `#232327` | `#50545c` | superficie 2 |
| `DANGER_BG` | `#4a1820` | `#33353a` | peligro hundido |
| `DANGER_PRESSED` | `#5e2029` | `#3b3e44` | |
| `DANGER_TEXT` | `#ffc2c9` | `#ff9b92` | el `--err` oscuro de imba.cl |
| `ERROR_BG` | `#3a161c` | `#3b3e44` | lavado del peligro discreto |
| `RED` | `#fb5a6b` | `#ff4d4d` | único rojo: el punto de grabar |
| `RECORDING` | `#ff9aa6` | `#ff9b92` | el mismo rojo a peso de texto |

`res/values/styles.xml` → `OrbitaTheme`: `windowBackground`, `statusBarColor` y `navigationBarColor`
a `#33353A`; `colorAccent` a `#60A5FA`.

Otros cambios de forma en `OrbitaStyle.kt`, todos de presentación:
- Botones en píldora (radio = mitad de la altura) en vez de 14dp; se eliminó el borde de 1dp.
- `card()` y los diálogos: radio 28, sin filete; `input()` radio 14; banda de aviso radio 16.
- `eyebrow()` dejó de ser monoespaciada en mayúsculas con `letter-spacing` (LLM_UI_SMELLS §1): ahora es
  12.5sp regular en caja normal. **No cambia el texto**, solo cómo se dibuja.
- `chestLens()` era el lente verde con resplandor radial del robot; ahora es un `ImageView` con
  `R.drawable.ic_imba_mark`. Conserva el nombre de la función y sigue fuera del árbol de accesibilidad.

### Cadenas de interfaz

**Ninguna.** No se agregó, quitó ni reescribió ningún texto visible en esta parte. Solo cambiaron
colores, radios, tipo y un dibujo decorativo. Ningún test de otro agente fija cadenas de estas rutas.

## 2. Defecto corregido: controles invisibles

La corrida anterior quitó todos los bordes de 1dp pero dejó el relleno de los controles en `PANEL`,
que es exactamente el tono de `card()` y del diálogo. Como en Grafito la profundidad es tono y no
borde, un control con el tono de su padre **desaparece**. Verificado en el código, no supuesto:

- `AccountCalendarActivity.kt` mete botones `SECONDARY`/`DANGER_QUIET` dentro de `ui.card()` en las
  líneas 477, 544, 548, 788, 794, 860, 872, 880, 883, 899, 932, 944, 946, 970 (y `DANGER` en 955); en
  1290 y 1292 el padre es un `into` que viene de arriba. También van directamente sobre la página
  (`into = page`, fondo `BG`) en 335, 398, 421, 469, 519, 559-569, 732…
  `GoogleEventAccessActivity.kt` hace lo mismo (175, 177 en tarjeta; 182, 185, 196, 200 en página).
- Los 12 `input()` (353, 733, 1449, 1690, 1735, 1752, 1755, 1758, 1759, 2103, 2138, 2179) **siempre**
  terminan en un `dialog()` vía `ui.fields(ui.field(...))`; se confirmaron uno por uno, incluidos los
  cuatro del editor de reunión (`setView` en 1783) y el de correo (`setView` en 2134). Ninguno queda
  sobre la página. El botón `SECONDARY` de proyecto (1773) también vive dentro de ese diálogo.
- `OrbitaButton.DANGER` (no discreto) aparece **una sola vez**, en tarjeta (línea 955).
- `styleDialog()` pinta los botones del diálogo como texto sin relleno sobre `PANEL`: papel 8.60:1,
  `DANGER_TEXT` 4.66:1, `TEXT` 8.28:1; y la etiqueta de `field()` es `MUTED` sobre `PANEL`, 5.57:1.
  Todos ya estaban cubiertos por pares del test, así que no hubo que tocarlos.

Correcciones, dentro de `OrbitaStyle.kt` (no se tocó ningún llamador):

- `input()` se hunde a `BG` `#33353a`, igual que el prototipo en una hoja
  (`.sheet input{background:var(--bg)}`). Texto 10.75:1, pista 7.24:1.
- `SECONDARY` descansa en `CONTROL` `#50545c` — el único token que se lee sobre los dos padres
  (página `#33353a` y tarjeta `#43464d`) — y presiona a `CONTROL_PRESSED` `#3b3e44`, más oscuro que
  ambos padres. Etiqueta 6.66:1 en reposo, 9.39:1 presionada.
- `DANGER` no puede seguir a `SECONDARY`: `DANGER_TEXT` solo llega a 3.75:1 sobre `#50545c`. Como solo
  vive en tarjeta, se hunde a `BG` (6.05:1) y presiona a `#3b3e44` (5.29:1).
- `ERROR_BG` (lavado al presionar el peligro discreto) pasó de `#43464d`, que era el tono de la
  tarjeta y por tanto no daba respuesta táctil, a `#3b3e44`.
- Anillo de foco: el trazo de un `GradientDrawable` se dibuja **dentro** de la forma, así que compite
  con el relleno del propio control, no con la página. El acento llega a 2.31:1 sobre papel y 2.99:1
  sobre `CONTROL`, así que esos dos rellenos usan su propia tinta (`ON_MINT` 15.77:1, `TEXT` 6.66:1) y
  los demás (transparentes o hundidos) usan `ACCENT` sobre `BG`, 4.83:1.

Se agregó `noFilledControlSharesAParentTone()` para que esto no pueda volver: afirma que ningún
relleno coincide con `BG` ni con `PANEL`.

### Límite conocido del sistema de tonos

La separación entre un control y lo que tiene debajo es de tono, y los tonos de Grafito están muy
juntos: control sobre página 1.62:1, control sobre tarjeta 1.24:1, campo hundido en su diálogo
1.30:1. **Está bajo el 3:1 que pide WCAG 1.4.11 para identificar un componente de interfaz.** No lo
introduce este cambio: es inherente a la escala `bg → sur-1 → sur-2` que el dueño aprobó en el
prototipo, y es el mismo salto con que una tarjeta se despega de la página. Lo que sí se arregló es
el 1.00:1 anterior, que no era un contraste bajo sino ninguno. La etiqueta del botón (6.66:1) y el
anillo de foco (≥3:1) siguen siendo lo que de verdad identifica el control. Si alguna vez se quiere
cumplir 1.4.11 por tono, hay que abrir la escala, y eso es una decisión de diseño del dueño.

## 3. Ícono de lanzador

Geometría tomada de `prototype/assets/favicon.svg` y centralizada en `src/brand-mark.mjs`: en una
grilla de 64, tres trazos paralelos de punta redonda suben desde y=54, doblan una esquina redondeada
(centro común en x=36, así quedan paralelos) y salen a la derecha hasta x=52. Azul `#60a5fa` (ancho 4)
por fuera, papel `#eef0f3` (3) al medio, gris `#787e88` (3) adentro, sobre grafito `#33353a`.
Reemplaza la geometría de anillo/apertura rechazada (`markArcs`, `APERTURE`).

`tools/build-icons.mjs` genera, y `npm run icons:check` verifica que estén al día:
`drawable/ic_launcher_foreground.xml`, `drawable/ic_launcher_monochrome.xml`,
`drawable/ic_imba_mark.xml` (la marca de interfaz que usa `chestLens()`), `values/ic_launcher_background.xml`
y los `mipmap-anydpi-v26/ic_launcher*.xml` con capa `<monochrome>`.

- Zona segura: la marca se escala y centra dentro del círculo de 66dp de los íconos adaptativos.
- Capa monocroma: en un solo color el tono ya no separa los trazos, así que se adelgazan a 2.5 para
  dejar 1.5 unidades de aire entre centros separados por 4. El test lo fija (`MONO_WIDTH`).
- Contraste sobre grafito: papel ≥7:1, azul ≥4.5:1, gris ≥3:1 (objeto gráfico).
- **No quedan rásteres del ícono viejo.** El único directorio es `res/mipmap-anydpi-v26/`, con
  `ic_launcher.xml` e `ic_launcher_round.xml`; no hay `mipmap-*dpi` con PNG o webp. Con `minSdk = 31`
  todos los dispositivos soportados toman el ícono adaptativo, así que no hay respaldo heredado con
  la marca anterior.

`app.imba` ya no importa `MARK`; el agente móvil quitó sus usos. Los únicos importadores de
`brand-mark.mjs` son `tools/build-icons.mjs` y `test/brand-assets.test.mjs`, y todos los nombres que
importan existen (`BRAND`, `GRID`, `LAUNCHER`, `TRACES`, `markBox`, `markRadius`, `markPaths`,
`markSvg`, `tracePath`). No se tocó `appLabel`, el id de paquete, el namespace ni ningún `.webp` de
tienda; un test lo fija.

### Umbral aflojado a propósito

En `brand-assets.test.mjs`, el par `rec` sobre `bg` bajó de 4.5 a 3. `--rec` (`#ff4d4d`) es el punto de
grabar y el punto del logotipo, nunca texto: en `app.css` solo aparece como `background` de
`.live-dot`, `.reddot`, `.stopdot` y `--wm-dot` (verificado). Le corresponde el 3:1 de WCAG 1.4.11. El
mismo rojo a peso de texto es `--err`, y se le agregaron dos pares nuevos a 4.5:1. **Si el agente móvil
llegara a usar `--rec` como color de texto, este umbral queda corto.**

## 4. Comprobaciones

Todas desde `/Users/Gabriel/Hall-e/.claude/worktrees/design-grafito`, con Node 22.22.1 (`node -v`
coincide con `.nvmrc`) y Temurin 24.

```
cd android && JAVA_HOME=/Library/Java/JavaVirtualMachines/temurin-24.jdk/Contents/Home \
  ANDROID_HOME=/usr/local/share/android-commandlinetools \
  ./gradlew :app:testDebugUnitTest --tests "*OrbitaStyleTest*" --offline
→ BUILD SUCCESSFUL; 9 tests, 0 failures (2026-12-10T01:07:54Z)

cd android/mobile-ui && npm run icons:check   → icons: generated files are current
cd android/mobile-ui && node --test test/brand-assets.test.mjs → 7 tests, 7 pass, 0 fail
```

`ANDROID_HOME` es indispensable: el comando tal como venía en la tarea falla con *SDK location not
found*. No se creó `local.properties`. No se corrió `npm run build` (escribe en `assets/orbita`, fuera
de mis rutas) ni se despachó CI.

Además, los 30 pares que fija el test (24 de texto a 4.5:1 y 6 de no-texto a 3:1) se recalcularon con
un script aparte, fuera del árbol, y coinciden: ninguno queda bajo su umbral. Los dos límites que el
test afirma por abajo también se confirmaron: acento sobre `CONTROL` 2.99 (<3, por eso el anillo del
botón secundario es `TEXT`) y acento sobre `PANEL` 3.72 (<4.5, por eso nunca es texto).

Evidencia visual: `docs/design/grafito/evidence/android-native/launcher-icon.png` (+ el `.html` que lo
produce), dibujado desde los XML generados, no desde el SVG de origen. Muestra el primer plano a
192/108/72/48px, la zona segura, la capa monocroma clara y oscura, y `ic_imba_mark` a 96/36/24px.
Revisado: los tres trazos se leen y no se funden a 48px ni en monocromo. Es posterior a los recursos
que dibuja (21:47:11 vs 21:46:39), así que está al día.

## 5. Lo que queda fuera o sin verificar

- **Sin verificar en dispositivo.** No se corrió la app en un emulador ni en un teléfono (no se
  intentó; solo se compiló y se corrieron los tests unitarios). Las pantallas nativas
  (`AccountCalendarActivity`, el diálogo, el campo, la marca en la barra superior) y el ícono temático
  de Android 13+ **no** se vieron corriendo. Todo lo anterior es cálculo y render estático. En
  particular, que el botón secundario y el campo ahora se distingan de su padre está comprobado por
  número, no por ojo sobre pantalla.
- **`AppTheme` sigue claro y teal (`#147D72`).** Es el tema de la aplicación en el manifiesto, así que
  es la *ventana de arranque* de `AccountCalendarActivity` (que recién en `onCreate`, línea 122, llama
  `setTheme(Theme_Material_NoActionBar)` y luego `applyOrbitaWindow()`). Se deja como estaba: moverlo
  a Grafito obliga a rediseñar `GoogleEventActivity`, la única pantalla que lo dibuja de verdad, y eso
  está fuera de este cambio. **Es previo a Grafito, no lo introduce este cambio**, pero significa un
  destello claro al abrir la pantalla de cuenta. Un barrido de todos los literales de color confirma
  que `#147D72` y `#F5F7F5` solo viven en ese bloque `AppTheme` de `styles.xml`: los demás hex de
  `res/` son `#33353A`/`#33353a`, `#60a5fa`/`#60A5FA`, `#eef0f3`, `#787e88` y el `#FFFFFFFF` de la
  capa monocroma. En `OrbitaStyle.kt` no queda ningún color suelto fuera de `OrbitaColors`, salvo
  `Color.TRANSPARENT` y `0x5560A5FA`, que es el mismo acento al 33 % para la selección de texto.
- **`AccountCalendarActivity.kt:1052`** pinta el marco de una foto con
  `ui.rounded(OrbitaColors.PANEL, 10, OrbitaColors.LINE)`: relleno y trazo son hoy el mismo `#43464d`,
  así que dentro de una tarjeta ese marcador de carga es invisible hasta que llega la foto. Es
  transitorio y el archivo está fuera de mis rutas: **queda para quien sea dueño de ese archivo.**
- Tipografía: las pantallas nativas siguen en `sans` del sistema. IBM Plex Sans / Martian Mono solo
  entran por `app.css` (agente móvil); meterlas al lado nativo exige empaquetar fuentes en `res/font`,
  que no se pidió.
- No se tocó macOS (`Sources/`, `Tests/`, `Package.swift`, `THIRD_PARTY_NOTICES.md` de la raíz) por
  decisión del dueño, ni Windows, ni `app.imba`/`app.css`, ni nada de git.

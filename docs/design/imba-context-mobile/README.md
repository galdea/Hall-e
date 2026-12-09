# IMBA Context · rediseño Android (solo UX)

Rama `design/imba-context-mobile`, desde `origin/main` `7c684c2`. Alcance: identidad visual, presentación e
interacción de la app Android. No cambia captura, contratos de datos, IDs de paquete, deep links, firma ni
despliegue. Antigravity es dueño de la implementación del núcleo; este trabajo no toca `MainActivity.kt`,
`AccountCalendarActivity.kt` ni los demás archivos de núcleo.

## Qué cambió

| Área | Antes | Después |
| -- | -- | -- |
| Nombre visible | `Hall-e` | `IMBA Context` (`appLabel`; staging: `IMBA Context Staging`). Paquete, `namespace` y `accountHost` sin cambios. |
| Ícono | Robot raster (webp) | Marca vectorial «Apertura» + capa monocromo (íconos temáticos Android 13+). |
| Inicio | Robot animado, chips de proyecto en muro | La marca es el botón «Grabar» (1 toque); nombre y proyecto en un panel tranquilo. |
| Proyecto | Un chip por proyecto (52 proyectos = 3.270 px de página) | Un campo + hoja con búsqueda, recientes, «Sin proyecto» y «Crear proyecto «…»» (1.288 px). |
| Grabando | Mismo botón cambia a «Terminar grabación» | Cronómetro grande, estado «Grabando en este teléfono», botón rojo explícito **Detener**, píldora en la barra superior y punto en la navegación. La marca deja de ser botón. |
| Después de grabar | «Compartir .md» y «Copiar transcripción» fijos | Tarjeta de la grabación + **Compartir** (UX-R1): una hoja con todo lo que envía o guarda. |
| Detalle | 6–8 botones de igual peso | Una acción principal según el estado (Grabar / Leer transcripción / Escuchar audio), «Compartir» y una lista tranquila con lo demás. |
| Tokens | Paleta Órbita (menta) en px | Tokens IMBA Console (grafito + acento fósforo; rojo solo para grabar/peligro) en rem. |
| Pantallas nativas | Paleta Órbita | Misma paleta IMBA vía `OrbitaColors` (solo valores; nombres y pantallas intactos). |

Pantallas auditadas y rediseñadas en el WebView: inicio/captura, grabando/en pausa/preparando, después de
grabar, hoy y calendario (mes/semana), detalle, nueva reunión, proyectos (cuenta, teléfono, error, cargando),
ajustes, sesión cerrada, comprobando cuenta, avisos (toast/deshacer), diálogos (papelera, eliminar, nuevo
proyecto), estados de agenda, transcripción apagada y grabación breve pendiente. No hay modo offline
explícito en el contrato: se muestran los avisos que ya existen (agenda desactualizada, sin sesión).

## Marca

![Exploración](mark-sheet.png)

**Apertura (elegida).** Tres fragmentos de arco con remate redondo se cierran alrededor del punto de
grabación: «fragmentos que se juntan alrededor de un punto de registro». Comparte con IMBA Console el trazo
grueso con extremos redondos, la falta de adorno y el lienzo grafito, sin su monograma I+C. Se lee a 16 px,
en monocromo y dentro de máscaras cuadrada y circular (radio exterior 27 dp dentro del círculo seguro de
33 dp). Riesgo conocido: tres arcos pueden recordar un indicador de carga, así que la marca **nunca gira**;
el estado de grabación se marca con color (punto rojo) y un pulso suave que el modo de movimiento reducido
detiene.

Descartadas: **Capas** (a 16 px parece el ícono de menú ≡) y **Encuadre** (se lee como cámara o escáner y se
parece a íconos de captura del sistema).

Una sola fuente de geometría (`android/mobile-ui/src/brand-mark.mjs`) genera el glifo de la app, los vectores
del lanzador y esta hoja (`npm run icons`). `test/brand-assets.test.mjs` falla si se separan.

## Comparación de flujos principales

![Captura](compare-capture.png)
![Biblioteca](compare-library.png)

Todas las capturas están en `before/` y `after/` (390×844 @2x, datos sintéticos; `report.json` registra
alturas, foco y notas). Se regeneran con `node tools/ui-evidence.mjs <url> <carpeta> tools/scenarios-*.mjs`.

## Conteo de toques (permisos ya otorgados)

| Flujo | Antes | Después |
| -- | -- | -- |
| Grabar con el proyecto que ya está elegido | 1 | 1 |
| Detener | 1 | 1 |
| Elegir un proyecto visible (5 proyectos) | **1** (chip) | **2** (campo, opción) |
| Elegir el proyecto 50 de 52 | desplazar ~2.300 px buscando entre chips + 1 | 1 + escribir 3–5 letras + 1 (o Enter); sin desplazar |
| Crear un proyecto y asignarlo | 2 + escribir («+ Nuevo», escribir, «Crear») | 2 + escribir (campo, escribir, «Crear proyecto «…»») |
| Compartir .md tras grabar | **1** | **2** (Compartir, archivo .md) |
| Copiar transcripción tras grabar | **1** | **2** |

Lo que empeora, dicho claro: con pocos proyectos elegir uno visible cuesta un toque más, y compartir o
copiar tras grabar también. A cambio, la pantalla queda con una sola acción principal, el muro de chips
desaparece y la ganancia real aparece con 50+ proyectos (búsqueda sin tildes, sin desplazamiento).

## Verificación

| Comprobación | Resultado |
| -- | -- |
| `npm test` en `android/mobile-ui` (43 existentes + 7 del selector + 7 de marca + 10 de DOM) | 61/61 + 7/7 OK |
| DOM en Chrome sin interfaz (`test/ui-dom.test.mjs`): 2 toques, foco al abrir, Enter, Escape, gancho de atrás, duplicados, 0/5/52 proyectos, `canCreate:false`, 44 px y nombre accesible en cada botón, texto al 130 %, payloads iguales a los de los chips | OK |
| Gradle `OrbitaStyleTest` + `OrbitaBridgePolicyTest` (contraste AA de la nueva paleta nativa) | 12/12 OK |
| `./gradlew :app:assembleDebug` | OK; `aapt2`: etiqueta `IMBA Context`, paquete `app.halle.companion.preview` |
| `npm run icons:check` y `npm run verify-assets` | OK tras el commit |

**No verificado:** TalkBack real (la prueba revisa el árbol de accesibilidad y el foco que el WebView expone,
no TalkBack), dispositivo físico (el APK no se instaló en ningún teléfono), máscaras de lanzador de cada
fabricante (verificadas por geometría, no en pantalla), suite Gradle completa y E2E (fuera de alcance de
este hilo por política).

## Bloqueos y traspasos

1. **Atrás de Android no cierra hojas todavía.** La web expone `window.imbaContextBack()` (devuelve `true`
   si cerró una hoja o diálogo). Falta en `MainActivity` (archivo de Antigravity) un `OnBackPressedCallback`
   que llame `web.evaluateJavascript("window.imbaContextBack?.()")` y solo cierre la actividad si devuelve
   `false`. Mientras tanto: Escape, toque fuera y el botón «Cerrar» funcionan.
2. **Homónimos por workspace.** `recordProjects.rows` trae solo `{id, name}`. El selector muestra `workspace`
   si llega; hoy distingue homónimos con «Mismo nombre · ref. XXXX». Requiere agregar `workspace` al
   snapshot (contrato de Antigravity).
3. **Permiso para crear.** No existe un `canCreate`/`allowNone` en el contrato; el selector los respeta si
   llegan y, si no, mantiene el comportamiento actual (crear y «Sin proyecto» disponibles).
4. **UX-R1 incompleto.** «Guardar .md en el teléfono» y «Compartir enlace» aparecen deshabilitados como
   «Próximamente»: no hay acción nativa. El resto de la hoja usa acciones existentes.
5. **Nombre «Hall-e» en textos nativos.** Quedan ~99 literales en 16 archivos Kotlin (mayoría de
   Antigravity) y en `res/values*/{linked_google_accounts,google_event_strings,schedule_booking}.xml`. Varios
   nombran la cuenta o el cliente OAuth de Google; renombrarlos es una decisión de producto (¿la cuenta y el
   consentimiento de Google pasan a llamarse IMBA Context?), no visual.
6. **Ruta de IMBA Console.** `~/Documents/IMBA-Console-main-e49935c2` no existe; se usó
   `~/proyectos/imba-console-main-e49935c` (commit `5c21d975`) solo en lectura.
7. **Toolchain.** Solo hay JDK 24 instalado; Gradle 9.1 compiló y probó sin problemas, pero el proyecto
   no fija versión. `local.properties` (ignorado por git) apunta al SDK de Homebrew.

## Archivos

- Interfaz: `android/mobile-ui/src/{app.imba,app.css,index.html,model.mjs}`; nuevos
  `brand-mark.mjs`, `icons.mjs`, `project-picker.mjs`. Retirados: `intro.mjs`, `robot.mjs`,
  `landing-assembly.mjs`, `landing-intro.svg` y los cuatro `.webp`.
- Paquete: `android/app/src/main/assets/orbita/*` (regenerado; sin `.webp`).
- Android: `app/build.gradle.kts` (solo `appLabel`), `res/drawable/ic_launcher_{foreground,monochrome}.xml`,
  `res/mipmap-anydpi-v26/ic_launcher{,_round}.xml`, `res/values/ic_launcher_background.xml`,
  `res/values/styles.xml`, `OrbitaStyle.kt` (solo valores de `OrbitaColors`). Retirado:
  `res/drawable-nodpi/hall_e_launcher_full.webp`.
- Herramientas y pruebas: `android/mobile-ui/tools/{cdp,ui-evidence,build-icons,evidence-fixtures,scenarios-before,scenarios-after}.mjs`,
  `android/mobile-ui/test/{project-picker,brand-assets,ui-dom}.test.mjs`.

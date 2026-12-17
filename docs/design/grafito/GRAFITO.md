# Grafito — sistema de diseño

Aprobado por el dueño el 2026-12-09 sobre el prototipo `prototype/index.html` (ábrelo en un navegador a 390×844).
Reemplaza el aspecto «Imba-Context» verde/teal de la rama `design/imba-context-mobile` y el «verde/menta» del
contrato de Windows. Se aplica a móvil (Android) y a la app de Windows. El 12 de diciembre de 2026 el dueño extendió Grafito a las pantallas de creación e invitación de proyectos en Mac. El resto de macOS conserva su aspecto nativo.

## Qué pidió el dueño

1. La marca es IMBA (imba.cl). El logo es el logotipo IMBA de líneas; al grabar, las líneas se dibujan y se
   desdibujan en bucle mientras dure la grabación, como en el cierre de imba.cl. Geometría y tiempos:
   `prototype/assets/imba-wordmark.js` (extraídos del sitio; no se redibuja a mano).
2. Paleta gris media: una sola familia, mezcla del tema oscuro y el claro de IMBA. Nada de blanco de fondo.
3. Formas suaves y modernas: radios generosos, profundidad por tono y no por bordes, sin cajas con filete.
4. Minimalista y consolidado: lo principal en una pantalla; lo secundario en fichas compactas que abren una hoja.
5. Paneles limpios según `LLM_UI_SMELLS.md`: cada pixel con motivo.

## Tokens

| Rol | Valor |
|---|---|
| Fondo | `#33353a` (tono alto del degradado superior, muy sutil: `#3b3e44`) |
| Superficie 1 | `#43464d` |
| Superficie 2 (activo, asa, hover) | `#50545c` |
| Texto | `#eef0f3` |
| Texto secundario | `#c3c7ce` |
| Etiquetas pequeñas | `#b3b8c0` |
| Acento IMBA (foco, activo, puntos del logo; no como texto de párrafo) | `#60a5fa` |
| Grabación (solo el punto de grabar/detener y su estado) | `#ff4d4d`, un solo rojo |
| Papel (botón primario, trazos del logo) | `#f6f4f0` con tinta `#1d1a17` |
| Líneas guía del logo | `#7f858f` |
| Error / peligro (texto sobre grafito) | `#ff9b92` (el `--err` oscuro de imba.cl) |
| Aviso | texto `#eef0f3` sobre superficie 2; sin amarillo |

Radios: píldora (mitad de la altura) para acciones; 28 tarjeta/hoja; 16 ficha; 14 campo.
Sombra única para lo que flota: `0 12px 28px rgba(12,13,15,.34)`. Sin bordes de 1px para separar; usa tono y espacio.
Tipografía: IBM Plex Sans para todo; Martian Mono solo para el cronómetro y cifras que cambian. Sin etiquetas
en mayúsculas mono sobre los títulos. Escala: 10 · 12.5 · 14 · 16 · 17 · 36; las páginas con título
(Calendario, Proyectos, Ajustes) agregan 20 y 26 para sus encabezados, que el prototipo de una sola pantalla no tenía.
Movimiento: solo el que comunica estado (logo al grabar, hoja que entra, cambio de estado). Respeta
`prefers-reduced-motion` / «Reducir movimiento».

## Decisiones de implementación

- **Sin telemetría falsa.** El prototipo simula un nivel de audio con `Math.random`; eso no se envía. El bucle
  de dibujar/desdibujar es la única señal de grabación, más el punto rojo y el cronómetro reales.
- **Nombre.** Decisión del dueño (10 dic 2026): la app móvil se llama «Imba-Context» (etiqueta de la app,
  título y textos). Las apps de escritorio siguen llamándose Imba-Context, así que el móvil las nombra así al
  vincular. No se tocan ids de paquete, `Info.plist`, textos legales ni fichas de tienda.
- **Robot.** Se retira de las superficies que se rediseñan; los archivos de ícono de tienda y los `.webp`
  que otros scripts leen no se borran en este cambio.
- **Fuentes.** IBM Plex Sans y Martian Mono son SIL OFL 1.1: el texto de la licencia va junto a cada paquete
  que las incluya (Android `THIRD_PARTY_NOTICES.txt`).
- **Android.** WebView objetivo Chrome 100: sin `color-mix()`, sin la propiedad `translate`, sin `inert`.
  `MainActivity.kt` no se toca: las fuentes van en base64 dentro de `app.css` con `font-src data:` en la CSP.
- **macOS.** Para proyectos e invitaciones, usar los componentes de `Sources/HallE/Workspace/Grafito.swift`. El logotipo estático conserva los trazos y puntos de `android/mobile-ui/src/imba-wordmark.mjs`. La fuente variable IBM Plex Sans del prototipo se distribuye en TrueType con nombre propio y licencia OFL en `Resources/Grafito`. Las superficies de Grafito mantienen el mismo contraste con el sistema en modo claro u oscuro.
- **Windows.** No se puede compilar ni ver desde macOS: solo cambios de bajo riesgo (valores de color y radios,
  bordes fuera), manteniendo verde la prueba de contraste. Plantillas, fuentes y animación quedan pendientes.

## Workspace y popover en macOS: variante fina («Atlas»)

Decisión del dueño (16 dic 2026): en el Workspace de macOS los componentes de Grafito se veían anchos y
pobres. Se pidió algo más sofisticado y corporativo manteniendo la paleta. Esta variante vive en
`Sources/HallE/Workspace/Atlas/AtlasStyle.swift` y **solo** aplica al Workspace (mapa, catálogo, ficha de
proyecto, alta de proyecto) y al cuerpo del popover del calendario. `Grafito.swift` no cambia de valores: lo
siguen usando invitaciones, inicio de sesión y editores. Donde esta sección contradice a «Tokens», manda esta
sección para esas superficies; el móvil y Windows siguen con «Tokens».

| Rol | Claro | Oscuro |
|---|---|---|
| Fondo | `#f6f4f0` | `#2f3136` |
| Barra superior / ficha | `#f1eee9` | `#34363c` |
| Tarjeta | `#ffffff` | `#3a3d44` |
| Campo | `#eae7e1` | `#43464e` |
| Hover / selección | `#efebe5` / `#e6e2da` | `#383b42` / `#40434b` |
| Texto / secundario / tenue | `#1d1a17` / `#55524c` / `#67635c` | `#eef0f3` / `#c9cdd4` / `#9da2ab` |
| Acento / acento como texto | `#1d4ed8` | `#60a5fa` / `#a5cdfd` |
| Primario (relleno / etiqueta) | `#1d1a17` / `#f6f4f0` | `#f6f4f0` / `#1d1a17` |

- Tipo base 13; etiquetas de sección 10.5 en mayúsculas con interletrado; cifras tabulares.
- Radios: ventana 14, caja 10, control 7. Controles de 28 de alto. Aquí **sí** hay líneas de 1 px
  (texto al 9 % y al 16 %) en vez de bloques de tono: es lo que quita el aspecto «ancho».
- Una sola curva para todo el movimiento: `cubic-bezier(.22, 1, .36, 1)`. Respeta «Reducir movimiento».
- El logotipo IMBA va en la barra del Workspace en lugar de la palabra «Workspace» y se dibuja al abrir la
  ventana con la misma animación del móvil. La geometría se genera desde `prototype/assets/imba-wordmark.js`
  (`ImbaWordmarkGeometry.swift`); no se redibuja a mano.
- En el popover, «Workspace» es una cuarta pestaña en azul IMBA junto a Día/Semana/Mes y abre la ventana
  grande; un clic fuera de esa ventana la oculta. Los controles de grabación del popover conservan su aspecto
  nativo.

## Qué queda fuera

Diálogos del sistema (alertas, paneles de abrir/guardar, menús nativos, `MessageBox`), capturas de tienda,
íconos de tienda y cualquier publicación o despliegue.

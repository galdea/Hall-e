# Imba-Context para iPhone · versión de desarrollo

La pantalla principal permite grabar con el micrófono y elegir un proyecto opcional. Los archivos se guardan en Application Support, separados por proyecto y excluidos del respaldo. Exporta el audio antes de eliminar la app. Detener una grabación normalmente finaliza el M4A. Un cierre abrupto podría dejarlo incompleto.

Al abrir una reunión puedes escucharla, compartir el archivo o revisar participantes de Calendario. Buscar requiere acceso a los eventos. Se consultan eventos de los últimos 60 días que coinciden por horario o por nombre de proyecto. La lista guardada es privada y local. No otorga acceso. No incluye Gmail ni invitaciones.

La transcripción opcional requiere una cuenta propia de Speechmatics. Antes de subir audio revisa la región, el tratamiento de datos y el consentimiento. La clave queda en el llavero de ese dispositivo. El modelo usa detección multilingüe. Mantén abierta la app durante el procesamiento. Si se corta la conexión después de recibir el identificador, vuelve a elegir la misma región y reintenta para recuperar el trabajo sin subir el audio de nuevo. Si el envío quedó sin confirmar, la app bloquea un nuevo envío para evitar cobros duplicados. Revisa el trabajo en la cuenta de Speechmatics.

## Cuenta Imba

En «Cuenta Imba», continúa con Google e introduce el código de ocho dígitos que muestra el navegador. Puedes consultar y crear proyectos y reuniones, y leer las transcripciones disponibles en tu cuenta. En «Invitaciones» revisa quién te invita, el proyecto y el alcance antes de unirte. En «Compartidos conmigo» abre las reuniones y transcripciones que su dueño haya compartido; si el acceso requiere aprobación, el proyecto aparecerá pendiente hasta que sea aprobado. Desde una grabación local con transcripción, elige el proyecto y confirma antes de guardar el texto en tu cuenta. El audio no se sube con esta acción. Cerrar sesión elimina la sesión guardada y los datos de cuenta mostrados en memoria; las grabaciones locales permanecen en el teléfono.

## Compilación local desde la raíz

Requiere Xcode con el SDK de iOS 26.2 y un iPhone con iOS 17 o posterior. El script compila los archivos Swift directamente.

```sh
HALLE_ACCOUNT_ORIGIN="https://tu-servicio.example" ./ios/build.sh simulator
HALLE_ACCOUNT_ORIGIN="https://tu-servicio.example" ./ios/build.sh device
HALLE_ACCOUNT_ORIGIN="https://tu-servicio.example" PROFILE="/ruta/al/perfil.mobileprovision" SIGN_ID="Apple Development" ./ios/build.sh device
```

Solo la última variante produce un IPA firmado para los equipos incluidos en el perfil. Los artefactos de cada compilación sustituyen a los anteriores en dist/ios. Nunca registres perfiles, certificados ni claves en Git.

## Verificación local sin audio real

```sh
swiftc -parse-as-library ios/AccountAPI.swift ios/Tests/AccountCheck.swift -o /tmp/imba-account && /tmp/imba-account
swiftc ios/Library.swift ios/Tests/main.swift -o /tmp/imba-library && /tmp/imba-library
swiftc -parse-as-library ios/Transcription.swift ios/Tests/SpeechCheck.swift -o /tmp/imba-speech && /tmp/imba-speech
swiftc -parse-as-library ios/LocalCalendarProtection.swift ios/Tests/LocalCalendarProtectionCheck.swift -o /tmp/imba-local-cal && /tmp/imba-local-cal
swiftc -parse-as-library ios/SilenceReminder.swift ios/MeetingLink.swift ios/Tests/SilenceReminderCheck.swift -o /tmp/imba-silence && /tmp/imba-silence
```

Antes de distribuir, verificar en iPhone el permiso denegado, la grabación con bloqueo de pantalla, interrupciones, reproducción tras reiniciar, revisión de calendario y exportación. Validar el flujo bilingüe con audio autorizado. Una firma de desarrollo no habilita TestFlight ni App Store.

## QA en un iPhone físico

Para cambios de iOS, de grabación, reproducción o de un flujo compartido que afecte al iPhone, Codex, Claude y Gemini deben probar el comportamiento afectado en el iPhone autorizado del propietario. Coordinen un solo turno de prueba para no reemplazarse el build ni interrumpir una grabación. No usen otro dispositivo sin autorización.

1. Identifiquen el iPhone conectado con Xcode → Window → Devices and Simulators o `xcrun devicectl list devices`. Usen su identificador solo en el comando local, sin guardarlo en el repositorio. Confirmen la revisión, versión y número del build de desarrollo. Prefieran Wi-Fi cuando el iPhone emparejado aparezca disponible con transporte de red; si no, usen USB con el mismo dispositivo. Instalen solo una copia firmada con el perfil autorizado para ese teléfono. Si hay una versión anterior, no la desinstalen ni borren sus datos para facilitar la prueba.
2. Consulten el build instalado con `xcrun devicectl device info apps --device "$DEVICE" --bundle-id cl.gabriel.hall-e.ios`, ábranlo con `xcrun devicectl device process launch --device "$DEVICE" cl.gabriel.hall-e.ios` y comprueben que no se cierre durante el arranque. Ese resultado valida instalación y arranque, no la interfaz ni el micrófono.
3. Según el cambio, comprueben en el teléfono: guardar una nota o grabación de prueba, detener y reproducir, abrirla tras relanzar y verificar la interrupción, bloqueo o recuperación si corresponde. Usen audio de prueba local y autorizado, nunca grabaciones reales sin permiso ni servicios pagos como parte de un smoke. Si falta acceso a una interacción física o a un permiso, reporten qué acción sigue sin probarse.
4. Reporten la revisión y build probados, resultados separados para instalación/arranque y para cada interacción, y cualquier bloqueo. Si el iPhone no está disponible, hagan las comprobaciones locales que correspondan y dejen la prueba física como **no ejecutada**. No confundan esta instalación con TestFlight, App Review ni publicación.

El SDK y las herramientas de Xcode siguen siendo necesarios para el flujo de desarrollo. Un simulador no reemplaza esta verificación.

## Ficha compartida de Apple

La ficha 6824740569 usa cl.gabriel.hall-e en macOS e iOS. El comando ./ios/archive.sh --project-only genera un proyecto de Xcode aislado en dist con ese identificador y el servicio de producción, sin tocar la configuración local cl.gabriel.hall-e.ios. Requiere Xcode, Python 3 y ffmpeg. Edita las fuentes originales en ios y regenera el proyecto para incorporar cambios.

Con la plataforma iOS instalada en Xcode, ./ios/archive.sh intenta generar un archivo sin firmar para validación. Para TestFlight abre el proyecto generado, confirma el equipo de la ficha, configura la firma, archiva para iPhone y valida en Organizer antes de distribuir. No subas el IPA de desarrollo.

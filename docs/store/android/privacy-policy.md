# Imba-Context for Android privacy notice

Source draft for the public page at `website/public/android-privacy.html`. Keep the two versions aligned before deploying changes.

## Local agenda and invitation-based pairing in earlier builds

The earlier 0.1.0 build uses the local agenda. The 0.2.0 build distributed through internal testing (version code 3) also supports microphone recording and invitation-based pairing. Neither of those builds creates a Imba-Context account. The account features below apply only to a build with Private Agenda connected to a configured account service. This notice does not announce a Google Play release.

With your permission, Imba-Context reads the calendars you select through Android’s calendar provider. It uses event data on your phone to show your agenda, open supported meeting links, organize meetings into local projects, and schedule reminders. To filter invitations declined by the calendar account, it reads attendee email addresses and response statuses on-device; it does not store attendee lists. Imba-Context does not request calendar write access. Events are read from Android when Imba-Context builds or refreshes the agenda; Imba-Context does not create a separate server-side calendar copy.

Imba-Context stores selected calendar IDs, project names, meeting-to-project assignments, Markdown notes, reminder settings, and reminder occurrence IDs in the app’s private local storage. An occurrence ID is derived from the calendar ID, event ID, and occurrence start time; Imba-Context uses it to schedule, cancel, and avoid duplicate reminders. Android manages access to calendar events.

If you choose to record, Imba-Context records audio from this phone's microphone only after a visible action and microphone permission. A foreground notification remains visible with Stop. Android or another audio app may silence or affect the microphone, and phone recording may not capture remote participants or other apps. Recordings are saved in app-private storage on this phone; Imba-Context does not upload them to its coordinator or transcribe speech. From a recording card, you may explicitly choose **Share audio** (or share an interrupted partial file) and select a destination in Android's Sharesheet. Imba-Context grants that destination access to the selected file; the receiving app or service may copy or process it under its own practices. Imba-Context does not share audio automatically. Imba-Context does not request access to contacts or location.

If you choose to create or join a shared workspace, Imba-Context sends encrypted meeting details (title and optional project name, supported meeting URL, and scheduled start/end times) to the allowlisted Imba-Context coordinator. These details are encrypted on your device before transmission and can be shared with paired devices. A title or time may come from a calendar event you selected, but calendar event IDs, attendee lists, and a calendar copy are not sent. The coordinator also stores opaque workspace, device, session, and segment identifiers; display-only device names; session ciphertext; segment timestamps and status; hashes of invitation and device credentials; and temporary recording-lease metadata. It does not receive audio, transcripts, or your encryption key. Workspace credentials and the encryption key are protected with Android Keystore and stored encrypted on the phone. Invitations are one-use and expire after 10 minutes. Device credentials expire within 90 days; an inactive workspace expires after seven days. Leaving revokes that device's future access but cannot remove meeting metadata cached on other devices.

Imba-Context's developer operates the coordinator, which runs on Cloudflare Workers. Cloudflare may process network and request metadata as an infrastructure provider; see [Cloudflare's privacy policy](https://www.cloudflare.com/privacypolicy/). Account-specific platform logs and retention depend on the deployed service configuration.

Supported meeting links open in another app or browser on your phone. The receiving service may handle information under its own privacy practices. If you choose to share a Markdown note, Android opens its system share sheet, and Imba-Context sends the note only after you choose a destination. Imba-Context does not share notes automatically. The same applies to an audio export: you choose the recording and destination, and the recipient's privacy practices apply after the file is shared.

Imba-Context schedules reminders locally through Android. Android controls calendar permission, notification permission, and exact-alarm access. If access is denied, revoked, or restricted, a reminder may not appear or may arrive later than requested. The morning overview is prepared when you open Imba-Context during its morning window; the app does not promise to launch itself in the background.

Local preferences, notes, projects, assignments, recordings, and calendar selections remain in the app’s private storage until you clear Imba-Context’s app data or uninstall the app. Recordings remain on the recording phone unless you explicitly export them; they are not automatically uploaded or shared across workspaces. Leaving a shared workspace revokes that device's access; it does not delete workspace data still available to other devices. Separately remove any note or audio copies kept by receiving apps or services.

## Imba-Context account edition

### Your Imba-Context account

The account edition requires a verified Imba-Context sign-in on first use. The sign-in screen shows the methods your service supports, such as Google or an email code. Imba-Context stores your verified email, an internal account ID and session records. Connect each Google calendar account separately to let Imba-Context read its schedule. Imba-Context shares the linked email addresses with your signed-in devices. Each device obtains its own calendar authorization from Google.

### Meetings and invitations

Selecting a calendar date opens that day’s schedule. When you book, Imba-Context checks availability and shares the meeting title, times, meeting link and selected calendar identifiers with your account. For a Google event, Imba-Context sends the details and guest addresses to Google under the organizer you choose. Google sends the invitations when you submit. Your other signed-in devices can open the shared meeting link.

### Recording storage and transcription

Imba-Context records when you start recording and grant microphone permission. In the private transcript-library edition, the recording stays on the phone. If you choose on-device transcription for one recording or for future recordings in your account, Google ML Kit processes the saved audio on your phone in English or Spanish. Keep Imba-Context open while it transcribes. If recognition stops, reopen Imba-Context to retry with the original recording.

Imba-Context saves the completed transcript on your phone. With your permission, it sends the text over HTTPS to your Imba-Context account on Cloudflare. If you recorded from a meeting, you can read the transcript in that same meeting on your other signed-in devices. For a standalone recording, Imba-Context also sends the title, times and any assigned project to create a meeting.

If your account service supports long transcripts, Imba-Context can sync up to 8 MiB of UTF-8 text per recording. Older services that accept direct text uploads support up to 512 KiB. If your service cannot accept the transcript or your account has too little space, you can export the full saved text from your phone.

ML Kit may download a language model from Google. The SDK sends Google usage and performance metrics for diagnostics. The recording and recognized text stay on the device during recognition. [Google ML Kit privacy information](https://developers.google.com/ml-kit/terms).

If your edition offers cloud audio storage and you choose it, Imba-Context uploads finished audio to private storage on Cloudflare for playback across your devices. Interrupted uploads can resume when connectivity returns. Sending audio to Deepgram or Speechmatics for transcription requires a separate choice. Audio saved for playback remains in your account until deletion. For services with seven-day retention of transcribed audio, the period begins when the Mac confirms receipt of the transcript. Phone originals and exported files have separate retention.

### Delete your Imba-Context account

Open your Imba-Context account and choose Delete account to remove your sign-in identities, sessions, meetings, calendar links, shared recordings and transcripts. If you stored audio in your account, the service queues those files for deletion. Recordings you exported or retained on a device are separate copies. You can also request deletion without installing the app by emailing Imba-Context support from your account email. Include only the account email and the deletion request.

[gabriel.aldea@gmail.com](mailto:gabriel.aldea@gmail.com?subject=Imba-Context%20account%20deletion)

## Edición con cuenta de Imba-Context

### Tu cuenta de Imba-Context

La edición con cuenta requiere que inicies sesión con una identidad verificada la primera vez que la usas. La pantalla de acceso muestra los métodos disponibles para tu cuenta, como Google o un código por correo. Imba-Context guarda tu correo verificado, un identificador interno y los registros de sesión. Conecta por separado cada cuenta de Google para consultar su agenda. Las direcciones vinculadas aparecen en tus dispositivos conectados. Cada dispositivo obtiene su propia autorización de Google Calendar.

### Reuniones e invitaciones

Al seleccionar una fecha verás las reuniones de ese día. Al crear una reunión, Imba-Context comprueba la disponibilidad y comparte con tu cuenta el título, el horario, el enlace y los identificadores del calendario elegido. Si creas un evento de Google, Imba-Context envía los detalles y los correos de los invitados a Google con la cuenta organizadora elegida. Google envía las invitaciones al confirmar. Puedes abrir el enlace desde tus otros dispositivos.

### Grabaciones y transcripción

Imba-Context graba cuando eliges grabar y autorizas el micrófono. En la edición con biblioteca privada de transcripciones, la grabación queda en el teléfono. Si eliges la transcripción en el dispositivo para una grabación o para las próximas grabaciones de tu cuenta, Google ML Kit procesa el archivo de audio en el teléfono, en inglés o español. Mantén Imba-Context abierto durante la transcripción. Si se interrumpe el reconocimiento, vuelve a abrir Imba-Context para reintentarlo con la grabación original.

Imba-Context guarda la transcripción completa en el teléfono. Con tu autorización, envía el texto por HTTPS a tu cuenta de Imba-Context en Cloudflare. Si grabaste desde una reunión, podrás leer la transcripción en esa misma reunión en tus otros dispositivos con la sesión iniciada. Para una grabación independiente, Imba-Context también envía el título, el horario y el proyecto asignado, si lo hay, para crear una reunión.

Si el servicio de tu cuenta admite transcripciones largas, Imba-Context puede sincronizar hasta 8 MiB de texto en UTF-8 por grabación. Los servicios anteriores que admiten la carga directa de texto aceptan hasta 512 KiB. Si el servicio no admite la transcripción o falta espacio en tu cuenta, puedes exportar el texto completo guardado en el teléfono.

ML Kit puede descargar un modelo de idioma de Google. El SDK envía a Google métricas de uso y rendimiento con fines de diagnóstico. Durante el reconocimiento, el audio y el texto reconocido permanecen en el teléfono. [Información de privacidad de Google ML Kit](https://developers.google.com/ml-kit/terms).

Si tu edición ofrece almacenamiento de audio en la nube y lo eliges, Imba-Context sube la grabación terminada al almacenamiento privado de tu cuenta en Cloudflare. Puedes escucharla en tus otros dispositivos. Si la carga se interrumpe, puede reanudarse cuando vuelve la conexión. Enviar audio a Deepgram o Speechmatics para transcribirlo requiere una autorización aparte. El audio guardado para reproducirlo permanece en tu cuenta hasta su eliminación. Si el servicio conserva el audio transcrito durante siete días, el plazo empieza cuando el Mac confirma la recepción de la transcripción. Los originales y las copias exportadas se conservan por separado.

### Eliminar tu cuenta de Imba-Context

Abre tu cuenta de Imba-Context y elige Eliminar cuenta para borrar tus métodos de acceso, sesiones, reuniones, calendarios vinculados, grabaciones compartidas y transcripciones. Si guardaste audio en tu cuenta, el servicio programa la eliminación de esos archivos. Los archivos que hayas exportado o conservado en un dispositivo son copias independientes. También puedes solicitar la eliminación sin instalar la app por correo al equipo de Imba-Context. Escribe desde el correo de tu cuenta e indica que deseas eliminarla.

[gabriel.aldea@gmail.com](mailto:gabriel.aldea@gmail.com?subject=Imba-Context%20account%20deletion)

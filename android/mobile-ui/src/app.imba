import * as model from './model.mjs'
import {ui,data} from './model.mjs'
import {mountIntro} from './intro.mjs'

tag halle-intro
	prop active
	prop engaged
	def mount
		self.stopIntro = mountIntro(self)
	def unmount
		if self.stopIntro
			self.stopIntro!
	<self data-active=active data-engaged=engaged>


tag halle-agenda-notice
	# One card per agenda state Hall-e cannot read, so an empty list is never passed off as a free day.
	<self>
		if model.agendaCard!
			<section.agenda-card role='status'>
				<strong> model.agendaCard!.title
				<p> model.agendaCard!.body
				<button.secondary @click=model.agendaAction!> model.agendaCard!.label
		if model.cloudAgendaNotice!
			<section.agenda-card role='status'>
				<p> model.cloudAgendaNotice!
				if model.cloudAgendaRetry!
					<button.secondary @click=model.send('refresh')> 'Actualizar agenda'

tag halle-meetings
	prop items
	prop showGoogleAction
	prop showScheduleAction
	# True while the agenda could not be read; the free-day text waits until it can.
	prop unread
	<self>
		if !items.length && !unread
			<p.empty> 'Tu día tiene espacio. Graba una idea cuando aparezca.'
		if showScheduleAction || showGoogleAction
			<div.day-actions>
				if showScheduleAction
					<button.secondary @click=model.beginSchedule!> 'Nueva reunión de Hall-e'
				if showGoogleAction
					<button.secondary data-google-event='true' @click=model.openGoogleEvent!> 'Nuevo evento de Google'
		for item in items
			<article.meeting key=item.id>
				<time> item.time
				<div.meeting-body>
					<button.meeting-title @click=model.openMeeting(item)> item.title
					<p.project-label> item.project || 'Sin proyecto'
					<p.meeting-status data-recording=(item.status == 'RECORDING' || item.status == 'PAUSED')> model.statusText(item)
					if model.shareMarkdownAvailable(item)
						<button.chip.row-share-md aria-label="Compartir archivo .md de {item.title}" @click=model.shareMarkdown(item)> 'Compartir .md'
				if !model.remoteCalendar(item)
					<button.trash-button aria-label="Eliminar {item.title}" disabled=(item.status == 'RECORDING' || item.status == 'PAUSED' || item.status == 'STARTING') @click=model.askUnifiedDelete(item)> '×'

# A clip an older build stopped and asked about. New recordings never wait for an answer; these do, and
# until one is given the clip stays on this phone alone.
tag halle-short-recording
	prop meeting
	<self>
		if meeting && meeting.shortDecisionPending
			<div.short-choice role='group' aria-label='Grabación breve sin decidir'>
				<span> '¿Guardar esta grabación breve?'
				<button.chip @click=model.keepShortRecording(meeting)> 'Guardar en mi cuenta'
				<button.chip.chip-discard @click=model.askRemove(meeting)> 'Descartar'

# The projects of the signed-in account, as chips: one tap assigns, "+ Nuevo" creates and assigns in the
# same tap. `meeting` is the recording they belong to, or null for the one about to be made.
tag halle-account-projects
	prop meeting
	<self>
		<div.project-chips role='group' aria-label='Proyecto de la grabación'>
			<button.chip aria-pressed=(model.projectOf(meeting) == '') @click=model.pickProject(meeting,'')> 'Sin proyecto'
			for row in model.recordProjectRows!
				<button.chip key=row.id aria-pressed=(model.projectOf(meeting) == row.id) @click=model.pickProject(meeting,row.id)> row.name
			if !ui.newRecordProject
				<button.chip.chip-new @click=model.beginNewProject!> '+ Nuevo'
		if ui.newRecordProject
			<div.new-project-row>
				<input type='text' maxlength='80' placeholder='Nombre del proyecto' aria-label='Nombre del proyecto nuevo' bind=ui.recordProjectName>
				<button.chip.chip-confirm @click=model.createProjectFor(meeting)> 'Crear'
				<button.chip @click=model.cancelNewProject!> 'Cancelar'

tag halle-project-picker
	prop pending
	<self>
		<label.field>
			<span> 'Proyecto'
			<select bind=ui.project disabled=pending @change=model.selectProject>
				<option value=''> 'Sin proyecto'
				for project in data.projects
					<option value=project> project
		<button.text-button disabled=pending @click=(ui.newProject = true)> '+ Nuevo proyecto'

tag halle-app
	def go page
		model.navigate(page)
		if page == 'calendar'
			model.requestRange!
	def dayLabel key
		model.parseDate(key).getDate!
	def prettyDate
		model.parseDate(ui.date).toLocaleDateString('es-CL',{weekday:'long',day:'numeric',month:'long'})
	def monthLabel
		model.parseDate(ui.date).toLocaleDateString('es-CL',{month:'long',year:'numeric'})
	def cancelDelete
		ui.pendingDelete = null
	def dismiss
		ui.message = ''
	def back
		model.navigate(ui.returnPage)
	def linkMac
		if data.paired
			model.send('pair')
		else
			model.send('scanQr')
	def showProject
		ui.newProject = true
	def cancelProject
		ui.newProject = false
	def calendar
		ui.date = data.today
		go('calendar')
		model.requestRange!

	<self data-recording=model.recording!>
		if data.preview
			<p.preview-label> 'Vista de prueba · datos de ejemplo'
		if model.accountState! == 'ready' && data.error
			<p.error role='alert'> data.error
		if model.accountState! == 'ready' && !data.preview && !data.hallEAccount.signedIn
			<div.notice role='status'>
				<p> 'Estás viendo los datos guardados en este teléfono. Vuelve a iniciar sesión para sincronizar tu cuenta.'
				<button.text-button @click=model.openAccounts!> 'Iniciar sesión'
		<main>
			if model.accountState! == 'loading'
				<p role='status'> 'Comprobando tu cuenta de Hall-e…'
				<button.secondary @click=model.send('refresh')> 'Volver a comprobar'
			elif model.accountState! == 'signedOut'
				<h1> 'Inicia sesión en Hall-e'
				<p> 'Usa Gmail u otro correo para ver tus reuniones en el teléfono y en el computador. Después podrás conectar otras cuentas de calendario.'
				<button.primary @click=model.openAccounts!> 'Iniciar sesión'
				<p.muted> 'Tus grabaciones de este teléfono siguen guardadas. Entra para sincronizarlas.'
				if model.capturing!
					<p role='status'> if model.paused! then 'Grabación en pausa mientras otra app usa el micrófono.' else 'Hay una grabación en curso en este teléfono.'
					if model.paused!
						<button.primary @click=model.resume!> 'Reanudar grabación'
					if data.active.capturingScreen
						<button.secondary @click=model.send('stopScreen',{id:data.active.id})> 'Detener captura de pantalla'
					<button.secondary @click=model.send('stop',{id:data.active.id})> 'Terminar grabación'
			elif ui.page == 'home' || ui.page == 'record'
				<section.orbit-hero data-idle-home=(ui.page == 'home' && !data.active && !ui.starting) data-capturing=(data.active || ui.starting)>
					<p.eyebrow> data.today && model.parseDate(data.today).toLocaleDateString('es-CL',{weekday:'long',day:'numeric',month:'long'})
					<h1> 'Deja fluir las ideas.'
					<halle-intro active=model.recording! engaged=(data.active != null || ui.starting)>
					<div.capture-readout>
						if data.active || ui.starting
							<span.capture-clock role='timer' aria-label='Duración de la grabación'> if data.active then model.duration(data.active.elapsedMs) else '00:00'
							<span.capture-state role='status'> if model.paused! then 'En pausa · otra app usa el micrófono' elif model.recording! then 'Grabando' else 'Activando micrófono…'
						elif ui.page == 'record' && model.chosen!
							<span.capture-state> 'Grabación guardada'
						else
							<span.capture-state> if data.accountAudioStorage then 'Graba con el consentimiento de los participantes. Al guardarse la transcripción, el audio se elimina automáticamente del teléfono.' else 'Graba con el consentimiento de los participantes. Al sincronizarse la transcripción, el audio se elimina automáticamente del teléfono.'
					if data.active && model.paused!
						<button.primary @click=model.resume!> 'Reanudar grabación'
						<button.hero-record.tech-record data-active=true @click=model.stop!>
							<span.record-glyph aria-hidden='true'>
							<span> 'Detener reunión'
							<span.record-channel aria-hidden='true'> 'PAUSA'
					elif data.active
						<button.hero-record.tech-record data-active=model.recording! disabled=!model.capturing! @click=model.stop!>
							<span.record-glyph aria-hidden='true'>
							<span> 'Terminar grabación'
							<span.record-channel aria-hidden='true'> 'REC'
					else
						<button.hero-record.tech-record aria-label='Grabar ahora' disabled=ui.starting @click=model.quickRecord!>
							<span.record-glyph aria-hidden='true'>
							<span> if ui.starting then 'Activando…' else 'Grabar'
							<span.record-channel aria-hidden='true'> 'MIC'
					# Name, project and language sit on screen before Grabar and stay there while recording:
					# nothing about a capture is ever asked for after it ends.
					<div.project-bay data-open=true>
						<div.record-project>
							<label.field>
								<span> 'Nombre'
								<input type='text' maxlength='160' placeholder='Nombre de la reunión' bind=ui.title @input=model.titleChanged! @blur=model.saveTitleNow!>
							if model.accountProjectsReady!
								<halle-account-projects meeting=model.captureTarget!>
							else
								<halle-project-picker pending=(ui.starting && !model.chosen!)>
							if data.cloudAutoTranscription
								<p.standing-note> 'Se sube y transcribe automáticamente en tu cuenta de Hall-e.'
							elif data.phoneTranscription
								<div.speech-row>
									<span.speech-label> 'Idioma'
									<div.segmented.speech-toggle aria-label='Idioma de la transcripción'>
										<button aria-pressed=(model.speechLanguage! == 'es') @click=model.setSpeechLanguage('es')> 'ES'
										<button aria-pressed=(model.speechLanguage! == 'en') @click=model.setSpeechLanguage('en')> 'EN'
								<p.standing-note> 'Se transcribe en este teléfono y el texto se guarda en tu cuenta.'
							if model.transcriptionUnknown!
								<div.enable-row role='status'>
									<span> 'Transcripción automática desactivada'
									<button.chip.chip-enable @click=model.enablePhoneTranscription!> 'Activar'
				if ui.page == 'record' || data.active
					if model.chosen!
						if data.active && data.active.canCaptureScreen
							if data.active.capturingScreen
								<p.capture-state role='status'> 'Grabando la pantalla'
								<button.secondary @click=model.send('stopScreen',{id:data.active.id})> 'Detener captura de pantalla'
							else
								<button.secondary @click=model.send('requestScreen',{id:data.active.id})> 'Grabar pantalla…'
						if model.chosen!.error
							<p.error role='alert'> model.chosen!.error
						if !data.active
							# The card is the whole control: it says where the recording is and opens its text.
							<button.capture-card @click=model.openCapture(model.chosen!) aria-label="Grabación {model.chosen!.title}. {model.captureHeadline(model.chosen!)}">
								<strong> model.captureHeadline(model.chosen!)
								<span.capture-card-name> model.chosen!.title
							<halle-short-recording meeting=model.chosen!>
							if model.shareMarkdownAvailable(model.chosen!)
								<button.primary @click=model.shareMarkdown(model.chosen!)> 'Compartir .md'
							if model.transcriptCopyAvailable(model.chosen!)
								<button.secondary @click=model.copyTranscript(model.chosen!)> 'Copiar transcripción'
				else
					<section.today-section>
						<div.section-heading>
							<h2> 'Reuniones de hoy'
							<button.text-button @click=calendar> 'Ver calendario →'
						<halle-agenda-notice>
						<halle-meetings items=model.meetingsFor(data.today) unread=!model.agendaReadable!>
						if model.accountCalendarAvailable! && data.hallEAccount.signedIn
							<button.secondary @click=model.send('accountTranscripts')> 'Transcripciones de mi cuenta'
			elif ui.page == 'calendar'
				<p.eyebrow> 'Tu tiempo'
				<h1> 'Calendario'
				<div.segmented aria-label='Vista del calendario'>
					<button aria-pressed=(ui.calendarView == 'month') @click=model.setView('month')> 'Mes'
					<button aria-pressed=(ui.calendarView == 'week') @click=model.setView('week')> 'Semana'
				<div.calendar-toolbar>
					<button aria-label='Período anterior' @click=model.movePeriod(-1)> '‹'
					<h2> monthLabel!
					<button aria-label='Período siguiente' @click=model.movePeriod(1)> '›'
				<div.calendar-grid data-view=ui.calendarView>
					for label in ['L','M','M','J','V','S','D']
						<span.day-label> label
					for key in (ui.calendarView == 'month' ? model.daysOfMonth(ui.date) : model.weekDates(ui.date))
						if key
							<button.calendar-day data-selected=(key == ui.date) data-events=(model.meetingsFor(key).length > 0) aria-label=model.dayAriaLabel(key) aria-pressed=(key == ui.date) @click=model.selectDate(key)> dayLabel(key)
						else
							<span>
				<div.section-heading>
					<h2> model.nice(ui.date)
				<halle-agenda-notice>
				<halle-meetings items=model.meetingsFor(ui.date) unread=!model.agendaReadable! showGoogleAction=model.googleEventAvailable! showScheduleAction=model.scheduleAvailable!>
				if model.accountCalendarAvailable!
					<button.secondary @click=model.openAccountCalendar!> 'Agenda privada'
			elif ui.page == 'detail'
				if model.chosen!
					<button.text-button @click=back> '← Volver'
					<p.eyebrow> model.nice(model.chosen!.date)
					<h1> model.chosen!.title
					<p.hero-caption> model.chosen!.accountProjectName || model.chosen!.project || 'Sin proyecto'
					<div.notice role='status'> model.statusText(model.chosen!)
					if model.chosen!.accountAudioState && model.chosen!.accountAudioState != model.statusText(model.chosen!)
						<p> model.chosen!.accountAudioState
					<halle-short-recording meeting=model.chosen!>
					if model.chosen!.error
						<p.error role='alert'> model.chosen!.error
					if model.chosen!.hasMeetingUrl
						<button.secondary @click=model.send('join',{id:ui.detailId})> 'Abrir llamada'
					if model.chosen!.accountMeeting
						<button.secondary @click=model.send('openAccountMeeting',{id:ui.detailId})> 'Ver reunión de Hall-e'
					elif model.chosen!.linkedGoogle
						if model.chosen!.location
							<p> model.chosen!.location
					else
						if model.chosen!.status == 'DRAFT'
							<button.primary @click=model.recordExisting!> 'Grabar esta reunión'
						<button.secondary @click=model.send('note',{id:ui.detailId})> 'Nota local'
						if model.chosen!.calendar
							<halle-project-picker>
							<button.secondary @click=model.send('openEvent',{id:ui.detailId})> 'Abrir en Calendario'
						else
							<label.field>
								<span> 'Nombre'
								<input type='text' maxlength='160' bind=ui.title @input=model.detailTitleChanged! @blur=model.saveDetailTitleNow!>
							if model.accountProjectsReady!
								<halle-account-projects meeting=model.chosen!>
							else
								<halle-project-picker>
						if ui.screenClipCount > 0
							<button.secondary @click=model.send('playScreen',{id:ui.detailId})> 'Ver video de pantalla'
						if model.shareMarkdownAvailable(model.chosen!)
							<button.primary @click=model.shareMarkdown(model.chosen!)> 'Compartir .md'
						if model.chosen!.hasTranscript || model.chosen!.hasAccountTranscript || model.chosen!.hasPhoneTranscriptJob
							<button.secondary @click=model.send('openTranscript',{id:ui.detailId})> 'Leer transcripción'
						if model.transcriptCopyAvailable(model.chosen!)
							<button.secondary @click=model.copyTranscript(model.chosen!)> 'Copiar transcripción'
						if model.can(model.chosen!,'PLAY')
							<button.secondary @click=model.send('play',{id:ui.detailId})> 'Escuchar audio'
						if model.can(model.chosen!,'SHARE_AUDIO')
							<button.secondary @click=model.send('shareAudio',{id:ui.detailId})> 'Compartir audio'
						if model.can(model.chosen!,'SHARE_PARTIAL_FILE')
							<button.secondary @click=model.send('shareAudio',{id:ui.detailId})> 'Compartir archivo parcial'
						if model.can(model.chosen!,'DELETE')
							<button.danger-quiet @click=model.askRemove(model.chosen!)> 'Eliminar'
						elif model.chosen!.calendar
							<button.danger-quiet @click=model.askDelete(model.chosen!)> 'Ocultar de Hall-e'
			elif ui.page == 'schedule'
				<button.text-button @click=go('calendar')> '← Calendario'
				<p.eyebrow> 'Nueva reunión'
				<h1> 'Hazle espacio.'
				<label.field>
					<span> 'Nombre · opcional'
					<input type='text' maxlength='160' placeholder='Nueva reunión' bind=ui.title>
				<halle-project-picker>
				<div.form-row>
					<label.field>
						<span> 'Fecha'
						<input type='date' bind=ui.scheduledDate required>
					<label.field>
						<span> 'Hora'
						<input type='time' bind=ui.scheduledTime required>
				<button.primary @click=model.schedule!> 'Crear reunión'
			elif ui.page == 'projects'
				<h1> 'Proyectos'
				if data.accountProjects && data.accountProjects.state == 'ready'
					<h2> 'Proyectos de tu cuenta'
					if data.accountProjects.notice
						<p.muted role='status'> data.accountProjects.notice
					elif !data.accountProjects.supported
						<p.muted> 'Los cambios se guardan en este teléfono hasta que el servidor confirme la sincronización.'
					if !data.accountProjects.rows.length
						<p.muted> 'Todavía no hay proyectos en esta cuenta.'
					for row in data.accountProjects.rows
						<button.project-row @click=model.manageAccountProject(data.accountProjects,'edit',row)>
							<span> row.name
							<span.muted> if row.problem then 'Revisar cambio' elif row.pendingDelete then 'Eliminación pendiente' elif row.pending then 'Pendiente de sincronizar' elif row.archived then 'Archivado' else 'Editar'
					<button.primary @click=model.manageAccountProject(data.accountProjects,'new')> '+ Nuevo proyecto de la cuenta'
					<button.secondary @click=model.manageAccountProject(data.accountProjects,'manage')> 'Gestionar o copiar proyectos…'
					<button.text-button @click=model.requestAccountProjects!> 'Actualizar proyectos'
				elif data.accountProjects && data.accountProjects.state == 'signedOut'
					<h2> 'Proyectos de este teléfono'
					for project in data.projects
						<div.project-row>
							<span> project
							<span.muted> "{data.meetings.filter(do(m) m.project == project).length} reuniones"
					<button.secondary @click=showProject> '+ Nuevo proyecto local'
					<button.text-button @click=model.openAccounts!> 'Abrir Cuentas'
				elif data.accountProjects && data.accountProjects.state == 'error'
					<p.muted role='alert'> 'No se pudieron leer los proyectos de la cuenta.'
					<button.secondary @click=model.requestAccountProjects!> 'Reintentar'
				else
					<p.muted role='status'> 'Cargando proyectos…'
			elif ui.page == 'settings'
				<header.settings-header>
					<p.eyebrow> 'A tu manera'
					<h1> 'Ajustes'
					<p> 'Tu teléfono y tu Mac, en sintonía.'
				if !data.preview
					<button.secondary @click=model.send('personalTranscription')> 'Dónde se transcriben tus grabaciones…'
				<section.link-deck aria-label='Conexión con tu Mac'>
					<div.link-deck-top>
						<span.device-orbit aria-hidden='true'>
							<span.device-screen>
						<span.link-status data-linked=data.paired> if !model.pairingAvailable! then 'No disponible' elif data.paired then 'Vinculado' else 'Por vincular'
					if model.pairingAvailable!
						<h2> if data.paired then 'Tu Mac, vinculado.' else 'Todo empieza con un QR.'
						<p> if data.paired then 'Tus reuniones compartidas viajan cifradas entre tus dispositivos.' else 'Abre Hall-e en tu Mac y escanea su código con este teléfono.'
						<button.link-action @click=linkMac>
							<span> if data.paired then 'Ver dispositivos' else 'Escanear QR del Mac'
							<span aria-hidden='true'> '↗'
					else
						<h2> 'Vinculación no disponible'
						<p.staging-note role='note'> 'Vincular dispositivos no está disponible en esta versión de staging porque usa el servicio de vinculación de producción.'
				<section.settings-group aria-labelledby='agenda-settings'>
					<h2#agenda-settings> 'Agenda y avisos'
					<div.settings-surface>
						<button.setting-item @click=model.send('calendarAccess')>
							<span.setting-symbol aria-hidden='true'> '▦'
							<span.setting-copy>
								<strong> 'Calendarios del teléfono'
								<span> model.calendarSettingHint!
							<span.setting-chevron aria-hidden='true'> '›'
						<button.setting-item @click=model.send('reminders')>
							<span.setting-symbol aria-hidden='true'> '◷'
							<span.setting-copy>
								<strong> 'Antes de cada reunión'
								<span> if data.reminderMinutes > 0 then "Avisar {data.reminderMinutes} minutos antes" else 'Sin aviso previo'
							<span.setting-chevron aria-hidden='true'> '›'
						if !data.notificationsAllowed
							<button.setting-item @click=model.send('notifications')>
								<span.setting-symbol aria-hidden='true'> '◉'
								<span.setting-copy>
									<strong> 'Activar notificaciones'
									<span> 'Recibe avisos y controla la grabación'
								<span.setting-chevron aria-hidden='true'> '›'
						<button.setting-item @click=model.send('testNotification')>
							<span.setting-symbol aria-hidden='true'> '◌'
							<span.setting-copy>
								<strong> 'Probar notificación'
								<span> 'Comprueba que los avisos llegan a este teléfono'
							<span.setting-chevron aria-hidden='true'> '›'
						<button.setting-item @click=model.send('exactAlarms')>
							<span.setting-symbol aria-hidden='true'> '⊙'
							<span.setting-copy>
								<strong> 'Precisión de los avisos'
								<span> 'Revisar el permiso de Android'
							<span.setting-chevron aria-hidden='true'> '›'
				<section.settings-group aria-labelledby='recording-settings'>
					<h2#recording-settings> 'Tus grabaciones'
					<div.settings-surface>
						if model.accountCalendarAvailable! && data.hallEAccount.signedIn
							<button.setting-item @click=model.send('accountTranscripts')>
								<span.setting-symbol aria-hidden='true'> '≡'
								<span.setting-copy>
									<strong> 'Transcripciones de mi cuenta'
									<span> 'Leer transcripciones del teléfono y del Mac'
								<span.setting-chevron aria-hidden='true'> '›'
						if model.accountCalendarAvailable!
							<button.setting-item @click=model.openAccountCalendar!>
								<span.setting-symbol aria-hidden='true'> '◈'
								<span.setting-copy>
									<strong> 'Agenda privada'
									<span> 'Reuniones, grabaciones y transcripciones de tu cuenta'
								<span.setting-chevron aria-hidden='true'> '›'
						<button.setting-item @click=model.send('trashList')>
							<span.setting-symbol aria-hidden='true'> '⌑'
							<span.setting-copy>
								<strong> 'Papelera'
								<span> 'Recupera reuniones que hayas eliminado'
							<span.setting-chevron aria-hidden='true'> '›'
				<details.privacy-details>
					<summary> 'Privacidad de tus grabaciones'
					if data.accountAudioStorage
						<p> 'El audio se sube y transcribe automáticamente en tu cuenta. Cuando la transcripción está guardada, el audio se elimina automáticamente de este teléfono y la transcripción permanece disponible.'
					else
						<p> 'El audio se transcribe en este teléfono y, cuando la transcripción queda sincronizada en tu cuenta, el audio se elimina automáticamente mientras la transcripción permanece disponible.'
					<p> 'La transcripción es opcional. Puedes activarla para nuevas grabaciones o solicitarla para una grabación específica.'

		if model.accountState! == 'ready' && ui.deleted.length
			<div.undo-bar role='status'>
				<span> 'Reunión en la papelera'
				<button @click=model.undo!> 'Deshacer'
		if model.accountState! == 'ready' && ui.message
			<div.message role='status'>
				<span> ui.message
				<button aria-label='Cerrar aviso' @click=dismiss> '×'
		if model.accountState! == 'ready'
			<nav.bottom-nav data-has-accounts=model.accountCalendarAvailable! aria-label='Navegación principal'>
				<button data-selected=(ui.page == 'home' || ui.page == 'record') @click=go('home')>
					<span.nav-icon aria-hidden='true'> '⌂'
					<span> 'Inicio'
				<button data-selected=(ui.page == 'calendar') @click=go('calendar')>
					<span.nav-icon aria-hidden='true'> '▦'
					<span> 'Calendario'
				<button data-selected=(ui.page == 'projects') @click=go('projects')>
					<span.nav-icon aria-hidden='true'> '◇'
					<span> 'Proyectos'
				if model.accountCalendarAvailable!
					<button @click=model.openAccounts! aria-label='Cuentas'>
						<span.nav-icon aria-hidden='true'> '◎'
						<span> 'Cuentas'
				<button data-selected=(ui.page == 'settings') @click=go('settings')>
					<span.nav-icon aria-hidden='true'> '☷'
					<span> 'Ajustes'
		if model.accountState! == 'ready' && ui.pendingDelete
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-label='Eliminar reunión'>
					<h2> '¿Mover a la papelera?'
					<p> ui.pendingDelete.title
					<p.muted> 'Se oculta en este teléfono. Conservamos sus archivos para que puedas restaurarla. El evento del calendario original no se elimina.'
					<button.danger @click=model.deleteMeeting!> 'Mover a la papelera'
					<button.secondary @click=cancelDelete> 'Conservar reunión'
		if model.accountState! == 'ready' && ui.pendingRemove
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-label='Eliminar del teléfono'>
					<h2> ui.pendingRemove.deleteTitle || '¿Eliminar del teléfono?'
					<p.muted> ui.pendingRemove.deleteMessage || ui.pendingRemove.title
					<button.danger @click=model.removeMeeting!> 'Eliminar'
					<button.secondary @click=(ui.pendingRemove = null)> 'Cancelar'
		if model.accountState! == 'ready' && ui.newProject
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-label='Nuevo proyecto'>
					<h2> 'Nuevo proyecto'
					<label.field>
						<span> 'Nombre del proyecto'
						<input type='text' maxlength='80' bind=ui.projectName>
					<button.primary @click=model.createProject!> 'Crear proyecto'
					<button.secondary @click=cancelProject> 'Cancelar'

const app = <halle-app>
imba.mount app, document.getElementById('app')
model.connect do
	app.commit!
model.start!

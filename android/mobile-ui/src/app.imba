import * as model from './model.mjs'
import {ui,data} from './model.mjs'
import {markSvg} from './brand-mark.mjs'
import {icons} from './icons.mjs'
import {toOptions,pickerSections,canOfferCreate,selectionLabel,rememberPick} from './project-picker.mjs'

# IMBA Context · Android. One calm screen at a time: one prominent action, everything else nearby and
# quiet. Every control still reaches the same native action (model.send) it did before the redesign.

const MARK = markSvg({size:64,className:'ic-mark-svg'})
const MARK_SMALL = markSvg({size:22,className:'ic-mark-svg'})

# The open sheet, if any, so Android back (native hook, see imbaContextBack) and Escape can close it.
let openSheet = null
let recentPicks = []
globalThis.imbaContextBack = do
	if openSheet
		openSheet.close!
		imba.commit!
		return true
	if ui.pendingDelete || ui.pendingRemove || ui.newProject
		ui.pendingDelete = null
		ui.pendingRemove = null
		ui.newProject = false
		imba.commit!
		return true
	false

# The keyboard takes half the screen on a phone: sheets size themselves to what is actually visible.
def syncViewport
	let vv = globalThis.visualViewport
	if vv and document.documentElement
		document.documentElement.style.setProperty('--vvh',"{Math.round(vv.height)}px")
if globalThis.visualViewport
	globalThis.visualViewport.addEventListener('resize',syncViewport)
	syncViewport!

tag ic-icon
	prop name
	<self.ic-icon aria-hidden='true' innerHTML=(icons[name] or '')>

tag ic-brand
	<self>
		<span.brand-mark innerHTML=MARK_SMALL>
		<span.brand-name> 'IMBA Context'

# ---------------------------------------------------------------------------------------------------------
# Project field: a closed field that says the current project, and a searchable bottom sheet. Two adapters:
#  - account: native account projects ({id,name}); pick → recordProject, create → newRecordProject.
#  - local: phone-only labels (strings); pick → selectProject, create → createProject.
# Payloads are exactly the ones the old chips and <select> sent.
tag ic-project-field
	prop kind = 'account'
	prop meeting = null
	prop disabled = false
	prop open = false
	prop query = ''

	def options
		kind == 'account' ? toOptions(model.recordProjectRows!) : toOptions(data.projects)
	def selected
		kind == 'account' ? model.projectOf(meeting) : (ui.project or '')
	def canCreate
		kind == 'account' ? (data.recordProjects == null or data.recordProjects.canCreate != false) : true
	def allowNone
		kind == 'account' ? (data.recordProjects == null or data.recordProjects.allowNone != false) : true
	def loading
		kind == 'account' and !model.accountProjectsReady!
	def label
		selectionLabel(options!,selected!)

	def show
		return if disabled
		open = true
		query = ''
		openSheet = self
		setTimeout(&,40) do
			let input = self.querySelector('.sheet-search input')
			input.focus! if input
	def close
		open = false
		openSheet = null if openSheet == self
		setTimeout(&,0) do
			let trigger = self.querySelector('.field-trigger')
			trigger.focus! if trigger
	def choose id
		if kind == 'account'
			model.pickProject(meeting,id)
		else
			model.selectProject({target:{value:id}})
		recentPicks = rememberPick(recentPicks,id)
		close!
	def create
		let name = query.trim!
		return unless name
		if kind == 'account'
			ui.recordProjectName = name
			model.createProjectFor(meeting)
		else
			ui.projectName = name
			model.createProject!
		close!
	def submit
		# Enter or the keyboard's "listo" on an empty search only hides the keyboard: it never picks for you.
		return unless query.trim!
		let items = pickerSections(options!,{query:query})
		let first = items.length ? items[items.length - 1].items[0] : null
		if first
			choose(first.id)
		elif canOfferCreate(options!,query,canCreate!)
			create!

	<self>
		<div.field>
			<span.field-label#project-field-label> 'Proyecto'
			<button.field-trigger type='button' disabled=disabled aria-haspopup='dialog' aria-label="Proyecto: {label!}. Cambiar proyecto" @click=show>
				<span.field-value data-empty=(!selected!)> label!
				<ic-icon name='chevronDown'>
		if open
			<div.sheet-backdrop @click.self=close>
				<section.sheet role='dialog' aria-modal='true' aria-labelledby='sheet-title' @keydown.esc=close>
					<div.sheet-handle aria-hidden='true'>
					<header.sheet-header>
						<h2#sheet-title> 'Elegir proyecto'
						<button.icon-button type='button' aria-label='Cerrar' @click=close>
							<ic-icon name='close'>
					<label.sheet-search>
						<ic-icon name='search'>
						<input type='search' enterkeyhint='search' autocomplete='off' placeholder='Buscar o escribir un nombre' aria-label='Buscar proyecto' bind=query @keydown.enter.prevent=submit>
					<div.sheet-body>
						if loading!
							<p.sheet-state role='status'> 'Cargando proyectos…'
						else
							if allowNone! and !query.trim!
								<button.option type='button' aria-current=(selected! == '' ? 'true' : null) @click=choose('')>
									<span.option-text>
										<span.option-name> 'Sin proyecto'
										<span.option-detail> 'Se puede asignar después'
									if selected! == ''
										<ic-icon.option-check name='check'>
							for section in pickerSections(options!,{query:query,selected:selected!,recent:recentPicks})
								if section.title
									<h3.sheet-section> section.title
								for option in section.items
									<button.option type='button' key="{section.id}-{option.id}" aria-current=(option.id == selected! ? 'true' : null) @click=choose(option.id)>
										<span.option-text>
											<span.option-name> option.name
											if option.detail
												<span.option-detail> option.detail
										if option.id == selected!
											<ic-icon.option-check name='check'>
							if !options!.length and !query.trim!
								<p.sheet-state> canCreate! ? 'Todavía no hay proyectos. Escribe un nombre arriba para crear el primero.' : 'Todavía no hay proyectos en esta cuenta.'
							elif query.trim! and !pickerSections(options!,{query:query})[0].items.length
								<p.sheet-state role='status'> "No hay proyectos con «{query.trim!}»."
							if canOfferCreate(options!,query,canCreate!)
								<button.option.option-create type='button' @click=create>
									<ic-icon name='plus'>
									<span.option-text>
										<span.option-name> "Crear proyecto «{query.trim!}»"
										<span.option-detail> kind == 'account' ? 'Se crea en tu cuenta. Crearlo no comparte ni publica nada.' : 'Se guarda en este teléfono.'
							elif canCreate! and !query.trim! and options!.length
								<p.sheet-hint> 'Para crear uno nuevo, escribe su nombre en el buscador.'

# ---------------------------------------------------------------------------------------------------------
# Share sheet (UX-R1): everything that sends or saves a recording, in one place, from the recording itself.
tag ic-share-sheet
	def close
		ui.shareFor = null
		openSheet = null if openSheet == self
	def run action
		let m = ui.shareFor
		close!
		action(m)
	def mount
		openSheet = self
		setTimeout(&,40) do
			let first = self.querySelector('.sheet .option:not([disabled])')
			first.focus! if first
	<self>
		<div.sheet-backdrop @click.self=close>
			<section.sheet role='dialog' aria-modal='true' aria-labelledby='share-title' @keydown.esc=close>
				<div.sheet-handle aria-hidden='true'>
				<header.sheet-header>
					<div>
						<h2#share-title> 'Compartir'
						<p.sheet-subtitle> ui.shareFor.title
					<button.icon-button type='button' aria-label='Cerrar' @click=close>
						<ic-icon name='close'>
				<div.sheet-body>
					if model.shareMarkdownAvailable(ui.shareFor)
						<button.option type='button' @click=run(do(m) model.shareMarkdown(m))>
							<ic-icon name='share'>
							<span.option-text>
								<span.option-name> 'Compartir archivo .md'
								<span.option-detail> 'Transcripción y contexto en un archivo'
					if model.transcriptCopyAvailable(ui.shareFor)
						<button.option type='button' @click=run(do(m) model.copyTranscript(m))>
							<ic-icon name='copy'>
							<span.option-text>
								<span.option-name> 'Copiar transcripción'
								<span.option-detail> 'Para pegarla en otra app'
					if model.can(ui.shareFor,'SHARE_AUDIO')
						<button.option type='button' @click=run(do(m) model.send('shareAudio',{id:m.id}))>
							<ic-icon name='play'>
							<span.option-text>
								<span.option-name> 'Compartir audio'
								<span.option-detail> 'El archivo de audio de este teléfono'
					if model.can(ui.shareFor,'SHARE_PARTIAL_FILE')
						<button.option type='button' @click=run(do(m) model.send('shareAudio',{id:m.id}))>
							<ic-icon name='play'>
							<span.option-text>
								<span.option-name> 'Compartir archivo parcial'
								<span.option-detail> 'La parte que alcanzó a grabarse'
					# Planned in UX-R1 and not built yet: shown, never pretended.
					<button.option type='button' disabled aria-disabled='true'>
						<ic-icon name='download'>
						<span.option-text>
							<span.option-name> 'Guardar .md en el teléfono'
							<span.option-detail> 'Próximamente'
					<button.option type='button' disabled aria-disabled='true'>
						<ic-icon name='link'>
						<span.option-text>
							<span.option-name> 'Compartir enlace'
							<span.option-detail> 'Próximamente'
					<p.sheet-hint> 'Compartir no publica la reunión ni cambia quién puede verla.'

# ---------------------------------------------------------------------------------------------------------
tag ic-agenda-notice
	# One card per agenda state the app cannot read, so an empty list is never passed off as a free day.
	<self>
		if model.agendaCard!
			<section.callout role='status'>
				<strong> model.agendaCard!.title
				<p> model.agendaCard!.body
				<button.button.quiet @click=model.agendaAction!> model.agendaCard!.label
		if model.cloudAgendaNotice!
			<section.callout role='status'>
				<p> model.cloudAgendaNotice!
				if model.cloudAgendaRetry!
					<button.button.quiet @click=model.send('refresh')> 'Actualizar agenda'

tag ic-meetings
	prop items
	prop showGoogleAction
	prop showScheduleAction
	# True while the agenda could not be read; the free-day text waits until it can.
	prop unread
	def share item
		ui.shareFor = item
	<self>
		if !items.length and !unread
			<p.empty> 'No hay reuniones. Cuando quieras, graba una.'
		if showScheduleAction or showGoogleAction
			<div.day-actions>
				if showScheduleAction
					<button.button.quiet @click=model.beginSchedule!> 'Nueva reunión'
				if showGoogleAction
					<button.button.quiet data-google-event='true' @click=model.openGoogleEvent!> 'Nuevo evento de Google'
		<ul.list role='list'>
			for item in items
				<li.meeting key=item.id>
					<time> item.time
					<div.meeting-body>
						<button.meeting-title @click=model.openMeeting(item)> item.title
						<p.meeting-meta>
							<span> item.project or 'Sin proyecto'
							<span.status-text data-state=((item.status == 'RECORDING' or item.status == 'PAUSED') ? 'recording' : null)> model.statusText(item)
					<div.meeting-actions>
						if model.shareMarkdownAvailable(item) or model.transcriptCopyAvailable(item)
							<button.icon-button aria-label="Compartir {item.title}" @click=share(item)>
								<ic-icon name='share'>
						if !model.remoteCalendar(item)
							<button.icon-button aria-label="Eliminar {item.title}" disabled=(item.status == 'RECORDING' or item.status == 'PAUSED' or item.status == 'STARTING') @click=model.askUnifiedDelete(item)>
								<ic-icon name='trash'>

# A clip an older build stopped and asked about. New recordings never wait for an answer; these do, and
# until one is given the clip stays on this phone alone.
tag ic-short-recording
	prop meeting
	<self>
		if meeting and meeting.shortDecisionPending
			<div.callout role='group' aria-label='Grabación breve sin decidir'>
				<strong> '¿Guardar esta grabación breve?'
				<div.inline-actions>
					<button.button.primary @click=model.keepShortRecording(meeting)> 'Guardar en mi cuenta'
					<button.button.quiet @click=model.askRemove(meeting)> 'Descartar'

# A quiet row: secondary actions live in a list, visible but not competing with the main action.
tag ic-row
	prop icon
	prop hint
	prop tone
	<self>
		<button.row data-tone=tone>
			<ic-icon name=icon>
			<span.row-text>
				<span.row-name> <slot>
				if hint
					<span.row-hint> hint
			<ic-icon.row-chevron name='chevronRight'>

# ---------------------------------------------------------------------------------------------------------
tag halle-app
	def go page
		model.navigate(page)
		if page == 'calendar'
			model.requestRange!
	def dayLabel key
		model.parseDate(key).getDate!
	def todayLabel
		data.today and model.parseDate(data.today).toLocaleDateString('es-CL',{weekday:'long',day:'numeric',month:'long'})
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
	def cancelProject
		ui.newProject = false
	def calendar
		ui.date = data.today
		go('calendar')
		model.requestRange!
	def shareAny m
		m and (model.shareMarkdownAvailable(m) or model.transcriptCopyAvailable(m) or model.can(m,'SHARE_AUDIO') or model.can(m,'SHARE_PARTIAL_FILE'))
	def captureState
		if model.paused!
			'paused'
		elif model.recording!
			'recording'
		elif data.active or ui.starting
			'starting'
		else
			'idle'

	<self data-recording=model.recording! data-capture=captureState!>
		if data.preview
			<p.preview-label> 'Vista de prueba · datos de ejemplo'
		<header.topbar>
			<ic-brand>
			if model.accountState! == 'ready' and captureState! != 'idle'
				# Visible on every page and one tap back to Detener. Not a live region: the clock would be read
				# aloud every second; the capture screen's timer and status carry that.
				<button.live-pill data-state=captureState! aria-label=(model.paused! ? 'Grabación en pausa. Ir a la grabación' : 'Grabación en curso. Ir a la grabación') @click=go('home')>
					<span.live-dot aria-hidden='true'>
					<span aria-hidden='true'> if model.paused! then 'En pausa' elif model.recording! then "Grabando · {model.duration(data.active.elapsedMs)}" else 'Preparando'
		if model.accountState! == 'ready' and data.error
			<p.alert role='alert'> data.error
		if model.accountState! == 'ready' and !data.preview and !data.hallEAccount.signedIn
			<div.callout.offline role='status'>
				<p> 'Ves lo guardado en este teléfono. Inicia sesión para sincronizar tu cuenta.'
				<button.button.quiet @click=model.openAccounts!> 'Iniciar sesión'
		<main>
			if model.accountState! == 'loading'
				<section.state-screen>
					<span.state-mark innerHTML=MARK>
					<p role='status'> 'Revisando tu cuenta…'
					<button.button.quiet @click=model.send('refresh')> 'Volver a revisar'
			elif model.accountState! == 'signedOut'
				<section.state-screen>
					<span.state-mark innerHTML=MARK>
					<h1> 'Inicia sesión en IMBA Context'
					<p> 'Usa tu correo de Gmail u otro para ver tus reuniones en el teléfono y en el computador. Después puedes conectar otros calendarios.'
					<button.button.primary @click=model.openAccounts!> 'Iniciar sesión'
					<p.muted> 'Tus grabaciones de este teléfono siguen guardadas. Al entrar se sincronizan.'
					if model.capturing!
						<div.callout role='status'>
							<p> if model.paused! then 'Grabación en pausa: otra app está usando el micrófono.' else 'Hay una grabación en curso en este teléfono.'
							if model.paused!
								<button.button.primary @click=model.resume!> 'Reanudar grabación'
							if data.active.capturingScreen
								<button.button.quiet @click=model.send('stopScreen',{id:data.active.id})> 'Detener captura de pantalla'
							<button.button.stop @click=model.send('stop',{id:data.active.id})> 'Detener grabación'
			elif ui.page == 'home' or ui.page == 'record'
				<section.capture data-state=captureState!>
					<p.eyebrow> todayLabel!
					if captureState! == 'idle'
						# The mark is the record button: one tap records when permissions are already granted.
						<button.record-mark aria-label='Grabar ahora' disabled=ui.starting @click=model.quickRecord!>
							<span.record-mark-ring innerHTML=MARK>
							<span.record-mark-label> 'Grabar'
						<p.capture-note> if data.accountAudioStorage then 'Graba solo con el permiso de quienes participan. Cuando la transcripción queda guardada, el audio se borra del teléfono.' else 'Graba solo con el permiso de quienes participan. Cuando la transcripción se sincroniza, el audio se borra del teléfono.'
						if ui.page == 'record' and model.chosen!
							<p.capture-saved role='status'> 'Grabación guardada'
					else
						<div.record-live aria-hidden='true'>
							<span.record-mark-ring innerHTML=MARK>
						<p.capture-clock role='timer' aria-label='Duración de la grabación'> if data.active then model.duration(data.active.elapsedMs) else '00:00'
						<p.capture-state role='status'> if model.paused! then 'En pausa · otra app usa el micrófono' elif model.recording! then 'Grabando en este teléfono' else 'Activando el micrófono…'
						if data.active and model.paused!
							<button.button.primary.wide @click=model.resume!> 'Reanudar'
							<button.button.stop.wide @click=model.stop!> 'Detener'
						elif data.active
							<button.button.stop.wide disabled=!model.capturing! @click=model.stop!> 'Detener'
						else
							<button.button.stop.wide disabled> 'Detener'
						if data.active and data.active.canCaptureScreen
							if data.active.capturingScreen
								<p.capture-state role='status'> 'También se graba la pantalla'
								<button.button.quiet.wide @click=model.send('stopScreen',{id:data.active.id})> 'Detener captura de pantalla'
							else
								<button.button.quiet.wide @click=model.send('requestScreen',{id:data.active.id})>
									<ic-icon name='screen'>
									<span> 'Grabar también la pantalla'
					# Name and project are on screen before Grabar and stay there while recording: nothing about a
					# capture is asked for after it ends.
					<div.panel.capture-details>
						<label.field>
							<span.field-label> 'Nombre · opcional'
							<input type='text' maxlength='160' placeholder='Ej. Reunión con cliente' bind=ui.title @input=model.titleChanged! @blur=model.saveTitleNow!>
						if model.accountProjectsReady!
							<ic-project-field kind='account' meeting=model.captureTarget!>
						else
							<ic-project-field kind='local' disabled=(ui.starting and !model.chosen!)>
						if data.cloudAutoTranscription
							<p.field-note> 'Se sube y se transcribe sola en tu cuenta.'
						elif data.phoneTranscription
							<div.field.inline>
								<span.field-label#speech-label> 'Idioma de la conversación'
								<div.segmented role='group' aria-labelledby='speech-label'>
									<button aria-pressed=(model.speechLanguage! == 'es') @click=model.setSpeechLanguage('es')> 'Español'
									<button aria-pressed=(model.speechLanguage! == 'en') @click=model.setSpeechLanguage('en')> 'Inglés'
							<p.field-note> 'Se transcribe en este teléfono y el texto se guarda en tu cuenta.'
						if model.transcriptionUnknown!
							<div.callout role='status'>
								<p> 'La transcripción automática está apagada.'
								<button.button.quiet @click=model.enablePhoneTranscription!> 'Activar transcripción'
					if (ui.page == 'record' or data.active) and model.chosen!
						if model.chosen!.error
							<p.alert role='alert'> model.chosen!.error
						if !data.active
							# The card is the whole control: it says where the recording is and opens its text.
							<button.capture-card @click=model.openCapture(model.chosen!) aria-label="Grabación {model.chosen!.title}. {model.captureHeadline(model.chosen!)}">
								<span.capture-card-name> model.chosen!.title
								<strong> model.captureHeadline(model.chosen!)
								<ic-icon.row-chevron name='chevronRight'>
							<ic-short-recording meeting=model.chosen!>
							if shareAny(model.chosen!)
								<button.button.quiet.wide @click=(ui.shareFor = model.chosen!)>
									<ic-icon name='share'>
									<span> 'Compartir'
				if !data.active and ui.page == 'home'
					<section.section>
						<div.section-heading>
							<h2> 'Hoy'
							<button.link-button @click=calendar> 'Ver calendario'
						<ic-agenda-notice>
						<ic-meetings items=model.meetingsFor(data.today) unread=!model.agendaReadable!>
						if model.accountCalendarAvailable! and data.hallEAccount and data.hallEAccount.signedIn
							<ic-row icon='text' hint='Del teléfono y del computador' @click=model.send('accountTranscripts')> 'Transcripciones de mi cuenta'
			elif ui.page == 'calendar'
				<h1.page-title> 'Calendario'
				<div.segmented role='group' aria-label='Vista del calendario'>
					<button aria-pressed=(ui.calendarView == 'month') @click=model.setView('month')> 'Mes'
					<button aria-pressed=(ui.calendarView == 'week') @click=model.setView('week')> 'Semana'
				<div.calendar-toolbar>
					<button.icon-button aria-label='Período anterior' @click=model.movePeriod(-1)>
						<ic-icon name='chevronLeft'>
					<h2> monthLabel!
					<button.icon-button aria-label='Período siguiente' @click=model.movePeriod(1)>
						<ic-icon name='chevronRight'>
				<div.calendar-grid data-view=ui.calendarView>
					for label in ['L','M','M','J','V','S','D']
						<span.day-label aria-hidden='true'> label
					for key in (ui.calendarView == 'month' ? model.daysOfMonth(ui.date) : model.weekDates(ui.date))
						if key
							<button.calendar-day data-selected=(key == ui.date) data-today=(key == data.today) data-events=(model.meetingsFor(key).length > 0) aria-label=model.dayAriaLabel(key) aria-pressed=(key == ui.date) @click=model.selectDate(key)> dayLabel(key)
						else
							<span>
				<div.section-heading>
					<h2> model.nice(ui.date)
				<ic-agenda-notice>
				<ic-meetings items=model.meetingsFor(ui.date) unread=!model.agendaReadable! showGoogleAction=model.googleEventAvailable! showScheduleAction=model.scheduleAvailable!>
				if model.accountCalendarAvailable!
					<ic-row icon='lock' hint='Reuniones, grabaciones y transcripciones de tu cuenta' @click=model.openAccountCalendar!> 'Agenda privada'
			elif ui.page == 'detail'
				if model.chosen!
					<button.link-button.back @click=back>
						<ic-icon name='chevronLeft'>
						<span> 'Volver'
					<p.eyebrow> model.nice(model.chosen!.date)
					<h1.page-title> model.chosen!.title
					<p.status-line data-state=((model.chosen!.status == 'RECORDING' or model.chosen!.status == 'PAUSED') ? 'recording' : null) role='status'> model.statusText(model.chosen!)
					if model.chosen!.accountAudioState and model.chosen!.accountAudioState != model.statusText(model.chosen!)
						<p.muted> model.chosen!.accountAudioState
					<ic-short-recording meeting=model.chosen!>
					if model.chosen!.error
						<p.alert role='alert'> model.chosen!.error
					if model.chosen!.accountMeeting
						<button.button.primary.wide @click=model.send('openAccountMeeting',{id:ui.detailId})> 'Ver reunión en tu cuenta'
						if model.chosen!.hasMeetingUrl
							<ic-row icon='open' @click=model.send('join',{id:ui.detailId})> 'Abrir llamada'
					elif model.chosen!.linkedGoogle
						if model.chosen!.location
							<p.muted> model.chosen!.location
						if model.chosen!.hasMeetingUrl
							<button.button.primary.wide @click=model.send('join',{id:ui.detailId})> 'Abrir llamada'
					else
						# The one prominent action depends on where the meeting is: record it, or read it.
						if model.chosen!.status == 'DRAFT'
							<button.button.primary.wide @click=model.recordExisting!> 'Grabar esta reunión'
						elif model.chosen!.hasTranscript or model.chosen!.hasAccountTranscript or model.chosen!.hasPhoneTranscriptJob
							<button.button.primary.wide @click=model.send('openTranscript',{id:ui.detailId})> 'Leer transcripción'
						elif model.can(model.chosen!,'PLAY')
							<button.button.primary.wide @click=model.send('play',{id:ui.detailId})> 'Escuchar audio'
						if shareAny(model.chosen!)
							<button.button.quiet.wide @click=(ui.shareFor = model.chosen!)>
								<ic-icon name='share'>
								<span> 'Compartir'
						<div.panel>
							if model.chosen!.calendar
								<ic-project-field kind='local'>
							else
								<label.field>
									<span.field-label> 'Nombre'
									<input type='text' maxlength='160' bind=ui.title @input=model.detailTitleChanged! @blur=model.saveDetailTitleNow!>
								if model.accountProjectsReady!
									<ic-project-field kind='account' meeting=model.chosen!>
								else
									<ic-project-field kind='local'>
						<div.rows>
							if model.chosen!.hasMeetingUrl
								<ic-row icon='open' @click=model.send('join',{id:ui.detailId})> 'Abrir llamada'
							if model.can(model.chosen!,'PLAY') and (model.chosen!.status == 'DRAFT' or model.chosen!.hasTranscript or model.chosen!.hasAccountTranscript or model.chosen!.hasPhoneTranscriptJob)
								<ic-row icon='play' @click=model.send('play',{id:ui.detailId})> 'Escuchar audio'
							if ui.screenClipCount > 0
								<ic-row icon='screen' @click=model.send('playScreen',{id:ui.detailId})> 'Ver video de pantalla'
							<ic-row icon='note' hint='Solo en este teléfono' @click=model.send('note',{id:ui.detailId})> 'Nota'
							if model.chosen!.calendar
								<ic-row icon='calendar' @click=model.send('openEvent',{id:ui.detailId})> 'Abrir en Calendario'
							if model.can(model.chosen!,'DELETE')
								<ic-row icon='trash' tone='danger' @click=model.askRemove(model.chosen!)> 'Eliminar'
							elif model.chosen!.calendar
								<ic-row icon='trash' tone='danger' hint='El evento original no se borra' @click=model.askDelete(model.chosen!)> 'Ocultar de IMBA Context'
			elif ui.page == 'schedule'
				<button.link-button.back @click=go('calendar')>
					<ic-icon name='chevronLeft'>
					<span> 'Calendario'
				<h1.page-title> 'Nueva reunión'
				<div.panel>
					<label.field>
						<span.field-label> 'Nombre · opcional'
						<input type='text' maxlength='160' placeholder='Nueva reunión' bind=ui.title>
					<ic-project-field kind='local'>
					<div.form-row>
						<label.field>
							<span.field-label> 'Fecha'
							<input type='date' bind=ui.scheduledDate required>
						<label.field>
							<span.field-label> 'Hora'
							<input type='time' bind=ui.scheduledTime required>
				<button.button.primary.wide @click=model.schedule!> 'Crear reunión'
			elif ui.page == 'projects'
				<h1.page-title> 'Proyectos'
				if data.accountProjects and data.accountProjects.state == 'ready'
					<p.muted> 'Proyectos de tu cuenta.'
					if data.accountProjects.notice
						<p.callout role='status'> data.accountProjects.notice
					elif !data.accountProjects.supported
						<p.muted> 'Los cambios quedan en este teléfono hasta que el servidor confirme la sincronización.'
					<button.button.primary.wide @click=model.manageAccountProject(data.accountProjects,'new')>
						<ic-icon name='plus'>
						<span> 'Nuevo proyecto'
					if !data.accountProjects.rows.length
						<p.empty> 'Todavía no hay proyectos en esta cuenta.'
					<ul.list role='list'>
						for row in data.accountProjects.rows
							<li>
								<button.row @click=model.manageAccountProject(data.accountProjects,'edit',row)>
									<ic-icon name='folder'>
									<span.row-text>
										<span.row-name> row.name
										<span.row-hint data-state=(row.problem ? 'needs' : null)> if row.problem then 'Revisar cambio' elif row.pendingDelete then 'Eliminación pendiente' elif row.pending then 'Pendiente de sincronizar' elif row.archived then 'Archivado' else 'Editar'
									<ic-icon.row-chevron name='chevronRight'>
					<div.rows>
						<ic-row icon='copy' @click=model.manageAccountProject(data.accountProjects,'manage')> 'Gestionar o copiar proyectos'
						<ic-row icon='restore' @click=model.requestAccountProjects!> 'Actualizar lista'
				elif data.accountProjects and data.accountProjects.state == 'signedOut'
					<p.muted> 'Proyectos guardados solo en este teléfono.'
					<button.button.primary.wide @click=(ui.newProject = true)>
						<ic-icon name='plus'>
						<span> 'Nuevo proyecto'
					if !data.projects.length
						<p.empty> 'Todavía no hay proyectos en este teléfono.'
					<ul.list role='list'>
						for project in data.projects
							<li.row.static>
								<ic-icon name='folder'>
								<span.row-text>
									<span.row-name> project
									<span.row-hint> "{data.meetings.filter(do(m) m.project == project).length} reuniones"
					<div.rows>
						<ic-row icon='account' hint='Para sincronizar tus proyectos' @click=model.openAccounts!> 'Abrir Cuentas'
				elif data.accountProjects and data.accountProjects.state == 'error'
					<div.callout role='alert'>
						<p> 'No se pudieron leer los proyectos de tu cuenta. Revisa la conexión.'
						<button.button.quiet @click=model.requestAccountProjects!> 'Reintentar'
				else
					<p.sheet-state role='status'> 'Cargando proyectos…'
			elif ui.page == 'settings'
				<h1.page-title> 'Ajustes'
				<section.panel.link-panel aria-label='Conexión con tu computador'>
					<div.link-top>
						<ic-icon name='devices'>
						<span.badge data-state=(data.paired ? 'ok' : null)> if !model.pairingAvailable! then 'No disponible' elif data.paired then 'Vinculado' else 'Sin vincular'
					if model.pairingAvailable!
						<h2> if data.paired then 'Tu computador está vinculado' else 'Vincula tu computador'
						<p.muted> if data.paired then 'Las reuniones que compartes viajan cifradas entre tus dispositivos.' else 'Abre IMBA Context en tu computador y escanea su código QR con este teléfono.'
						<button.button.primary.wide @click=linkMac> if data.paired then 'Ver dispositivos' else 'Escanear código QR'
					else
						<h2> 'Vinculación no disponible'
						<p.muted role='note'> 'Esta versión de prueba (staging) no puede vincular dispositivos porque usa el servicio de producción.'
				<section.settings-group aria-labelledby='agenda-settings'>
					<h2#agenda-settings> 'Agenda y avisos'
					<div.rows>
						<ic-row icon='calendar' hint=model.calendarSettingHint! @click=model.send('calendarAccess')> 'Calendarios del teléfono'
						<ic-row icon='clock' hint=(data.reminderMinutes > 0 ? "Aviso {data.reminderMinutes} minutos antes" : 'Sin aviso previo') @click=model.send('reminders')> 'Antes de cada reunión'
						if !data.notificationsAllowed
							<ic-row icon='bell' tone='needs' hint='Para recibir avisos y controlar la grabación' @click=model.send('notifications')> 'Activar notificaciones'
						<ic-row icon='bell' hint='Revisa que los avisos lleguen a este teléfono' @click=model.send('testNotification')> 'Probar un aviso'
						<ic-row icon='clock' hint='Permiso de Android para avisar a la hora exacta' @click=model.send('exactAlarms')> 'Avisos a la hora exacta'
				<section.settings-group aria-labelledby='recording-settings'>
					<h2#recording-settings> 'Tus grabaciones'
					<div.rows>
						if !data.preview
							<ic-row icon='phone' hint='En este teléfono o en tu cuenta' @click=model.send('personalTranscription')> 'Dónde se transcriben'
						if model.accountCalendarAvailable! and data.hallEAccount and data.hallEAccount.signedIn
							<ic-row icon='text' hint='Del teléfono y del computador' @click=model.send('accountTranscripts')> 'Transcripciones de mi cuenta'
						if model.accountCalendarAvailable!
							<ic-row icon='lock' hint='Reuniones, grabaciones y transcripciones de tu cuenta' @click=model.openAccountCalendar!> 'Agenda privada'
						<ic-row icon='trash' hint='Recupera reuniones que eliminaste' @click=model.send('trashList')> 'Papelera'
				<details.privacy>
					<summary> 'Privacidad de tus grabaciones'
					if data.accountAudioStorage
						<p> 'El audio se sube y se transcribe solo en tu cuenta. Cuando la transcripción queda guardada, el audio se borra de este teléfono y la transcripción sigue disponible.'
					else
						<p> 'El audio se transcribe en este teléfono. Cuando la transcripción queda sincronizada en tu cuenta, el audio se borra y la transcripción sigue disponible.'
					<p> 'La transcripción es opcional. Puedes activarla para las grabaciones nuevas o pedirla para una en particular.'

		if model.accountState! == 'ready' and ui.deleted.length
			<div.toast role='status'>
				<span> 'Reunión en la papelera'
				<button.link-button @click=model.undo!> 'Deshacer'
		if model.accountState! == 'ready' and ui.message
			<div.toast role='status'>
				<span> ui.message
				<button.icon-button aria-label='Cerrar aviso' @click=dismiss>
					<ic-icon name='close'>
		if model.accountState! == 'ready'
			<nav.bottom-nav data-has-accounts=model.accountCalendarAvailable! aria-label='Navegación principal'>
				<button aria-current=((ui.page == 'home' or ui.page == 'record') ? 'page' : null) data-selected=(ui.page == 'home' or ui.page == 'record') @click=go('home')>
					if data.active
						<span.nav-live aria-hidden='true'>
					<ic-icon name='home'>
					<span> if data.active then 'Grabando' else 'Inicio'
				<button aria-current=(ui.page == 'calendar' ? 'page' : null) data-selected=(ui.page == 'calendar') @click=go('calendar')>
					<ic-icon name='calendar'>
					<span> 'Calendario'
				<button aria-current=(ui.page == 'projects' ? 'page' : null) data-selected=(ui.page == 'projects') @click=go('projects')>
					<ic-icon name='folder'>
					<span> 'Proyectos'
				if model.accountCalendarAvailable!
					<button @click=model.openAccounts! aria-label='Cuentas'>
						<ic-icon name='account'>
						<span> 'Cuentas'
				<button aria-current=(ui.page == 'settings' ? 'page' : null) data-selected=(ui.page == 'settings') @click=go('settings')>
					<ic-icon name='settings'>
					<span> 'Ajustes'
		if model.accountState! == 'ready' and ui.shareFor
			<ic-share-sheet>
		if model.accountState! == 'ready' and ui.pendingDelete
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-labelledby='trash-title'>
					<h2#trash-title> '¿Mover a la papelera?'
					<p> ui.pendingDelete.title
					<p.muted> 'Se oculta en este teléfono y puedes restaurarla desde la Papelera. El evento del calendario original no se borra.'
					<button.button.danger.wide @click=model.deleteMeeting!> 'Mover a la papelera'
					<button.button.quiet.wide @click=cancelDelete> 'Conservar reunión'
		if model.accountState! == 'ready' and ui.pendingRemove
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-labelledby='remove-title'>
					<h2#remove-title> ui.pendingRemove.deleteTitle or '¿Eliminar del teléfono?'
					<p.muted> ui.pendingRemove.deleteMessage or ui.pendingRemove.title
					<button.button.danger.wide @click=model.removeMeeting!> 'Eliminar'
					<button.button.quiet.wide @click=(ui.pendingRemove = null)> 'Cancelar'
		if model.accountState! == 'ready' and ui.newProject
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-labelledby='new-project-title'>
					<h2#new-project-title> 'Nuevo proyecto'
					<label.field>
						<span.field-label> 'Nombre del proyecto'
						<input type='text' maxlength='80' bind=ui.projectName autofocus>
					<button.button.primary.wide @click=model.createProject!> 'Crear proyecto'
					<button.button.quiet.wide @click=cancelProject> 'Cancelar'

const app = <halle-app>
imba.mount app, document.getElementById('app')
model.connect do
	app.commit!
model.start!

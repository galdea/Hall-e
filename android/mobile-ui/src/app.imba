import * as model from './model.mjs'
import {ui,data} from './model.mjs'
import {mount as mountWordmark} from './imba-wordmark.mjs'
import {icons} from './icons.mjs'
import {toOptions,pickerSections,canOfferCreate,selectionLabel,rememberPick} from './project-picker.mjs'

# Imba Context · Android, Grafito (docs/design/grafito/GRAFITO.md). One calm screen: the date, the state,
# the wordmark, one action, and the context of the recording in three quiet chips that open a sheet.
# Every control still reaches the same native action (model.send) it did before the redesign.

# The open sheet, if any, so Android back (native hook, see imbaContextBack) and Escape can close it.
let openSheet = null
let recentPicks = []
globalThis.imbaContextBack = do
	if openSheet
		openSheet.close!
		imba.commit!
		return true
	if ui.pendingDelete || ui.pendingRemove || ui.newProject || ui.sharedAcceptOpen || ui.sharedItemOpen || ui.sharedLeaveOpen || ui.inviteReview
		ui.inviteReview = null
		ui.pendingDelete = null
		ui.pendingRemove = null
		ui.newProject = false
		ui.sharedAcceptOpen = false
		ui.sharedItemOpen = false
		ui.sharedLeaveOpen = false
		imba.commit!
		return true
	# Subpages step back the way their own "Volver" does; the other tabs return to the capture screen.
	# Only the capture screen itself (or a navigation the model refuses) hands Back to Android.
	let from = ui.page
	let target = null
	if from == 'detail'
		target = ui.returnPage or 'home'
	elif from == 'schedule'
		target = 'calendar'
	elif from == 'sharedProject'
		target = 'projects'
	elif from == 'calendar' or from == 'projects' or from == 'settings'
		target = 'home'
	if target and target != from
		model.navigate(target)
		if target == 'calendar'
			model.requestRange!
		imba.commit!
		return ui.page != from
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

# ---------------------------------------------------------------------------------------------------------
# The IMBA wordmark, drawn from lines. `mode` is the only state it has: 'full' stays drawn and calm,
# 'loop' draws and undraws for as long as the recording lasts. Reduced motion is handled inside the module.
tag ic-wordmark
	prop mode = 'full'
	wm = null
	playing = null
	def mount
		let svg = self.querySelector('.wm')
		return unless svg
		wm = mountWordmark(svg,{leads:true,leadDepth:240})
		sync!
	def unmount
		wm.destroy! if wm
		wm = null
		playing = null
	# Called after every re-render, so the mark follows the capture without being rebuilt.
	def rendered
		sync!
	def sync
		return unless wm
		return if playing == mode
		playing = mode
		wm.play(mode)
	<self>
		<svg.wm role='presentation' aria-hidden='true'>

# ---------------------------------------------------------------------------------------------------------
# Project field: the current project, and a searchable bottom sheet. Two adapters:
#  - account: native account projects ({id,name}); pick → recordProject, create → newRecordProject.
#  - local: phone-only labels (strings); pick → selectProject, create → createProject.
# Payloads are exactly the ones the old chips and <select> sent.
tag ic-project-field
	prop kind = 'account'
	prop meeting = null
	prop disabled = false
	prop chip = false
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
	def unmount
		openSheet = null if openSheet == self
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
		if chip
			<button.chip.chip-proj.field-trigger type='button' disabled=disabled aria-haspopup='dialog' aria-label="Proyecto: {label!}. Cambiar el proyecto" @click=show>
				<span.dotblue aria-hidden='true'>
				<span.field-value data-empty=(!selected!)> label!
		else
			<div.field>
				<span.field-label#project-field-label> 'Proyecto'
				<button.field-trigger type='button' disabled=disabled aria-haspopup='dialog' aria-label="Proyecto: {label!}. Cambiar el proyecto" @click=show>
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
										<span.option-detail> kind == 'account' ? 'Se crea en tu cuenta.' : 'Se guarda en este teléfono.'

# ---------------------------------------------------------------------------------------------------------
# The name of the recording: a chip that says it, and a sheet with the same field that was on the screen
# before. The name still saves itself while typing and when the sheet closes.
tag ic-name-field
	prop open = false
	def title
		(ui.title or '').trim!
	def show
		open = true
		openSheet = self
		setTimeout(&,60) do
			let input = self.querySelector('.sheet input')
			input.focus! if input
	def unmount
		openSheet = null if openSheet == self
	def close
		open = false
		openSheet = null if openSheet == self
		model.saveTitleNow!
		setTimeout(&,0) do
			let trigger = self.querySelector('.field-trigger')
			trigger.focus! if trigger
	<self>
		<button.chip.chip-name.field-trigger type='button' aria-haspopup='dialog' aria-label=(title! ? "Nombre: {title!}. Cambiar el nombre" : 'Ponerle un nombre a la grabación') @click=show>
			<span.field-value data-empty=(!title!)> title! or 'Nombre'
		if open
			<div.sheet-backdrop @click.self=close>
				<section.sheet role='dialog' aria-modal='true' aria-labelledby='name-title' @keydown.esc=close>
					<div.sheet-handle aria-hidden='true'>
					<header.sheet-header>
						<h2#name-title> 'Nombre de la grabación'
						<button.button.quiet type='button' @click=close> 'Listo'
					<div.sheet-body>
						<label.field.sheet-field>
							<span.field-label> 'Opcional'
							<input type='text' aria-labelledby='name-title' maxlength='160' enterkeyhint='done' placeholder='Ej. Reunión con cliente' bind=ui.title @input=model.titleChanged! @keydown.enter.prevent=close>

# The language of the conversation, when this phone is the one transcribing.
tag ic-language-field
	prop open = false
	def label
		model.speechLanguage! == 'en' ? 'Inglés' : 'Español'
	def show
		open = true
		openSheet = self
		setTimeout(&,40) do
			let first = self.querySelector('.sheet .option')
			first.focus! if first
	def unmount
		openSheet = null if openSheet == self
	def close
		open = false
		openSheet = null if openSheet == self
		setTimeout(&,0) do
			let trigger = self.querySelector('.field-trigger')
			trigger.focus! if trigger
	def choose language
		model.setSpeechLanguage(language)
		close!
	<self>
		<button.chip.chip-lang.field-trigger type='button' aria-haspopup='dialog' aria-label="Idioma: {label!}. Cambiar el idioma" @click=show>
			<span.field-value> label!
		if open
			<div.sheet-backdrop @click.self=close>
				<section.sheet role='dialog' aria-modal='true' aria-labelledby='lang-title' @keydown.esc=close>
					<div.sheet-handle aria-hidden='true'>
					<header.sheet-header>
						<h2#lang-title> 'Idioma de la conversación'
						<button.icon-button type='button' aria-label='Cerrar' @click=close>
							<ic-icon name='close'>
					<div.sheet-body>
						<button.option type='button' aria-current=(model.speechLanguage! == 'es' ? 'true' : null) @click=choose('es')>
							<span.option-text>
								<span.option-name> 'Español'
							if model.speechLanguage! == 'es'
								<ic-icon.option-check name='check'>
						<button.option type='button' aria-current=(model.speechLanguage! == 'en' ? 'true' : null) @click=choose('en')>
							<span.option-text>
								<span.option-name> 'Inglés'
							if model.speechLanguage! == 'en'
								<ic-icon.option-check name='check'>

# ---------------------------------------------------------------------------------------------------------
# Share sheet: everything that sends or saves a recording, in one place, from the recording itself.
tag ic-share-sheet
	def unmount
		openSheet = null if openSheet == self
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
								<span.option-name> 'Compartir .md'
								<span.option-detail> 'Transcripción y contexto en un archivo'
					if model.transcriptCopyAvailable(ui.shareFor)
						<button.option type='button' @click=run(do(m) model.copyTranscript(m))>
							<ic-icon name='copy'>
							<span.option-text>
								<span.option-name> 'Copiar transcripción'
					if model.saveMarkdownAvailable(ui.shareFor)
						<button.option type='button' @click=run(do(m) model.saveMarkdown(m))>
							<ic-icon name='download'>
							<span.option-text>
								<span.option-name> 'Guardar .md'
					if model.shareLinkAvailable(ui.shareFor)
						<button.option type='button' @click=run(do(m) model.shareLink(m))>
							<ic-icon name='link'>
							<span.option-text>
								<span.option-name> 'Compartir enlace'
					if model.can(ui.shareFor,'SHARE_AUDIO')
						<button.option type='button' @click=run(do(m) model.send('shareAudio',{id:m.id}))>
							<ic-icon name='share'>
							<span.option-text>
								<span.option-name> 'Compartir audio'
					if model.can(ui.shareFor,'SHARE_PARTIAL_FILE')
						<button.option type='button' @click=run(do(m) model.send('shareAudio',{id:m.id}))>
							<ic-icon name='share'>
							<span.option-text>
								<span.option-name> 'Compartir audio incompleto'
								<span.option-detail> 'La parte que alcanzó a grabarse'

# ---------------------------------------------------------------------------------------------------------
tag ic-agenda-notice
	# One card per agenda state the app cannot read, so an empty list is never passed off as a free day.
	<self>
		if model.agendaCard!
			<section.callout role='status'>
				<strong> model.agendaCard!.title
				if model.agendaCard!.body
					<p> model.agendaCard!.body
				<button.button.quiet @click=model.agendaAction!> model.agendaCard!.label
		if model.cloudAgendaNotice!
			# A card is for something you can act on. While the calendars are simply being read there is
			# nothing to do, so the line stands on its own instead of in a box the size of a button.
			if model.cloudAgendaRetry!
				<section.callout role='status'>
					<p> model.cloudAgendaNotice!
					<button.button.quiet @click=model.send('refresh')> 'Actualizar agenda'
			else
				<p.agenda-line role='status'> model.cloudAgendaNotice!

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
			<p.empty> 'No hay reuniones este día.'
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
							if model.statusText(item)
								<span.status-text> model.statusText(item)
					<div.meeting-actions>
						if model.shareAny(item)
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
	prop consentOpen = false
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
		model.shareAny(m)
	# The recording this screen just finished, if the screen is still the one that made it.
	def saved
		(ui.page == 'record' and !data.active and model.chosen!) ? model.chosen! : null
	def captureState
		if model.paused!
			'paused'
		elif model.recording!
			'recording'
		elif data.active or ui.starting
			'starting'
		elif saved!
			'saved'
		else
			'idle'
	def capturePage
		ui.page == 'home' or ui.page == 'record'
	def statusLabel
		if captureState! == 'paused'
			'En pausa · otra app usa el micrófono'
		elif captureState! == 'recording'
			'Grabando en este teléfono'
		elif captureState! == 'starting'
			'Activando el micrófono…'
		elif captureState! == 'saved'
			'Grabación guardada'
		else
			'Listo para grabar'
	def toggleConsent
		consentOpen = !consentOpen

	<self data-recording=model.recording! data-capture=captureState!>
		if data.preview
			<p.preview-label> 'Vista de prueba · datos de ejemplo'
		<main>
			if model.accountState! == 'ready' and captureState! != 'idle' and captureState! != 'saved' and !capturePage!
				# One way back to the recording from the other pages. Not a live region: the clock would be
				# read aloud every second; the capture screen's timer and status carry that.
				<button.live-pill aria-label=(model.paused! ? 'Grabación en pausa. Ir a la grabación' : 'Grabación en curso. Ir a la grabación') @click=go('home')>
					<span.live-dot aria-hidden='true'>
					<span aria-hidden='true'> if model.paused! then 'En pausa' else 'Grabando'
					if model.recording! and data.active
						<span.clock aria-hidden='true'> model.duration(data.active.elapsedMs)
			if model.accountState! == 'ready' and data.error
				<p.alert role='alert'> data.error
			if model.accountState! == 'ready' and !data.preview and !data.hallEAccount.signedIn
				<div.callout.offline role='status'>
					<p> 'Ves lo guardado en este teléfono. Inicia sesión para sincronizar tu cuenta.'
					<button.button.quiet @click=model.openAccounts!> 'Iniciar sesión'
			if model.accountState! == 'loading'
				<section.state-screen>
					<ic-wordmark mode='full'>
					<p role='status'> 'Revisando tu cuenta…'
					<button.button.quiet @click=model.send('refresh')> 'Volver a revisar'
			elif model.accountState! == 'signedOut'
				<section.state-screen>
					<ic-wordmark mode='full'>
					<h1> 'Inicia sesión en Imba Context'
					<p.muted> 'Usa la cuenta de Google con la que te invitaron para ver tus reuniones y proyectos.'
					<button.button.primary.wide @click=model.openAccounts!> 'Iniciar sesión'
					<p.muted> 'Se sincronizan tus textos. El audio se queda en este teléfono.'
					if model.capturing!
						<div.callout role='status'>
							<p> if model.paused! then 'Grabación en pausa: otra app está usando el micrófono.' else 'Hay una grabación en curso en este teléfono.'
							if model.paused!
								<button.button.primary @click=model.resume!> 'Reanudar grabación'
							if data.active.capturingScreen
								<button.button.quiet @click=model.send('stopScreen',{id:data.active.id})> 'Detener captura de pantalla'
							<button.button.stop @click=model.send('stop',{id:data.active.id})>
								<span.stopdot aria-hidden='true'>
								<span> 'Detener'
			elif capturePage!
				<section.capture data-state=captureState!>
					<p.date> todayLabel!
					<div.stage>
						<div.status>
							<p.timer role='timer' aria-label='Duración de la grabación'> if data.active then model.duration(data.active.elapsedMs) else '00:00'
							<p.statusline role='status'>
								if captureState! == 'recording' or captureState! == 'paused'
									<span.reddot aria-hidden='true'>
								<span> statusLabel!
						<div.hero>
							# Decorative only: a stray tap on the mark must never start or stop a recording.
							<div.wordmark-mark aria-hidden='true'>
								<ic-wordmark mode=(captureState! == 'recording' ? 'loop' : 'full')>
						<div.action>
							if captureState! == 'idle'
								<button.pill.pill-light @click=model.quickRecord!> 'Grabar'
							elif captureState! == 'starting'
								<button.pill.pill-stop disabled>
									<span.stopdot aria-hidden='true'>
									<span> 'Detener'
							elif captureState! == 'paused'
								<button.pill.pill-light @click=model.resume!> 'Reanudar'
								<button.pill.pill-quiet @click=model.stop!> 'Detener'
							elif captureState! == 'recording'
								<button.pill.pill-stop @click=model.stop!>
									<span.stopdot aria-hidden='true'>
									<span> 'Detener'
							else
								if shareAny(saved!)
									<button.pill.pill-light @click=(ui.shareFor = saved!)> 'Compartir'
									<button.pill.pill-quiet @click=model.quickRecord!> 'Grabar de nuevo'
								else
									<button.pill.pill-light @click=model.quickRecord!> 'Grabar de nuevo'
						<div.meta>
							if captureState! == 'saved'
								# The card is the whole control: it says where the recording is and opens its text.
								<button.capture-card @click=model.openCapture(saved!) aria-label="Grabación {saved!.title}. {model.captureHeadline(saved!)}">
									<span.capture-card-text>
										<span.capture-card-name> saved!.title
										if model.captureHeadline(saved!)
											<span> " · {model.captureHeadline(saved!)}"
									<ic-icon.row-chevron name='chevronRight'>
							else
								# Name and project are on screen before Grabar and stay there while recording:
								# nothing about a capture is asked for after it ends.
								<div.chips>
									if model.accountProjectsReady!
										<ic-project-field chip kind='account' meeting=model.captureTarget!>
									else
										<ic-project-field chip kind='local' disabled=(ui.starting and !model.chosen!)>
									<ic-name-field>
						<p.consent>
							<span.consent-row>
								<span> 'Graba solo con el permiso de quienes participan.'
								<button.more type='button' aria-expanded=(consentOpen ? 'true' : 'false') aria-controls='consent-extra' @click=toggleConsent> consentOpen ? 'Menos' : 'Más'
							if consentOpen
								<span.extra#consent-extra>
									if data.cloudAutoTranscription
										'El audio se sube y se transcribe en tu cuenta. Cuando la transcripción queda guardada, el audio se borra del teléfono.'
									elif data.phoneTranscription
										'La transcripción se hace en este teléfono. Cuando queda guardada en tu cuenta, el audio se borra del teléfono.'
									else
										'Cuando la transcripción se sincroniza, el audio se borra del teléfono.'
					<div.capture-extra>
						if model.chosen! and model.chosen!.error
							<p.alert role='alert'> model.chosen!.error
						if data.active and data.active.canCaptureScreen
							if data.active.capturingScreen
								<button.button.quiet.wide @click=model.send('stopScreen',{id:data.active.id})>
									<ic-icon name='screen'>
									<span> 'Dejar de grabar la pantalla'
							else
								<button.button.quiet.wide @click=model.send('requestScreen',{id:data.active.id})>
									<ic-icon name='screen'>
									<span> 'Grabar también la pantalla'
						if captureState! == 'saved'
							<ic-short-recording meeting=saved!>
						if model.transcriptionUnknown!
							<div.callout role='status'>
								<p> 'La transcripción automática está apagada.'
								<button.button.quiet @click=model.enablePhoneTranscription!> 'Activar transcripción'
				if !data.active and ui.page == 'home'
					<section.section>
						<div.section-heading>
							<h2> 'Hoy'
							<button.link-button @click=calendar> 'Ver calendario'
						<ic-agenda-notice>
						<ic-meetings items=model.meetingsFor(data.today) unread=!model.agendaReadable!>
						if model.accountCalendarAvailable! and data.hallEAccount and data.hallEAccount.signedIn
							<div.rows>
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
					<div.rows>
						<ic-row icon='lock' hint='Reuniones, grabaciones y transcripciones de tu cuenta' @click=model.openAccountCalendar!> 'Agenda privada'
			elif ui.page == 'detail'
				if model.chosen!
					<button.link-button.back @click=back>
						<ic-icon name='chevronLeft'>
						<span> 'Volver'
					<p.date> model.nice(model.chosen!.date)
					<h1.page-title> model.chosen!.title
					if model.statusText(model.chosen!)
						<p.status-line role='status'> model.statusText(model.chosen!)
					if model.chosen!.accountAudioState and model.chosen!.accountAudioState != model.statusText(model.chosen!)
						<p.muted> model.chosen!.accountAudioState
					<ic-short-recording meeting=model.chosen!>
					if model.chosen!.error
						<p.alert role='alert'> model.chosen!.error
					if model.chosen!.accountMeeting
						<button.button.primary.wide @click=model.send('openAccountMeeting',{id:ui.detailId})> 'Ver reunión en tu cuenta'
						if model.chosen!.hasMeetingUrl
							<div.rows>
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
						let contextRec = (!model.chosen!.calendar) ? model.contextRecommendationFor(model.chosen!) : null
						if contextRec
							<section.panel.context-review-panel aria-label='Proyectos detectados en la reunión'>
								<span.field-label> 'Proyectos detectados'
								if contextRec.autoAssignedProjects.length > 0
									<p.muted> "Asignados: {contextRec.autoAssignedProjects.join(', ')}"
								for item in contextRec.pendingItems
									let targetId = item.suggestedProjectId or model.chosen!.accountProject
									<div.context-review-item>
										<div>
											<strong> item.title
											if item.suggestedProjectName
												<p.muted> "Sugerido: {item.suggestedProjectName} ({item.confidencePercent}%)"
											elif item.suggestedNewProjectName
												<p.muted> "Proyecto nuevo sugerido: {item.suggestedNewProjectName} ({item.confidencePercent}%)"
										if targetId
											<button.button.quiet type='button' @click=model.confirmContextSegment(model.chosen!,item,targetId)> 'Confirmar y aprender'
						if model.sharedProjectsEnabled! and model.chosen!.accountProject
							let vis = model.meetingVisibilityFor(model.chosen!)
							let isOverride = vis.visibilityMode == 'private_override'
							<section.panel.shared-vis-panel aria-label='Visibilidad en proyecto compartido'>
								<div.shared-vis-head>
									<span.field-label> 'Proyecto compartido'
									<span.signal-pill data-nature=vis.audienceNature> model.calendarSignalLabel(vis.audienceNature)
								<button.switch-row type='button' role='switch' aria-checked=(isOverride ? 'true' : 'false') @click=model.toggleMeetingPrivateOverride(model.chosen!)>
									<span.row-text>
										<span.row-name> 'Mantener privada (excepción)'
										<span.row-hint> if isOverride then 'Esta reunión no se auto-compartirá con el proyecto' else 'Seguirá la regla de auto-compartir del proyecto'
									<span.switch-pill data-on=isOverride> if isOverride then 'Activa' else 'No'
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
								<ic-row icon='trash' tone='danger' hint='El evento original no se borra' @click=model.askDelete(model.chosen!)> 'Ocultar de Imba Context'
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
				if model.sharedProjectsEnabled! and data.projectInbox
					let inbox = data.projectInbox
					if inbox.unavailable
						<p.callout role='status'> 'No se pudo actualizar el acceso compartido.'
					if inbox.invitations and inbox.invitations.length
						<section.panel>
							<h2> 'Invitaciones recibidas'
							for inv in inbox.invitations
								<div.member-row key=inv.id>
									<div.row-text>
										<strong> inv.name
										<span.row-hint> "{model.roleLabel(inv.role)} · {model.scopeLabel(inv.historicalScope)}"
									<button.button.primary type='button' @click=model.acceptInboxInvitation(inv)> if !inv.token then 'Ingresar código' elif inv.requiresApproval then 'Solicitar acceso' else 'Unirme'
					if inbox.projects and inbox.projects.length
						<section.panel>
							<h2> 'Compartidos conmigo'
							for entry in inbox.projects
								<button.row type='button' disabled=(entry.status != 'active') @click=model.openSharedProject(entry)>
									<span.row-text>
										<strong> entry.name
										<span.row-hint> if entry.status == 'pending_approval' then 'Pendiente de aprobación' else model.roleLabel(entry.role)
				if data.accountProjects and data.accountProjects.state == 'ready'
					<p.muted> 'Proyectos de tu cuenta.'
					if data.accountProjects.notice
						<p.callout role='status'> data.accountProjects.notice
					elif !data.accountProjects.supported
						<p.muted> 'Los cambios quedan en este teléfono hasta que se sincronicen.'
					<button.button.primary.wide @click=model.manageAccountProject(data.accountProjects,'new')>
						<ic-icon name='plus'>
						<span> 'Nuevo proyecto'
					if model.sharedProjectsEnabled!
						<button.button.quiet.wide @click=(ui.sharedAcceptOpen = true)>
							<ic-icon name='link'>
							<span> 'Ingresar un código'
					if !data.accountProjects.rows.length
						<p.empty> 'Todavía no hay proyectos en esta cuenta.'
					<div.rows>
						for row in data.accountProjects.rows
							<div.project-row-wrap key=row.id>
								<button.row @click=model.manageAccountProject(data.accountProjects,'edit',row)>
									<ic-icon name='folder'>
									<span.row-text>
										<span.row-name> row.name
										if row.problem or row.pendingDelete or row.pending or row.archived
											<span.row-hint> if row.problem then 'Revisar cambio' elif row.pendingDelete then 'Eliminación pendiente' elif row.pending then 'Pendiente de sincronizar' else 'Archivado'
									<ic-icon.row-chevron name='chevronRight'>
								if model.sharedProjectsEnabled! and !row.pending and !row.problem
									<button.button.quiet.project-shared-btn type='button' aria-label="Equipo y contexto de {row.name}" @click=model.openSharedProject(row)> 'Equipo'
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
					<div.rows>
						for project in data.projects
							<div.row.static key=project>
								<ic-icon name='folder'>
								<span.row-text>
									<span.row-name> project
									<span.row-hint> model.meetingCountLabel(project)
					<div.rows>
						<ic-row icon='account' hint='Para sincronizar tus proyectos' @click=model.openAccounts!> 'Abrir Cuentas'
				elif data.accountProjects and data.accountProjects.state == 'error'
					<div.callout role='alert'>
						<p> 'No se pudieron leer los proyectos de tu cuenta. Revisa la conexión.'
						<button.button.quiet @click=model.requestAccountProjects!> 'Reintentar'
				else
					<p.sheet-state role='status'> 'Cargando proyectos…'
			elif ui.page == 'sharedProject' and model.sharedProjectsEnabled!
				let sp = data.sharedProject or {}
				let autoOn = Boolean(sp.autoShare and sp.autoShare.autoShareProjectMeetings)
				let members = sp.memberships or []
				let items = sp.items or []
				let isAdmin = sp.role == 'owner' or sp.role == 'admin'
				let otherActive = members.filter(do(m) m.status == 'active' and m.memberUserId != sp.ownerUserId)
				<button.link-button.back @click=go('projects')>
					<ic-icon name='chevronLeft'>
					<span> 'Proyectos'
				<h1.page-title> ui.sharedProjectName or 'Proyecto compartido'
				if sp.loading
					<p.sheet-state role='status'> 'Cargando proyecto compartido…'
				elif sp.unavailable
					<p.sheet-state role='status'> 'No pudimos cargar este proyecto compartido. Revisa tu conexión y vuelve a intentarlo.'
					<button.button.wide type='button' @click=model.refreshSharedProject!> 'Reintentar'
				else
					if sp.role != 'owner'
						<p.muted> "{model.roleLabel(sp.role)} · {model.scopeLabel(sp.historicalScope)}"
					if model.canInvite(sp)
						<section.panel.team-invite>
							<h2> '¿A quién quieres invitar?'
							if model.teamSuggestions!.length
								<p.muted> 'Marca a quienes quieras incluir.'
								<div.team-options>
									for person in model.teamSuggestions!
										<label.team-option key=person.email data-on=ui.teamSelected.includes(person.email)>
											<input type='checkbox' checked=ui.teamSelected.includes(person.email) disabled=Boolean(ui.teamBatch) @change=model.toggleTeammate(person.email)>
											<span.row-text>
												<span.row-name> person.email
												<span.row-hint> if person.meetings == 1 then '1 reunión' elif person.meetings then "{person.meetings} reuniones" else 'Contacto guardado'
							<label.field>
								<span.field-label> if model.teamSuggestions!.length then '¿Falta alguien?' else 'Correo de tu equipo'
								<input type='email' multiple placeholder='Por ejemplo, ana@estudio.cl' disabled=Boolean(ui.teamBatch) bind=ui.sharedInviteEmail>
							<details.team-options-more>
								<summary> "{model.roleLabel(ui.sharedInviteRole)} · {model.scopeLabel(ui.sharedInviteScope)}"
								<div.field>
									<span.field-label> 'Rol'
									<div.segmented role='group' aria-label='Rol de invitación'>
										<button disabled=Boolean(ui.teamBatch) type='button' aria-pressed=(ui.sharedInviteRole == 'admin') @click=(ui.sharedInviteRole = 'admin')> 'Administrador'
										<button disabled=Boolean(ui.teamBatch) type='button' aria-pressed=(ui.sharedInviteRole == 'member') @click=(ui.sharedInviteRole = 'member')> 'Miembro'
										<button disabled=Boolean(ui.teamBatch) type='button' aria-pressed=(ui.sharedInviteRole == 'guest') @click=(ui.sharedInviteRole = 'guest')> 'Invitado'
								<div.field>
									<span.field-label> 'Qué podrán ver'
									<div.segmented role='group' aria-label='Qué podrán ver'>
										<button disabled=Boolean(ui.teamBatch) type='button' aria-pressed=(ui.sharedInviteScope == 'from_join') @click=(ui.sharedInviteScope = 'from_join')> 'Desde que se une'
										<button disabled=Boolean(ui.teamBatch) type='button' aria-pressed=(ui.sharedInviteScope == 'explicit_subset') @click=(ui.sharedInviteScope = 'explicit_subset')> 'Elementos elegidos'
										<button disabled=Boolean(ui.teamBatch) type='button' aria-pressed=(ui.sharedInviteScope == 'full_project') @click=(ui.sharedInviteScope = 'full_project')> 'Todo el proyecto'
								if ui.sharedInviteScope == 'explicit_subset'
									for item in items
										<button.button.quiet type='button' aria-pressed=ui.sharedInviteItems.includes(item.id) @click=model.selectInviteItem(item.id)> item.title
									if !items.length
										<p.field-note> 'Agrega contexto antes de elegir elementos.'
								<label.invite-approval>
									<input type='checkbox' disabled=Boolean(ui.teamBatch) bind=ui.sharedApproval>
									<span> 'Revisar cada solicitud antes de dar acceso'
							<p.muted> 'La invitación llega por Imba. No se envía correo.'
							<button.button.primary.wide type='button' disabled=(Boolean(ui.teamBatch) or Boolean(ui.inviteReview) or !model.inviteTargets!.length) @click=model.inviteToSharedProject!> model.inviteLabel!
							if ui.teamWarning
								<p.callout role='alert'> ui.teamWarning
							if ui.teamReceipts.length
								<div.callout role='status'>
									<strong> 'Invitaciones creadas'
									for receipt in ui.teamReceipts
										<details key=receipt.invitationId>
											<summary> receipt.targetEmail
											<p> 'Código de invitación'
											<p> receipt.token
					if model.canContribute(sp)
						<section.panel>
							<h2> 'Tus reuniones'
							<button.switch-row type='button' role='switch' aria-checked=(autoOn ? 'true' : 'false') @click=model.toggleProjectAutoShare!>
								<span.row-text>
									<span.row-name> 'Compartir mis reuniones del proyecto'
									<span.row-hint> 'Al terminar, se comparten las reuniones internas y externas, salvo las que marques como privadas.'
								<span.switch-pill data-on=autoOn> if autoOn then 'Activado' else 'Desactivado'
					<section.panel>
						<div.section-heading>
							<h2> 'Contexto compartido'
							if model.canContribute(sp)
								<button.link-button @click=(ui.sharedItemOpen = true)> 'Agregar'
						if !items.length
							<p.muted> 'Aquí aparecerá lo que compartan con el equipo.'
						<div.context-list>
							for item in items
								<article.context-card key=item.id>
									<div.context-badges>
										<span.badge data-kind=item.artifactKind> model.contextBadgeLabel(item.artifactKind)
										if item.claimStatus
											<span.badge.badge-status> item.claimStatus
									<strong> item.title
									if item.excerptQuote
										<p.muted> item.excerptQuote
									if item.repoFullName or item.sourceRef
										<p.field-note> "{item.repoFullName or ''} {item.sourceRef or ''}".trim!
					<section.panel>
						<h2> 'Equipo'
						if !members.length
							<p.muted> 'Solo tú tienes acceso por ahora.'
						for m in members
							<div.member-row key=m.memberUserId>
								<div.row-text>
									<span.row-name> if m.memberUserId == sp.currentUserId then 'Tú' else m.memberEmail or model.roleLabel(m.role)
									<span.row-hint> "{model.roleLabel(m.role)} · {model.scopeLabel(m.historicalScope)}"
									if m.status == 'pending_approval'
										<span.row-hint> 'Pendiente de aprobación'
									elif m.status == 'revoked'
										<span.row-hint> 'Acceso revocado'
								if isAdmin and m.memberUserId != sp.ownerUserId and m.memberUserId != sp.currentUserId and m.status != 'revoked'
									<div.inline-actions>
										if m.status == 'pending_approval' and model.canInvite(sp)
											<button.button.quiet type='button' @click=model.approveSharedMember(m.memberUserId)> 'Aprobar'
										if sp.role == 'owner' and m.status == 'active'
											<button.button.quiet type='button' @click=model.transferSharedOwnership(m.memberUserId)> 'Transferir propiedad'
										<button.button.danger type='button' @click=model.revokeSharedMember(m.memberUserId)> 'Revocar'
						<div.callout role='note'>
							<p> 'Si sales, quienes guardaron copias fuera de Imba podrán conservarlas.'
						if sp.isLastAdmin
							<p.alert role='alert'> 'Eres el último administrador. Transfiere la propiedad o designa otro administrador antes de salir.'
						if sp.role != 'owner' or otherActive.length > 0
							<button.button.danger.wide type='button' @click=(ui.sharedLeaveOpen = true)> 'Salir del proyecto'
						<button.button.quiet.wide type='button' @click=model.refreshSharedProject!> 'Actualizar proyecto compartido'
			elif ui.page == 'settings'
				<h1.page-title> 'Ajustes'
				<section.panel.link-panel aria-label='Conexión con tu computador'>
					if model.pairingAvailable!
						<h2> if data.paired then 'Tu computador está vinculado' else 'Vincula tu computador'
						<p.muted> if data.paired then 'Las reuniones que compartes viajan cifradas entre tus dispositivos.' else 'Abre Imba Context en tu computador y escanea su código QR con este teléfono.'
						<button.button.primary.wide @click=linkMac> if data.paired then 'Ver dispositivos' else 'Escanear código QR'
					else
						<h2> 'Vinculación no disponible'
						<p.muted> 'No disponible en esta versión de prueba.'
				<section.settings-group aria-labelledby='agenda-settings'>
					<h2#agenda-settings> 'Agenda y avisos'
					<div.rows>
						<ic-row icon='calendar' hint=model.calendarSettingHint! @click=model.send('calendarAccess')> 'Calendarios del teléfono'
						<ic-row icon='clock' hint=(data.reminderMinutes > 0 ? "Aviso {data.reminderMinutes} minutos antes" : 'Sin aviso previo') @click=model.send('reminders')> 'Antes de cada reunión'
						if !data.notificationsAllowed
							<ic-row icon='bell' tone='needs' hint='Para recibir avisos y controlar la grabación' @click=model.send('notifications')> 'Activar notificaciones'
						<ic-row icon='bell' @click=model.send('testNotification')> 'Probar un aviso'
						<ic-row icon='clock' @click=model.send('exactAlarms')> 'Avisos a la hora exacta'
				<section.settings-group aria-labelledby='recording-settings'>
					<h2#recording-settings> 'Tus grabaciones'
					<div.rows>
						if !data.preview
							<ic-row icon='phone' hint='En este teléfono o en tu cuenta' @click=model.send('personalTranscription')> 'Dónde se transcriben'
						if data.phoneTranscription
							<details.privacy>
								<summary> 'Avanzado: idioma en este teléfono'
								<p> 'El reconocimiento local usa un idioma a la vez.'
								<ic-language-field>
						if model.accountCalendarAvailable! and data.hallEAccount and data.hallEAccount.signedIn
							<ic-row icon='text' hint='Del teléfono y del computador' @click=model.send('accountTranscripts')> 'Transcripciones de mi cuenta'
						if model.accountCalendarAvailable!
							<ic-row icon='lock' hint='Reuniones, grabaciones y transcripciones de tu cuenta' @click=model.openAccountCalendar!> 'Agenda privada'
						<ic-row icon='trash' @click=model.send('trashList')> 'Papelera'
				<section.settings-group aria-labelledby='shared-preview-settings'>
					<h2#shared-preview-settings> 'Proyectos compartidos'
					<div.rows>
						<button.switch-row type='button' role='switch' aria-checked=(model.localSharedProjectsPreview! ? 'true' : 'false') @click=model.toggleSharedProjectsPreview!>
							<span.row-text>
								<span.row-name> 'Previsualizar proyectos compartidos (Beta)'
								<span.row-hint> 'Activa invitaciones, contexto compartido y visibilidad por reunión'
							<span.switch-pill data-on=model.localSharedProjectsPreview!> if model.localSharedProjectsPreview! then 'Activado' else 'Desactivado'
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
				<button aria-current=(capturePage! ? 'page' : null) data-selected=capturePage! @click=go('home')>
					<ic-icon name='home'>
					<span> 'Inicio'
				<button aria-current=(ui.page == 'calendar' ? 'page' : null) data-selected=(ui.page == 'calendar') @click=go('calendar')>
					<ic-icon name='calendar'>
					<span> 'Calendario'
				<button aria-current=((ui.page == 'projects' or ui.page == 'sharedProject') ? 'page' : null) data-selected=(ui.page == 'projects' or ui.page == 'sharedProject') @click=go('projects')>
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
					<h2#new-project-title> '¿Cómo se llama tu proyecto?'
					<label.field>
						<span.field-label> 'Se guardará solo en este teléfono.'
						<input type='text' maxlength='80' aria-label='Nombre del proyecto' placeholder='Por ejemplo, Estudio Sur' bind=ui.projectName autofocus>
					<button.button.primary.wide @click=model.createProject!> 'Crear proyecto'
					<button.button.quiet.wide @click=cancelProject> 'Cancelar'
		if model.accountState! == 'ready' and ui.inviteReview
			<div.modal-backdrop>
				<section.dialog.invite-review role='dialog' aria-modal='true' aria-labelledby='invite-review-title'>
					<h2#invite-review-title> ui.inviteReview.emails.length == 1 ? '¿Enviar esta invitación?' : "¿Enviar {ui.inviteReview.emails.length} invitaciones?"
					<dl.invite-summary>
						<dt> 'Proyecto'
						<dd> ui.inviteReview.projectName
						<dt> ui.inviteReview.emails.length == 1 ? 'Destinatario' : 'Destinatarios'
						<dd>
							<ul.invite-recipients>
								for email in ui.inviteReview.emails
									<li key=email> email
						<dt> 'Rol'
						<dd> model.roleLabel(ui.inviteReview.grant.role)
						<dt> 'Qué podrán ver'
						<dd> ui.inviteReview.grant.historicalScope == 'explicit_subset' ? "{model.scopeLabel('explicit_subset')} ({ui.inviteReview.grant.explicitItemIds.length})" : model.scopeLabel(ui.inviteReview.grant.historicalScope)
						if ui.inviteReview.grant.requiresApproval
							<dt> 'Aprobación'
							<dd> 'Revisarás cada solicitud antes de dar acceso'
					<p.muted> 'La invitación llega por Imba. No se envía correo.'
					<button.button.primary.wide type='button' @click=model.confirmInviteReview!> ui.inviteReview.emails.length == 1 ? 'Enviar invitación' : 'Enviar invitaciones'
					<button.button.quiet.wide type='button' @click=model.cancelInviteReview!> 'Cancelar'
		if model.accountState! == 'ready' and ui.sharedAcceptOpen
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-labelledby='accept-invite-title'>
					<h2#accept-invite-title> 'Aceptar invitación'
					<label.field>
						<span.field-label> 'Código de invitación'
						<input type='text' bind=ui.sharedAcceptToken autofocus>
					<button.button.primary.wide type='button' @click=model.acceptSharedInvitation!> 'Aceptar'
					<button.button.quiet.wide type='button' @click=(ui.sharedAcceptOpen = false)> 'Cancelar'
		if model.accountState! == 'ready' and ui.sharedItemOpen
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-labelledby='new-context-item-title'>
					<h2#new-context-item-title> 'Agregar contexto'
					<div.segmented role='group' aria-label='Tipo de elemento'>
						<button type='button' aria-pressed=(ui.sharedItemKind == 'stakeholder_interview') @click=(ui.sharedItemKind = 'stakeholder_interview')> 'Entrevista'
						<button type='button' aria-pressed=(ui.sharedItemKind == 'technical_decision') @click=(ui.sharedItemKind = 'technical_decision')> 'Decisión'
						<button type='button' aria-pressed=(ui.sharedItemKind == 'technical_evidence') @click=(ui.sharedItemKind = 'technical_evidence')> 'Evidencia técnica · GitHub'
					<label.field>
						<span.field-label> 'Título'
						<input type='text' maxlength='160' bind=ui.sharedItemTitle>
					<label.field>
						<span.field-label> 'Cita o respaldo'
						<input type='text' maxlength='400' bind=ui.sharedItemQuote>
					<button.button.primary.wide type='button' @click=model.createSharedContextItem!> 'Guardar'
					<button.button.quiet.wide type='button' @click=(ui.sharedItemOpen = false)> 'Cancelar'
		if model.accountState! == 'ready' and ui.sharedLeaveOpen
			<div.modal-backdrop>
				<section.dialog role='dialog' aria-modal='true' aria-labelledby='leave-project-title'>
					<h2#leave-project-title> '¿Salir del proyecto compartido?'
					if data.sharedProject and data.sharedProject.isLastAdmin
						<p.alert role='alert'> 'Eres el último administrador. Transfiere la propiedad o asigna otro administrador antes de salir.'
					<p.muted> 'Las exportaciones y archivos .md descargados fuera de la app no se pueden revocar al salir.'
					<button.button.danger.wide type='button' disabled=(Boolean(data.sharedProject and data.sharedProject.isLastAdmin)) @click=model.leaveSharedProject!> 'Salir del proyecto'
					<button.button.quiet.wide type='button' @click=(ui.sharedLeaveOpen = false)> 'Cancelar'

const app = <halle-app>
imba.mount app, document.getElementById('app')
model.connect do
	app.commit!
model.start!

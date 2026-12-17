export const dateKey = d => `${d.getFullYear()}-${String(d.getMonth()+1).padStart(2,'0')}-${String(d.getDate()).padStart(2,'0')}`;
export const parseDate = key => new Date(`${key}T12:00:00`);
export const daysOfMonth = key => {
  const d=parseDate(key),first=new Date(d.getFullYear(),d.getMonth(),1),count=new Date(d.getFullYear(),d.getMonth()+1,0).getDate();
  return [...Array((first.getDay()+6)%7).fill(null),...Array.from({length:count},(_,i)=>dateKey(new Date(d.getFullYear(),d.getMonth(),i+1)))];
};
export const weekDates = key => {const d=parseDate(key);d.setDate(d.getDate()-(d.getDay()+6)%7);return Array.from({length:7},(_,i)=>{const day=new Date(d);day.setDate(d.getDate()+i);return dateKey(day);});};
export const duration = ms => {const s=Math.floor(Math.max(0,ms||0)/1000);return `${String(Math.floor(s/60)).padStart(2,'0')}:${String(s%60).padStart(2,'0')}`;};
export const nice = key => parseDate(key).toLocaleDateString('es-CL',{day:'numeric',month:'long'});
export const remoteCalendar = m => Boolean(m?.accountMeeting || m?.linkedGoogle);
export function statusText(m) {
  if(m.audioAutoDeleted)return 'Transcripción guardada · audio eliminado automáticamente';
  if(m.accountMeeting && m.hasAccountTranscript)return m.accountAudioState || 'Transcripción lista';
  if(m.accountMeeting && m.transcribingInCloud)return 'Transcribiendo en tu cuenta…';
  if(m.accountMeeting && m.capture && m.syncState==='confirmed')return 'Grabación en tu cuenta';
  // A meeting that is simply in sync is in its normal state: nothing to say about it.
  if(m.accountMeeting)return {pending:'Pendiente de sincronizar',conflict:'Conflicto por resolver'}[m.syncState] || '';
  if(m.linkedGoogle)return 'Evento de Google Calendar';
  // A meeting that has not started yet is in its normal state too, so it carries no status line.
  // An unknown state is named in Spanish: a raw enum from a newer build is not readable copy.
  return ({STARTING:'Preparando micrófono',RECORDING:'Grabando en este teléfono',PAUSED:'En pausa · otra app usa el micrófono',RECORDED:'Audio guardado en el teléfono',INTERRUPTED:'Grabación interrumpida · audio conservado',FAILED:'No se pudo grabar'}[m.status]||(m.status&&m.status!=='DRAFT'?'Estado desconocido':''));
}
/** How many recordings a phone-only project holds, with the right singular. */
export const meetingCountLabel = project => {
  const count = data.meetings.filter(m=>m.project===project).length;
  return count===1 ? '1 reunión' : `${count} reuniones`;
};
// Library actions come from native PhoneRecordingPolicy (PLAY, SHARE_AUDIO, SHARE_PARTIAL_FILE, DELETE).
export const can = (m,action) => Array.isArray(m?.actions) && m.actions.includes(action);
// One tap to share a full-context `.md` file attachment or copy Markdown. The text never enters the WebView:
// native reads the transcript (local or synced cloud), renders TranscriptMarkdown.document and shares via FileProvider.
export const shareMarkdownAvailable = m =>
  Boolean(m?.hasTranscript || m?.hasPhoneTranscriptText || m?.hasAccountTranscript) && !data.preview && Boolean(data.hallEAccount?.signedIn);
export function shareMarkdown(m){if(shareMarkdownAvailable(m))send('shareMarkdown',{id:m.id});}
export const transcriptCopyAvailable = m =>
  Boolean(m?.hasTranscript || m?.hasPhoneTranscriptText || m?.hasAccountTranscript) && !data.preview && Boolean(data.hallEAccount?.signedIn);
export function copyTranscript(m){if(transcriptCopyAvailable(m))send('copyTranscript',{id:m.id});}
export const saveMarkdownAvailable = m => shareMarkdownAvailable(m);
export function saveMarkdown(m){if(saveMarkdownAvailable(m))send('saveMarkdown',{id:m.id});}
export const shareLinkAvailable = m =>
  Boolean(m?.hasAccountTranscript) && !data.preview && Boolean(data.hallEAccount?.signedIn) && Boolean(data.hallEAccount?.shareLinks);
export function shareLink(m){if(shareLinkAvailable(m))send('shareLink',{id:m.id});}
export const shareAny = m => Boolean(m && (
  shareMarkdownAvailable(m) || transcriptCopyAvailable(m) || saveMarkdownAvailable(m) ||
  shareLinkAvailable(m) || can(m,'SHARE_AUDIO') || can(m,'SHARE_PARTIAL_FILE')
));
const freshUI = () => ({page:'home',date:dateKey(new Date()),eventActionDay:null,calendarView:'month',detailId:null,returnPage:'home',title:'',project:'',accountProject:null,newRecordProject:false,recordProjectName:'',scheduledDate:dateKey(new Date()),scheduledTime:'14:00',starting:false,pendingDelete:null,pendingRemove:null,deleted:[],message:'',newProject:false,projectName:'',screenClipCount:0,shareFor:null,sharedProjectId:null,sharedProjectName:'',sharedProjectOwnerId:null,sharedInviteEmail:'',teamSelected:[],teamBatch:null,teamReceipts:[],teamWarning:'',sharedInviteRole:'member',sharedInviteScope:'from_join',sharedInviteItems:[],sharedApproval:false,inviteReview:null,sharedAcceptOpen:false,sharedAcceptToken:'',sharedItemOpen:false,sharedItemKind:'stakeholder_interview',sharedItemTitle:'',sharedItemQuote:'',sharedLeaveOpen:false,sharedTransferUserId:''});
export const ui = freshUI();
export const data = {hallEAccount:null,calendarAccounts:[],meetings:[],projects:[],active:null,paired:false,staging:false,calendarPermission:false,notificationsAllowed:true,preview:false,error:null,today:dateKey(new Date()),reminderMinutes:10,agenda:null,remoteAgendaState:null,accountAgendaState:null,recordProjects:null,speechLanguage:'es',phoneTranscription:false,cloudAutoTranscription:false,transcriptionUnknown:false,sharedProjectsServerEnabled:false,localSharedProjectsPreview:false,sharedProjectsEnabled:false,sharedProject:null,projectInbox:null,sharedInvitationCreated:null,meetingVisibility:null};
// Why the agenda looks the way it does (native AgendaState). Null until the first snapshot: never a free day yet.
const AGENDA_CARDS={
  no_permission:{title:'Calendarios del teléfono',body:'Permite el acceso para ver también los eventos guardados por Android.',label:'Permitir acceso',action:'calendarAccess'},
  permission_blocked:{title:'El acceso al calendario está bloqueado.',body:'Abre los ajustes de Imba Context y activa Permisos › Calendario.',label:'Abrir Ajustes',action:'calendarSettings'},
  no_calendars:{title:'No hay calendarios en este teléfono.',body:'Conecta Google Calendar en Cuentas.',label:'Abrir Cuentas',action:'manageHallEAccount'},
  // No body: it would only repeat the button.
  none_selected:{title:'No hay calendarios elegidos.',body:'',label:'Elegir calendarios',action:'calendarAccess'},
  query_failed:{title:'No pudimos leer tu agenda.',body:'Ves lo último que se pudo leer.',label:'Reintentar',action:'refresh'}
};
export const agendaState = () => data.agenda?.state||'loading';
// The card for everything that is not a real free day; null while loading and when the agenda is simply empty.
export const agendaCard = () => AGENDA_CARDS[agendaState()]||null;
// Only a schedule Imba Context could actually read may be shown as a day with space.
export const agendaReadable = () => agendaState()==='ok' && !cloudAgendaNotice();
export function cloudAgendaNotice() {
  const messages = [];
  const account = {stale:'No se pudieron actualizar las reuniones de tu cuenta. Ves las guardadas en el teléfono.',loading:'Actualizando las reuniones de tu cuenta…'};
  const google = {stale:'Se muestran los últimos eventos de Google guardados en el teléfono.',partial:'Algunos calendarios de Google no respondieron. Comprueba tu conexión y revisa los permisos en Cuentas.',unavailable:'No se han podido consultar los calendarios de Google.',loading:'Consultando los calendarios de Google…'};
  if(account[data.accountAgendaState])messages.push(account[data.accountAgendaState]);
  if(google[data.remoteAgendaState])messages.push(google[data.remoteAgendaState]);
  return messages.join(' ');
}
export const cloudAgendaRetry = () => [data.remoteAgendaState,data.accountAgendaState].some(s=>['unavailable','partial','stale'].includes(s));
export function agendaAction(){const card=agendaCard();if(card)send(card.action);}
// Ajustes › Calendarios says what is actually going on, not just whether the permission is granted.
export const calendarSettingHint = () => ({
  no_permission:'Conecta tu agenda de este teléfono',permission_blocked:'Permiso bloqueado · ábrelo en Ajustes de Android',
  no_calendars:'Este teléfono aún no tiene calendarios',none_selected:'Ningún calendario elegido',
  query_failed:'No se pudo leer el calendario de este teléfono'
}[agendaState()]||(data.agenda?.selectedCount>0 ? `Mostrando ${data.agenda.selectedCount} de ${data.agenda.calendarCount} calendarios` : 'Elegir qué calendarios aparecen'));
let repaint=()=>{};
const pageTop=()=>globalThis.scrollTo?.(0,0);
const showCaptureCard=()=>globalThis.requestAnimationFrame?.(()=>{
  const card=globalThis.document?.querySelector('.capture-card');
  if(card)card.scrollIntoView({block:'center'});else pageTop();
})||pageTop();
export const connect = fn => {repaint=fn;};
export function accountState(){
  if(data.preview && !globalThis.HallENative)return 'ready';
  if(!data.hallEAccount)return 'loading';
  return data.hallEAccount.needsSignIn===false && data.hallEAccount.scope ? 'ready' : 'signedOut';
}
export function send(action,payload={}) {
  if(globalThis.HallENative){
    if(accountState()!=='ready'){
      const stopping=(action==='stop' || action==='resume' || action==='stopScreen') && data.active?.id && payload.id===data.active.id;
      if(!stopping && action!=='manageHallEAccount' && action!=='refresh')return;
    }
    globalThis.HallENative.dispatch(action,JSON.stringify(payload));
    return;
  }
  demoAction(action,payload);
}
export function openAccounts(){ if(globalThis.HallENative)send('manageHallEAccount'); }
export function receive(snapshot) {
  const previousActiveId=data.active?.id;
  if('hallEAccount' in snapshot && data.hallEAccount?.scope &&
     data.hallEAccount.scope!==snapshot.hallEAccount?.scope){
    Object.assign(ui,freshUI());
    Object.assign(data,{accountProjects:null,recordProjects:null,phoneTranscription:false,cloudAutoTranscription:false,transcriptionUnknown:false,sharedProjectsServerEnabled:false,localSharedProjectsPreview:false,sharedProjectsEnabled:false,sharedProject:null,projectInbox:null,sharedInvitationCreated:null,meetingVisibility:null,calendarAccounts:[],meetings:[],projects:[],active:null,error:null,agenda:null,remoteAgendaState:null,accountAgendaState:null});
    ++registryView;
  }
  Object.assign(data,snapshot);
  if (!recording() && typeof document !== 'undefined') document.documentElement.classList.remove('recording-reminder');
  ui.starting=Boolean(snapshot.preparing);
  // The name and the project are typed before Grabar, so a capture starting must never overwrite them:
  // the draft already carries exactly what the field holds.
  if(snapshot.active && ['STARTING','RECORDING','PAUSED'].includes(snapshot.active.status)){
    if(ui.detailId!==snapshot.active.id && ui.starting)ui.page='record';
    if(ui.page==='record'||ui.page==='home')ui.detailId=snapshot.active.id;
  }
  if(previousActiveId&&snapshot.active===null&&ui.detailId===previousActiveId){
    // The capture just ended and keeps its name on its card. The fields go back to describing the next
    // recording, so typing in them can never rename the one already saved.
    ui.title='';ui.accountProject=null;
  }
  if(snapshot.message)ui.message=snapshot.message;
  repaint();
  // The capture is over: its card, not the top of the deck, is what the owner is waiting to see.
  if(previousActiveId&&snapshot.active===null&&ui.page==='record')showCaptureCard();
}
// A calendar event spanning days (a trip, or a meeting running past midnight) belongs to every day it occupies;
// on the days after its first, a timed event says it continues instead of repeating a start time that already passed.
export const meetingsFor = key => data.meetings
  .filter(m=>m.date===key||(m.endDate&&m.date<=key&&key<=m.endDate))
  .map(m=>m.date===key||m.allDay ? m : {...m,time:'Continúa'})
  .sort((a,b)=>(a.startAtMs||0)-(b.startAtMs||0));
// The dot on a calendar day is decorative, so the day's own label says how many meetings it holds.
export const dayAriaLabel = key => {
  const count = meetingsFor(key).length;
  return count ? `${nice(key)}, ${count} ${count===1?'reunión':'reuniones'}` : nice(key);
};
export const chosen = () => data.meetings.find(m=>m.id===ui.detailId)||data.active;
export const recording = () => data.active?.status==='RECORDING';
export const paused = () => data.active?.status==='PAUSED';
export const capturing = () => data.active?.status==='RECORDING'||data.active?.status==='PAUSED';
let registryView = 0;
export function requestAccountProjects(){
  if(ui.page!=='projects')return;
  data.accountProjects={state:'loading',view:++registryView};
  data.projectInbox=null;
  send('accountProjectList',{view:registryView});
  if(sharedProjectsEnabled() && data.hallEAccount?.signedIn)send('sharedProjectInbox',{view:registryView});
  repaint();
}
// --- The record screen: one name, one project, one language, all of them already on screen ----------------
// The recording the record screen's fields belong to: only the live capture. Idle, the same fields describe
// the recording about to be made, so a name typed after Terminar belongs to the next one, not the last one.
import { buildCorrectionPayload, buildPostMeetingRecommendationState } from './context-review.mjs';

export const captureTarget = () => data.active || null;
// Account projects replace the phone-only labels as soon as there is an account to put them in.
export const accountProjectsReady = () => Boolean(data.recordProjects&&data.recordProjects.signedIn);
export const recordProjectRows = () => (data.recordProjects&&data.recordProjects.rows)||[];
export const projectOf = meeting => meeting ? (meeting.accountProject||'')
  : (ui.accountProject!==null ? ui.accountProject : (data.recordProjects&&data.recordProjects.selected)||'');
export function pickProject(meeting,id){
  ui.newRecordProject=false;
  if(!meeting)ui.accountProject=id;
  send('recordProject',meeting?{id,recording:meeting.id}:{id});
  repaint();
}
export function beginNewProject(){ui.newRecordProject=true;repaint();}
export function cancelNewProject(){ui.newRecordProject=false;ui.recordProjectName='';repaint();}
// Native owns the new project's UUID, so the selection comes back in the next snapshot rather than guessed here.
export function createProjectFor(meeting){
  const name=ui.recordProjectName.trim();
  if(!name){ui.message='Escribe un nombre para el proyecto.';repaint();return;}
  send('newRecordProject',meeting?{name,recording:meeting.id}:{name});
  ui.recordProjectName='';ui.newRecordProject=false;ui.accountProject=null;repaint();
}
export function contextRecommendationFor(meeting){
  if(!meeting||!Array.isArray(meeting.contextSegments)||meeting.contextSegments.length===0)return null;
  const state=buildPostMeetingRecommendationState({
    meetingId:meeting.id,
    segments:meeting.contextSegments,
    projects:recordProjectRows(),
  });
  return state.needsConfirmation?state:null;
}
export function confirmContextSegment(meeting,item,targetProjectId){
  if(!meeting||!item||!targetProjectId)return;
  const payload=buildCorrectionPayload({
    meetingId:meeting.id,
    segmentId:item.segmentId,
    targetProjectId,
    initiativeTag:item.initiativeTag||null,
    matchPhrases:[item.suggestedNewProjectName||item.title].filter(Boolean),
  });
  send('confirmContextSegment',payload);
}
export const speechLanguage = () => data.speechLanguage==='en'?'en':'es';
export function setSpeechLanguage(language){
  if(speechLanguage()===language)return;
  data.speechLanguage=language;send('speechLanguage',{language});repaint();
}
// The name saves itself: typing settles, or the field loses focus, or the recording stops.
let titleTimer=0,titleFor='';
export function titleChanged(){
  const m=captureTarget();if(!m)return;
  // The save belongs to the recording that was on screen when it was scheduled: if the capture ended, or
  // another one started, in the meantime, the text in the field is no longer about that recording.
  titleFor=m.id;clearTimeout(titleTimer);
  titleTimer=setTimeout(()=>{if(captureTarget()?.id===titleFor)saveTitleNow();},600);
}
// The snapshot catches up a moment later, so the name just sent is remembered here: a blur right after the
// debounce, or a second settle on the same text, must not send the same rename twice.
let savedTitleFor='',savedTitleValue='';
export function saveTitleNow(){
  clearTimeout(titleTimer);
  const m=captureTarget(),name=ui.title.trim();
  if(!m||!name||name===m.title||(m.id===savedTitleFor&&name===savedTitleValue))return;
  savedTitleFor=m.id;savedTitleValue=name;
  send('updateMeeting',{id:m.id,title:name,quiet:true});
}
let detailTitleTimer=0,detailTitleFor='';
export function detailTitleChanged(){
  const m=ui.page==='detail'?chosen():null;if(!m||m.calendar)return;
  detailTitleFor=m.id;clearTimeout(detailTitleTimer);
  detailTitleTimer=setTimeout(()=>{if(ui.page==='detail'&&chosen()?.id===detailTitleFor)saveDetailTitleNow();},600);
}
export function saveDetailTitleNow(){
  clearTimeout(detailTitleTimer);
  const m=ui.page==='detail'?chosen():null,name=ui.title.trim();
  if(!m||m.calendar||!name||name===m.title||(m.id===savedTitleFor&&name===savedTitleValue))return;
  savedTitleFor=m.id;savedTitleValue=name;
  send('updateMeeting',{id:m.id,title:name,quiet:true});
}
// The card after a capture is the only control it needs: it opens the transcript, or says where the text is.
export const captureHeadline = m => (m&&m.accountAudioState)||statusText(m);
// Only a recording with text of its own opens the transcript; anything else opens the recording itself
// rather than a question about where to transcribe it.
export function openCapture(m){
  if(!m)return;
  if(m.hasTranscript||m.hasPhoneTranscriptJob||m.hasAccountTranscript)send('openTranscript',{id:m.id});
  else openMeeting(m);
}
// A clip an older build stopped and asked about: its own card carries the question until it is answered.
export function keepShortRecording(m){if(m&&m.shortDecisionPending)send('keepShortRecording',{id:m.id});}
// Nothing was chosen on this phone yet, and no one can say whether an older build was told to stop.
export const transcriptionUnknown = () => Boolean(data.transcriptionUnknown);
export function enablePhoneTranscription(){
  if(!data.transcriptionUnknown)return;
  data.transcriptionUnknown=false;send('enablePhoneTranscription',{});repaint();
}
export const CONTEXT_BADGES = {
  stakeholder_interview:'Entrevista',
  technical_decision:'Decisión',
  technical_evidence:'Evidencia técnica · GitHub',
};
export const contextBadgeLabel = kind => CONTEXT_BADGES[kind] || 'Contexto';
export const CALENDAR_SIGNAL_LABELS = {
  internal:'Interna',
  external:'Externa',
  unknown:'Sin señal',
};
export const calendarSignalLabel = nature => CALENDAR_SIGNAL_LABELS[nature] || 'Sin señal';
export const sharedProjectsEnabled = () => Boolean(data.sharedProjectsEnabled || data.sharedProjectsServerEnabled || data.localSharedProjectsPreview);
export const localSharedProjectsPreview = () => Boolean(data.localSharedProjectsPreview);
export function toggleSharedProjectsPreview(){
  const next = !localSharedProjectsPreview();
  data.localSharedProjectsPreview = next;
  data.sharedProjectsEnabled = Boolean(data.sharedProjectsServerEnabled || next);
  send('toggleSharedProjectsPreview',{enabled:next});
  repaint();
}
const roleLabels = {owner:'Propietario',admin:'Administrador',member:'Miembro',guest:'Invitado'};
const scopeLabels = {full_project:'Todo el proyecto',from_join:'Desde que se unan',explicit_subset:'Elementos seleccionados'};
export const roleLabel = role => roleLabels[role] || 'Acceso sin confirmar';
export const scopeLabel = scope => scopeLabels[scope] || '';
export const canContribute = sp => ['owner','admin','member'].includes(sp?.role);
export const canInvite = sp => sp?.role==='owner' || (sp?.role==='admin' && sp.historicalScope==='full_project');
export function selectInviteItem(id){
  const ids=ui.sharedInviteItems;
  ui.sharedInviteItems=ids.includes(id)?ids.filter(item=>item!==id):[...ids,id];
  repaint();
}
export function acceptInboxInvitation(invitation){
  if(invitation.token){send('sharedProjectAcceptInvite',{token:invitation.token});return;}
  ui.sharedAcceptOpen=true;repaint();
}
export function openSharedProject(row){
  if(!row?.id || !sharedProjectsEnabled())return;
  // The inbox already announced a successful join; do not obscure project controls.
  if(ui.message==='Te uniste al proyecto.')ui.message='';
  ui.sharedInviteEmail=''; ui.teamSelected=[]; ui.teamBatch=null; ui.inviteReview=null; ui.teamReceipts=[]; ui.teamWarning='';
  ui.sharedInviteItems=[]; ui.sharedApproval=false;
  ui.sharedInviteRole='member'; ui.sharedInviteScope='from_join';
  ui.sharedProjectId = row.id;
  ui.sharedProjectName = row.name || '';
  ui.sharedProjectOwnerId = row.ownerUserId || null;
  ui.sharedLeaveOpen = false;
  ui.sharedTransferUserId = '';
  data.sharedInvitationCreated = null;
  data.sharedProject = {projectId:row.id,loading:true,memberships:[],items:[],autoShare:{autoShareProjectMeetings:false}};
  ui.page = 'sharedProject';
  send('sharedProjectLoad',{projectId:row.id,ownerUserId:ui.sharedProjectOwnerId});
  repaint();
  pageTop();
}
export function refreshSharedProject(){
  if(!ui.sharedProjectId || ui.teamBatch)return;
  data.sharedProject={projectId:ui.sharedProjectId,loading:true,memberships:[],items:[],autoShare:{autoShareProjectMeetings:false}};
  send('sharedProjectLoad',{projectId:ui.sharedProjectId,ownerUserId:ui.sharedProjectOwnerId});
  repaint();
}
let nextInvite = 0;
export function teamSuggestions(){
  const sp = data.sharedProject;
  if(!canInvite(sp) || sp.projectId!==ui.sharedProjectId)return [];
  const blocked = new Set([...ui.teamReceipts.map(row=>row.targetEmail),...(sp.memberships||[]).map(row=>row.memberEmail)]
    .filter(Boolean).map(email=>email.toLowerCase()));
  return (sp.suggestions||[]).filter(person=>!blocked.has(person.email));
}
export function toggleTeammate(email){
  if(ui.teamBatch || !teamSuggestions().some(row=>row.email===email))return;
  ui.teamSelected=ui.teamSelected.includes(email)?ui.teamSelected.filter(item=>item!==email):[...ui.teamSelected,email];
  repaint();
}
export function inviteTargets(){
  const selected=teamSuggestions().filter(row=>ui.teamSelected.includes(row.email)).map(row=>row.email);
  return [...new Set([...selected,...ui.sharedInviteEmail.toLowerCase().split(/[\s,;]+/).filter(Boolean)])];
}
export const inviteLabel = () => {
  const n=inviteTargets().length;
  if(ui.teamBatch)return 'Creando invitaciones…';
  return n===0?'Invitar':n===1?'Invitar a 1 persona':'Invitar a '+n+' personas';
};
// Step 1: nothing is sent from the "Invitar" button. It freezes exactly what would be sent (recipients, project,
// role, scope, approval) into ui.inviteReview, and the confirmation dialog shows it.
export function inviteToSharedProject(){
  if(ui.teamBatch || ui.inviteReview || !ui.sharedProjectId || !canInvite(data.sharedProject) || data.sharedProject.projectId!==ui.sharedProjectId)return;
  const emails=inviteTargets();
  if(emails.length>100){toast('Elige hasta 100 personas por vez.');return;}
  if(!emails.length || emails.some(email=>!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email))){toast('Revisa los correos antes de invitar.');return;}
  if(ui.sharedInviteScope==='explicit_subset' && !ui.sharedInviteItems.length){toast('Elige al menos un elemento.');return;}
  ui.teamWarning='';
  ui.inviteReview={emails, projectName:data.sharedProject.name||ui.sharedProjectName||'este proyecto',
    grant:{projectId:ui.sharedProjectId,role:ui.sharedInviteRole,historicalScope:ui.sharedInviteScope,
      explicitItemIds:ui.sharedInviteScope==='explicit_subset'?[...ui.sharedInviteItems]:[],
      requiresApproval:ui.sharedApproval,ownerUserId:ui.sharedProjectOwnerId}};
  repaint();
}
export function cancelInviteReview(){ui.inviteReview=null;repaint();}
// Step 2: only the explicit "Enviar invitaciones" in the dialog starts the batch, with what the dialog showed.
export function confirmInviteReview(){
  const review=ui.inviteReview;
  ui.inviteReview=null;
  if(!review || ui.teamBatch || review.grant.projectId!==ui.sharedProjectId || !canInvite(data.sharedProject) || data.sharedProject.projectId!==ui.sharedProjectId){repaint();return;}
  ui.teamBatch={emails:[...review.emails], grant:{...review.grant,confirmed:true}};
  sendNextInvitation();
}
function sendNextInvitation(){
  const batch=ui.teamBatch;
  if(!batch || ui.page!=='sharedProject' || batch.grant.projectId!==ui.sharedProjectId || !canInvite(data.sharedProject)){
    ui.teamBatch=null;return;
  }
  batch.requestId=String(++nextInvite);
  send('sharedProjectInvite',{...batch.grant,requestId:batch.requestId,targetEmail:batch.emails[0]});
  repaint();
}
function invitationResult(result){
  const batch=ui.teamBatch;
  const reply=result.sharedInvitationCreated||result.sharedInviteFailed;
  if(!batch || !reply || reply.requestId!==batch.requestId || reply.projectId!==ui.sharedProjectId || ui.page!=='sharedProject')return;
  if(result.sharedInviteFailed || reply.targetEmail?.toLowerCase()!==batch.emails[0]){
    ui.teamWarning='No pudimos confirmar la invitación de '+batch.emails[0]+'. Revisa el equipo antes de volver a invitar. No seguimos con los demás.';
    ui.sharedInviteEmail=batch.emails.slice(1).join(', ');
    ui.teamSelected=[];ui.teamBatch=null;return;
  }
  ui.teamReceipts=[...ui.teamReceipts,reply];
  batch.emails.shift();
  ui.teamSelected=ui.teamSelected.filter(email=>email!==reply.targetEmail);
  ui.sharedInviteEmail=batch.emails.filter(email=>!ui.teamSelected.includes(email)).join(', ');
  if(batch.emails.length)sendNextInvitation();
  else ui.teamBatch=null;
}
export function acceptSharedInvitation(){
  const token = (ui.sharedAcceptToken || '').trim();
  if(!token){ui.message='Ingresa el código de invitación.';repaint();return;}
  send('sharedProjectAcceptInvite',{token});
}
export function approveSharedMember(memberUserId){
  if(!ui.sharedProjectId || !memberUserId)return;
  send('sharedProjectApproveMember',{projectId:ui.sharedProjectId,memberUserId,ownerUserId:ui.sharedProjectOwnerId});
}
export function updateSharedMember(memberUserId, patch){
  if(!ui.sharedProjectId || !memberUserId)return;
  send('sharedProjectUpdateMember',{projectId:ui.sharedProjectId,memberUserId,ownerUserId:ui.sharedProjectOwnerId,...patch});
}
export function revokeSharedMember(memberUserId){
  if(!ui.sharedProjectId || !memberUserId)return;
  send('sharedProjectRevokeMember',{projectId:ui.sharedProjectId,memberUserId,ownerUserId:ui.sharedProjectOwnerId});
}
export function transferSharedOwnership(newOwnerUserId){
  if(!ui.sharedProjectId || !newOwnerUserId)return;
  send('sharedProjectTransferOwner',{projectId:ui.sharedProjectId,newOwnerUserId,previousOwnerRole:'admin',ownerUserId:ui.sharedProjectOwnerId});
}
export function leaveSharedProject(){
  if(!ui.sharedProjectId)return;
  ui.sharedLeaveOpen = false;
  send('sharedProjectLeave',{projectId:ui.sharedProjectId,ownerUserId:ui.sharedProjectOwnerId});
  repaint();
}
export function toggleProjectAutoShare(){
  if(!ui.sharedProjectId)return;
  if(!canContribute(data.sharedProject))return;
  const current = Boolean(data.sharedProject?.autoShare?.autoShareProjectMeetings);
  send('sharedProjectSetAutoShare',{projectId:ui.sharedProjectId,autoShareProjectMeetings:!current,ownerUserId:ui.sharedProjectOwnerId});
}
export function createSharedContextItem(){
  if(!canContribute(data.sharedProject))return;
  const title = (ui.sharedItemTitle || '').trim();
  const excerptQuote = (ui.sharedItemQuote || '').trim();
  if(!ui.sharedProjectId || !title || !excerptQuote){ui.message='Completa el título y la cita de respaldo.';repaint();return;}
  send('sharedProjectCreateItem',{projectId:ui.sharedProjectId,artifactKind:ui.sharedItemKind||'stakeholder_interview',title,excerptQuote,sourceType:'meeting',sourceId:'mobile-ui',ownerUserId:ui.sharedProjectOwnerId});
  ui.sharedItemTitle='';ui.sharedItemQuote='';ui.sharedItemOpen=false;repaint();
}
export function meetingVisibilityFor(m){
  if(!m)return {visibilityMode:'private_draft',audienceNature:'unknown'};
  const live = data.meetingVisibility;
  // The bridge resolves a phone recording's id to its account meeting, and answers with both. Match the id
  // the row actually carries; an optimistic write only knows the one it sent.
  const id = String(m.id || '').toLowerCase();
  const keys = live ? [live.rawMeetingId, live.meetingId].filter(Boolean).map(k=>String(k).toLowerCase()) : [];
  if(id && keys.includes(id)){
    return live;
  }
  return {
    visibilityMode: m.visibilityMode || 'private_draft',
    audienceNature: m.audienceNature || 'unknown',
  };
}
export function toggleMeetingPrivateOverride(m){
  if(!m || !m.accountProject || !sharedProjectsEnabled())return;
  const current = meetingVisibilityFor(m);
  const nextMode = current.visibilityMode === 'private_override' ? 'project_shared' : 'private_override';
  const payload = {projectId:m.accountProject,meetingId:String(m.id).toLowerCase(),visibilityMode:nextMode};
  data.meetingVisibility = {...current,meetingId:String(m.id).toLowerCase(),projectId:m.accountProject,visibilityMode:nextMode};
  send('sharedProjectSetVisibility',payload);
  repaint();
}

export function manageAccountProject(list, mode, row){
  if(ui.page!=='projects' || list!==data.accountProjects || list.state!=='ready')return;
  if(mode==='edit' && !list.rows.includes(row))return;
  const payload={view:list.view,handle:list.handle,mode};
  if(mode==='edit')payload.id=row.id;
  send('manageAccountProject',payload);
}
export function navigate(page){if(globalThis.HallENative && accountState()!=='ready')return;
if(ui.page==='detail'&&page!=='detail')saveDetailTitleNow();
if(ui.page==='sharedProject' && page!=='sharedProject'){
  if(ui.teamBatch)ui.message='Saliste antes de terminar. Revisa las invitaciones antes de volver a intentarlo.';
  ui.teamBatch=null;ui.inviteReview=null;ui.teamReceipts=[];ui.teamSelected=[];ui.teamWarning='';
  ui.sharedInviteEmail='';data.sharedProject=null;
}
if(page==='projects' && ui.page!=='projects'){
  ui.page='projects';ui.eventActionDay=null;requestAccountProjects();pageTop();return;
}if(ui.page==='projects' && page!=='projects'){
  data.accountProjects=null;send('leaveAccountProjects');
}if(ui.page!==page){ui.eventActionDay=null;ui.newRecordProject=false;ui.recordProjectName='';}if(page==='home'&&data.active){openRecord();return;}ui.page=page;if(page==='home')ui.date=data.today;repaint();pageTop();}
export function quickRecord(){
  if(globalThis.HallENative && accountState()!=='ready')return;
  if(data.active||ui.starting){openRecord();return;}
  const payload={title:ui.title.trim()};
  if(accountProjectsReady())payload.accountProject=projectOf(null);
  else payload.project=ui.project;
  ui.starting=true;ui.detailId=null;ui.page='record';ui.message='';send('quickRecord',payload);repaint();pageTop();
}
export function resume(){
  const active=data.active;
  if(!active || active.status!=='PAUSED')return;
  send('resume',{id:active.id});
}
export function stop(){
  const active=data.active;
  clearTimeout(titleTimer);
  if(!active || (active.status!=='RECORDING' && active.status!=='PAUSED'))return;
  // Whatever is in the field belongs to this recording and goes out before the capture ends, debounce or not.
  saveTitleNow();
  const payload={id:active.id};
  if(active.adHoc && ui.detailId===active.id && ui.title.trim())payload.title=ui.title.trim();
  send('stop',payload);pageTop();
}
export function openMeeting(m){
  if(globalThis.HallENative && accountState()!=='ready')return;
  // 1-tap direct open for Imba Context account meetings (skip the redundant intermediate detail screen).
  if(m.accountMeeting && globalThis.HallENative){
    send('openAccountMeeting',{id:m.id});
    return;
  }
  ui.returnPage=ui.page;ui.detailId=m.id;ui.title=m.title;ui.project=m.project||'';ui.accountProject=null;ui.newRecordProject=false;
  ui.page=!remoteCalendar(m) && ['RECORDING','PAUSED','STARTING'].includes(m.status)?'record':'detail';
  ui.screenClipCount=0;
  if(ui.page==='detail' && !m.calendar && !data.preview && globalThis.HallENative)send('screenClips',{id:m.id});
  if(ui.page==='detail' && sharedProjectsEnabled() && m.accountProject && globalThis.HallENative){
    send('sharedProjectLoadVisibility',{projectId:m.accountProject,meetingId:String(m.id).toLowerCase()});
  }
  repaint();pageTop();
}
export function openRecord(){if(data.active){ui.detailId=data.active.id;ui.title=data.active.title;ui.project=data.active.project||'';ui.accountProject=null;}ui.page='record';repaint();pageTop();}
export function saveDetails(){const m=chosen();if(m)send('updateMeeting',{id:m.id,title:ui.title,project:ui.project});}
// Calendar events keep their project on this phone, keyed by the calendar event.
export function saveEventProject(quiet=false){const m=chosen();if(m?.calendar)send('assignProject',quiet?{id:m.id,project:ui.project,quiet:true}:{id:m.id,project:ui.project});}
export function saveProject(quiet=false){const m=data.active||chosen();if(m)send('updateMeeting',quiet?{id:m.id,project:ui.project,quiet:true}:{id:m.id,project:ui.project});}
const capturePage=()=>ui.page==='record'||(ui.page==='home'&&data.active);
export function selectProject(event){
  ui.project=event.target.value;
  if(capturePage())saveProject();
  else if(ui.page==='detail'){
    const m=chosen();
    if(m?.calendar)saveEventProject(true);
    else if(m)saveProject(true);
  }
}
export function recordExisting(){const m=chosen();if(!m)return;ui.starting=true;ui.page='record';ui.message='';send('recordMeeting',{id:m.id});repaint();pageTop();}
export function askDelete(m){if(['RECORDING','PAUSED','STARTING'].includes(m.status))return;ui.pendingDelete=m;repaint();}
export function deleteMeeting(){if(!ui.pendingDelete)return;send('trash',{id:ui.pendingDelete.id,calendar:!!ui.pendingDelete.calendar});ui.pendingDelete=null;}
// Permanent delete from this phone; native re-checks the policy and the page shows native's confirmation text.
export function askRemove(m){if(!can(m,'DELETE'))return;ui.pendingRemove=m;repaint();}
export function removeMeeting(){const m=ui.pendingRemove;if(!m)return;send('deleteMeeting',{id:m.id});ui.pendingRemove=null;repaint();}
// Single unified delete entry point: local meetings/recordings delete permanently with one clear confirmation;
// device calendar events (which cannot be deleted from Android Calendar) hide from Imba Context with undo.
export function askUnifiedDelete(m){if(!m||['RECORDING','PAUSED','STARTING'].includes(m.status))return;if(can(m,'DELETE'))askRemove(m);else askDelete(m);}
// Private account calendar (native). Not offered in the browser preview, which has no native bridge.
export const accountCalendarAvailable = () => !data.preview;
export function openAccountCalendar(){
  if(!accountCalendarAvailable())return;
  const payload={date:ui.date};
  if(googleEventAvailable())payload.selectedDay=true;
  send('accountCalendar',payload);
}
export const scheduleAvailable = () => accountState()==='ready' && ui.page==='calendar' && ui.eventActionDay===ui.date;
export const googleEventAvailable = () => scheduleAvailable() && !data.preview;
export function openGoogleEvent(){if(googleEventAvailable())send('createGoogleEvent',{date:ui.date});}
// Staging builds never offer pairing: it uses the production coordinator.
export const pairingAvailable = () => !data.staging;
export function undo(){const entry=ui.deleted.pop();if(entry)send('restore',entry);repaint();}
export function createProject(){const name=ui.projectName.trim();if(!name){ui.message='Escribe un nombre para el proyecto.';repaint();return;}ui.project=name;send('createProject',{name});if(capturePage())saveProject();else if(ui.page==='detail'){const m=chosen();if(m?.calendar)saveEventProject(true);else if(m)saveProject(true);}ui.projectName='';ui.newProject=false;repaint();}
export function schedule(){if(globalThis.HallENative)return;if(!ui.scheduledDate||!ui.scheduledTime){ui.message='Elige fecha y hora.';repaint();return;}send('schedule',{title:ui.title.trim()||'Nueva reunión',project:ui.project,date:ui.scheduledDate,time:ui.scheduledTime});ui.page='calendar';ui.date=ui.scheduledDate;requestRange();}
export function movePeriod(sign){ui.eventActionDay=null;const d=parseDate(ui.date);if(ui.calendarView==='month'){d.setDate(1);d.setMonth(d.getMonth()+sign);}else d.setDate(d.getDate()+7*sign);ui.date=dateKey(d);requestRange();repaint();}
export function requestRange(){send('range',{date:ui.date});}
export function selectDate(key){
  ui.date=key;
  ui.eventActionDay=key;
  repaint();
  globalThis.requestAnimationFrame?.(()=>{
    if (!scheduleAvailable() || ui.date !== key) return;
    const group = document.querySelector('.day-actions');
    if (!group) return;
    const bounds = group.getBoundingClientRect();
    const bottom = (document.querySelector('.bottom-nav')?.getBoundingClientRect().top ?? innerHeight) - 12;
    const top = (document.querySelector('.topbar')?.getBoundingClientRect().bottom ?? 0) + 8;
    if (bounds.bottom > bottom) scrollBy(0, bounds.bottom - bottom);
    else if (bounds.top < top) scrollBy(0, bounds.top - top);
  });
}
export function toast(message){ui.message=message;repaint();}
export function setView(view){ui.eventActionDay=null;ui.calendarView=view;repaint();}
export function beginSchedule(){
  if(!scheduleAvailable())return;
  if(globalThis.HallENative){send('beginAccountSchedule',{date:ui.date});return;}
  ui.eventActionDay=null;ui.title='';ui.project='';ui.scheduledDate=ui.date;ui.page='schedule';repaint();pageTop();
}
export function nativeResult(result){
  if(globalThis.HallENative && accountState()!=='ready')return;
  if(result.accountProjects && ui.page==='projects' && result.accountProjects.view===registryView){
    data.accountProjects=result.accountProjects;
  }
  if(result.projectInbox && ui.page==='projects' && result.projectInbox.view===registryView)data.projectInbox=result.projectInbox;
  if(result.sharedProject && ui.page==='sharedProject' && result.sharedProject.projectId===ui.sharedProjectId){
    data.sharedProject=result.sharedProject;
  }
  invitationResult(result);
  if(result.sharedInvitationAccepted){
    ui.sharedAcceptOpen=false;
    ui.sharedAcceptToken='';
    if(ui.page==='projects')requestAccountProjects();
  }
  const purgedId=result.sharedProjectLeft?.projectId || result.sharedProjectPurged?.projectId;
  if(purgedId && ui.sharedProjectId===purgedId){
    ui.teamBatch=null;ui.inviteReview=null;ui.teamReceipts=[];ui.teamSelected=[];ui.teamWarning='';ui.sharedInviteEmail='';
    data.sharedProject=null;
    ui.sharedProjectId=null;
    if(ui.page==='sharedProject'){ui.page='projects';requestAccountProjects();}
  }
  if(result.meetingVisibility){
    data.meetingVisibility=result.meetingVisibility;
  }
  if(result.contextSegmentConfirmed){
    const conf=result.contextSegmentConfirmed;
    const rawId=String(conf.rawMeetingId||'').toLowerCase();
    const mid=String(conf.meetingId||'').toLowerCase();
    const match=m=>String(m.id||'').toLowerCase()===rawId || (mid && (String(m.id||'').toLowerCase()===mid || String(m.id||'').toLowerCase()==='account-meeting:'+mid));
    const applySegments=m=>{
      if(!m||!match(m))return;
      if(Array.isArray(conf.segments)){m.contextSegments=conf.segments;return;}
      if(Array.isArray(m.contextSegments)&&Array.isArray(conf.segmentIds)){
        const ids=new Set(conf.segmentIds.map(String));
        m.contextSegments=m.contextSegments.map(seg=>ids.has(String(seg.id))?{...seg,segment_kind:'project_topic',project_id:conf.targetProjectId||seg.project_id,routing_status:'user_confirmed',confidence:1,suggested_new_project_name:null}:seg);
      }
    };
    (data.meetings||[]).forEach(applySegments);
    applySegments(data.active);
  }
  if(result.screenClips && ui.page==='detail' && result.screenClips.id===ui.detailId)ui.screenClipCount=result.screenClips.count;
  if(result.trash){ui.deleted.push(result.trash);if(ui.page==='detail')ui.page=ui.returnPage;}if(result.deleted){const id=result.deleted.id;ui.deleted=ui.deleted.filter(entry=>entry.id!==id);if(ui.detailId===id){ui.detailId=null;if(ui.page==='detail')ui.page=ui.returnPage;}}if(result.error){ui.starting=false;ui.message=result.error;}if(result.message)ui.message=result.message;repaint();}
globalThis.hallEReceive=receive;globalThis.hallEResult=nativeResult;
// Browser-only review fixture. Native builds always replace this via their trusted bridge.
let demoStarted=0;
function demoAction(action,p){
  if(action==='accountProjectList'){nativeResult({accountProjects:{view:p.view,state:'signedOut'}});return;}
  if(action==='leaveAccountProjects')return;
  if(action==='quickRecord'||action==='recordMeeting'){
    const now=new Date();
    const m=action==='recordMeeting'?data.meetings.find(m=>m.id===p.id):{id:String(Date.now()),title:(p.title||'').trim()||`Grabación ${String(now.getHours()).padStart(2,'0')}:${String(now.getMinutes()).padStart(2,'0')}`,adHoc:true,date:data.today,time:now.toLocaleTimeString('es-CL',{hour:'2-digit',minute:'2-digit'}),project:p.project||'',accountProject:p.accountProject||'',status:'DRAFT'};
    if(!data.meetings.includes(m))data.meetings.push(m);demoStarted=Date.now();m.status='RECORDING';m.elapsedMs=0;m.error=null;m.actions=[];data.active=m;ui.starting=false;ui.detailId=m.id;
  }else if(action==='stop'){if(data.active && data.active.id===p.id){const m=data.active;data.active=null;m.status='RECORDED';m.elapsedMs=Date.now()-demoStarted;if(m.adHoc && p.title)m.title=p.title;m.hasAudio=true;m.accountAudioState='Transcribiendo en este teléfono…';m.hasPhoneTranscriptJob=true;m.actions=['PLAY','SHARE_AUDIO','DELETE'];m.deleteTitle='¿Eliminar esta grabación?';m.deleteMessage=`Se eliminarán de este teléfono «${m.title}» y su archivo de audio. No se puede deshacer.`;}}
  else if(action==='speechLanguage')data.speechLanguage=p.language;
  else if(action==='enablePhoneTranscription'){data.transcriptionUnknown=false;data.phoneTranscription=true;}
  else if(action==='keepShortRecording'){const m=data.meetings.find(m=>m.id===p.id);if(m)m.shortDecisionPending=false;}
  else if(action==='recordProject'){
    const m=p.recording&&data.meetings.find(m=>m.id===p.recording);
    if(m)m.accountProject=p.id;
    data.recordProjects={...data.recordProjects,selected:p.id};
  }
  else if(action==='newRecordProject'){
    const row={id:'demo-'+data.recordProjects.rows.length,name:p.name};
    data.recordProjects={...data.recordProjects,rows:[row,...data.recordProjects.rows],selected:row.id};
    const m=p.recording&&data.meetings.find(m=>m.id===p.recording);
    if(m)m.accountProject=row.id;
    ui.message=`Proyecto «${p.name}» creado.`;
  }
  else if(action==='deleteMeeting'){data.meetings=data.meetings.filter(m=>m.id!==p.id);nativeResult({deleted:{id:p.id}});}
  else if(action==='updateMeeting'){const m=data.meetings.find(m=>m.id===p.id);if(m){m.title=p.title||m.title;if('project' in p)m.project=p.project;}}
  else if(action==='createProject'){if(!data.projects.includes(p.name))data.projects.push(p.name);}
  else if(action==='trash'){const m=data.meetings.find(m=>m.id===p.id);if(m){data.meetings=data.meetings.filter(m=>m.id!==p.id);ui.deleted.push({id:p.id,calendar:p.calendar,meeting:m});}}
  else if(action==='restore'&&p.meeting)data.meetings.push(p.meeting);
  else if(action==='schedule')data.meetings.push({id:String(Date.now()),title:p.title,date:p.date,time:p.time,project:p.project,status:'DRAFT',actions:['DELETE'],deleteTitle:'¿Eliminar esta reunión?',deleteMessage:`Se eliminará «${p.title}» de este teléfono. No se puede deshacer.`});
  else if(action==='toggleSharedProjectsPreview'){data.localSharedProjectsPreview=Boolean(p.enabled);data.sharedProjectsEnabled=Boolean(data.sharedProjectsServerEnabled||data.localSharedProjectsPreview);}
  else if(action==='sharedProjectSetVisibility'){data.meetingVisibility={projectId:p.projectId,meetingId:p.meetingId,visibilityMode:p.visibilityMode,audienceNature:data.meetingVisibility?.audienceNature||'unknown'};}
  else if(!['refresh','range'].includes(action))ui.message='Disponible en la app Android.';
  repaint();
  // Native reaches this through `receive`; the preview has no snapshot, so it mirrors the one scroll here.
  if(action==='stop'&&ui.page==='record')showCaptureCard();
}
export function start(){
  if(globalThis.HallENative){send('refresh');return;}
  data.preview=true;data.paired=false;data.agenda={state:'ok',calendarCount:1,selectedCount:1};data.projects=['Clínica Oriente','Marketing','Operaciones'];data.phoneTranscription=true;data.speechLanguage='es';data.recordProjects={signedIn:true,selected:'demo-hall-e',rows:[{id:'demo-hall-e',name:'Clínica Oriente'},{id:'demo-marketing',name:'Marketing'},{id:'demo-ops',name:'Operaciones'}]};data.meetings=[{id:'demo-done',title:'Revisión de producto',project:'Clínica Oriente',date:data.today,time:'09:00',status:'RECORDED',hasAudio:true,actions:['PLAY','SHARE_AUDIO','DELETE'],deleteTitle:'¿Eliminar esta grabación?',deleteMessage:'Se eliminarán de este teléfono «Revisión de producto» y su archivo de audio. No se puede deshacer.'},{id:'demo-later',title:'Ideas para el lanzamiento',project:'Marketing',date:data.today,time:'12:30',status:'DRAFT',actions:['DELETE'],deleteTitle:'¿Eliminar esta reunión?',deleteMessage:'Se eliminará «Ideas para el lanzamiento» de este teléfono. No se puede deshacer.'}];
  repaint();
  // `data.preview` guards it: once a native snapshot arrives, the elapsed time is native's to report, and
  // this loop would overwrite it with one measured from a `demoStarted` that was never set.
  setInterval(()=>{if(data.preview && data.active){data.active.elapsedMs=Date.now()-demoStarted;repaint();}},1000);
}

// Only a native service-owned reminder invokes this; it never starts capture.
let reminderTimer = 0;
globalThis.hallEReminder = () => {
  if (!recording()) return;
  clearTimeout(reminderTimer);
  document.documentElement.classList.add('recording-reminder');
  reminderTimer = setTimeout(() => document.documentElement.classList.remove('recording-reminder'), 1000);
};

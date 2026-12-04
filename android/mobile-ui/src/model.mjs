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
  if(m.accountMeeting && m.capture && m.syncState==='confirmed')return 'Grabación de Hall-e';
  if(m.accountMeeting)return {pending:'Pendiente de sincronizar',confirmed:'Confirmada en Hall-e',conflict:'Conflicto por resolver'}[m.syncState] || 'Reunión de Hall-e';
  if(m.linkedGoogle)return 'Evento de Google Calendar';
  // An unknown state is named in Spanish: a raw enum from a newer build is not readable copy.
  return ({DRAFT:'Por comenzar',STARTING:'Preparando micrófono',RECORDING:'Grabando en este teléfono',RECORDED:'Audio guardado en el teléfono',INTERRUPTED:'Grabación interrumpida · audio conservado',FAILED:'No se pudo grabar'}[m.status]||(m.status?'Estado desconocido':'Por comenzar'));
}
// Library actions come from native PhoneRecordingPolicy (PLAY, SHARE_AUDIO, SHARE_PARTIAL_FILE, DELETE).
export const can = (m,action) => Array.isArray(m?.actions) && m.actions.includes(action);
// One tap to copy a transcript this phone already holds. The text never enters the WebView:
// native reads the file, renders the Markdown (TranscriptMarkdown.kt) and owns the clipboard.
// The browser preview has no transcript and no clipboard bridge, so it does not offer it.
export const transcriptCopyAvailable = m =>
  Boolean(m?.hasPhoneTranscriptText) && !data.preview && !data.staging && Boolean(data.hallEAccount?.signedIn);
export function copyTranscript(m){if(transcriptCopyAvailable(m))send('copyTranscript',{id:m.id});}
const freshUI = () => ({page:'home',date:dateKey(new Date()),eventActionDay:null,calendarView:'month',detailId:null,returnPage:'home',title:'',project:'',scheduledDate:dateKey(new Date()),scheduledTime:'14:00',starting:false,pendingDelete:null,pendingRemove:null,deleted:[],message:'',newProject:false,projectName:'',screenClipCount:0});
export const ui = freshUI();
export const data = {hallEAccount:null,calendarAccounts:[],meetings:[],projects:[],active:null,paired:false,staging:false,calendarPermission:false,notificationsAllowed:true,preview:false,error:null,today:dateKey(new Date()),reminderMinutes:10,agenda:null,remoteAgendaState:null,accountAgendaState:null};
// Why the agenda looks the way it does (native AgendaState). Null until the first snapshot: never a free day yet.
const SYNC_NOTE='Los eventos de las cuentas de Android aparecen cuando se sincronizan con el calendario de este teléfono.';
const AGENDA_CARDS={
  no_permission:{title:'Calendarios del teléfono',body:'Permite el acceso para ver también los eventos guardados por Android.',label:'Permitir acceso',action:'calendarAccess'},
  permission_blocked:{title:'Android ya no preguntará por el calendario.',body:'Abre los ajustes de Hall-e y activa Permisos › Calendario; al volver, tu agenda se actualiza sola.',label:'Abrir Ajustes',action:'calendarSettings'},
  no_calendars:{title:'Hall-e no encontró calendarios del teléfono.',body:'En Cuentas puedes conectar Google Calendar para ver sus eventos en Hall-e.',label:'Abrir Cuentas',action:'manageHallEAccount'},
  none_selected:{title:'No hay calendarios elegidos.',body:`Elige cuáles quieres ver y tu agenda vuelve a llenarse. ${SYNC_NOTE}`,label:'Elegir calendarios',action:'calendarAccess'},
  query_failed:{title:'No pudimos leer tu agenda.',body:'El calendario de este teléfono no respondió. Dejamos a la vista lo último que sí leímos.',label:'Reintentar',action:'refresh'}
};
export const agendaState = () => data.agenda?.state||'loading';
// The card for everything that is not a real free day; null while loading and when the agenda is simply empty.
export const agendaCard = () => AGENDA_CARDS[agendaState()]||null;
// Only a schedule Hall-e could actually read may be shown as a day with space.
export const agendaReadable = () => agendaState()==='ok' && !cloudAgendaNotice();
export function cloudAgendaNotice() {
  const messages = [];
  const account = {stale:'No se han podido actualizar las reuniones de Hall-e. Se muestran las guardadas en el teléfono.',loading:'Actualizando las reuniones de Hall-e…'};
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
export const connect = fn => {repaint=fn;};
export function accountState(){
  if(data.preview && !globalThis.HallENative)return 'ready';
  if(!data.hallEAccount)return 'loading';
  return data.hallEAccount.needsSignIn===false && data.hallEAccount.scope ? 'ready' : 'signedOut';
}
export function send(action,payload={}) {
  if(globalThis.HallENative){
    if(accountState()!=='ready'){
      const stopping=(action==='stop' || action==='stopScreen') && data.active?.id && payload.id===data.active.id;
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
    Object.assign(data,{accountProjects:null,calendarAccounts:[],meetings:[],projects:[],active:null,error:null,agenda:null,remoteAgendaState:null,accountAgendaState:null});
    ++registryView;
  }
  Object.assign(data,snapshot);
  if (!recording() && typeof document !== 'undefined') document.documentElement.classList.remove('recording-reminder');
  ui.starting=Boolean(snapshot.preparing);
  if(snapshot.active && ['STARTING','RECORDING'].includes(snapshot.active.status)){
    if(ui.detailId!==snapshot.active.id && ui.starting)ui.page='record';
    if(ui.page==='record'||ui.page==='home'){
      if(ui.detailId!==snapshot.active.id||previousActiveId!==snapshot.active.id)ui.project=snapshot.active.project||'';
      if(previousActiveId!==snapshot.active.id && snapshot.active.adHoc)ui.title=snapshot.active.title==='Reunión instantánea'?'':snapshot.active.title||'';
      ui.detailId=snapshot.active.id;
    }
  }
  if(snapshot.message)ui.message=snapshot.message;
  repaint();
  if(previousActiveId&&snapshot.active===null&&ui.page==='record')pageTop();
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
let registryView = 0;
export function requestAccountProjects(){
  if(ui.page!=='projects')return;
  data.accountProjects={state:'loading',view:++registryView};
  send('accountProjectList',{view:registryView});
  repaint();
}
export function chooseSharingProject(meeting){
  if(meeting?.id && !meeting.calendar && !data.staging && !data.preview)send('recordingAccountProject',{id:meeting.id});
}
export function manageAccountProject(list, mode, row){
  if(ui.page!=='projects' || list!==data.accountProjects || list.state!=='ready')return;
  if(mode==='edit' && !list.rows.includes(row))return;
  const payload={view:list.view,handle:list.handle,mode};
  if(mode==='edit')payload.id=row.id;
  send('manageAccountProject',payload);
}
export function navigate(page){if(globalThis.HallENative && accountState()!=='ready')return;
if(page==='projects' && ui.page!=='projects'){
  ui.page='projects';ui.eventActionDay=null;requestAccountProjects();pageTop();return;
}if(ui.page==='projects' && page!=='projects'){
  data.accountProjects=null;send('leaveAccountProjects');
}if(ui.page!==page)ui.eventActionDay=null;if(page==='home'&&data.active){openRecord();return;}ui.page=page;if(page==='home')ui.date=data.today;repaint();pageTop();}
export function quickRecord(){if(globalThis.HallENative && accountState()!=='ready')return;if(data.active||ui.starting){openRecord();return;}ui.starting=true;ui.detailId=null;ui.page='record';ui.project='';ui.title='';ui.message='';send('quickRecord');repaint();pageTop();}
export function stop(){
  const active=data.active;
  if(!active || active.status!=='RECORDING')return;
  const payload={id:active.id};
  if(active.adHoc && ui.detailId===active.id && ui.title.trim())payload.title=ui.title.trim();
  send('stop',payload);pageTop();
}
export function keepShortRecording(){const m=chosen();if(m?.shortDecisionPending)send('keepShortRecording',{id:m.id});}
export function openMeeting(m){
  if(globalThis.HallENative && accountState()!=='ready')return;
  ui.returnPage=ui.page;ui.detailId=m.id;ui.title=m.title;ui.project=m.project||'';
  ui.page=!remoteCalendar(m) && ['RECORDING','STARTING'].includes(m.status)?'record':'detail';
  ui.screenClipCount=0;
  if(ui.page==='detail' && !m.calendar && !data.preview && globalThis.HallENative)send('screenClips',{id:m.id});
  repaint();pageTop();
}
export function openRecord(){if(data.active){ui.detailId=data.active.id;ui.title=data.active.title;ui.project=data.active.project||'';}ui.page='record';repaint();pageTop();}
export function saveDetails(){const m=chosen();if(m)send('updateMeeting',{id:m.id,title:ui.title,project:ui.project});}
// Calendar events keep their project on this phone, keyed by the calendar event.
export function saveEventProject(){const m=chosen();if(m?.calendar)send('assignProject',{id:m.id,project:ui.project});}
export function saveProject(){const m=data.active||chosen();if(m)send('updateMeeting',{id:m.id,project:ui.project});}
const capturePage=()=>ui.page==='record'||(ui.page==='home'&&data.active);
export function selectProject(event){ui.project=event.target.value;if(capturePage())saveProject();}
export function recordExisting(){const m=chosen();if(!m)return;ui.starting=true;ui.page='record';ui.message='';send('recordMeeting',{id:m.id});repaint();pageTop();}
export function askDelete(m){if(m.status==='RECORDING'||m.status==='STARTING')return;ui.pendingDelete=m;repaint();}
export function deleteMeeting(){if(!ui.pendingDelete)return;send('trash',{id:ui.pendingDelete.id,calendar:!!ui.pendingDelete.calendar});ui.pendingDelete=null;}
// Permanent delete from this phone; native re-checks the policy and the page shows native's confirmation text.
export function askRemove(m){if(!can(m,'DELETE'))return;ui.pendingRemove=m;repaint();}
export function removeMeeting(){const m=ui.pendingRemove;if(!m)return;send('deleteMeeting',{id:m.id});ui.pendingRemove=null;repaint();}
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
export function createProject(){const name=ui.projectName.trim();if(!name){ui.message='Escribe un nombre para el proyecto.';repaint();return;}ui.project=name;send('createProject',{name});if(capturePage())saveProject();ui.projectName='';ui.newProject=false;repaint();}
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
  if(result.screenClips && ui.page==='detail' && result.screenClips.id===ui.detailId)ui.screenClipCount=result.screenClips.count;
  if(result.trash){ui.deleted.push(result.trash);if(ui.page==='detail')ui.page=ui.returnPage;}if(result.deleted){const id=result.deleted.id;ui.deleted=ui.deleted.filter(entry=>entry.id!==id);if(ui.detailId===id){ui.detailId=null;if(ui.page==='detail')ui.page=ui.returnPage;}}if(result.error){ui.starting=false;ui.message=result.error;}if(result.message)ui.message=result.message;repaint();}
globalThis.hallEReceive=receive;globalThis.hallEResult=nativeResult;
// Browser-only review fixture. Native builds always replace this via their trusted bridge.
let demoStarted=0;
function demoAction(action,p){
  if(action==='accountProjectList'){nativeResult({accountProjects:{view:p.view,state:'signedOut'}});return;}
  if(action==='leaveAccountProjects')return;
  if(action==='quickRecord'||action==='recordMeeting'){
    const m=action==='recordMeeting'?data.meetings.find(m=>m.id===p.id):{id:String(Date.now()),title:'Reunión instantánea',adHoc:true,date:data.today,time:new Date().toLocaleTimeString('es-CL',{hour:'2-digit',minute:'2-digit'}),project:'',status:'DRAFT'};
    if(!data.meetings.includes(m))data.meetings.push(m);demoStarted=Date.now();m.status='RECORDING';m.elapsedMs=0;m.error=null;m.actions=[];data.active=m;ui.starting=false;ui.detailId=m.id;
  }else if(action==='stop'){if(data.active && data.active.id===p.id){const m=data.active;data.active=null;m.status='RECORDED';m.elapsedMs=Date.now()-demoStarted;if(m.adHoc && p.title)m.title=p.title;m.shortDecisionPending=Boolean(m.adHoc && m.elapsedMs<15000);m.hasAudio=true;m.actions=['PLAY','SHARE_AUDIO','DELETE'];m.deleteTitle='¿Eliminar esta grabación?';m.deleteMessage=`Se eliminarán de este teléfono «${m.title}» y su archivo de audio. No se puede deshacer.`;}}
  else if(action==='keepShortRecording'){const m=data.meetings.find(m=>m.id===p.id);if(m)m.shortDecisionPending=false;}
  else if(action==='deleteMeeting'){data.meetings=data.meetings.filter(m=>m.id!==p.id);nativeResult({deleted:{id:p.id}});}
  else if(action==='updateMeeting'){const m=data.meetings.find(m=>m.id===p.id);if(m){m.title=p.title||m.title;m.project=p.project;}}
  else if(action==='createProject'){if(!data.projects.includes(p.name))data.projects.push(p.name);}
  else if(action==='trash'){const m=data.meetings.find(m=>m.id===p.id);if(m){data.meetings=data.meetings.filter(m=>m.id!==p.id);ui.deleted.push({id:p.id,calendar:p.calendar,meeting:m});}}
  else if(action==='restore'&&p.meeting)data.meetings.push(p.meeting);
  else if(action==='schedule')data.meetings.push({id:String(Date.now()),title:p.title,date:p.date,time:p.time,project:p.project,status:'DRAFT',actions:['DELETE'],deleteTitle:'¿Eliminar esta reunión?',deleteMessage:`Se eliminará «${p.title}» de este teléfono. No se puede deshacer.`});
  else if(!['refresh','range'].includes(action))ui.message='Disponible en la app Android.';
  repaint();
}
export function start(){
  if(globalThis.HallENative){send('refresh');return;}
  data.preview=true;data.paired=false;data.agenda={state:'ok',calendarCount:1,selectedCount:1};data.projects=['Hall-e','Marketing','Operaciones'];data.meetings=[{id:'demo-done',title:'Revisión de producto',project:'Hall-e',date:data.today,time:'09:00',status:'RECORDED',hasAudio:true,actions:['PLAY','SHARE_AUDIO','DELETE'],deleteTitle:'¿Eliminar esta grabación?',deleteMessage:'Se eliminarán de este teléfono «Revisión de producto» y su archivo de audio. No se puede deshacer.'},{id:'demo-later',title:'Ideas para el lanzamiento',project:'Marketing',date:data.today,time:'12:30',status:'DRAFT',actions:['DELETE'],deleteTitle:'¿Eliminar esta reunión?',deleteMessage:'Se eliminará «Ideas para el lanzamiento» de este teléfono. No se puede deshacer.'}];
  repaint();
  setInterval(()=>{if(data.active){data.active.elapsedMs=Date.now()-demoStarted;repaint();}},1000);
}

// Only a native service-owned reminder invokes this; it never starts capture.
let reminderTimer = 0;
globalThis.hallEReminder = () => {
  if (!recording()) return;
  clearTimeout(reminderTimer);
  document.documentElement.classList.add('recording-reminder');
  reminderTimer = setTimeout(() => document.documentElement.classList.remove('recording-reminder'), 1000);
};

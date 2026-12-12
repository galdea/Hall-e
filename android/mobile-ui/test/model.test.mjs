import {test} from 'node:test';
import assert from 'node:assert/strict';
import {daysOfMonth,weekDates,duration,dateKey,parseDate,quickRecord,receive,ui,data,nativeResult,deleteMeeting,undo,selectProject,createProject,stop,resume,paused,capturing,recordExisting,can,askRemove,removeMeeting,askUnifiedDelete,openMeeting,openAccountCalendar,accountCalendarAvailable,pairingAvailable,statusText,saveEventProject,agendaState,agendaCard,agendaReadable,agendaAction,calendarSettingHint,meetingsFor,dayAriaLabel,nice,openRecord,captureTarget,projectOf,pickProject,createProjectFor,beginNewProject,speechLanguage,setSpeechLanguage,saveTitleNow,detailTitleChanged,saveDetailTitleNow,openCapture,captureHeadline,accountProjectsReady,titleChanged,keepShortRecording,enablePhoneTranscription,transcriptionUnknown} from '../src/model.mjs';
// These native journeys start after the Imba-Context owner has signed in.
test.beforeEach(() => {
  data.hallEAccount = {signedIn:true, needsSignIn:false, scope:'test-owner'};
  // Most journeys below predate account projects; the ones that use them opt in explicitly.
  data.recordProjects = null; data.speechLanguage = 'es'; data.phoneTranscription = false;
  ui.accountProject = null; ui.newRecordProject = false; ui.recordProjectName = '';
});

test('February leap year and Sunday-first month keep Monday calendar alignment',()=>{
  assert.equal(daysOfMonth('2028-02-15').filter(Boolean).length,29);
  assert.equal(daysOfMonth('2026-11-01').slice(0,6).every(d=>d===null),true);
  assert.deepEqual(weekDates('2026-11-01'),['2026-10-26','2026-10-27','2026-10-28','2026-10-29','2026-10-30','2026-10-31','2026-11-01']);
  assert.equal(dateKey(parseDate('2026-10-20')),'2026-10-20');
});
test('one Record tap carries the name and project already on the screen',()=>{
  const sent=[];globalThis.HallENative={dispatch:(action,p)=>sent.push([action,JSON.parse(p)])};
  data.active=null;data.meetings=[];ui.detailId=null;ui.starting=false;ui.project='Existing project';ui.title='Revisión de pauta';
  quickRecord();
  assert.deepEqual(sent,[['quickRecord',{title:'Revisión de pauta',project:'Existing project'}]]);
  assert.equal(ui.page,'record');
  assert.equal(ui.title,'Revisión de pauta','the name typed before Record is not cleared by starting it');
  quickRecord();assert.equal(sent.length,1,'double tap must not create another recording');
  receive({preparing:false,active:{id:'active',status:'RECORDING',elapsedMs:2500,title:'Revisión de pauta'}});
  assert.equal(ui.detailId,'active');
  assert.equal(ui.title,'Revisión de pauta','a starting capture never overwrites the field');
  data.active=null;delete globalThis.HallENative;
});
test('a signed-in record screen sends the chosen account project, not a phone label',()=>{
  const sent=[];globalThis.HallENative={dispatch:(action,p)=>sent.push([action,JSON.parse(p)])};
  data.active=null;data.meetings=[];ui.detailId=null;ui.starting=false;ui.title='';ui.project='Phone label';
  data.recordProjects={signedIn:true,selected:'p-1',rows:[{id:'p-1',name:'Imba-Context'},{id:'p-2',name:'Marketing'}]};
  assert.equal(accountProjectsReady(),true);
  assert.equal(projectOf(null),'p-1','the project used last is already chosen');
  pickProject(null,'p-2');
  assert.deepEqual(sent.at(-1),['recordProject',{id:'p-2'}],'a pre-capture choice only moves the default');
  assert.equal(projectOf(null),'p-2');
  quickRecord();
  assert.deepEqual(sent.at(-1),['quickRecord',{title:'',accountProject:'p-2'}]);
  data.active=null;delete globalThis.HallENative;
});
test('a project created on the record screen is created and selected in one tap',()=>{
  const sent=[];globalThis.HallENative={dispatch:(action,p)=>sent.push([action,JSON.parse(p)])};
  data.active=null;data.meetings=[];ui.detailId=null;
  data.recordProjects={signedIn:true,selected:'',rows:[]};
  beginNewProject();assert.equal(ui.newRecordProject,true);
  ui.recordProjectName='   ';createProjectFor(null);
  assert.equal(sent.length,0,'an empty name creates nothing');
  ui.recordProjectName=' Lanzamiento ';
  createProjectFor({id:'rec-1'});
  assert.deepEqual(sent,[['newRecordProject',{name:'Lanzamiento',recording:'rec-1'}]]);
  assert.equal(ui.newRecordProject,false);
  assert.equal(ui.recordProjectName,'');
  // Native owns the UUID: the selection arrives with the next snapshot, never guessed here.
  data.recordProjects={signedIn:true,selected:'p-9',rows:[{id:'p-9',name:'Lanzamiento'}]};
  assert.equal(projectOf({id:'rec-1',accountProject:'p-9'}),'p-9');
  delete globalThis.HallENative;
});
test('the ES/EN toggle is one tap, is sent once and follows the snapshot',()=>{
  const sent=[];globalThis.HallENative={dispatch:(action,p)=>sent.push([action,JSON.parse(p)])};
  data.speechLanguage='es';
  assert.equal(speechLanguage(),'es');
  setSpeechLanguage('es');assert.equal(sent.length,0,'choosing the current language sends nothing');
  setSpeechLanguage('en');
  assert.deepEqual(sent,[['speechLanguage',{language:'en'}]]);
  assert.equal(speechLanguage(),'en','the toggle moves before the snapshot returns');
  receive({speechLanguage:'en'});assert.equal(speechLanguage(),'en');
  receive({speechLanguage:'es'});assert.equal(speechLanguage(),'es','native remains the source of truth');
  delete globalThis.HallENative;
});
test('trash is acknowledged before Undo becomes available and maintains a stack',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};ui.deleted=[];ui.pendingDelete={id:'a'};deleteMeeting();assert.equal(ui.deleted.length,0);
  nativeResult({trash:{id:'a',calendar:false}});nativeResult({trash:{id:'b',calendar:true}});undo();undo();assert.deepEqual(sent.slice(-2),[['restore',{id:'b',calendar:true}],['restore',{id:'a',calendar:false}]]);delete globalThis.HallENative;
});
test('recording duration remains correct past an hour and clamps negative values',()=>{assert.equal(duration(3_661_000),'61:01');assert.equal(duration(-5),'00:00');});
test('capture project changes save immediately without sending a stale or empty meeting name',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  data.active=null;data.meetings=[{id:'capture-project',title:'Original title'}];ui.page='record';ui.detailId='capture-project';ui.title='Stale editor value';
  selectProject({target:{value:'Marketing'}});
  assert.deepEqual(sent,[['updateMeeting',{id:'capture-project',project:'Marketing'}]]);
  ui.projectName='New project';createProject();
  assert.deepEqual(sent.slice(-2),[['createProject',{name:'New project'}],['updateMeeting',{id:'capture-project',project:'New project'}]]);
  ui.page='schedule';selectProject({target:{value:'Operations'}});assert.equal(sent.length,3,'scheduled meeting selection remains a draft until Create');
  delete globalThis.HallENative;
});
test('returning to Home with native capture binds the picker to that recording, not an old detail',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  ui.page='home';ui.detailId='old-detail';ui.project='Old project';
  receive({preparing:false,active:{id:'native-capture',status:'RECORDING',project:'Imba-Context',title:'Captura'}});
  assert.equal(ui.detailId,'native-capture');
  // Opening the record screen is what adopts the capture's own stored values.
  openRecord();
  assert.equal(ui.project,'Imba-Context');assert.equal(ui.title,'Captura');
  selectProject({target:{value:'Marketing'}});
  assert.deepEqual(sent,[['updateMeeting',{id:'native-capture',project:'Marketing'}]]);
  data.active=null;delete globalThis.HallENative;
});
test('permanent delete is offered only when native policy lists DELETE and is sent once confirmed',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  ui.pendingRemove=null;
  askRemove({id:'rec',status:'RECORDING',actions:[]});assert.equal(ui.pendingRemove,null,'never while recording');
  askRemove({id:'legacy',status:'RECORDED'});assert.equal(ui.pendingRemove,null,'no actions list means no delete');
  const draft={id:'draft',status:'DRAFT',actions:['DELETE'],deleteTitle:'¿Eliminar esta reunión?',deleteMessage:'Se eliminará «Plan» de este teléfono. No se puede deshacer.'};
  askRemove(draft);assert.equal(ui.pendingRemove,draft,'a meeting saved without recording can be deleted');
  assert.equal(sent.length,0,'nothing is deleted before confirmation');
  removeMeeting();assert.deepEqual(sent,[['deleteMeeting',{id:'draft'}]]);assert.equal(ui.pendingRemove,null);
  removeMeeting();assert.equal(sent.length,1);
  delete globalThis.HallENative;
});
test('interrupted recordings expose their native actions instead of a dead end',()=>{
  const partial={status:'INTERRUPTED',actions:['SHARE_PARTIAL_FILE','DELETE']};
  assert.equal(can(partial,'SHARE_PARTIAL_FILE'),true);assert.equal(can(partial,'DELETE'),true);assert.equal(can(partial,'PLAY'),false);
  assert.equal(can(null,'DELETE'),false);assert.equal(can({actions:'DELETE'},'DELETE'),false);
  assert.match(statusText(partial),/interrumpida/);
});
test('an unrecognised phone status reads as Spanish copy, never as a raw enum',()=>{
  assert.equal(statusText({status:'SOMETHING_NEW'}),'Estado desconocido');
  // A meeting that has not started yet is in its normal state: no status line at all.
  assert.equal(statusText({}),'');
  assert.equal(statusText({status:''}),'');
  assert.equal(statusText({status:'DRAFT'}),'');
  assert.equal(statusText({status:'RECORDED'}),'Audio guardado en el teléfono');
});
test('a confirmed native delete leaves the detail page and clears its undo entry',()=>{
  ui.page='detail';ui.returnPage='calendar';ui.detailId='gone';ui.deleted=[{id:'gone',calendar:false},{id:'kept',calendar:false}];
  nativeResult({deleted:{id:'gone'}});
  assert.equal(ui.page,'calendar');assert.equal(ui.detailId,null);assert.deepEqual(ui.deleted,[{id:'kept',calendar:false}]);
  ui.page='detail';ui.detailId='other';nativeResult({deleted:{id:'unrelated'}});assert.equal(ui.page,'detail');assert.equal(ui.detailId,'other');
  ui.deleted=[];
});
test('Agenda privada opens the native account calendar on the selected day, never in preview',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  data.preview=false;ui.date='2026-12-03';assert.equal(accountCalendarAvailable(),true);
  openAccountCalendar();assert.deepEqual(sent,[['accountCalendar',{date:'2026-12-03'}]]);
  data.preview=true;assert.equal(accountCalendarAvailable(),false);openAccountCalendar();assert.equal(sent.length,1);
  data.preview=false;delete globalThis.HallENative;
});
test('staging snapshots hide pairing',()=>{
  receive({staging:true});assert.equal(pairingAvailable(),false);
  receive({staging:false});assert.equal(pairingAvailable(),true);
});
test('preview recordings are kept, never auto-deleted, and carry no transfer state',()=>{
  data.active=null;ui.starting=false;data.meetings=[];quickRecord();const id=data.active.id;stop();
  const saved=data.meetings.find(m=>m.id===id);
  assert.ok(saved,'a short preview recording stays in the list');assert.equal(saved.status,'RECORDED');
  assert.equal('transferState' in saved,false);assert.deepEqual(saved.actions,['PLAY','SHARE_AUDIO','DELETE']);
});
test('a calendar event keeps its project through assignProject, local meetings through updateMeeting',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  data.active=null;data.meetings=[{id:'calendar:1:9:0',calendar:true,title:'Board'},{id:'local',title:'Local'}];
  ui.detailId='calendar:1:9:0';ui.project='Imba-Context';saveEventProject();
  ui.detailId='local';saveEventProject();
  assert.deepEqual(sent,[['assignProject',{id:'calendar:1:9:0',project:'Imba-Context'}]]);
  delete globalThis.HallENative;
});

test('every agenda state that is not a readable schedule gets its own card and action',()=>{
  const expected={no_permission:'calendarAccess',permission_blocked:'calendarSettings',no_calendars:'manageHallEAccount',none_selected:'calendarAccess',query_failed:'refresh'};
  for(const [state,action] of Object.entries(expected)){
    const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
    receive({agenda:{state,calendarCount:2,selectedCount:0}});
    assert.equal(agendaState(),state);
    const card=agendaCard();
    // A body is optional: a card whose title names the problem and whose button names the action
    // does not need a line in between repeating one of them.
    assert.ok(card&&card.title&&card.label,`${state} needs a card`);
    assert.equal(agendaReadable(),false,`${state} must never read as a free day`);
    agendaAction();
    assert.deepEqual(sent,[[action,{}]],`${state} offers one action`);
    delete globalThis.HallENative;
  }
});
test('the free-day text belongs only to a schedule Imba-Context could read',()=>{
  receive({agenda:{state:'ok',calendarCount:2,selectedCount:2}});
  assert.equal(agendaCard(),null);assert.equal(agendaReadable(),true);
  // Before the first snapshot nothing is known, so neither the card nor the free-day text shows.
  receive({agenda:null});
  assert.equal(agendaState(),'loading');assert.equal(agendaCard(),null);assert.equal(agendaReadable(),false);
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  agendaAction();assert.equal(sent.length,0,'no card means no action');
  delete globalThis.HallENative;
});
test('calendar cards distinguish account linking from calendars selected on Android',()=>{
  receive({agenda:{state:'no_calendars',calendarCount:0,selectedCount:0}});
  assert.equal(agendaCard().body,'Conecta Google Calendar en Cuentas.');
  receive({agenda:{state:'none_selected',calendarCount:1,selectedCount:0}});
  // The title names the problem and the button names the action: a body would only repeat the button.
  assert.equal(agendaCard().body,'');
  assert.equal(agendaCard().label,'Elegir calendarios');
  // The permission card stays one line: it asks for access, nothing else.
  receive({agenda:{state:'no_permission',calendarCount:0,selectedCount:0}});
  assert.equal(agendaCard().body.split('. ').length,1);
  receive({agenda:{state:'query_failed',calendarCount:1,selectedCount:1}});
  // What the person sees, not how the phone's calendar misbehaved.
  assert.equal(agendaCard().body,'Ves lo último que se pudo leer.');
});
test('Ajustes names the actual agenda problem instead of only the permission',()=>{
  receive({agenda:{state:'none_selected',calendarCount:3,selectedCount:0}});
  assert.equal(calendarSettingHint(),'Ningún calendario elegido');
  receive({agenda:{state:'permission_blocked',calendarCount:0,selectedCount:0}});
  assert.match(calendarSettingHint(),/Ajustes de Android/);
  receive({agenda:{state:'ok',calendarCount:3,selectedCount:2}});
  assert.equal(calendarSettingHint(),'Mostrando 2 de 3 calendarios');
  receive({agenda:null});
  assert.equal(calendarSettingHint(),'Elegir qué calendarios aparecen');
});

test('an event spanning days shows on every day it occupies, not only the first',()=>{
  data.meetings=[
    {id:'trip',date:'2026-12-03',endDate:'2026-12-05',allDay:true,time:'Todo el día',startAtMs:1},
    {id:'night',date:'2026-12-04',endDate:'2026-12-05',allDay:false,time:'23:00',startAtMs:2},
    {id:'local',date:'2026-12-04',time:'09:00',startAtMs:0}];
  assert.deepEqual(meetingsFor('2026-12-03').map(m=>m.id),['trip']);
  assert.deepEqual(meetingsFor('2026-12-04').map(m=>m.id),['local','trip','night']);
  assert.deepEqual(meetingsFor('2026-12-05').map(m=>m.id),['trip','night']);
  assert.deepEqual(meetingsFor('2026-12-06').map(m=>m.id),[]);
  // An all-day entry keeps its wording every day; a timed one stops repeating a start time that already passed.
  assert.equal(meetingsFor('2026-12-05').find(m=>m.id==='trip').time,'Todo el día');
  assert.equal(meetingsFor('2026-12-05').find(m=>m.id==='night').time,'Continúa');
  assert.equal(meetingsFor('2026-12-04').find(m=>m.id==='night').time,'23:00');
  data.meetings=[];
});

test('a calendar day announces how many meetings it holds, with a singular for one',()=>{
  data.meetings=[{id:'a',date:'2026-12-03',startAtMs:1},{id:'b',date:'2026-12-03',startAtMs:2},{id:'c',date:'2026-12-04',startAtMs:3}];
  assert.equal(dayAriaLabel('2026-12-03'),`${nice('2026-12-03')}, 2 reuniones`);
  assert.equal(dayAriaLabel('2026-12-04'),`${nice('2026-12-04')}, 1 reunión`);
  assert.equal(dayAriaLabel('2026-12-05'),nice('2026-12-05'));
  data.meetings=[];
});

test('a name typed while recording saves itself, and a short clip needs no decision after Stop',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  data.active=null;data.meetings=[];ui.starting=false;ui.detailId=null;ui.title='';ui.project='';
  try {
    quickRecord();
    const meeting={id:'stable',title:'Grabación 16:55',adHoc:true,status:'RECORDING'};
    receive({preparing:false,active:meeting,meetings:[meeting]});
    ui.title='  Feedback  ';
    saveTitleNow();
    assert.deepEqual(sent.at(-1),['updateMeeting',{id:'stable',title:'Feedback',quiet:true}],
      'the name is saved as it is typed, with no confirmation toast');
    saveTitleNow();assert.equal(sent.length,2,'an unchanged name is not sent again');
    stop();
    assert.deepEqual(sent.at(-1),['stop',{id:'stable',title:'Feedback'}]);
    // Four seconds of audio: it is kept, and nothing is asked afterwards.
    const saved={...meeting,title:'Feedback',status:'RECORDED',elapsedMs:4000,hasAudio:true,
      hasPhoneTranscriptJob:true,accountAudioState:'Transcribiendo en este teléfono…',actions:['PLAY','DELETE']};
    receive({active:null,meetings:[saved]});
    assert.equal(ui.title,'','the saved recording keeps its name on its card and the field is free again');
    assert.equal(captureHeadline(saved),'Transcribiendo en este teléfono…');
    assert.ok(!sent.some(([a])=>['keepShortRecording','deleteMeeting','personalTranscription'].includes(a)));
    // The card is the whole control: one tap reads the text.
    openCapture(saved);
    assert.deepEqual(sent.at(-1),['openTranscript',{id:'stable'}]);
  } finally { delete globalThis.HallENative; }
});
test('a name typed for one recording never follows another, and Terminar takes it with it',async()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  data.active=null;data.meetings=[];ui.starting=false;ui.detailId=null;ui.title='';ui.project='';
  try {
    quickRecord();
    const first={id:'uno',title:'Grabación 16:55',adHoc:true,status:'RECORDING'};
    receive({preparing:false,active:first,meetings:[first]});
    ui.title='Pauta';titleChanged();
    // The capture ends before the debounce settles: the save it scheduled belongs to a recording that is
    // no longer on screen, so it is dropped rather than applied to whatever took its place.
    receive({active:null,meetings:[{...first,title:'Grabación 16:55',status:'RECORDED'}]});
    const second={id:'dos',title:'Grabación 17:10',adHoc:true,status:'RECORDING'};
    receive({preparing:false,active:second,meetings:[second]});
    ui.title='Pauta';
    await new Promise(done=>setTimeout(done,700));
    assert.ok(!sent.some(([a])=>a==='updateMeeting'),'the debounced save never lands on another recording');
    // A name typed for the recording in hand is on its way out before Terminar is sent.
    ui.title='Kickoff';titleChanged();
    stop();
    const titles=sent.filter(([a])=>a==='updateMeeting');
    assert.deepEqual(titles.at(-1),['updateMeeting',{id:'dos',title:'Kickoff',quiet:true}]);
    assert.deepEqual(sent.at(-1),['stop',{id:'dos',title:'Kickoff'}]);
  } finally { delete globalThis.HallENative; }
  data.meetings=[];ui.detailId=null;ui.page='home';ui.title='';
});
test('a clip an older build left unanswered keeps its question until it is answered',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  const legacy={id:'breve',title:'Grabación 09:12',status:'RECORDED',hasAudio:true,shortDecisionPending:true};
  data.active=null;data.meetings=[legacy];ui.page='record';ui.detailId='breve';
  try {
    keepShortRecording({id:'otra',shortDecisionPending:false});
    assert.equal(sent.length,0,'a recording with nothing pending asks nothing');
    keepShortRecording(legacy);
    assert.deepEqual(sent.at(-1),['keepShortRecording',{id:'breve'}]);
  } finally { delete globalThis.HallENative; }
  data.meetings=[];ui.detailId=null;ui.page='home';
});
test('a phone that may have been told no is offered one tap, and only once',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  data.transcriptionUnknown=true;data.phoneTranscription=false;
  try {
    assert.equal(transcriptionUnknown(),true);
    enablePhoneTranscription();
    assert.deepEqual(sent.at(-1),['enablePhoneTranscription',{}]);
    assert.equal(transcriptionUnknown(),false,'the line goes away as soon as it is answered');
    enablePhoneTranscription();
    assert.equal(sent.length,1,'and never asks again');
  } finally { delete globalThis.HallENative; }
  data.transcriptionUnknown=false;
});
test('after Terminar the name and project on screen belong to the next recording, not the last one',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  const saved={id:'phone',title:'Pauta semanal',status:'RECORDED',hasAudio:true,hasPhoneTranscriptJob:true,
    accountProject:'proj-a'};
  data.active=null;data.meetings=[saved];ui.page='record';ui.detailId='phone';ui.title='';ui.project='';
  data.recordProjects={signedIn:true,selected:'proj-a',rows:[{id:'proj-a',name:'Lanzamiento'},{id:'proj-b',name:'Marketing'}]};
  try {
    assert.equal(captureTarget(),null,'with nothing recording the fields describe the recording to come');
    ui.title='Reunión B';
    titleChanged();saveTitleNow();
    assert.ok(!sent.some(([a])=>a==='updateMeeting'),'the saved recording is never renamed from here');
    pickProject(null,'proj-b');
    assert.deepEqual(sent.at(-1),['recordProject',{id:'proj-b'}],'the chip chooses for the next recording');
    assert.equal(saved.accountProject,'proj-a','the recording already saved keeps its own project');
    quickRecord();
    assert.deepEqual(sent.at(-1),['quickRecord',{title:'Reunión B',accountProject:'proj-b'}]);
  } finally { delete globalThis.HallENative; }
  data.meetings=[];data.recordProjects=null;ui.detailId=null;ui.page='home';ui.title='';ui.accountProject=null;
});
test('clicking an account meeting in Home or Calendar opens it directly in 1 tap',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  ui.page='home';ui.detailId=null;
  try {
    const acct={id:'account-meeting:abc-123',title:'Directorio',accountMeeting:true,calendar:true,status:'DRAFT'};
    openMeeting(acct);
    assert.deepEqual(sent,[['openAccountMeeting',{id:'account-meeting:abc-123'}]]);
    assert.equal(ui.page,'home','never enters an intermediate detail screen for account meetings');
  } finally { delete globalThis.HallENative; }
});
test('detail screen auto-saves title and project changes without Save buttons',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  const local={id:'m-detail',title:'Original',project:'',status:'RECORDED',actions:['PLAY','DELETE']};
  const calEvent={id:'calendar:ev-1',calendar:true,title:'Standup',project:'',status:'DRAFT',actions:[]};
  data.active=null;data.meetings=[local,calEvent];
  try {
    openMeeting(local);
    assert.equal(ui.page,'detail');
    ui.title='Editado';
    detailTitleChanged();
    saveDetailTitleNow();
    assert.deepEqual(sent.at(-1),['updateMeeting',{id:'m-detail',title:'Editado',quiet:true}]);
    selectProject({target:{value:'Imba-Context'}});
    assert.deepEqual(sent.at(-1),['updateMeeting',{id:'m-detail',project:'Imba-Context',quiet:true}]);
    openMeeting(calEvent);
    selectProject({target:{value:'Marketing'}});
    assert.deepEqual(sent.at(-1),['assignProject',{id:'calendar:ev-1',project:'Marketing',quiet:true}]);
  } finally { delete globalThis.HallENative; }
  data.meetings=[];ui.detailId=null;ui.page='home';ui.title='';ui.project='';
});
test('unified delete routes local recordings to permanent delete and calendar events to hide',()=>{
  const local={id:'loc-1',title:'Grabación',status:'RECORDED',actions:['PLAY','DELETE']};
  const cal={id:'calendar:ev-2',calendar:true,title:'Evento',status:'DRAFT',actions:[]};
  const pausedMeeting={id:'p-1',title:'Activa',status:'PAUSED',actions:[]};
  ui.pendingDelete=null;ui.pendingRemove=null;
  askUnifiedDelete(pausedMeeting);
  assert.equal(ui.pendingDelete,null);assert.equal(ui.pendingRemove,null);
  askUnifiedDelete(local);
  assert.equal(ui.pendingRemove,local);assert.equal(ui.pendingDelete,null);
  ui.pendingRemove=null;
  askUnifiedDelete(cal);
  assert.equal(ui.pendingDelete,cal);assert.equal(ui.pendingRemove,null);
  ui.pendingDelete=null;
});
test('PAUSED mic-conflict state surfaces cleanly with Resume and Stop controls',()=>{
  const sent=[];globalThis.HallENative={dispatch:(a,p)=>sent.push([a,JSON.parse(p)])};
  const pausedActive={id:'rec-p',title:'Reunión',adHoc:true,status:'PAUSED',elapsedMs:12_000,actions:[]};
  data.active=null;data.meetings=[];ui.page='home';ui.detailId=null;
  try {
    receive({preparing:false,active:pausedActive,meetings:[pausedActive]});
    assert.equal(paused(),true);
    assert.equal(capturing(),true);
    assert.equal(statusText(pausedActive),'En pausa · otra app usa el micrófono');
    resume();
    assert.deepEqual(sent.at(-1),['resume',{id:'rec-p'}]);
    stop();
    assert.deepEqual(sent.at(-1),['stop',{id:'rec-p'}]);
  } finally { delete globalThis.HallENative; }
  data.active=null;data.meetings=[];ui.page='home';ui.detailId=null;
});

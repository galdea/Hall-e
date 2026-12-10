// Every screen and state of the Grafito UI, for docs/design/grafito/evidence/mobile.
// Synthetic data only: the browser preview's demo snapshot, plus fixtures pushed through the same
// `hallEReceive` / `hallEResult` bridge native uses. No account, no network.
import { pushProjects } from './evidence-fixtures.mjs';

const TODAY = new Date().toISOString().slice(0, 10);
// A native-like bridge, so the states the browser preview never reaches can be screenshotted too.
const NATIVE = `globalThis.sent=[];globalThis.HallENative={dispatch(a,p){sent.push([a,JSON.parse(p)])}};`;
const ACCOUNT = `hallEReceive({preview:false,hallEAccount:{needsSignIn:false,scope:'s1',signedIn:true},meetings:[],projects:[],agenda:{state:'ok'},today:${JSON.stringify(TODAY)},phoneTranscription:true})`;
const native = async (p, extra = '') => { await p.eval(NATIVE); await p.eval(ACCOUNT); if (extra) await p.eval(extra); await p.wait(200); };
const active = (status = 'RECORDING', extra = '') =>
  `hallEReceive({active:{id:'a1',title:'Comité de obras',status:'${status}',elapsedMs:754000,adHoc:true${extra}}})`;

const openPicker = async p => { await p.click('.chip-proj'); await p.wait(250); };
const type = async (p, text) => { await p.eval(`(()=>{const i=document.querySelector('.sheet-search input');i.value=${JSON.stringify(text)};i.dispatchEvent(new Event('input',{bubbles:true}));})()`); await p.wait(150); };
const sheetInfo = p => p.eval(`(()=>{const s=document.querySelector('.sheet');if(!s)return 'no sheet';const r=s.getBoundingClientRect();return {focused:document.activeElement.getAttribute('aria-label'),options:s.querySelectorAll('.option').length,sheetTop:Math.round(r.top),sheetBottom:Math.round(r.bottom),viewport:innerHeight,sections:[...s.querySelectorAll('.sheet-section')].map(h=>h.textContent)}})()`);
const overflow = p => p.eval(`(()=>{const w=document.documentElement.clientWidth;const bad=[...document.querySelectorAll('body *')].filter(e=>e.getBoundingClientRect().right>w+1||e.getBoundingClientRect().left<-1).map(e=>e.className||e.tagName);return bad.length?('overflow: '+[...new Set(bad)].join(', ')):'no overflow'})()`);

export const scenarios = [
  // ---- home / capture -------------------------------------------------------------------------------
  { name: '01-home-idle', run: async p => overflow(p) },
  { name: '02-home-idle-0-projects', run: async p => { await p.eval(pushProjects(0)); } },
  { name: '03-home-idle-52-projects', run: async p => { await p.eval(pushProjects(50, 'p7')); return overflow(p); } },
  { name: '04-home-consent-open', run: async p => { await p.clickText('Más', '.more'); } },
  { name: '05-recording', run: async p => { await p.click('.wordmark-button'); await p.wait(1400); return overflow(p); } },
  // The loop at ~0.9 s into its draw phase (it starts by undrawing: 1700 ms + a 350 ms rest).
  { name: '06-recording-mid-draw', motion: true, run: async p => { await p.click('.wordmark-button'); await p.wait(2950); return 'dashoffset ' + await p.eval(`[...document.querySelectorAll('.wm .wm-stroke')].slice(0,4).map(s=>s.getAttribute('stroke-dashoffset')).join(' ')`); } },
  { name: '07-saved', run: async p => { await p.click('.wordmark-button'); await p.wait(1300); await p.clickText('Detener', '.pill'); await p.wait(500); return overflow(p); } },
  { name: '08-share-sheet', run: async p => { await p.click('.wordmark-button'); await p.wait(1200); await p.clickText('Detener', '.pill'); await p.wait(400); await p.clickText('Compartir', '.pill'); await p.wait(250); return sheetInfo(p); } },
  { name: '09-starting', run: async p => { await native(p); await p.eval(`hallEReceive({preparing:true})`); await p.wait(200); } },
  { name: '10-paused', run: async p => { await native(p); await p.eval(active('PAUSED')); await p.wait(200); } },
  { name: '11-recording-screen-capture', run: async p => { await native(p); await p.eval(active('RECORDING', ",canCaptureScreen:true,capturingScreen:true")); await p.wait(200); } },
  { name: '12-transcription-off', run: async p => { await native(p); await p.eval(`hallEReceive({transcriptionUnknown:true})`); await p.wait(200); } },
  { name: '13-home-today-list', run: async p => { await p.eval('scrollTo(0,document.documentElement.scrollHeight)'); } },
  { name: '14-home-agenda-blocked', run: async p => { await p.eval(`hallEReceive({agenda:{state:'permission_blocked'}})`); await p.wait(200); await p.eval('scrollTo(0,document.documentElement.scrollHeight)'); } },
  { name: '15-home-small-320', width: 320, height: 568, run: async p => overflow(p) },
  { name: '16-home-large-text', fontScale: 1.3, run: async p => overflow(p) },

  // ---- sheets ---------------------------------------------------------------------------------------
  { name: '17-name-sheet', run: async p => { await p.click('.chip-name'); await p.wait(250); return sheetInfo(p); } },
  { name: '18-language-sheet', run: async p => { await p.click('.chip-lang'); await p.wait(250); return sheetInfo(p); } },
  { name: '19-picker-0-projects', run: async p => { await p.eval(pushProjects(0)); await openPicker(p); return sheetInfo(p); } },
  { name: '20-picker-5-projects', run: async p => { await p.eval(pushProjects(5, 'p2')); await openPicker(p); return sheetInfo(p); } },
  { name: '21-picker-52-projects-recent', run: async p => { await p.eval(pushProjects(50, 'p7')); await openPicker(p); return sheetInfo(p); } },
  { name: '22-picker-search-diacritics', run: async p => { await p.eval(pushProjects(50)); await openPicker(p); await type(p, 'nunoa'); return sheetInfo(p); } },
  { name: '23-picker-duplicates', run: async p => { await p.eval(pushProjects(50)); await openPicker(p); await type(p, 'plan anual'); return sheetInfo(p); } },
  { name: '24-picker-create-inline', run: async p => { await p.eval(pushProjects(50)); await openPicker(p); await type(p, 'Licitación Puerto'); return sheetInfo(p); } },
  { name: '25-picker-keyboard-viewport', height: 420, run: async p => { await p.eval(pushProjects(50)); await openPicker(p); return sheetInfo(p); } },
  { name: '26-picker-large-text', fontScale: 1.3, run: async p => { await p.eval(pushProjects(50, 'dup-a')); await openPicker(p); return sheetInfo(p); } },
  { name: '27-picker-small-320', width: 320, height: 568, run: async p => { await p.eval(pushProjects(50)); await openPicker(p); return sheetInfo(p); } },

  // ---- the other pages ------------------------------------------------------------------------------
  { name: '28-calendar', run: async p => { await p.clickText('Calendario', '.bottom-nav button'); return overflow(p); } },
  { name: '29-calendar-week', run: async p => { await p.clickText('Calendario', '.bottom-nav button'); await p.clickText('Semana', '.segmented button'); } },
  { name: '30-detail', run: async p => { await p.clickText('Calendario', '.bottom-nav button'); await p.clickText('Revisión de producto'); return overflow(p); } },
  { name: '31-schedule', run: async p => { await p.clickText('Calendario', '.bottom-nav button'); await p.eval(`document.querySelector('.calendar-day[data-today=true]').click()`); await p.wait(250); await p.clickText('Nueva reunión', '.day-actions button'); await p.wait(250); } },
  { name: '32-projects-phone', run: async p => { await p.clickText('Proyectos', '.bottom-nav button'); await p.wait(250); return overflow(p); } },
  { name: '33-projects-account', run: async p => {
      await native(p);
      await p.clickText('Proyectos', '.bottom-nav button'); await p.wait(250);
      const view = await p.eval(`sent.filter(([a])=>a==='accountProjectList').at(-1)[1].view`);
      await p.eval(`hallEResult({accountProjects:{view:${view},state:'ready',supported:true,handle:'h1',rows:[{id:'a',name:'Clínica Oriente'},{id:'b',name:'Minera Norte',pending:true},{id:'c',name:'Retail Sur',archived:true}]}})`);
      await p.wait(200);
    } },
  { name: '34-projects-error', run: async p => {
      await native(p);
      await p.clickText('Proyectos', '.bottom-nav button'); await p.wait(250);
      const view = await p.eval(`sent.filter(([a])=>a==='accountProjectList').at(-1)[1].view`);
      await p.eval(`hallEResult({accountProjects:{view:${view},state:'error'}})`); await p.wait(200);
    } },
  { name: '35-settings', run: async p => { await p.clickText('Ajustes', '.bottom-nav button'); return overflow(p); } },
  { name: '36-settings-paired', run: async p => { await native(p, `hallEReceive({paired:true,notificationsAllowed:false})`); await p.clickText('Ajustes', '.bottom-nav button'); await p.wait(200); } },
  { name: '37-settings-staging', run: async p => { await native(p, `hallEReceive({staging:true})`); await p.clickText('Ajustes', '.bottom-nav button'); await p.wait(200); await p.eval(`document.querySelector('.privacy').open=true`); } },
  { name: '38-settings-small-320', width: 320, height: 568, run: async p => { await p.clickText('Ajustes', '.bottom-nav button'); return overflow(p); } },

  // ---- account states, dialogs, toasts ---------------------------------------------------------------
  { name: '39-loading', run: async p => { await p.eval(NATIVE); await p.eval(`hallEReceive({preview:false,hallEAccount:null})`); await p.wait(250); } },
  { name: '40-signed-out', run: async p => { await p.eval(NATIVE); await p.eval(`hallEReceive({preview:false,hallEAccount:{needsSignIn:true}})`); await p.wait(250); } },
  { name: '41-signed-out-recording', run: async p => { await p.eval(NATIVE); await p.eval(`hallEReceive({preview:false,hallEAccount:{needsSignIn:true}})`); await p.eval(active('PAUSED')); await p.wait(250); } },
  { name: '42-offline-banner', run: async p => { await p.eval(NATIVE); await p.eval(`hallEReceive({preview:false,hallEAccount:{needsSignIn:false,scope:'s1',signedIn:false},meetings:[],agenda:{state:'ok'},today:${JSON.stringify(TODAY)}})`); await p.wait(250); } },
  { name: '43-dialog-trash', run: async p => {
      await p.clickText('Calendario', '.bottom-nav button');
      await p.eval(`[...document.querySelectorAll('.meeting-actions .icon-button')].find(b=>b.getAttribute('aria-label').startsWith('Eliminar')).click()`); await p.wait(250);
    } },
  { name: '44-dialog-new-project', run: async p => { await p.clickText('Proyectos', '.bottom-nav button'); await p.wait(250); await p.clickText('Nuevo proyecto', '.button'); await p.wait(250); } },
  { name: '45-toasts', run: async p => {
      await p.eval(`hallEResult({trash:{id:'demo-later',calendar:true,meeting:{id:'demo-later',title:'Ideas para el lanzamiento'}}})`);
      await p.eval(`hallEResult({message:'No se pudo abrir la transcripción.'})`); await p.wait(250);
    } },
  { name: '46-error-banner', run: async p => { await native(p, `hallEReceive({error:'No se pudo leer la agenda de este teléfono.'})`); } },
  { name: '47-nav-five-tabs-320', width: 320, height: 568, run: async p => { await native(p); return overflow(p); } },
  // The native service's "you are still recording" reminder: a one-second wash over whatever is on screen.
  // Only `globalThis.hallEReminder` sets it, so it cannot be reached by clicking.
  { name: '48-recording-reminder', run: async p => { await native(p, active()); await p.eval(`hallEReminder()`); await p.wait(120); return 'reminder class: ' + await p.eval(`document.documentElement.classList.contains('recording-reminder')`); } },
  // The cloud agenda notice in its two shapes: a plain line while the calendars are being read, a card when
  // there is something to retry.
  { name: '49-agenda-notice-loading', run: async p => { await native(p, `hallEReceive({remoteAgendaState:'loading'})`); return 'card? ' + await p.eval(`!!document.querySelector('.callout')` ) + ' line? ' + await p.eval(`!!document.querySelector('.agenda-line')`); } },
  { name: '50-agenda-notice-retry', run: async p => { await native(p, `hallEReceive({remoteAgendaState:'unavailable'})`); return 'card? ' + await p.eval(`!!document.querySelector('.callout')`); } },
  // The only agenda card with no body: its spacing must not come from the <p> that is now absent.
  { name: '51-agenda-card-no-body', run: async p => { await native(p, `hallEReceive({agenda:{state:'none_selected',calendarCount:1,selectedCount:0}})`); return p.eval(`(()=>{const c=document.querySelector('.callout');const t=c.querySelector('strong').getBoundingClientRect();const b=c.querySelector('button').getBoundingClientRect();return {paragraphs:c.querySelectorAll('p').length,gapTitleToButton:Math.round(b.top-t.bottom)}})()`); } },
];

// States of the redesigned UI, matching scenarios-before.mjs where a state exists in both, plus the
// picker and share sheets. Each `run` may return a note that lands in report.json.
import { pushProjects } from './evidence-fixtures.mjs';
const openPicker = async p => { await p.click('.capture-details .field-trigger'); await p.wait(200); };
const type = async (p, text) => { await p.eval(`(()=>{const i=document.querySelector('.sheet-search input');i.value=${JSON.stringify(text)};i.dispatchEvent(new Event('input',{bubbles:true}));})()`); await p.wait(150); };
const sheetInfo = p => p.eval(`(()=>{const s=document.querySelector('.sheet');if(!s)return 'no sheet';const r=s.getBoundingClientRect();return {focused:document.activeElement.getAttribute('aria-label'),options:s.querySelectorAll('.option').length,sheetTop:Math.round(r.top),sheetBottom:Math.round(r.bottom),viewport:innerHeight,sections:[...s.querySelectorAll('.sheet-section')].map(h=>h.textContent)}})()`);
export const scenarios = [
  { name: '01-home-idle-3-projects', run: async p => {} },
  { name: '02-home-0-projects', run: async p => { await p.eval(pushProjects(0)); } },
  { name: '03-home-5-projects-details', run: async p => { await p.eval(pushProjects(5)); await p.eval('scrollTo(0,330)'); } },
  { name: '04-home-52-projects-details', run: async p => { await p.eval(pushProjects(50)); await p.eval('scrollTo(0,330)'); return 'scrollHeight ' + await p.eval('document.documentElement.scrollHeight'); } },
  { name: '05-home-today-list', run: async p => { await p.eval('scrollTo(0,document.documentElement.scrollHeight)'); } },
  { name: '06-recording', run: async p => { await p.click('.record-mark'); await p.wait(1300); } },
  { name: '07-after-capture', run: async p => { await p.click('.record-mark'); await p.wait(1200); await p.clickText('Detener'); await p.wait(400); } },
  { name: '08-calendar', run: async p => { await p.clickText('Calendario', '.bottom-nav button'); } },
  { name: '09-detail', run: async p => { await p.clickText('Calendario', '.bottom-nav button'); await p.clickText('Revisión de producto'); } },
  { name: '10-projects', run: async p => { await p.clickText('Proyectos', '.bottom-nav button'); await p.wait(200); } },
  { name: '11-settings', run: async p => { await p.clickText('Ajustes', '.bottom-nav button'); } },
  { name: '12-small-320', width: 320, height: 640, run: async p => {} },
  { name: '13-picker-0-projects', run: async p => { await p.eval(pushProjects(0)); await openPicker(p); return sheetInfo(p); } },
  { name: '14-picker-5-projects', run: async p => { await p.eval(pushProjects(5, 'p2')); await openPicker(p); return sheetInfo(p); } },
  { name: '15-picker-52-projects-recent', run: async p => { await p.eval(pushProjects(50, 'p7')); await openPicker(p); return sheetInfo(p); } },
  { name: '16-picker-search-diacritics', run: async p => { await p.eval(pushProjects(50)); await openPicker(p); await type(p, 'nunoa'); return sheetInfo(p); } },
  { name: '17-picker-duplicates', run: async p => { await p.eval(pushProjects(50)); await openPicker(p); await type(p, 'plan anual'); return sheetInfo(p); } },
  { name: '18-picker-create-inline', run: async p => { await p.eval(pushProjects(50)); await openPicker(p); await type(p, 'Licitación Puerto'); return sheetInfo(p); } },
  { name: '19-picker-keyboard-viewport', height: 420, run: async p => { await p.eval(pushProjects(50)); await openPicker(p); return sheetInfo(p); } },
  { name: '20-picker-large-text', fontScale: 1.3, run: async p => { await p.eval(pushProjects(50, 'dup-a')); await openPicker(p); return sheetInfo(p); } },
  { name: '21-home-large-text', fontScale: 1.3, run: async p => {} },
  { name: '22-share-sheet', run: async p => { await p.click('.record-mark'); await p.wait(1100); await p.clickText('Detener'); await p.wait(300); await p.clickText('Compartir', '.capture .button'); await p.wait(150); return sheetInfo(p); } },
  { name: '23-picker-small-320', width: 320, height: 568, run: async p => { await p.eval(pushProjects(50)); await openPicker(p); return sheetInfo(p); } },
];
